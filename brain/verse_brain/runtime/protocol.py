"""JSON-lines IPC with Swift (plan P1-2 interfaces) and the session-folder reader.

Brain -> Swift events are written one per line and flushed after every line. Extra keys beyond the plan's
schema are additive (e.g. `id`/`tier` on metric events, `turn_id`/`id` on status events).
"""

from __future__ import annotations

import json
import re
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import IO, TYPE_CHECKING, Callable

if TYPE_CHECKING:
    from .call import CallDirectives

# The version of this contract. `start` carries the app's number and `ready` the brain's; two different ones never start a call. It changes only
# when an older partner would misread a message, not for a new field or a new message. VerseTurns/Wire.swift has the same number.
PROTOCOL = 1

IN_TYPES = {"start", "partial", "turn", "bank_hit", "control"}
# Runs, additive. `run` is the key of one recording: the transcript's `run_start` with three decimals, as a string. Swift -> brain:
# `control{action:"run",run}` as soon as the call is heard (the brain is started before that), and `start.run` for a brain restarted in the
# same call. Brain -> Swift: `ready` gains `protocol` and `release` (the commit of the installed pair, null in a checkout).
# `shown{card_id,turn_id,words,points,body_height,ms_since_turn_end,reason,me_active,say_words_said,ms_since_read,reading_line}` (Swift ->
# brain): what became visible on the island. The brain only writes it to events.jsonl. Numbers and short names (`shown_fields`), never text.
IN_TYPES |= {"shown"}
# `turn_amend{turn_id,text}` (Swift -> brain), additive: the text of a turn that was already sent, completed (a late "?", the rest of a cut
# word). It corrects the transcript and starts nothing.
IN_TYPES |= {"turn_amend"}
SHOWN_NUMBERS = ("words", "points", "body_height", "ms_since_turn_end", "say_words_said", "ms_since_read")
SHOWN_NAMES = ("card_id", "turn_id", "reason", "reading_line")
_NAME = re.compile(r"[\w.:-]{1,40}")
# Anytime calls (docs/specs/2026-10-16-verse-anytime-calls-design.md section 3), additive. Swift -> brain: `start` gains `mode`
# ("prepared"|"unprepared"), `route` ("meeting"|"phone"|"room"), `me` ({core,library,facts} paths, or null) and `room_auto`
# ("questions"|"off"); `partial`/`turn` gain an optional `lang` and may carry `speaker:"room"`; `control` gains
# `card_now`, `lang` (with `lang`) and `route` (with `route`, optional `room_auto` and `follow`: the route of the running call
# changed, the session goes on). Brain -> Swift: `notice{kind:"me_conflicts",items}` and `notice{kind:"me_missing"}`,
# `status ready` gains `me:{tokens,built_at}|null`, metric stages `me_retrieval` and `card_now`.
# Kind of call, additive. The type is in the session's call.json (runtime/call.py), read at `start`. Swift -> brain:
# `control{action:"call_type",call_type:"interview"|"work"|"private"}`: he chose or changed it in the running call. The brain reads the
# session folder again (an unprepared call that became an interview just got the standing prep) and answers with the metric stage
# `call_type`, which carries the same `call_type`, `me` and `notes` as `ready`. Brain -> Swift: `ready` gains `call_type` (null: not
# chosen yet), `notes{title,answers}` or null (no prep in this call; title "" is the standing prep), `work_notes` (work.md is loaded) and,
# with `degraded`, `reason`. A remote `turn` may carry `lag_s`, the age of its last word when it was sent: above
# settings.Config.lag_max_s it gets no card by itself.
# AUTO language (owner decisions 7 and 8, runtime/lang.py), additive. Swift -> brain: `start.lang_auto` (bool; absent = off: each
# card follows its turn's `lang`, as before), `start.lang_hint` (where the dominant language begins: the session's prepared
# language; absent = `start.lang`) and `control{action:"lang_auto",on}`. In AUTO the cards follow the call's dominant language.
# Brain -> Swift: metric stages `lang_dominant{lang,prev,reason:"start"|"auto_on"|"sustained"}` (turn_id "" or the turn that completed the switch),
# `answer_lang{turn_id,lang,dominant}` (the language that turn's cards are written in, sent when it changes) and `lang_auto{on,lang}`.
# Live controls on the answer card, additive. Swift -> brain: `control{action:"regenerate",turn,question?,lang?,reset?,avoid?}`
# (answer the question of turn `turn` again at once, on a new `now-<n>` turn; `lang` the language to write it in, `reset` true
# also resets the dominant language to `lang`, `avoid` the SAY line on screen that the new answer must not repeat) and
# `card_mark{card,mark:"good"|"bad"|"cleared",turn?,question?}` (the owner's mark on the card on screen; the brain only writes it
# to events.jsonl as `card_mark`, read by persona/rows.py `read_marks`). Brain -> Swift: metric stages
# `regenerate{turn_id:<new>,of,lang,reset,question}`, `regenerate_done{turn_id,id}`, `regenerate_busy{of}` (one is already in
# flight: ignored) and `regenerate_empty{of}`; `lang_dominant` gains reason "regenerate". Every `lang_dominant` also carries
# `majority` (the language of most of the other side's substantive speech so far, runtime/lang.py), and `lang_majority{lang,prev}`
# is sent when that changes on its own: regenerate targets the majority language, not the current answer language.
IN_TYPES |= {"card_mark"}
MARKS = {"good", "bad", "cleared"}
LANGS = {"en", "it", "tr"}
# The two answer routes. protocol/messages.json describes every message that depends on them: `card` and `answer_route` (brain -> Swift),
# `start.answer_route` and `control{action:"answer_route",answer_route}` (Swift -> brain), `capabilities`, `answer_route`, `api_route` and
# `route_reason` on `ready`. On "single" (runtime/answer_route.py) no `delta`, `select`, `covered`, `follow` or `opener_status` is sent.
ANSWER_ROUTES = ("single", "classic")
REMOTE_SPEAKERS = ("remote", "room")     # the room route's one mic is treated like the remote channel
NOTICE_KINDS = {"me_conflicts", "me_missing"}
# Interview simulation (plan S2, Shared contracts), additive: Swift -> brain `sim_start{session_dir,mode,voice}`,
# `answer{q_id,text,t_start,t_end,words,fillers}`, `control{action: skip|repeat|end}`, `spoken{id}`. The first
# message of a process decides its mode (runtime/__main__.py); the meeting Brain ignores the sim types.
SIM_IN_TYPES = {"sim_start", "answer", "spoken"}
SIM_CONTROL_ACTIONS = {"skip", "repeat", "end"}
# Follow my answer (docs/specs/2026-10-16-verse-follow-my-answer-design.md section 3), additive. Swift -> brain: `start.follow`
# (bool; absent = off) and `partial{speaker:"me"}` (the text of the owner's turn so far, cumulative like the remote partials).
# Brain -> Swift: `follow{turn_id,reason:"diverged"|"refresh",card_id}` followed by `delta{id=card_id,card_id,tier:"C"}`;
# `covered{turn_id,card_id,point}` (card_id "orig-<turn_id>" for the original F/S card, the C call id for a follow card;
# point = 0-based index among the card's "- " lines; D points are not counted); metric stages `follow_diverged`,
# `follow_card`, `follow_refresh`, `follow_covered`, `follow_end`.
FOLLOW_OUT_TYPES = {"follow", "covered"}

