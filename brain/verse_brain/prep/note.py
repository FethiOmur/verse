"""The prepared note (`note.md`): parse it, check it, render it as a pack. No model, no network, no clock (docs/note-format.md).

`parse_note` is a pure function. It never drops text: a question block it cannot read stays in the note as prose and is reported
with its line number, and so is every line that has no place. Three things of a note are for the writer and not for the call, so
they stay in `note.md` and out of the pack: the "How to read this note" paragraph, "Why they ask" and the sources in brackets
(kept per entry in `Entry.sources`).

`check_note` measures whether the prepared lines can be said aloud. The word limits are the live card's own
(runtime/answer_prompt.py). It only warns: the text is his.

`render_note_pack` writes the whole note, or, with a budget, what fits, and then says what it left out. Meeting, rules, facts,
positions, his questions, his update and his way of speaking are never cut. The import uses the whole note for the live pack and a budget
only for the short one; when the whole note is too long he names the topics to leave out (`topic_sizes`, `without_topics`).
"""

from __future__ import annotations

import math
import re
from dataclasses import dataclass, field, replace
from pathlib import Path

from ..runtime.answer_prompt import CALL_TYPES, POINT_WORDS, SAY_WORDS
from .ground import do_not_say
from .model import PrepError
from .nudges import ParsedNudges, model_lines, parse_nudges
from .pack import DO_NOT_SAY_HEADER, INSTEAD_LABEL, POSITIONS_HEADER
from .sources import norm
from .voice import UNCONFIRMED_LABEL, with_voice

CHARS_PER_TOKEN = 2.6        # measured on packs: 2.64 to 2.9. The low end, so an estimate is never too small
IMPORT_SHARE = 0.8           # `--prep-note` imports a note when at least this share of its question blocks can be read
LONG_WORD = 12               # letters; a word this long is hard to say when it is not one of his Terms
MAX_ID_CHARS = 48

MEETING, FACTS, NEVER, POSITIONS, SPEAK, QUESTIONS, UPDATE, TERMS = (
    "meeting", "facts", "never", "positions", "speak", "questions", "update", "terms")
UPDATE_PARTS = ("Since last time", "Today", "What I need")


@dataclass
class Item:
    text: str
    line: int


@dataclass
class Rule:
    text: str
    line: int
    instead: str = ""
    unconfirmed: bool = False


@dataclass
class FollowUp:
    question: str                # "" when the line names no question
    answer: str


@dataclass
class Entry:
    question: str
    opener: str
    points: list[str]
    follow_ups: list[FollowUp]
    fallback: str
    sources: list[str]           # what stood in the source brackets
    line: int                    # the line of the answer
    id: str = ""


@dataclass
class Topic:
    title: str
    line: int
    blocks: list[Entry | Item] = field(default_factory=list)       # in the note's order; an Item is prose


@dataclass
class Term:
    term: str
    text: str
    line: int


@dataclass
class Problem:
    line: int
    kind: str                    # unread | answer_long | point_long | numbers | commas | abbreviation | long_word
    text: str


@dataclass
class Note:
    title: str = ""
    call_type: str | None = None
    language: str = "en"
    lines: list[str] = field(default_factory=list)
    meeting: list[Item] = field(default_factory=list)
    facts: list[Item] = field(default_factory=list)
    never_say: list[Rule] = field(default_factory=list)
    positions: list[Item] = field(default_factory=list)
    how_i_speak: list[Item] = field(default_factory=list)
    my_questions: list[Entry | Item] = field(default_factory=list)
    update: list[Topic] = field(default_factory=list)
    topics: list[Topic] = field(default_factory=list)
    terms: list[Term] = field(default_factory=list)
    nudges: ParsedNudges = field(default_factory=ParsedNudges)
    problems: list[Problem] = field(default_factory=list)
    entries: list[Entry] = field(default_factory=list)             # every question block that was read, in the note's order
    q_blocks: int = 0                                              # question headings in the note

    @property
    def share_read(self) -> float:
        return len(self.entries) / self.q_blocks if self.q_blocks else 0.0


# ------------------------------------------------------------------------------------------------------------ small text tools

_SOURCE = re.compile(r"\s*\((?:sources?|src)\s*:\s*((?:[^()]|\([^()]*\))*)\)", re.IGNORECASE)
_SOURCE_END = re.compile(_SOURCE.pattern + r"\s*([.!?])(?=\s|$)", re.IGNORECASE)
_CUT = "\x1e"                    # a sentence end that is certain, because a source bracket closed the sentence
_ABBREVIATION_END = re.compile(r"(?:^|[\s(])(?:e\.g|i\.e|vs|approx|dr|mr|mrs|ms|prof|no|nr|st|inc|ltd|s\.r\.l|s\.p\.a|[A-Za-z])\.$", re.IGNORECASE)
_GAP = re.compile(r"[.!?…][\"'”’)]*(\s+)")
_OPEN_SINGLE = re.compile(r"(?:^|(?<=[\s(:]))['‘](?=\w)")
_CLOSE_SINGLE = re.compile(r"(?<=\S)['’](?=[\s.,;:)?!]|$)")


def _flat(s: str) -> str:
    return " ".join(s.split())


def _words(s: str) -> int:
    return len(s.split())


def _strip_sources(text: str, found: list[str] | None = None) -> str:
    """`text` without its source brackets; what they named is added to `found`."""
    if found is not None:
        found += [s for m in _SOURCE.finditer(text) if (s := _flat(m.group(1))) and s not in found]
    return _SOURCE.sub("", _SOURCE_END.sub(lambda m: m.group(2) + _CUT, text))


