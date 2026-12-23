"""The brain runtime: speculation (S), fast (F) and deep (D) tiers over one warm transport (plan P1-2).

Output contract towards Swift (in addition to the plan's event list):
- Speculative output is held in the brain. S calls (fired on partials) and an early D call stream into a buffer;
  nothing of theirs reaches Swift until the endpoint (`turn`) confirms them. At `turn` the brain sends
  `select{turn_id,id}` for the S call whose input is closest to the endpoint text, then that call's buffered
  deltas, then the rest live. Every `delta` Swift receives is therefore meant to be shown.
- `BANK:` / `OPENER_*` lines are never sent as text; they become `bank_verdict` / `opener_status` events.
- `metric` events carry wall-clock `t` (time.time(), epoch seconds) plus `id`/`tier` and stage details.
- Turn kind (`turn.kind`, optional; Swift VerseTurns): `fragment` -> nothing is fired or shown for the turn (it stays
  in the transcript). `statement` (addressee me|unknown) -> S output is dropped, no early D; one F "statement probe"
  whose first line is `KIND: question|statement`: only `question` shows anything (the normal F answer, then D); every other
  reply shows nothing, whatever the model writes behind it. `question` or no kind: unchanged.
  A fragment of LONG_FRAGMENT_WORDS or more goes to the statement probe instead. In prepared mode the probe needs
  PREPARED_STATEMENT_MIN_WORDS (shorter statements get nothing).
- Sources the model cites ("(b012)", "(prep:L14)") are taken out of every line before its delta is sent (runtime/lines.py
  `split_refs`); events.jsonl keeps them in `card_done.refs`.
- Utterance assembly (`turn.continues`, runtime/protocol.py): a remote turn that continues the previous remote turn is answered
  on the joined text of the chain; once its first call is launched, the earlier pieces' calls that could still show lines are
  discarded (`_continue_utterance`, `_supersede_pieces`). Each piece keeps its own kind; only a question that has no line on
  screen yet carries over to the piece after it. A continuation of an answer already on screen that adds no real content
  (`adds_content`) launches nothing: `call_dropped{reason:"tail"}` (`_tail_drop`); any other statement or fragment after that
  answer goes to the statement probe by its own words.
- events.jsonl also records the owner's turns (no text), `turn.closed_by`/`continues`, and `call_dropped{reason}` for every
  call whose lines are lost: rate_bucket, sentinel, continues, tail, superseded (speculation not selected, a newer turn), halt.
- Card size (docs/specs/2026-10-29-verse-card-size-and-repeats.md; runtime/size.py). The question text gets a class, `short`
  (small talk, logistics: SAY only, no D, no follow card), `normal` (SAY + 1 or 2 points) or `deep` (longer SAY, the full set).
  The class is a rule in the uncached tail and a point cap applied while the lines are parsed. `Config.card_size` off = old shape.
- F2 incremental summary, lowest priority. Tier R (Haiku, the S/F tuple and cached prefix, lane 1, no hedge) runs
  every `summary_every_turns` finalized turns or `summary_every_s` of speech, only when no turn is open and no
  S/F/D call is in flight and the Haiku bucket and the budget have room; its lines are merged (deduped) into a
  running list and sent as `actions{items}` plus `summary{decisions,actions,open}`. Tier A (the D tuple,
  lane 1, no hedge) runs on `control stop|summarize`, merges everything and writes `summary.md` into the session
  folder; its `summary` event adds `final`, `conflicts`, `text`, `path` (and `draft_reason` when the merge failed and
  summary.md holds the rolling notes only). R and A never emit `delta`, and spend counts in the session budget.
- Follow my answer (docs/specs/2026-10-16-verse-follow-my-answer-design.md; runtime/follow.py is the state machine). The owner's
  own `partial`/`turn` (speaker me) feed a detector that compares his words with the card of the latest remote question. When
  he goes off the card, one tier-C call (Haiku, the S/F tuple and cached prefix) writes the card that continues his line:
  `follow{turn_id,reason,card_id}`, then `delta`s with tier C and `card_id`. Points he says (also in other words) are sent as
  `covered{turn_id,card_id,point}`; the original card's id is `orig-<turn_id>`. After a follow card, refreshes come at his
  sentence ends only. `start.follow` turns it on (Swift sends it; its setting defaults to on; absent means off); it is English only until the thresholds are tuned for
  other languages. C never changes the S/F/D flow: a failed or dropped C leaves the original card on screen. A C call is held until it is over; a line that
  repeats a shown line or his own words (runtime/repeat.py) is dropped, and a card with nothing new is not shown at all.
- Anytime calls (docs/specs/2026-10-16-verse-anytime-calls-design.md; runtime/me.py is the me layer). `start.me` names the
  permanent profile: its text goes into the cached ABOUT <OWNER> system block, its NUMBERS are compared with the pack's FACTS
  (`notice me_conflicts`), and chunks of his files are retrieved for remote turns on the embedding thread into the uncached
  tail (F never waits for them; D waits a few ms for the final-text retrieval). `start.mode:"unprepared"` runs on an empty
  pack: no bank, remote statements of >= 4 words go to the statement probe. `speaker:"room"` is the room route's one mic: it
  is treated like `remote`, the addressee is always unknown, and an automatic card needs a question cue and >= 6 words
  (`start.room_auto:"off"` leaves only card-now), or it is a statement of >= 5 words that the statement probe calls a
  question for the owner. While a card is on screen, a room text whose words line up with the
  card in order (runtime/own.py: the strict rule, the start of the card, or a continuation of the reading cursor inside a reading
  session) is relabelled `me`: no card, follow coverage, `[<name>]` in the transcript; a text that holds his reading and the next
  speaker's words is split (`<id>m` is his part). While he reads, a new automatic card waits (`_hold`): it fires at once only for a
  strong cue or a probe question on a text that shares < 35 % with the card, else after 1.2 s without reading. Every decision goes
  to `events.jsonl` in the session folder (runtime/events.py). `control card_now` answers the latest remote/room turn at once on turn
  id `now-<n>`, past the cue, kind and addressee gates. `control lang` changes the session language from then on.
  `control route` (+ optional `room_auto`, `follow`) does the same for the audio route: Swift swaps its listen pipeline in
  place and the session, transcript, cached prefix and open turns go on; only the room gate and follow mode follow the route.
- History replay: a brain restarted mid-call by Swift's supervisor gets the call's finalized turns so far in `history` (after its
  `ready`, before any live line). They join the transcript and nothing is fired for them (`on_history`). Swift listens from the
  start of the call without waiting for `ready`, so the first brain gets the turns heard during its warm-up the same way.
- Answer route (protocol/messages.json): everything above about S, F, D and C is the classic route. On `single` one request per turn writes
  one card (runtime/answer_route.py): partials and bank hits launch nothing, no follow card is written, and the brain sends `card` messages.
  The transcript, the profile, the room route, the rolling notes, the summary and the nudges are the same code on both.
- Start (review L3): `start` loads the session at once and runs the pre-warm as a task; the input loop keeps reading. Every
  message that arrives before the pre-warm has ended is queued and handled, in order, right after its `ready` / `offline`
  status (dropped when the start halts on credit or the key). `control stop` is never queued: it ends the warm-up, adds the
  queued turns and `history` to the transcript (no cards), runs the final merge and exits.
"""

from __future__ import annotations

import asyncio
import logging
import os
import re
import time
from dataclasses import dataclass, field
from itertools import count
from pathlib import Path
from typing import Callable

from ..models import ROLES, SINGLE_ROLES, live_models, model_of, models_in_use, request_params, rounded, spend_usd
from ..prep.model import Usage
from .embed import (PREFIX, Embedder, EmbedPath, EmbedUnavailable, Job, MatchState, Result, Scores, gate_failed, gates_ok,
                    question_anchors, question_clause, question_heads, step)
from .events import CARD_CHARS, CARD_FULL_CHARS, EventLog, clip, run_key
from .follow import (Covered, Diverged, Ended, FollowMachine, NeedEmbed, Refresh, clean_line, score_matrix)
from .lines import LineAssembler
from .own import OwnSpeech
from .me import LibraryPath, MeLayer, conflicts as me_conflicts, content_words, load_me, pack_snippet_refs, select_hits
from .answer_prompt import CALL_TYPES
from .answer_route import TIER as SINGLE_TIER, AnswerRoute
from .call import LOADS, bank_hint, for_call, reads_more, resolve_call_type
from .repeat import embed_all, filter_card, his_chunks
from .size import FOLLOW_POINTS, card_size, points_cap
from .prompt import (WARMUP_TAIL, Turn, bank_check, build_request, card_now_tail, deep_tail, fast_tail,
                     files_block, final_tail, follow_tail, nudge_tail, rolling_tail, statement_tail)
from .nudges import Evaluation, NudgeTracker, load as load_nudges
from .lang import DominantLanguage
from .protocol import (ANSWER_ROUTES, LANGS, MARKS, PROTOCOL, RELEASE, REMOTE_SPEAKERS, Emitter, Session, history_turns, load_session, msg_lang, notes_title,
                       shown_fields, turn_closed_by, turn_continues, turn_kind)
from .ratelimit import ModelLimiter
from .settings import Config, answer_path, route_params, warm_route
from .summary import OLDER_NOTES, Running, parse_lines, render_markdown, write_run
from .trace import CallTrace
from .transport import (AuthFailed, BadRequest, CreditExhausted, Offline, Overloaded, RateLimited, Transport,
                        TransportError)

log = logging.getLogger("verse.runtime")

# Verse is online-only, so a failure that stops answers must be named. Every such `status` event carries one of these in its
# `reason` key (additive; `state` and `message` are as before). The app shows a localized sentence for each
# (app/Sources/VerseUI/OverlayState.swift, `OverlayReducer.reasonText`); `message` stays English, for the log.
NO_CONNECTION = "no_connection"      # state offline: the API cannot be reached (network down, DNS, timeout)
NO_API_KEY = "no_api_key"            # state error: no key in the Keychain (runtime/__main__.py, before any call)
INVALID_API_KEY = "invalid_api_key"  # state error: the API answered 401/403
NO_CREDIT = "no_credit"              # state credit_exhausted: billing error / 402
PROTOCOL_MISMATCH = "protocol_mismatch"  # state error: the app speaks another version of the protocol (fatal at start)
BAD_SESSION = "bad_session"          # state error: the session folder given in `start` cannot be read (fatal at start)
INTERNAL = "internal"                # state error: a message handler raised; the brain logged it and goes on (runtime/__main__.py)
# Only these make Swift give up at start (app/Sources/VerseTurns/VerseRunner.swift `fatalAtStart`). A transient API error during
# the pre-warm (5xx, overloaded, 429, a 400 on the warm-up request) is not one of them: the brain retries, then sends `ready` with
# `degraded: true` and the call runs; the first real call opens the connection the pre-warm could not.

# A bank hit that lands after its turn was closed as statement/fragment still answers the turn when it comes within this
# many seconds of the turn's arrival and no newer turn has started. The paraphrase matcher is the only source of such hits
# (Swift's n-gram hits precede their turn on the pipe): a job takes ~20 ms on the GPU, up to ~0.6 s on a busy CPU
# (bench/embed/results/latency_runs.txt), and the first job of a session waits for the bank index (1.6-2.3 s,
# `index_s` in the same runs). 3 s covers that; an answer later than that comes after the owner has started to talk.
LATE_HIT_WINDOW_S = 3.0

# A verdict call that stops for one of these without a BANK line made no decision on the bank card (engine `_maybe_verdict`): no
# verdict, the card stays. max_tokens is a cut, not a choice: the cap reached before the BANK line (a V call whose model put
# the SAY line first; an older card call with the BANK line last) says nothing about the entry.
NO_VERDICT_STOPS = ("refusal", "max_tokens")

# Live nudges (docs/specs/2026-11-27-live-nudges-plan.md; runtime/nudges.py). Tier K is the request of another tier with its own
# tail and output cap, on lane 1, never hedged, silent on error. The judge (VERSE_NUDGE_MODEL, default sonnet): `sonnet` sends D's
# request (Sonnet, D's tuple, D's system prompt, pack and transcript prefix, so it reads the cache D and the Sonnet pre-warm write;
# sent on route label "D" because D's tuple carries the beta header the transport sends only for that label); `haiku` sends F's
# (route label "K"). A session without `nudges.jsonl`, or VERSE_NUDGES=0, never reaches any of it.
NUDGE_MAX_TOKENS = ROLES["judge"].max_tokens      # one line: an id, a quote of up to 30 words, the speaker
NUDGE_BUCKET_MIN = 0.5      # skip the K call while the judge model's bucket has less than half left
NUDGE_JUDGES = {"sonnet": ("D", "D"), "haiku": ("F", "K")}   # judge -> (request tuple, route label)
_kseq = count(1)            # K ids have their own counter: the S/F/D/C call ids are the same with and without nudges

# A turn Swift calls a fragment with at least this many words is too long to be a stray cut-off clause: it goes to the statement
# probe instead of being dropped (a long request whose last word happens to be "with" or "in" is still a request).
LONG_FRAGMENT_WORDS = 8
# Prepared mode: a statement shorter than this launches no probe ("yep yep yep", a 4-word scrap). Unprepared mode keeps its own
# floor (Config.unprepared_statement_min_words); a short turn with a bank hit is answered as a question and never reaches it.
PREPARED_STATEMENT_MIN_WORDS = 5
# Utterance assembly: a piece that continues a question whose answer is already on screen re-answers the joined question only when
# it adds something. Fewer than TAIL_MIN_NEW_WORDS content words that the chain does not already hold ("right?", "you know", a
# repeat of its own words) and no new question cue: the card on screen stays and the piece is logged as `call_dropped{tail}`.
TAIL_MIN_NEW_WORDS = 4
# Question words that make even a short continuation a new question ("and why?", "e quando?"), when the chain does not hold them yet.
# Italian "che" and Turkish "ne" are also plain conjunctions: they err towards re-answering (the behaviour before the tail rule).
TAIL_CUE_WORDS = frozenset("""what why how when where which who whom whose explain describe elaborate
cosa che come quando dove perché perche quale quali chi quanto quanta quanti quante
neden niye nasıl nasil ne nerede hangi kim kaç kac""".split())
# ... and an auxiliary in question order ("do you", "is there"): "and do you still use it" asks something new in five words
TAIL_CUE_AUX = frozenset("do does did can could would will is are have has should was were".split())
TAIL_CUE_SUBJECTS = frozenset("you we they i he she it there".split())


# An anaphoric request for more on what was just asked ("could you say a bit more about that", "tell me more about it"): the
# piece points back with an anaphor, asks with an elaboration word, and every content word it adds is a generic-ask word. The
# card on screen already answers it (D's points go deeper), so it is a tail even though "can you" / "tell" count as cues. Kept
# to elaboration words: "why is that" (a new question word, no elaboration word) still re-answers.
TAIL_ANAPHORS = frozenset("that it this those them".split())
TAIL_ELABORATE = frozenset("tell explain describe elaborate talk share expand more example examples detail details".split())
TAIL_GENERIC_ASK = TAIL_ELABORATE | frozenset("bit little give say know please quick quickly briefly".split())
# A piece Swift sent as statement or fragment with no question cue of its own ("okay so that all works for you then that's
# good", a remark cut off by a pause) continues the question on screen without asking anything: the card stays. That holds for
# a piece with fewer than TAIL_MIN_NEW_WORDS new content words, and for one with up to TAIL_STATEMENT_MAX_NEW that reads as a
# remark (`_remark`: a first-person word or an acknowledgement after its leading fillers). A piece with 4+ new content words and
# neither ("and then Docker Kubernetes and Terraform as well") may be an elliptical follow-up: it re-answers, as before the rule.
# A long statement full of new content moved on and gets its own card (a recorded call had both: two short remarks that
# re-answered the old question, and a 50-word closing statement whose new card fitted it). English only: an Italian or Turkish
# yes/no question has no cue word the rule could see ("ha avuto esperienza con ...").
TAIL_STATEMENT_MAX_NEW = 8
TAIL_STATEMENT_LANGS = ("en",)
TAIL_REMARK_WORDS = frozenset("""i i'm i'll i've i'd me my myself
okay ok good great perfect exactly nice cool fine sure understood alright yeah yes awesome excellent""".split())
# Leading fillers a piece may open with before what it says ("okay so", "um and then"); `_remark` and `elliptical_opener`
# look past them.
TAIL_LEAD_FILLERS = frozenset("okay ok so um uh er erm hmm yeah yes well alright then now and also or plus".split())
# An elliptical follow-up addressed to the listener asks a new question without a question word or an auxiliary: "and your
# experience with X", "what about the frontend", "and then the same for the backend", "as for the salary". After the leading
# fillers the piece opens with one of TAIL_OPENERS, or with "your"/"yourself" right after a conjunction (TAIL_OPENER_CONJ: "and
# your", not "okay so your CV is with us"). Counts as the piece's own question cue (`own_cue`).
TAIL_OPENERS = frozenset({("what", "about"), ("how", "about"), ("same", "for"), ("same", "with"), ("as", "for")})
TAIL_OPENER_CONJ = frozenset("and or also plus".split())
# ... and a request for permission is a question even without a cue word ("I'll send it over if that's okay with you").
TAIL_PERMISSION = tuple(tuple(p.split()) for p in (
    "okay for you", "ok for you", "fine for you", "okay with you", "ok with you", "fine with you", "if you don't mind",
    "if that's okay", "if that's ok", "if that's fine", "if that's alright",
    "is that okay", "is that ok", "is that fine", "is that alright", "would that be okay", "would that work"))


def _aux_pairs(words: list[str]) -> list[tuple[str, str]]:
    """The (auxiliary, subject) pairs in question order ("do you", "is there"). A stutter in statement order is no question:
    in "I should I should check" the pair ("should", "i") follows the same subject ("I should | I"), so it is left out."""
    out = []
    for i, (a, s) in enumerate(zip(words, words[1:])):
        if a in TAIL_CUE_AUX and s in TAIL_CUE_SUBJECTS and not (i > 0 and words[i - 1] == s):
            out.append((a, s))
    return out


def _permission(words: list[str]) -> set[tuple[str, ...]]:
    """The TAIL_PERMISSION phrases in `words`."""
    return {p for p in TAIL_PERMISSION for i in range(len(words) - len(p) + 1) if tuple(words[i:i + len(p)]) == p}


def _lead(words: list[str]) -> int:
    """The number of leading TAIL_LEAD_FILLERS words of `words`."""
    i = 0
    while i < len(words) and words[i] in TAIL_LEAD_FILLERS:
        i += 1
    return i


def elliptical_opener(text: str) -> bool:
    """`text` opens, after its leading fillers, as an elliptical follow-up addressed to the listener (TAIL_OPENERS, or a
    conjunction followed by "your"/"yourself"): "and your notice period", "okay what about the frontend", "and then the same
    for the backend"."""
    words = tokens(text)
    i = _lead(words)
    rest = words[i:]
    if rest[:2] == ["the", "same"]:
        rest = rest[1:]
    if tuple(rest[:2]) in TAIL_OPENERS:
        return True
    return i > 0 and words[i - 1] in TAIL_OPENER_CONJ and rest[:1] in (["your"], ["yourself"])


def _remark(words: list[str]) -> bool:
    """`words` read as a remark: a TAIL_REMARK_WORDS word (first person, acknowledgement) after the leading fillers."""
    return any(w in TAIL_REMARK_WORDS for w in words[_lead(words):])


def own_cue(piece: str) -> bool:
    """`piece` carries a question cue of its own (whatever the chain before it holds): a TAIL_CUE_WORDS word, an auxiliary in
    question order (`_aux_pairs`), a request for permission (TAIL_PERMISSION) or an elliptical opener (`elliptical_opener`)."""
    words = tokens(piece)
    return (any(w in TAIL_CUE_WORDS for w in words) or bool(_aux_pairs(words)) or bool(_permission(words))
            or elliptical_opener(piece))


def tail_reason(piece: str, chain: str, piece_kind: str | None = None, lang: str | None = "en") -> str | None:
    """Why `piece`, a continuation of the utterance `chain` whose answer is on screen, is a tail that keeps that card, or None
    when it says something new and the joined question is answered again:
    - "anaphoric_ask": an anaphoric request for elaboration (TAIL_ANAPHORS + TAIL_ELABORATE, every new content word generic);
    - "statement_no_cue": Swift sent the piece as statement or fragment (`piece_kind`), it has no question cue of its own
      (`own_cue`, elliptical openers included) and either fewer than TAIL_MIN_NEW_WORDS new content words, or fewer than
      TAIL_STATEMENT_MAX_NEW and it reads as a remark (`_remark`) (English only);
    - "no_new_content": fewer than TAIL_MIN_NEW_WORDS content words (me.content_words: stopwords and words under 3 letters left
      out, plurals and contractions folded) that the chain does not hold, and no question cue the chain does not have yet (a
      TAIL_CUE_WORDS word, an auxiliary followed by a subject (`_aux_pairs`), a request for permission, or an elliptical opener
      with at least one new content word: "and your salary")."""
    new = content_words(piece) - content_words(chain)
    words, seen = tokens(piece), tokens(chain)
    seen_set = set(seen)
    new_wh = any(w in TAIL_CUE_WORDS and w not in TAIL_ELABORATE and w not in seen_set for w in words)
    if (not new_wh and any(w in TAIL_ANAPHORS for w in words) and any(w in TAIL_ELABORATE for w in words)
            and new <= TAIL_GENERIC_ASK):
        return "anaphoric_ask"
    if (piece_kind in ("statement", "fragment") and (lang or "en") in TAIL_STATEMENT_LANGS and not own_cue(piece)
            and (len(new) < TAIL_MIN_NEW_WORDS or (len(new) < TAIL_STATEMENT_MAX_NEW and _remark(words)))):
        return "statement_no_cue"
    if len(new) >= TAIL_MIN_NEW_WORDS:
        return None
    if any(w in TAIL_CUE_WORDS and w not in seen_set for w in words):
        return None
    if new and elliptical_opener(piece):
        return None
    seen_pairs = set(zip(seen, seen[1:]))
    if any(p not in seen_pairs for p in _aux_pairs(words)):
        return None
    if _permission(words) - _permission(seen):
        return None
    return "no_new_content"


def adds_content(piece: str, chain: str, piece_kind: str | None = None, lang: str | None = "en") -> bool:
    """True when `piece`, a continuation of the utterance `chain`, says something the chain does not (`tail_reason` is None)."""
    return tail_reason(piece, chain, piece_kind, lang) is None

_WORD = re.compile(r"[\w']+", re.UNICODE)


def tokens(text: str) -> list[str]:
    return _WORD.findall(text.lower())


_FACT_LINE = re.compile(r"^\[f\d+\]\s+[^|]*\|\s*([^|]+?)\s*(?:\||$)")
_GLOSS_LINE = re.compile(r"^\[g\d+\]\s+(.*?)\s*(?:\|\s*[^|]*)?$")


def follow_pack_lines(session: Session) -> list[str]:
    """Everything the pack can say, line by line (bank openers and points, facts, glossary): the reference the follow
    detector's margin looks at to see that the owner is on another topic of the pack."""
    out: list[str] = []
    for rec in session.bank.values():
        out.append(str(rec.get("opener", "")))
        out += [str(x) for x in rec.get("points", [])]
    for ln in session.pack.splitlines():
        m = _FACT_LINE.match(ln) or _GLOSS_LINE.match(ln)
        if m:
            out.append(m.group(1))
    seen: set[str] = set()
    res = []
    for x in out:
        x = clean_line(x)
        if x and x not in seen:
            seen.add(x)
            res.append(x)
    return res


def edit_distance(a: list[str], b: list[str]) -> int:
    """Token-level Levenshtein distance."""
    if len(a) < len(b):
        a, b = b, a
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i]
        for j, y in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y)))
        prev = cur
    return prev[-1]


# Words a speaker may add after the question is complete that cannot change what it asks: politeness and hesitation only.
# Kept to words that are never the content of a question's last slot: "right", "okay", "now", "then", "again", "vero", "giusto"
# are left out ("did you turn left or right", "was it okay", "what does it cost now" are other questions than their prefix).
_TRAILING_FILLERS: tuple[tuple[str, ...], ...] = tuple(tuple(p.split()) for p in (
    "please", "thanks", "thank you", "um", "uh", "uhm", "er", "erm", "hmm", "mm",           # en
    "per favore", "grazie", "ehm", "eh",                                                     # it
    "lütfen", "teşekkürler", "acaba", "şey", "yani", "ee",                                   # tr
))


def verdict_text_ok(judged: str, final: str) -> bool:
    """True when a fast call that judged `judged` judged the question the turn ended with (`final`), so its BANK line can be
    the verdict on the bank card: after normalisation (lower case, words only: punctuation and spacing do not count) the two
    are equal, or `final` is `judged` followed only by trailing filler phrases (`_TRAILING_FILLERS`). Anything else, a
    cut-off prefix ("What did the route optimisation pilot involve on") above all, can ask something else than the
    question, so the call's BANK line is no verdict on it."""
    a, b = tokens(judged), tokens(final)
    if not a or b[:len(a)] != a:
        return False
    rest = b[len(a):]
    while rest:
        for p in _TRAILING_FILLERS:
            if tuple(rest[:len(p)]) == p:
                rest = rest[len(p):]
                break
        else:
            return False
    return True


# `s_covers`: a final text shorter than this is covered only when the S input holds every one of its content words
S_COVER_RESPELL_MIN_WORDS = 8