# Brain -> Swift in a sim: `say{id,text,final}`, `listen{q_id}`, `coach{q_id,lines}`, `sim_progress{q_index,q_total}`
# (q_index is 1-based), `sim_report{path}`, plus `status` and `metric` as in meetings.
SIM_OUT_TYPES = {"say", "say_prefetch", "listen", "coach", "sim_progress", "sim_report"}
IN_TYPES |= SIM_IN_TYPES
# `turn.kind` (Swift VerseTurns): optional, absent from older senders. Anything else is treated as absent.
TURN_KINDS = {"question", "statement", "fragment"}
# Utterance assembly, additive. Swift -> brain: a remote `turn` may carry `continues` (the id of the previous remote turn this one
# continues: one spoken utterance split into pieces) and `closed_by` (why Swift closed it: quiet | gap | me | me_hold | flush).
# Absent or unknown values mean the behaviour of older senders. On `continues` the brain answers the joined text of the chain
# and discards the previous piece's unfinished calls (engine `_on_turn`). Brain -> Swift: a `delta` of a statement
# acknowledgement line carries `ack: true` (absent on every other delta); events.jsonl logs it as `card{kind:"ack"}`.
# A remote `partial` may carry the same `continues` (same meaning as on its `turn`: the id of the earlier remote turn this still
# open piece continues; absent = not a continuation). The paraphrase matcher does not score the partials of such a piece (its own
# few words carry none of the question it continues); the final pass scores the joined text when the turn closes. The brain
# logs that once per turn as events.jsonl `embed_skip{turn,reason:"continues",of}`.
# Bank matcher decisions in events.jsonl (engine `_on_embed_result`), one line per evaluated job (a partial, or the final pass of a
# closed turn): `embed{turn,final,lang,words,ms,lanes,hit?,lane?,outcome?}`. `lanes` is a list, one object per scored text:
# `{lane:"whole"|"clause"|"head", at, words, top, s1, second, s2, support, isolation, gate, hit?}`, where `at` is the word index in
# the job's text where the lane's text starts (0 for the whole text), `top`/`second` the two best entries and `s1`/`s2` their
# cosines, `support` the top entry's second-best phrase, `isolation` top-1 minus the 4th-best entry, `gate` the first gate that
# rejected the lane ("threshold" | "margin" | "support" | "isolation"; "ok" when all passed, "empty" for an empty bank) and `hit`
# the bank id that lane hit with on this job. `hit` / `lane` on the event: the id shown and the lane it came from; `outcome`: why
# the job decided nothing ("ngram_hit", "newer_turn", "fragment", "for_others", "unknown_turn"; absent when it was decided).
# Heads (`lane:"head"`) are scored on final passes only. eval/rescore_bank.py --events re-decides a call from these lines.
# A statement probe whose `KIND: question` came for a turn with too few content words (Config.probe_question_min_content_words) is
# logged as `probe{verdict:"statement",demoted:true,content_words}` and shows nothing. An S call left out at the endpoint because its
# input does not cover the final text (engine `s_covers`, Config.s_keep_max_edit_share) is `call_dropped{tier:"S",reason:"s_uncovered"}`.
# A tail (`call_dropped{reason:"tail"}`) carries `why`: "no_new_content" | "anaphoric_ask" | "statement_no_cue" (engine
# `tail_reason`).
TURN_CLOSED_BY = {"quiet", "gap", "me", "me_hold", "flush"}
STATUS_STATES = {"warming", "ready", "offline", "rate_limited", "credit_exhausted", "refusal", "error"}
# Ask this meeting (docs/specs/2026-10-20-verse-five-features-design.md 3.2), additive. A process whose first message is `ask_start`
# is the chat runtime of one past session (runtime/ask.py). Swift -> brain: `ask_start{session_dir,owner_name,title,date,me,transcript,
# model}`, `ask{id,text,model}`, `control{action: cancel|stop|reset}`. Brain -> Swift: `status` (warming, ready with `context`),
# `ask_delta{id,q,text}`, `ask_done{id,q,model,usage,cost_usd,ms_first_token,ms_total,citations,stop_reason,cost_estimated}`,
# `ask_error{id,q,kind,message,retry_after}`. The meeting Brain ignores the ask types.
ASK_IN_TYPES = {"ask_start", "ask"}
ASK_OUT_TYPES = {"ask_delta", "ask_done", "ask_error"}
ASK_CONTROL_ACTIONS = {"cancel", "stop", "reset"}
ASK_MODELS = ("haiku", "sonnet", "opus")
ASK_ERROR_KINDS = {"credit_exhausted", "offline", "rate_limited", "overloaded", "auth", "refusal", "bad_request", "error"}
IN_TYPES |= ASK_IN_TYPES
# Memory index (docs/specs/2026-10-21-verse-memory-package-design.md 3.3), additive. A process whose first message is
# `memory_index_start{db,embed}` is the short-lived writer of the memory index (memory/indexer.py). Swift -> brain: `sync{sessions:
# [{name,fp,labels}]}`, `put{name,dir,fp,title,date,kind,lang,labels,rows}`, `drop{names}`, `end`. Brain -> Swift: `status` (ready with
# `context{sessions,chunks,vectors,embed}`, busy, done), `sync_plan{need,dropped,relabelled}`, `put_done{name,key,chunks,ms}`,
# `embed_progress{done,total}`, `index_error{name,kind,message}`. The meeting Brain ignores these types.
MEMORY_INDEX_IN_TYPES = {"memory_index_start", "sync", "put", "drop", "end"}
MEMORY_INDEX_OUT_TYPES = {"sync_plan", "put_done", "embed_progress", "index_error"}
MEMORY_INDEX_STATES = {"ready", "busy", "done"}
INDEX_ERROR_KINDS = {"unreadable", "bad_request", "db"}
IN_TYPES |= MEMORY_INDEX_IN_TYPES
# Memory Ask and the brief (spec 3.4, 3.5), additive. A process whose first message is `memory_ask_start{db,chat,owner_name,me,scope,model}`
# runs runtime/memory_ask.py (then `ask`, `control` as in Ask this meeting; `ask_done.citations` are objects); one whose first message is
# `brief_start{db,owner_name,entity,sessions,upcoming,lang,out,session_out,model}` runs memory/brief.py: one request, `brief_done{path,
# cost_usd,usage,points,dropped_uncited,ms_total}` or `brief_error{kind,message,retry_after}`, then the process ends.
MEMORY_ASK_IN_TYPES = {"memory_ask_start", "brief_start"}
BRIEF_OUT_TYPES = {"brief_done", "brief_error"}
BRIEF_ERROR_KINDS = ASK_ERROR_KINDS | {"no_sessions"}
IN_TYPES |= MEMORY_ASK_IN_TYPES
# The master persona (verse_brain/persona/runtime.py), additive. A process whose first message is `persona_start{action,session_dir,
# sessions_root,persona_dir,state,me,compile,compile_out,general_core,force,budget_usd,owner_name}` runs one persona action and
# ends: `status` (warming; ready with `context` before the model request), then `persona_done{...}` or `persona_error{kind,message,
# retry_after?,session?}`. Never sent during a call.
PERSONA_IN_TYPES = {"persona_start"}
PERSONA_OUT_TYPES = {"persona_done", "persona_error"}
PERSONA_ACTIONS = {"update", "compile", "import_general", "status", "resolve"}
# The actions that never call the model: the process starts them without reading the Keychain.
PERSONA_LOCAL_ACTIONS = {"compile", "import_general", "status", "resolve"}
PERSONA_ERROR_KINDS = ASK_ERROR_KINDS | {"off", "guard", "busy", "budget", "excluded", "no_session", "bad_output", "empty",
                                         "already_imported"}
