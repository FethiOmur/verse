"""The single answer route: one model request per turn of the other side that first decides whether he is being asked, then writes one short
card (runtime/answer_prompt.py has the prompt, protocol/messages.json the messages). It runs beside the classic route in runtime/engine.py,
which owns the session, the transcript, the profile and the logs. Which route is in force: `Brain.answer_route`.

One `Answer` is one card on its way, from the turn that asked for it to its last message. It may take several requests:

    first    the answer model, at once
    hedge    the same request again on the other connection when there is no SAY line after `Config.answer_hedge_s`
    backup   another model, at once, when a request is refused by the service (429, 5xx, a refusal)
    retry    the same request on the other connection, when the first one gave nothing usable

The first complete SAY line wins and every other request is closed. A SKIP, MAYBE or NOFACT of the hedge counts only when the first request
is gone. A turn that goes on before there is a SAY line (`turn.continues`) starts its answer again with the joined words, on the same card
(`gen`); one that goes on later leaves the card alone and gets an answer of its own.

Every request ends in one line of calls.jsonl and one `done` metric, whether it was used or not: both carry what it cost.
"""

from __future__ import annotations

import asyncio
import logging
import math
import re
import time
from collections import deque
from dataclasses import dataclass, field
from itertools import count
from typing import TYPE_CHECKING

from ..models import model_of, request_params, rounded, spend_usd
from ..prep.model import Usage
from . import answer_prompt as AP
from .call import LOADS, reads_more
from .events import CARD_CHARS, CARD_FULL_CHARS, clip
from .follow import content_stems, numbers_of
from .ground import Material, dropped, shown_line
from .me import content_words
from .prompt import WARMUP_TAIL, Turn
from .protocol import LANGS, REMOTE_SPEAKERS, turn_closed_by, turn_continues, turn_kind
from .transport import AuthFailed, CreditExhausted, Offline, RateLimited, TransportError

if TYPE_CHECKING:
    from .engine import Brain, TurnState

log = logging.getLogger("verse.runtime.answer")

TIER = "W"                    # this route's letter in events.jsonl, calls.jsonl and the metrics (the one writer)
FIRST_ROLE, BACKUP_ROLE = "answer_single", "answer_backup"
SWITCH_AFTER, SWITCH_OF = 3, 5        # so many of the last first requests refused by the service: the other model goes first from then on
FAILING_AFTER = 3             # answers in a row that failed: one lasting status instead of a word each time
AFTER_VERDICT_S = 1.0         # how long the end of a stream is waited for once nothing readable can follow (it carries the usage)
CHARS_PER_TOKEN = 3.5         # the output of a request that was closed: its final usage never arrives
COVER_SHARE, COVER_MIN = 0.6, 2       # a point counts as said when he said this share of its content words, close together

FOLD_S = 30.0                 # a card counts as on screen for this long ...
FOLD_TURNS = 2                # ... and until the other side has finished this many turns since
USED_SHARE = 0.5              # share of a SAY line's content words he must have spoken for the card to count as used

_WIDE = re.compile(r"\b(?:tell|talk|walk|take)\s+(?:me|us|them|him|her)\b|\b(?:tell|talk|say)\b[^.?!]{0,30}\babout\b|\bdescribe\b|\bexplain\b|\bintroduce\b"
                   r"|\babout\s+(?:himself|herself|yourself)\b|\braccont\w*|\bdescri[vz]\w*|\bparl(?:ami|aci|are di)\b|\bspieg\w*"
                   r"|\banlat\w*|\baçıkla\w*|\bbahse[dt]\w*|\btanıt\w*", re.IGNORECASE)


class Unusable(TransportError):
    """A request that was answered, but not with a card: `kind` says what was wrong."""

    def __init__(self, kind: str) -> None:
        super().__init__(kind)
        self.kind = kind


def _soft(e: TransportError) -> bool:
    """The service itself works, or there is no connection: the same model is asked again. Everything else goes to the other model."""
    return isinstance(e, Offline) or (isinstance(e, Unusable) and e.kind != "refusal")


# ---------------------------------------------------------------- what he has in front of him
@dataclass
class Shown:
    """A card that had a SAY line. Times on one clock, whichever the caller uses."""
    card: AP.Card
    at: float                                          # when the SAY line was complete
    points_at: list[float] = field(default_factory=list)
    root: str = ""
    call_type: str | None = None


@dataclass(frozen=True)
class Said:
    """One finished turn of the call."""
    speaker: str
    at: float
    words: frozenset[str]        # its content words, only for his own turns

    @classmethod
    def of(cls, speaker: str, at: float, text: str) -> "Said":
        return cls(speaker, at, frozenset(content_words(text)) if speaker == "me" else frozenset())


def cards_in_view(shown: list[Shown], said: list[Said], now: float) -> tuple[list[str], list[str]]:
    """The card on screen at `now` and the last other card he used, both as lines. `shown`: in the order of their turns; `said`: every
    turn that was finished until now."""
    cards = [c for c in shown if c.card.say and c.at <= now]
    screen = None
    if cards:
        c = cards[-1]
        later = sum(1 for t in said if t.speaker != "me" and t.at > c.at)
        if now - c.at <= FOLD_S or later < FOLD_TURNS:
            screen = c
    used = None
    for c in reversed(cards):
        if c is screen:
            continue
        want = content_words(c.card.say)
        his = set().union(*(t.words for t in said if t.speaker == "me" and t.at > c.at))
        if want and len(want & his) >= USED_SHARE * len(want):
            used = c
            break
    now_lines = []
    if screen is not None:
        points = [p for p, at in zip(screen.card.points, screen.points_at) if at <= now]
        now_lines = AP.Card(ask=screen.card.ask, say=screen.card.say, points=points).lines()
    return now_lines, (used.card.lines() if used is not None else [])