def _in_quotes(before: str) -> bool:
    return (before.count('"') % 2 == 1 or before.count("“") > before.count("”")
            or len(_OPEN_SINGLE.findall(before)) > len(_CLOSE_SINGLE.findall(before)))


def _sentences(text: str) -> list[str]:
    """Sentences of a text; a quotation stays in one piece."""
    out: list[str] = []
    for part in text.split(_CUT):
        start = 0
        for m in _GAP.finditer(part):
            nxt = part[m.end():].lstrip("\"'“‘([")[:1]
            head = part[start:m.start(1)]
            if not (nxt.isupper() or nxt.isdigit()) or _ABBREVIATION_END.search(head) or _in_quotes(head):
                continue
            out.append(head)
            start = m.end()
        out.append(part[start:])
    return [s for s in (_flat(x) for x in out) if s.strip(".")]


# ------------------------------------------------------------------------------------------------------------ the note's shape

_HEADING = re.compile(r"^(#{1,6})\s+(.*\S)\s*$")
_Q_HEADING = re.compile(r"^###\s+Q(?:\d+\s*[:.)-]?|\s*[:.)-])\s*(.*)$")
_RULE_LINE = re.compile(r"^\s*-{3,}\s*$")
_BULLET = re.compile(r"^\s*(?:[-*]|\d{1,2}[.)])\s+(.*\S)\s*$")
_LABEL_LINE = re.compile(r"^([A-Z][^.?!:]{0,60}|[A-Z][^:]{0,60}\([^)]*\)[^.:]{0,20}):(?:\s+(.*))?$")
_CALL = re.compile(rf"^call:\s*({'|'.join(CALL_TYPES)})\b\s*[.,;|]?\s*(?=$|language\b)", re.IGNORECASE)
_LANGUAGE = re.compile(r"\blanguage:\s*([^\W\d_]+)\s*\.?", re.IGNORECASE)
_LANGUAGES = {"en": "en", "english": "en", "inglese": "en", "it": "it", "italian": "it", "italiano": "it",
              "tr": "tr", "turkish": "tr", "türkçe": "tr"}
_HOW_TO_READ = re.compile(r"^how to read\b", re.IGNORECASE)
_SECTIONS = (
    (MEETING, r"(?:the )?meeting"),
    (FACTS, r"(?:confirmed |my )?facts(?: about \w+(?: \w+){0,3})?"),
    (NEVER, r"(?:never|do not|don't) (?:say|mention)"),
    (POSITIONS, r"(?:my |fixed )?positions"),
    (SPEAK, r"how i (?:speak|talk)(?: .*)?"),
    (QUESTIONS, r"my questions(?: .*)?|questions (?:i|to) ask(?: .*)?"),
    (UPDATE, r"my update"),
    (TERMS, r"terms|glossary"),
)
_ASKS_FOR_QUESTIONS = re.compile(
    r"\b(?:do|did|have|got)\b.{0,12}\byou\b.{0,20}\bquestions?\b.{0,20}\b(?:us|me|for|to ask)\b|\bany (?:other )?questions (?:for|to) (?:us|me)\b|"
    r"\bwhat (?:questions do|would) you (?:have for|like to ask) (?:us|me)\b|\bhai (?:delle )?domande per (?:noi|me)\b|\bbize? soru", re.IGNORECASE)


def _section(label: str) -> str | None:
    """The section a heading or a header label names ("Confirmed facts (these win over memory)" is Facts); None for a topic."""
    s = _flat(re.sub(r"\([^)]*\)", " ", label)).strip(" :.").casefold()
    return next((name for name, rx in _SECTIONS if re.fullmatch(rx, s)), None)


@dataclass
class _Para:
    text: str
    line: int
    bullet: bool = False
    label: str = ""              # the header label the paragraph starts with


def _paragraphs(lines: list[tuple[int, str]]) -> list[_Para]:
    """Bullets and paragraphs with their wrapped lines joined. A line such as "Date: ..." starts its own paragraph."""
    out: list[_Para] = []
    open_ = False
    for no, raw in lines:
        if not raw.strip():
            open_ = False
            continue
        b = _BULLET.match(raw)
        label = None if b or raw[:1].isspace() else _LABEL_LINE.match(raw.strip())
        if b:
            out.append(_Para(b.group(1), no, True))
        elif label:
            out.append(_Para(raw.strip(), no, label=label.group(1)))
        elif open_:
            out[-1].text += " " + raw.strip()
        else:
            out.append(_Para(raw.strip(), no))
        open_ = True
    return out


# ------------------------------------------------------------------------------------------------------------ his rules

# A sentence is a rule when one of its clauses tells him what not to do: "I never talk about money first", "never state X". A clause
# about how things are ("If I do not hear a question", "I do not know yet", "it never finished") is not: as a rule it would forbid
# a true answer.
_CLAUSE = re.compile(r"[:;,]\s+|\s+(?=(?:and|but|so)\s)", re.IGNORECASE)
_RULE = re.compile(
    r"^(?:(?:and|but|so|then)\s+)*(?:i\s+)?(?:also\s+|still\s+)?(?:never\s+(?!\w*[^e\W]ed\b)|(?:do not|don't|don’t|must not)\s+"
    r"(?!(?:yet|know|have|need|see|hear|think|remember|work|own|use|live|speak|want|like|understand|believe)\b))[a-z]", re.IGNORECASE)
