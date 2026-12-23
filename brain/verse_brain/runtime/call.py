"""Per-session live-call directives: `call.json` in the session folder (optional).

`call_type` says what kind of call it is and decides what of the owner's profile the call may read (`LOADS`); the app and the note
import write it. The other keys are directives. Without them no request byte changes; with them, they are appended to the
frozen system prompt of the session (one text block, so the cache layout and the breakpoints stay as they are) and a matched
bank entry is named in the uncached tail. Unknown keys and bad values are ignored; an unreadable file is the same as no file.

    {
      "call_type": "work",             # interview | work | private; missing or unknown: `resolve_call_type`
      "card_lines": 2,                 # whole card at most N short lines: the SAY line and N-1 "- " lines (N from 1 to 3)
      "prefer_bank": true,             # a prepared bank entry that fits the question is the card, in its own words
      "numbers": "sources",            # "sources": numbers only from the session sources
                                       # "sources_n": same, and state n (the sample size) next to a measured figure
      "language": "en",                # cards in this language whatever the Language line says (en | it | tr)
      "tone": "calm, confident, never eager",   # free text (one line, at most 200 characters): the tone of every card
      "walkthrough_end": "14:07",      # Swift only: wall-clock time (24 h, local) for the time cue on the notch ...
      "minutes_from_start": 7          # ... or minutes after Start (the app reads both; the brain ignores them)
    }
"""

from __future__ import annotations

import json
import logging
from dataclasses import dataclass, replace
from pathlib import Path
from typing import TYPE_CHECKING

from ..owner import OWNER
from .answer_prompt import CALL_TYPES
from .protocol import LANGS

if TYPE_CHECKING:
    from .protocol import Session

log = logging.getLogger("verse.runtime.call")

CALL_FILE = "call.json"
MAX_CARD_LINES = 3
MAX_TONE_CHARS = 200
NUMBERS_MODES = ("sources", "sources_n")
_LANG_NAME = {"en": "English", "it": "Italian", "tr": "Turkish"}


# ---------------------------------------------------------------- what a call may read
@dataclass(frozen=True)
class Loads:
    """What a request may hold besides the identity card (always there) and the session's own prep."""
    career: bool = False         # the career profile (me.md without LOOKING FOR and pay)
    wishes: bool = False         # LOOKING FOR, pay, other applications; so also the search in his files, which hold all of these
    work: bool = False           # work.md, the owner's hand-written work notes
    standing_prep: bool = False  # the persona or general prep, in an unprepared call
    auto_cards: bool = True


# None: a prepared session whose type nobody has chosen yet. It may be an interview, so the career profile is there; it may be a call
# with his employer, so nothing about what he wants next is. His files stay closed then too: no word list finds every note about
# another application in them.
LOADS: dict[str | None, Loads] = {
    "interview": Loads(career=True, wishes=True, standing_prep=True),
    "work": Loads(work=True),
    "private": Loads(auto_cards=False),
    None: Loads(career=True),
}


def reads_more(before: str | None, after: str | None) -> bool:
    """A call of type `before` reads something of his that one of type `after` may not."""
    a, b = LOADS[before], LOADS[after]
    return any(getattr(a, x) and not getattr(b, x) for x in ("career", "wishes", "work", "standing_prep"))


def _read_call(folder: Path) -> object:
    try:
        return json.loads((folder / CALL_FILE).read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, ValueError):
        return None


def resolve_call_type(folder: Path, unprepared: bool) -> str | None:
    """The `call_type` of the session's `call.json`. Missing or unknown: "work" for an unprepared call, None ("not chosen yet") for a
    prepared one, which never becomes a work call without being asked."""
    raw = _read_call(folder)
    value = raw.get("call_type") if isinstance(raw, dict) else None
    if isinstance(value, str) and value in CALL_TYPES:
        return value
    if value is not None:
        log.warning("unknown call_type in %s; taken as not given", CALL_FILE)
    return "work" if unprepared else None


def is_unprepared(name: str, meta: dict) -> bool:
    """A stored session that ran without a prep of its own (its pack, if it has one, is a copy of the standing prep)."""
    return name.startswith("adhoc-") or meta.get("kind") == "adhoc" or meta.get("mode") == "unprepared"


def reads_pack(call_type: str | None, unprepared: bool) -> bool:
    """The session's pack goes into its requests: always when he prepared it, the standing prep only in an interview."""
    return LOADS[call_type].standing_prep or not unprepared


def for_call(session: "Session", call_type: str | None, unprepared: bool) -> "Session":
    return session if reads_pack(call_type, unprepared) else replace(session, pack="", whole="", bank={})