# ---------------------------------------------------------------- one request
_seq = count(1)


class Request:
    """One model request of an answer. The attributes that runtime/trace.py reads have the names they have on engine.Call."""

    tier = TIER

    def __init__(self, route: "AnswerRoute", ans: "Answer", kind: str, role: str, lane: int) -> None:
        self.route, self.ans, self.kind, self.role, self.lane = route, ans, kind, role, lane
        self.gen = ans.gen
        self.id = f"w{next(_seq):04d}"
        self.turn_id = ans.turn_id
        self.request = {**request_params(role), "system": ans.system, "messages": ans.messages}
        self.served = self.request["model"]
        self.reader = AP.AnswerReader(ans.call_type)
        self.points_read = 0
        self.t: dict[str, float] = {}
        self.t0: float | None = None
        self._started = 0.0
        self.t_end: float | None = None
        self.usage: dict = {}
        self.output: list[str] = []
        self.stop_reason: str | None = None
        self.error: TransportError | None = None
        self.dropped_reason: str | None = None
        self.api_route: str | None = None
        self.estimated = False
        self.out = False                    # nothing it writes counts any more
        self.task: asyncio.Task | None = None

    @property
    def alive(self) -> bool:
        return not self.out and self.t_end is None

    @property
    def trace_extra(self) -> dict:
        return {"role": self.role, "card_id": self.ans.card_id, "hedged": self.kind == "hedge", "request": self.kind,
                **({"usage_estimated": True} if self.estimated else {})}

    def cost(self) -> float | None:
        return spend_usd(self.served, _usage(self.usage)) if self.usage else 0.0

    def close(self, why: str) -> None:
        """Stops it; what it has cost still counts."""
        self.out = True
        if self.t_end is None and self.dropped_reason is None:
            self.dropped_reason = why
            if self.task is not None:
                self.task.cancel()

    def _wait(self) -> float:
        limit = self.route.b.config.answer_limit_s
        if self.reader.card.say:
            return limit                                    # between two pieces of text
        if self.reader.card.settled:
            return AFTER_VERDICT_S
        return max(0.0, limit - (time.monotonic() - self._started))

    async def run(self) -> None:
        b = self.route.b
        self.t0, self._started = time.time(), time.monotonic()
        self.metric("fire", request=self.kind, lane=self.lane, model=self.request["model"])
        stream = None
        try:
            stream = await asyncio.wait_for(b.transport.open_stream(TIER, self.request, self.lane), self._wait())
            self.api_route = "direct"
            b.limiters[self.request["model"]].update_from_headers(getattr(stream, "headers", {}) or {})
            it = aiter(stream)
            while self.stop_reason is None:
                try:
                    ev = await asyncio.wait_for(anext(it), self._wait())
                except StopAsyncIteration:
                    break
                self._on_event(ev)
            if not self.out and not self.reader.card.settled:
                self.error = self.error or Unusable("no_answer")
        except asyncio.CancelledError:
            self.dropped_reason = self.dropped_reason or "cancelled"
        except TimeoutError:
            if not (self.reader.card.settled and not self.reader.card.say):     # else: everything was read, only the end is missing
                self.error = self.error or Unusable("timeout")
        except TransportError as e:
            self.error = self.error or e
        except Exception:  # noqa: BLE001 - a bug in one answer must not end the call
            log.exception("answer request %s failed", self.id)
            self.error = self.error or Unusable("internal")
        finally:
            self.t_end = time.time()
            if stream is not None:
                await _quietly(stream.aclose())
            self.route.account(self)
        self.route.ended(self)

    def _on_event(self, ev) -> None:
        self.served = ev.model or self.served
        if ev.kind == "start":
            self.usage.update(ev.usage)
        elif ev.kind == "text":
            self.t.setdefault("first_delta", time.time())
            self.output.append(ev.text)
            self.route.lines(self, self.reader.feed(ev.text))
        elif ev.kind == "stop":
            self.usage.update(ev.usage)
            self.stop_reason = ev.stop_reason or "none"
            if self.stop_reason == "refusal":
                self.error = self.error or Unusable("refusal")
            elif self.stop_reason not in ("none", "max_tokens"):       # else its last line was cut off
                self.route.lines(self, self.reader.close())

    def metric(self, stage: str, **extra) -> None:
        now = time.time()
        self.t.setdefault(stage, now)
        self.route.b.emitter.metric(self.turn_id, stage, now, id=self.id, tier=TIER, card_id=self.ans.card_id, **extra)


async def _quietly(coro) -> None:
    try:
        await coro
    except Exception:  # noqa: BLE001 - the stream is over either way
        pass