_POINTS_BACK = re.compile(r"\b(?:it|them|those|did)\b", re.IGNORECASE)


def _rules_in(p: _Para) -> list[Rule]:
    """The rules of one header paragraph. A rule that points back ("I never speak as if I did") takes the sentence before it along."""
    out: list[Rule] = []
    before = ""
    for s in _sentences(_strip_sources(p.text)):
        clauses = _CLAUSE.split(s)
        if any(_RULE.match(c) and (i == 0 or re.search(r"\bI\b", s)) for i, c in enumerate(clauses)):
            out.append(Rule(f"{before} {s}" if before and _POINTS_BACK.search(s) else s, p.line))
            before = ""
        else:
            before = s
    return out


_INSTEAD = re.compile(r"[\s;,.(]*\binstead:\s*(.+?)\)?\s*$", re.IGNORECASE)


def _never_item(p: _Para) -> Rule:
    text = _flat(_strip_sources(p.text).replace(_CUT, " "))
    m = _INSTEAD.search(text)
    return Rule(text[: m.start()] if m else text, p.line, instead=m.group(1) if m else "")


# ------------------------------------------------------------------------------------------------------------ one question block

_LABELS = "Why they ask|Answer|Points|Follow-ups?|Fallback"
_BLOCK_LABEL = re.compile(rf"^\s*({_LABELS})\s*:\s*|(?<=[\"”'’.!?;)])\s+(Points|Follow-ups?|Fallback)\s*:\s*")
# "OWNER TO CONFIRM: <fact>" marks something he has not confirmed. It is never spoken: `_without_markers` takes its sentence out of
# every line he could say. The marker with a colon becomes a rule through ground.do_not_say, one inside a sentence ("The date is
# OWNER TO CONFIRM") there. "OWNER TO SUPPLY" names a gap and no value, so outside the answers it may stay.
_MARKER = re.compile(r"\bOWNER TO (CONFIRM|SUPPLY)\b(:?)")
_CONFIRM_MARKER = re.compile(r"\bOWNER TO CONFIRM\b(:?)")
# an unconfirmed answer to a follow-up question together with the label of its fallback, which then is the answer
_FOLLOW_UP_FALLBACK = re.compile(r"((?<=[.?!])[\"'”’]+)?(?:[^.?!]|\.(?=\d))*\bOWNER TO (?:CONFIRM|SUPPLY)\b[^?]*?\bfallback:\s*", re.IGNORECASE)
_QUOTE_END = re.compile(r"(?:(?<=[.!?…])['’]|(?<=\S)[\"”])(?=\s|$)")


def _segments(body: list[tuple[int, str]]) -> dict[str, list[Item]]:
    """The block's text by label ("" for text before the first label). A bullet is its own piece, a wrapped line continues one."""
    out: dict[str, list[Item]] = {}
    label = ""
    for no, raw in body:
        if not raw.strip():
            continue
        rest = raw
        while rest is not None:
            m = _BLOCK_LABEL.search(rest)
            if m and m.group(2) == "Fallback" and label == "Follow-ups":
                m = None                              # a follow-up's own fallback is its answer (`_FOLLOW_UP_FALLBACK`)
            text, rest, nxt = (rest[: m.start()], rest[m.end():], (m.group(1) or m.group(2))) if m else (rest, None, None)
            pieces = out.setdefault(label, [])
            b = _BULLET.match(text)
            if b and text.lstrip()[:1] in "-*":
                pieces.append(Item(b.group(1), no))
            elif text.strip():
                if pieces:
                    pieces[-1].text += " " + text.strip()
                else:
                    pieces.append(Item(text.strip(), no))
            if nxt:
                label = "Follow-ups" if nxt.startswith("Follow-up") else nxt
                out.setdefault(label, []).append(Item("", no))
    return {k: [p for p in v if p.text.strip()] for k, v in out.items()}


_CLOSE = {'"': '"', "“": "”", "'": "'", "‘": "’"}


def _quoted(text: str) -> tuple[str, str] | None:
    """(the quotation `text` starts with, what follows it); None when it does not start with one that closes. The quotation ends at
    a quote mark after a full stop, or, when there is none, at the first quote mark that ends a word."""
    close = _CLOSE.get(text[:1])
    if close is None:
        return None
    ends = [i for i in range(2, len(text)) if text[i] == close and (i + 1 == len(text) or not text[i + 1].isalnum())]
    end = next((i for i in ends if text[i - 1] in ".!?…"), ends[0] if ends else None)
    return None if end is None else (text[1:end].strip(), text[end + 1:].strip())


def _follow_ups(text: str) -> list[FollowUp]:
    """`Is it live? 'No, on dev.' And the tests? They passed.` as pairs. Text that belongs to no question is kept with an empty one."""
    out: list[FollowUp] = []
    rest = text.replace(_CUT, " ").strip()
    asked = False                                     # the last item is a question that waits for its answer
    while rest:
        rest = rest.lstrip("/ ")
        q = _quoted(rest) if asked or rest[:1] in '"“' else None
        if q is not None:
            piece, rest = q
            rest = re.sub(r"^[.,;](?=\s|$)", "", rest).strip()
            is_question = not asked and piece.endswith("?")
        else:
            piece = _first_sentence(rest)
            rest = rest[len(piece):].strip()
            is_question = piece.endswith("?")
        piece = _flat(piece)
        if not piece:
            continue
        if is_question and asked:
            out[-1].question += " " + piece
        elif is_question:
            out.append(FollowUp(piece, ""))
            asked = True
        else:
            if not out:
                out.append(FollowUp("", ""))
            out[-1].answer = _flat(out[-1].answer + " " + piece)
            asked = False
    return out


