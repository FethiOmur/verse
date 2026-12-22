#!/usr/bin/env python3
"""Replay every turn of a recorded call through the answer prompt (verse_brain/runtime/answer_prompt.py), one arm after another.

    PY=brain/.venv/bin/python
    $PY eval/run_answers.py --config arms.json --out ~/private/run1 --dry-run            # fake answers, no network, no key
    $PY eval/run_answers.py --config arms.json --out ~/private/run1 --live --budget-usd 3 --turns 10
    $PY eval/run_answers.py --config arms.json --out ~/private/run1 --judge --live --budget-usd 2
    $PY eval/run_answers.py --config arms.json --baseline                                # what the recorded call showed, no calls

The config (paths are relative to the config file) names the arms:

    {"arms": [{"name": "opus", "session": "<session folder>", "pack": "<folder with pack.md and optionally about.md>",
               "call_type": "interview", "model": "claude-opus-5-6", "effort": "low", "zero_thinking": true, "repeat": 2},
              {"name": "haiku", "session": "...", "call_type": "interview", "model": "claude-haiku-5-5", "thinking": "disabled"}],
     "hedge": [["opus#1", "opus#2"], ["opus#1", "haiku"]],
     "labels": ["cards.csv"], "labels_silent": ["silent.csv"], "labels_complete": ["<session folder name>"]}

Optional per arm: `max_tokens` (800), `ask_words`, `window` (transcript turns sent), `start` (first turn id), `turns` (how many calls),
`prompt` (a text file that replaces the system template). With `repeat` the runs are called name#1, name#2.

How time works. A turn's close is when the recorded brain received it. Each call starts at the close of its turn, and what it
streams is stamped in seconds since then, so the rules of the live route can be applied although the calls run one after another:
a newer piece of the same utterance that closes before a complete SAY line cancels the call (the stream is really closed at that
moment, so it also costs what it would cost), one that closes later leaves it alone and sees the card on screen.

Session folders are only read. Results hold transcript text, so --out must be outside every git checkout and outside the app's
data folder. The terminal output is counts, times and money only.
"""

from __future__ import annotations

import argparse
import asyncio
import csv
import json
import math
import re
import statistics
import sys
import time
import zlib
from dataclasses import dataclass, field
from pathlib import Path

HERE = Path(__file__).resolve().parent
BRAIN = HERE.parent / "brain"
for p in (str(HERE), str(BRAIN)):
    if p not in sys.path:
        sys.path.insert(0, p)

from verse_brain.owner import OWNER  # noqa: E402
from verse_brain.prep import model as PM  # noqa: E402
from verse_brain.runtime import answer_prompt as AP  # noqa: E402
from verse_brain.runtime.lines import is_meta  # noqa: E402
from verse_brain.runtime.me import content_words  # noqa: E402
from verse_brain.runtime.prompt import Turn, render_about_block, turn_block_text  # noqa: E402
from verse_brain.runtime.replay import pct  # noqa: E402
from verse_brain.runtime.settings import FALLBACK_BETA  # noqa: E402

OPUS = "claude-opus-5-6"
SONNET = "claude-sonnet-5-6"
# USD per million tokens (input, output, cache read), gross list prices; a cache write costs 1.25x input. Models that the brain
# already uses are priced by prep/model.py.
PRICES = {OPUS: (4.00, 20.00, 0.20), SONNET: (2.00, 10.00, 0.10)}

FOLD_S = 30.0                 # a card leaves the screen after this long ...
FOLD_TURNS = 2                # ... and this many finished turns of the other side
USED_SHARE = 0.5              # share of a SAY line's content words he must have spoken for the card to count as used
CONTEXT_TURNS = 12            # transcript lines stored with a record, for the judge
CALL_TIMEOUT_S = 30.0
STALL_S = 1.0                 # no new text for this long before the SAY line starts the hedge
HEDGE_AT_S = (0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.4)
MAX_ERRORS_IN_A_ROW = 3
MIN_WORDS = 3                 # a turn with fewer words needs a question cue
CHARS_PER_TOKEN = 3.5         # output of a cancelled call, whose final usage never arrives
JUDGE_BATCH = 8

# Sessions recorded before the app marked acknowledgements itself (`ack` on a turn) need a stand-in: the app's own English list.
_BACKCHANNEL = frozenset("yes yeah yep yup okay ok right mhm huh uh um hm hmm mm mhmm".split())
_WORD = re.compile(r"[\w']+")


class ConfigError(SystemExit):
    pass


# ------------------------------------------------------------------------------------------------ the recorded call
@dataclass
class SessionTurn:
    key: str                          # the turn id; "r3@2" when a later run of the same session uses the id again
    run: int
    speaker: str
    text: str
    close: float                      # wall time at which the brain had the finished turn
    lang: str = "en"
    cue: bool = False
    ack: bool = False
    continues: str | None = None      # key of the piece before this one
    root: str = ""                    # key of the utterance's first piece


def _rows(path: Path) -> list[dict]:
    out = []
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return out
    for ln in lines:
        try:
            o = json.loads(ln)
        except json.JSONDecodeError:
            continue
        if isinstance(o, dict):
            out.append(o)
    return out


