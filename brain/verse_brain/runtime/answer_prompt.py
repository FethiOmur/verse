"""The answer prompt of the single-writer route: one model call per remote turn that first decides whether the owner is being
asked anything, then writes one short card. This module is text, layout and parsing only; it opens no connection. The live route
(runtime/answer_route.py) and the replay (eval/run_answers.py) both build their requests with `answer_request`, so what was measured is
what a call sends.

What the model writes, line by line:

    SKIP                      nothing is shown
    MAYBE: <what they want>   interviews only: a quiet hint, no card
    ASK: <the request>        the card's header, then either
      SAY: <the answer>         followed by up to two "- " points (three for "tell me about ...") and an optional
      ADD: <what is missing>    cue for a detail only the owner knows, or
      NOFACT                    a personal fact that no source holds (never without the ASK line: there would be no header to show)

The system text depends on the call type alone, so it stays one byte string for the whole call. What changes per turn (language, file
excerpts, the card on screen, the words to answer) is in the uncached tail. The layout of pack and transcript is prompt.py's.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field

from ..owner import OWNER
from .prompt import BP2_EVERY, EPHEMERAL, LANG_NAME, Turn, build_messages

CALL_TYPES = ("interview", "work", "private")

# Card limits, in words. The prompt states them and `size_problems` measures them.
ASK_WORDS = 10
MAYBE_WORDS = 6
SAY_WORDS = 18
POINT_WORDS = 14
ADD_WORDS = 5
MAX_POINTS = 2
MAX_POINTS_WIDE = 3          # "tell me about ...", "walk me through ..."

# Claude Opus 5.6 and Sonnet 5.6 have no setting that turns thinking off. This is the documented text for a route that cannot
# afford it; it works only as the last thing in the system prompt.
# Without its sentences about arithmetic and looking things up, and with REPLY_AT_ONCE under every question, the share of requests that
# think all the same fell from 22 % to between 3 and 15 %; those are the late cards.
ZERO_THINKING = ("Use zero thinking. Go on instinct and reply immediately. Even one line of thinking is too slow. The first line is the "
                 "decision: write it at once, and write the rest straight after it.")
REPLY_AT_ONCE = "(Reply at once, without thinking.)"

_MAYBE_RULE = ("MAYBE: <what they may want, at most {MAYBE_WORDS} words> - probably no question, but he could be expected to say "
               "something. Write nothing after it.\n")
_UNSURE_ASK = "If they probably want something from him, write ASK."
_UNSURE_SKIP = "If unsure, write SKIP."

SYSTEM = """You sit next to {Owner} on a live call and write what he says next. He reads your card while he is talking, in his second \
language, so it must be short, true and easy to say.

WHO IS WHO
[{owner}] lines are his. [Other side] lines are everyone else. [Room] lines come from one microphone that hears both. "I", "we", \
"our" in an [Other side] line are theirs, never his: their company, their plans, their languages, their trips. Write only as {owner}.

FIRST LINE: is he being asked?
SKIP - they are explaining, telling, thinking aloud, answering him, thanking, praising or reacting; the question is for somebody \
else; it is not finished; or they are still asking exactly what the card on his screen answers. Write nothing after it.
{MAYBE_RULE}\
ASK: <what they want from him, at most {ASK_WORDS} words, with "it", "that", "there" replaced by what they mean>
Read his own last lines first: "what do you mean" is about what he just said. A question can come without a question mark or in \
statement order ("so you also worked with ..."). A question asked earlier in the same turn still counts unless they took it back. \
{UNSURE_RULE}
"Why", "how", "can you say more" about his answer is a new question: ASK. Give one new reason, fact or example. Do not repeat the \
card, and stay consistent with what he really said. No new fact in the material: explain the same point in simpler words.