def _first_sentence(text: str) -> str:
    """The part of `text` up to its first sentence end; a question mark before a quotation ends one too."""
    for m in re.finditer(r"[.!?…]+(?=\s|$)", text):
        head = text[: m.end()]
        nxt = text[m.end():].lstrip()[:1]
        if head.endswith("?") or not nxt or ((nxt.isupper() or nxt in "\"'“‘/") and not _ABBREVIATION_END.search(head)):
            return head
    return text


def _marked(text: str) -> tuple[str, bool]:
    """(what a marker names, whether it was cut). ground.py reads whole lines, so for a marker in a quotation it also takes what
    follows the quotation; that is the next part of the block and not forbidden."""
    end = next((m.start() for m in _QUOTE_END.finditer(text) if not _in_quotes(text[: m.start()])), None)
    return (text, False) if end is None else (text[:end], bool(text[end + 1:].strip(" .")))


def _without_markers(sentences: list[str], line: int, rules: list[Rule], marker: re.Pattern = _MARKER) -> list[str]:
    """The sentences without those that hold an OWNER TO CONFIRM marker; what such a sentence is about is added to `rules`."""
    out: list[str] = []
    for s in sentences:
        m = marker.search(s)
        if m is None:
            out.append(s)
            continue
        before, after = _BLOCK_LABEL.sub("", s[: m.start()]).strip(" ,;:"), s[m.end():].strip(" ,;.")
        if after.startswith(")"):                     # "(OWNER TO CONFIRM)" goes, "(the reason, OWNER TO CONFIRM)" keeps its words
            before, after = before[:-1] if before.endswith("(") else before + ")", after[1:].strip(" ,;.")
        before, after = re.sub(r"\s+(?:is|are)$", "", before.lstrip("\"'“‘").strip()), _marked(after)[0].strip(" ,;.")
        about = ", ".join(x for x in (before, after) if x)
        if about and (before or m.group() != "OWNER TO CONFIRM:"):
            rules.append(Rule(about, line, unconfirmed=True))
    return out


def _entry(question: str, body: list[tuple[int, str]], rules: list[Rule]) -> tuple[Entry | None, str, list[Item]]:
    """(the entry, why it could not be read, text of the block that stands before its first label)."""
    seg = _segments(body)
    if not question:
        return None, "the heading has no question", []
    if not seg.get("Answer"):
        return None, "it has no `Answer:` line with text", []
    sources: list[str] = []

    def spoken(pieces: list[Item]) -> list[str]:
        return [s for p in pieces for s in _without_markers(_sentences(_strip_sources(p.text, sources)), p.line, rules)]

    line = seg["Answer"][0].line
    answer = _strip_sources(" ".join(p.text for p in seg["Answer"]), sources)
    q = _quoted(answer.strip())
    if q is not None:
        opener, points = " ".join(spoken([Item(q[0], line)])) if _MARKER.search(q[0]) else q[0], spoken([Item(q[1], line)])
    else:
        said = spoken([Item(answer, line)])
        opener, points = (said[0], said[1:]) if said else ("", [])
    opener = _flat(opener.replace(_CUT, " "))
    given = seg.get("Points", [])
    # one paragraph of points is cut into sentences; a list of points is already cut
    points += spoken(given) if len(given) < 2 else [t for p in given if (t := " ".join(spoken([p])))]
    follow = _strip_sources(" ".join(p.text for p in seg.get("Follow-ups", [])), sources)
    follow_ups = _follow_ups(_FOLLOW_UP_FALLBACK.sub(r"\1 ", follow))
    for f in follow_ups:
        if _MARKER.search(f"{f.question} {f.answer}"):
            f.question, f.answer = (" ".join(_without_markers(_sentences(x), line, rules if _CONFIRM_MARKER.search(x) else []))
                                    for x in (f.question, f.answer))
    fallback: list[str] = []
    for p in seg.get("Fallback", []):                 # its quotation; what follows the quotation is a point again
        fq = _quoted(_strip_sources(p.text, sources).strip())
        said = _flat((fq[0] if fq else p.text).replace(_CUT, " "))
        if _MARKER.search(said):
            said = " ".join(_without_markers(_sentences(said), p.line, rules))
        if said and said.rstrip(".") not in opener:
            fallback.append(said)
        points += spoken([Item(fq[1], p.line)]) if fq else []
    if not opener and fallback:                       # the answer is not confirmed, so he says what he prepared for that case
        opener, fallback = " ".join(fallback), []
    if not opener:
        return None, "its answer is not confirmed yet" if _MARKER.search(answer) else "its answer is empty", []
    for p in seg.get("Why they ask", []):
        _strip_sources(p.text, sources)
    follow_ups = [f for f in follow_ups if f.question or f.answer]
    return Entry(question, opener, points, follow_ups, " ".join(fallback), sources, line), "", seg.get("", [])


# ------------------------------------------------------------------------------------------------------------ the parser

