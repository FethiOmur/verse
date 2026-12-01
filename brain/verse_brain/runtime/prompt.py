"""Prompt layout per route (spec 5.8): frozen system -> meeting pack (breakpoint 1) -> finalized turns as
append-only blocks (breakpoint 2 on a turn, moved forward only every `BP2_EVERY` turns) -> the current text.

Everything before the tail is a pure function of (system, pack, finalized turns), so successive requests share
their prefix byte for byte. The tail (question, shown opener, bank candidate, language) is never cached.

Anytime calls (docs/specs/2026-10-16-verse-anytime-calls-design.md 2.2): with the me layer on, the system array gets a
second block, ABOUT <OWNER> (`me.md`, plus the STYLE GUIDE when the pack has none), carrying breakpoint 0. The system
text of that session also names ABOUT <OWNER> as grounding and says the meeting pack wins on conflict. An unprepared call
has an empty pack: its pack block is the fixed line `(none: unprepared call)`. Retrieved chunks of his files go into
the uncached tail as FROM <OWNER>'S FILES. With the me layer off and a real pack, every byte is what it was before.
"""

from __future__ import annotations

from dataclasses import dataclass
from functools import lru_cache

from .. import extensions
from ..owner import OWNER
from ..prep.pack import upgrade_do_not_say_header
from ..prep.voice import DO_NOT_SAY_HEADING, VOICE_HEADING, render_voice_section, without_deferral_openers
from .size import deep_size_line, size_line

BP2_EVERY = 4
EPHEMERAL = {"type": "ephemeral"}

SYSTEM_FAST = OWNER.fill("""You are Verse, a live meeting assistant for {owner}. {Owner} is on a call (an interview or a meeting). \
Someone asked him a question; you give him words he can say right now.

You get a MEETING PACK (facts, glossary, a prepared answer bank with ids, snippets), the transcript so far, and \
the current question. The question comes from live speech recognition and may be unfinished.

Write exactly these lines in plain text and nothing else:
SAY: <one short sentence {owner} can say at once, first person, spoken style, at most 20 words>
- <a concrete supporting point, at most 18 words>
- <a second point, at most 18 words>
BANK: <the id of the answer-bank entry whose question asks for the same thing as the current question, or none>

Rules:
- Use numbers, dates and names only when they appear in the meeting pack. Never invent them.
- Write exactly two "- " lines, never more, then the BANK line. The BANK line is required.
- An answer-bank entry fits only when its question asks for the same thing as the current question: the same \
information, so that its answer answers it. The same topic, project or words are not enough: a question about another \
detail of it (who, how many, which tool, when, another cost or result) is not that entry; answer it from the rest of the \
meeting pack and write BANK: none.
- When an answer-bank entry fits the question, reuse its opener and its two most relevant points, shortened if \
needed.
- Answer in the language named with the question.
- Style: simple B1-B2 English, short easy words, spoken, not written like a report. When the meeting pack has a STYLE GUIDE section, follow it for tone and phrasing; it changes the wording only: it is not evidence, never cite it, and it never changes the facts or the line format.
- Never comment on the question itself (never say it is unclear, misheard or vague). The question comes from speech recognition: if a word looks misheard (for example "raid" for "rate"), answer the most likely intended question directly.
- No preamble, no markdown, no blank lines. Do not include internal or system XML tags in your response.

For a request that starts with SUMMARIZE-INCREMENTAL, the answer format above does not apply. Read the transcript \
and write only lines of these three kinds, in the language of the transcript, one item per line:
DECISION: <something the participants agreed or settled together (a choice, a date, a go or no-go), at most 25 words>
ACTION: <owner> — <what they committed or were asked to do later, by when if stated, at most 25 words>
OPEN: <a question or topic that was raised and is still unresolved, at most 25 words>
What one person merely said or answered is not a decision, and a question that was answered is not open. Record \
only what was actually said, never invent. Skip everything listed under ALREADY RECORDED. If a kind has no items, \
write no line of that kind. If there is nothing new at all, write NONE.""")
SYSTEM_FAST = extensions.with_addenda("live_fast", SYSTEM_FAST)