IN_TYPES |= PERSONA_IN_TYPES
# History replay (brain restart mid-call), additive. When Swift's supervisor (app/Sources/VerseTurns/VerseRunner.swift) restarts a
# brain that crashed during a call, the new process starts with an empty transcript. Once it reports ready, Swift sends the call's
# finalized turns so far in one line: `history{turns:[{turn_id,speaker,text,t_audio_end?,addressee?,kind?,lang?}, ...]}`, oldest
# first, before any live line (a question re-sent to the restarted brain may come between two `history` lines, which keeps the
# transcript in spoken order). `speaker` is "remote" | "me" | "room". The brain appends them to its transcript and fires nothing
# for them (engine.Brain.on_history). Both sides keep the newest HISTORY_MAX_TURNS turns within HISTORY_MAX_CHARS characters of
# text: about 60k tokens, a few hours of talk, well under the context the brain gives a whole transcript elsewhere
# (settings.ASK_CONTEXT_MAX_TOKENS) and far under the 4 MiB stdin line limit (runtime/__main__.py).
HISTORY_IN_TYPES = {"history"}
HISTORY_MAX_TURNS = 600
HISTORY_MAX_CHARS = 240_000
HISTORY_SPEAKERS = {"remote", "me", "room"}
ADDRESSEES = {"me", "other", "unknown"}
IN_TYPES |= HISTORY_IN_TYPES
# Live nudges (docs/specs/2026-11-27-live-nudges-plan.md; runtime/nudges.py, engine tier K), additive. No change to `start` or to
# any Swift -> brain message: a session folder with a `nudges.jsonl` (prep/nudges.py) turns them on, VERSE_NUDGES=0 keeps them off.
# Brain -> Swift: `nudge{id,title,lines,turn_id,ttl_s}` (a prepared suggestion whose moment has come, shown verbatim: `lines` are
# the note's `Say` lines, `turn_id` the final turn that triggered it, a string like every turn id, `ttl_s` its lifetime in seconds,
# 25) and `nudge_clear{id}` (take that nudge down now: its `Until: number` condition was met). A nudge never replaces or delays a
# card and never enters answer history. Metric stages: tier "K" on the usual call stages, and `nudge_error{where,reason}` once when
# an error turned nudges off for the session. Older apps ignore both types.
NUDGE_OUT_TYPES = {"nudge", "nudge_clear"}