def s_covers(s_input: str, final: str, max_edit_share: float) -> bool:
    """True when a speculative call's input `s_input` covers the turn's final text. An S card is kept at the endpoint only then.
    Rule: the S input holds every content word of the final text (me.content_words); or the final text has at least
    S_COVER_RESPELL_MIN_WORDS words, the S input lacks exactly one of its content words, and the token edit distance between
    the two is at most `max_edit_share` of the final text's length. On a question that long a single differing word within
    the share is the recognizer respelling a word between partial and final ("Cotlin" / "Kotlin"); on a shorter one the missing
    word may be what it asks ("how long have you used" for "how long have you used Kotlin": 1 edit of 6 words, but the
    question is about Kotlin), and a partial that lacks several content words ("so do you still" for "so do you still use
    Kotlin daily") lacks the question. A `max_edit_share` of 1 or more turns the rule off: every S input covers (tests about
    something else than coverage relax it so)."""
    missing = content_words(final) - content_words(s_input)
    if not missing or max_edit_share >= 1.0:
        return True
    a, b = tokens(s_input), tokens(final)
    if len(missing) > 1 or len(b) < S_COVER_RESPELL_MIN_WORDS:
        return False
    return edit_distance(a, b) <= max_edit_share * len(b)


def _num(v: object) -> float | None:
    return float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) else None


def usage_obj(u: dict) -> Usage:
    return Usage(input=u.get("input_tokens", 0) or 0, output=u.get("output_tokens", 0) or 0,
                 cache_read=u.get("cache_read_input_tokens", 0) or 0,
                 cache_write=u.get("cache_creation_input_tokens", 0) or 0)


_seq = count(1)


class Call:
    """One model call (S, F, D; R = rolling summary, A = final summary) with hedging, line parsing and
    buffered/live output."""

    trace_extra: dict = {}      # more fields for its line in calls.jsonl

    def __init__(self, brain: "Brain", tier: str, turn_id: str, input_text: str, request: dict, *,
                 buffered: bool, route: str, probe: bool = False, size: str | None = None) -> None:
        self.brain = brain
        self.tier = tier
        self.route = route
        self.turn_id = turn_id
        self.input_text = input_text
        self.input_tokens = tokens(input_text)
        self.request = request
        self.model = request["model"]
        self.served = self.model              # the model that answered: another one after a server-side fallback
        self.seq = next(_kseq) if tier == "K" else next(_seq)
        self.id = f"{tier.lower()}{self.seq:04d}"
        self.nudge_eval: Evaluation | None = None   # tier K: what it was asked about (runtime/nudges.py)
        self.buffered = buffered
        self.discarded = False
        self.buffer: list[dict] = []
        self.say_line: str | None = None
        self.first_point: str | None = None
        self.bank_id: str | None = None
        self.bank_ref: str | None = None      # D: the bank entry whose PREPARED DEEP ANSWER is in its tail
        self.check_id: str | None = None      # S/F/V: the bank entry whose BANK CHECK is in its tail (None: no check)
        self.opener_ok: bool | None = None
        # statement probe (an F call for a turn Swift called a statement): its first line is `KIND: ...`; nothing of it is shown
        # unless that says question
        self.probe = probe
        self.kind: str | None = None          # None until the KIND line (or, without one, the first text line)
        # a `KIND: question` verdict is taken only when this is True (engine `_endpoint_statement`: the turn has enough content
        # words); otherwise the probe is demoted to a silent statement (`demoted`)
        self.question_ok = True
        self.demoted = False
        self.kind_known = asyncio.Event()
        self.points: list[str] = []
        self.refs: list[str] = []             # the sources its lines cited, taken out of the text (`card_done.refs`)
        # the size class of the question (runtime/size.py): the points beyond its cap are dropped when the lines are parsed
        self.size = size
        directives = brain.session.call if brain.session is not None else None
        if tier == "C":
            self.max_points = FOLLOW_POINTS
        elif size is not None and tier in ("S", "F", "D"):
            self.max_points = points_cap(size, tier, directives.card_lines if directives else None)
        else:
            self.max_points = 99
        # tier C: the lines are held until the call is over, then the repeat guard decides what reaches the screen
        self.held_say: str | None = None
        self.held_points: list[str] = []
        self.stop_reason: str | None = None
        self.dropped_reason: str | None = None
        self.api_route: str | None = None     # "direct" | "proxy" | "fallback": who answered
        self.output: list[str] = []           # every text chunk as it came, for calls.jsonl
        self.t0: float | None = None          # the first request went out (time.time()); None: cancelled before that
        self.t_end: float | None = None
        self.traced = False
        self.usage: dict = {}
        self.error: TransportError | None = None
        self.hedged = False
        self.winner_lane: int | None = None
        self.new_connection: bool | None = None
        self.retries_left = 1 if tier in ("D", "A") else 0  # S/F/R/C: max_retries 0; D, A: one retry
        # F: one immediate second attempt on a 5xx / overloaded that came before any text (review M4); S stays speculative
        self.fast_retries_left = 1 if tier in ("F", "V") else 0
        self.follow_reason: str | None = None   # tier C: "diverged" | "refresh"
        self.follow_sent = False                # tier C: the `follow` event went out (just before its first delta)
        self.follow_t0: float = 0.0             # tier C: when the divergence / refresh was decided (time.time())
        self.lane = 1 if tier in ("R", "A", "K") else 0   # summaries and nudge checks keep off the S/F/D connection (lane 0)
        self.summary_lines: list[str] = []
        self.t: dict[str, float] = {}
        self.done = asyncio.Event()
        self.bank_known = asyncio.Event()
        self.first_text_seen = False
        self.lines = LineAssembler(self._on_text, self._on_control, hold_first_line=(tier == "D" or probe),
                                   on_sentinel=self._on_sentinel, on_drop=self._on_drop,
                                   hide_refs=tier not in ("R", "A", "K"))
        self.task: asyncio.Task | None = None

    # ---- output
    def _out(self, ev: dict) -> None:
        if self.discarded:
            return
        if self.buffered:
            self.buffer.append(ev)
        else:
            if "visible" not in self.t:
                self._stage("visible")
            self.brain.emitter.emit(ev)

    def _stage(self, stage: str, **extra) -> None:
        now = time.time()
        self.t.setdefault(stage, now)
        self.brain.emitter.metric(self.turn_id, stage, now, id=self.id, tier=self.tier, **extra)

    def release(self) -> None:
        """Make a speculative call visible: flush its buffer, then stream live."""
        if self.discarded or not self.buffered:
            return
        self.buffered = False
        self._stage("release", buffered_events=len(self.buffer))
        buf, self.buffer = self.buffer, []
        for ev in buf:
            self._out(ev)
        self.brain.on_card_released(self)
        if self.done.is_set():
            self.brain.trace_call(self)

    def discard(self, reason: str = "superseded") -> None:
        if self.discarded:
            return
        if not self.done.is_set() or self.buffered:
            # lines of this call can still be lost (it runs, or it is held back): events.jsonl says which call and why
            self.brain._ev("call_dropped", turn=self.turn_id, tier=self.tier, id=self.id, reason=reason,
                           buffered=self.buffered or None, running=not self.done.is_set() or None)
        self.discarded = True
        self.dropped_reason = reason
        self.buffer.clear()
        if self.done.is_set():
            self.brain.trace_call(self)
        if self.task is not None and not self.task.done():
            self.task.cancel()
            # A task cancelled before its first step never enters `run()`, so its `finally` never sets these: whoever
            # waits on the call (the statement decider, D's bank wait, `settle`) would wait forever.
            self.task.add_done_callback(self._release_waiters)

    @property
    def unseen(self) -> bool:
        """Something of it can still reach the screen: it runs, is held back, or is a follow card before the repeat guard."""
        return not self.discarded and (not self.done.is_set() or self.buffered or (self.tier == "C" and not self.follow_sent))

    def _release_waiters(self, _task=None) -> None:
        self.bank_known.set()
        self.kind_known.set()
        self.done.set()

    # ---- line handling
    def _on_text(self, chunk: str, line_done: bool, line: str) -> None:
        if self.tier in ("R", "A", "K"):  # summary output becomes `summary`/`actions` events, a K line a `nudge`: never deltas
            if line_done:
                self.summary_lines.append(line.strip())
            return
        if self.probe and self.kind != "question":
            if line_done and self.kind is None:     # no KIND line: a statement is the safe reading
                self.kind = "statement"
                self.kind_known.set()
            return
        if self.tier == "C":
            if line_done:
                self._hold_follow_line(line.strip())
            return
        if line_done and line.strip().startswith("- ") and len(self.points) >= self.max_points:
            self._stage("point_capped", line=line.strip()[:40], cap=self.max_points)
            return                       # a "- " line is held until it is whole, so nothing of it was shown yet
        self._out(self.brain.emitter.delta(self.id, self.turn_id, self.tier, chunk, line_done,
                                           card_id=self.id if self.tier == "C" else None))
        if line_done:
            self._keep_refs()
            s = line.strip()
            if s.startswith("SAY:") and self.say_line is None:
                self.say_line = s[4:].strip()
                self._stage("say_line")
                self.brain.on_card_line(self, "say", self.say_line)
            elif s.startswith("- "):
                self.points.append(s[2:].strip())
                self.brain.on_card_line(self, "point", s[2:].strip())
                if self.first_point is None:
                    self.first_point = s[2:].strip()
                    self._stage("first_point")

    def _keep_refs(self) -> None:
        self.refs.extend(r for r in self.lines.refs if r not in self.refs)

    def _hold_follow_line(self, s: str) -> None:
        """A follow card is written whole before it is shown (`show_held`): the repeat guard needs all of its lines."""
        self._keep_refs()
        if s.startswith("SAY:") and self.held_say is None:
            self.held_say = s[4:].strip() or None
        elif s.startswith("- "):
            if len(self.held_points) < self.max_points:
                self.held_points.append(s[2:].strip())
            else:
                self._stage("point_capped", line=s[:40], cap=self.max_points)

    def show_held(self, say: bool, points: list[str]) -> bool:
        """Tier C: put the held lines on the screen: the `follow` event (the card switches), then one delta per line. False when
        there is nothing to show or the call was discarded meanwhile."""
        lines = ([("say", self.held_say)] if say and self.held_say else []) + [("point", p) for p in points if p]
        if self.discarded or not lines:
            return False
        self.follow_sent = True
        self._out({"type": "follow", "turn_id": self.turn_id, "reason": self.follow_reason, "card_id": self.id})
        for kind, text in lines:
            self._out(self.brain.emitter.delta(self.id, self.turn_id, self.tier, ("SAY: " if kind == "say" else "- ") + text, True,
                                               card_id=self.id))
            if kind == "say":
                self.say_line = text
                self._stage("say_line")
            else:
                self.points.append(text)
                if self.first_point is None:
                    self.first_point = text
                    self._stage("first_point")
            self.brain.on_card_line(self, kind, text)
        return True

    def _on_sentinel(self, line: str) -> None:
        """A "nothing to say" line (NONE, SAY: NONE, N/A, SKIP ...): never shown, whatever tier wrote it."""
        self._stage("sentinel_dropped", line=line[:40])
        if self.tier not in ("R", "A", "K"):
            self.brain._ev("call_dropped", turn=self.turn_id, tier=self.tier, id=self.id, reason="sentinel",
                           line=clip(line, CARD_CHARS), probe=self.probe or None)

    def _on_drop(self, line: str) -> None:
        """A point that talks about the pack, the notes or the profile: never shown, whatever tier wrote it."""
        self._stage("point_dropped", line=line[:40])
        self.brain._ev("point_dropped", turn=self.turn_id, tier=self.tier, id=self.id, why="meta", text=clip(line, CARD_CHARS))

    def _on_control(self, line: str) -> None:
        if self.tier == "K":
            return   # a nudge check that writes OPENER_/BANK:/KIND: anyway must never reach the card or its verdicts
        if line.startswith("KIND:"):
            if self.probe and self.kind is None:
                verdict = line[5:].strip().lower()
                self.kind = "question" if verdict.startswith("question") else "statement"
                if self.kind == "question" and not self.question_ok:
                    # too few content words to ask anything (a cut-off phrase): no answer card
                    self.kind, self.demoted = "statement", True
                self.kind_known.set()
                if self.kind == "question":
                    # the SAY and point lines may follow in the same chunk, before any waiter runs: the follow machine must
                    # already be on this question when they complete
                    self.brain.on_probe_escalated(self)
        elif line.startswith("BANK:"):
            if self.probe and self.kind != "question":
                return
            bid = line[5:].strip().split()[0] if line[5:].strip() else "none"
            self.bank_id = bid.strip("[]").lower() if bid.lower() == "none" else bid.strip("[]")
            self.bank_known.set()
            self.brain.on_bank_line(self)
        elif line.startswith("OPENER_"):
            self.opener_ok = line.startswith("OPENER_OK")
            self._out({"type": "opener_status", "turn_id": self.turn_id, "ok": self.opener_ok})

    def cost(self) -> float | None:
        """What the call cost at the price of the model that answered; None when that model has no price."""
        return spend_usd(self.served, usage_obj(self.usage)) if self.usage else 0.0

    def _on_event(self, ev) -> None:
        self.served = ev.model or self.served
        if ev.kind == "start":
            self.usage.update(ev.usage)
        elif ev.kind == "text":
            if not self.first_text_seen:
                self.first_text_seen = True
                self._stage("first_delta")
                self.brain.on_first_text(self)
            self.output.append(ev.text)
            self.lines.feed(ev.text)
        elif ev.kind == "stop":
            self.usage.update(ev.usage)
            self.stop_reason = ev.stop_reason
            self.lines.close()

    # ---- run
    async def run(self) -> None:
        b = self.brain
        self.t0 = time.time()
        try:
            while True:
                try:
                    self._stage("fire", words=len(self.input_tokens), hedge_after_s=b._hedge_after(self))
                    await b.hedged_stream(self)
                    break
                except (RateLimited, Overloaded) as e:
                    if self.retries_left > 0 and b.retry_ok(self, e):
                        self.retries_left -= 1
                        wait = e.retry_after if isinstance(e, RateLimited) and e.retry_after is not None else 0.5
                        self._stage("retry_wait", kind=e.kind, wait_s=wait)
                        await asyncio.sleep(wait)
                        self.t.pop("fire", None)
                        continue
                    if isinstance(e, Overloaded) and self.fast_retries_left > 0 and b.retry_ok(self, e):
                        # No wait: the answer is needed now. With hedging the second lane is kept warm, so the retry
                        # goes there; nothing was shown yet (`retry_ok`), so no line can appear twice.
                        self.fast_retries_left -= 1
                        if b._hedge_after(self) is not None:
                            self.lane = 1 - self.lane
                        self._stage("retry_fast", kind=e.kind, lane=self.lane)
                        self.t.pop("fire", None)
                        continue
                    raise
        except asyncio.CancelledError:
            self.discarded = True
            self.dropped_reason = self.dropped_reason or "cancelled"
        except TransportError as e:
            self.error = e
            b.on_call_error(self, e)
        finally:
            self.t_end = time.time()
            if self.discarded or self.error is not None or not self.buffered:
                b.trace_call(self)     # a finished call that is held back gets its line when it is shown or dropped
            self.bank_known.set()  # waiters re-check bank_id; a call without a BANK line must not stall D
            self.kind_known.set()  # ...and a probe that failed or never wrote KIND must not stall its decider
            self.done.set()        # before on_call_done: its follow-ups (next summary pass) must see this call as over
            b.on_call_done(self)
            self._stage("done", stop_reason=self.stop_reason, usage=self.usage, hedged=self.hedged,
                        winner_lane=self.winner_lane, new_connection=self.new_connection,
                        error=self.error.kind if self.error else None, discarded=self.discarded,
                        cost_usd=rounded(self.cost()))


@dataclass
class BankHit:
    bank_id: str
    score: float
    via: str = "ngram"      # "ngram": Swift's matcher (exact phrasings); "embed": the brain's paraphrase matcher


@dataclass
class TurnState:
    turn_id: str
    partial: str = ""
    partial_changed: float = 0.0
    cue: bool = False
    s_calls: list[Call] = field(default_factory=list)
    last_fire_text: str | None = None
    last_fire_t: float = 0.0
    d_call: Call | None = None
    d_timer: asyncio.Task | None = None
    bank_hit: BankHit | None = None
    finished: bool = False
    final_text: str = ""
    addressee: str = "unknown"
    fast: Call | None = None
    verdict_sent: bool = False
    check_call: Call | None = None     # V: the bank verdict check, when the card's call (st.fast) is no verdict on the hit
    decider: asyncio.Task | None = None    # decides about D (or waits for the statement probe's verdict)
    d_done: bool = False               # `_decide_d` has fired, confirmed or skipped this turn's D (a held D may still wait)
    turns_before: list[Turn] = field(default_factory=list)
    retried_offline: bool = False
    kind: str | None = None        # `turn.kind` as sent by Swift (None = missing or unknown: question behaviour)
    finished_at: float = 0.0       # time.monotonic() when the turn arrived
    rescued: bool = False          # a late bank hit turned a statement/fragment into an answered question
    rejected_banks: set[str] = field(default_factory=set)   # entries the bank verdict pulled for this turn: never taken again
    # F3 paraphrase matcher: the accept rule's state (candidate entry, its run lengths, the id sent; embed.step)
    embed_match: MatchState = field(default_factory=MatchState)
    # ... and of the question-clause lane (embed.question_clause), restarted whenever the clause opens at another word
    embed_clause: MatchState = field(default_factory=MatchState)
    embed_clause_at: int = -1
    embed_final_queued: bool = False    # the final-text pass was queued for this turn (at most once)
    # anytime calls
    lang: str | None = None             # `lang` of the turn's messages (None = the session's)
    room: bool = False                  # the room route's mic (speaker "room"): remote pipeline, no addressee
    me_hits: list = field(default_factory=list)           # the newest retrieval of the me library for this turn (Hit)
    me_final: asyncio.Event | None = None                  # set when the final-text retrieval has come back
    card_now: bool = False              # answered on request (control card_now): the cue / kind / addressee gates were skipped
    card_now_t0: float = 0.0            # time.time() of the key press
    card_now_partial: bool = False      # card-now answered a partial that was still being spoken
    answered_by: str | None = None      # id of the card-now turn that answers this turn's words (cleared when the turn grew after it)
    answered_text: str = ""
    answer_lang: str | None = None      # AUTO: the language its cards were last written in (the `answer_lang` metric)
    regen_of: str | None = None         # regenerate: the turn whose question this card-now turn answers again
    regen_lang: str | None = None       # regenerate: the language the new answer is written in (None: as any card of the turn)
    regen_avoid: str = ""               # regenerate: the SAY line that was on screen (the new answer must differ from it)
    # utterance assembly (`turn.continues`): the earlier pieces this turn continues, oldest first (its `final_text` is their joined
    # text plus its own), and the later piece that continues this one (its calls are discarded and nothing more is launched)
    pieces: list[str] = field(default_factory=list)
    superseded_by: str | None = None
    # ... the joined pieces wait to be superseded until this turn's first call is actually launched (`_supersede_pieces`): a
    # piece addressed to someone else, gated or refused by the rate bucket leaves the earlier answer alone
    supersede_pending: bool = False
    piece_text: str = ""                # this piece's own words (`final_text` is the joined chain)
    chain_text: str = ""                # the earlier pieces' joined words
    tail_of: str | None = None          # a continuation that added nothing: the turn whose card on screen answers it
    piece_kind: str | None = None       # the kind Swift sent for this piece (`kind` becomes question when an unanswered one carries over)
    # a statement or fragment said after the answer to the chain's question is on screen: `final_text` is this piece alone
    aside: bool = False
    # `partial.continues`: the earlier remote turn this still open piece continues. Its partials hold only the piece's own few
    # words, so the paraphrase matcher does not score them (`_embed_partial`); the final pass judges the joined text.
    continues: str | None = None
    embed_skip_logged: bool = False
    no_auto_card: bool = False          # closed without a card on purpose (private call, old words): a late bank hit brings none either


def _follow_safe(fn):
    """Follow my answer is an extra: whatever goes wrong inside it turns it off for the session and never reaches the
    S/F/D path or the process (one `follow_error` metric says what)."""
    import functools  # noqa: PLC0415

    @functools.wraps(fn)
    def wrapper(self, *a, **kw):
        try:
            return fn(self, *a, **kw)
        except Exception as e:  # noqa: BLE001
            log.exception("follow my answer failed in %s", fn.__name__)
            if self.follow is not None:
                self.follow = None
                self.follow_on = False
                self.emitter.metric("", "follow_error", where=fn.__name__, reason=f"{type(e).__name__}: {e}"[:200])
            return None
    return wrapper