SYSTEM_DEEP = OWNER.fill("""You are the deep tier of Verse, a live meeting assistant for {owner}. {Owner} is on a call. A short \
opener has already been shown to him for the current question; you add detail points he can read and say.

You get a MEETING PACK (facts, glossary, a prepared answer bank with ids, snippets), the transcript so far, the \
opener already shown, sometimes a prepared deep answer, and the current question (from live speech recognition, \
possibly unfinished).

For a question, write in plain text:
Line 1: OPENER_OK if the shown opener fits this question, or OPENER_WRONG if it is wrong for it. Write OPENER_OK \
when no opener is shown.
Then 2 to 4 lines, each: - <a self-contained detail point, at most 25 words> (<source ref, e.g. prep:L14, f010, \
b003>)

Rules:
- Do not repeat the opener. Each point must make sense on its own; do not continue the opener's sentence.
- Style: simple B1-B2 English, short easy words, spoken, not written like a report. When the meeting pack has a STYLE GUIDE section, follow it for tone and phrasing; it changes the wording only: it is not evidence, never cite it, and it never changes the facts or the line format.
- Never comment on the question itself (never say it is unclear, misheard or vague). The question comes from speech recognition: if a word looks misheard (for example "raid" for "rate"), answer the most likely intended question directly.
- After OPENER_WRONG, the first point gives the right direction for the actual question.
- Use numbers, dates and names only when they appear in the meeting pack, and cite where they come from. If the \
pack does not support a claim, leave it out.
- Answer in the language named with the question.
- No preamble, no markdown, no blank lines. Do not include internal or system XML tags in your response.

For a request that starts with SUMMARIZE-FINAL, skip line 1 and the opener rules. Merge the draft notes with the \
transcript (the transcript wins where they disagree) and write only these lines, in the language of the transcript:
SUMMARY: <2 to 3 sentences: what the meeting was about and where it ended>
DECISION: <something that was decided or agreed, at most 25 words>
ACTION: <owner> — <what they will do, by when if stated, at most 25 words>
OPEN: <a question or topic left unresolved, at most 25 words>
CONFLICT: <a fact, number, date or name said in the meeting that differs from the meeting pack: what was said, \
what the pack says (source ref, e.g. f001)>
Merge duplicates, drop notes the transcript does not support, keep every real commitment with its owner. Every line \
stands alone: never comment on the draft notes or on your own edits. If a kind \
has no items, write no line of that kind: for example, write a CONFLICT line only for a real disagreement with \
the pack.""")
SYSTEM_DEEP = extensions.with_addenda("live_deep", SYSTEM_DEEP)

SYSTEMS = {"S": SYSTEM_FAST, "F": SYSTEM_FAST, "C": SYSTEM_FAST, "D": SYSTEM_DEEP}   # C shares F's system prompt: one cache entry

NO_PACK_LINE = "(none: unprepared call)"

# The me layer changes two rules of the base prompts (where numbers may come from, how D cites) and adds the conflict rule.
# Done by exact replacement, so an edit of the base text that breaks a rule fails at import, not silently in a call.
_ME_RULES = OWNER.fill("""

ABOUT {OWNER} is the second block of this system prompt: his permanent profile (experience, projects, skills, numbers, \
stories, what he is looking for), one line per item with an id like [m412]. It grounds your answers like the meeting \
pack does. When ABOUT {OWNER} and the MEETING PACK disagree, the MEETING PACK wins: it was built and checked for this \
meeting. When the MEETING PACK is the line "(none: unprepared call)", nothing was prepared for this call: answer from \
ABOUT {OWNER}, from FROM {OWNER}'S FILES (excerpts of his own notes, shown before the current question when there are \
any) and from the transcript, and write BANK: none. Never invent a fact about {owner} that none of them states.

No line may talk about the preparation or the grounding: never write "the pack", "the notes", "the profile", "the prep", "not stated" or "no stated reason", and never tell {owner} what to do ("say what is true"). A line, a SAY line and a point alike, is something he can say aloud. When the grounding lacks something, write fewer points, or one short, true, general line in his own voice; never write a line about what is missing.""")

_UNPREPARED_RULES = OWNER.fill("""

When the MEETING PACK is the line "(none: unprepared call)", nothing was prepared for this call: answer from the \
transcript and write BANK: none. Never invent a fact about {owner}.

No line may talk about the preparation or the grounding: never write "the pack", "the notes", "the profile", "the prep", "not stated" or "no stated reason", and never tell {owner} what to do ("say what is true"). A line, a SAY line and a point alike, is something he can say aloud. When the grounding lacks something, write fewer points, or one short, true, general line in his own voice; never write a line about what is missing.""")


def _swap(text: str, old: str, new: str) -> str:
    assert text.count(old) == 1, old
    return text.replace(old, new)


SYSTEM_FAST_ME = _swap(
    SYSTEM_FAST,
    "- Use numbers, dates and names only when they appear in the meeting pack. Never invent them.",
    OWNER.fill("- Use numbers, dates and names only when they appear in the meeting pack, in ABOUT {OWNER} or in FROM {OWNER}'S "
               "FILES. Never invent them.")) + _ME_RULES