def _usage(u: dict) -> Usage:
    return Usage(input=u.get("input_tokens") or 0, output=u.get("output_tokens") or 0, cache_read=u.get("cache_read_input_tokens") or 0,
                 cache_write=u.get("cache_creation_input_tokens") or 0)


# ---------------------------------------------------------------- one card
@dataclass(eq=False)
class Answer:
    seq: int
    card_id: str
    origin: str                       # auto | now | regenerate
    turn_id: str                      # the newest piece it answers
    root: str                         # the first piece of that utterance
    pieces: list[str]
    turns: list[Turn]                 # everything finalized before the newest piece
    lang: str
    call_type: str
    asked_at: float                   # time.time() of the turn or the key press
    st: "TurnState | None" = None
    open_turn: bool = False           # answers a turn that was still being spoken
    avoid: str = ""
    # its requests
    gen: int = 0                      # rises when it is asked again with more words, or under another call type
    system: list[dict] = field(default_factory=list)
    messages: list[dict] = field(default_factory=list)
    reqs: list[Request] = field(default_factory=list)
    timer: asyncio.Task | None = None
    winner: Request | None = None
    standby: tuple[Request, str] | None = None      # what the hedge decided while the first request was still at work
    # the card
    header: str = ""
    say: str = ""
    points: list[str] = field(default_factory=list)
    add: str = ""
    covered: list[int] = field(default_factory=list)
    refs: list[str] = field(default_factory=list)
    checks: list[str] = field(default_factory=list)
    lost: list[dict] = field(default_factory=list)  # lines that were not shown, for the log
    view: Shown | None = None
    # its messages
    rev: int = 1
    sent: dict | None = None
    sent_by: Request | None = None
    over: bool = False

    @property
    def key(self) -> bool:
        return self.origin != "auto"

    @property
    def interview(self) -> bool:
        return self.call_type == "interview"

    @property
    def header_up(self) -> bool:
        return self.sent is not None and self.sent["state"] == "waiting"

    @property
    def question(self) -> str:
        return " ".join(self.pieces)


def _same(a: str, b: str) -> bool:
    return re.findall(r"\w+", a.lower()) == re.findall(r"\w+", b.lower())