def load_session(folder: Path) -> list[SessionTurn]:
    """The finalized turns of a session in the order the brain received them."""
    rows = [r for r in _rows(folder / "transcript.jsonl") if isinstance(r.get("turn_id"), str) and str(r.get("text") or "").strip()
            and r.get("speaker") in ("me", "remote", "room")]
    if not rows:
        raise ConfigError(f"{folder}: no turns in transcript.jsonl")
    seen: dict[tuple, dict] = {}
    for e in _rows(folder / "events.jsonl"):
        if e.get("ev") == "turn":
            seen.setdefault((e.get("turn"), e.get("t_audio_end")), e)     # the first one: a restart sends the history again
    runs: dict[object, int] = {}
    by_id: dict[tuple[int, str], SessionTurn] = {}
    out: list[SessionTurn] = []
    for r in rows:
        run = runs.setdefault(r.get("run_start"), len(runs) + 1)
        tid = r["turn_id"]
        e = seen.get((tid, r.get("t_audio_end")), {})
        wall = r.get("t_wall")
        if wall is None:
            wall = float(r.get("run_start") or 0) + float(r.get("t_audio_end") or 0)
        t = SessionTurn(key=tid if not any((n, tid) in by_id for n in range(1, run)) else f"{tid}@{run}", run=run, speaker=r["speaker"],
                        text=" ".join(r["text"].split()), close=max(float(e.get("t", wall)), float(wall)), lang=r.get("lang") or "en",
                        cue=bool(e.get("cue") or e.get("cue_why") or r.get("kind") == "question" or r["text"].rstrip().endswith("?")),
                        ack=r.get("ack") is True)
        before = by_id.get((run, r.get("continues") or ""))
        if before is not None and t.speaker != "me":
            t.continues, t.root = before.key, before.root
        else:
            t.root = t.key
        by_id[(run, tid)] = t
        out.append(t)
    return sorted(out, key=lambda t: t.close)


def filtered(t: SessionTurn) -> str | None:
    """Why a turn of the other side causes no call at all. Fragments pass: real questions arrive as fragments."""
    w = _WORD.findall(t.text.lower())
    if t.ack or all(x in _BACKCHANNEL for x in w):
        return "ack"
    return "short" if len(w) < MIN_WORDS and not t.cue else None


def call_hours(turns: list[SessionTurn]) -> float:
    ends: dict[int, tuple[float, float]] = {}
    for t in turns:
        a, b = ends.get(t.run, (t.close, t.close))
        ends[t.run] = (min(a, t.close), max(b, t.close))
    return sum(b - a for a, b in ends.values()) / 3600


# ------------------------------------------------------------------------------------------------ arms
@dataclass(frozen=True)
class Arm:
    name: str
    session: Path
    pack: Path
    call_type: str
    model: str
    effort: str = "low"
    thinking: str | None = None
    zero_thinking: bool = False
    max_tokens: int = 800
    ask_words: int = AP.ASK_WORDS
    window: int | None = None
    start: str | None = None
    turns: int | None = None
    prompt: Path | None = None

    def params(self) -> dict:
        """The settings tuple of the model. Opus and Sonnet let the API answer a refused request with its own fallback model."""
        p: dict = {"model": self.model, "max_tokens": self.max_tokens, "output_config": {"effort": self.effort}}
        if self.thinking:
            p["thinking"] = {"type": self.thinking}
        if "haiku" not in self.model:
            p |= {"betas": [FALLBACK_BETA], "fallbacks": "default"}
        return p


_ARM_KEYS = {"name", "session", "pack", "call_type", "model", "effort", "thinking", "zero_thinking", "max_tokens", "ask_words",
             "window", "start", "turns", "prompt", "repeat"}


def load_config(path: Path) -> tuple[list[Arm], dict]:
    """The arms with `repeat` unrolled, and the whole config with its label paths resolved. Mistakes stop here, before any call."""
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        raise ConfigError(f"{path}: {type(e).__name__}") from None

    def rel(p: str) -> Path:
        q = Path(p).expanduser()
        return q if q.is_absolute() else (path.parent / q).resolve()

    arms: list[Arm] = []
    for a in raw.get("arms") or []:
        name = str(a.get("name") or "")
        if not re.fullmatch(r"[\w.-]+", name):
            raise ConfigError(f"arm name must be letters, digits, dot, dash or underscore: {name!r}")
        if unknown := set(a) - _ARM_KEYS:
            raise ConfigError(f"arm {name}: unknown keys {sorted(unknown)}")
        if missing := {"session", "call_type", "model"} - set(a):
            raise ConfigError(f"arm {name}: missing {sorted(missing)}")
        if a["call_type"] not in AP.CALL_TYPES:
            raise ConfigError(f"arm {name}: call_type must be one of {AP.CALL_TYPES}")
        if a["model"] not in PRICES and a["model"] not in PM.PRICES:
            raise ConfigError(f"arm {name}: no price known for {a['model']}")
        if a["model"] in PRICES and a.get("thinking"):
            raise ConfigError(f"arm {name}: {a['model']} rejects a thinking setting; use effort and zero_thinking")
        kw = {k: v for k, v in a.items() if k not in ("repeat", "session", "pack", "prompt", "name")}
        session = rel(a["session"])
        pack = rel(a["pack"]) if a.get("pack") else session
        if not (pack / "pack.md").is_file():
            raise ConfigError(f"arm {name}: no pack.md in {pack}")
        n = int(a.get("repeat") or 1)
        for i in range(1, n + 1):
            arms.append(Arm(name=f"{name}#{i}" if n > 1 else name, session=session, pack=pack,
                            prompt=rel(a["prompt"]) if a.get("prompt") else None, **kw))
    names = [a.name for a in arms]
    if not arms or len(set(names)) != len(names):
        raise ConfigError("the config needs at least one arm, and every arm its own name")
    for pair in raw.get("hedge") or []:
        if len(pair) != 2 or not set(pair) <= set(names):
            raise ConfigError(f"hedge names two runs out of {names}, got {pair}")
    for k in ("labels", "labels_silent"):
        raw[k] = [rel(p) for p in raw.get(k) or []]
    return arms, raw


