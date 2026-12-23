"""What happens to a line of the single answer route before he can read it.

`shown_line` cleans it: no source references, no labels, no markup, not longer than about the size of its place on the card. A line that is
only a control word, or a point that talks about the notes, is not shown at all. A dropped SAY line means that there is no card; no point
ever takes its place.

`Material.check` only finds things to write into the log (`decision.checks`): numbers and names that stand in no source, a claim about him
without a source, a comment about the question, pay that nobody asked about. Nothing is hidden because of it until each check has been
counted on real answers."""

from __future__ import annotations

import re

from ..owner import OWNER
from . import answer_prompt as AP
from .events import clip
from .lines import is_meta, is_sentinel, split_refs
from .me import is_wish

LIMITS = {"ask": AP.ASK_WORDS, "hint": AP.MAYBE_WORDS, "say": AP.SAY_WORDS, "point": AP.POINT_WORDS, "add": AP.ADD_WORDS}
SPOKEN = ("say", "point")
SLACK = 1.5                  # the limits are "about": a sentence somewhat over them stays whole
HEADER_SLACK = 2             # words over the limit before a header is cut

_MARKUP = re.compile(r"\*\*|`|^#+\s+|^[•*]\s+")
_LABEL = re.compile(r"^(?:ASK|MAYBE|SAY|ADD)\s*:\s*")
_SENTENCE = re.compile(r"(?<=[.!?])\s+(?=[\"“'(]?[^\W\d_a-zà-ÿçğıöşü]|\d)")
# A sentence that takes back part of the one before it: the two are never separated.
_TURNS = re.compile(r"(?:but|except|only|unless|though|however|ma|però|tranne|solo|ama|fakat|ancak|sadece)\b", re.IGNORECASE)


def _fit(text: str, limit: int) -> str:
    """Whole sentences up to the limit. The first one always stays, whatever its length."""
    if AP.words(text) <= limit * SLACK:
        return text
    kept, *rest = _SENTENCE.split(text)
    for s in rest:
        if AP.words(kept) + AP.words(s) > limit and not _TURNS.match(s):
            break
        kept += " " + s
    return kept


def shown_line(kind: str, text: str) -> tuple[str | None, str | None]:
    """(the line as he reads it, why it is not shown); one of the two is None. `kind`: a key of LIMITS."""
    text = " ".join(split_refs(AP.split_refs(text)[0])[0].split())
    text = _MARKUP.sub("", text).strip()
    text = _LABEL.sub("", text).strip()
    if not re.search(r"\w", text):
        return None, "empty"
    if is_sentinel(text):
        return None, "control"
    limit = LIMITS[kind]
    if kind not in SPOKEN:
        w = text.split()
        return (text if len(w) <= limit + HEADER_SLACK else " ".join(w[:limit]).rstrip(",;:.") + "…"), None
    if kind == "point" and is_meta(text):
        return None, "about_the_notes"
    text = _fit(text, limit)
    if kind == "point" and AP.words(text) > 2 * limit:
        return None, "too_long"
    return text, None


# ---------------------------------------------------------------- checks that only write to the log
_NUMBER = re.compile(r"\d[\d.,']*\d|\d")
_THOUSANDS = re.compile(r"[.,'](?=\d{3}(?!\d))")
_WORD = re.compile(r"[^\W\d_][\w'’-]*")
_ID = re.compile(r"\[([a-z]\d{2,4}|(?:me|lib|prep):[^\s\],;|]+)\]")
_ABOUT_HIM = re.compile(r"\b(?:I|I'm|I've|I'd|my|mine)\b")
_COMMENT = re.compile(r"\b(?:the question is|the other side|(?:they|he|she) (?:is|are) asking)\b", re.IGNORECASE)
_KNOWN = ("said", "transcript")


def numbers(text: str) -> set[str]:
    """The figures of a text in one spelling: "41,000" and "41.000" are both "41000"."""
    return {_THOUSANDS.sub("", n) for n in _NUMBER.findall(text)}


def _fold(word: str) -> str:
    return re.sub(r"['’]s$", "", word.lower())


class Material:
    """The words, figures and source ids a card of this call may use. Built once per prompt; `hear` adds what is said."""

    def __init__(self, *texts: str | None) -> None:
        self.words: set[str] = set()
        self.numbers: set[str] = set()
        self.ids: set[str] = set()
        for t in texts:
            if t:
                self.hear(t)
                # an id stands bare in the profile ("[m201]") and is cited as "me:m201"
                self.ids |= {i.lower() for x in _ID.findall(t) for i in ((x, f"me:{x}") if x.startswith("m") and ":" not in x else (x,))}

    def hear(self, text: str) -> None:
        self.words |= {_fold(w) for w in _WORD.findall(text)}
        self.numbers |= numbers(text)

    def _names(self, line: str) -> list[str]:
        out = []
        for s in _SENTENCE.split(line):
            for w in _WORD.findall(s)[1:]:          # the first word of a sentence is written large anyway
                if w[0].isupper() and w not in ("I", "I'm", "I've", "I'd", "I'll") and _fold(w) not in self.words:
                    out.append(w)
        return out

    def check(self, line: str, refs: list[str], question: str) -> list[str]:
        """What is doubtful about a spoken line, as short names."""
        out = []
        if any(r.lower() not in self.ids and r.lower() not in _KNOWN for r in refs):
            out.append("unknown_source")
        if numbers(line) - self.numbers:
            out.append("number")
        if self._names(line):
            out.append("name")
        if not refs and _ABOUT_HIM.search(line) and (numbers(line) or re.search(r"\b(?:live|speak|worked|built|studied|have been)\b", line)):
            out.append("no_source")
        if is_meta(line) or _COMMENT.search(line):
            out.append("comment")
        if OWNER.named and re.search(rf"\b{re.escape(OWNER.display_name.split()[0])}\b", line):
            out.append("third_person")
        if is_wish(line) and not is_wish(question):
            out.append("pay")
        return out


def dropped(kind: str, why: str, text: str) -> dict:
    """A line that was not shown, for the log."""
    return {"line": kind, "why": why, "text": clip(text)}