class Emitter:
    """Writes events to a text stream, one JSON object per line, flushed per line."""

    def __init__(self, out: IO[str] | None = None, tap: Callable[[dict], None] | None = None) -> None:
        self._out = out if out is not None else sys.stdout
        self._tap = tap

    def emit(self, ev: dict) -> None:
        if self._tap is not None:
            self._tap(ev)
        self._out.write(json.dumps(ev, ensure_ascii=False, separators=(",", ":")) + "\n")
        self._out.flush()

    # helpers
    def delta(self, id: str, turn_id: str, tier: str, text: str, line_done: bool, card_id: str | None = None,
              ack: bool = False) -> dict:
        ev = {"type": "delta", "id": id, "turn_id": turn_id, "tier": tier, "text": text, "line_done": line_done}
        if card_id is not None:       # tier C: the follow card this text belongs to (equal to `id`)
            ev["card_id"] = card_id
        if ack:                       # a statement acknowledgement line: not an answer card
            ev["ack"] = True
        return ev

    def status(self, state: str, message: str = "", **extra) -> None:
        assert state in STATUS_STATES, state
        self.emit({"type": "status", "state": state, "message": message, **extra})

    def notice(self, kind: str, **extra) -> None:
        assert kind in NOTICE_KINDS, kind
        self.emit({"type": "notice", "kind": kind, **extra})

    def metric(self, turn_id: str, stage: str, t: float | None = None, **extra) -> None:
        self.emit({"type": "metric", "turn_id": turn_id, "stage": stage, "t": time.time() if t is None else t, **extra})