class AnswerRoute:
    def __init__(self, brain: "Brain") -> None:
        self.b = brain
        self.pack = ""
        self.about: str | None = None
        self.material = Material()
        self.open: list[Answer] = []
        self.shown: list[Shown] = []                    # what a request may quote (`cards_in_view`)
        self.said: list[Said] = []
        self.on_screen: Answer | None = None            # the last card with a SAY line, for the points he covers
        self._his: dict[str, tuple[frozenset[str], list[str]]] = {}        # his turns since then: their figures and content words
        self._utterances: dict[str, tuple[str, str | None, str]] = {}      # turn id -> (root, the piece before it, its own words)
        self._now: dict[str, Answer] = {}               # open turn answered on a key press -> its answer
        self._turn_of: dict[str, str] = {}              # card id -> the turn it answers
        self._seq = count(1)
        self._ids = f"k{int(time.time() * 1000):x}"     # card ids stay unique when the brain is restarted in the call
        self._usual_usage: dict = {}
        self._refused: deque[bool] = deque(maxlen=SWITCH_OF)
        self.roles = (FIRST_ROLE, BACKUP_ROLE)
        self.failures = 0
        self.failing = False
        self._offline: Answer | None = None

    # ------------------------------------------------------------------ the prompt of this call
    @property
    def call_type(self) -> str:
        """The prompt's kind of call. One that nobody has chosen is answered as a work call: it stays quiet when unsure."""
        return self.b.call_type or "work"

    def load(self) -> None:
        """Reads what the present call type may read. Called at the start and after every change of it."""
        b = self.b
        assert b.session is not None
        self.pack = b.session.whole_for_model
        self.about = b.me.about_block(b.session.whole) if b.me is not None else None
        self.material = Material(self.pack, self.about)
        for t in b.turns:
            self.material.hear(t.text)

    def warm_request(self) -> dict:
        return AP.build_request(request_params(FIRST_ROLE, max_tokens=0), self.call_type, self.pack, list(self.b.turns), WARMUP_TAIL,
                                about=self.about)

    @property
    def busy(self) -> bool:
        return bool(self.open)

    # ------------------------------------------------------------------ what was said
    def _register(self, tid: str, before: str | None, text: str) -> None:
        if before is not None and before not in self._utterances:
            # known only from the transcript: a history replay, or a turn the classic route answered
            row = next((t for t in reversed(self.b.turns) if t.turn_id == before and t.speaker in REMOTE_SPEAKERS), None)
            if row is None:
                before = None
            else:
                self._utterances[before] = (before, None, row.text)
        self._utterances[tid] = (self._utterances[before][0] if before is not None else tid, before, text)

    def amend(self, tid: str, text: str) -> None:
        """The words of a turn were completed: what is asked from now on reads them."""
        if tid in self._utterances:
            root, before, _ = self._utterances[tid]
            self._utterances[tid] = (root, before, text)

    def _pieces(self, tid: str) -> list[str]:
        out, at = [], tid
        while at is not None and len(out) < 200:
            _, before, text = self._utterances[at]
            out.insert(0, text)
            at = before
        return out

    def on_turn(self, msg: dict, speaker: str, text: str) -> None:
        """A finished turn of the other side (engine `_on_turn`, after the room route has taken out his own reading)."""
        b, tid = self.b, msg["turn_id"]
        st = b._ts(tid)
        if st.finished:
            return
        now, before = time.time(), list(b.turns)
        st.finished, st.finished_at, st.final_text = True, time.monotonic(), text
        st.room = st.room or speaker == "room"
        st.lang = msg["lang"] if msg.get("lang") in LANGS else st.lang
        st.kind = turn_kind(msg)
        st.addressee = "unknown" if st.room else msg.get("addressee", "unknown")
        b._note_dominant(b._lang(st), text, tid)
        cont = turn_continues(msg)
        self._register(tid, cont, text)
        root, cont, _ = self._utterances[tid]
        if cont is not None and not st.me_hits and cont in b.ts:
            st.me_hits = list(b.ts[cont].me_hits)
        b.latest_remote_turn = tid
        if b.active_remote == tid:
            b.active_remote = None
        cue = bool(msg.get("cue", st.cue) or msg.get("cue_why") or st.kind == "question" or text.rstrip().endswith("?"))
        n = len(text.split())
        b._ev("turn", turn=tid, speaker=speaker, kind=st.kind, cue=cue, cue_why=msg.get("cue_why"), cue_strong=msg.get("cue_strong"), lang=st.lang,
              words=n, text=clip(text), t_audio_end=_number(msg.get("t_audio_end")), lag_s=_number(msg.get("lag_s")),
              closed_by=turn_closed_by(msg), continues=cont, joined_words=len(" ".join(self._pieces(tid)).split()) if cont else None)
        b.turns.append(Turn(tid, speaker, text))
        self.material.hear(text)
        b._lib_final(st)
        try:
            self._answer_turn(msg, st, root, before, now, cue)
        finally:
            self.said.append(Said.of(speaker, now, text))

    def _answer_turn(self, msg: dict, st: "TurnState", root: str, before: list[Turn], now: float, cue: bool) -> None:
        b, tid = self.b, st.turn_id
        why = AP.skip_reason(st.final_text, ack=msg.get("ack") is True, cue=cue)
        lag = _number(msg.get("lag_s"))
        asked = self._now.pop(tid, None)            # he pressed the key while this turn was still being spoken
        if why is None and asked is not None and b.nearly_same(asked.pieces[-1], st.final_text):
            why = "card_now_covers"
        if why is None and lag is not None and lag > b.config.lag_max_s:
            why = "behind"
        if why is None and st.room and b.reads_the_card(st):
            why = "reading"
        if why is not None:
            return self._quiet(tid, why, lag_s=lag)
        cut = next((a for a in self.open if a.root == root and not a.say), None)
        if cut is not None:
            # nothing to read yet: the same card, asked again with everything they have said by now
            cut.turn_id, cut.pieces, cut.turns, cut.st, cut.asked_at = tid, self._pieces(tid), before, st, now
            cut.lang, cut.open_turn = self._lang(st), False
            self._ask(cut, "continues")
            return
        if not b.auto_cards:
            return self._quiet(tid, "private")
        if st.room and b.room_auto == "off":
            return self._quiet(tid, "room_off")
        self._begin("auto", st, tid, root, self._pieces(tid), before, now)

    def _quiet(self, tid: str, why: str, **more) -> None:
        self.b._ev("card_suppressed", turn=tid, reason=why, **more)
        self.b.emitter.metric(tid, "no_auto_card", reason=why)

    def on_me(self, msg: dict, final: bool) -> None:
        """His own words, also while he is speaking: they cover points of the card, and finished ones tell which card he used."""
        tid, text = msg.get("turn_id"), str(msg.get("text", ""))
        if not isinstance(tid, str) or not text.strip():
            return
        if final:
            self.said.append(Said.of("me", time.time(), text))
            self.material.hear(text)
        a = self.on_screen
        if a is None:
            return
        self._his[tid] = numbers_of(text), [s for w in text.split() for s in content_stems(w)]
        if self._cover(a) and a.over:
            self._send(a, "final", None)

    def _cover(self, a: Answer) -> bool:
        """Marks the points he has said; True when there is a new one."""
        found = False
        for i, p in enumerate(a.points):
            if i in a.covered:
                continue
            want = content_stems(p)
            need = max(COVER_MIN, math.ceil(COVER_SHARE * len(want)))
            span = max(8, 2 * len(want))
            for figures, words in self._his.values():
                if (numbers_of(p) <= figures
                        and any(len(want & set(words[k:k + span])) >= need for k in range(max(1, len(words) - span + 1)))):
                    a.covered = sorted([*a.covered, i])
                    found = True
                    break
        return found

    # ------------------------------------------------------------------ his keys
    def card_now(self) -> None:
        """Answers what the other side said last, also a turn that is still open."""
        b, now = self.b, time.time()
        st = b.ts.get(b.active_remote) if b.active_remote else None
        if st is not None and not st.finished and st.partial.strip():
            cont = st.continues
            self._register(st.turn_id, cont, st.partial)
            tid, before, still_open = st.turn_id, list(b.turns), True
        else:
            rows = [t for t in b.turns if t.speaker in REMOTE_SPEAKERS and t.text.strip()]
            row = next((t for t in reversed(rows) if AP.skip_reason(t.text, ack=False, cue=t.text.rstrip().endswith("?")) is None),
                       rows[-1] if rows else None)
            if row is None:
                a = self._new("now", None, "", "", [], [], now)
                self._send(a, "none", None, reason="nothing_heard")
                return self._close(a, "nothing_heard")
            tid, before, still_open = row.turn_id, list(b.turns), False
            if tid not in self._utterances:
                self._register(tid, None, row.text)
            st = b.ts.get(tid)
        root = self._utterances[tid][0]
        if any(a.origin == "now" and a.root == root and not a.say for a in self.open):
            return                                  # the key again while its answer is on the way
        for a in list(self.open):
            self._end(a, "card_now")
        b._ev("card_now", turn=tid, partial=still_open, words=len(" ".join(self._pieces(tid)).split()))
        a = self._begin("now", st, tid, root, self._pieces(tid), before, now, avoid=self._written(root), open_turn=still_open)
        if still_open:
            self._now[tid] = a

    def regenerate(self, msg: dict) -> None:
        """Answers the utterance of the card on screen again, on a new card."""
        b, now = self.b, time.time()
        if any(a.origin == "regenerate" for a in self.open):
            return
        of = msg["turn"] if isinstance(msg.get("turn"), str) else ""
        lang = msg.get("lang") if msg.get("lang") in LANGS else None
        b.reset_lang(msg)
        if of not in self._utterances and (text := b._turn_text(of) if of else ""):
            self._register(of, None, text)
        if of in self._utterances:
            root = self._utterances[of][0]
            newest = [t for t, (r, _, _) in self._utterances.items() if r == root][-1]
            pieces = self._pieces(newest)
        else:
            root, pieces = of, [str(msg.get("question") or "")]
        if not " ".join(pieces).strip():
            a = self._new("regenerate", None, of, root, [], [], now)
            self._send(a, "none", None, reason="nothing_heard")
            return self._close(a, "nothing_heard")
        for a in list(self.open):
            if a.root == root:
                self._end(a, "regenerate")
        b._ev("regenerate", turn=of or None, lang=lang, words=len(" ".join(pieces).split()))
        self._begin("regenerate", b.ts.get(of), of, root, pieces, list(b.turns), now, lang=lang,
                    avoid=self._written(root) if msg.get("avoid") else "")

    def _written(self, root: str) -> str:
        """The SAY line of this utterance's card, when this brain wrote it under the present call type. A line that only the app remembers
        may come from a call type that read more than this one may."""
        c = next((c for c in reversed(self.shown) if c.root == root and c.call_type == self.call_type), None)
        return clip(c.card.say, CARD_FULL_CHARS) if c is not None else ""

    # ------------------------------------------------------------------ asking
    def _new(self, origin: str, st: "TurnState | None", tid: str, root: str, pieces: list[str], before: list[Turn], now: float, *,
             lang: str | None = None, avoid: str = "", open_turn: bool = False) -> Answer:
        b, n = self.b, next(self._seq)
        if lang is None:
            lang = self._lang(st, pieces[-1] if open_turn else None)
        a = Answer(n, f"{self._ids}-{n}", origin, tid, root, pieces, before, lang, self.call_type, now, st=st, avoid=avoid, open_turn=open_turn)
        self._turn_of[a.card_id] = tid
        self.open.append(a)
        return a

    def _lang(self, st: "TurnState | None", still_open: str | None = None) -> str:
        """The language of a card: the one call.json names for this call, else that of the turn or, in AUTO, of the call."""
        b = self.b
        if b.session.call is not None and b.session.call.language:
            return b.session.call.language
        return b._answer_lang(st, still_open) if st is not None else b._call_lang()

    def _begin(self, *args, **kw) -> Answer:
        a = self._new(*args, **kw)
        self._ask(a)
        return a

    def _ask(self, a: Answer, again: str | None = None) -> None:
        """Sends the first request of an answer, or starts it again (`again`: why) with what it holds now."""
        b = self.b
        for r in a.reqs:
            r.close(again or "again")
        self._stop_timer(a)
        self._turn_of[a.card_id] = a.turn_id
        a.gen, a.reqs, a.standby, a.lost, a.checks = a.gen + 1, [], None, [], []
        now = time.time()
        # He asked for this answer himself, so its own card on screen is no reason to skip it.
        screen, used = cards_in_view([c for c in self.shown if not a.key or c.root != a.root], self.said, now)
        files = b._files(a.st) if a.st is not None else ""
        self.material.ids |= {x.lower() for x in re.findall(r"^\[(lib:[^\]]+)\]", files, re.MULTILINE)}
        self.material.hear(files)
        req = AP.answer_request(request_params(FIRST_ROLE), a.call_type, self.pack, a.turns, a.pieces, a.lang, about=self.about, files=files,
                                on_screen=screen, last_used=used, key=a.key, avoid=a.avoid)
        a.system, a.messages = req["system"], req["messages"]
        sent = self._send_request(a, "first", self.roles[0], 0)
        if sent and not a.over:
            a.timer = b._spawn(self._hedge(a, a.gen))
        elif not a.over:
            self._end(a, "halt")

    def _send_request(self, a: Answer, kind: str, role: str, lane: int) -> bool:
        b = self.b
        if b.halted or b.session is None:
            return False
        if b.config.budget_usd is not None and b.spend >= b.config.budget_usd:
            b._halt("error", f"budget cap ${b.config.budget_usd:.2f} reached")
            return False
        r = Request(self, a, kind, role, lane)
        a.reqs.append(r)
        model = r.request["model"]
        # The prefix is read from the cache and does not count against the limit.
        if not b.limiters[model].try_acquire(500 + len(a.messages[0]["content"][-1]["text"]) // 4, r.request["max_tokens"]):
            r.t_end = time.time()
            self._fail(r, RateLimited("client-side token bucket empty"))
            return True
        b.last_call_mono[model] = time.monotonic()
        r.task = b._spawn(r.run())
        return True

    async def _hedge(self, a: Answer, gen: int) -> None:
        await asyncio.sleep(self.b.config.answer_hedge_s)
        if a.over or a.gen != gen or a.winner is not None or len(a.reqs) != 1 or not a.reqs[0].alive:
            return
        # The same model on the other connection. When the service had refused the first model, the first is the backup already: try the other.
        self._send_request(a, "hedge", FIRST_ROLE, 1)

    @staticmethod
    def _stop_timer(a: Answer) -> None:
        if a.timer is not None and not a.timer.done():
            a.timer.cancel()
        a.timer = None

    # ------------------------------------------------------------------ what a request says
    @staticmethod
    def _waits(r: Request) -> bool:
        """No other request has a say while the first one is at work, except with a complete answer."""
        return r.kind != "first" and any(x.kind == "first" and x.alive for x in r.ans.reqs)

    def lines(self, r: Request, kinds: list[str]) -> None:
        a, c = r.ans, r.reader.card
        for kind in kinds:
            if a.over or r.out or r.gen != a.gen:
                return
            if kind == "malformed":
                self._fail(r, Unusable("malformed"))
            elif kind in ("skip", "maybe", "nofact"):
                self._verdict(r, kind)
            elif kind == "ask":
                if not self._waits(r):
                    self._header(r)
            elif kind == "say":
                self._say(r)
            elif kind == "point":
                r.points_read += 1
                self._point(r, c.points[r.points_read - 1], c.refs[r.points_read])
            elif kind == "add" and a.winner is r:
                text, why = shown_line("add", c.add)
                if text is None:
                    a.lost.append(dropped("add", why or "", c.add))
                    continue
                a.add = text
                self._send(a, "partial", r)

    def _header(self, r: Request) -> None:
        a = r.ans
        text = shown_line("ask", r.reader.card.ask)[0]
        if text is None or (a.header_up and _same(text, a.header)):
            return
        self._replace_older(a, said=False)
        a.header = text
        r.metric("ask_line")
        self._send(a, "waiting", r)

    def _say(self, r: Request) -> None:
        a, c = r.ans, r.reader.card
        text, why = shown_line("say", c.say)
        if text is None:
            a.lost.append(dropped("say", why or "", c.say))
            return self._fail(r, Unusable("say_dropped"))
        self._works(r)
        a.winner = r
        self._stop_timer(a)
        for x in a.reqs:
            if x is not r:
                x.close("lost")
        self._replace_older(a, said=True)
        a.header = shown_line("ask", c.ask)[0] or a.header
        a.say = text
        self._note(a, text, c.refs[0])
        a.view = Shown(AP.Card(verdict="ask", ask=a.header, say=text, points=a.points), time.time(), root=a.root, call_type=a.call_type)
        self.shown.append(a.view)
        self.on_screen, self._his = a, {}
        self.b.wrote(a.turn_id, text)
        self.b._own.add(a.turn_id, "orig", "say", text, new_say=True)
        r.metric("say_line", ms=round((time.time() - a.asked_at) * 1000))
        self.b._ev("card", turn=a.turn_id, tier=TIER, id=a.card_id, kind="say", text=clip(text, CARD_CHARS), now=a.key or None)
        self._send(a, "partial", r)

    def _point(self, r: Request, raw: str, refs: list[str]) -> None:
        a = r.ans
        if a.winner is not r:
            return
        text, why = shown_line("point", raw)
        if text is not None and len(a.points) >= self._points(a):
            text, why = None, "one_too_many"
        if text is None:
            a.lost.append(dropped("point", why or "", raw))
            return
        self._note(a, text, refs)
        a.points.append(text)                  # the same list as in `view`
        a.view.points_at.append(time.time())
        self.b._own.add(a.turn_id, "orig", "point", text)
        self._cover(a)
        self._send(a, "partial", r)

    def _points(self, a: Answer) -> int:
        n = AP.MAX_POINTS_WIDE if _WIDE.search(a.header) or _WIDE.search(a.pieces[-1]) else AP.MAX_POINTS
        lines = self.b._card_lines()
        return min(n, lines - 1) if lines else n

    def _note(self, a: Answer, text: str, refs: list[str]) -> None:
        a.refs += [x for x in refs if x not in a.refs]
        a.checks += [x for x in self.material.check(text, refs, a.question) if x not in a.checks]

    def _verdict(self, r: Request, kind: str) -> None:
        a = r.ans
        if self._waits(r):
            a.standby = (r, kind)
            return
        if a.key and kind != "nofact":
            return self._fail(r, Unusable("skip_on_key"))
        self._works(r)
        up = a.header_up
        if kind == "maybe":
            self._send(a, "hint", r, ask=shown_line("hint", r.reader.card.ask)[0] or a.header or r.reader.card.ask)
        elif kind == "nofact" and (a.interview or a.key):
            a.header = shown_line("ask", r.reader.card.ask)[0] or r.reader.card.ask
            self._replace_older(a, said=True)
            self._send(a, "nofact", r)
        elif up and kind == "skip" and a.interview:
            self._send(a, "hint", r, reason="withdrawn", ask=shown_line("hint", a.header)[0])
        elif up:
            self._send(a, "none", r, reason="withdrawn")
        self._close(a, "decided", verdict=kind, by=r, withdrawn=(up and kind == "skip") or None)

    # ------------------------------------------------------------------ how a request ends
    def ended(self, r: Request) -> None:
        """The stream of `r` is over, whatever ended it."""
        a = r.ans
        if a.over or r.out or r.gen != a.gen or r.dropped_reason is not None:
            return
        if a.winner is r:
            self._finish(a)
        elif r.error is not None:
            self._fail(r, r.error)

    def _fail(self, r: Request, e: TransportError) -> None:
        a, b = r.ans, self.b
        r.error = r.error or e
        if a.winner is r:
            return self._finish(a)
        r.close(e.kind)
        log.warning("answer request %s (%s) failed: %s", r.id, r.kind, e)
        if isinstance(e, (AuthFailed, CreditExhausted)):
            b.on_answer_refused(e)                  # ends every open card
            return
        if r.kind == "first":
            self._count_refusal(not _soft(e))
        if a.standby is not None and not self._waits(a.standby[0]):
            (by, kind), a.standby = a.standby, None
            return self._verdict(by, kind)
        if not _soft(e) and not any(x.kind == "backup" for x in a.reqs):
            other = self.roles[1] if r.role == self.roles[0] else self.roles[0]
            if self._send_request(a, "backup", other, 1 - r.lane):
                return
        alive = [x for x in a.reqs if x.alive]
        if alive:
            if alive[0].reader.card.ask:
                self._header(alive[0])              # the hedge's: it was held back until now
            return
        if a.over:
            return
        if len(a.reqs) == 1 and self._send_request(a, "retry", r.role, 1 - r.lane):
            return
        self._failed(a, r)

    def _failed(self, a: Answer, r: Request) -> None:
        if a.over:
            return
        if a.header_up or a.key or a.interview:
            self._send(a, "none", r, reason="failed")
        self._close(a, "failed", verdict="failed", by=r)
        if isinstance(r.error, Offline):            # told by its own status, and asked again when the connection is back
            self._offline = a
            self.b.on_answer_offline()
            return
        self.failures += 1
        if self.failures == FAILING_AFTER and not self.failing:
            self.failing = True
            self.b._status("error", "three answers in a row failed", reason="answers_failing")

    def _works(self, r: Request) -> None:
        if r.kind == "first":
            self._count_refusal(False)
        self.failures = 0
        if self.failing:
            self.failing = False
            self.b._status("ready", "answers work again", **self.b._ready_extra())

    def _count_refusal(self, refused: bool) -> None:
        """Only a model that the service refuses loses its place, never a slow one."""
        self._refused.append(refused)
        if sum(self._refused) >= SWITCH_AFTER and self.roles[0] == FIRST_ROLE:
            self.roles = (BACKUP_ROLE, FIRST_ROLE)
            self.b._ev("answer_model", model=model_of(BACKUP_ROLE), reason="refused")

    def back_online(self) -> None:
        """The connection is back and `ready` has been sent. The question that was lost is asked again while it is still the last one."""
        self.failures, self.failing = 0, False
        a, self._offline = self._offline, None
        if a is None or a.turn_id != self.b.latest_remote_turn or (not a.key and not self.b.auto_cards) or self.busy:
            return
        self._begin(a.origin, a.st, a.turn_id, a.root, a.pieces, a.turns, a.asked_at, lang=a.lang)

    # ------------------------------------------------------------------ how a card ends
    def _finish(self, a: Answer, why: str = "done") -> None:
        self._send(a, "final", a.winner)
        self.b._ev("card_done", turn=a.turn_id, tier=TIER, id=a.card_id, ask=a.header or None, say=clip(a.say, CARD_FULL_CHARS),
                   points=[clip(p, CARD_FULL_CHARS) for p in a.points], add=a.add or None, refs=a.refs or None)
        self._close(a, why, verdict="answer", by=a.winner)

    def _end(self, a: Answer, why: str) -> None:
        """Ends an open card from outside: one he can read stays as it is, a header alone goes away without a word."""
        if a.say:
            return self._finish(a, why)
        if a.header_up or a.key:
            self._send(a, "none", None, reason="failed" if why == "halt" else "withdrawn")
        self._close(a, why, verdict="dropped")

    def end_all(self, why: str) -> None:
        for a in list(self.open):
            self._end(a, why)

    def leave(self) -> bool:
        """Classic answers take over. The app closes the card on screen, and the call type may change before he comes back: no request
        quotes these cards again, his words mark nothing on them, and a question that waits for the connection is not asked again. True when
        the app still shows that answers fail: that was this route's error, and the caller takes it back."""
        self.end_all("answer_route")
        self.shown.clear()
        self.on_screen = self._offline = None
        was, self.failing, self.failures = self.failing, False, 0
        return was

    def forget(self) -> None:
        """No request quotes a card from before this moment (engine `_forget_shown`)."""
        self.shown.clear()
        for a in self.open:
            a.avoid = ""

    def _replace_older(self, a: Answer, *, said: bool) -> None:
        """A newer question takes the place of an older one: with its header when the older has nothing to read yet, else with its answer. A
        card he asked for with a key is not taken away by one that comes by itself, and a new answer to an old card does not drop the
        question they are asking now."""
        for o in list(self.open):
            if o.seq >= a.seq:
                continue
            if (o.say and said) or (not o.say and not o.key and a.origin != "regenerate"):
                self._end(o, "replaced")

    def _close(self, a: Answer, why: str, *, verdict: str | None = None, by: Request | None = None, withdrawn: bool | None = None) -> None:
        a.over = True
        self._stop_timer(a)
        for r in a.reqs:
            if r is by and verdict in ("skip", "maybe", "nofact"):
                r.out = True                        # nothing more to read: its stream runs to its end, where the exact usage is
            else:
                r.close(why)
        if a in self.open:
            self.open.remove(a)
        if verdict is not None:
            c = by.reader.card if by is not None else None
            self.b._ev("decision", turn=a.turn_id, card=a.card_id, origin=a.origin, verdict=verdict, why=why if why not in ("done", "decided", "failed") else None,
                       ask=clip(a.header or (c.ask if c else ""), CARD_FULL_CHARS) or None, ms=round((time.time() - a.asked_at) * 1000),
                       by=by.kind if by is not None else None, requests=len(a.reqs), asked=a.gen, pieces=len(a.pieces), withdrawn=withdrawn,
                       error=by.error.kind if by is not None and by.error is not None else None, checks=a.checks or None,
                       lost=a.lost or None)
        self.b.on_answer_over()

    # ------------------------------------------------------------------ messages
    def _send(self, a: Answer, state: str, by: Request | None, *, reason: str | None = None, ask: str | None = None) -> None:
        """The whole card as it stands. `by`: the request it comes from; None when something else ends or marks the card."""
        ask = ask if ask is not None else a.header
        if by is not None and a.sent_by is not None and by is not a.sent_by and (
                by.gen != a.sent_by.gen or by.kind in ("retry", "backup") or not _same(ask, a.sent.get("ask", ""))):
            a.rev += 1
        turn = a.turn_id if by is not None or a.sent is None else a.sent["turn_id"]
        a.sent_by = by or a.sent_by
        msg: dict = {"type": "card", "card_id": a.card_id, "turn_id": turn, "rev": a.rev, "origin": a.origin, "state": state}
        if reason is not None:
            msg["reason"] = reason
        if ask and state != "none":
            msg["ask"] = ask
        if state in ("partial", "final"):
            msg["say"] = a.say
            if a.add:
                msg["add"] = a.add
        readable = state in ("partial", "final")
        msg |= {"points": list(a.points) if readable else [], "covered": list(a.covered) if readable else []}
        if msg != a.sent:
            a.sent = msg
            self.b.emitter.emit(msg)

    def turn_of(self, card_id: str) -> str | None:
        return self._turn_of.get(card_id)

    # ------------------------------------------------------------------ changes in the call
    def on_call_type(self, before: str | None) -> None:
        """The call type changed from `before`, the brain has read the session again and dropped every line a request may not quote now."""
        less = reads_more(before, self.b.call_type)
        self.load()
        for a in list(self.open):
            if a.say:
                if less:
                    self._finish(a)
            elif not a.key and not LOADS[self.b.call_type].auto_cards:
                self._end(a, "call_type")
            elif less:
                a.call_type = self.call_type
                a.header = ""                 # an answer that begins without a header must not take the one written before
                self._ask(a, "call_type")

    # ------------------------------------------------------------------ money
    def account(self, r: Request) -> None:
        """What a request cost, once, when its stream is over. A stream that was closed early never told its final usage: the output is
        estimated from its text, and the input of one that was closed before its first byte is taken from the request before it."""
        b = self.b
        if r.stop_reason is None or r.stop_reason == "none":
            text = "".join(r.output)
            if r.usage:
                r.usage["output_tokens"] = max(r.usage.get("output_tokens") or 0, math.ceil(len(text) / CHARS_PER_TOKEN))
                r.estimated = True
            elif r.error is None and self._usual_usage:
                r.usage, r.estimated = {**self._usual_usage, "output_tokens": 0}, True
        elif r.usage:
            self._usual_usage = dict(r.usage)
        cost = r.cost()
        b.spend += cost or 0.0
        try:
            r.metric("done", stop_reason=r.stop_reason, usage=r.usage, hedged=r.kind == "hedge", request=r.kind, role=r.role,
                     error=r.error.kind if r.error else None, dropped=r.dropped_reason, cost_usd=rounded(cost))
            if b.session is not None:
                b._run()
                b.trace.call(r, self.pack)
        except Exception:  # noqa: BLE001 - the answer matters more than its log line
            log.exception("request %s not traced", r.id)


def _number(v: object) -> float | None:
    return float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) else None