THEN
SAY: <the answer itself, at most {SAY_WORDS} words>
- <a fact or example that supports it, at most {POINT_WORDS} words>
At most two "- " lines, three when they ask him to tell about something or walk them through it; none when the SAY line is enough.
If a prepared answer fits this question, use its content and its position, shortened to this size.
ADD: <at most {ADD_WORDS} words> - only when your answer is right but one number, date or name is missing that only he knows.
NOFACT - instead of SAY, when the answer is a personal fact that is not in the material or the transcript. Never guess yes or no.
If two meanings are equally likely, SAY one short question back: "Do you mean X or Y?"

TRUE
The material is the MEETING PACK, ABOUT {OWNER} and FROM {OWNER}'S FILES, as far as they are given. Every fact about him comes from \
the material or from his own words in this call. End such a line with its source in square brackets: [f010], [me:m201], [said]. \
Never contradict what he said in this call. Numbers and names exactly as in the source.

ONLY WHAT WAS ASKED
Pay, other interviews, contract, notice period, relocation, family: only when they ask for exactly that, and only that part. Asked \
for his expectation, give the expectation, not his current pay.

EASY TO SAY
Short spoken sentences, one idea each, common words. In English: B1-B2, contractions. Start with the answer: yes, no, the number, \
the name. Answer this question, not a nearby one, and mention his projects only when they answer it. Write every line in the \
language named in the last message."""


def system_text(call_type: str, *, ask_words: int = ASK_WORDS, template: str = SYSTEM) -> str:
    """The system prompt of a call. Only an interview knows MAYBE and answers when unsure; work and private calls skip."""
    if call_type not in CALL_TYPES:
        raise ValueError(f"unknown call type: {call_type}")
    interview = call_type == "interview"
    text = (template.replace("{MAYBE_RULE}", _MAYBE_RULE if interview else "")
            .replace("{UNSURE_RULE}", _UNSURE_ASK if interview else _UNSURE_SKIP))
    for name, n in (("ASK_WORDS", ask_words), ("MAYBE_WORDS", MAYBE_WORDS), ("SAY_WORDS", SAY_WORDS), ("POINT_WORDS", POINT_WORDS),
                    ("ADD_WORDS", ADD_WORDS)):
        text = text.replace("{" + name + "}", str(n))
    return OWNER.fill(text)


def system_blocks(call_type: str, *, about: str | None = None, zero_thinking: bool = True, ask_words: int = ASK_WORDS,
                  template: str = SYSTEM) -> list[dict]:
    """The frozen system array: the prompt, the owner's profile when there is one, and the zero-thinking text, always last."""
    texts = [system_text(call_type, ask_words=ask_words, template=template)]
    if about and about.strip():
        texts.append(about)
    if zero_thinking:
        texts[-1] = texts[-1].rstrip() + "\n\n" + ZERO_THINKING
    blocks: list[dict] = [{"type": "text", "text": t} for t in texts]
    blocks[-1]["cache_control"] = dict(EPHEMERAL)
    return blocks


_OLD_LABEL = re.compile(r"^SAY:", re.MULTILINE)


def answer_pack(pack: str) -> str:
    """A pack as this prompt reads it. Packs written for the earlier prompt label a prepared answer `SAY:`, which is this prompt's
    output format, so a stored answer would look like an example of a finished card."""
    return _OLD_LABEL.sub("A:", pack)