def parse_note(text: str) -> Note:
    """The note as data. Pure: the same text gives the same result."""
    raw = text.splitlines()
    note = Note(lines=raw, nudges=parse_nudges(raw))
    lines = list(enumerate(model_lines(raw, note.nudges), start=1))
    unconfirmed = [r for r in do_not_say([t for _, t in lines]) if r["kind"] == "unconfirmed"]
    rules: list[Rule] = []
    for r in unconfirmed:
        no = int(r["ref"].removeprefix("prep:L"))
        # a marker with a `Fallback:` has its remedy there; what ground.py took for one is then the text around it
        instead = "" if re.search(r"\bfallback:", raw[no - 1], re.IGNORECASE) else r.get("instead", "")
        fact, cut = _marked(r["text"])
        rules.append(Rule(fact, no, "" if cut else _marked(instead)[0], True))

    section, title, title_line = "header", "", 0
    part = ""                                         # the `###` heading inside My update
    topic: Topic | None = None

    def in_topic() -> Topic:
        nonlocal topic
        if topic is None:
            topic = Topic(title, title_line)
            note.topics.append(topic)
        return topic

    def stated(text: str, line: int, marker: re.Pattern = _CONFIRM_MARKER) -> str:
        """Text that goes into the pack as it is, without its sources and without what he has not confirmed. A table is left whole:
        it has no sentences, and one marked cell would forbid all others."""
        text = _strip_sources(text)
        if marker.search(text) and not text.lstrip().startswith("|"):
            text = " ".join(_without_markers(_sentences(text), line, rules, marker))
        return _flat(text.replace(_CUT, " "))

    def put(kind: str, p: _Para) -> None:
        if kind == NEVER:
            rules.append(_never_item(p))
            return
        item = Item(stated(p.text, p.line), p.line)
        if not item.text:
            return
        if kind == TERMS:
            term, colon, line = item.text.partition(": ")
            if not colon:
                note.problems.append(Problem(p.line, "unread", "a term needs the form `term: what it means`"))
            note.terms.append(Term(term.strip(" *`"), line.strip(), p.line))
        elif kind == UPDATE:
            if not note.update or note.update[-1].title != part:
                note.update.append(Topic(part, p.line))
            note.update[-1].blocks.append(item)
        elif kind == "topic":
            in_topic().blocks.append(item)
        else:
            {MEETING: note.meeting, FACTS: note.facts, POSITIONS: note.positions, SPEAK: note.how_i_speak,
             QUESTIONS: note.my_questions}[kind].append(item)

    def take(body: list[tuple[int, str]]) -> None:
        """A run of lines without headings. A label on its own line opens a section for the bullets below it."""
        default = {"header": MEETING}.get(section, section)
        labelled: str | None = None
        for p in _paragraphs(body):
            if section == "header" and _HOW_TO_READ.match(p.text):
                rules.extend(_rules_in(p))
                labelled = None
                continue
            if section == "header" and not p.bullet and _header_fields(note, p):
                continue
            named = _section(p.label) if p.label else None
            if named:
                rest = p.text[len(p.label) + 1:].strip()
                labelled = None if rest else named
                if rest:
                    put(named, _Para(rest, p.line))
                continue
            if not p.bullet:
                labelled = None
            if section == "header":
                rules.extend(_rules_in(p))
            put(labelled or default, p)

    i = 0
    while i < len(lines):
        no, t = lines[i]
        h = _HEADING.match(t)
        end = i + 1
        while end < len(lines) and not _HEADING.match(lines[end][1]) and not _RULE_LINE.match(lines[end][1]):
            end += 1
        body = lines[i + 1: end]
        if h is None:                                 # the text before the first heading, or below a `---`
            take(lines[i: end] if not _RULE_LINE.match(t) else body)
        elif t.startswith("### Q") and (q := _Q_HEADING.match(t)):
            note.q_blocks += 1
            entry, why, loose = _entry(_flat(q.group(1)), body, rules)
            if entry is None:
                note.problems.append(Problem(no, "unread", f"this question block could not be read and is kept as plain text: {why}"))
                kept = stated("\n".join(x for _, x in body), no, _MARKER)
                in_topic().blocks.append(Item(_flat(f"{q.group(1)} {kept}"), no))
            else:
                entry.id = f"b{len(note.entries) + 1:03d}"
                note.entries.append(entry)
                if _ASKS_FOR_QUESTIONS.search(entry.question):
                    note.my_questions.append(entry)
                else:
                    in_topic().blocks.append(entry)
                for x in loose:
                    note.problems.append(Problem(x.line, "unread", "text before `Answer:` without a label is kept as plain text"))
                    in_topic().blocks.append(Item(stated(x.text, x.line), x.line))
        elif len(h.group(1)) == 1 and not note.title and section == "header":
            note.title = h.group(2)
            take(body)
        elif len(h.group(1)) <= 2:
            title, title_line, topic, part = h.group(2), no, None, ""
            section = _section(title) or "topic"
            take(body)
        else:                                         # a smaller heading inside a section
            if section == UPDATE:
                part = h.group(2)
                if part.casefold() not in {x.casefold() for x in UPDATE_PARTS}:
                    note.problems.append(Problem(no, "unread", f"`My update` knows the parts {', '.join(UPDATE_PARTS)}; `{part}` is kept as it is"))
            else:
                put("topic" if section == "header" else section, _Para(h.group(2) + ":", no))
            take(body)
        i = end

    seen: set[str] = set()
    for r in sorted(rules, key=lambda r: r.line):
        key = norm(r.text).rstrip(" .")
        if key and key not in seen:
            seen.add(key)
            note.never_say.append(r)
    note.problems.sort(key=lambda p: p.line)
    return note


def read_note(path: Path) -> Note:
    try:
        return parse_note(Path(path).expanduser().read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError) as e:
        raise PrepError(f"cannot read the note {path}: {e}") from e