class Brain:
    def __init__(self, transport: Transport, emitter: Emitter, config: Config | None = None,
                 embedder_factory: Callable[[], Embedder] | None = None) -> None:
        self.transport = transport
        self.emitter = emitter
        self.config = config or Config()
        # F3 paraphrase matcher; None (tests, `--fake`, `--no-embed`) leaves only Swift's n-gram hits
        self.embed: EmbedPath | None = None
        if embedder_factory is not None and self.config.embed_enabled:
            self.embed = EmbedPath(embedder_factory, self._on_embed_result, self._spawn,
                                   lambda tid, stage, **kw: self.emitter.metric(tid, stage, **kw))
        self.session: Session | None = None
        self.lang = "en"
        # AUTO language (runtime/lang.py): with `start.lang_auto` the cards follow the call's dominant language, not each turn's
        # tag; `self.lang` stays the language the recognizers run in (bank matcher, follow mode).
        self.lang_auto = False
        self.dominant = DominantLanguage()
        # anytime calls
        self.mode = "prepared"                   # "unprepared": no prep of its own (an interview gets the standing one)
        self.call_type: str | None = None        # "interview" | "work" | "private"; None: not chosen yet (runtime/call.py)
        self._me_spec: object = None             # `start.me`, for a change of the call type
        self._rewarm_task: asyncio.Task | None = None
        self.route_kind = "meeting"              # "meeting" | "phone" | "room"
        self.room_auto = "questions"             # room route: automatic cards for questions only, or "off"
        self.me: MeLayer | None = None
        self.about: str | None = None            # the ABOUT <OWNER> system block (None: the layer is off)
        self.lib: LibraryPath | None = None
        self._bank_embed = False                 # the bank matcher is on for this session's language
        self._snippet_refs: set[str] = set()
        self._now_seq = count(1)
        self._regen: str | None = None           # the card-now turn of the regenerate in flight (one at a time)
        # The newest regenerate's turn and the newest remote turn when it was asked: its calls may retry until a newer remote
        # turn starts. A regenerate never becomes `latest_remote_turn` itself (the newest question's calls keep their retries).
        self._regen_turn: tuple[str, str | None] | None = None
        self._clock = time.monotonic             # tests move it: the reading session and the card hold run on it
        self._own = OwnSpeech(self.config.own, clock=lambda: self._clock())   # room route: the card on screen, to tell the owner's own reading of it from the room
        # turn id -> (call type, SAY line) of its newest card, from either route: what a new answer may be told not to repeat
        self._said: dict[str, tuple[str | None, str]] = {}
        self._own_turns: dict[str, str] = {}     # room turn id -> its last label "me" | "split" | "room" (a turn keeps its label unless its text stops lining up)
        self.events = EventLog(None)             # events.jsonl of the session folder (runtime/events.py)
        self.trace = CallTrace(None)             # calls.jsonl (runtime/trace.py)
        self._t_start = time.time()
        self._held: TurnState | None = None      # room route: the card held back while he reads the one on screen (at most one: the newest)
        self._held_task: asyncio.Task | None = None
        self._logged_cards: set[str] = set()
        self._logged_card_done: set[str] = set()
        self._follow_want = False
        self.turns: list[Turn] = []
        self.ts: dict[str, TurnState] = {}
        self.active_remote: str | None = None
        self.latest_remote_turn: str | None = None
        self.calls: list[Call] = []
        self.spend = 0.0
        self.halted: str | None = None
        self.offline = False
        self.pending_turn: str | None = None
        self.can_single, self.answer_route = answer_path()       # "single" | "classic": who answers (`_use_route`)
        self.writer = AnswerRoute(self)          # the single route; it has nothing to do while the classic one is in force
        self.models = models_in_use()            # what the route in force pre-warms and keeps warm ...
        self.ping_models = self.models           # ... and the models whose connections it keeps open
        self.limiters = {m: ModelLimiter(self.config.bucket_fraction) for m in live_models()}
        self.last_call_mono = dict.fromkeys(live_models(), 0.0)
        self.bg: list[asyncio.Task] = []
        self.tasks: set[asyncio.Task] = set()
        self.stopped = asyncio.Event()
        self.start_background = True
        self.late_hit_window_s = LATE_HIT_WINDOW_S
        # F2 incremental summary
        self.running = Running()                 # goes into the next summary request
        self._kept = Running()                   # notes of a call type that read more: shown and written to disk, never sent to a model again
        self.summary_spend = 0.0
        self.closing = False
        self._rolled_n = 0                       # finalized turns covered by the last rolling pass
        self._roll_t0: float | None = None       # audio clock when that pass started (first turn's end before)
        self._last_audio_end: float | None = None
        self._last_partial_t = 0.0
        self._roll_call: Call | None = None
        self._deciding = 0                       # `_decide_d` tasks pending (D not yet fired or skipped)
        self._defer_reason: str | None = None
        self._final_task: asyncio.Task | None = None
        self._final_n = -1
        self._final_events: list[dict] = []
        self._summary_written = False      # this process has put notes of the call on disk
        # follow my answer
        self.follow: FollowMachine | None = None
        self.follow_on = False
        self._follow_pack: list[str] = []         # every opener, point, fact and glossary line of the pack (the margin's reference)
        self._follow_cache: dict[str, list[float]] = {}   # text -> unit vector (touched on the embedding thread only)
        self._follow_req: NeedEmbed | None = None  # newest embedding request not yet started (older ones are dropped)
        self._follow_busy = False
        self._follow_embed_failed = False
        self._follow_embed_ok: bool | None = None
        self._follow_task: asyncio.Task | None = None   # the ticker: not in `tasks`, so `settle()` does not wait for it
        self._follow_calls: list[Call] = []
        self._follow_detected: dict[str, float] = {}      # turn_id -> time.time() of the last divergence/refresh decision
        self._follow_banks: set[str] = set()
        self.follow_counts = {"diverged": 0, "refresh": 0, "covered": 0, "c_calls": 0, "c_empty": 0, "c_repeat": 0}
        # review L3: the pre-warm runs as a task; what arrives meanwhile waits here (None: not warming)
        self._warm_task: asyncio.Task | None = None
        self._warm_queue: list[dict] | None = None
        # live nudges (runtime/nudges.py): None = off (no nudges.jsonl, VERSE_NUDGES=0, or an error turned them off)
        self.nudges: NudgeTracker | None = None
        self._nudge_call: Call | None = None
        self._nudge_route, self._nudge_label = NUDGE_JUDGES["sonnet"]

    # ------------------------------------------------------------------ helpers
    def _spawn(self, coro) -> asyncio.Task:
        t = asyncio.get_running_loop().create_task(coro)
        self.tasks.add(t)
        t.add_done_callback(self.tasks.discard)
        return t

    def _ev(self, ev: str, **fields) -> None:
        self.events.write(ev, **fields)

    def _set_run(self, run: object) -> None:
        """The key of this run (runtime/events.py `run_key`), from Swift."""
        if key := run_key(run):
            self.events.run = key
            self.trace.set_run(key)

    def _run(self) -> str:
        """The key of this run. A caller that never names one (tools, tests) gets the time the brain was started."""
        if self.events.run is None:
            self._set_run(f"{self._t_start:.3f}")
        return self.events.run

    def trace_call(self, call: Call) -> None:
        """The one line of a request in calls.jsonl."""
        if call.t0 is None or call.traced or self.session is None:
            return
        call.traced = True
        try:
            self._run()
            self.trace.call(call, self.session.pack_for_model)
        except Exception:  # noqa: BLE001 - `Call.run` still has to release whoever waits for the call
            log.exception("call %s not traced", call.id)

    def _ts(self, turn_id: str) -> TurnState:
        st = self.ts.get(turn_id)
        if st is None:
            st = self.ts[turn_id] = TurnState(turn_id)
        return st

    def _status(self, state: str, message: str = "", **extra) -> None:
        self.emitter.status(state, message, **extra)

    def _halt(self, state: str, message: str, **extra) -> None:
        if self.halted is None:
            self.halted = state
            self._status(state, message, **extra)
            for c in self.calls:
                if not c.done.is_set():
                    c.discard("halt")
            self._end_regen()
            self.writer.end_all("halt")

    @property
    def unprepared(self) -> bool:
        return self.mode == "unprepared" or self.session is None or not self.session.pack.strip()

    def _lang(self, st: TurnState) -> str:
        return st.lang or self.lang

    def _call_lang(self) -> str:
        """The language of what belongs to the whole call (follow cards, the summary): the dominant one in AUTO."""
        return self.dominant.lang if self.lang_auto else self.lang

    def _answer_lang(self, st: TurnState, open_text: str | None = None) -> str:
        """The language a card for `st` is written in. Without AUTO: the turn's own tag (else the session's), as before. In AUTO:
        the call's dominant language; `open_text` is the text of a turn still being spoken, counted as if it ended now, so the
        question that completes a switch is answered in the new language. Reports `answer_lang` when it changes for the turn."""
        if st.regen_lang:
            lang = st.regen_lang       # regenerate names its language (in AUTO: the dominant one it just reset to)
        elif not self.lang_auto:
            return self._lang(st)
        else:
            lang = self.dominant.would_be(self._lang(st), open_text) if open_text is not None else self.dominant.lang
        if st.answer_lang != lang:
            st.answer_lang = lang
            self.emitter.metric(st.turn_id, "answer_lang", lang=lang, dominant=self.dominant.lang)
        return lang

    def _note_dominant(self, lang: str | None, text: str, turn_id: str = "") -> None:
        """One finished utterance of the other side for the dominant language (AUTO only)."""
        if not self.lang_auto:
            return
        before, major = self.dominant.lang, self.dominant.majority
        if self.dominant.note(lang, text) is not None:
            self.emitter.metric(turn_id, "lang_dominant", lang=self.dominant.lang, prev=before, reason="sustained",
                                majority=self.dominant.majority)
            self._ev("lang_dominant", lang=self.dominant.lang, prev=before, turn=turn_id)
        if self.dominant.majority != major:
            self.emitter.metric(turn_id, "lang_majority", lang=self.dominant.majority, prev=major)

    def _ready_extra(self) -> dict:
        s = self.session
        notes = None
        if s is not None and s.pack.strip():
            notes = {"title": "" if self.mode == "unprepared" else notes_title(s.path), "answers": len(s.bank)}
        state = getattr(self.transport, "route_state", None)
        return {"me": self.me.info() if self.me is not None else None, "call_type": self.call_type, "notes": notes,
                "work_notes": bool(self.me is not None and self.me.work), "protocol": PROTOCOL, "release": RELEASE,
                "capabilities": ["card"] if self.can_single else [], "answer_route": self.answer_route,
                **(state() if callable(state) else {})}

    # ------------------------------------------------------------------ dispatch
    async def handle(self, msg: dict) -> None:
        t = msg.get("type")
        if t == "start":
            await self.on_start(msg)
            return
        if t == "shown":           # these two only concern the logs: never queued behind the pre-warm
            self._ev("shown", **shown_fields(msg))
            return
        if t == "control" and msg.get("action") == "run":
            self._set_run(msg.get("run"))
            return
        if self._warm_queue is not None and not (t == "control" and msg.get("action") == "stop"):
            self._warm_queue.append(msg)      # handled in order once the pre-warm has ended (`_warm_up`)
            return
        await self._dispatch(msg)

    async def warmed(self) -> None:
        """Waits for the pre-warm started by `start` (and the queued messages it then handles). Tests and callers that need
        `ready` before they go on."""
        t = self._warm_task
        if t is not None and not t.done():
            await asyncio.gather(t, return_exceptions=True)

    async def _dispatch(self, msg: dict) -> None:
        t = msg.get("type")
        if t == "partial":
            self.on_partial(msg)
        elif t == "turn":
            self.on_turn(msg)
        elif t == "turn_amend":
            self.on_turn_amend(msg)
        elif t == "bank_hit":
            self.on_bank_hit(msg)
        elif t == "history":
            self.on_history(msg)
        elif t == "card_mark":
            self._card_mark(msg)
        elif t == "control":
            a = msg.get("action")
            if a == "stop":
                await self.stop()
            elif a == "summarize":
                self._spawn(self.summarize())
            elif a == "card_now":
                self._card_now()
            elif a == "regenerate":
                self._regenerate(msg)
            elif a == "lang":
                self._set_lang(msg.get("lang"))
            elif a == "lang_auto":
                self._set_lang_auto(msg.get("on") is True)
            elif a == "route":
                self._set_route(msg)
            elif a == "call_type":
                self._set_call_type(msg.get("call_type"))
            elif a == "answer_route":
                self._set_answer_route(msg.get("answer_route"))

    # ------------------------------------------------------------------ the answer route
    @property
    def single(self) -> bool:
        return self.answer_route == "single"

    def _use_route(self, route: str) -> None:
        """Puts an answer route in force: its models, its way to the API, what it reads and what listens along."""
        self.answer_route = route
        self.models = (model_of("answer_single"),) if self.single else models_in_use()
        self.ping_models = tuple(model_of(r) for r in SINGLE_ROLES) if self.single else self.models
        direct = getattr(self.transport, "set_direct", None)
        if callable(direct):
            direct(self.single)          # one account, one warm cache, and no switch in the middle of a call (docs/api-route.md)
        self._bank_embed = self.lang in self.config.embed_langs and not self.single
        self._load_snippet_refs()
        if self.single:
            self.writer.load()

    def _load_snippet_refs(self) -> None:
        """The chunks of his files that the pack in use already holds."""
        assert self.session is not None
        self._snippet_refs = pack_snippet_refs(self.session.whole if self.single else self.session.pack)

    def _set_answer_route(self, value: object) -> None:
        """`control answer_route`: he switched between the short card and the classic answers. The open card ends first; then the app gets the
        route in force, also when the wish cannot be met. A question that was cut off is not asked again."""
        if self.session is None or self.closing:
            return
        want = value if value in ANSWER_ROUTES and (value == "classic" or self.can_single) else "classic" if value == "single" else self.answer_route
        works_again = False
        if want != self.answer_route:
            if self.single:
                works_again = self.writer.leave()
            else:
                self._end_classic()
            self._use_route(want)
            self._follow_resync()
            if self.embed is not None and self._bank_embed:
                self.embed.start(self.session.bank, self.lang)
            self._ev("answer_route", route=want)
        self.emitter.emit({"type": "answer_route", "answer_route": self.answer_route})
        if works_again and not self.offline and not self.halted:     # without a connection `ready` comes when it is back
            self._status("ready", "classic answers take over", **self._ready_extra())
        self._start_rewarm()

    def _end_classic(self) -> None:
        """Nothing of the classic tiers reaches the screen any more; what is on it stays."""
        self._drop_held("answer_route")
        for st in self.ts.values():
            for t in (st.d_timer, st.decider):
                if t is not None and not t.done():
                    t.cancel()
        for c in self.calls:
            if c.unseen and c.tier in ("S", "F", "V", "D", "C"):
                c.discard("answer_route")
        self._end_regen()
        self.pending_turn = None

    # What the single route asks of the brain (runtime/answer_route.py).
    def nearly_same(self, a: str, b: str) -> bool:
        return edit_distance(tokens(a), tokens(b)) <= self.config.card_now_match_edit

    def reads_the_card(self, st: TurnState) -> bool:
        """Room route: the words are mostly the card he is reading aloud."""
        hold, score = self._hold_reason(st, st.final_text, asked=True, strong=True)
        return hold is not None and score >= self.config.own.own_drop

    def on_answer_offline(self) -> None:
        if not self.offline:
            self.offline = True
            self._status("offline", "no connection (network error)", reason=NO_CONNECTION)

    def on_answer_refused(self, e: TransportError) -> None:
        if isinstance(e, CreditExhausted):
            self._halt("credit_exhausted", "Max API credit used up", reason=NO_CREDIT)
        else:
            self._halt("error", f"API key rejected ({e})", reason=INVALID_API_KEY)

    def on_answer_over(self) -> None:
        self._maybe_roll()

    # ------------------------------------------------------------------ start / warm transport
    def _prefix_request(self, route: str, max_tokens: int | None, tail: str, turns: list[Turn] | None = None) -> dict:
        assert self.session is not None
        return build_request(route, route_params(route, max_tokens=max_tokens), self.session.pack_for_model,
                             list(self.turns if turns is None else turns), tail, self.about, self._directives(route))

    def _directives(self, route: str) -> str | None:
        """The session's call.json text for the system prompt of `route` (runtime/call.py); None without a call.json."""
        call = self.session.call if self.session is not None else None
        return call.system_text(route) if call is not None else None

    def _size(self, st: "TurnState", text: str) -> str | None:
        """The size class of the question `text` (runtime/size.py); None with `Config.card_size` off (every card as before)."""
        return card_size(text, self._lang(st)) if self.config.card_size else None

    def _card_lines(self) -> int | None:
        call = self.session.call if self.session is not None else None
        return call.card_lines if call is not None else None

    def _bank_check(self, st: "TurnState", final: bool = True) -> str:
        """The BANK CHECK block (prompt.bank_check) for a fast call of a turn with a bank hit, lexical or paraphrase alike."""
        return bank_check(self._bank_rec(st), self._lang(st), final, prepared=bool(self._bank_hint(st)))

    def _check_id(self, st: "TurnState") -> str | None:
        """The entry whose BANK CHECK `_bank_check` puts in a tail right now (None: no block). Set on the call at launch, so the
        verdict rule (`_verdict_src`) knows which hit, if any, the call was asked about."""
        rec = self._bank_rec(st)
        return str(rec["id"]) if rec and rec.get("id") else None

    def _bank_hint(self, st: "TurnState") -> str:
        """The matched bank entry for the tail of a fast call, only with the session's `prefer_bank` directive."""
        call = self.session.call if self.session is not None else None
        return bank_hint(self._bank_rec(st)) if call is not None and call.prefer_bank else ""

    async def _warm(self, model: str, kind: str, lane: int = 0) -> None:
        route = SINGLE_TIER if self.single else warm_route(model)
        req = self.writer.warm_request() if self.single else self._prefix_request(route, 0, WARMUP_TAIL)
        self.last_call_mono[model] = time.monotonic()
        t0 = time.time()
        usage, headers, stop = await self.transport.create(route, req, lane)
        self.limiters[model].update_from_headers(headers)
        cost = spend_usd(model, usage_obj(usage))
        self.spend += cost or 0.0
        self.emitter.metric("", kind, time.time(), model=model, usage=usage, stop_reason=stop,
                            ms=round((time.time() - t0) * 1000, 1), cost_usd=rounded(cost))
        self.trace.warm(kind, t0, time.time(), model=model, route=headers.get("api_route"), usage=usage_obj(usage), stop_reason=stop, cost=cost)

    async def on_start(self, msg: dict) -> None:
        # A tool that names no version (scripts, replays) is taken as it is; the app always names one.
        if msg.get("protocol") not in (None, PROTOCOL):
            self._status("error", f"the app speaks protocol {msg['protocol']}, this brain {PROTOCOL} (release {RELEASE or 'none'})",
                         reason=PROTOCOL_MISMATCH)
            return
        try:
            self.session = load_session(msg["session_dir"])
        except (OSError, KeyError, ValueError) as e:
            self._status("error", f"cannot read session folder: {type(e).__name__}", reason=BAD_SESSION)
            return
        self.lang = msg.get("lang", "en")
        if self.lang not in LANGS:
            self.lang = "en"
        pinned = self.session.call is not None and bool(self.session.call.language)
        if pinned:    # call.json names the language of the cards
            self.lang = self.session.call.language
        # AUTO (owner decisions 7, 8): the cards follow the dominant language, which starts as the language the call started in
        # (Swift sends the session's prepared language, else English). A call.json language is a pin: no AUTO.
        self.lang_auto = msg.get("lang_auto") is True and not pinned
        hint = msg.get("lang_hint")
        self.dominant = DominantLanguage(hint if hint in LANGS else self.lang)
        if self.lang_auto:
            self.emitter.metric("", "lang_dominant", lang=self.dominant.lang, prev=None, reason="start", majority=self.dominant.majority)
        self.mode = "unprepared" if msg.get("mode") == "unprepared" else "prepared"
        self.call_type = resolve_call_type(self.session.path, self.mode == "unprepared")
        self.session = for_call(self.session, self.call_type, self.mode == "unprepared")
        self.route_kind = msg["route"] if msg.get("route") in ("meeting", "phone", "room") else "meeting"
        self.room_auto = "off" if msg.get("room_auto") == "off" else "questions"
        self.events.close()
        self.trace.close()
        logs = None if os.environ.get("VERSE_EVENTS") == "0" else self.session.path
        self.events = EventLog(logs and logs / "events.jsonl")
        self.trace = CallTrace(logs and logs / "calls.jsonl")
        self._t_start = time.time()
        self._set_run(msg.get("run"))
        attach = getattr(self.transport, "set_event_sink", None)
        if callable(attach):
            attach(self._ev)     # API route changes (apiroute.py): api_route_fallback / api_route_primary
        self.can_single, route = answer_path()
        if msg.get("answer_route") in ANSWER_ROUTES and self.can_single:
            route = msg["answer_route"]            # his choice, for a brain that was restarted in the call
        self._ev("start", mode=self.mode, route=self.route_kind, lang=self.lang, room_auto=self.room_auto, call_type=self.call_type,
                 answer_route=route)
        self._me_spec = msg.get("me")
        self._load_me(self._me_spec)
        self._use_route(route)
        if self.embed is not None and (self._bank_embed or self.lib is not None):
            # on the embedding thread, while the pre-warm runs; the library alone starts it with an empty bank
            self.embed.start(self.session.bank if self._bank_embed else {}, self.lang)
        if self.lib is not None:
            self.lib.start()
        self._follow_want = bool(msg.get("follow", self.config.follow_default))
        self._follow_start(msg)
        self._nudges_load()
        self._status("warming", f"pre-warming {' and '.join(self.models)}")
        # Review L3: the pre-warm can take `prewarm_attempts * prewarm_attempt_s` (36 s) on a stalled network. It runs as a task
        # so the input loop goes on reading: `control stop` ends it, everything else waits in `_warm_queue` until it is over.
        self._warm_queue = []
        self._warm_task = self._spawn(self._warm_up())

    async def _warm_up(self) -> None:
        """The pre-warm and its readiness status, then the messages that arrived meanwhile (in order). A halt (no credit, a
        rejected key) drops them: nothing will be answered. Runs as a task; `stop()` cancels it."""
        ok = False
        try:
            ok = await self._prewarm_and_report()
        except asyncio.CancelledError:
            raise
        except Exception as e:  # noqa: BLE001 - a bug here must not leave the call without `ready` and its queue unread
            log.exception("pre-warm failed unexpectedly; starting without a warm connection")
            self._status("ready", f"pre-warm failed ({type(e).__name__}); starting anyway", degraded=True, reason=INTERNAL,
                         **self._ready_extra())
            ok = True
        queued, self._warm_queue = self._warm_queue or [], None
        if not ok:
            if queued:
                log.warning("dropped %d messages queued during a pre-warm that halted", len(queued))
            return
        if self.start_background:
            self.bg.append(self._spawn(self._ping_loop()))
            self.bg.append(self._spawn(self._keepalive_loop()))
        for m in queued:
            if self.stopped.is_set():
                return
            try:
                await self._dispatch(m)
            except Exception:  # noqa: BLE001 - the input loop's HandlerGuard does not see a queued message
                log.exception("handler error in queued %s; the brain goes on", m.get("type"))

    async def _end_warm_for_stop(self) -> None:
        """`control stop` while the pre-warm runs. Lines sent before the stop are handled in order: when live lines are queued
        (a turn, a partial, card now) the pre-warm gets up to `stop_warm_wait_s` to finish, and they are answered as they would have
        been. Otherwise (Swift sends only `history` before `ready`), or after that wait, the pre-warm is cancelled and the queued
        turns and `history` join the transcript without cards, so the final merge covers them."""
        task = self._warm_task
        if task is None or task.done() or self._warm_queue is None:
            return
        live = any(m.get("type") not in ("history", "control", "turn_amend") or m.get("action") == "card_now" for m in self._warm_queue)
        if live:
            await asyncio.wait({task}, timeout=self.config.stop_warm_wait_s)
            if task.done():
                return
        task.cancel()
        queued, self._warm_queue = self._warm_queue, None
        if not queued:
            return
        known = {t.turn_id for t in self.turns}
        added = 0
        for m in queued:
            if m.get("type") == "history":
                self.on_history(m)
                known = {t.turn_id for t in self.turns}
            elif m.get("type") == "turn" and isinstance(m.get("turn_id"), str) and m["turn_id"] not in known:
                known.add(m["turn_id"])
                self.turns.append(Turn(m["turn_id"], str(m.get("speaker", "remote")), str(m.get("text", ""))))
                added += 1
            elif m.get("type") == "turn_amend":
                self.on_turn_amend(m)
        self.emitter.metric("", "warm_queue_at_stop", messages=len(queued), turns_added=added)

    async def _prewarm_and_report(self) -> bool:
        """The pre-warm and the status it ends with. False: the start halted (no credit, a rejected key)."""
        degraded: TransportError | None = None
        try:
            degraded = await self._prewarm()
        except Offline as e:
            self.offline = True
            self._status("offline", f"no connection ({e})", reason=NO_CONNECTION)
        except CreditExhausted:
            self._halt("credit_exhausted", "Max API credit used up", reason=NO_CREDIT)
            return False
        except AuthFailed as e:
            self._halt("error", f"API key rejected ({e})", reason=INVALID_API_KEY)
            return False
        except TransportError as e:   # a 400 on the warm-up request, or an unmapped SDK error: not a reason to drop the call
            degraded = e
        else:
            if degraded is None:
                self._status("ready", f"warm; spend so far ${self.spend:.4f}", **self._ready_extra())
        if degraded is not None:
            # Pre-warm is an optimization: start anyway. The keep-alive loop tries the warm call again on its next check
            # (not after keepalive_idle_s), and the first S/F/D call opens its connection itself if that fails too.
            for m in self.last_call_mono:
                self.last_call_mono[m] = 0.0
            log.warning("pre-warm failed (%s); starting without a warm connection", degraded)
            self.emitter.metric("", "prewarm_degraded", kind=degraded.kind, status=degraded.status)
            self._status("ready", f"pre-warm failed ({degraded.kind}: {degraded}); starting anyway", degraded=True,
                         reason=degraded.kind, **self._ready_extra())
        return True

    async def _prewarm(self) -> TransportError | None:
        """Opens every lane now (pre-warm on one lane, ping on the other) so no connection is opened at t = 0.

        5-8 % of fresh connections on the owner's network stall 10-50 s (bench/RESULTS.md): each attempt is bounded and a stall
        is retried on the other lane. A transient API answer (5xx / `overloaded_error` / 429) is retried too, after a short
        backoff (a 429's `retry-after` is honoured up to `prewarm_retry_max_wait_s`), within the time the stall attempts would
        take. Returns None when warm, or the last transient error when every attempt got one (the caller starts degraded).
        Raises Offline when the last attempt stalled or had no connection; auth, credit and 400 errors propagate at once."""
        cfg = self.config
        loop = asyncio.get_running_loop()
        deadline = loop.time() + cfg.prewarm_attempts * cfg.prewarm_attempt_s
        last: BaseException | None = None
        for attempt in range(cfg.prewarm_attempts):
            warm_lane, ping_lane = attempt % 2, (attempt + 1) % 2
            more = attempt + 1 < cfg.prewarm_attempts
            try:
                await asyncio.wait_for(asyncio.gather(
                    *(self._warm(m, "prewarm", warm_lane) for m in self.models),
                    *(self._ping_one(m, ping_lane) for m in self.ping_models)),
                    timeout=cfg.prewarm_attempt_s)
                return None
            except (Offline, asyncio.TimeoutError) as e:
                last = e
                if more:
                    self._status("warming", f"pre-warm attempt {attempt + 1} stalled ({type(e).__name__}); retrying on lane {(attempt + 1) % 2}")
            except (Overloaded, RateLimited) as e:
                last = e
                if more:
                    wait = cfg.prewarm_backoff_s * (2 ** attempt)
                    if e.retry_after is not None:
                        wait = max(wait, e.retry_after)
                    wait = min(wait, cfg.prewarm_retry_max_wait_s, max(0.0, deadline - loop.time()))
                    self._status("warming", f"pre-warm attempt {attempt + 1} failed ({e.kind}); retrying in {wait:.1f} s")
                    await asyncio.sleep(wait)
        if isinstance(last, TransportError) and not isinstance(last, Offline):
            return last
        raise Offline(f"{type(last).__name__} after {cfg.prewarm_attempts} attempts")

    def _load_me(self, spec: object) -> None:
        """`start.me`: the permanent profile. Absent or null: today's behaviour. Named but unreadable: a `me_missing` notice and
        the session runs without it."""
        self.me = self.about = self.lib = None
        if spec is None:
            return
        assert self.session is not None
        layer = load_me(spec)
        if layer is None:
            self.emitter.notice("me_missing")
            return
        layer = layer.for_call(self.call_type)
        self.me = layer
        self.about = layer.about_block(self.session.pack)
        items = me_conflicts(layer.facts, self.session.pack)
        if items:
            self.emitter.notice("me_conflicts", items=items)
        if layer.chunks and self.embed is not None:
            cfg = self.config
            self.lib = LibraryPath(layer, self.embed, self._spawn, cfg.embed_model, self._on_lib_result,
                                   lambda tid, stage, **kw: self.emitter.metric(tid, stage, **kw),
                                   floor=cfg.me_retrieval_floor, k=cfg.me_retrieval_k)

    @property
    def auto_cards(self) -> bool:
        """Cards appear by themselves. Not in a private call: there he asks for one with the key."""
        return LOADS[self.call_type].auto_cards

    def _set_call_type(self, value: object) -> None:
        """`control call_type`: he said what kind of call this is, or changed it. From the next request on the call reads what that
        type may read; the transcript and the cards on screen stay."""
        if not isinstance(value, str) or value not in CALL_TYPES or self.session is None or value == self.call_type:
            return
        try:
            session = load_session(self.session.path)
        except (OSError, KeyError, ValueError) as e:
            log.warning("the session folder cannot be read again (%s); the call goes on with what it has", type(e).__name__)
            session = self.session
        before, self.call_type = self.call_type, value
        cut = self._drop_older_type(before)
        self.session = for_call(session, value, self.mode == "unprepared")
        self._load_snippet_refs()
        self._load_me(self._me_spec)
        if self.embed is not None and (self._bank_embed or self.lib is not None):
            self.embed.start(self.session.bank if self._bank_embed else {}, self.lang)
        if self.lib is not None:
            self.lib.start()
        if self.follow is not None:
            self._follow_pack = follow_pack_lines(self.session)
        self._ev("call_type", call_type=value, prev=before)
        self.emitter.metric("", "call_type", **self._ready_extra())
        if self.single:
            self.writer.on_call_type(before)
        elif cut is not None and (self.auto_cards or cut.card_now):
            self._answer_cut(cut)
        self._start_rewarm()

    def _start_rewarm(self) -> None:
        if self._rewarm_task is not None:
            self._rewarm_task.cancel()
        if self.start_background and not self.halted:
            self._rewarm_task = self._spawn(self._rewarm())

    async def _rewarm(self) -> None:
        """Writes the new prefix to the cache before the next question needs it. The short wait is for a second click."""
        await asyncio.sleep(1.5)
        for m in self.models:
            try:
                await self._warm(m, "rewarm")
            except TransportError as e:
                log.warning("warming the changed prompt failed: %s", e)

    def _drop_older_type(self, before: str | None) -> TurnState | None:
        """The call type has changed from `before`. What was started ahead for an open turn, the held card and the passages found in
        his files go in any case. When `before` read something the new type may not read, everything that is not on screen yet goes
        too, also an answer in the middle of a line: what is on screen stays, nothing is added to it, and no request holds a line of it,
        whichever route wrote it. Returns the turn whose answer was cut off, when it is still the current one."""
        self._drop_held("call_type")
        for st in self.ts.values():
            self._drop_speculation(st)
            st.me_hits = []
        if not reads_more(before, self.call_type):
            return None
        self._forget_shown()
        cut = None
        for st in self.ts.values():
            if not st.finished:
                continue
            if st.decider is not None:
                st.decider.cancel()
            if (st.fast is not None and st.fast.unseen
                    and (st.turn_id == self.latest_remote_turn or self._regen_current(st.turn_id))):
                cut = st
        for c in self.calls:
            if c.unseen:
                c.discard("call_type")
        if cut is None or cut.turn_id != self._regen or not self._same_card(cut):
            self._end_regen()                 # else it is asked again under its own id, and that answer ends it
        return cut

    def _forget_shown(self) -> None:
        """Everything written so far came from more than the call may read now: no later request holds a line of it, whichever route wrote
        it and whether or not its turn is over. The notes of the call stay for him, on screen and on disk."""
        self._own.forget()
        self._said.clear()
        self.writer.forget()
        for st in self.ts.values():
            st.regen_avoid = ""
        if self.follow is not None and self.follow.turn_id is not None:      # a follow card is written from the card on screen
            self.follow.end("call_type")
            self._follow_apply()
            self.follow.forget()
        self._kept, self.running = self._kept.plus(self.running), Running()
        self._final_n, self._final_events = -1, []
        if self._summary_written and not self._kept.is_empty():      # a finished summary came from more too: it is written again at the end
            self._write_summary(self._kept, note=f"to be written again; {OLDER_NOTES}", n=len(self.turns))

    @staticmethod
    def _line_out(st: TurnState) -> bool:
        return any("visible" in c.t for c in (st.fast, st.d_call) if c is not None)

    def _same_card(self, st: TurnState) -> bool:
        """An answer that was cut off can start again on its own card: nothing of it is on screen yet."""
        return st.fast.tier == "F" and not self._line_out(st)

    def _answer_cut(self, st: TurnState) -> None:
        """Asks the question of an answer that a change of the call type cut off again, with what the new type may read."""
        if self._same_card(st):
            self._answer_again(st)
            return
        # The screen already shows (or, for an S, has selected) the old card under this turn's id: the new one needs an id of its own.
        self._regenerate({"turn": st.turn_id}, why="call_type")
        if self._regen is not None:
            st.answered_by, st.answered_text = self._regen, st.final_text

    @staticmethod
    def _drop_speculation(st: TurnState) -> None:
        """Discards what was started on the partials of a turn; its next partial may start again."""
        if st.d_timer is not None and not st.d_timer.done():
            st.d_timer.cancel()
        if st.finished and st.fast is not None:
            return                   # its answer is under way or on screen
        for c in st.s_calls:
            c.discard()
        if st.d_call is not None:
            st.d_call.discard()
        st.s_calls, st.d_call, st.last_fire_text = [], None, None

    def _set_lang(self, lang: object) -> None:
        """`control lang`: the session language from now on (Swift restarts its engines). The bank matcher and follow mode
        follow the language: they are on only where their thresholds were tuned."""
        if not isinstance(lang, str) or lang not in LANGS or lang == self.lang:
            return
        self.lang = lang
        self.emitter.metric("", "lang_change", lang=lang)
        want = lang in self.config.embed_langs and not self.single
        if self.embed is not None and self.session is not None:
            if want:
                self._bank_embed = True
                self.embed.start(self.session.bank, lang)     # the index is built from the phrases of this language
            else:
                self._bank_embed = False
        self._follow_resync()

    def _set_lang_auto(self, on: bool) -> None:
        """`control lang_auto`: AUTO on or off mid-call. Off pins the cards to the session language (the `control lang` that
        follows names it); on starts the dominant language from the session language. A call.json language stays a pin."""
        if self.session is not None and self.session.call is not None and self.session.call.language:
            return
        if on == self.lang_auto:
            return
        self.lang_auto = on
        if on:
            self.dominant = DominantLanguage(self.lang)
        self.emitter.metric("", "lang_auto", on=on, lang=self.dominant.lang if on else self.lang)
        if on:
            self.emitter.metric("", "lang_dominant", lang=self.dominant.lang, prev=None, reason="auto_on",
                                majority=self.dominant.majority)

    def _set_route(self, msg: dict) -> None:
        """`control route`: the audio route changed in the running call (Swift swapped its listen pipeline in place). The session,
        the transcript, the cached prefix and the open turns stay. Only what depends on the route changes: the room route's
        automatic-card gate (`room_auto`, when given) and follow mode, which is off in the room route (no `me` channel) and
        comes back with the meeting. `follow` (when given) is the user's setting, as `start.follow` was, so a call that began
        in the room can still turn follow on when it moves to the meeting."""
        route = msg.get("route")
        if route not in ("meeting", "phone", "room"):
            return
        if "room_auto" in msg:
            self.room_auto = "off" if msg.get("room_auto") == "off" else "questions"
        if "follow" in msg:
            self._follow_want = bool(msg.get("follow"))
        if route != self.route_kind:
            self.route_kind = route
            self.emitter.metric("", "route_change", route=route)
            self._ev("route", route=route)
        self._follow_resync()

    def _follow_resync(self) -> None:
        """Follow mode after the language or the route changed: starts, stops or keeps it. A change that leaves it as it was
        (English to English, a lang control that repeats the route) keeps the running machine and the card it follows."""
        if self.session is None:
            return
        on = self._follow_want and self.lang in self.config.follow_langs and not self.single
        if on == self.follow_on and (self.follow is not None) == on:
            return
        self._follow_start({"follow": self._follow_want})

    def _card_now(self) -> None:
        """`control card_now`: answer the latest remote/room turn now. The open partial if there is one, else the last final.
        The cue, kind and addressee gates are skipped; the card is a normal F (+ D) answer on a turn id `now-<n>`."""
        t0 = time.time()
        if self.session is None or self.halted or self.closing:
            return
        if self.single:
            return self.writer.card_now()
        src: TurnState | None = None
        text, final = "", True
        open_st = self.ts.get(self.active_remote) if self.active_remote else None
        if open_st is not None and not open_st.finished and open_st.partial.strip():
            src, text, final = open_st, open_st.partial, False
        else:
            last = next((t for t in reversed(self.turns) if t.speaker in REMOTE_SPEAKERS and t.text.strip()), None)
            if last is not None:
                text = last.text
                src = self.ts.get(last.turn_id)
        if not text.strip():
            self.emitter.metric("", "card_now_empty")
            return
        self._drop_held("card_now")
        nid = f"now-{next(self._now_seq)}"
        self._ev("card_now", turn=nid, partial=not final, words=len(tokens(text)), text=clip(text))
        st = self._ts(nid)
        st.finished, st.finished_at, st.final_text = True, time.monotonic(), text
        st.kind, st.addressee, st.card_now, st.card_now_t0 = "question", "me", True, t0
        st.card_now_partial = not final
        st.lang = src.lang if src is not None else None
        st.turns_before = list(self.turns)
        if src is not None:
            st.me_hits = list(src.me_hits)
        if not final and src is not None:
            # the open turn is answered now: drop its speculation; its endpoint will not answer a second time
            for c in src.s_calls:
                c.discard()
            if src.d_call:
                src.d_call.discard()
            if src.d_timer is not None and not src.d_timer.done():
                src.d_timer.cancel()
        if src is not None:
            src.answered_by, src.answered_text = nid, text
        self.latest_remote_turn = nid
        self.emitter.metric(nid, "card_now_request", partial=not final, words=len(tokens(text)), hits=len(st.me_hits),
                            source=src.turn_id if src is not None else None)
        self._lib_final(st)
        self._endpoint(st)

    def _turn_text(self, turn_id: str) -> str:
        """The words of turn `turn_id` as the brain heard them: its final text, else its open partial, else the transcript row."""
        st = self.ts.get(turn_id)
        if st is not None and (st.final_text.strip() or st.partial.strip()):
            return st.final_text if st.final_text.strip() else st.partial
        row = next((t for t in reversed(self.turns) if t.turn_id == turn_id), None)
        return row.text if row is not None else ""

    def _regen_in_flight(self) -> bool:
        st = self.ts.get(self._regen) if self._regen else None
        if st is None or st.fast is None:
            return False
        return not st.fast.done.is_set()

    def _regenerate(self, msg: dict, why: str | None = None) -> None:
        """`control regenerate`: answer the question of the card on screen again, at once (the island's button, ⌥⌘R). The card-now
        path on a new `now-<n>` turn, for that turn's words rather than the latest ones; listening and the other turns' cards go
        on untouched. `lang` names the language of the new answer; with `reset` (AUTO) the dominant language is reset to it first.
        With `avoid` (the SAY line on screen) the new answer is a fresh variant, not the same text: it is told the line this brain wrote
        on that card under the present call type (`_said`), never one that only the app remembers. One at a time: a regenerate while
        the previous one's fast card is still streaming is ignored (`regenerate_busy`). `why`: not he asked for it."""
        t0 = time.time()
        if self.session is None or self.halted or self.closing:
            return
        if self.single:
            return self.writer.regenerate(msg)
        of = msg.get("turn") if isinstance(msg.get("turn"), str) else ""
        if self._regen_in_flight():
            self.emitter.metric("", "regenerate_busy", of=of or None, by=self._regen)
            return
        text = self._turn_text(of) if of else ""
        if not text.strip() and isinstance(msg.get("question"), str):
            text = msg["question"]
        if not text.strip():
            self.emitter.metric("", "regenerate_empty", of=of or None)
            return
        lang = msg.get("lang") if msg.get("lang") in LANGS else None
        reset = self.reset_lang(msg)
        src = self.ts.get(of) if of else None
        nid = f"now-{next(self._now_seq)}"
        st = self._ts(nid)
        st.finished, st.finished_at, st.final_text = True, time.monotonic(), text
        st.kind, st.addressee, st.card_now, st.card_now_t0 = "question", "me", True, t0
        st.lang = lang or (src.lang if src is not None else None)
        st.regen_of, st.regen_lang = of or None, lang
        wrote, line = self._said.get(of, (None, ""))
        st.regen_avoid = clip(line, CARD_FULL_CHARS) if msg.get("avoid") and wrote == self.call_type else ""
        st.turns_before = list(self.turns)
        if src is not None:
            st.me_hits = list(src.me_hits)
        self._regen = nid
        # Not `latest_remote_turn`: regenerate answers an earlier card while the call goes on, so the newest remote question keeps
        # its retries (`retry_ok`) and its late bank hits; the regenerated turn's own calls may retry through `_regen_turn`.
        self._regen_turn = (nid, self.latest_remote_turn)
        self._ev("regenerate", turn=nid, of=of or None, lang=lang, reset=reset or None, words=len(tokens(text)), why=why)
        self.emitter.metric(nid, "regenerate", of=of or None, lang=lang, reset=reset, question=clip(text, 200))
        self._lib_final(st)
        self._endpoint(st)
        if st.fast is None:            # nothing was launched (no lane free, a halt): nothing is in flight
            self._end_regen()

    def _end_regen(self) -> None:
        """The regenerate in flight brings no answer any more. The app's button waits for this."""
        nid, self._regen = self._regen, None
        if nid is not None:
            self.emitter.metric(nid, "regenerate_done", id=None)

    def reset_lang(self, msg: dict) -> bool:
        """`regenerate` with `reset`: the call's dominant language becomes the one he asked for (AUTO only)."""
        lang = msg.get("lang")
        if msg.get("reset") is not True or lang not in LANGS or not self.lang_auto:
            return False
        before = self.dominant.lang
        self.dominant.reset(lang)
        self.emitter.metric("", "lang_dominant", lang=self.dominant.lang, prev=before, reason="regenerate",
                            majority=self.dominant.majority)
        self._ev("lang_dominant", lang=self.dominant.lang, prev=before, reason="regenerate")
        return True

    def _card_mark(self, msg: dict) -> None:
        """`card_mark`: the owner marked the card on screen GOOD or BAD (or pressed the same mark again: `cleared`). Only written
        to events.jsonl for the after-call review (persona/rows.py `read_marks`); the card pipeline is not touched. The turn and
        question come from the card's own call when the brain knows it, else from the message."""
        card, mark = msg.get("card"), msg.get("mark")
        if not isinstance(card, str) or not card.strip() or mark not in MARKS:
            return
        call = next((c for c in reversed(self.calls) if c.id == card), None)
        turn = call.turn_id if call is not None else self.writer.turn_of(card) or (msg.get("turn") if isinstance(msg.get("turn"), str) and msg["turn"] else None)
        question = self._turn_text(turn) if turn else ""
        if not question.strip() and isinstance(msg.get("question"), str):
            question = msg["question"]
        self._ev("card_mark", card=card, mark=mark, turn=turn, question=clip(question) if question.strip() else None)

    def on_first_text(self, call: Call) -> None:
        if call.tier != "F" or not call.turn_id.startswith("now-"):
            return
        st = self.ts.get(call.turn_id)
        if st is not None and st.card_now_t0:
            t0, st.card_now_t0 = st.card_now_t0, 0.0
            self.emitter.metric(call.turn_id, "card_now", ms=round((time.time() - t0) * 1000, 1), id=call.id)

    # ------------------------------------------------------------------ the me library (retrieval for a remote turn)
    def _lib_partial(self, st: TurnState) -> None:
        if self.lib is None or not st.cue or len(tokens(st.partial)) < self.config.me_retrieval_min_words:
            return
        self.lib.submit(st.turn_id, st.partial)

    def _lib_final(self, st: TurnState) -> None:
        """One retrieval on the final text. F does not wait for it (it uses the hits of the partials); D waits briefly."""
        if self.lib is None or st.me_final is not None or len(tokens(st.final_text)) < self.config.me_retrieval_min_words:
            return
        if self.lib.submit(st.turn_id, st.final_text, final=True):
            st.me_final = asyncio.Event()

    def _on_lib_result(self, job, hits: list, ms: float, wait_ms: float) -> None:
        self.emitter.metric(job.turn_id, "me_retrieval", ms=round(ms, 2), wait_ms=round(wait_ms, 2), hits=len(hits),
                            top=round(hits[0].score, 4) if hits else None, ids=[h.chunk.id for h in hits],
                            final=job.final, words=len(tokens(job.text)))
        st = self.ts.get(job.turn_id)
        if st is None or self.lib is None:       # None: the call type changed while it searched
            return
        if job.final or st.me_final is None or not st.me_final.is_set():
            st.me_hits = hits
        if job.final and st.me_final is not None:
            st.me_final.set()

    async def _lib_wait_final(self, st: TurnState) -> None:
        ev = st.me_final
        if ev is None or ev.is_set() or self.lib is None:
            return
        t0 = time.monotonic()
        try:
            await asyncio.wait_for(ev.wait(), self.config.me_retrieval_final_wait_s)
        except asyncio.TimeoutError:
            pass
        self.emitter.metric(st.turn_id, "me_final_wait", ms=round((time.monotonic() - t0) * 1000, 1), got=ev.is_set())

    def _files(self, st: TurnState) -> str:
        """FROM <OWNER>'S FILES for a tail: the turn's hits, without the chunks the pack already carries as a snippet."""
        if self.lib is None or not st.me_hits:
            return ""
        cfg = self.config
        limit = cfg.me_retrieval_k if self.unprepared else cfg.me_retrieval_k_prepared
        sel = select_hits(st.me_hits, self._snippet_refs, limit, cfg.me_files_max_chars)
        return files_block([(h.chunk.id, h.chunk.source, h.chunk.text) for h in sel])

    def _room_ok(self, st: TurnState, n_words: int) -> bool:
        """Room route, before D: an automatic card needs a question cue and enough words."""
        return self.room_auto != "off" and st.cue and n_words >= self.config.room_min_words

    async def _ping_one(self, model: str, lane: int) -> None:
        r = await self.transport.ping(model, lane)
        self.limiters[model].update_from_headers(r.get("headers", {}))

    async def _ping_all(self) -> None:
        """One lost ping on a busy Mac or a weak Wi-Fi is not a lost connection: he reads "no connection" only after a second one."""
        for again in (False, True):
            try:
                await asyncio.gather(*(self._ping_one(m, lane) for m in self.ping_models for lane in (0, 1)))
                return
            except Offline:
                if again or self.offline:
                    raise
                await asyncio.sleep(self.config.ping_again_s)

    async def _ping_loop(self) -> None:
        while not self.stopped.is_set():
            await asyncio.sleep(self.config.offline_ping_every_s if self.offline else self.config.ping_every_s)
            if self.halted:
                continue
            try:
                await self._ping_all()
            except Offline:
                if not self.offline:
                    self.offline = True
                    self._status("offline", "no connection (ping failed)", reason=NO_CONNECTION)
                continue
            except TransportError as e:
                log.warning("ping error: %s", e)
                continue
            if self.offline:
                self.offline = False
                self._status("ready", "back online", **self._ready_extra())
                # The ping shows a connection, not that a request works: the keep-alive loop sends one on its next check.
                for m in self.last_call_mono:
                    self.last_call_mono[m] = 0.0
                self._retry_pending()
                self.writer.back_online()

    async def _keepalive_loop(self) -> None:
        while not self.stopped.is_set():
            await asyncio.sleep(self.config.keepalive_check_s)
            if self.halted or self.offline or self.session is None:
                continue
            for model in self.models:
                if time.monotonic() - self.last_call_mono[model] >= self.config.keepalive_idle_s:
                    try:
                        await self._warm(model, "keepalive")
                    except TransportError as e:
                        log.warning("keep-alive %s failed: %s", model, e)

    # ------------------------------------------------------------------ call plumbing
    def _launch(self, tier: str, turn_id: str, text: str, tail: str, turns: list[Turn], *, buffered: bool,
                probe: bool = False, size: str | None = None) -> Call | None:
        if self.halted or self.session is None:
            return None
        st = self.ts.get(turn_id)
        if st is not None and st.superseded_by is not None:
            # a piece of an utterance that a later piece continues (`continues`): the joined turn answers it, nothing more for it
            self.emitter.metric(turn_id, "dropped_continues", tier=tier, by=st.superseded_by)
            self._ev("call_dropped", turn=turn_id, tier=tier, reason="continues", by=st.superseded_by, launched=False)
            return None
        if st is not None and st.tail_of is not None:
            # a continuation that added nothing to a question already answered on screen (`_tail_drop`): never answered by itself
            self.emitter.metric(turn_id, "dropped_tail", tier=tier, by=st.tail_of)
            self._ev("call_dropped", turn=turn_id, tier=tier, reason="tail", by=st.tail_of, launched=False)
            return None
        if self.config.budget_usd is not None and self.spend >= self.config.budget_usd:
            self._halt("error", f"budget cap ${self.config.budget_usd:.2f} reached")
            return None
        # summaries ride the S/F and D tuples (and their caches); V (the bank verdict check) is an F request cut short
        route = {"R": "S", "A": "D", "V": "F"}.get(tier, tier)
        max_tokens = {"R": self.config.summary_max_tokens, "A": self.config.final_max_tokens,
                      "V": self.config.verdict_check_max_tokens}.get(tier)
        # The summary of a call on the single route is written by that route's model. It keeps its own prompt: a card's says nothing about one.
        params = request_params("final_single") if tier == "A" and self.single else route_params(route, max_tokens=max_tokens)
        req = build_request(route, params, self.session.pack_for_model, turns, tail, self.about, self._directives(route))
        model = req["model"]
        est_in = (sum(len(b.get("text", "")) for b in req["messages"][0]["content"]) + len(self.about or "")) // 4
        if not self.limiters[model].try_acquire(est_in, req["max_tokens"]):
            self.emitter.metric(turn_id, "dropped_rate_bucket", tier=tier)
            self._ev("call_dropped", turn=turn_id, tier=tier, reason="rate_bucket", launched=False)
            if tier in ("D", "A"):
                self._status("rate_limited", "client-side token bucket empty", **self._names(turn_id=turn_id))
            return None
        if st is not None and st.supersede_pending:
            self._supersede_pieces(st)     # the joined question is launched now: the earlier pieces' calls give way to it
        # V is sent with F's request but its own route label ("V"; the transport only tells D apart), so the fake transport, the
        # tests and the metrics can tell the hidden verdict check from an answer call
        call = Call(self, tier, turn_id, text, req, buffered=buffered, route="V" if tier == "V" else route, probe=probe,
                    size=size)
        if tier == "A" and self.single:
            call.trace_extra = {"role": "final_single"}
        self.calls.append(call)
        self.last_call_mono[model] = time.monotonic()
        call.task = self._spawn(call.run())
        return call

    def _names(self, **ids) -> dict:
        """The turn and call a status is about. On the single route a status tells the state of the brain and names none."""
        return {} if self.single else ids

    def _hedge_after(self, call: Call) -> float | None:
        if call.tier in ("R", "A", "K"):   # a duplicate summary or nudge check is pure cost: no hedging
            return None
        return self.config.hedge_after_s_d if call.route == "D" else self.config.hedge_after_s

    def _route_racing(self, call: Call) -> bool:
        racing = getattr(self.transport, "route_racing", None)
        try:
            return bool(racing(call.request)) if racing is not None else False
        except Exception:  # noqa: BLE001 - a diagnosis hook must never fail a call
            return False

    @staticmethod
    def _route_metrics(stream) -> dict:
        """With a base URL the stream is an apiroute.RoutedStream: which route answered (`api_route`) and whether its route race
        started the paid direct duplicate (`route_hedged`). Nothing for a direct stream, so the metric stays as it was."""
        hedged = getattr(stream, "hedged", None)
        route = getattr(stream, "route", None)
        if not isinstance(hedged, bool) or not isinstance(route, str):
            return {}
        return {"api_route": route, "route_hedged": hedged}

    async def hedged_stream(self, call: Call) -> None:
        """Run the call on lane 0; if no first byte after `hedge_after_s`, start a duplicate on lane 1.
        The first lane to deliver an event wins; the other is cancelled and its stream closed."""
        winner: list[int] = []
        first = asyncio.Event()
        tasks: dict[int, asyncio.Task] = {}

        async def attempt(lane: int) -> None:
            stream = await self.transport.open_stream(call.route, call.request, lane)
            try:
                async for ev in stream:
                    if not winner:
                        winner.append(lane)
                        call.winner_lane = lane
                        call.new_connection = getattr(stream, "new_connection", None)
                        call.api_route = self._route_metrics(stream).get("api_route", "direct")
                        self.limiters[call.model].update_from_headers(getattr(stream, "headers", {}) or {})
                        call._stage("first_byte", lane=lane, new_connection=call.new_connection, **self._route_metrics(stream))
                        first.set()
                        for other, t in tasks.items():
                            if other != lane and not t.done():
                                t.cancel()
                    elif winner[0] != lane:
                        return
                    call._on_event(ev)
            finally:
                await stream.aclose()

        loop = asyncio.get_running_loop()
        lane0 = call.lane
        hedge_after = self._hedge_after(call)
        tasks[lane0] = loop.create_task(attempt(lane0))
        try:
            waiter = loop.create_task(first.wait())
            try:
                await asyncio.wait({waiter, tasks[lane0]}, timeout=hedge_after, return_when=asyncio.FIRST_COMPLETED)
            finally:
                waiter.cancel()
            if hedge_after is not None and not first.is_set() and not tasks[lane0].done():
                if self._route_racing(call):
                    # The transport is racing this request's proxy stream against the direct API (apiroute.RoutedStream): its
                    # duplicate already goes to another host over another connection, a lane-1 one would go to the same proxy.
                    call._stage("hedge_route", after_s=hedge_after)
                else:
                    call.hedged = True
                    call._stage("hedge", after_s=hedge_after)
                    tasks[1 - lane0] = loop.create_task(attempt(1 - lane0))
            results = await asyncio.gather(*tasks.values(), return_exceptions=True)
        finally:
            for t in tasks.values():
                if not t.done():
                    t.cancel()
        by_lane = dict(zip(tasks.keys(), results))
        if winner:
            r = by_lane[winner[0]]
            if isinstance(r, BaseException) and not isinstance(r, asyncio.CancelledError):
                raise r
            return
        errs = [r for r in results if isinstance(r, TransportError)]
        if errs:
            raise errs[0]
        others = [r for r in results if isinstance(r, BaseException) and not isinstance(r, asyncio.CancelledError)]
        if others:
            raise TransportError(type(others[0]).__name__)

    def retry_ok(self, call: Call, e: TransportError) -> bool:
        if call.discarded or self.halted or call.first_text_seen:  # never replay text already streamed
            return False
        if isinstance(e, RateLimited) and e.retry_after is not None and e.retry_after > self.config.d_retry_max_wait_s:
            return False
        if call.tier == "A":   # the final summary belongs to the whole meeting, not to one turn
            return True
        # still relevant: the turn is the newest remote turn (or still being spoken), or the newest regenerate while no newer
        # remote turn has started since it was asked
        return call.turn_id in (self.latest_remote_turn, self.active_remote) or self._regen_current(call.turn_id)

    def _regen_current(self, turn_id: str) -> bool:
        """`turn_id` is the newest regenerate's turn and no remote turn has started since it was asked."""
        return self._regen_turn is not None and self._regen_turn == (turn_id, self.latest_remote_turn)

    def on_call_error(self, call: Call, e: TransportError) -> None:
        log.warning("call %s (%s) failed: %s", call.id, call.tier, e)
        if call.tier == "K":
            return   # a nudge check is silent whatever went wrong (no status, no halt): the answer calls report it themselves
        if isinstance(e, CreditExhausted):
            self._halt("credit_exhausted", "Max API credit used up", reason=NO_CREDIT)
        elif isinstance(e, AuthFailed):
            self._halt("error", f"API key rejected ({e})", reason=INVALID_API_KEY)
        elif isinstance(e, Offline):
            if not self.offline:
                self.offline = True
                self._status("offline", "no connection (network error)", reason=NO_CONNECTION)
            st = self.ts.get(call.turn_id)
            if st is not None and st.finished and call.tier in ("F", "D") and not call.discarded:
                self.pending_turn = call.turn_id
        elif isinstance(e, RateLimited):
            if call.tier in ("D", "A"):
                self._status("rate_limited", "429 from the API", **self._names(turn_id=call.turn_id, id=call.id))
            # S/F: dropped silently (the metric records it)
        elif call.tier in ("R", "C"):
            pass   # a failed rolling pass or follow card is silent (the metric records it); the original card stays
        elif isinstance(e, BadRequest):
            self._status("error", f"request rejected: {e}", **self._names(turn_id=call.turn_id, id=call.id))
        else:
            if call.tier in ("D", "A") or not call.buffered:
                self._status("error", f"{e.kind}: {e}", **self._names(turn_id=call.turn_id, id=call.id))

    def on_call_done(self, call: Call) -> None:
        if call.usage:
            cost = call.cost() or 0.0
            self.spend += cost
            if call.tier in ("R", "A"):
                self.summary_spend += cost
        if call.tier == "K":
            self._nudge_done(call)   # nothing else: no status, no card log, no summary pass started from here
            return
        if call.stop_reason == "refusal" and call.tier in ("S", "F", "D") and not call.buffered and not call.discarded:
            self._status("refusal", f"{call.tier} declined this turn", turn_id=call.turn_id, id=call.id)
        self._log_card_done(call)
        if call.tier == "F" and self._regen is not None and call.turn_id == self._regen:
            st = self.ts.get(call.turn_id)
            if st is None or st.fast is call or st.fast is None or st.fast.done.is_set():
                self._regen = None
                self.emitter.metric(call.turn_id, "regenerate_done", id=call.id,
                                    error=call.error.kind if call.error is not None else None, discarded=call.discarded or None)
        if call.tier in ("S", "F", "V"):
            st = self.ts.get(call.turn_id)
            if st is not None and (st.fast is call or st.check_call is call):
                self._maybe_verdict(st)      # a call that ended without a BANK line: the card was not confirmed
        if call.tier == "R":
            self._rolling_done(call)
        if call.tier == "C":
            self._follow_c_done(call)
        if self.config.budget_usd is not None and self.spend >= self.config.budget_usd and not self.halted:
            self._halt("error", f"budget cap ${self.config.budget_usd:.2f} reached")
        self._maybe_roll()

    # ------------------------------------------------------------------ partials: S and early D
    def on_partial(self, msg: dict) -> None:
        if msg.get("speaker") == "room":
            me_msg, msg = self._room_route(msg, final=False)
            if me_msg is not None:
                self._follow_me(me_msg, final=False)
            if msg is None:
                return
        if msg.get("speaker") == "me":
            self._follow_me(msg, final=False)
            return
        if msg.get("speaker") not in REMOTE_SPEAKERS or self.session is None:
            return
        tid = msg["turn_id"]
        if self.active_remote and self.active_remote != tid:
            old = self.ts.get(self.active_remote)
            if old is not None and not old.finished:   # abandoned turn (no endpoint arrived)
                for c in old.s_calls:
                    c.discard()
                if old.d_call:
                    old.d_call.discard()
        self.active_remote = tid
        self._last_partial_t = time.monotonic()
        st = self._ts(tid)
        if st.finished:
            return
        self._follow_remote_activity()         # a late partial of a closed turn is not "the remote speaks again"
        text = msg.get("text", "")
        now = time.monotonic()
        st.cue = bool(msg.get("cue"))
        st.room = st.room or msg.get("speaker") == "room"
        st.lang = msg_lang(msg) or st.lang
        st.continues = turn_continues(msg) or st.continues
        if not self.auto_cards or self.single:
            st.partial = text                  # for card now
            if self.auto_cards:
                self._lib_partial(st)          # the answer does not wait for his files: it takes what is found by then
            return
        if text != st.partial:
            st.partial = text
            st.partial_changed = now
            if st.d_timer is not None and not st.d_timer.done():
                st.d_timer.cancel()
            st.d_timer = self._spawn(self._d_stable_check(tid, now))
        self._maybe_fire_s(st, now)
        self._embed_partial(st)
        self._lib_partial(st)

    def _maybe_fire_s(self, st: TurnState, now: float) -> None:
        cfg = self.config
        words = tokens(st.partial)
        if not st.cue or len(words) < cfg.s_min_new_words:
            return
        if st.room and not self._room_ok(st, len(words)):
            return
        if st.last_fire_text is not None:
            if edit_distance(tokens(st.last_fire_text), words) < cfg.s_min_new_words:
                return
            if now - st.last_fire_t < cfg.s_min_gap_s:
                return
        if sum(1 for c in st.s_calls if not c.done.is_set()) >= cfg.s_max_inflight:
            return
        if len(st.s_calls) >= cfg.s_max_per_turn:
            return
        size = self._size(st, st.partial)
        call = self._launch("S", st.turn_id, st.partial,
                            fast_tail(st.partial, self._answer_lang(st, st.partial), final=False, files=self._files(st), bank=self._bank_hint(st),
                                      size=size, card_lines=self._card_lines(), check=self._bank_check(st, final=False)),
                            list(self.turns), buffered=True, size=size)
        if call is not None:
            call.check_id = self._check_id(st)
            st.s_calls.append(call)
            st.last_fire_text = st.partial
            st.last_fire_t = now

    def _strong_bank(self, st: TurnState) -> bool:
        # D-skip is for Swift's n-gram hits only: an embedding score is on another scale and paraphrase hits are less
        # certain, so D always runs for them.
        return (st.bank_hit is not None and st.bank_hit.via != "embed"
                and st.bank_hit.score >= self.config.bank_skip_score)

    def _shown_opener_guess(self, st: TurnState) -> str | None:
        for c in sorted(st.s_calls, key=lambda c: c.seq, reverse=True):
            if c.say_line and not c.discarded and c.stop_reason != "refusal":
                return c.say_line
        if st.bank_hit and self.session and st.bank_hit.bank_id in self.session.bank:
            return self.session.bank[st.bank_hit.bank_id].get("opener")
        return None

    def _bank_rec(self, st: TurnState) -> dict | None:
        if st.bank_hit and self.session:
            return self.session.bank.get(st.bank_hit.bank_id)
        return None

    async def _d_stable_check(self, tid: str, changed_at: float) -> None:
        await asyncio.sleep(self.config.d_stable_s)
        st = self.ts.get(tid)
        if st is None or st.finished or st.d_call is not None or st.partial_changed != changed_at:
            return
        if len(tokens(st.partial)) < self.config.d_min_words:
            return
        if not (st.cue or st.bank_hit is not None) or self._strong_bank(st):
            return
        if st.room and not self._room_ok(st, len(tokens(st.partial))):
            return
        st.d_call = self._fire_d(st, st.partial, final=False, buffered=True)

    def _fire_d(self, st: TurnState, text: str, *, final: bool, buffered: bool, opener: str | None = None) -> Call | None:
        size = self._size(st, text)
        if size == "short":              # small talk and logistics: the SAY line is the whole card, there is no detail to add
            self.emitter.metric(st.turn_id, "d_skipped", reason="short_card")
            return None
        shown = opener if opener is not None else self._shown_opener_guess(st)
        rec = self._bank_rec(st)
        tail = deep_tail(text, self._answer_lang(st, None if st.finished else text), final, shown, rec, self._files(st), size=size)
        turns = st.turns_before if st.finished else list(self.turns)
        call = self._launch("D", st.turn_id, text, tail, turns, buffered=buffered, size=size)
        if call is not None and rec is not None:
            call.bank_ref = str(rec.get("id"))
        return call

    # ------------------------------------------------------------------ F3: paraphrase matcher (embedding)
    def _embed_partial(self, st: TurnState) -> None:
        """Queue the partial for the embedding thread when the cheap gates pass. Never blocks the loop."""
        e = self.embed
        if e is None or not self._bank_embed or self.session is None or not self.session.bank or e.state not in ("ready", "loading"):
            return                                         # no bank (an unprepared call): the matcher is idle
        if st.bank_hit is not None and st.bank_hit.via != "embed":   # Swift's n-gram already hit this turn
            return
        if st.continues is not None:
            # A continuation piece: its own few words carry none of the question it continues ("can you say more about
            # that" scored alone matched an unrelated prepared opener). Both partial lanes stay off; the final pass scores
            # the joined text once the turn closes.
            st.embed_match.reset()
            st.embed_clause.reset()
            e.drop(st.turn_id)
            if not st.embed_skip_logged:
                st.embed_skip_logged = True
                self._ev("embed_skip", turn=st.turn_id, reason="continues", of=st.continues)
            return
        if not st.cue or len(tokens(st.partial)) < self.config.embed_min_words:
            st.embed_match.reset()
            st.embed_clause.reset()
            e.drop(st.turn_id)
            return
        e.submit(st.turn_id, st.partial, clause=question_clause(st.partial, self._lang(st), self.config.embed_min_words))

    def _embed_final(self, st: TurnState) -> None:
        """One embedding match on the final text of a remote turn that closed with no bank hit (Swift's n-gram or the
        brain's own). Rescues a paraphrase whose partials never matched (no cue yet, too few words, a recognizer that
        delivered the question in one burst) and a hit the consecutive-partials gate was one evaluation short of. The result
        comes back through `_on_embed_result`, and a statement/fragment turn is then answered through `_late_hit`
        (once; an escalated probe stands, a newer turn or the window ends it)."""
        e = self.embed
        if (e is None or not self._bank_embed or self.session is None or not self.session.bank
                or not self.config.embed_final_pass or e.state not in ("ready", "loading")):
            return
        if st.embed_final_queued or st.bank_hit is not None or st.addressee == "other":
            return
        if self.halted or self.session is None or len(tokens(st.final_text)) < self.config.embed_min_words:
            return
        st.embed_final_queued = True
        self.emitter.metric(st.turn_id, "embed_final_queued", kind=st.kind, words=len(tokens(st.final_text)))
        # the final text is the joined chain when the turn continues earlier pieces: its clause and heads may open in an
        # earlier piece (a question cut in two). When this piece holds a question anchor of its own, its heads start there:
        # a head from the earlier piece's question would score that older question again.
        lang, mw = self._lang(st), self.config.embed_min_words
        first = 0
        if st.pieces and st.chain_text:
            n_chain = len(st.chain_text.split())
            if any(a >= n_chain for a in question_anchors(st.final_text, lang)):
                first = n_chain
        e.submit(st.turn_id, st.final_text, final=True, clause=question_clause(st.final_text, lang, mw),
                 heads=question_heads(st.final_text, lang, mw, self.config.embed_head_words, self.config.embed_head_cap,
                                      self.config.embed_head_min_trail, first=first) if self.config.embed_heads else None)

    @staticmethod
    def _embed_lane(lane: str, at: int, text: str, sc: Scores | None, rule) -> dict:
        """One lane of an embedding job as the events.jsonl `embed` event records it: where its text starts in the job's text
        (`at`, word index), its length, the top two entries and their cosines, support, isolation and the first gate that
        rejected it (`gate`: "ok" when every gate passed, "empty" for a bank with no entry)."""
        top = sc.top if sc is not None else []
        s1 = top[0][1] if top else -1.0
        s2 = top[1][1] if len(top) > 1 else -1.0
        sup = sc.support if sc is not None else None
        iso = sc.isolation(rule.isolation_rank) if sc is not None else None
        gate = "empty" if not top else (gate_failed(rule, s1, s2, sup, iso) or "ok")
        return {"lane": lane, "at": at, "words": len(tokens(text)), "top": top[0][0] if top else None, "s1": round(s1, 4),
                "second": top[1][0] if len(top) > 1 else None, "s2": round(s2, 4),
                "support": None if sup is None else round(sup, 4), "isolation": None if iso is None else round(iso, 4),
                "gate": gate}

    def _on_embed_result(self, job: Job, res: Result) -> None:
        cfg = self.config
        top = res.top
        s1 = top[0][1] if top else -1.0
        s2 = top[1][1] if len(top) > 1 else -1.0
        rule = cfg.embed_rule(res.lang or self.lang)
        sup = res.scores.support if res.scores is not None else None
        iso = res.scores.isolation(rule.isolation_rank) if res.scores is not None else None
        ok = bool(top) and gates_ok(rule, s1, s2, sup, iso)
        # support / isolation are recorded so a stored replay can be re-decided under any rule (eval/rescore_bank.py)
        self.emitter.metric(job.turn_id, "embed", ms=round(res.ms, 2), wait_ms=round(res.wait_ms, 2),
                            top=top[0][0] if top else None, score=round(s1, 4), second=round(s2, 4),
                            support=None if sup is None else round(sup, 4), isolation=None if iso is None else round(iso, 4),
                            words=len(tokens(job.text)), accepted=ok, final=job.final, lang=res.lang or self.lang)
        whole = res.scores if res.scores is not None else Scores(list(top), None)
        lanes = [self._embed_lane("whole", 0, job.text, whole, rule)]
        if job.clause is not None:
            lanes.append(self._embed_lane("clause", job.clause_at, job.clause, res.clause, rule))
        if job.heads and res.heads:
            lanes += [self._embed_lane("head", at, h, hs, rule) for (at, h), hs in zip(job.heads, res.heads)]
        outcome, best = self._embed_decide(job, res, rule, lanes)
        # events.jsonl: every evaluation with every lane's scores and gate, and what came of it, so a call's bank decisions can
        # be re-decided afterwards exactly (eval/rescore_bank.py --events)
        self._ev("embed", turn=job.turn_id, final=job.final, lang=res.lang or self.lang, words=len(tokens(job.text)),
                 ms=round(res.ms, 1), lanes=lanes, hit=best[0] if best else None, lane=best[2] if best else None,
                 outcome=outcome)

    def _embed_decide(self, job: Job, res: Result, rule, lanes: list[dict]) -> tuple[str | None, tuple[str, float, str] | None]:
        """Advance the turn's accept-rule state on one job and show its hit. -> (why the job decided nothing, or None; the hit
        shown: (bank id, top-1 cosine, lane) or None). `lanes` (the `embed` event's records) get the lane's `hit`."""
        top = res.top
        s1 = top[0][1] if top else -1.0
        s2 = top[1][1] if len(top) > 1 else -1.0
        sup = res.scores.support if res.scores is not None else None
        iso = res.scores.isolation(rule.isolation_rank) if res.scores is not None else None
        st = self.ts.get(job.turn_id)
        if st is None:
            return "unknown_turn", None
        if st.bank_hit is not None and st.bank_hit.via != "embed":   # a Swift hit landed while this ran
            return "ngram_hit", None
        why = self._late_reason(st) if st.finished else "open"
        late = why is None                  # a statement/fragment just closed, nothing newer yet
        if why in ("window", "newer_turn") and not st.rescued:
            self.emitter.metric(st.turn_id, "late_hit_ignored", reason=why, kind=st.kind, via="embed")
        if job.turn_id not in (self.active_remote, self.latest_remote_turn) and not late and not self._regen_current(job.turn_id):   # a newer turn has started
            return "newer_turn", None
        if st.finished and (st.addressee == "other" or (st.kind == "fragment" and not late)):
            return ("for_others" if st.addressee == "other" else "fragment"), None
        # embed.step: the base lane (`consecutive` partials in a row), the fast lane (one partial far above the threshold), and
        # a closed turn's final text, which needs one evaluation (the consecutive gate guards against locking on a short
        # prefix, and a final text is no prefix).
        hit = step(st.embed_match, rule, top[0][0] if top else None, s1, s2, final=job.final, support=sup, isolation=iso)
        best = (hit, s1, "whole") if hit is not None else None
        if hit is not None:
            lanes[0]["hit"] = hit
        chit = self._embed_clause_step(st, job, res, rule)
        if chit is not None:
            lanes[1]["hit"] = chit[0]
            if best is None or chit[1] > best[1]:
                best = (chit[0], chit[1], "clause")      # the better of the lanes' hits
        hhit = self._embed_head_pick(st, job, res, rule)
        if hhit is not None:
            i, bid, score = hhit
            lanes[(2 if job.clause is not None else 1) + i]["hit"] = bid
            if best is None or score > best[1]:
                best = (bid, score, "head")
        if best is not None:
            self._embed_hit(st, best[0], best[1])
        return None, best

    def _embed_head_pick(self, st: TurnState, job: Job, res: Result, rule) -> tuple[int, str, float] | None:
        """The question-head lane of a final pass (embed.question_heads): the head with the highest top-1 cosine among those
        that pass every gate, as (its index in the job's heads, bank id, cosine). A final text needs one evaluation, as in the
        other lanes; an entry the bank verdict pulled for the turn is not taken."""
        if not job.final or not job.heads or not res.heads:
            return None
        best = None
        for i, hs in enumerate(res.heads):
            top = hs.top
            if not top or top[0][0] in st.rejected_banks:
                continue
            s1 = top[0][1]
            s2 = top[1][1] if len(top) > 1 else -1.0
            if gates_ok(rule, s1, s2, hs.support, hs.isolation(rule.isolation_rank)) and (best is None or s1 > best[2]):
                best = (i, top[0][0], s1)
        return best

    def _embed_clause_step(self, st: TurnState, job: Job, res: Result, rule) -> tuple[str, float] | None:
        """The question-clause lane of one job (embed.question_clause): its own accept-rule state, the same gates and step rule
        as the whole turn. -> (bank id, top-1 cosine) when the clause hits now."""
        cs: Scores | None = res.clause
        if cs is None or job.clause is None:
            return None
        if job.clause_at != st.embed_clause_at:          # the clause opens at another word: a new clause, a new run
            st.embed_clause.reset()
            st.embed_clause_at = job.clause_at
        top = cs.top
        s1 = top[0][1] if top else -1.0
        s2 = top[1][1] if len(top) > 1 else -1.0
        sup, iso = cs.support, cs.isolation(rule.isolation_rank)
        hit = step(st.embed_clause, rule, top[0][0] if top else None, s1, s2, final=job.final, support=sup, isolation=iso)
        self.emitter.metric(job.turn_id, "embed_clause", top=top[0][0] if top else None, score=round(s1, 4),
                            second=round(s2, 4), support=None if sup is None else round(sup, 4),
                            isolation=None if iso is None else round(iso, 4), at=job.clause_at,
                            words=len(tokens(job.clause)), accepted=bool(top) and gates_ok(rule, s1, s2, sup, iso),
                            hit=hit, final=job.final)
        return (hit, s1) if hit is not None else None

    def _embed_hit(self, st: TurnState, bank_id: str, score: float) -> None:
        if bank_id in st.rejected_banks:
            self.emitter.metric(st.turn_id, "bank_hit_ignored", bank_id=bank_id, reason="rejected", via="embed")
            return
        prev = st.bank_hit
        st.bank_hit = BankHit(bank_id, score, via="embed")
        st.embed_match.sent = bank_id
        st.embed_clause.sent = bank_id       # neither lane re-sends the id the other one already sent
        if prev is not None and prev.bank_id != bank_id:
            st.verdict_sent = False          # Haiku's BANK line is checked against the new id
        self.emitter.emit({"type": "bank_hit", "turn_id": st.turn_id, "bank_id": bank_id, "score": round(score, 4),
                           "via": "embed"})
        self._follow_bank(st)
        self._own_bank(st)
        self._maybe_verdict(st)
        self._late_hit(st)
        self._ensure_verdict_src(st)

    # ------------------------------------------------------------------ bank hits and verdicts
    def on_bank_hit(self, msg: dict) -> None:
        if self.single:
            return
        st = self._ts(msg["turn_id"])
        prev = st.bank_hit
        try:
            hit = BankHit(str(msg["bank_id"]), float(msg.get("score", 0.0)))
        except (KeyError, TypeError, ValueError):
            return
        if hit.bank_id in st.rejected_banks:
            # Swift re-sends its hit when the score moves; the verdict already pulled this entry for the turn
            self.emitter.metric(st.turn_id, "bank_hit_ignored", bank_id=hit.bank_id, reason="rejected", via="ngram")
            return
        st.bank_hit = hit
        if prev is not None and prev.bank_id != st.bank_hit.bank_id:
            st.verdict_sent = False          # the overlay rejects per id: the new id gets its own verdict
        if self.embed is not None:
            self.embed.drop(st.turn_id)      # Swift's hit wins; no embedding for this turn from now on
        self._follow_bank(st)
        self._own_bank(st)
        self._maybe_verdict(st)
        self._late_hit(st)
        self._ensure_verdict_src(st)

    def _late_reason(self, st: TurnState) -> str | None:
        """None when a bank hit may still answer this finished statement/fragment turn, else why not."""
        if not st.finished or st.rescued or st.no_auto_card or st.kind not in ("statement", "fragment") or st.addressee == "other":
            return "not_applicable"
        if time.monotonic() - st.finished_at > self.late_hit_window_s:
            return "window"
        if not self.turns or self.turns[-1].turn_id != st.turn_id or self.active_remote not in (None, st.turn_id):
            return "newer_turn"        # another turn (also the owner's own) has been heard or has started since
        return None

    def _late_hit(self, st: TurnState) -> None:
        """A bank hit for a turn that was already closed as statement or fragment ("So, have you built ..." has no
        question cue; the paraphrase matcher still found the prepared question). Answer it as a question, once, when
        the hit comes within `late_hit_window_s` and nothing newer has been heard. A statement probe that is still
        undecided, or called it a statement, is dropped (nothing of it was shown); one that escalated is already answering."""
        if not st.finished or st.rescued or st.kind not in ("statement", "fragment") or st.addressee == "other":
            return
        why = self._late_reason(st)
        probe = st.fast if st.fast is not None and st.fast.probe and not st.fast.discarded and st.fast.error is None else None
        if why is None and probe is not None and probe.kind == "question":
            why = "already_answering"
        if why is None and (self.halted or self.session is None):
            why = "halted"
        if why is not None:
            self.emitter.metric(st.turn_id, "late_hit_ignored", reason=why, kind=st.kind)
            return
        if probe is not None:
            probe.discard()
        was = st.kind
        st.rescued = True
        st.kind = "question"
        st.fast = None
        st.verdict_sent = False
        self.latest_remote_turn = st.turn_id
        self.emitter.metric(st.turn_id, "late_hit_rescue", was=was, bank_id=st.bank_hit.bank_id if st.bank_hit else None,
                            since_turn_s=round(time.monotonic() - st.finished_at, 3))
        self._endpoint(st)

    def on_bank_line(self, call: Call) -> None:
        st = self.ts.get(call.turn_id)
        if st is not None and (st.fast is call or st.check_call is call):
            self._maybe_verdict(st)

    def _verdict_src(self, st: TurnState) -> Call | None:
        """The call whose BANK line is the verdict on the turn's bank hit, or None. A call qualifies only when it judged that
        hit on that question: (a) its tail had the BANK CHECK of the same entry (`check_id`) and (b) its input is the text the
        turn ended with, or that text plus trailing fillers (`verdict_text_ok`). The card's own call (st.fast) is preferred;
        else the verdict check (st.check_call, `_ensure_verdict_src`). An S call fired before the hit (no check: its BANK line
        is no objection, not an acceptance) or on a cut-off partial (it judged another question) never qualifies. None before
        the turn has ended."""
        hit = st.bank_hit
        if hit is None or not st.finished:
            return None
        for c in (st.fast, st.check_call):
            if c is not None and c.check_id == hit.bank_id and verdict_text_ok(c.input_text, st.final_text):
                return c
        return None

    def _ensure_verdict_src(self, st: TurnState) -> None:
        """A finished turn answered as a question whose bank hit has no qualifying call (`_verdict_src`) gets one: V, the F
        request of the final text with the BANK CHECK of the hit, hidden (buffered, never released) and cut after its first
        line (`verdict_check_max_tokens`). It runs beside the card, so the card's first line is not delayed; D waits for its
        BANK line as it would for the card's. Nothing when the card's call already qualifies (no second fast call), when there
        is no card call (a refused S, a dropped F) or it failed or was refused (no verdict then: the bank card stays), or for a
        statement probe that did not become a question. A hit that changes to another entry gets a new check."""
        hit, fast = st.bank_hit, st.fast
        if (not st.finished or hit is None or st.verdict_sent or fast is None or fast.discarded or fast.error is not None
                or fast.stop_reason == "refusal" or (fast.probe and fast.kind != "question") or self._verdict_src(st) is not None):
            return
        d = st.d_call
        if st.d_done and not (d is not None and d.buffered and not d.discarded and d.bank_ref == hit.bank_id):
            # Nothing left to confirm or pull: the card's call answers on screen (the overlay shows the entry's opener only until
            # the fast call has a SAY line of its own) and D was decided without this entry (a hit that lands after the turn
            # was answered: the final-text pass on a question, a probe that escalated, a second Swift hit).
            self.emitter.metric(st.turn_id, "verdict_check", id=None, card=fast.id, card_tier=fast.tier, why="moot",
                                bank_id=hit.bank_id, launched=False)
            return
        old = st.check_call
        if old is not None and not old.done.is_set():
            old.discard()                    # a check of another entry: its BANK line is no verdict on this hit
        why = ("no_check" if fast.check_id is None else "other_entry" if fast.check_id != hit.bank_id else "text")
        size = self._size(st, st.final_text)
        call = self._launch("V", st.turn_id, st.final_text,
                            fast_tail(st.final_text, self._answer_lang(st), final=True, files=self._files(st), bank=self._bank_hint(st),
                                      size=size, card_lines=self._card_lines(), check=self._bank_check(st)),
                            st.turns_before, buffered=True, size=size)
        st.check_call = call
        if call is not None:
            call.check_id = self._check_id(st)
        self.emitter.metric(st.turn_id, "verdict_check", id=call.id if call else None, card=fast.id, card_tier=fast.tier,
                            why=why, bank_id=hit.bank_id, launched=call is not None)

    def _maybe_verdict(self, st: TurnState) -> None:
        """The verdict on the bank card of the turn, from the BANK line of the call `_verdict_src` names (the card's S or F
        when it qualifies, else the verdict check V); the BANK line of any other call neither confirms nor pulls the card.
        Its id agrees with the hit: the card stays. `none` or another id: `bank_verdict agree:false`, and the hit is dropped,
        whichever matcher made it (Swift's lexical one or the paraphrase matcher): the overlay takes the card down, D is not
        handed the entry's deep answer or its opener, an early D built on it is not shown, and the entry is not taken again for
        this turn. A call that finished normally without a BANK line did not confirm the card: the same, with
        `reason:"missing"`. A failed, refused, discarded or truncated (max_tokens) call gives no verdict (the bank card is
        then the only answer)."""
        c = self._verdict_src(st)
        if st.verdict_sent or c is None or c.discarded or (c is st.fast and c.buffered):
            return
        reason = None
        if c.bank_id is None:
            if (not c.done.is_set() or c.error is not None or c.stop_reason in NO_VERDICT_STOPS
                    or (c.probe and c.kind != "question")):
                return
            reason = "missing"
        st.verdict_sent = True
        hit = st.bank_hit
        agree = reason is None and c.bank_id == hit.bank_id
        ev = {"type": "bank_verdict", "turn_id": st.turn_id, "bank_id": hit.bank_id, "agree": agree}
        if reason is not None:
            ev["reason"] = reason
        self.emitter.emit(ev)
        self.emitter.metric(st.turn_id, "bank_verdict", id=c.id, tier=c.tier, bank_id=hit.bank_id, said=c.bank_id, agree=agree,
                            via=hit.via, reason=reason)
        self._ev("bank_verdict", turn=st.turn_id, bank=hit.bank_id, said=c.bank_id, agree=agree, via=hit.via, reason=reason)
        if agree:
            return
        st.rejected_banks.add(hit.bank_id)
        st.bank_hit = None
        d = st.d_call
        if d is not None and d.buffered and d.bank_ref == hit.bank_id:
            d.discard()                      # an early D written from the rejected entry's deep answer: never shown
            st.d_call = None
            self.emitter.metric(st.turn_id, "d_early_dropped", id=d.id, reason="bank_rejected")

    # ------------------------------------------------------------------ history replay after a restart of this process
    def on_history(self, msg: dict) -> None:
        """`history` (runtime/protocol.py): the finalized turns of this call from before this process was started (Swift restarted
        a brain that crashed mid-call). They join the transcript after what is already there, so later cards, the rolling notes and
        the final summary see the whole call. Nothing is fired for them: no S/F/D, no bank or library match, no follow feed, no
        card, no API call. A turn id the brain already knows (a live turn, a repeated replay) is skipped. The replay neither counts
        towards nor starts a rolling pass: it is not new speech."""
        if self.session is None or self.closing or self.stopped.is_set():
            log.warning("history ignored (%s)", "no session yet" if self.session is None else "stopping")
            return
        turns, trimmed = history_turns(msg)
        known = {t.turn_id for t in self.turns} | set(self.ts)
        added = skipped = 0
        for it in turns:
            tid = it["turn_id"]
            if tid in known:
                skipped += 1
                continue
            known.add(tid)
            self.turns.append(Turn(tid, it["speaker"], it["text"]))
            if it["speaker"] in REMOTE_SPEAKERS:
                self._note_dominant(it.get("lang") if it.get("lang") in LANGS else self.lang, it["text"], tid)
            ta = it.get("t_audio_end")
            if isinstance(ta, (int, float)) and not isinstance(ta, bool):
                self._last_audio_end = float(ta) if self._last_audio_end is None else max(self._last_audio_end, float(ta))
            if self.nudges is not None:
                self._nudge_observe(it)    # the money rule covers the whole call; nothing is evaluated for history
            added += 1
        if added:
            self._rolled_n += added
            self._roll_t0 = self._last_audio_end
        self.emitter.metric("", "history_replayed", turns=added, skipped=skipped, trimmed=trimmed)
        self._ev("history", turns=added, skipped=skipped, trimmed=trimmed)

    # ------------------------------------------------------------------ endpoint: select S or fire F; decide D
    def on_turn(self, msg: dict) -> None:
        ta = msg.get("t_audio_end")
        if isinstance(ta, (int, float)) and not isinstance(ta, bool):
            self._last_audio_end = float(ta)
            if self._roll_t0 is None:
                self._roll_t0 = float(ta)
        self._on_turn(msg)
        self._maybe_roll()     # after the tiers have been launched: a summary only ever runs in a quiet moment
        if self.nudges is not None:
            self._nudge_turn(msg)   # after the answer path is done with the turn; never raises

    def on_turn_amend(self, msg: dict) -> None:
        """`turn_amend`: the text of a finished turn of the other side, completed. Only what later requests read is corrected; no card, no
        match and no request comes of it."""
        tid, new = msg["turn_id"], msg["text"].strip()
        i = next((i for i in range(len(self.turns) - 1, -1, -1) if self.turns[i].turn_id == tid and self.turns[i].speaker in REMOTE_SPEAKERS), None)
        if i is None or not new:
            return
        row = self.turns[i]
        old = row.text.strip()
        at = new.rfind(old)
        if at >= 0:
            new = new[at:]             # the room route may have taken his own reading off the front
        elif row.speaker == "room":
            return                     # whose words these are cannot be told
        if new == old:
            return
        self.turns[i] = Turn(tid, row.speaker, new)
        self.writer.amend(tid, new)
        st = self.ts.get(tid)
        if st is not None:
            if st.piece_text.strip() == old:
                st.piece_text = new
            if st.final_text.endswith(old):
                st.final_text = st.final_text[:len(st.final_text) - len(old)] + new
        self._ev("turn_amend", turn=tid, words=len(tokens(new)), text=clip(new))

    def _on_turn(self, msg: dict) -> None:
        tid = msg["turn_id"]
        speaker = msg.get("speaker", "remote")
        text = msg.get("text", "")
        self.emitter.metric(tid, "turn_recv", speaker=speaker, t_audio_end=msg.get("t_audio_end"))
        if speaker == "room":
            me_msg, rest = self._room_route(msg, final=True)
            if me_msg is not None and rest is not None:     # his reading, then the next speaker's words: two turns
                self.turns.append(Turn(me_msg["turn_id"], "me", me_msg["text"]))
                self._follow_me(me_msg, final=True)
            if rest is None:
                msg = me_msg                                  # all of it is his
                speaker = "me"
            else:
                msg, text = rest, rest.get("text", "")
                speaker = rest.get("speaker", "room")
        if speaker not in REMOTE_SPEAKERS:
            self.turns.append(Turn(tid, speaker, text))
            # his own turns: when and how long, for the after-call report (the transcript holds the words)
            self._ev("turn", turn=tid, speaker=speaker, words=len(tokens(text)), t_audio_end=_num(msg.get("t_audio_end")),
                     closed_by=turn_closed_by(msg))
            self._follow_me(msg, final=True)
            return
        if self.single:
            self.writer.on_turn(msg, speaker, text)
            return
        st = self._ts(tid)
        if st.finished:
            return
        self._follow_remote_activity()
        st.finished = True
        st.finished_at = time.monotonic()
        st.final_text = text
        if st.answered_by is not None and edit_distance(tokens(st.answered_text), tokens(text)) > self.config.card_now_match_edit:
            st.answered_by = None          # they went on after the key press: that card does not answer this turn
        st.room = st.room or speaker == "room"
        st.lang = msg_lang(msg) or st.lang
        self._note_dominant(self._lang(st), text, tid)     # the other side only: his own turns returned above
        st.addressee = "unknown" if st.room else msg.get("addressee", "unknown")
        st.kind = turn_kind(msg)
        if st.kind == "fragment" and st.bank_hit is not None:
            st.kind = "question"           # it matched a prepared question: answer it, don't drop it as a fragment
        cont = self._continue_utterance(st, turn_continues(msg), text)
        # the earlier pieces are in the question itself, unless this one is judged alone
        st.turns_before = [t for t in self.turns if st.aside or t.turn_id not in st.pieces]
        self.turns.append(Turn(tid, speaker, text))
        if st.kind == "fragment" and len(tokens(st.final_text)) >= LONG_FRAGMENT_WORDS:
            # too long for a stray cut-off clause: the statement probe decides whether it asks something
            st.kind = "statement"
            self.emitter.metric(tid, "fragment_probed", words=len(tokens(st.final_text)))
        if st.kind != "fragment":      # a stray fragment must not make the pending question's retry look stale
            self.latest_remote_turn = tid
        if self.active_remote == tid:
            self.active_remote = None
        if st.d_timer is not None and not st.d_timer.done():
            st.d_timer.cancel()
        sent = turn_kind(msg)
        self._ev("turn", turn=tid, speaker=speaker, kind=st.kind, cue=bool(msg.get("cue", st.cue)), cue_why=msg.get("cue_why"),
                 cue_strong=msg.get("cue_strong"), lang=st.lang, words=len(tokens(text)), text=clip(text),
                 kind_sent=sent if sent != st.kind else None, t_audio_end=_num(msg.get("t_audio_end")),
                 closed_by=turn_closed_by(msg), continues=cont,
                 joined_words=len(tokens(st.final_text)) if cont is not None else None)
        if st.addressee == "other":
            for c in st.s_calls:
                c.discard()
            if st.d_call:
                st.d_call.discard()
            self.emitter.metric(tid, "for_others")
            self._ev("card_suppressed", turn=tid, reason="for_others")
            return
        if st.answered_by is not None:
            # card-now answered this turn while it was still open and nothing new was said since: no second card
            self.latest_remote_turn = st.answered_by
            self.emitter.metric(tid, "card_now_covers_turn", by=st.answered_by)
            self._ev("card_suppressed", turn=tid, reason="card_now_covers", by=st.answered_by)
            return
        lag = _num(msg.get("lag_s"))
        if not self.auto_cards or (lag is not None and lag > self.config.lag_max_s):
            # Card now still answers it. An answer to words from long ago would only cover what is said now.
            st.no_auto_card = True
            self._drop_speculation(st)
            reason = "private" if not self.auto_cards else "behind"
            self.emitter.metric(tid, "no_auto_card", reason=reason, lag_s=lag)
            self._ev("card_suppressed", turn=tid, reason=reason, lag_s=lag)
            return
        if st.room:
            # room route (before diarization): one mic, no addressee; only a question with a cue gets a card by itself
            cue = (st.kind == "question") if st.kind is not None else bool(msg.get("cue", st.cue))
            st.cue = cue
            n_words = len(tokens(st.final_text))       # the whole utterance when the turn continues an earlier piece
            asked = cue and n_words >= self.config.room_min_words
            # An indirect ask has no cue ("one of the big decisions is which school ..."), and a yes/no question has no question
            # word in it ("ha avuto esperienza con ..."): a statement of enough words gets the statement probe, which shows a card
            # only when it says KIND: question.
            probe = (not asked and st.kind == "statement" and n_words >= self.config.room_probe_min_words)
            if self.room_auto == "off" or not (asked or probe):
                for c in st.s_calls:
                    c.discard()
                if st.d_call:
                    st.d_call.discard()
                self.emitter.metric(tid, "room_skipped", cue=cue, words=n_words, room_auto=self.room_auto)
                self._ev("card_suppressed", turn=tid, reason="room_skipped", cue=cue, words=n_words,
                         why=("room_auto_off" if self.room_auto == "off" else "no_cue_and_short" if not cue else "cue_but_short"))
                return
            st.kind = "question" if asked else "statement"
            hold, score = self._hold_reason(st, text, asked=asked, strong=msg.get("cue_strong", True) is not False)
            self._ev("room_gate", turn=tid, decision=("cue" if asked else "probe"), words=n_words, hold=hold, own=round(score, 2))
            if hold is not None:
                if score >= self.config.own.own_drop:
                    self._hold_drop(st, hold, score)      # most of it is the card he is reading: it is not a new card to wait for
                else:
                    self._hold(st, hold)
                return
        self._start_endpoint(st)

    def _continue_utterance(self, st: TurnState, cont: str | None, text: str) -> str | None:
        """`turn.continues`: this remote turn continues the earlier remote turn `cont` (one utterance that Swift closed in pieces).
        The tiers answer the joined text of the chain (the earlier pieces, then this one) as one question: `st.final_text` becomes
        that text and `st.pieces` the earlier ids. The earlier pieces are superseded (their calls that can still put lines on screen
        discarded, nothing more launched for them) only when this turn's first call is launched (`_supersede_pieces` from
        `_launch`); a piece for someone else, a gated one or a refused launch leaves the earlier answer as it is.

        Each piece keeps its own kind: one early question must not turn the whole monologue behind it into questions. The one
        exception is a question right before it with no line on screen yet: joining cancels its call, so it carries over or it would be
        lost. Once that answer is on screen, a statement or fragment is an aside (`st.aside`): it is judged by its own words, with
        the earlier pieces in the transcript, because the joined text would ask the answered question again. Returns `cont`, or None
        when it names nothing the brain knows (then the turn is answered alone, as before)."""
        if cont is None:
            return None
        prev = self.ts.get(cont)
        if prev is not None:
            if not prev.finished or prev.card_now or not prev.final_text.strip():
                return None
            # a tail (`_tail_drop`) launched nothing and may hold only its own words in `final_text`: the chain goes on through it
            prev_text = " ".join((prev.chain_text + " " + prev.piece_text).split()) or prev.final_text
            pieces = prev.pieces + [cont]
            prev = self.ts.get(prev.tail_of, prev) if prev.tail_of is not None else prev
            esc = prev.fast is not None and prev.fast.probe and prev.fast.kind == "question"
            asked = prev.kind in (None, "question") or esc or prev.rescued or prev.answered_by in self.ts
            answered = asked and self._shown_answer(prev) is not None
        else:
            # a piece the brain only knows from the transcript (a `history` replay after a restart): its words, no calls
            row = next((t for t in reversed(self.turns) if t.turn_id == cont and t.speaker in REMOTE_SPEAKERS), None)
            if row is None or not row.text.strip():
                return None
            prev_text, pieces, asked, answered = row.text, [cont], False, False
        st.piece_kind = st.kind            # the tail rule reads the piece's own kind (`tail_reason`)
        if asked and not answered:
            st.kind = "question"
        st.aside = answered and st.kind in ("statement", "fragment")
        st.pieces = pieces
        st.piece_text, st.chain_text = text, prev_text
        if not st.aside:
            st.final_text = " ".join((prev_text + " " + text).split())
        st.supersede_pending = True
        # speculation on this piece's partials answered the piece alone, not the joined question
        for c in st.s_calls:
            c.discard("continues")
        if st.d_call is not None:
            st.d_call.discard("continues")
            st.d_call = None
        self.emitter.metric(st.turn_id, "turn_continues", of=cont, pieces=len(pieces) + 1, words=len(tokens(st.final_text)))
        return cont

    def _supersede_pieces(self, st: TurnState) -> None:
        """The joined question of `st` is being launched: every earlier piece of its chain gives way. Their calls that can still put
        lines on screen are discarded (`call_dropped{continues}`), their D timers cancelled, a held one dropped, and nothing more
        is launched for them (`superseded_by`). Lines already on screen stay until the new answer replaces them."""
        st.supersede_pending = False
        for prev in [a for pid in st.pieces if pid in self.ts for a in self._answer_turns(self.ts[pid])]:
            if prev.superseded_by is None:
                prev.superseded_by = st.turn_id
            for c in (*prev.s_calls, prev.d_call, prev.fast, prev.check_call):
                if c is not None and (not c.done.is_set() or c.buffered):
                    c.discard("continues")
            if prev.d_timer is not None and not prev.d_timer.done():
                prev.d_timer.cancel()
            if self._held is prev:
                self._drop_held("continues")

    @staticmethod
    def _answer_on_screen(st: TurnState) -> bool:
        """The turn's answer card is out: its first SAY line has been shown, or its call finished with points shown."""
        f = st.fast
        return (f is not None and not f.discarded and f.error is None and not f.buffered and not (f.probe and f.kind != "question")
                and (f.say_line is not None or (f.done.is_set() and bool(f.points))))

    def _answer_turns(self, st: TurnState) -> list[TurnState]:
        """The turns whose calls answer `st`: the card-now turn that covers it (the newer card) when there is one, then itself."""
        now = self.ts.get(st.answered_by) if st.answered_by is not None else None
        return [st] if now is None else [now, st]

    def _shown_answer(self, st: TurnState) -> TurnState | None:
        """The turn whose card on screen answers `st`, or None while no line of an answer is out."""
        return next((a for a in self._answer_turns(st) if self._answer_on_screen(a)), None)

    def _tail_drop(self, st: TurnState) -> bool:
        """A continuation of an utterance whose answer is already on screen that asks nothing new (`tail_reason`: no new content,
        an anaphoric request for elaboration, or a statement/fragment piece with no question cue of its own): nothing is
        launched, the card on screen stays (the owner is reading it) and `call_dropped{reason:"tail",why}` says so. The answer is
        the newest earlier piece that launched one (a piece dropped as a tail itself launched none). True when dropped."""
        if not st.supersede_pending:
            return False
        last = next((self.ts[p] for p in reversed(st.pieces) if p in self.ts
                     and any(a.fast is not None for a in self._answer_turns(self.ts[p]))), None)
        ans = self._shown_answer(last) if last is not None else None
        if ans is None:
            return False
        why = tail_reason(st.piece_text, st.chain_text, st.piece_kind, self._lang(st))
        if why is None:
            return False
        st.supersede_pending = False
        st.tail_of = ans.turn_id
        if self.latest_remote_turn == st.turn_id:
            self.latest_remote_turn = ans.turn_id     # the answer on screen is still the current one (its D may retry)
        new = len(content_words(st.piece_text) - content_words(st.chain_text))
        self.emitter.metric(st.turn_id, "dropped_tail", by=ans.turn_id, new_words=new, why=why)
        self._ev("call_dropped", turn=st.turn_id, tier="F", reason="tail", by=ans.turn_id, launched=False, new_words=new, why=why)
        return True

    def _start_endpoint(self, st: TurnState) -> None:
        """A finished turn reaches the tiers: the paraphrase and library passes, then S/F (+ D), or the statement probe. For a held
        room card this is the moment it fires."""
        tid = st.turn_id
        if self._tail_drop(st):
            return
        if st.aside:                       # not part of the answered question: that answer (its D may still run) is left alone
            st.pieces, st.chain_text, st.supersede_pending = [], "", False
            if st.kind == "fragment":      # short, but the tail rule found something new in it ("and why?"): the probe decides
                st.kind = "statement"
                self.latest_remote_turn = tid
        if self._held is not None and self._held is not st:
            self._drop_held("superseded")
        self._embed_final(st)
        self._lib_final(st)
        if st.kind == "fragment":
            # a cut-off clause: nothing is fired or shown; speculation that started on its partials is closed
            for c in st.s_calls:
                c.discard()
            if st.d_call:
                st.d_call.discard()
            self.emitter.metric(tid, "fragment_skipped")
            self._ev("card_suppressed", turn=tid, reason="fragment")
            return
        if self.halted or self.session is None:
            return
        self._endpoint(st)

    # ------------------------------------------------------------------ room route: a card is held while he reads the one on screen
    def _hold_reason(self, st: TurnState, text: str, *, asked: bool, strong: bool) -> tuple[str | None, float]:
        """(why the card waits or None when it may fire now, the text's own score on the card on screen). While a reading session is
        active (he is reading the card on screen aloud), a new automatic card does not replace it unless the text's own-voice score
        is below `room_hold_score` and either a strong cue made it a question or the statement probe is going to decide (the probe
        shows a card only when it says the words are a question for the owner). A weak cue ("quanto", a bare wh-word) or a text that
        shares a lot with the card waits for the end of the reading."""
        if not self._own.has_card():
            return None, 0.0
        score = max(self._own.own_score(text, lg) for lg in {self._lang(st), self.lang})
        if not self._own.reading_active():
            return None, score
        if self._own_turns.get(st.turn_id) == "split":
            return "split_remainder", score     # glued to his reading with no pause: he may still be reading, so wait for the quiet
        if score >= self.config.room_hold_score:
            return f"own_score {score:.2f}", score
        if asked and not strong:
            return "weak_cue", score
        return None, score

    def _hold_drop(self, st: TurnState, reason: str, score: float) -> None:
        """A text that mostly repeats the card on screen is his reading: it never fires a card (card-now still can)."""
        self.emitter.metric(st.turn_id, "room_held", reason=reason)
        self._ev("card_held", turn=st.turn_id, reason=reason, text=clip(st.final_text))
        for c in st.s_calls:
            c.discard()
        if st.d_call:
            st.d_call.discard()
        self.emitter.metric(st.turn_id, "room_held_dropped", reason="own_score")
        self._ev("card_suppressed", turn=st.turn_id, reason="held_dropped:own_score", own=round(score, 2))

    def _hold(self, st: TurnState, reason: str) -> None:
        self._drop_held("superseded")
        self._held = st
        self.emitter.metric(st.turn_id, "room_held", reason=reason)
        self._ev("card_held", turn=st.turn_id, reason=reason, text=clip(st.final_text))
        self._held_task = self._spawn(self._held_wait(st, self._clock()))

    def _drop_held(self, reason: str) -> None:
        st, self._held = self._held, None
        if st is None:
            return
        if self._held_task is not None and not self._held_task.done():
            self._held_task.cancel()
        self._held_task = None
        self.emitter.metric(st.turn_id, "room_held_dropped", reason=reason)
        self._ev("card_suppressed", turn=st.turn_id, reason=f"held_dropped:{reason}")

    async def _held_wait(self, st: TurnState, t0: float) -> None:
        """Fire the held card once there has been no reading-like speech for `room_hold_s` (the last text taken for his, or the last
        room text that scored `own.speech_floor` on the card, whichever is later). `t0`: when it was held."""
        while self._held is st and not self.halted and not self.closing and not self.stopped.is_set():
            quiet = self._own.quiet_for()
            if quiet >= self.config.room_hold_s:
                self._held = None
                self._held_task = None
                self.emitter.metric(st.turn_id, "room_released", held_s=round(self._clock() - t0, 2))
                self._ev("card_released", turn=st.turn_id, held_s=round(self._clock() - t0, 2))
                self._start_endpoint(st)
                return
            await asyncio.sleep(max(0.02, min(0.25, self.config.room_hold_s - quiet)))

    def _endpoint(self, st: TurnState) -> None:
        # A turn that matched a prepared bank question is answered as a question even when Swift's cue check called it
        # a statement ("So, have you built ..." starts with a discourse word and has no question cue).
        if st.kind == "statement" and st.bank_hit is None:
            return self._endpoint_statement(st)
        self._follow_question(st)
        cfg = self.config
        final = tokens(st.final_text)
        best: tuple[int, int] | None = None   # (distance, -seq): closest input wins, the newest on a tie
        chosen: Call | None = None
        size = self._size(st, st.final_text)
        uncovered: set[int] = set()
        for c in st.s_calls:
            if c.discarded or c.error is not None or c.size != size:     # a speculative card of another size class is not this answer
                continue
            key = (edit_distance(c.input_tokens, final), -c.seq)
            if key[0] <= cfg.match_max_edit and (best is None or key < best):
                if not s_covers(c.input_text, st.final_text, cfg.s_keep_max_edit_share):
                    uncovered.add(id(c))     # close in edits, but the words it is missing carry the question: F answers
                    continue
                best, chosen = key, c
        for c in st.s_calls:
            if c is not chosen:
                c.discard("s_uncovered" if id(c) in uncovered else "superseded")
        if chosen is not None and chosen.done.is_set() and chosen.stop_reason == "refusal":
            chosen.discard()
            self._status("refusal", "S declined this turn", turn_id=st.turn_id, id=chosen.id)
            self.emitter.metric(st.turn_id, "s_refused", id=chosen.id)
            st.fast = None
        elif chosen is not None:
            self.emitter.emit({"type": "select", "turn_id": st.turn_id, "id": chosen.id})
            self.emitter.metric(st.turn_id, "select", id=chosen.id, tier="S", distance=best[0])
            st.fast = chosen
            chosen.release()
            self._ensure_verdict_src(st)     # the S card shows now; its BANK line is the verdict only if it qualifies
            self._maybe_verdict(st)
        else:
            lang = self._answer_lang(st, st.final_text if st.card_now and st.card_now_partial else None)
            tail = (card_now_tail(st.final_text, lang, not st.card_now_partial, self._files(st), size=size,
                                  card_lines=self._card_lines(), avoid=st.regen_avoid) if st.card_now
                    else fast_tail(st.final_text, lang, final=True, files=self._files(st), bank=self._bank_hint(st),
                                   size=size, card_lines=self._card_lines(), check=self._bank_check(st)))
            st.fast = self._launch("F", st.turn_id, st.final_text, tail, st.turns_before, buffered=False, size=size)
            if st.fast is not None and not st.card_now:
                st.fast.check_id = self._check_id(st)
            self._ensure_verdict_src(st)
        self._decide(st, self._decide_d(st))

    def _endpoint_statement(self, st: TurnState) -> None:
        """A statement (addressee me|unknown): speculation is dropped (it answered a question nobody asked) and no D
        is decided up front. One F probe stays silent or says `KIND: question` (an implicit request), in which case the normal
        answer lines stream and D follows."""
        for c in st.s_calls:
            c.discard()
        if st.d_call is not None:
            st.d_call.discard()
            st.d_call = None
        if st.room and self._own.has_card():
            score = max(self._own.own_score(st.final_text, lg) for lg in {self._lang(st), self.lang})
            if score >= self.config.own.own_drop:
                # most of the text lies on the card he has on screen: he is reading it (or an ASR slip kept the rules from saying so)
                self.emitter.metric(st.turn_id, "statement_skipped", words=len(tokens(st.final_text)), own=round(score, 2))
                self._ev("card_suppressed", turn=st.turn_id, reason="probe_skipped_own_score", own=round(score, 2))
                return
        floor = self.config.unprepared_statement_min_words if self.unprepared else PREPARED_STATEMENT_MIN_WORDS
        if len(tokens(st.final_text)) < floor and not st.aside:      # an aside this short is here for its question word (`tail_reason`)
            self.emitter.metric(st.turn_id, "statement_skipped", words=len(tokens(st.final_text)))
            self._ev("card_suppressed", turn=st.turn_id, reason="statement_skipped", words=len(tokens(st.final_text)))
            return
        size = self._size(st, st.final_text)
        st.fast = self._launch("F", st.turn_id, st.final_text,
                               statement_tail(st.final_text, self._answer_lang(st), self._files(st), room=st.room,
                                      card=self._room_card_lines() if st.room else None, size=size,
                                      card_lines=self._card_lines()),
                               st.turns_before, buffered=False, probe=True, size=size)
        if st.fast is not None:
            # an elliptical follow-up ("and your notice period then") asks in two content words; a cut-off scrap does not open so
            st.fast.question_ok = (st.aside or len(content_words(st.final_text)) >= self.config.probe_question_min_content_words
                                   or elliptical_opener(st.piece_text or st.final_text))
        self.emitter.metric(st.turn_id, "statement_probe", launched=st.fast is not None)
        if st.fast is None:
            return
        self._decide(st, self._decide_statement(st, st.fast))

    def _decide(self, st: TurnState, coro) -> None:
        self._deciding += 1
        st.decider = self._spawn(coro)
        st.decider.add_done_callback(self._decided)     # also for one cancelled before its first step

    def _decided(self, _task: asyncio.Task) -> None:
        self._deciding -= 1
        self._maybe_roll()

    async def _decide_statement(self, st: TurnState, probe: Call) -> None:
        await probe.kind_known.wait()
        if probe.discarded or probe.error is not None:
            self._ev("probe", turn=st.turn_id, id=probe.id, verdict="none", error=probe.error.kind if probe.error else None,
                     discarded=probe.discarded or None)
            return
        self._ev("probe", turn=st.turn_id, id=probe.id, verdict=probe.kind, room=st.room or None, text=clip(st.final_text),
                 demoted=probe.demoted or None, content_words=len(content_words(st.final_text)) if probe.demoted else None)
        if probe.kind == "question":
            self.emitter.metric(st.turn_id, "statement_escalated", id=probe.id)
            await self._decide_d(st)
            return
        self._ev("card_suppressed", turn=st.turn_id, reason="probe_statement")
        self.emitter.metric(st.turn_id, "statement_no_reply", id=probe.id)

    def _room_card_lines(self) -> list[tuple[str, str]]:
        return self._own.visible_lines()

    async def _decide_d(self, st: TurnState) -> None:
        """Fire, confirm or skip the turn's D. With a bank hit whose verdict is still to come (`_verdict_src` names the call that
        will give it), D does not wait for the verdict: it is fired at once on the assumption that the verdict agrees (with the
        entry's PREPARED DEEP ANSWER), but held (buffered, nothing reaches the screen) until the verdict arrives or
        `bank_verdict_wait_s` runs out (`_settle_held_d`). An agreeing verdict, a timeout or no verdict (a failed check)
        release it; a rejection discards it (`_maybe_verdict`) and D is fired again without the entry, so the extra Sonnet call
        is paid only on rejected hits. A strong lexical hit (`_strong_bank`) still waits, because its agreeing verdict skips D
        altogether. `config.d_speculative_bank` False: every hit waits, as before."""
        cfg = self.config
        d = st.d_call
        if d is not None and (d.discarded or d.error is not None or d.size != self._size(st, st.final_text)
                              or edit_distance(d.input_tokens, tokens(st.final_text)) > cfg.match_max_edit):
            d.discard()
            self.emitter.metric(st.turn_id, "d_early_dropped", id=d.id)
            d = st.d_call = None
        src = self._verdict_src(st)
        pending = st.bank_hit is not None and src is not None and not st.verdict_sent
        if st.bank_hit is not None and src is not None:
            strong = self._strong_bank(st)
            if pending and (strong or not cfg.d_speculative_bank):
                # The verdict call writes its BANK line first (prompt.bank_check), so this is about its first line.
                await self._wait_verdict(st, src)
                pending = False
            if strong and src.bank_id is not None and st.bank_hit and src.bank_id == st.bank_hit.bank_id:
                if d is not None:
                    d.discard()
                    st.d_call = None
                self.emitter.metric(st.turn_id, "d_skipped", bank_id=st.bank_hit.bank_id)
                st.d_done = True
                return
            d = st.d_call
            if d is not None and d.bank_ref is not None and (st.bank_hit is None or st.bank_hit.bank_id != d.bank_ref):
                d.discard()
                st.d_call = None
                self.emitter.metric(st.turn_id, "d_early_dropped", id=d.id, reason="bank_rejected")
                d = None
        if d is not None:
            hold = pending and not st.verdict_sent and d.bank_ref is not None
            if not hold:
                self.emitter.metric(st.turn_id, "d_confirmed", id=d.id)
                d.release()
        else:
            opener = st.fast.say_line if st.fast is not None else None
            if opener is None and st.fast is not None and st.fast.tier == "S":
                opener = self._shown_opener_guess(st)
            await self._lib_wait_final(st)      # <= me_retrieval_final_wait_s; F never waits
            hold = pending and not st.verdict_sent and st.bank_hit is not None    # the verdict may have come meanwhile
            d = st.d_call = self._fire_d(st, st.final_text, final=not st.card_now_partial, buffered=hold, opener=opener)
            if d is not None and hold and d.bank_ref is None:
                d.release()                      # no entry in its tail: nothing to hold back
                hold = False
            if d is not None and hold:
                self.emitter.metric(st.turn_id, "d_speculative", id=d.id, bank_id=d.bank_ref, by=src.tier if src else None)
        st.d_done = True
        if d is not None and hold and src is not None:
            await self._wait_verdict(st, src)
            self._settle_held_d(st, d)

    async def _wait_verdict(self, st: TurnState, src: Call) -> None:
        """Until the verdict call's BANK line (or its end), at most `bank_verdict_wait_s`."""
        t0 = time.monotonic()
        try:
            await asyncio.wait_for(src.bank_known.wait(), timeout=self.config.bank_verdict_wait_s)
        except asyncio.TimeoutError:
            pass
        self.emitter.metric(st.turn_id, "d_verdict_wait", ms=round((time.monotonic() - t0) * 1000, 1), known=st.verdict_sent,
                            by=src.tier)

    def _settle_held_d(self, st: TurnState, d: Call) -> None:
        """A D held for the verdict (`_decide_d`): shown when its entry is still the turn's hit (the verdict agreed, or none came
        in time); otherwise (rejected: `_maybe_verdict` already discarded it; or the hit moved to another entry meanwhile) it is
        never shown and D is fired again on what the turn has now."""
        hit = st.bank_hit
        if not d.discarded and st.d_call is d and hit is not None and hit.bank_id == d.bank_ref:
            self.emitter.metric(st.turn_id, "d_confirmed", id=d.id, held=True, verdict=st.verdict_sent)
            d.release()
            return
        if not d.discarded:
            d.discard()
            self.emitter.metric(st.turn_id, "d_early_dropped", id=d.id, reason="bank_changed")
        if st.d_call is not d and st.d_call is not None:
            return                               # another D already answers this turn
        opener = st.fast.say_line if st.fast is not None else None
        if opener is None and st.fast is not None and st.fast.tier == "S":
            opener = self._shown_opener_guess(st)
        st.d_call = self._fire_d(st, st.final_text, final=not st.card_now_partial, buffered=False, opener=opener)
        self.emitter.metric(st.turn_id, "d_refired", id=st.d_call.id if st.d_call else None, was=d.id,
                            bank_id=st.d_call.bank_ref if st.d_call else None)

    # ------------------------------------------------------------------ follow my answer (tier C)
    @_follow_safe
    def _follow_start(self, msg: dict) -> None:
        cfg = self.config
        want = bool(msg.get("follow", cfg.follow_default))
        self.follow_on = want and self.lang in cfg.follow_langs and not self.single   # the room route has no `me` channel: its text told as his feeds follow mode (own.py)
        self.emitter.metric("", "follow_state", on=self.follow_on, requested=want, lang=self.lang)
        if not self.follow_on or self.session is None:
            self.follow = None
            return
        self.follow = FollowMachine(cfg.follow, time.monotonic, embed_ok=False, log=self._ev)   # decisions -> events.jsonl
        self._follow_pack = follow_pack_lines(self.session)
        self._follow_embed_failed = False
        if self.embed is not None and self.lang in cfg.embed_langs:
            self._spawn(self._follow_warm())
        if self._follow_task is None:
            self._follow_task = asyncio.get_running_loop().create_task(self._follow_loop())

    async def _follow_warm(self) -> None:
        """Embed the pack lines once, on the embedding thread, after the bank index (the margin needs them)."""
        pack, cache = list(self._follow_pack), self._follow_cache

        def work(e: Embedder) -> int:
            for t in pack:
                if t not in cache:
                    from .follow import unit   # noqa: PLC0415
                    cache[t] = unit(e.embed(PREFIX + t))
            return len(pack)

        try:
            t0 = time.perf_counter()
            n = await self.embed.run_job(work)       # type: ignore[union-attr]
            self.emitter.metric("", "follow_warm", lines=n, ms=round((time.perf_counter() - t0) * 1000, 1))
        except Exception as e:  # noqa: BLE001 - without it the margin is simply absent
            self.emitter.metric("", "follow_warm_failed", reason=f"{type(e).__name__}: {e}"[:160])

    def _follow_sync(self) -> bool:
        f = self.follow
        if f is None:
            return False
        ok = self.embed is not None and self.embed.ready and not self._follow_embed_failed
        f.embed_ok = ok
        if ok != self._follow_embed_ok:      # without the embedder the card never flips: say so once per change
            self._follow_embed_ok = ok
            self.emitter.metric("", "follow_embed_state", ok=ok, divergence=("on" if ok else "off (coverage only)"),
                                state=self.embed.state if self.embed is not None else "absent")
        return True

    async def _follow_loop(self) -> None:
        while not self.stopped.is_set():
            await asyncio.sleep(self.config.follow_tick_s)
            f = self.follow
            if f is None or f.turn_id is None or f.ended or self.halted:
                continue
            self._follow_tick(f)

    @_follow_safe
    @_follow_safe
    def _follow_tick(self, f: FollowMachine) -> None:
        self._follow_sync()
        f.tick()
        self._follow_apply()

    @_follow_safe
    def _follow_embed_result(self, req: NeedEmbed, scores: dict, others: dict | None) -> None:
        self._follow_sync()
        self.follow.on_embed(req.seq, scores, others)       # type: ignore[union-attr]
        self._follow_apply()

    @_follow_safe
    def _follow_me(self, msg: dict, final: bool) -> None:
        if self.single:
            if not self.closing:
                self.writer.on_me(msg, final)      # he covers points of the card
            return
        if self.session is None or self.halted or self.closing or not self._follow_sync():
            return
        tid = msg.get("turn_id")
        if not isinstance(tid, str) or not tid:
            return
        self.follow.on_me(tid, str(msg.get("text", "")), final)     # type: ignore[union-attr]
        self._follow_apply()

    def _follow_remote_activity(self) -> None:
        if self.follow is not None:
            self.follow.on_remote_activity()

    @_follow_safe
    def _follow_question(self, st: TurnState) -> None:
        """A question is being answered: follow mode of the previous turn is over, this card is the reference."""
        f = self.follow
        if f is None or self.session is None:
            return
        self._follow_sync()
        if f.turn_id == st.turn_id:
            f.reset_cards()               # the same question answered again (offline retry, late bank hit)
        else:
            if f.turn_id is not None and not f.ended and any(f.stats.values()):
                self.emitter.metric(f.turn_id, "follow_end", reason="new_question", **dict(f.stats))
            f.new_turn(st.turn_id, since=st.partial_changed or st.finished_at)
            for c in self._follow_calls:
                if c.turn_id != st.turn_id and not c.done.is_set():
                    c.discard()           # a follow card of the old answer must not land on the new question
            self._follow_calls = [c for c in self._follow_calls if c.turn_id == st.turn_id]
        self._follow_banks.clear()
        self._follow_bank(st)
        if self._size(st, st.final_text) == "short":
            f.end("short_card")           # a one-line card (small talk, logistics) has no line to follow: nothing continues it
        self._follow_apply()

    @_follow_safe
    def _follow_bank(self, st: TurnState) -> None:
        f = self.follow
        if f is None or f.turn_id != st.turn_id or st.bank_hit is None or self.session is None:
            return
        bid = st.bank_hit.bank_id
        rec = self.session.bank.get(bid)
        if rec is None or bid in self._follow_banks:
            return
        self._follow_banks.add(bid)
        orig = f"orig-{st.turn_id}"          # the overlay shows the bank card as the original card until the fast tier answers
        if rec.get("opener"):
            f.add_line(f"bank:{bid}", "bank", "say", str(rec["opener"]), source="bank", report_as=orig)
        for pt in rec.get("points", []):
            f.add_line(f"bank:{bid}", "bank", "point", str(pt), source="bank", report_as=orig)

    @_follow_safe
    def on_probe_escalated(self, call: Call) -> None:
        st = self.ts.get(call.turn_id)
        if st is not None and self.follow is not None:
            self._follow_question(st)

    def on_card_line(self, call: Call, kind: str, text: str) -> None:
        """A complete line of a card the overlay shows (S/F/D/C). Lines of a buffered S call arrive in `on_card_released`."""
        if call.discarded or call.buffered or (call.probe and call.kind != "question"):
            return
        self._log_card(call, kind, text)
        self._own_card_line(call, kind, text)
        if self.follow is None:
            return
        self._follow_feed(call, kind, text)

    @_follow_safe
    def on_card_released(self, call: Call) -> None:
        if call.discarded or (call.probe and call.kind != "question"):
            return
        if call.say_line or call.points:
            self._log_card(call, "say" if call.say_line else "point", call.say_line or call.points[0])
        if call.done.is_set():
            self._log_card_done(call)       # a buffered call that finished before it was released: its card is complete only now
        if call.say_line:
            self._own_card_line(call, "say", call.say_line)
        for pt in call.points:
            self._own_card_line(call, "point", pt)
        if self.follow is None:
            return
        if call.say_line:
            self._follow_feed(call, "say", call.say_line)
        for pt in call.points:
            self._follow_feed(call, "point", pt)

    def _log_card(self, call: Call, kind: str, text: str) -> None:
        """events.jsonl: a card (or the next tier's lines of it) reached the overlay: turn id, tier and the first words."""
        if call.id in self._logged_cards:
            return
        self._logged_cards.add(call.id)
        self._ev("card", turn=call.turn_id, tier=call.tier, id=call.id, kind=kind, text=clip(text, CARD_CHARS),
                 probe=call.probe or None, now=call.turn_id.startswith("now-") or None)

    def _log_card_done(self, call: Call) -> None:
        """events.jsonl `card_done`: a card call that reached the overlay has finished; its whole SAY and points (each line up to
        CARD_FULL_CHARS) for the app's transcript, which shows the card under the row it answered. `card` keeps the 60-character
        first line; `refs` are the sources the lines cited. Nothing for a call that was discarded, never released, or a statement
        probe (not a card)."""
        if (call.tier not in ("S", "F", "D", "C") or call.discarded or call.buffered or not call.done.is_set()
                or (call.probe and call.kind != "question") or call.id in self._logged_card_done):
            return
        if not call.say_line and not call.points:
            return
        self._logged_card_done.add(call.id)
        self._ev("card_done", turn=call.turn_id, tier=call.tier, id=call.id,
                 say=clip(call.say_line, CARD_FULL_CHARS) if call.say_line else None,
                 points=[clip(p, CARD_FULL_CHARS) for p in call.points], refs=call.refs or None)

    # ------------------------------------------------------------------ room route: the owner's own voice, told by text
    def _own_card_line(self, call: Call, kind: str, text: str) -> None:
        """Remember the lines of the card on screen: what he would read aloud. S/F (and D's points after them) make one card
        in reading order, a follow card (C) is its own."""
        if kind == "say":
            self.wrote(call.turn_id, text)
        if call.tier in ("S", "F", "D"):
            self._own.add(call.turn_id, "orig", kind, text, new_say=(kind == "say" and call.tier in ("S", "F")))
        elif call.tier == "C":
            self._own.add(call.turn_id, call.id, kind, text)

    def wrote(self, turn_id: str, say: str) -> None:
        """A SAY line of this turn's card is on screen."""
        self._said[turn_id] = (self.call_type, say)

    def _own_bank(self, st: TurnState) -> None:
        """A bank hit puts the bank entry's opener and points on the overlay (the P card) until the fast tier answers: they are
        what he may read aloud, so the own-voice match learns them under the original card's key (F's SAY replaces them)."""
        if self.session is None or st.bank_hit is None:
            return
        rec = self.session.bank.get(st.bank_hit.bank_id)
        if rec is None or self._own_turns.get(st.turn_id) in ("me", "split"):
            return
        if self._own.turn_id == st.turn_id and self._own.cards.get("orig"):
            return                      # the fast tier's card is already on screen
        opener, points = rec.get("opener"), [str(p) for p in rec.get("points", [])]
        if opener:
            self.wrote(st.turn_id, str(opener))
            self._own.add(st.turn_id, "orig", "say", str(opener), new_say=True)
        for pt in points:
            self._own.add(st.turn_id, "orig", "point", pt)
        if opener or points:
            self._ev("own_card", turn=st.turn_id, source="bank", bank=st.bank_hit.bank_id, lines=(1 if opener else 0) + len(points))

    def _room_route(self, msg: dict, final: bool) -> tuple[dict | None, dict | None]:
        """A `room` partial or turn: (the part that is his, the part that stays in the room). While a card is on screen, a text whose
        words line up with it in order (runtime/own.py) is the owner reading the card, so it is relabelled `me`: it goes down the `me` path
        (follow mode's coverage, the transcript as `[<name>]`) and never fires a card; whatever the room route had started for it is
        dropped. A fragment of the card counts too once he is reading it (a reading session, a cursor on the card), and a text that
        holds his reading and then the next speaker's words is split: the prefix is `me` (turn id `<id>m`), the remainder stays `room`
        under the turn's own id and is judged for kind and probe on its own. Anything else stays `room`. A turn keeps its label unless
        its text stops lining up (`own.stay`)."""
        tid = msg.get("turn_id")
        text = str(msg.get("text", ""))
        if not isinstance(tid, str) or not tid or not self._own.has_card():
            if final and isinstance(tid, str):
                self._ev("room_text", turn=tid, final=True, label="room", reason="no_card", words=len(text.split()), text=clip(text))
            return None, msg
        prev = self._own_turns.get(tid)
        langs = list(dict.fromkeys([msg_lang(msg) or self.lang, self.lang]))
        for lg in langs:
            v = self._own.judge(text, lg, already=(prev or "room") != "room", turn_id=tid, final=final)
            if v.label != "room":
                break
        self._own_turns[tid] = v.label
        sc = self._own.note_speech(text, lg)
        own, was = v.label != "room", (prev or "room") != "room"
        cfg = self.config.own
        if own != was or (final and (own or v.matched >= cfg.min_matched)):
            self.emitter.metric(tid, "room_own", own=own, share=round(v.share, 3), matched=v.matched, content=v.content,
                                final=final, card=v.card)
        if final or v.label != prev:
            self._ev("room_text", turn=tid, final=final, lang=lg, label=v.label, rule=v.rule, share=round(v.share, 3), matched=v.matched,
                     content=v.content, card=v.card, reading=v.reading, cursor=v.cursor, own=round(sc, 2), words=len(text.split()), text=clip(text),
                     rest=clip(v.room_text) if v.label == "split" else None,
                     me_words=len(v.me_text.split()) if v.label == "split" else None)
        if v.label == "room":
            return None, msg
        if v.label == "split":
            return self._split_room_msg(msg, v)
        self._drop_room_turn(tid, final)
        return {**msg, "speaker": "me"}, None

    def _drop_room_turn(self, tid: str, final: bool) -> None:
        """The room route had started on a text that turned out to be his: close what it began."""
        st = self.ts.get(tid)
        if st is not None:
            for c in st.s_calls:
                c.discard()
            if st.d_call:
                st.d_call.discard()
            if st.d_timer is not None and not st.d_timer.done():
                st.d_timer.cancel()
            if final:
                st.finished = True
        if self.active_remote == tid:
            self.active_remote = None

    def _split_room_msg(self, msg: dict, v) -> tuple[dict, dict]:
        """His reading is `v.me_text` (turn id `<id>m`), the next speaker's words are `v.room_text` (the turn's own id). The cue and the
        kind Swift sent were for the whole text: they stay only when the cue's words (`cue_why`) are in the remainder, or the
        remainder is closed by a question mark; otherwise the remainder is a statement and the probe decides."""
        tid = msg["turn_id"]
        rest_text = v.room_text
        low = rest_text.lower()
        why = msg.get("cue_why")
        in_rest = (isinstance(why, str) and why.lower() in low) or rest_text.rstrip().endswith("?")
        rest = {**msg, "text": rest_text, "speaker": "room"}
        if "cue" in msg:
            rest["cue"] = bool(msg["cue"]) and (in_rest if isinstance(why, str) else True)
        if msg.get("kind") == "question":
            rest["kind"] = "question" if in_rest else "statement"
        if not in_rest:
            rest.pop("cue_why", None)
            rest.pop("cue_strong", None)
        return {**msg, "speaker": "me", "turn_id": f"{tid}m", "text": v.me_text}, rest

    @_follow_safe
    def _follow_feed(self, call: Call, kind: str, text: str) -> None:
        f = self.follow
        if f is None or f.turn_id != call.turn_id:
            return
        if call.tier in ("S", "F"):
            f.add_line(f"orig-{call.turn_id}", call.tier, kind, text)
        elif call.tier == "C":
            f.add_line(call.id, "C", kind, text)
            if kind == "say" and "follow_card" not in call.t:
                now = time.time()
                call.t["follow_card"] = now
                self.emitter.metric(call.turn_id, "follow_card", now, id=call.id, reason=call.follow_reason,
                                    first_sentence_ms=round((now - call.t.get("fire", now)) * 1000, 1),
                                    since_decision_ms=round((now - call.follow_t0) * 1000, 1))
        elif call.tier == "D":
            f.add_line(f"d:{call.id}", "D", kind if kind == "point" else "say", text, source="ref")
        else:
            return
        self._follow_sync()
        self._follow_apply()

    @_follow_safe
    def _follow_apply(self) -> None:
        f = self.follow
        if f is None:
            return
        for fx in f.drain():
            if isinstance(fx, Covered):
                self.follow_counts["covered"] += 1
                self.emitter.emit({"type": "covered", "turn_id": f.turn_id, "card_id": fx.card_id, "point": fx.point})
                self.emitter.metric(f.turn_id or "", "follow_covered", card_id=fx.card_id, point=fx.point, via=fx.via,
                                    score=fx.score)
            elif isinstance(fx, Diverged):
                self.follow_counts["diverged"] += 1
                self.emitter.metric(f.turn_id or "", "follow_diverged", reason=fx.reason, lexical=fx.lex_score,
                                    unmatched=fx.words, embed=fx.embed, margin=fx.margin, run_words=fx.run_words,
                                    ms=fx.ms, ms_since_start=fx.start_ms)
                self._follow_launch("diverged")
            elif isinstance(fx, Refresh):
                self.follow_counts["refresh"] += 1
                self.emitter.metric(f.turn_id or "", "follow_refresh", new_words=fx.new_words)
                self._follow_launch("refresh")
            elif isinstance(fx, NeedEmbed):
                self._follow_embed(fx)
            elif isinstance(fx, Ended):
                self.emitter.metric(f.turn_id or "", "follow_end", reason=fx.reason, **{k: v for k, v in f.stats.items()})

    @_follow_safe
    def _follow_launch(self, reason: str) -> None:
        f = self.follow
        st = self.ts.get(f.turn_id or "") if f is not None else None
        if f is None or st is None or self.halted or self.closing or self.session is None:
            if f is not None:
                f.c_failed(reason="no_turn" if st is None else "halted" if self.halted else "closing" if self.closing else "no_session")
            return
        orig = f.card_lines(f.original_id)
        card = [("SAY: " if ln.kind == "say" else "- ") + ln.text for ln in orig]
        cur = f.card_lines(f.visible_id) if f.visible_id != f.original_id else []
        said = [ln.text for cid in f.order for ln in f.cards[cid].lines if ln.covered and ln.visible]
        now_card = [("SAY: " if ln.kind == "say" else "- ") + ln.text for ln in cur] if reason == "refresh" and cur else None
        words = f.his_text().split()
        his = ("... " if len(words) > 160 else "") + " ".join(words[-160:])
        on_screen = {ln.text for ln in orig} | {ln.text for ln in cur}
        shown = list(dict.fromkeys(ln.text for cid in f.order for ln in f.cards[cid].lines
                                   if ln.tier in ("C", "D") and ln.text not in on_screen))[-12:]
        tail = follow_tail(st.final_text, self._call_lang(), his, card, said, now_card, reason, me_on=self.about is not None, shown=shown)
        call = self._launch("C", st.turn_id, his, tail, st.turns_before, buffered=False)
        if call is None:
            f.c_failed(reason=f"call_refused:{reason}")
            self.emitter.metric(st.turn_id, "follow_dropped", reason=reason)
            return
        call.follow_reason = reason
        call.follow_t0 = time.time()
        self._follow_calls.append(call)
        self.follow_counts["c_calls"] += 1
        f.c_started(call.id)

    @_follow_safe
    def _follow_c_done(self, call: Call) -> None:
        f = self.follow
        if f is None or f.turn_id != call.turn_id:
            return
        if call.discarded or call.error is not None:
            f.c_done()
            return
        if call.held_say is None and not call.held_points:
            f.c_done(shown=False)          # NONE, or nothing: the model had nothing new
            self.follow_counts["c_empty"] += 1
            self.emitter.metric(call.turn_id, "follow_empty", id=call.id, reason=call.follow_reason, stop=call.stop_reason)
            return
        self._spawn(self._follow_gate(call))     # the card is on the screen only after the repeat guard (c_in_flight stays up)

    async def _follow_vectors(self, texts: list[str]) -> dict[str, list[float]] | None:
        """Unit vectors of `texts` for the repeat guard, on the embedding thread; None when the path is not available (the lexical
        rule alone then decides) or takes longer than `follow_repeat_wait_s`."""
        cfg = self.config
        if self.embed is None or not self.embed.ready or self._follow_embed_failed or self.lang not in cfg.embed_langs:
            return None
        cache = self._follow_cache
        try:
            return await asyncio.wait_for(self.embed.run_job(lambda e: embed_all(e.embed, texts, cache, PREFIX)),
                                          timeout=cfg.follow_repeat_wait_s)
        except Exception as e:  # noqa: BLE001 - without vectors the lexical rule decides
            self.emitter.metric("", "follow_repeat_embed_failed", reason=f"{type(e).__name__}: {e}"[:160])
            return None

    async def _follow_gate(self, call: Call) -> None:
        """The new follow card against what he has seen and said this turn (runtime/repeat.py): a SAY line that repeats drops the
        card, a point that repeats is dropped alone; nothing left means the card on screen stays."""
        f = self.follow
        shown = False
        try:
            if f is None or f.turn_id != call.turn_id or call.discarded or self.halted:
                return
            p = self.config.follow_repeat
            say, pts = call.held_say, list(call.held_points)
            refs = f.shown_texts() + his_chunks(f.his_text(), p)
            vecs = await self._follow_vectors([*([say] if say else []), *pts, *refs])
            if self.follow is not f or f.turn_id != call.turn_id or call.discarded or self.halted:
                return
            keep_say, kept, found = filter_card(say, pts, refs, vecs, p)
            for kind, line, like, score in found:
                self._ev("point_dropped" if kind == "point" else "card_suppressed", turn=call.turn_id, tier="C", id=call.id,
                         why="repeat", reason="follow_repeat", text=clip(line, CARD_CHARS), like=clip(like, CARD_CHARS), score=score)
            if found:
                self.follow_counts["c_repeat"] += len(found)
                self.emitter.metric(call.turn_id, "follow_repeat", id=call.id, lines=len(found), embed=vecs is not None)
            shown = call.show_held(keep_say, kept)
            if not shown:
                self.follow_counts["c_empty"] += 1
                self.emitter.metric(call.turn_id, "follow_empty", id=call.id, reason=call.follow_reason, stop="repeat")
        finally:
            if f is not None and f.turn_id == call.turn_id:
                f.c_done(shown=shown or call.discarded)

    def _follow_embed(self, req: NeedEmbed) -> None:
        self._follow_req = req            # a request that has not started yet is replaced: only the newest runs
        if not self._follow_busy:
            self._follow_busy = True
            self._spawn(self._follow_embed_loop())

    async def _follow_embed_loop(self) -> None:
        try:
            while self._follow_req is not None and self.follow is not None and self.embed is not None:
                req, self._follow_req = self._follow_req, None
                pack, cache = self._follow_pack, self._follow_cache
                t0 = time.perf_counter()
                try:
                    scores, others = await self.embed.run_job(
                        lambda e, req=req: score_matrix(e.embed, req, cache, PREFIX, pack))     # type: ignore[arg-type]
                except Exception as e:  # noqa: BLE001 - the detector falls back to the lexical rule
                    self._follow_embed_failed = True
                    self.emitter.metric("", "follow_embed_failed", reason=f"{type(e).__name__}: {e}"[:160])
                    self._follow_sync()
                    return
                self.emitter.metric(self.follow.turn_id or "", "follow_embed", ms=round((time.perf_counter() - t0) * 1000, 2),
                                    seq=req.seq)
                self._follow_embed_result(req, scores, others if pack else None)
        finally:
            self._follow_busy = False

    # ------------------------------------------------------------------ offline recovery
    def _retry_pending(self) -> None:
        tid, self.pending_turn = self.pending_turn, None
        if not tid or (tid != self.latest_remote_turn and not self._regen_current(tid)):
            return
        st = self.ts.get(tid)
        if st is None or st.retried_offline or not (self.auto_cards or st.card_now):     # it may have become a private call meanwhile
            return
        st.retried_offline = True
        self.emitter.metric(tid, "offline_retry")
        self._answer_again(st)

    def _answer_again(self, st: TurnState) -> None:
        """The turn's answer never reached the screen: the same question from the start."""
        st.s_calls = []
        st.d_call = None
        st.fast = None
        st.check_call = None
        st.d_done = False
        st.verdict_sent = False
        self._endpoint(st)
        if st.fast is None and st.turn_id == self._regen:
            self._end_regen()

    # ------------------------------------------------------------------ live nudges (tier K; runtime/nudges.py)
    def _nudge_off(self, where: str, e: BaseException) -> None:
        """Whatever goes wrong in the nudge path turns nudges off for the session; one `nudge_error` metric says what."""
        log.exception("live nudges failed in %s; off for this session", where)
        if self.nudges is not None:
            self.nudges = None
            self.emitter.metric("", "nudge_error", where=where, reason=f"{type(e).__name__}: {e}"[:200])

    def _nudges_load(self) -> None:
        """Tolerant load at start: no file, VERSE_NUDGES=0 or a malformed file all mean no nudges (never BAD_SESSION)."""
        from .nudges import FLOOR_S     # the floor guard's continuation window (kept local to the nudge path)
        self.nudges = None
        self._nudge_call = None
        self._nudge_held_call: str | None = None
        if os.environ.get("VERSE_NUDGES") == "0" or self.session is None:
            return
        try:
            items = load_nudges(self.session.path / "nudges.jsonl")
            if items:
                judge = os.environ.get("VERSE_NUDGE_MODEL", "sonnet").strip().lower()
                self._nudge_route, self._nudge_label = NUDGE_JUDGES.get(judge, NUDGE_JUDGES["sonnet"])
                sweep = os.environ.get("VERSE_NUDGE_SWEEP", "").strip()
                self.nudges = NudgeTracker(items, clock=lambda: self._clock(), floor_s=FLOOR_S,
                                           **({"sweep_every": max(0, int(sweep))} if sweep.isdigit() else {}))
        except Exception:  # noqa: BLE001
            log.exception("nudges.jsonl could not be loaded; no nudges")
            self.nudges = None

    def _nudge_observe(self, it: dict) -> None:
        try:
            tr = self.nudges
            if tr is None:
                return
            for nid in tr.observe(it.get("speaker", ""), str(it.get("text", "")), it.get("t_audio_end")):
                self._ev("nudge_retire", id=nid, turn=it.get("turn_id"), why="number", cleared=False, history=True)
        except Exception as e:  # noqa: BLE001
            self._nudge_off("history", e)

    def _nudge_turn(self, msg: dict) -> None:
        """A final turn of either speaker: the money rule, stage A and, for candidates, one K call (one at a time: while one
        is in flight a new evaluation is skipped, not queued)."""
        try:
            tr = self.nudges
            speaker = msg.get("speaker", "remote")
            if tr is None or speaker not in ("me", "remote") or self.route_kind == "room":
                return
            if self.session is None or self.halted or self.closing or self.stopped.is_set():
                return
            tid = msg.get("turn_id")
            res = tr.on_turn(tid, speaker, str(msg.get("text", "")), msg.get("t_audio_end"), closed_by=turn_closed_by(msg))
            for nid in res.retired:
                self._ev("nudge_retire", id=nid, turn=tid, why="number", cleared=nid in res.clear)
            for nid in res.clear:
                self.emitter.emit({"type": "nudge_clear", "id": nid})
            if tr.held is not None:
                self._nudge_release()     # the owner took the floor, or the money rule retired the held nudge
            ev = res.evaluation
            if ev is None:
                return
            if self._nudge_call is not None and not self._nudge_call.done.is_set():
                tr.defer(ev)          # not dropped: one catch-up runs when the call in flight returns (`_nudge_catch_up`)
                skip: str | None = "in_flight"
            else:
                skip = self._nudge_try(ev)
            self._ev("nudge_gate", turn=tid, speaker=speaker, candidates=ev.candidates, keys=res.key_hits, reason=ev.reason,
                     skipped=skip, pending=skip == "in_flight")
        except Exception as e:  # noqa: BLE001
            self._nudge_off("turn", e)

    def _nudge_try(self, ev: Evaluation) -> str | None:
        """Launch the K call for `ev`; the reason it was not launched, or None."""
        if self.offline:
            return "offline"
        if self.limiters[route_params(self._nudge_route)["model"]].fraction_left() < NUDGE_BUCKET_MIN:
            return "bucket_low"
        return "not_started" if self._launch_k(ev) is None else None

    def _nudge_catch_up(self) -> None:
        """After a K call: the evaluations skipped while it was in flight get one catch-up over the window as it is now."""
        tr = self.nudges
        if tr is None or tr.pending is None or self.halted or self.closing or self.stopped.is_set():
            return
        ev = tr.take_pending()
        if ev is None:
            return
        self._ev("nudge_gate", turn=ev.turn_id, speaker=None, candidates=ev.candidates, keys=[], reason=ev.reason,
                 skipped=self._nudge_try(ev), pending=False)

    def _launch_k(self, ev: Evaluation) -> Call | None:
        """The K call: the judge tier's request (tuple, system prompt, pack, transcript) with the nudge tail and NUDGE_MAX_TOKENS."""
        tr = self.nudges
        if tr is None or self.session is None or self.halted:
            return None
        if self.config.budget_usd is not None and self.spend >= self.config.budget_usd:
            return None
        tail = nudge_tail([(nid, tr.nudges[nid].when, tr.nudges[nid].who) for nid in ev.candidates], ev.window,
                          "en")   # English only in v1
        route = self._nudge_route
        req = build_request(route, route_params(route, max_tokens=NUDGE_MAX_TOKENS), self.session.pack_for_model,
                            list(self.turns), tail, self.about, self._directives(route))
        est_in = (sum(len(b.get("text", "")) for b in req["messages"][0]["content"]) + len(self.about or "")) // 4
        if not self.limiters[req["model"]].try_acquire(est_in, req["max_tokens"]):
            return None
        call = Call(self, "K", ev.turn_id, " ".join(t for _, t in ev.window), req, buffered=False, route=self._nudge_label)
        call.nudge_eval = ev
        tr.launched(ev)
        self.calls.append(call)
        self._nudge_call = call
        call.task = self._spawn(call.run())
        return call

    def _nudge_done(self, call: Call) -> None:
        try:
            tr = self.nudges
            ev = call.nudge_eval
            if tr is None or ev is None:
                return
            if call.discarded:
                self._ev("nudge_judge", turn=ev.turn_id, call=call.id, candidates=ev.candidates, result="discarded")
                return
            if call.error is not None:
                self._ev("nudge_judge", turn=ev.turn_id, call=call.id, candidates=ev.candidates,
                         result=f"error:{call.error.kind}")
                self._nudge_catch_up()
                return
            if self.halted or self.closing or self.stopped.is_set():
                return
            out = "\n".join(call.summary_lines)
            fire, reason, info = tr.judge(ev, out, remote_open=self._nudge_remote_open())
            self._ev("nudge_judge", turn=ev.turn_id, call=call.id, candidates=ev.candidates, result=reason, pick=info.get("id"),
                     quote=clip(info.get("quote") or "", 160), age_s=info.get("age_s"), stop=call.stop_reason,
                     held=bool(info.get("held")),
                     raw=clip(out, 300), window=clip(" | ".join(f"{sp}: {t}" for sp, t in ev.window), 900))
            for nid, turn, why in tr.dropped:
                self._ev("nudge_drop", id=nid, turn=turn, why=why)
            tr.dropped.clear()
            if fire is not None and fire.held:
                # fired by the other side's words while they may still be explaining: shown once the floor is free
                self._nudge_held_call = call.id
                self._ev("nudge_hold", id=fire.nudge.id, turn=fire.turn_id, call=call.id, speaker=fire.speaker,
                         quote=clip(fire.quote, 160))
                self._spawn(self._nudge_hold_wait(tr))
            elif fire is not None:
                self._nudge_show(fire, call.id)
            self._nudge_catch_up()
        except Exception as e:  # noqa: BLE001
            self._nudge_off("judge", e)

    def _nudge_show(self, fire, call_id: str | None, held_s: float | None = None) -> None:
        tr = self.nudges
        n = fire.nudge
        self.emitter.emit({"type": "nudge", "id": n.id, "title": n.title, "lines": list(n.say), "turn_id": fire.turn_id,
                           "ttl_s": tr.ttl_s if tr is not None else 0})
        self._ev("nudge_fire", id=n.id, turn=fire.turn_id, call=call_id, speaker=fire.speaker, quote=clip(fire.quote, 160),
                 title=n.title, **({"held_s": held_s} if held_s is not None else {}))

    def _nudge_remote_open(self) -> bool:
        """A remote utterance is open: a partial of a remote turn whose final has not arrived (a late partial of a closed turn
        leaves `active_remote` on that turn; it does not count)."""
        st = self.ts.get(self.active_remote) if self.active_remote else None
        return st is not None and not st.finished

    def _nudge_release(self) -> bool:
        """The held nudge, if any, shown or dropped now (`NudgeTracker.release`); True when it is resolved."""
        try:
            tr = self.nudges
            if tr is None or tr.held is None:
                return True
            t0 = tr.held_t0
            fire, why = tr.release(self._nudge_remote_open())
            if why == "holding":
                return False
            if why == "released" and fire is not None:
                self._nudge_show(fire, self._nudge_held_call, held_s=round(self._clock() - t0, 2))
            elif fire is not None:
                self._ev("nudge_drop", id=fire.nudge.id, turn=fire.turn_id, why=why)
            self._nudge_held_call = None
            return True
        except Exception as e:  # noqa: BLE001
            self._nudge_off("release", e)
            return True

    async def _nudge_hold_wait(self, tr: NudgeTracker) -> None:
        """Polls the held nudge until it is shown or dropped (the age rule bounds the wait), or the session ends."""
        while self.nudges is tr and tr.held is not None and not self.halted and not self.closing and not self.stopped.is_set():
            if self._nudge_release():
                return
            await asyncio.sleep(0.1)

    # ------------------------------------------------------------------ F2: rolling summary (tier R)
    def _roll_due(self) -> bool:
        cfg = self.config
        new = len(self.turns) - self._rolled_n
        if new <= 0:
            return False
        if new >= cfg.summary_every_turns:
            return True
        return (self._roll_t0 is not None and self._last_audio_end is not None
                and self._last_audio_end - self._roll_t0 >= cfg.summary_every_s)

    def _turn_in_flight(self) -> bool:
        """A question is being spoken or answered: S/F/D own the connection, the rate bucket and the moment."""
        if self._deciding > 0 or self.writer.busy:
            return True
        if self.active_remote is not None and time.monotonic() - self._last_partial_t < self.config.summary_partial_stale_s:
            return True
        return any(c.tier in ("S", "F", "V", "D", "C") and not c.done.is_set() for c in self.calls)

    def _defer(self, reason: str) -> None:
        if reason != self._defer_reason:    # one metric per reason, not one per event
            self._defer_reason = reason
            self.emitter.metric("", "summary_deferred", reason=reason)

    def _maybe_roll(self) -> None:
        cfg = self.config
        if self.session is None or self.closing or self.halted or self.offline or self.stopped.is_set():
            return
        if not self._roll_due():
            self._defer_reason = None
            return
        if self._roll_call is not None and not self._roll_call.done.is_set():
            return
        if self._final_task is not None and not self._final_task.done():
            return
        if self._turn_in_flight():
            return self._defer("turn_in_flight")
        if self.limiters[model_of("rolling")].fraction_left() < cfg.summary_bucket_min:
            return self._defer("bucket_low")
        if cfg.budget_usd is not None and self.spend >= cfg.budget_usd * cfg.summary_budget_frac:
            return self._defer("budget")
        self._defer_reason = None
        n = len(self.turns)
        call = self._launch("R", "", "", rolling_tail(self._call_lang(), self.running.as_lines()), list(self.turns),
                            buffered=False)
        if call is not None:
            # this window is used up even if the pass fails: a failing call is not retried in a loop
            self._rolled_n, self._roll_t0, self._roll_call = n, self._last_audio_end, call

    @staticmethod
    def _summary_lines(call: Call) -> list[str]:
        lines = list(call.summary_lines)
        if call.stop_reason == "max_tokens" and lines:
            lines.pop()          # the last line was cut off mid-sentence
        return lines

    def _rolling_done(self, call: Call) -> None:
        if call.discarded or call.error is not None or call.stop_reason == "refusal":
            return
        if self.running.merge_lines(parse_lines(self._summary_lines(call))):
            shown = self._kept.plus(self.running)
            self.emitter.emit({"type": "actions", "items": list(shown.actions)})
            self.emitter.emit({"type": "summary", **shown.lists()})

    # ------------------------------------------------------------------ F2: final summary (tier A) / stop
    def _write_summary(self, r: Running, *, note: str | None, n: int) -> Path | None:
        assert self.session is not None
        md = render_markdown(r, text=r.text, meta={"session": self.session.meta.get("session_id"), "turns": n,
                                                   "model": model_of("rolling" if note is not None else "final_single" if self.single else "final"),
                                                   "follow": dict(self.follow_counts) if self.follow_on else None},
                             note=note)
        self._summary_written = True
        try:
            return write_run(self.session.path, self._run(), md)
        except OSError as e:
            self._status("error", f"cannot write summary.md: {type(e).__name__}")
            return None

    async def summarize(self, timeout: float | None = None) -> None:
        """Final merge (one call on the D prefix) into summary.md. Idempotent for an unchanged transcript."""
        if self.session is None or not self.turns:
            return
        task = self._final_task
        if task is None or task.done():
            if self._final_n == len(self.turns) and self._final_events:
                for ev in self._final_events:
                    self.emitter.emit(ev)
                return
            task = self._final_task = self._spawn(self._run_final(len(self.turns)))
        try:
            await asyncio.wait_for(asyncio.shield(task), timeout)
        except asyncio.TimeoutError:
            log.warning("final summary still running after %.0f s; closing with the draft on disk", timeout or 0)

    async def _run_final(self, n: int) -> None:
        # Notes of a call type that read more are on disk until the merge is done, and part of the result only when the merge is not whole.
        # The model does not get them: it reads the whole transcript again, under the present type.
        notes, kept = self.running.copy(), self._kept
        draft = kept.plus(notes)
        older = "" if kept.is_empty() else f"; {OLDER_NOTES}"
        self._write_summary(draft, note="final merge pending" + older, n=n)    # on disk even if the merge never finishes
        reason: str | None = None
        final = draft
        call = self._launch("A", "", "", final_tail(self._call_lang(), notes.as_lines()), list(self.turns), buffered=False)
        if call is None:
            reason = "not started (halted, budget or rate limit)"
        else:
            await call.done.wait()
            if call.discarded:
                reason = "cancelled"
            elif call.error is not None:
                reason = call.error.kind
            elif call.stop_reason == "refusal":
                reason = "refusal"
            else:
                got = Running()
                got.merge_lines(parse_lines(self._summary_lines(call)))
                if got.is_empty():
                    reason = "empty answer"
                else:
                    mine, final = got, got
                    if call.stop_reason == "max_tokens":   # truncated: keep what the rolling pass had as well
                        mine = got.plus(Running(notes.decisions, notes.actions, notes.open))
                        final = mine.plus(Running(kept.decisions, kept.actions, kept.open))
                    if self._kept is not kept:             # the call type changed since: this was written from more
                        self._kept = self._kept.plus(final)
                    else:
                        self.running = mine.copy()
                        if final is got:
                            self._kept = Running()
                        elif older:                        # cut off, so the older notes were added back
                            reason = "cut off"
        if self._kept is not kept and not self._kept.is_empty():     # changed while it was written, however the request ended
            reason, older = reason or "the call type changed", f"; {OLDER_NOTES}"
        note = None if reason is None else f"final merge unavailable ({reason}); rolling notes only{older}"
        path = self._write_summary(final, note=note, n=n)
        ev = {"type": "summary", **final.lists(), "final": reason is None, "conflicts": list(final.conflicts),
              "text": final.text, "path": str(path) if path else None}
        if reason is not None:
            ev["draft_reason"] = reason
        events = [{"type": "actions", "items": list(final.actions)}, ev]
        for e in events:
            self.emitter.emit(e)
        self.emitter.metric("", "summary_final", ok=reason is None, reason=reason, turns=n,
                            cost_usd=rounded(call.cost()) if call else 0.0)
        if reason is None:
            self._final_n, self._final_events = n, events

    async def stop(self) -> None:
        """`control stop`: drop whatever S/F/D/R is in flight (as before), run the final merge, then shut down."""
        if self.stopped.is_set():
            return
        await self._end_warm_for_stop()
        self.closing = True
        self._drop_held("stop")
        self.writer.end_all("stop")
        for c in self.calls:
            if not c.done.is_set() and c.tier != "A":
                c.discard()
        try:
            await self.summarize(timeout=self.config.final_timeout_s)
        except Exception:  # noqa: BLE001 - a summary problem must never keep the process from exiting
            log.exception("final summary failed")
        await self.shutdown()

    async def shutdown(self) -> None:
        if self.stopped.is_set():
            return
        self.stopped.set()
        self.writer.end_all("stop")
        self.events.close()
        if self._follow_task is not None:
            self._follow_task.cancel()
        if self.embed is not None:
            self.embed.close()
        for c in self.calls:
            if not c.done.is_set():
                c.discard()
        for t in list(self.tasks):
            if not t.done():
                t.cancel()
        await asyncio.gather(*list(self.tasks), return_exceptions=True)
        for c in self.calls:
            if not c.traced and c.done.is_set():
                c.dropped_reason = c.dropped_reason or "not_shown"     # finished, held back, and nothing ever asked for it
                self.trace_call(c)
        if self.session is not None:
            self._run()
        self.trace.close()
        await self.transport.aclose()