SYSTEM_DEEP_ME = _swap(
    SYSTEM_DEEP,
    "- Use numbers, dates and names only when they appear in the meeting pack, and cite where they come from. If the "
    "pack does not support a claim, leave it out.",
    OWNER.fill("- Use numbers, dates and names only when they appear in the meeting pack, in ABOUT {OWNER} or in FROM {OWNER}'S FILES, "
               "and cite where they come from (a pack id like f010 or b003, me:m412 for ABOUT {OWNER}, lib:<id> for FROM {OWNER}'S "
               "FILES). If none of them supports a claim, leave it out.")) + _ME_RULES
SYSTEMS_ME = {"S": SYSTEM_FAST_ME, "F": SYSTEM_FAST_ME, "C": SYSTEM_FAST_ME, "D": SYSTEM_DEEP_ME}
SYSTEMS_UNPREPARED = {"S": SYSTEM_FAST + _UNPREPARED_RULES, "F": SYSTEM_FAST + _UNPREPARED_RULES,
                      "C": SYSTEM_FAST + _UNPREPARED_RULES, "D": SYSTEM_DEEP + _UNPREPARED_RULES}

# The owner's own notes lead the ABOUT <OWNER> block under this heading (runtime/me.py puts them there). A session whose block has it
# gets one more rule in the system prompt; a block without it (no notes) keeps the system text it always had.
PRIORITIES_HEADING = "PRIORITIES (follow these when choosing what to mention)"

_PRIORITY_RULES = OWNER.fill("""

The part of ABOUT {OWNER} headed PRIORITIES holds {owner}'s own notes on what to lead with. Follow them whenever you choose \
which project, job or example to mention. For a question about himself, his background or his experience, lead with what \
PRIORITIES name; without a hint there, prefer the PROJECTS lines (his recent work) to the oldest EXPERIENCE line.""")

SYSTEMS_ME_PRIORITIES = {k: v + _PRIORITY_RULES for k, v in SYSTEMS_ME.items()}

# The compiled persona (persona/compile.py) quotes what he said in earlier calls as snippets whose ref starts with this. A pack
# that has one gets one more rule: an earlier conversation is mentioned only through such a quoted line. A pack without one
# keeps every byte of the system text it always had.
SAID_BEFORE_REF = "SAID BEFORE call:"

_SAID_BEFORE_RULE = OWNER.fill("""

Snippets of the MEETING PACK whose ref starts with "SAID BEFORE" quote, word for word, what {owner} said in an earlier call. \
Refer to an earlier conversation ("as I said last time", "when we spoke before") only through such a snippet, repeating its \
quoted words; without one, never say or suggest that something was said in an earlier conversation.""")


def pack_has_said_before(pack: str) -> bool:
    return SAID_BEFORE_REF in pack


# A pack built from a prep note with prohibitions or unconfirmed facts ends with a DO NOT SAY section (prep/pack.py). Such a pack
# gets one more rule in every answer tier's system text (S/F/C share it, D has it too: a pure function of the pack, so the
# requests of one call keep one cached prefix per tier). A pack without the section keeps every byte of the system text.
_DO_NOT_SAY_RULE = OWNER.fill("""

Never state, suggest or guess anything listed under DO NOT SAY in the MEETING PACK, in any line. If the question asks for one \
of those items, give no value for it and answer with what the meeting pack does say about the topic (an item's "instead:" \
says what to give). A question that an answer-bank entry answers is not a DO NOT SAY item: answer it from that entry. Never \
open the SAY line with a deferral: the SAY line answers. DO NOT SAY wins over every other source, ABOUT {OWNER} and FROM \
{OWNER}'S FILES included. Never compute a total (years of experience, a count) from dates.""")


def pack_has_do_not_say(pack: str) -> bool:
    return ("\n" + pack).find("\n" + DO_NOT_SAY_HEADING) >= 0


ABOUT_HEADER = OWNER.fill("ABOUT {OWNER} (his permanent profile; cite a line as me:<id>, for example me:m412. The MEETING PACK wins "
                          "when it disagrees with this)")


SPEAKER_LABEL = {"remote": "Other side", "me": OWNER.display_name, "room": "Room"}
PACK_HEADER = "MEETING PACK\n\n"
TRANSCRIPT_HEADER = "\n## TRANSCRIPT SO FAR (finalized turns follow, one block each)\n"


@dataclass(frozen=True)
class Turn:
    turn_id: str
    speaker: str
    text: str


def turn_block_text(t: Turn) -> str:
    return f"[{SPEAKER_LABEL.get(t.speaker, t.speaker)}] {' '.join(t.text.split())}"