class ListEmitter(Emitter):
    """Test emitter: keeps events (with a monotonic receive time) instead of writing them."""

    def __init__(self) -> None:
        self.events: list[dict] = []
        self.times: list[float] = []

    def emit(self, ev: dict) -> None:
        self.events.append(ev)
        self.times.append(time.monotonic())

    def of(self, type_: str, **match) -> list[dict]:
        return [e for e in self.events if e["type"] == type_ and all(e.get(k) == v for k, v in match.items())]


def release_of(package: Path) -> str | None:
    """The commit of the pair this brain was installed with (app/scripts/release.sh keeps RELEASE.json beside `brain/`); None in a checkout."""
    try:
        sha = json.loads((package.parent.parent / "RELEASE.json").read_text(encoding="utf-8")).get("sha")
    except (OSError, ValueError, AttributeError):
        return None
    return sha if isinstance(sha, str) else None


RELEASE = release_of(Path(__file__).resolve().parents[1])


def shown_fields(msg: dict) -> dict:
    """The fields of a `shown` message that may be logged: a value that is not a number, a yes or no, or a short name is left out."""
    out = {k: msg[k] for k in SHOWN_NUMBERS if _is_number(msg.get(k))}
    out |= {k: msg[k] for k in SHOWN_NAMES if isinstance(msg.get(k), str) and _NAME.fullmatch(msg[k])}
    if isinstance(msg.get("me_active"), bool):
        out["me_active"] = msg["me_active"]
    return out