def window_start(n_turns: int, window: int | None) -> int:
    """Index of the first transcript turn that is sent. Without a window everything is. With one the start moves in steps of half a
    window, so between two steps the requests still share their cached prefix."""
    if not window or n_turns <= window:
        return 0
    step = max(BP2_EVERY, window // 2 // BP2_EVERY * BP2_EVERY)
    return min(n_turns, -(-(n_turns - window) // step) * step)


def _flat(text: str) -> str:
    return " ".join(text.split())


MIN_WORDS = 3                # a turn with fewer words needs a question cue


def skip_reason(text: str, *, ack: bool, cue: bool) -> str | None:
    """Why a turn of the other side causes no request at all: an acknowledgement ("ack"), or too short to ask anything ("short"). Fragments
    pass, because real questions arrive as fragments."""
    if ack:
        return "ack"
    return "short" if len(re.findall(r"[\w']+", text)) < MIN_WORDS and not cue else None


KEY_PRESSED = "HE PRESSED THE KEY FOR AN ANSWER: he is being asked. Start with ASK, never with SKIP or MAYBE."
ANOTHER_ANSWER = "HE WANTS ANOTHER ANSWER THAN THIS ONE, do not repeat it:"


def answer_tail(pieces: list[str], lang: str, call_type: str, *, files: str = "", on_screen: list[str] | None = None,
                last_used: list[str] | None = None, key: bool = False, avoid: str = "", zero_thinking: bool = True) -> str:
    """The uncached end of a request. `pieces`: the utterance so far as speech recognition closed it, oldest first; `on_screen` and
    `last_used`: cards as lines (`Card.lines`); `files`: prompt.files_block; `key`: he asked for this answer himself; `avoid`: the SAY line
    of the card it replaces."""
    out = [f"Language: {LANG_NAME.get(lang, lang)}", f"Call: {call_type}"]
    if files:
        out.append(files)
    if on_screen:
        out += ["THE CARD ON HIS SCREEN:", *on_screen]
    if last_used:
        out += ["THE LAST CARD HE USED:", *last_used]
    if key:
        out.append(KEY_PRESSED)
    if avoid:
        out += [ANOTHER_ANSWER, f"SAY: {avoid}"]
    out.append("LATEST FROM THE OTHER SIDE:")
    if len(pieces) > 1:
        out += [_flat(" ".join(pieces[:-1])), f"NEWEST PIECE OF THE SAME TURN: {_flat(pieces[-1])}"]
    else:
        out.append(_flat(pieces[0]))
    if zero_thinking:
        out.append(REPLY_AT_ONCE)
    return "\n".join(out)


def build_request(params: dict, call_type: str, pack: str, turns: list[Turn], tail: str, *, about: str | None = None,
                  zero_thinking: bool = True, ask_words: int = ASK_WORDS, window: int | None = None, template: str = SYSTEM) -> dict:
    """A complete Messages request. `params` is the model's settings tuple, `turns` everything finalized before this turn."""
    req = dict(params)
    req["system"] = system_blocks(call_type, about=about, zero_thinking=zero_thinking, ask_words=ask_words, template=template)
    req["messages"] = build_messages(answer_pack(pack), turns[window_start(len(turns), window):], tail)
    return req


def answer_request(params: dict, call_type: str, pack: str, turns: list[Turn], pieces: list[str], lang: str, *, about: str | None = None,
                   files: str = "", on_screen: list[str] | None = None, last_used: list[str] | None = None, key: bool = False,
                   avoid: str = "", zero_thinking: bool = True, ask_words: int = ASK_WORDS, window: int | None = None,
                   template: str = SYSTEM) -> dict:
    """The request that answers one turn, live and in a replay. `turns` holds everything finalized before the newest piece, the earlier pieces
    of the same utterance too."""
    tail = answer_tail(pieces, lang, call_type, files=files, on_screen=on_screen, last_used=last_used, key=key, avoid=avoid,
                       zero_thinking=zero_thinking)
    return build_request(params, call_type, pack, turns, tail, about=about, zero_thinking=zero_thinking, ask_words=ask_words, window=window,
                         template=template)


# ------------------------------------------------------------------------------------------------ reading the answer
_REF = r"(?:said|(?:me|lib|prep):[^\s\],;]+|[a-z]\d{2,4})"
_REFS = re.compile(rf"\s*\[({_REF}(?:\s*[,;]\s*{_REF}|\s+{_REF})*)\]", re.IGNORECASE)
_LABEL = re.compile(r"^(ASK|MAYBE|SAY|ADD)\s*:\s*(.*)$")
_BARE = re.compile(r"^(SKIP|NOFACT)\b")


def split_refs(line: str) -> tuple[str, list[str]]:
    """The line as he reads it, and the source ids that stood in square brackets."""
    refs = [r for m in _REFS.finditer(line) for r in re.split(r"[\s,;]+", m.group(1)) if r]
    return _flat(_REFS.sub("", line)), refs


def words(text: str) -> int:
    return len(text.split())


@dataclass
class Card:
    verdict: str | None = None           # skip | maybe | ask; None until the first line is complete, or when it is malformed
    ask: str = ""                        # the header (ASK) or the hint (MAYBE); empty when the model went straight to SAY
    say: str = ""
    points: list[str] = field(default_factory=list)
    add: str = ""
    nofact: bool = False
    refs: list[list[str]] = field(default_factory=list)      # sources of the SAY line, then of each point
    malformed: bool = False              # the first line is none of the allowed ones
    dropped: list[str] = field(default_factory=list)         # lines that have no place on the card

    @property
    def settled(self) -> bool:
        """There is something to read, or it is certain that there will be nothing: a newer piece no longer cancels the call."""
        return bool(self.say) or self.nofact or self.malformed or self.verdict in ("skip", "maybe")

    def lines(self) -> list[str]:
        """The card as the next request quotes it."""
        out = [f"ASK: {self.ask}"] if self.ask else []
        return out + [f"SAY: {self.say}"] + [f"- {p}" for p in self.points] if self.say else out


class AnswerReader:
    """Reads streamed text into a `Card`, one complete line at a time. `finished` is True once nothing further can count (after SKIP,
    MAYBE or a malformed first line), so the caller may close the stream."""

    def __init__(self, call_type: str) -> None:
        self.card = Card()
        self.finished = False
        self._interview = call_type == "interview"
        self._buf = ""

    def feed(self, text: str) -> list[str]:
        """The kinds of the lines this text completed: skip, maybe, ask, say, point, add, nofact, malformed, dropped."""
        self._buf += text
        *whole, self._buf = self._buf.split("\n")
        return self._take(whole)

    def close(self) -> list[str]:
        last, self._buf = self._buf, ""
        return self._take([last])

    def _take(self, lines: list[str]) -> list[str]:
        out = []
        for ln in lines:
            ln = ln.replace("**", "").strip()
            if ln and not self.finished:
                out.append(self._line(ln))
        return out

    def _line(self, ln: str) -> str:
        c = self.card
        label, bare = _LABEL.match(ln), _BARE.match(ln)
        kind = label.group(1).lower() if label else bare.group(1).lower() if bare else "point" if ln.startswith("- ") else ""
        body = label.group(2) if label else ln[2:] if kind == "point" else ""
        text, refs = split_refs(body)
        if c.verdict is None:
            if kind == "skip" or (kind == "maybe" and not self._interview):
                c.verdict, self.finished = "skip", True
                return "skip"
            if kind == "maybe" and text:
                c.verdict, c.ask, self.finished = "maybe", text, True
                return "maybe"
            if kind == "ask" and text:
                c.verdict, c.ask = "ask", text
                return "ask"
            if kind != "say" or not text:
                c.malformed = self.finished = True
                c.dropped.append(ln)
                return "malformed"
            c.verdict = "ask"            # an answer without the decision line is shown without a header
        if kind == "say" and text and not c.say and not c.nofact:
            c.say = text
            c.refs.append(refs)
        elif kind == "point" and text and c.say and len(c.points) < MAX_POINTS_WIDE:
            c.points.append(text)
            c.refs.append(refs)
        elif kind == "add" and text and c.say and not c.add:
            c.add = text
        elif kind == "nofact" and not c.say:
            c.nofact = True
        else:
            c.dropped.append(ln)
            return "dropped"
        return kind


def size_problems(card: Card, ask_words: int = ASK_WORDS) -> list[str]:
    """Which word limits of the prompt the card breaks."""
    out = []
    if card.verdict == "ask" and words(card.ask) > ask_words:
        out.append("ask_long")
    if card.verdict == "maybe" and words(card.ask) > MAYBE_WORDS:
        out.append("maybe_long")
    if words(card.say) > SAY_WORDS:
        out.append("say_long")
    if any(words(p) > POINT_WORDS for p in card.points):
        out.append("point_long")
    if words(card.add) > ADD_WORDS:
        out.append("add_long")
    return out