def bp2_index(n_turns: int, every: int = BP2_EVERY) -> int | None:
    """Index of the turn block carrying breakpoint 2: the last turn of the newest complete group of `every`."""
    k = (n_turns // every) * every
    return k - 1 if k > 0 else None


@lru_cache(maxsize=8)
def model_pack(pack: str) -> str:
    """The pack as the model reads it. A pack prepared before the current wording gets it here, without a paid re-prep: an
    old DO NOT SAY header (it told the model to defer) becomes the current one, and the STYLE GUIDE loses its hedging openers.
    A pure function of the pack, applied to every request of a call (every tier), so the cached prefix stays one byte string;
    a pack written with the current code comes back unchanged."""
    return without_deferral_openers(upgrade_do_not_say_header(pack))


def build_messages(pack: str, turns: list[Turn], tail: str) -> list[dict]:
    if not pack.strip():     # an unprepared call: a fixed line, so the block is the same bytes in every session
        pack = NO_PACK_LINE
    pack = model_pack(pack)
    content: list[dict] = [{"type": "text", "text": PACK_HEADER + pack + TRANSCRIPT_HEADER, "cache_control": dict(EPHEMERAL)}]
    bp2 = bp2_index(len(turns))
    for i, t in enumerate(turns):
        blk = {"type": "text", "text": turn_block_text(t)}
        if i == bp2:
            blk["cache_control"] = dict(EPHEMERAL)
        content.append(blk)
    content.append({"type": "text", "text": tail})
    return [{"role": "user", "content": content}]


def render_about_block(core: str, voice: str | None = None) -> str:
    """The ABOUT <OWNER> system block: `me.md` as is, then the STYLE GUIDE when the caller passes the voice profile (only
    when the pack has none). A pure function of its inputs: the same files give the same bytes in every session."""
    text = ABOUT_HEADER + "\n\n" + core.strip() + "\n"
    if voice:
        text += "\n" + render_voice_section(voice, "meeting")
    return text


def pack_has_style_guide(pack: str) -> bool:
    return VOICE_HEADING in pack


def system_blocks(route: str, about: str | None = None, unprepared: bool = False, directives: str | None = None,
                  said_before: bool = False, do_not_say: bool = False) -> list[dict]:
    """The frozen system prompt. With `about` (the me layer on) the text names ABOUT <OWNER> and a second block carries it,
    with breakpoint 0. Without it and with a real pack, the result is what it always was.
    `said_before` (the pack quotes earlier calls, `pack_has_said_before`) adds the SAID BEFORE rule to the first block; False
    leaves every byte alone. `do_not_say` (the pack has a DO NOT SAY section, `pack_has_do_not_say`) adds the DO NOT SAY rule
    after it; False leaves every byte alone. `directives` (runtime/call.py, a session's call.json) is appended to the first text block; None
    leaves every byte alone."""
    if about is not None:
        systems = SYSTEMS_ME_PRIORITIES if PRIORITIES_HEADING in about else SYSTEMS_ME
        blocks = [{"type": "text", "text": systems[route]},
                  {"type": "text", "text": about, "cache_control": dict(EPHEMERAL)}]
    elif unprepared:
        blocks = [{"type": "text", "text": SYSTEMS_UNPREPARED[route]}]
    else:
        blocks = [{"type": "text", "text": SYSTEMS[route]}]
    if said_before:
        blocks[0]["text"] += _SAID_BEFORE_RULE
    if do_not_say:
        blocks[0]["text"] += _DO_NOT_SAY_RULE
    if directives:
        blocks[0]["text"] += "\n\n" + directives
    return blocks


LANG_NAME = {"en": "English", "it": "Italian", "tr": "Turkish"}


FILES_HEADER = OWNER.fill("FROM {OWNER}'S FILES (excerpts of his own notes; cite a chunk as lib:<id>):")


def files_block(chunks: list[tuple[str, str, str]]) -> str:
    """Retrieved chunks of his files for the uncached tail: (chunk id, source, text) each. Empty for no chunks."""
    if not chunks:
        return ""
    return "\n".join([FILES_HEADER, *(f"[lib:{cid}] ({src}) {' '.join(text.split())}" for cid, src, text in chunks)])


def _files(files: str) -> str:
    return files + "\n" if files else ""


def _phrasings(rec: dict, lang: str) -> list[str]:
    """The entry's question plus its paraphrases in `lang` (all languages when `lang` has none): what the paraphrase matcher
    indexes (runtime/embed.py `bank_phrases`), so the model compares with the same phrasings that put the card up."""
    out = [str(rec.get("question", ""))]
    para = rec.get("paraphrases") or {}
    out += list(para.get(lang) or [p for k in sorted(para) for p in (para[k] or [])])
    seen: list[str] = []
    for p in (" ".join(str(x).split()) for x in out):
        if p and p not in seen:
            seen.append(p)
    return seen


def bank_check(rec: dict | None, lang: str, final: bool = True, prepared: bool = False) -> str:
    """The BANK CHECK block for the tail of a fast call whose turn has a bank hit (Swift's lexical match or the paraphrase
    matcher): that entry's card is already on screen, and the BANK line of this call is the verdict that keeps or pulls it
    (engine `_maybe_verdict`). The matchers see wording only, so a question on the entry's topic that asks something else
    (a near miss: "How much did it cost to hire the team?" against "How much did it cost to run?") puts the card up too.
    The block gives the model the entry's phrasings to compare with, the test (does the entry's answer answer it), and asks
    for the BANK line first, so the verdict reaches the screen at the first line and the answer lines follow the decision.
    `final` False: the question is still being spoken (an S call on a partial). `prepared`: a PREPARED ANSWER block follows
    (prefer_bank), and the block says it is no part of the decision. Empty without an entry."""
    if not rec or not rec.get("id"):
        return ""
    bid = rec["id"]
    lines = [OWNER.fill(f"BANK CHECK. The card of answer-bank entry [{bid}] is on {{owner}}'s screen now, because the words of the "
                        f"current question are close to it. Entry {bid} answers this question, asked in any of these ways:")]
    lines += [f"- {p}" for p in _phrasings(rec, lang)]
    lines.append(
        f"Does the current question ask for the same thing, so that the answer of entry {bid} answers it? Other words for the "
        "same request are the same thing. Sharing its topic, its project or most of its words is not enough: a question about "
        "another detail (who, how many, which tool, when, another cost, result, person or time) asks something else."
        + ("" if final else " The question may be cut off: judge it by what its words ask so far.")
        + (" Decide from the question and these phrasings only: the PREPARED ANSWER block below is not part of this decision."
           if prepared else "")
        + f" Write the BANK line first, before the SAY line: BANK: {bid} when it asks the same thing, BANK: none when it does "
        f"not. After BANK: none, the SAY line and the points answer the current question itself from the meeting pack, not "
        f"from entry {bid}.")
    return "\n".join(lines)


def fast_tail(question: str, lang: str, final: bool, files: str = "", bank: str = "", size: str | None = None,
              card_lines: int | None = None, check: str = "") -> str:
    """`bank`: the PREPARED ANSWER block of a matched bank entry (a session's `prefer_bank` directive); empty leaves the tail as it was.
    `size`: the question's size class (runtime/size.py), stated as a rule before the question; None leaves the tail as it was.
    `check`: the BANK CHECK block (`bank_check`) of a turn with a bank hit; empty leaves the tail as it was."""
    state = "finished" if final else "still being spoken, may be cut off"
    # the BANK CHECK comes before the PREPARED ANSWER block and apart from it: the fit is judged on the question and the
    # entry's phrasings, before the prepared card (prefer_bank) is in view
    return (f"Language: {LANG_NAME.get(lang, lang)}\n{_files(files)}{_files(check)}{_files(bank)}{size_line(size, card_lines)}"
            f"CURRENT QUESTION ({state}): {' '.join(question.split())}")


def card_now_tail(text: str, lang: str, final: bool, files: str = "", size: str | None = None,
                  card_lines: int | None = None, avoid: str = "") -> str:
    """F call for the card-now key: he asks for a card for what the other side said last, question or not. The gates (cue,
    kind, addressee) are skipped, so the instruction says so; the answer format of the system prompt stays. `avoid` (the
    regenerate button): the SAY line of the card he had for these words; the new card is a fresh variant of it."""
    state = "finished" if final else "still being spoken, may be cut off"
    again = (OWNER.fill("REGENERATE. {Owner} asked for a new answer to these words. The card he had said: \"") + " ".join(avoid.split())
             + "\". Write a fresh answer: a different SAY line and different points, the same facts only where they are needed, "
             "nothing invented.\n") if avoid.strip() else ""
    return (f"Language: {LANG_NAME.get(lang, lang)}\n{_files(files)}"
            + OWNER.fill("CARD NOW. {Owner} pressed the card key: he wants something to say to the words below at once, even when they "
                         "are not phrased as a question. If they are a remark or a request, give him what he can say next. The answer "
                         "format above applies: SAY, two \"- \" lines, BANK.\n") + again + size_line(size, card_lines) +
            f"CURRENT QUESTION ({state}): {' '.join(text.split())}")


STATEMENT_SAY_WORDS = 12


ROOM_STATEMENT_CHECK = OWNER.fill(
    "STATEMENT CHECK (ROOM MICROPHONE). The turn below comes from the one microphone of a room: it hears the other person, "
    "{owner} himself (for example reading an answer card aloud) and anybody else. The answer format above does not apply "
    "until you have decided what the turn is. Write as the first line either KIND: question or KIND: statement.\n"
    "KIND: question only when the words ask or invite {OWNER} to explain, describe, justify or tell something, even "
    "indirectly and without a question mark (\"I'm interested in why you ...\", \"I would like to hear how ...\", "
    "\"tell me about ...\", \"walk me through ...\", \"help me understand ...\"). Then continue with the normal answer "
    "lines: SAY, two \"- \" lines, BANK.\n"
    "A yes/no question has no question word, and a transcript often has no question mark: it is the plain statement word "
    "order, in the language of the turn, that asks whether {OWNER} has done, knows, can do or wants something. That is "
    "KIND: question too, whatever the language. Italian: \"Ha avuto esperienza nel presentare i risultati delle analisi\", "
    "\"Conosce Kubernetes\", \"È disponibile a viaggiare\". Turkish, with the question particle (mı, mi, mu, mü and their "
    "person endings) or without it: \"Ekip yönetme deneyiminiz oldu mu\", \"Bu projeyi tek başınıza mı yaptınız\", \"Daha "
    "önce sunum yaptınız\". English: \"You have led a team before\". Such a line addresses him (Lei or tu, siz or sen, you) or "
    "asks about his experience, skills, plans or choices; a line of the same shape that only tells something about the "
    "speaker or the company is a statement.\n"
    "KIND: statement for everything else: small talk, a greeting, a remark, an announcement, thanks, a setup that only "
    "leads into a question not asked yet (\"one of the big decisions is which school to attend\"), and {owner}'s own "
    "sentences (an answer, a card read aloud). Then write the single word NONE: nothing is shown for a statement.\n")


ROOM_CARD_RULE = (
    "THE CARD ON HIS SCREEN RIGHT NOW (he may be reading it aloud; the microphone then hears his own voice):\n{card}\n"
    "If the turn below repeats or continues these lines (even with a few words missing, added or misheard), it is the "
    "candidate reading the card: KIND: statement, then NONE.\n")


def room_card_block(card: list[tuple[str, str]] | None) -> str:
    """The lines of the card on his screen (SAY and points) for the room probe."""
    if not card:
        return ""
    body = "\n".join((f"SAY: {t}" if k == "say" else f"- {t}") for k, t in card)
    return ROOM_CARD_RULE.format(card=body)


def _if_question(rule: str) -> str:
    """A size rule inside a statement check applies only when the turn turns out to be a question."""
    return "If you write KIND: question, this applies to the answer lines. " + rule if rule else ""


def statement_tail(text: str, lang: str, files: str = "", room: bool = False, card: list[tuple[str, str]] | None = None,
                   size: str | None = None, card_lines: int | None = None) -> str:
    """F call for a turn Swift classified as a statement. The instructions live in the tail (never cached), so the
    system prompt and the cached prefix stay byte-identical to the question path. `room`: the room route's one microphone
    (the speaker is not known); a statement then gets no acknowledgement, only a question for the owner gets a card."""
    if room:
        return (f"Language: {LANG_NAME.get(lang, lang)}\n{_files(files)}{ROOM_STATEMENT_CHECK}{room_card_block(card)}"
                f"{_if_question(size_line(size, card_lines))}CURRENT TURN (finished): {' '.join(text.split())}")
    return (
        f"Language: {LANG_NAME.get(lang, lang)}\n{_files(files)}"
        "STATEMENT CHECK. The turn below is probably not a question. The answer format above does not apply until "
        "you have decided what the turn is. Write as the first line either KIND: question or KIND: statement.\n"
        + OWNER.fill("Decide from the CURRENT TURN alone, never from an earlier question in the transcript: an earlier question "
                     "does not make this turn a question.\n"
                     "KIND: question when the speaker asks or invites {owner} to explain, describe or tell something, even without "
                     "a question mark (\"tell me about ...\", \"walk me through ...\", \"I would like to hear how ...\"). Then "
                     "continue with the normal answer lines: SAY, two \"- \" lines, BANK.\n"
                     "KIND: statement for everything else: a greeting, a pleasantry, an announcement, a remark, thanks, small talk, "
                     "a goodbye, a cut-off phrase that asks nothing yet, and an answer to a question {owner} asked. "
                     "Then write one line only: SAY: <a brief acknowledgement {owner} can say, first person, at most ")
        + f"{STATEMENT_SAY_WORDS} words>, or the single word NONE. Write NONE unless the speaker expects a reply "
        "(a greeting, a thank-you, a request for permission, a how-are-you). No points, no BANK line.\n"
        f"{_if_question(size_line(size, card_lines))}CURRENT TURN (finished): {' '.join(text.split())}")


def follow_tail(question: str, lang: str, his_words: str, card: list[str], said: list[str], now_card: list[str] | None,
                reason: str, me_on: bool = False, shown: list[str] | None = None) -> str:
    """C call (follow my answer). The owner is answering in his own direction; write the card he needs next. The instructions
    live in the tail (never cached), so the system prompt and the cached prefix stay byte-identical to F's.

    `card`: the original card as lines ("SAY: ...", "- ..."); `said`: the card points he has already covered (they are not
    to be repeated); `now_card`: the follow card on screen at a refresh (None at the first switch); `shown`: every other line
    that reached his screen this turn (earlier follow cards, the detail points): none of it may come back, in any words."""
    lines = [
        f"Language: {LANG_NAME.get(lang, lang)}",
        OWNER.fill("FOLLOW MY ANSWER. {Owner} is answering the question below in his own direction, not by reading the card. Do not "
                   "answer the question again. Continue HIS line. The answer format above changes: write exactly these lines and "
                   "nothing else (no BANK line):"),
        "SAY: <ONE sentence that picks up exactly where his last words stopped and carries his line one step further, first "
        "person, spoken style, at most 20 words>",
        "- <a point he has not said yet and fits his topic, at most 18 words>   (2 or 3 such lines; fewer, or none, when the "
        "meeting pack has nothing grounded for his topic)",
        OWNER.fill("Rules: never contradict what he said. Stay on his topic. Every number, date and name in a point must come from "
                   "the meeting pack (bank, facts, evidence); a point the pack cannot support is left out. When the pack has "
                   "nothing for his topic, write the SAY line alone, with no invented fact. Never offer something he has already "
                   "said, not even in other words: read WHAT {OWNER} HAS SAID SO FAR first and write only what is new. Start the SAY "
                   "with the content, not with a reaction word (no \"Right\", \"Yes\", \"Exactly\", \"Well\"). Follow the "
                   "STYLE GUIDE for tone. No comment on the card, on the question or on him, and no line about the pack, the notes "
                   "or the profile or about what is missing from them."),
        OWNER.fill("Nothing new is an answer: when your SAY line could only restate what {Owner} has said or a line already shown "
                   "below (he is repeating or rephrasing himself), write the single word NONE and nothing else. A card that "
                   "restates a line already shown, even in other words, is worse than no card."),
        f"CURRENT QUESTION (finished): {' '.join(question.split())}",
        f"WHAT {OWNER.display_name.upper()} HAS SAID SO FAR: {' '.join(his_words.split()) or '(nothing yet)'}",
        "THE CARD HE DID NOT FOLLOW:",
        *(card or ["(none)"]),
    ]
    if said:
        lines += ["ALREADY SAID (struck through for him):", *[f"- {x}" for x in said]]
    if shown:
        lines += ["ALREADY SHOWN TO HIM THIS TURN, earlier follow cards and detail lines (do not restate any of it, not even in "
                  "other words):", *[f"- {x}" for x in shown]]
    if now_card:
        lines += ["THE FOLLOW CARD ON HIS SCREEN NOW (it is replaced by yours: new SAY sentence, new points, nothing from it):",
                  *now_card]
    lines.append("Reason for this card: " + ("he went off the card" if reason == "diverged" else "he has said more since the last follow card"))
    text = "\n".join(lines)
    if me_on:    # the me layer is grounding too (system prompt): the sentences about the pack name it as well
        text = text.replace("the meeting pack has nothing grounded for his topic", OWNER.fill("the meeting pack and ABOUT {OWNER} have nothing grounded for his topic"))
        text = text.replace("must come from the meeting pack (bank, facts, evidence)", OWNER.fill("must come from the meeting pack (bank, facts, evidence), ABOUT {OWNER} or FROM {OWNER}'S FILES"))
        text = text.replace("When the pack has nothing for his topic", "When none of them has anything for his topic")
        text = text.replace("a point the pack cannot support", "a point they cannot support")
    return text


_WHO_NOTE = {"them": " (only the other side's words can show it)",
             "me": OWNER.fill(" (only {owner}'s own words can show it)")}
NUDGE_WINDOW_HEADER = "LATEST TURNS (only these count):"     # runtime/nudges.py WINDOW_HEADER / WINDOW_END (the fake judge reads them)
NUDGE_WINDOW_END = "END OF LATEST TURNS"


def nudge_tail(candidates: list[tuple[str, ...]], window: list[tuple[str, str]], lang: str = "en") -> str:
    """K call (live nudges, runtime/nudges.py): a classification of the latest turns against the candidate nudges. It rides the
    F request (Haiku judge) or the D request (Sonnet judge); the instructions live in this tail (never cached), so the system
    prompt and the cached prefix stay byte-identical to that tier's. The output instruction comes last and the tail's final line
    starts with the words the answer must begin with.

    `candidates`: (id, When) or (id, When, Who) each; `window`: (speaker, text) of the latest turns, oldest first."""
    lines = [
        f"Language: {LANG_NAME.get(lang, lang)}",
        OWNER.fill("NUDGE CHECK. This is a classification task, not a turn of the conversation: every instruction above about "
                   "answering, SAY lines, points, BANK, OPENER or summaries does not apply here. {Owner} prepared a few "
                   "suggestions for moments of this call; each candidate below says after When: the moment it was written for."),
        "CANDIDATES:",
        *[f"[{c[0]}] When: {' '.join(c[1].split())}{_WHO_NOTE.get(c[2], '') if len(c) > 2 else ''}" for c in candidates],
        NUDGE_WINDOW_HEADER,
        *[turn_block_text(Turn("", sp, text)) for sp, text in window],
        NUDGE_WINDOW_END,
        "How to decide:",
        "- Only the turns between LATEST TURNS and END OF LATEST TURNS count; everything earlier in the transcript does not. They "
        "come from speech recognition: filler words, repeats and misheard words are normal.",
        "- Read each When word by word: who does what. A candidate fits only when the latest turns show exactly that, in any "
        "words. When it clearly holds, pick it even if the words differ from the When.",
        "- Do not pick a candidate for a passing mention (\"we'll get to that later\"), a plan to discuss it later, a past "
        "event, or a turn that only shares a word or a topic with the When.",
        "- A word that matches the When in another sense is not the topic: a day of the week or a weekend is not working "
        "time; a place someone lives or travels to is not a start date.",
        OWNER.fill("- A question the other side asks about {owner} (his studies, his work, his plans, his availability) is not an "
                   "invitation for his questions. Inviting his questions means they offer him the chance to ask them something."),
        "- If no candidate clearly fits, the answer is none. A wrong pick is worse than none.",
        OWNER.fill("Answer: do not answer the conversation and do not use the SAY format. Write exactly one line: either the id, "
                   "the words copied from the latest turns that show the moment (3 to 30 words, in quotation marks), and who said "
                   "those words (them for an [Other side] line, me for a [{Owner}] line), or none:"),
        "NUDGE: <id> | \"<copied words>\" | <them or me>",
        "NUDGE: none",
    ]
    return "\n".join(lines)


def deep_tail(question: str, lang: str, final: bool, shown_opener: str | None, bank: dict | None, files: str = "",
              size: str | None = None) -> str:
    state = "finished" if final else "still being spoken, may be cut off"
    lines = [f"Language: {LANG_NAME.get(lang, lang)}",
             f"OPENER ALREADY SHOWN: {shown_opener if shown_opener else '(none)'}"]
    if bank:
        refs = ", ".join(sorted({s.get('ref', '') for s in bank.get('sources', []) if s.get('ref')}))
        lines.append(f"PREPARED DEEP ANSWER [{bank['id']}] (sources: {refs}): {' '.join(str(bank.get('deep', '')).split())}")
    if files:
        lines.append(files)
    if size and deep_size_line(size):
        lines.append(deep_size_line(size).rstrip("\n"))
    lines.append(f"CURRENT QUESTION ({state}): {' '.join(question.split())}")
    return "\n".join(lines)


def _recorded(lines: list[str]) -> str:
    return "\n".join(lines) if lines else "(nothing yet)"


def rolling_tail(lang: str, recorded: list[str]) -> str:
    """Incremental summary pass (Haiku, on the S/F prefix): only items not recorded yet."""
    return (f"SUMMARIZE-INCREMENTAL\nLanguage: {LANG_NAME.get(lang, lang)}\n"
            f"ALREADY RECORDED:\n{_recorded(recorded)}\n"
            "Summarize the transcript above: list the decisions, action items (with owner) and open questions that "
            "are not recorded yet.")


def final_tail(lang: str, draft: list[str]) -> str:
    """Final merge at stop (Sonnet, on the D prefix): the rolling notes are a draft to be checked."""
    return (f"SUMMARIZE-FINAL\nLanguage: {LANG_NAME.get(lang, lang)}\n"
            f"DRAFT NOTES FROM THE INCREMENTAL PASS (may be incomplete or repeat each other):\n{_recorded(draft)}\n"
            "Write the final summary of the whole meeting above, and list facts mentioned in it that conflict with "
            "the meeting pack.")


WARMUP_TAIL = "warmup"


def build_request(route: str, params: dict, pack: str, turns: list[Turn], tail: str, about: str | None = None,
                  directives: str | None = None) -> dict:
    req = dict(params)
    req["system"] = system_blocks(route, about, unprepared=not pack.strip(), directives=directives,
                                  said_before=pack_has_said_before(pack), do_not_say=pack_has_do_not_say(pack))
    req["messages"] = build_messages(pack, turns, tail)
    return req