def private_dir(path: Path) -> Path:
    """The output folder, created for the owner only. Refuses a place from which transcript text could be published or mixed up with
    the app's own data."""
    out = path.expanduser().resolve()
    if any((d / ".git").exists() for d in (out, *out.parents)):
        raise ConfigError(f"{out} is inside a git checkout; results hold transcript text, choose a private folder")
    if out.is_relative_to((Path.home() / "Library" / "Application Support" / "Verse").resolve()):
        raise ConfigError(f"{out} is inside the app's data folder, which this tool only reads")
    out.mkdir(parents=True, exist_ok=True, mode=0o700)
    return out


# ------------------------------------------------------------------------------------------------ model clients
@dataclass
class Ev:
    t: float                          # seconds since the request was sent
    kind: str                         # start | thinking | text | stop
    text: str = ""
    usage: dict = field(default_factory=dict)
    stop_reason: str | None = None


class CallFailed(RuntimeError):
    """A failed request; the message is transport.py's error text, which never holds a key or request data."""


def _failed(e: Exception) -> CallFailed:
    from verse_brain.runtime.transport import map_sdk_error

    err = map_sdk_error(e)
    return CallFailed(f"{err.kind}: {err}")


class LiveClient:
    """The direct API, whatever base URL the machine is set up for: a proxy would be part of the measured time."""

    dry = False

    def __init__(self) -> None:
        import anthropic

        import checks

        key = checks.keychain_key()
        if not key:
            raise SystemExit("no API key in the Keychain (service verse-anthropic)")
        self._c = anthropic.AsyncAnthropic(api_key=key, base_url="https://api.anthropic.com", max_retries=0, timeout=CALL_TIMEOUT_S,
                                           http_client=anthropic.DefaultAsyncHttpxClient(http2=True))

    def _messages(self, request: dict):
        return self._c.beta.messages if "betas" in request else self._c.messages

    async def warm(self, request: dict) -> dict:
        """Writes the prompt cache as the app does before a call; no output."""
        try:
            msg = await self._messages(request).create(**{**request, "max_tokens": 0})
        except Exception as e:  # noqa: BLE001
            raise _failed(e) from None
        return _usage(msg.usage)

    async def stream(self, request: dict):
        t0 = time.perf_counter()
        usage: dict = {}
        stop = None
        stream = None
        try:
            stream = await self._messages(request).create(**request, stream=True)
            async for ev in stream:
                t = time.perf_counter() - t0
                if ev.type == "message_start":
                    usage = _usage(ev.message.usage)
                    yield Ev(t, "start", usage=dict(usage))
                elif ev.type == "content_block_start" and ev.content_block.type in ("thinking", "redacted_thinking"):
                    yield Ev(t, "thinking")
                elif ev.type == "content_block_delta" and ev.delta.type == "text_delta":
                    yield Ev(t, "text", text=ev.delta.text)
                elif ev.type == "message_delta":
                    usage.update(_usage(ev.usage))
                    stop = ev.delta.stop_reason
            yield Ev(time.perf_counter() - t0, "stop", usage=usage, stop_reason=stop)
        except Exception as e:  # noqa: BLE001
            raise _failed(e) from None
        finally:
            if stream is not None:
                await stream.close()

    async def aclose(self) -> None:
        await self._c.close()


def _usage(obj) -> dict:
    return {k: v for k, v in obj.model_dump().items() if isinstance(v, int)} if obj is not None else {}


class FakeClient:
    """Scripted streams that carry their own time stamps, so a replay takes no real time. `script(request, n)` returns the events of
    the n-th call, or raises CallFailed."""

    dry = True

    def __init__(self, script=None) -> None:
        self.script = script or demo_script
        self.requests: list[dict] = []
        self.warmed: list[dict] = []

    async def warm(self, request: dict) -> dict:
        self.warmed.append(request)
        return {"input_tokens": 0, "output_tokens": 0, "cache_creation_input_tokens": 1000}

    async def stream(self, request: dict):
        self.requests.append(request)
        for ev in self.script(request, len(self.requests) - 1):
            yield ev

    async def aclose(self) -> None:
        pass