def msg_lang(msg: dict) -> str | None:
    """The optional `lang` of a partial or turn: "en" | "it" | "tr", or None (use the session's)."""
    v = msg.get("lang")
    return v if isinstance(v, str) and v in LANGS else None


def turn_kind(msg: dict) -> str | None:
    """The `kind` of a `turn` message: "question" | "statement" | "fragment", or None when missing or unknown
    (None keeps the question behaviour)."""
    k = msg.get("kind")
    return k if isinstance(k, str) and k in TURN_KINDS else None


def turn_continues(msg: dict) -> str | None:
    """The `continues` of a `turn` message: the id of the previous remote turn it continues, or None when missing or not a
    non-empty string other than the turn's own id."""
    v = msg.get("continues")
    return v if isinstance(v, str) and v and v != msg.get("turn_id") else None


def turn_closed_by(msg: dict) -> str | None:
    """The `closed_by` of a `turn` message (TURN_CLOSED_BY), or None when missing or unknown."""
    v = msg.get("closed_by")
    return v if isinstance(v, str) and v in TURN_CLOSED_BY else None


def parse_line(line: str) -> dict | None:
    line = line.strip()
    if not line:
        return None
    msg = json.loads(line)
    if not isinstance(msg, dict) or msg.get("type") not in IN_TYPES:
        raise ValueError(f"unknown message type: {msg.get('type') if isinstance(msg, dict) else type(msg).__name__}")
    # The handlers index `turn_id` directly; a line without one is rejected here (logged, skipped) instead of raising later.
    if msg["type"] in TURN_ID_TYPES and not isinstance(msg.get("turn_id"), str):
        raise ValueError(f"{msg['type']} without a string turn_id")
    # A turn's text is stored in the transcript before anything else reads it: a non-string there would break every later request.
    if msg["type"] in ("partial", "turn", "turn_amend") and not isinstance(msg.get("text"), str):
        raise ValueError(f"{msg['type']} without a string text")
    # The speaker is a dict key when the transcript is rendered: an unhashable one would fail every later card and the summary.
    if msg["type"] in ("partial", "turn") and "speaker" in msg and not isinstance(msg["speaker"], str):
        raise ValueError(f"{msg['type']} with a non-string speaker")
    if msg["type"] == "history":
        _check_history(msg)
    return msg


TURN_ID_TYPES = {"partial", "turn", "turn_amend", "bank_hit"}


def _is_number(v: object) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _check_history(msg: dict) -> None:
    """A `history` line is taken whole or not at all: every turn needs a string `turn_id` and `text` and a known `speaker`; the
    optional keys, when present, must have their type (a wrong one would reach the transcript or the event log)."""
    turns = msg.get("turns")
    if not isinstance(turns, list):
        raise ValueError("history without a turns list")
    for i, t in enumerate(turns):
        if not isinstance(t, dict):
            raise ValueError(f"history turn {i} is not an object")
        if not isinstance(t.get("turn_id"), str) or not isinstance(t.get("text"), str):
            raise ValueError(f"history turn {i} without a string turn_id and text")
        if t.get("speaker") not in HISTORY_SPEAKERS:
            raise ValueError(f"history turn {i} with an unknown speaker")
        if "t_audio_end" in t and t["t_audio_end"] is not None and not _is_number(t["t_audio_end"]):
            raise ValueError(f"history turn {i} with a non-numeric t_audio_end")
        for key, allowed in (("addressee", ADDRESSEES), ("kind", TURN_KINDS), ("lang", LANGS)):
            if key in t and t[key] is not None and t[key] not in allowed:
                raise ValueError(f"history turn {i} with an unknown {key}")