def _header_fields(note: Note, p: _Para) -> bool:
    """Reads `Call:` and `Language:` from a header line; True when the line holds nothing else."""
    call = _CALL.match(p.text)
    if call and note.call_type is None:
        note.call_type = call.group(1).lower()
    lang = _LANGUAGE.search(p.text)
    if lang:
        note.language = _LANGUAGES.get(lang.group(1).casefold(), note.language)
    left = _CALL.sub("", p.text) if call else p.text
    return bool(call or lang) and not _LANGUAGE.sub("", left).strip()


# ------------------------------------------------------------------------------------------------------------ can he say it?

MONTHS = {name: i for i, names in enumerate((
    "january jan gennaio ocak", "february feb febbraio şubat", "march mar marzo mart", "april apr aprile nisan", "may maggio mayıs",
    "june jun giugno haziran", "july jul luglio temmuz", "august aug agosto ağustos", "september sep sept settembre eylül",
    "october oct ottobre ekim", "november nov novembre kasım", "december dec dicembre aralık"), start=1) for name in names.split()}
DATE = re.compile(rf"\b(\d{{1,2}})(?:st|nd|rd|th)?\s+({'|'.join(MONTHS)})\b\.?(?:\s+(\d{{4}}))?", re.IGNORECASE)
_ISO_DATE = re.compile(r"\b(\d{4})-(\d{2})-(\d{2})\b")
_NUMBER = re.compile(r"\d(?:[\d.,:]*\d)?")
_ABBREVIATION = re.compile(r"\b[A-Z][A-Z0-9]+s?\b")
_LONG = re.compile(rf"[^\W\d_]{{{LONG_WORD},}}")


def _numbers(text: str) -> list[str]:
    """The numbers of a line; a date counts as one."""
    return _NUMBER.findall(_ISO_DATE.sub("1", DATE.sub("1", text)))


def check_note(note: Note) -> list[Problem]:
    """What is hard to say, in line order. An unknown word is reported once, where it first appears."""
    out: list[Problem] = []
    known = norm(" ".join(t.term for t in note.terms))
    seen: set[str] = set()
    lower = set(re.findall(r"\b[a-z]+\b", "\n".join(note.lines)))   # NOT and TO are emphasis, not abbreviations
    for e in note.entries:
        n = _words(e.opener)
        if n > SAY_WORDS:
            out.append(Problem(e.line, "answer_long", f"the answer has {n} words (at most {SAY_WORDS}): {_short(e.opener)}"))
        if e.opener.count(",") + e.opener.count("(") > 1:
            out.append(Problem(e.line, "commas", f"the answer has two or more commas or brackets: {_short(e.opener)}"))
        for p in e.points:
            if (n := _words(p)) > POINT_WORDS:
                out.append(Problem(e.line, "point_long", f"a point has {n} words (at most {POINT_WORDS}): {_short(p)}"))
        for s in (e.opener, *e.points):
            if len(_numbers(s)) > 1:
                out.append(Problem(e.line, "numbers", f"more than one number in one line: {_short(s)}"))
            for kind, rx in (("abbreviation", _ABBREVIATION), ("long_word", _LONG)):
                for w in rx.findall(s):
                    if norm(w) not in seen and not (kind == "abbreviation" and w.lower() in lower) and not re.search(rf"\b{re.escape(norm(w))}", known):
                        seen.add(norm(w))
                        out.append(Problem(e.line, kind, w))
    return sorted(out, key=lambda p: p.line)


def _short(s: str, n: int = 70) -> str:
    return s if len(s) <= n else s[:n].rsplit(" ", 1)[0] + " ..."


def report_lines(note: Note, problems: list[Problem]) -> list[str]:
    """The check as text: what could not be read, one line per problem, the unknown words together, then the count."""
    out = [f"L{p.line}: {p.text}" for p in note.problems]
    out += [f"L{p.line}: {p.text}" for p in problems if p.kind not in ("abbreviation", "long_word")]
    for kind, label in (("abbreviation", "Abbreviations"), ("long_word", f"Words of {LONG_WORD} letters or more")):
        found = [f"{p.text} (L{p.line})" for p in problems if p.kind == kind]
        if found:
            out.append(f"{label} that are not in Terms: {', '.join(found)}")
    long_ = sum(p.kind == "answer_long" for p in problems)
    out.append(f"{long_} of {len(note.entries)} answers are too long to say in one breath")
    return out


# ------------------------------------------------------------------------------------------------------------ the pack

@dataclass
class NotePack:
    text: str
    tokens: int                                       # an estimate (CHARS_PER_TOKEN)
    left_out: list[str] = field(default_factory=list)          # one line per thing the budget cut, in the note's order
    entries_out: list[str] = field(default_factory=list)       # ids of the entries that are not in the pack at all


FULL, NO_FOLLOW_UPS, ONE_POINT, ANSWER_ONLY, OUT = 4, 3, 2, 1, 0
_CUT_LABEL = {NO_FOLLOW_UPS: "without its follow-ups", ONE_POINT: "answer and first point only", ANSWER_ONLY: "answer only", OUT: "left out"}


def estimate_tokens(text: str) -> int:
    return math.ceil(len(text) / CHARS_PER_TOKEN)