def fake_events(text: str, first: float = 0.8, per_token: float = 0.01, thinking: bool = False) -> list[Ev]:
    """`text` as a stream: the first word after `first` seconds, then one word every `per_token`."""
    usage = {"input_tokens": 900, "cache_read_input_tokens": 9000, "cache_creation_input_tokens": 100}
    out = [Ev(first / 2, "start", usage=dict(usage))] + ([Ev(first / 2, "thinking")] if thinking else [])
    t = first
    for piece in re.findall(r" ?[^ \n]+|\n", text):
        out.append(Ev(round(t, 4), "text", text=piece))
        t += per_token
    return out + [Ev(round(t, 4), "stop", usage=usage | {"output_tokens": len(text) // 4 + 1}, stop_reason="end_turn")]


_DEMO = ("SKIP", "ASK: a made-up request\nSAY: This is a dry run. [said]\n- No model wrote this line.", "SKIP",
         "ASK: a made-up personal fact\nNOFACT")


def demo_script(request: dict, n: int) -> list[Ev]:
    """The same words get the same answer in every arm, so runs can be paired; only the speed varies."""
    words = request["messages"][-1]["content"][-1]["text"].splitlines()[-1]
    return fake_events(_DEMO[zlib.crc32(words.encode()) % len(_DEMO)], first=(0.7, 0.9, 1.3, 2.6)[n % 4 if n % 3 else 0])


# ------------------------------------------------------------------------------------------------ one call
def cost_usd(model: str, usage: dict) -> float:
    u = PM.Usage(input=usage.get("input_tokens", 0), output=usage.get("output_tokens", 0),
                 cache_read=usage.get("cache_read_input_tokens", 0), cache_write=usage.get("cache_creation_input_tokens", 0))
    if model not in PRICES:
        return PM.spend_usd(model, u)
    pin, pout, pread = PRICES[model]
    return (u.input * pin + u.cache_write * pin * 1.25 + u.cache_read * pread + u.output * pout) / 1e6


async def run_call(client, request: dict, call_type: str, cut_s: float | None) -> dict:
    """One streamed call. `cut_s`: seconds until the next piece of the same utterance closes; if nothing readable is complete by
    then, the call is cancelled there."""
    reader = AP.AnswerReader(call_type)
    card = reader.card
    ms: dict[str, int] = {}                  # when the first line of each kind was complete
    points_ms: list[int] = []
    text_s: list[float] = []
    raw = ""
    usage: dict = {}
    thinking = cancelled = False
    error = stop = None
    t0 = time.perf_counter()
    deadline = CALL_TIMEOUT_S

    def mark(kinds: list[str], t: float) -> None:
        for k in kinds:
            ms.setdefault("first_line", round(t * 1000))
            ms.setdefault(k, round(t * 1000))
            if k == "point":
                points_ms.append(round(t * 1000))

    stream = client.stream(request)
    try:
        while True:
            limit = cut_s if cut_s is not None and not card.settled else deadline
            try:
                ev = await asyncio.wait_for(anext(stream), None if client.dry else max(0.0, limit - (time.perf_counter() - t0)))
            except StopAsyncIteration:
                break
            except TimeoutError:
                ev = None
            if ev is None or (ev.t > limit and ev.kind != "start"):
                if limit is deadline:
                    error = "timeout"
                else:
                    cancelled = True
                    ms["end"] = round(limit * 1000)
                break
            if ev.kind == "start":
                usage = ev.usage
            elif ev.kind == "thinking":
                thinking = True
            elif ev.kind == "text":
                raw += ev.text
                ms.setdefault("first_text", round(ev.t * 1000))
                if not card.say:
                    text_s.append(round(ev.t, 3))
                mark(reader.feed(ev.text), ev.t)
            elif ev.kind == "stop":
                mark(reader.close(), ev.t)
                usage, stop = ev.usage, ev.stop_reason
                ms["end"] = round(ev.t * 1000)
                if stop == "refusal":
                    error = "refusal"
                elif not raw.strip():
                    error = "empty"
    except CallFailed as e:
        error = str(e)
    finally:
        await stream.aclose()
    estimated = stop is None and bool(usage)
    if estimated:
        usage = {**usage, "output_tokens": max(usage.get("output_tokens", 0), math.ceil(len(raw) / CHARS_PER_TOKEN))}
    return {"verdict": card.verdict, "ask": card.ask, "say": card.say, "points": card.points, "add": card.add, "nofact": card.nofact,
            "refs": card.refs, "malformed": card.malformed, "dropped": card.dropped, "cancelled": cancelled, "error": error,
            "stop_reason": stop, "thinking": thinking, "ms": ms, "points_ms": points_ms, "text_s": text_s, "usage": usage, "usage_estimated": estimated,
            "cost_usd": round(cost_usd(request["model"], usage), 6)}


# ------------------------------------------------------------------------------------------------ replaying a session
def _card(rec: dict, now: float = math.inf) -> AP.Card:
    """The card of a record, with the points that were complete at wall time `now`."""
    points = [p for p, ms in zip(rec["points"], rec["points_ms"]) if rec["close"] + ms / 1000 <= now]
    return AP.Card(verdict=rec["verdict"], ask=rec["ask"], say=rec["say"], points=points)


def _card_at(rec: dict, now: float) -> bool:
    return bool(rec["say"]) and rec["close"] + rec["ms"]["say"] / 1000 <= now


def _cards_in_view(calls: list[dict], turns: list[SessionTurn], i: int) -> tuple[list[str], list[str]]:
    """The card on screen when turn `i` closes, and the last other card he used, both as lines."""
    now = turns[i].close
    cards = [c for c in calls if _card_at(c, now)]
    on_screen = None
    if cards:
        c = cards[-1]
        shown = c["close"] + c["ms"]["say"] / 1000
        later = sum(1 for t in turns[:i] if t.speaker != "me" and t.close > shown)
        if now - shown <= FOLD_S or later < FOLD_TURNS:
            on_screen = c
    used = None
    for c in reversed(cards):
        if c is on_screen:
            continue
        shown = c["close"] + c["ms"]["say"] / 1000
        want = content_words(c["say"])
        said = content_words(" ".join(t.text for t in turns[:i] if t.speaker == "me" and t.close > shown))
        if want and len(want & said) >= USED_SHARE * len(want):
            used = c
            break
    return (_card(on_screen, now).lines() if on_screen else []), (_card(used).lines() if used else [])


class Budget:
    def __init__(self, usd: float) -> None:
        self.left = usd

    def spend(self, usd: float) -> None:
        self.left -= usd


async def replay(arm: Arm, client, budget: Budget, sink=lambda rec: None, max_calls: int | None = None) -> list[dict]:
    """Every turn of the other side as one record, in order; `sink` gets each record as soon as it exists."""
    turns = load_session(arm.session)
    pack = (arm.pack / "pack.md").read_text(encoding="utf-8")
    about = arm.pack / "about.md"
    core = render_about_block(about.read_text(encoding="utf-8")) if about.is_file() else None
    template = arm.prompt.read_text(encoding="utf-8") if arm.prompt else AP.SYSTEM
    limit = min(x for x in (arm.turns, max_calls, len(turns)) if x is not None)
    keys = [t.key for t in turns]
    if arm.start and arm.start not in keys:
        raise ConfigError(f"arm {arm.name}: no turn {arm.start}")
    first = keys.index(arm.start) if arm.start else 0
    by_key = {t.key: t for t in turns}

    def request(done: list[Turn], tail: str) -> dict:
        return AP.build_request(arm.params(), arm.call_type, pack, done, tail, about=core, zero_thinking=arm.zero_thinking,
                                ask_words=arm.ask_words, window=arm.window, template=template)

    transcript: list[Turn] = []
    out: list[dict] = []
    calls: list[dict] = []
    failures = 0
    for i, t in enumerate(turns):
        if t.speaker != "me" and i >= first:
            rec = {"turn": t.key, "root": t.root, "speaker": t.speaker, "close": t.close, "filtered": filtered(t)}
            if rec["filtered"] is None:
                if len(calls) >= limit:
                    break
                if not calls:
                    try:
                        warm = await client.warm(request(transcript, "warmup"))
                    except CallFailed as e:
                        print(f"{arm.name}: not run, the warm-up failed ({e})", file=sys.stderr)
                        break
                    usd = cost_usd(arm.model, warm)
                    budget.spend(usd)
                    head = {"warmup": True, "usage": warm, "cost_usd": round(usd, 6)}
                    sink(head)
                    out.append(head)
                if budget.left <= 0:
                    print(f"{arm.name}: budget used up after {len(calls)} calls", file=sys.stderr)
                    break
                pieces, k = [t.text], t.continues
                while k:
                    pieces.insert(0, by_key[k].text)
                    k = by_key[k].continues
                newer = next((n for n in turns[i + 1:] if n.root == t.root and n.speaker != "me" and filtered(n) is None), None)
                on_screen, used = _cards_in_view(calls, turns, i)
                tail = AP.answer_tail(pieces, t.lang, arm.call_type, on_screen=on_screen, last_used=used)
                rec |= await run_call(client, request(transcript, tail), arm.call_type, newer.close - t.close if newer else None)
                rec |= {"pieces": len(pieces), "question": " ".join(pieces), "on_screen": on_screen,
                        "context": [turn_block_text(x) for x in transcript[-CONTEXT_TURNS:]]}
                if not rec["usage"] and rec["cancelled"] and calls:
                    # closed before the first byte: the input is billed all the same, and was about that of the call before
                    rec["usage"], rec["usage_estimated"] = {**calls[-1]["usage"], "output_tokens": 0}, True
                    rec["cost_usd"] = round(cost_usd(arm.model, rec["usage"]), 6)
                budget.spend(rec["cost_usd"])
                calls.append(rec)
                failures = failures + 1 if rec["error"] else 0
            sink(rec)
            out.append(rec)
            if failures >= MAX_ERRORS_IN_A_ROW:
                print(f"{arm.name}: stopped after {failures} failed calls in a row ({rec['error']})", file=sys.stderr)
                break
        transcript.append(Turn(t.key, t.speaker, t.text))
    return out


# ------------------------------------------------------------------------------------------------ measures
def wilson(k: int, n: int) -> tuple[float, float] | None:
    """95 % interval of a share."""
    if not n:
        return None
    z, p = 1.96, k / n
    mid, half = p + z * z / (2 * n), z * math.sqrt(p * (1 - p) / n + z * z / (4 * n * n))
    return max(0.0, (mid - half) / (1 + z * z / n)), min(1.0, (mid + half) / (1 + z * z / n))


def poisson(k: int) -> tuple[float, float]:
    """95 % interval of a count (Byar's approximation)."""
    lo = k * (1 - 1 / (9 * k) - 1.96 / (3 * math.sqrt(k))) ** 3 if k else 0.0
    j = k + 1
    return lo, j * (1 - 1 / (9 * j) + 1.96 / (3 * math.sqrt(j))) ** 3


def _dist(vals: list[float]) -> dict:
    return {"n": len(vals), "p50": pct(vals, 0.5), "p90": pct(vals, 0.9), "max": max(vals) if vals else None}


def _norm(s: str) -> str:
    return " ".join(_WORD.findall(s.lower()))


def utterances(calls: list[dict]) -> dict:
    """What restarts do to the header: per utterance the time from the first ASK to the first SAY line, header changes, and headers
    taken back because the longer text turned out to ask nothing."""
    by_root: dict[str, list[dict]] = {}
    for c in calls:
        by_root.setdefault(c["root"], []).append(c)
    wait, changes, withdrawn = [], 0, []
    for group in by_root.values():
        header = None            # (text, time) of the header that is up without a SAY line
        since = None
        for c in group:
            if c["ask"] and c["verdict"] == "ask":
                at = c["close"] + c["ms"]["ask"] / 1000
                if header is not None and _norm(header) != _norm(c["ask"]):
                    changes += 1
                header, since = c["ask"], at if since is None else since
            elif header is not None and c["verdict"] in ("skip", "maybe"):
                withdrawn.append(c["turn"])
                header = since = None
            if c["say"]:
                if since is not None:
                    wait.append(c["close"] + c["ms"]["say"] / 1000 - since)
                header = since = None
            elif not c["cancelled"]:
                header = since = None
    return {"ask_to_say_s": _dist(wait), "header_changes": changes, "ask_withdrawn": withdrawn}


def hedge(first: list[dict], second: list[dict]) -> list[dict]:
    """Time to a complete SAY line if a second request had been started, computed from two finished runs. The second request starts
    when the first line is not complete at T, or when text stops for STALL_S before the SAY line. Its answer counts only when it
    has a SAY line: without one the first request's own time stands, and if that failed too the turn took forever (`unrescued`).
    Left out are turns the first run cancelled or decided without a SAY line, and turns the second run never reached."""
    other = {c["turn"]: c["ms"]["say"] / 1000 if c["say"] else math.inf for c in second}
    pairs = [(c, other[c["turn"]]) for c in first
             if c["turn"] in other and not c["cancelled"] and not c["nofact"] and (c["error"] or c["verdict"] in ("ask", None))]
    rows = []
    for T in HEDGE_AT_S:
        eff, started = [], 0
        for c, b in pairs:
            a = c["ms"]["say"] / 1000 if c["say"] else math.inf
            starts = []
            if c["ms"].get("first_line", math.inf) / 1000 > T:
                starts.append(T)
            stops = [*c["text_s"], a]
            starts += [x + STALL_S for x, y in zip(stops, stops[1:]) if y - x > STALL_S][:1]
            at = min(starts, default=math.inf)
            started += at < a
            eff.append(min(a, at + b))
        # not pct() for the median: it interpolates, which gives NaN next to an infinite time
        rows.append({"at_s": T, "pairs": len(pairs), "started": started, "unrescued": eff.count(math.inf),
                     "p50": statistics.median(eff) if eff else None, "p90": pct(eff, 0.9)})
    return rows


_ABOUT_THE_QUESTION = re.compile(r"\b(?:the question is|the other side|(?:they|he|she) (?:is|are) asking)\b", re.IGNORECASE)


def line_problems(c: dict, ask_words: int) -> list[str]:
    """Defects of a card that can be seen without judging its content."""
    card = _card(c)
    card.add = c["add"]
    out = AP.size_problems(card, ask_words)
    lines = [c["say"], *c["points"]] if c["say"] else []
    if any(is_meta(x) or _ABOUT_THE_QUESTION.search(x) for x in lines):
        out.append("comment")
    if OWNER.named and any(re.search(rf"\b{re.escape(OWNER.display_name.split()[0])}\b", x) for x in lines):
        out.append("third_person")
    return out + (["no_source"] if lines and not any(c["refs"]) else []) + (["dropped_line"] if c["dropped"] else [])


@dataclass
class Labels:
    wanted: dict[str, bool] = field(default_factory=dict)      # turn id -> did it want a reply
    complete: bool = False                                     # every other turn of the session was read and wants none


def load_labels(cfg: dict, session: str) -> Labels:
    out = Labels(complete=session in (cfg.get("labels_complete") or []))
    for path in cfg.get("labels") or []:
        with open(path, encoding="utf-8", newline="") as f:
            for r in csv.DictReader(f):
                if r["session"] == session:
                    out.wanted[r["turn"]] = r["reply_wanted"].strip().lower() == "yes"
    for path in cfg.get("labels_silent") or []:
        with open(path, encoding="utf-8", newline="") as f:
            for r in csv.DictReader(f):
                if r["session"] == session:
                    out.wanted[r["turn"]] = True
    return out


def score(recs: list[dict], labels: Labels, hours: float) -> dict:
    """Unwanted cards per call hour and what became of the turns that wanted a reply. A wanted turn is answered by the first card on
    it or on a later piece of the same utterance, and that card is then not counted as unwanted. A header alone is no answer: it takes
    a SAY or a NOFACT line."""
    turns = [r for r in recs if "turn" in r]
    taken: set[str] = set()
    ends = {"ask": 0, "maybe": 0, "skip": 0, "filtered": 0, "failed": 0}
    missed = []
    for i, r in enumerate(turns):
        if not labels.wanted.get(r["turn"]):
            continue
        same = [x for x in turns[i:] if x["root"] == r["root"]]
        hit = next((x for x in same if (x.get("say") or x.get("nofact")) and x["turn"] not in taken), None)
        if hit:
            taken.add(hit["turn"])
            end = "ask"
        elif any(x.get("verdict") == "maybe" for x in same):
            end = "maybe"
        else:
            last = [x for x in same if not x["filtered"]][-1:]       # what the longest version of the utterance came to
            end = "filtered" if not last else "skip" if last[0]["verdict"] == "skip" else "failed"
        ends[end] += 1
        if end != "ask":
            missed.append(r["turn"])
    unwanted, unlabelled = [], []
    for r in turns:
        if r.get("say") and r["turn"] not in taken and not labels.wanted.get(r["turn"]):
            (unwanted if labels.complete or r["turn"] in labels.wanted else unlabelled).append(r["turn"])
    n = sum(ends.values())
    lo, hi = poisson(len(unwanted))
    return {"wanted": n, "ends": ends, "answered_share": ends["ask"] / n if n else None, "answered_ci": wilson(ends["ask"], n),
            "missed": missed, "unwanted": len(unwanted), "unwanted_turns": unwanted, "unlabelled_cards": len(unlabelled),
            "unwanted_per_hour": len(unwanted) / hours if hours else None, "unwanted_per_hour_ci": [lo / hours, hi / hours] if hours else None}


def covered_hours(turns: list[SessionTurn], recs: list[dict]) -> float:
    """Length of the replayed part of the call."""
    keys = [r["turn"] for r in recs if "turn" in r]
    if not keys:
        return 0.0
    order = [t.key for t in turns]
    a, b = order.index(keys[0]), order.index(keys[-1])
    return call_hours(turns if (a, b) == (0, len(turns) - 1) else turns[a:b + 1])


def summarise(arm: Arm, recs: list[dict], labels: Labels) -> dict:
    turns = load_session(arm.session)
    calls = [r for r in recs if "ms" in r]
    done = [c for c in calls if not c["cancelled"]]
    cards = [c for c in done if c["say"]]
    hours, full_hours = covered_hours(turns, recs), call_hours(turns)
    eligible = sum(1 for t in turns if t.speaker != "me" and filtered(t) is None)
    spent = sum(r.get("cost_usd", 0) for r in recs)
    problems: dict[str, int] = {}
    for c in cards:
        for p in line_problems(c, arm.ask_words):
            problems[p] = problems.get(p, 0) + 1
    size = [AP.words(c["say"]) + sum(AP.words(p) for p in c["points"]) for c in cards]
    return {
        "arm": arm.name, "session": arm.session.name, "call_type": arm.call_type, "model": arm.model,
        "remote_turns": sum("turn" in r for r in recs), "filtered": sum(bool(r.get("filtered")) for r in recs), "calls": len(calls),
        "cancelled": sum(c["cancelled"] for c in calls), "errors": [c["error"] for c in calls if c["error"]],
        "malformed": sum(c["malformed"] for c in calls), "cut_at_max_tokens": sum(c["stop_reason"] == "max_tokens" for c in calls),
        "verdicts": {v: sum(c["verdict"] == v for c in done) for v in ("ask", "maybe", "skip")},
        "cards": len(cards), "nofact": sum(c["nofact"] for c in done), "thinking_share": sum(c["thinking"] for c in calls) / len(calls) if calls else None,
        "ms": {k: _dist([c["ms"][k] for c in done if k in c["ms"]]) for k in ("first_text", "first_line", "ask", "say", "end")},
        "utterances": utterances(calls), "words": _dist(size), "problems": problems,
        "tokens": {k: sum(r.get("usage", {}).get(k, 0) for r in recs)
                   for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens")},
        "cost_usd": round(spent, 4), "hours": hours, "cost_per_hour": spent / hours if hours else None,
        # from a short run: its cost per call times the calls of the whole session (the transcript still grows, so this is low)
        "cost_per_hour_full_call": spent / len(calls) * eligible / full_hours if calls and full_hours else None,
        "score": score(recs, labels, hours) if labels.wanted else None,
    }


def baseline(session: Path, labels: Labels) -> dict:
    """The same score for what the recorded call really showed (`card_done` events), without any model call."""
    turns = load_session(session)
    shown = {e.get("turn") for e in _rows(session / "events.jsonl") if e.get("ev") == "card_done" and (e.get("say") or e.get("points"))
             and e.get("kind") != "ack" and e.get("tier") in ("S", "F", "D")}
    recs = [{"turn": t.key, "root": t.root, "filtered": None, "cancelled": False, "verdict": "ask" if t.key in shown else "skip",
             "say": "shown" if t.key in shown else ""} for t in turns if t.speaker != "me"]
    return {"arm": "recorded", "session": session.name, "cards": sum(bool(r["say"]) for r in recs), "hours": call_hours(turns),
            "score": score(recs, labels, call_hours(turns))}


# ------------------------------------------------------------------------------------------------ output
def _n(x: float | None, f: str = ".2f") -> str:
    return "-" if x is None else "never" if x == math.inf else format(x, f)


def print_score(s: dict | None) -> None:
    if not s:
        return
    ci, r = s["answered_ci"], s["unwanted_per_hour_ci"]
    print(f"  labels: answered {s['ends']['ask']}/{s['wanted']}" + (f" ({100 * ci[0]:.0f}-{100 * ci[1]:.0f} %)" if ci else "")
          + ", else " + " ".join(f"{k} {v}" for k, v in s["ends"].items() if k != "ask")
          + f" | unwanted {s['unwanted']} = {_n(s['unwanted_per_hour'], '.1f')}/h" + (f" ({r[0]:.1f}-{r[1]:.1f})" if r else "")
          + (f" | cards on unlabelled turns {s['unlabelled_cards']}" if s["unlabelled_cards"] else ""))


def print_summary(s: dict) -> None:
    v, u, t = s["verdicts"], s["utterances"], s["tokens"]
    print(f"{s['arm']} | {s['model']} | {s['call_type']}\n  turns {s['remote_turns']}, filtered {s['filtered']}, calls {s['calls']}, cancelled "
          f"{s['cancelled']}, errors {len(s['errors'])}, malformed {s['malformed']}\n  ASK {v['ask']} MAYBE {v['maybe']} SKIP {v['skip']} | "
          f"cards {s['cards']}, NOFACT {s['nofact']}, words p50 {_n(s['words']['p50'], '.0f')} | thinking {_n(s['thinking_share'])}")
    print("  ms p50/p90: " + ", ".join(f"{k} {_n(d['p50'], '.0f')}/{_n(d['p90'], '.0f')}" for k, d in s["ms"].items()))
    print(f"  header changes {u['header_changes']}, withdrawn {len(u['ask_withdrawn'])}, first ASK to SAY p50 {_n(u['ask_to_say_s']['p50'])} s")
    print(f"  tokens: uncached {t['input_tokens']}, cache read {t['cache_read_input_tokens']}, cache write {t['cache_creation_input_tokens']}, "
          f"output {t['output_tokens']}\n  ${s['cost_usd']:.4f} gross list price, ${_n(s['cost_per_hour'])}/h replayed, "
          f"${_n(s['cost_per_hour_full_call'])}/h extrapolated to the whole call")
    if s["problems"]:
        print("  cards with: " + ", ".join(f"{k} {n}" for k, n in sorted(s["problems"].items())))
    print_score(s["score"])


def _write_json(path: Path, obj: object) -> None:
    path.write_text(json.dumps(obj, indent=2, ensure_ascii=False, default=str) + "\n", encoding="utf-8")


async def run_arms(arms: list[Arm], cfg: dict, out: Path, client, budget: Budget, max_calls: int | None) -> dict:
    files = {a.name: out / f"{a.name}.jsonl" for a in arms}
    if old := [p.name for p in files.values() if p.exists()]:
        raise ConfigError(f"{out} already holds {', '.join(old)}; results are never overwritten, choose another folder")
    runs: dict[str, list[dict]] = {}
    summaries = []
    try:
        for a in arms:
            if budget.left <= 0:
                print(f"{a.name}: not run, the budget is used up", file=sys.stderr)
                continue
            with open(files[a.name], "x", encoding="utf-8") as f:
                def sink(rec: dict, f=f) -> None:
                    f.write(json.dumps(rec, ensure_ascii=False) + "\n")
                    f.flush()
                runs[a.name] = await replay(a, client, budget, sink, max_calls)
            summaries.append(summarise(a, runs[a.name], load_labels(cfg, a.session.name)))
            print_summary(summaries[-1])
    finally:
        await client.aclose()
    result = {"dry_run": client.dry, "arms": summaries, "hedge": {}}
    for x, y in cfg.get("hedge") or []:
        if x in runs and y in runs:
            rows = hedge([r for r in runs[x] if "ms" in r], [r for r in runs[y] if "ms" in r])
            result["hedge"][f"{x} + {y}"] = [{k: None if v == math.inf else v for k, v in r.items()} for r in rows]     # JSON has no infinity
            print(f"hedge {x} + {y} ({rows[0]['pairs']} pairs, {rows[0]['unrescued']} without a SAY from either): " + ", ".join(
                f"{r['at_s']} s -> {_n(r['p50'])}/{_n(r['p90'])} ({r['started']})" for r in rows))
    _write_json(out / "summary.json", result)
    return result


def judge_runs(arms: list[Arm], out: Path, client, budget: Budget, seed: int = 0) -> dict:
    """Blind judge over the cards of finished runs. The judge sees shuffled cards without arm or model name."""
    import judge as J

    path = out / "judge.jsonl"
    if path.exists():
        raise ConfigError(f"{path.name} exists already; results are never overwritten")
    groups: dict[Path, list[tuple[str, dict]]] = {}
    for a in arms:
        groups.setdefault(a.pack, []).extend((a.name, r) for r in _rows(out / f"{a.name}.jsonl") if r.get("say") and not r["cancelled"])
    if not any(groups.values()):
        raise ConfigError(f"{out}: no cards to judge; run the arms first")
    rows: list[dict] = []
    failed = 0
    with open(path, "x", encoding="utf-8") as f:
        for pack, cards in groups.items():
            about = pack / "about.md"
            material = AP.answer_pack((pack / "pack.md").read_text(encoding="utf-8")) + (about.read_text(encoding="utf-8") if about.is_file() else "")
            for batch in J.shuffled_batches(cards, JUDGE_BATCH, seed):
                if budget.left <= 0:
                    print("judge: budget used up", file=sys.stderr)
                    break
                items = [{"i": n, "context": r["context"], "question": r["question"], "card": [f"SAY: {r['say']}", *(f"- {p}" for p in r["points"])]}
                         for n, (_, r) in enumerate(batch, 1)]
                try:
                    verdicts, usd = J.judge_cards(material, items, client)
                except J.JudgeError as e:
                    failed += len(batch)
                    budget.spend(e.cost)
                    print(f"judge: {e}", file=sys.stderr)
                    continue
                budget.spend(usd)
                for (name, r), v in zip(batch, verdicts):
                    rows.append({"arm": name, "turn": r["turn"], **v})
                    f.write(json.dumps(rows[-1], ensure_ascii=False) + "\n")
                f.flush()
    result: dict = {"unjudged": failed, "arms": {}}
    for a in arms:
        for label, follow in (("questions", False), ("follow_ups", True)):
            mine = [r for r in rows if r["arm"] == a.name and r["follow_up"] is follow]
            result["arms"].setdefault(a.name, {})[label] = {"n": len(mine), **{k: sum(r[k] for r in mine) for k in J.CARD_CHECKS}}
            print(f"{a.name} {label}: n {len(mine)}, " + ", ".join(f"{k} {sum(r[k] for r in mine)}" for k in J.CARD_CHECKS))
    _write_json(out / "judge-summary.json", result)
    return result


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=(__doc__ or "").split("\n")[0])
    ap.add_argument("--config", type=Path, required=True)
    ap.add_argument("--out", type=Path, help="private folder for the results")
    ap.add_argument("--arm", action="append", help="run only this arm (repeatable; name or name#n)")
    ap.add_argument("--turns", type=int, help="at most this many calls per arm")
    ap.add_argument("--judge", action="store_true", help="judge the cards in --out instead of replaying")
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--dry-run", action="store_true", help="fake answers: no network, no key, no cost")
    mode.add_argument("--live", action="store_true", help="paid calls to the direct API; needs --budget-usd")
    mode.add_argument("--baseline", action="store_true", help="score what the recorded call showed; no calls")
    ap.add_argument("--budget-usd", type=float, help="stop before the next call once this much is spent (gross list price)")
    a = ap.parse_args(argv)
    arms, cfg = load_config(a.config.expanduser())
    if a.arm:
        arms = [x for x in arms if x.name in a.arm or x.name.split("#")[0] in a.arm]
        if not arms:
            ap.error("--arm matches nothing in the config")
    if a.baseline:
        for session in dict.fromkeys(x.session for x in arms):
            b = baseline(session, load_labels(cfg, session.name))
            print(f"{b['session']}: {b['cards']} cards in {b['hours'] * 60:.0f} min")
            print_score(b["score"])
        return 0
    if a.out is None:
        ap.error("--out is required")
    if a.live and not (a.budget_usd and a.budget_usd > 0):
        ap.error("--live needs --budget-usd")
    out = private_dir(a.out)
    budget = Budget(a.budget_usd if a.live else math.inf)
    if a.dry_run:
        print("DRY RUN: the answers are made up; only the plumbing is real")
    if a.judge:
        import judge as J

        judge_runs(arms, out, None if a.live else J.FakeJudgeClient(), budget)
    else:
        asyncio.run(run_arms(arms, cfg, out, LiveClient() if a.live else FakeClient(), budget, a.turns))
    print(f"results in {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