def history_turns(msg: dict) -> tuple[list[dict], int]:
    """The turns of a validated `history` line, bounded: the newest HISTORY_MAX_TURNS whose texts add up to at most
    HISTORY_MAX_CHARS characters (oldest first, as sent), and how many older ones were left out."""
    turns: list[dict] = msg["turns"]
    kept: list[dict] = []
    chars = 0
    for t in reversed(turns):
        if len(kept) >= HISTORY_MAX_TURNS or chars + len(t["text"]) > HISTORY_MAX_CHARS:
            break
        kept.append(t)
        chars += len(t["text"])
    kept.reverse()
    return kept, len(turns) - len(kept)


@dataclass
class Session:
    path: Path
    pack: str
    bank: dict[str, dict] = field(default_factory=dict)
    meta: dict = field(default_factory=dict)
    brief: str = ""          # brief.md (memory/brief.py): "PAST MEETINGS WITH <name> ..." for the live model; empty when there is none
    call: "CallDirectives | None" = None   # call.json (runtime/call.py CallDirectives): per-session live-call directives; None when there is none
    # pack.md, all of the prepared note, which the single answer route reads. `pack` is what everything else reads: the shorter
    # pack-classic.md when the prep wrote one, else the same text.
    whole: str = ""

    @property
    def whole_for_model(self) -> str:
        """The whole pack as the single answer route sends it, with the brief when there is one."""
        return self.whole if not self.brief else self.whole.rstrip() + "\n\n" + self.brief

    @property
    def pack_for_model(self) -> str:
        """The pack as the prompt layout receives it: with a brief, the pack and a blank line and the brief block; without one, the
        pack itself (every request byte is what it was)."""
        return self.pack if not self.brief else self.pack.rstrip() + "\n\n" + self.brief


def load_session(session_dir: str | Path) -> Session:
    """Reads the P1-1 session folder contract. Tolerates P1-1's extra meta keys and 1-3 points per entry."""
    p = Path(session_dir).expanduser()
    whole = (p / "pack.md").read_text(encoding="utf-8")
    classic = p / "pack-classic.md"
    pack = classic.read_text(encoding="utf-8") if classic.is_file() else whole
    bank: dict[str, dict] = {}
    bank_file = p / "bank.jsonl"
    if bank_file.exists():
        for ln in bank_file.read_text(encoding="utf-8").splitlines():
            if ln.strip():
                rec = json.loads(ln)
                bank[rec["id"]] = rec
    meta_file = p / "meta.json"
    meta = json.loads(meta_file.read_text(encoding="utf-8")) if meta_file.exists() else {}
    from .call import load_call

    return Session(p, pack, bank, meta, _read_brief(p), load_call(p), whole)


def notes_title(folder: Path) -> str:
    """What the prepared notes of a session are called: the title of its note, else of its calendar event, else the folder name."""
    try:
        with (folder / "note.md").open(encoding="utf-8") as f:
            for ln in f:
                if ln.startswith("# ") and ln[2:].strip():
                    return ln[2:].strip()
    except (OSError, UnicodeDecodeError):
        pass
    try:
        event = json.loads((folder / "event.json").read_text(encoding="utf-8"))
        title = event.get("title") if isinstance(event, dict) else None
    except (OSError, UnicodeDecodeError, ValueError):
        title = None
    return title.strip() if isinstance(title, str) and title.strip() else folder.name


def _read_brief(folder: Path) -> str:
    """`brief.md`, at most BRIEF_PACK_CHARS characters (cut at a whole line); "" when missing or not UTF-8."""
    from .settings import BRIEF_PACK_CHARS

    try:
        text = (folder / "brief.md").read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return ""
    text = text.strip()
    if len(text) > BRIEF_PACK_CHARS:
        text = text[:BRIEF_PACK_CHARS]
        cut = text.rfind("\n")
        text = text[:cut] if cut > 0 else text
    return text.rstrip()