def _entry_lines(e: Entry, level: int = FULL) -> list[str]:
    if level == OUT:
        return []
    points = e.points if level > ONE_POINT else e.points[:1] if level == ONE_POINT else []
    out = [f"[{e.id}] Q: {e.question}", f"A: {e.opener}", *(f"- {p}" for p in points)]
    if e.fallback and level > ANSWER_ONLY:
        out.append(f"- If he does not know: {e.fallback}")
    if level == FULL:
        out += [f"  Q: {f.question} A: {f.answer}" if f.question and f.answer else f"  {'Q: ' if f.question else ''}{f.question or f.answer}"
                for f in e.follow_ups]
    return out


def render_note_pack(note: Note, budget: int | None = None, voice: str | None = None) -> NotePack:
    """The pack of a note. Without a budget it holds the whole note. With one (tokens, estimated), answers are shortened from the end
    of the note, and an answer in one sentence is kept as long as possible: first the follow-ups go, then all points but one, then the
    plain text of the topics, then the last point, and only then whole answers. Whatever goes is listed in `left_out`.
    His own questions are never shortened, also not a "Do you have questions for us?" block: its points are the questions."""
    level: dict[int, int] = {}                        # id(block) -> level; a block that is not listed is complete

    def render() -> str:
        L = [f"# {note.title}"] if note.title else []

        def add(heading: str, body: list[str]) -> None:
            if body:
                L.extend(([""] if L else []) + [heading, *body])

        def block(b: Entry | Item) -> list[str]:
            if isinstance(b, Entry):
                return _entry_lines(b, level.get(id(b), FULL))
            return [] if level.get(id(b)) == OUT else [f"- {b.text}"]

        add("## MEETING", [f"- {x.text}" for x in note.meeting])
        add(DO_NOT_SAY_HEADER, [f"- {UNCONFIRMED_LABEL if r.unconfirmed else ''}{r.text.rstrip(' .:,')}"
                                f"{f' ({INSTEAD_LABEL}{r.instead})' if r.instead else ''} | prep:L{r.line}" for r in note.never_say])
        add("## FACTS", [f"[f{i:03d}] {x.text}" for i, x in enumerate(note.facts, start=1)])
        add(POSITIONS_HEADER, [f"- {x.text}" for x in note.positions])
        add("## MY QUESTIONS (what the owner wants to ask them)", [ln for b in note.my_questions for ln in block(b)])
        add("## MY UPDATE (the owner's own status for this meeting)",
            [ln for t in note.update for ln in ([f"### {t.title}"] if t.title else []) + [f"- {b.text}" for b in t.blocks]])
        bank: list[str] = []
        for t in note.topics:
            body = [ln for b in t.blocks for ln in block(b)]
            if body:
                bank += ([f"### {t.title}"] if t.title else []) + body
        add("## ANSWER BANK (prepared answers by topic; an indented line is a follow-up question with its answer)", bank)
        add("## GLOSSARY", [f"[g{i:03d}] {t.term}: {t.text}" if t.text else f"[g{i:03d}] {t.term}" for i, t in enumerate(note.terms, start=1)])
        add("## HOW I SPEAK (the owner's wording and manner in this call; not facts, never cite)", [f"- {x.text}" for x in note.how_i_speak])
        return with_voice("\n".join(L) + "\n", voice)

    text = render()
    if budget is not None and estimate_tokens(text) > budget:
        topic_blocks = [b for t in note.topics for b in t.blocks]
        prose, answers = [b for b in topic_blocks if isinstance(b, Item)], [b for b in topic_blocks if isinstance(b, Entry)]
        steps = [(b, lv) for lv in (NO_FOLLOW_UPS, ONE_POINT) for b in reversed(answers)]
        steps += [(b, OUT) for b in reversed(prose)] + [(b, lv) for lv in (ANSWER_ONLY, OUT) for b in reversed(answers)]
        limit, size = int(budget * CHARS_PER_TOKEN), len(text)

        def chars(b: Entry | Item, lv: int) -> int:
            return sum(len(ln) + 1 for ln in (_entry_lines(b, lv) if isinstance(b, Entry) else [] if lv == OUT else [f"- {b.text}"]))

        for b, lv in steps:
            if size <= limit:
                break
            size -= chars(b, level.get(id(b), FULL)) - chars(b, lv)
            level[id(b)] = lv
        text = render()

    cut = [(b, level[id(b)]) for t in note.topics for b in t.blocks if id(b) in level
           and not (isinstance(b, Entry) and _entry_lines(b, level[id(b)]) == _entry_lines(b))]
    cut.sort(key=lambda x: x[0].line)
    left = [f"L{b.line}: {_short(b.question if isinstance(b, Entry) else b.text)} ({_CUT_LABEL[lv]})" for b, lv in cut]
    return NotePack(text, estimate_tokens(text), left, [b.id for b, lv in cut if isinstance(b, Entry) and lv == OUT])


NO_HEADING = "(no heading)"      # what a topic is called whose questions stand above the first `##`


@dataclass
class TopicSize:
    name: str
    line: int
    answers: int
    tokens: int                                       # an estimate, as in NotePack


def topic_sizes(note: Note) -> list[TopicSize]:
    """What each topic adds to the whole pack, in the note's order. Topics with the same heading count as one."""
    out: dict[str, TopicSize] = {}
    for t in note.topics:
        name = t.title or NO_HEADING
        s = out.setdefault(_flat(name).casefold(), TopicSize(name, t.line, 0, 0))
        s.answers += sum(isinstance(b, Entry) for b in t.blocks)
        s.tokens += estimate_tokens("\n".join([f"### {t.title}", *(ln for b in t.blocks for ln in (
            _entry_lines(b) if isinstance(b, Entry) else [f"- {b.text}"])), ""]))
    return list(out.values())