@dataclass(frozen=True)
class CallDirectives:
    card_lines: int | None = None
    prefer_bank: bool = False
    numbers: str | None = None
    language: str | None = None
    tone: str | None = None

    @property
    def active(self) -> bool:
        """Any directive that changes a request (the time cue is the app's)."""
        return bool(self.card_lines or self.prefer_bank or self.numbers or self.language or self.tone)

    def system_text(self, route: str) -> str | None:
        """The block appended to the system prompt of `route` (S, F, C: the fast text; D: the deep text); None without directives."""
        if not self.active:
            return None
        deep = route == "D"
        lines = [OWNER.fill("CALL DIRECTIVES (set by {owner} for this call; they win over the line counts and word limits above; "
                            "they do not apply to SUMMARIZE requests):")]
        n = self.card_lines
        if n:
            if deep:
                lines.append(f"- Card size: the card on his screen is at most {n} short line{'s' if n != 1 else ''} and the opener is "
                             "already on it. When the opener is right, write OPENER_OK and nothing else: no points. After "
                             "OPENER_WRONG write one point of at most 8 words (keywords) that gives the right direction. "
                             "A CARD SIZE: DEEP line in the request wins over this.")
            elif n == 1:
                lines.append("- Card size: the whole card is ONE short line. Write the SAY line only (keywords, at most 10 words, at "
                             "most one number), no \"- \" lines, then the BANK line.")
            else:
                lines.append(f"- Card size: the whole card is at most {n} short lines: the SAY line and {n - 1} \"- \" "
                             f"line{'s' if n != 2 else ''} (keywords, at most 8 words each, at most one number in the whole card), then "
                             + OWNER.fill("the BANK line. Write fewer words, not full sentences: {owner} says the rest himself. A CARD SIZE: "
                                         "DEEP line in the request wins over this."))
        if self.prefer_bank:
            if deep:
                lines.append("- Prepared answers: when a PREPARED DEEP ANSWER is shown, take your points from it, in its words, cut to size.")
            else:
                # The decision whether the entry fits belongs to the BANK CHECK alone; this rule only says what the card is once
                # it is made. Stated as "when an entry fits ... the card is that entry", it made Haiku judge the fit by the
                # prepared answer's content and pull real paraphrases (10 of 66 runs against 0 of 66 without prefer_bank,
                # tests/live_bank_verdict.py, 2026-11-12); with this wording 3 of 66 on the same cases (17 of 132 on all 44
                # held-out paraphrases, against 7 of 132 without prefer_bank). Dropping the PREPARED ANSWER block instead
                # gave 14 of 132 and cut the cards that reuse the entry's opener from 97 % to 82 %, so the block stays.
                lines.append("- Prepared answers: this rule applies only after the BANK line is written, and never changes it: the "
                             "BANK CHECK alone decides that line, from the question and the entry's phrasings. After BANK: <id> of a "
                             "PREPARED ANSWER block, the card is that block: keep its wording, cut words to fit the card size, add no "
                             "points of your own; prefer the prepared wording to your own. After BANK: none, ignore the block and "
                             "answer the question itself.")
        if self.numbers:
            lines.append("- Numbers: a number, date or name may appear only when the sources named in the rules above give it, in the "
                         "same form: never round, convert, add up or estimate. When no source has the figure, leave the number out.")
            if self.numbers == "sources_n":
                lines.append("- Sample size: when a measured figure is written and the source also gives how many cases it was measured "
                             "on (n), say n next to the figure. When no source gives n, leave it out; never invent one.")
        if self.language:
            lines.append(f"- Language: write every line in {_LANG_NAME[self.language]}, even when the Language line, the question "
                         "or a name is in another language.")
        if self.tone:
            lines.append(f"- Tone: {self.tone}. It changes the wording only, never the facts, the numbers or the line format.")
        return "\n".join(lines)


def parse_call(raw: object) -> CallDirectives | None:
    """The directives of a decoded `call.json`; None when it is not an object."""
    if not isinstance(raw, dict):
        return None
    n = raw.get("card_lines")
    card = n if isinstance(n, int) and not isinstance(n, bool) and 1 <= n <= MAX_CARD_LINES else None
    numbers = raw.get("numbers") if raw.get("numbers") in NUMBERS_MODES else None
    lang = raw.get("language") if isinstance(raw.get("language"), str) and raw.get("language") in LANGS else None
    tone = raw.get("tone")
    tone = " ".join(tone.split())[:MAX_TONE_CHARS].rstrip(" .") if isinstance(tone, str) else None
    return CallDirectives(card_lines=card, prefer_bank=raw.get("prefer_bank") is True, numbers=numbers, language=lang,
                          tone=tone or None)


def load_call(folder: Path) -> CallDirectives | None:
    """`<folder>/call.json`, or None when there is none, it is unreadable or it holds no usable directive."""
    d = parse_call(_read_call(folder))
    return d if d is not None and d.active else None


def bank_hint(rec: dict | None) -> str:
    """The PREPARED ANSWER block for the tail of a fast call: the matched bank entry as the card it would be."""
    if not rec:
        return ""
    # "matched this question; use it as the card" made Haiku confirm and copy the card for near misses (46 % of 153 runs,
    # tests/live_bank_verdict.py, 2026-11-12): the block only names the candidate; the BANK CHECK next to it decides.
    # After the BANK CHECK in the tail and apart from it (prompt.fast_tail): the card to write once BANK names the entry, not
    # evidence for or against the fit.
    lines = [f"PREPARED ANSWER [{rec.get('id', '')}] (the card to write only after BANK: {rec.get('id', '')}; it plays no "
             "part in the BANK CHECK):"]
    if rec.get("opener"):
        lines.append(f"SAY: {' '.join(str(rec['opener']).split())}")
    lines += [f"- {' '.join(str(p).split())}" for p in rec.get("points", [])]
    return "\n".join(lines) if len(lines) > 1 else ""