def without_topics(note: Note, names: list[str]) -> Note:
    """The note as the pack shows it when he leaves these topics out. The note itself, its rules, his questions and the bank keep all."""
    gone = {_flat(n).casefold() for n in names}
    known = {_flat(s.name).casefold(): s.name for s in topic_sizes(note)}
    if unknown := [n for n in names if _flat(n).casefold() not in known]:
        raise PrepError(f"the note has no topic {', '.join(repr(n) for n in unknown)}; its topics are: {'; '.join(known.values()) or 'none'}")
    return replace(note, topics=[t for t in note.topics if _flat(t.title or NO_HEADING).casefold() not in gone])


# ------------------------------------------------------------------------------------------------------------ session records

BANK_POINTS = 3                  # the session contract: an entry has at most three points; `deep` holds all of them


def bank_records(note: Note) -> list[dict]:
    out = []
    for e in note.entries:
        ref = f"prep:L{e.line}"
        more = [*e.points, *([f"If I do not know: {e.fallback}"] if e.fallback else []),
                *(f"If asked \"{f.question}\": {f.answer}" if f.question and f.answer else f.question or f.answer for f in e.follow_ups)]
        out.append({"id": e.id, "lang": note.language, "question": e.question, "paraphrases": {}, "opener": e.opener,
                    "points": e.points[:BANK_POINTS], "deep": " ".join(more),
                    "sources": [{"kind": "prep", "ref": ref, "quote": e.opener}] + [{"kind": "cited", "ref": ref, "quote": s} for s in e.sources]})
    return out


def fact_records(note: Note) -> list[dict]:
    """One record per fact, under the id it has in the pack. The app marks a figure on a card as known when a record has it as its
    `value`, so a fact carries its first date or number, and each further one gets a short record of its own after the last fact."""
    out: list[dict] = []
    more: list[tuple[str, str, Item]] = []
    for i, x in enumerate(note.facts, start=1):
        dates = [_flat(m.group()) for m in DATE.finditer(x.text)]
        numbers = [n for n in _NUMBER.findall(DATE.sub(" ", x.text)) if len(re.sub(r"\D", "", n)) > 1]
        values = list(dict.fromkeys([("date", d) for d in dates] + [("number", n) for n in numbers]))
        kind, value = values[0] if values else ("fact", "")
        out.append(_fact(f"f{i:03d}", kind, x.text, value, x))
        more += [(k, v, x) for k, v in values[1:]]
    seen = {(r["kind"], r["value"]) for r in out}
    for kind, value, x in more:
        if (kind, value) not in seen:
            seen.add((kind, value))
            out.append(_fact(f"f{len(out) + 1:03d}", kind, value, value, x))
    return out


def _fact(fid: str, kind: str, text: str, value: str, x: Item) -> dict:
    return {"id": fid, "kind": kind, "text": text, "value": value, "sources": [{"kind": "prep", "ref": f"prep:L{x.line}", "quote": x.text}]}


def term_records(note: Note) -> list[dict]:
    return [{"id": f"g{i:03d}", "term": t.term, "line": t.text, "sources": [{"kind": "prep", "ref": f"prep:L{t.line}", "quote": f"{t.term}: {t.text}"}]}
            for i, t in enumerate(note.terms, start=1)]


# ------------------------------------------------------------------------------------------------------------ session names

_NO_SERIES = re.compile(r"^(?:adhoc|conv|sim)-|^\d{8}-\d{6}-[0-9a-f]{8}(?:-\d+)?$")
_NAME_DATE = re.compile(r"(?:^|-)(?:\d{4}-\d{2}(?:-\d{2})?|\d{8}|\d{1,2}(?:jan|feb|mar|apr|may|jun|jul|aug|sept?|oct|nov|dec))(?=-|$)")
_NAME_SUFFIX = re.compile(r"-(?:v\d+|\d{1,2}|clean|cards)$")


def series_name(session: str) -> str:
    """The name that the sessions of a recurring meeting share: the folder name without its date and without endings such as `-v2`,
    `-2`, `-clean` and `-cards`. "" when the name says nothing (a quick call, a time stamp). The app has the same rule."""
    s = session.strip().casefold()
    if _NO_SERIES.search(s):
        return ""
    s = _NAME_DATE.sub("", s)
    while (t := _NAME_SUFFIX.sub("", s)) != s:
        s = t
    return s.strip("-")


_ASCII = str.maketrans("ıİğĞşŞçÇöÖüÜàèéìòùÀÈÉÌÒÙ", "iIgGsScCoOuUaeeiouAEEIOU")


def session_name(note: Note, today: str) -> str:
    """A readable folder name: the start of the title and the date of the meeting (the first full date in the title or the header,
    else `today`, YYYY-MM-DD)."""
    head = re.split(r"[,:;(|]|\s[-–—]\s", note.title)[0]
    slug = re.sub(r"[^a-z0-9]+", "-", head.translate(_ASCII).casefold()).strip("-")
    if len(slug) > MAX_ID_CHARS:
        slug = slug[:MAX_ID_CHARS].rsplit("-", 1)[0]
    day = today
    for text in (note.title, *(x.text for x in note.meeting)):
        if iso := _ISO_DATE.search(text):
            day = iso.group()
            break
        if m := next((m for m in DATE.finditer(text) if m.group(3)), None):
            day = f"{m.group(3)}-{MONTHS[m.group(2).casefold()]:02d}-{int(m.group(1)):02d}"
            break
    return f"{slug or 'session'}-{day}"
