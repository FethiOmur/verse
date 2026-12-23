"""Voice profile: how the user really talks, distilled once from a source document and carried by every pack.

`voice.md` lives outside the repo (default ~/Library/Application Support/Verse/profile/voice.md): it is personal data.
The distillation step reads a source document (an engineering profile, a CV, a few emails; the user's own words) and
asks the prep model for a compact block of at most `WORD_CAP` words, so it fits the cache prefix:

  ### Tone
  ### Sentence length and level
  ### Openers and phrasings   (options only: at most one per answer, varied, often none)
  ### Words to avoid
  ### How projects and numbers are framed
  ### Positions he holds       (3 to 5 one-line beliefs from the source, close to verbatim)
  ### Style examples           (2 to 5 short answers, no question tags: style only)

The pipeline (`pack.py`, `sim_pack.py`) appends the block, headed STYLE GUIDE, as the last section of the frozen pack when a profile is
given. Rules about facts stay in the runtime prompts; the voice block carries only the personal style. Same profile
text gives a byte-identical section: nothing per-run (path, time, hash) is ever rendered into it.

Meeting packs get the style rules without anything a model could copy: the opener phrases and the style examples are left out
(`STOCK`: the live model repeated them on unrelated questions), and a framing or position bullet that holds a digit, a
name or a word of one of the pack's DO NOT SAY rules is dropped. voice.md itself is not changed.
"""

from __future__ import annotations

import hashlib
import json
import re
from dataclasses import dataclass
from pathlib import Path

from .. import extensions
from ..owner import OWNER
from ..models import model_of
from .model import MAX_OUTPUT_TOKENS, PRICES, PrepError, PrepModel, Usage, spend_usd

DEFAULT_VOICE_PATH = Path("~/Library/Application Support/Verse/profile/voice.md")
WORD_CAP = 650
MAX_SOURCE_CHARS = 120_000
MIN_SAMPLES, MAX_SAMPLES = 2, 5
MIN_POSITIONS, MAX_POSITIONS = 3, 5

SECTIONS = (
    "Tone",
    "Sentence length and level",
    "Openers and phrasings",
    "Words to avoid",
    "How projects and numbers are framed",
    "Positions he holds",
    "Style examples",
)
POSITIONS = "Positions he holds"
SAMPLES = SECTIONS[-1]

# Headings the pipeline writes into packs. The runtime looks for VOICE_HEADING to know a pack carries a style guide.
# It is called STYLE GUIDE (not "voice") on purpose: the model cited a section named VOICE as if it were evidence.
VOICE_HEADING = "## STYLE GUIDE"
LEGACY_HEADINGS = ("## VOICE", *((OWNER.voice_heading,) if OWNER.named else ()))  # earlier packs: stripped by strip_voice
MEETING_HEADER = (
    f"{VOICE_HEADING} (how to speak; not evidence, never cite. Wording only: every SAY line and point is phrased like "
    "this. Take no facts, numbers or names from it, and it never changes the line format or the length limits. "
    "\"Positions he holds\" are his own views: say one when the question calls for it, in his words, without a source "
    "tag. It holds no example answers on purpose: style rules only)")
SIM_HEADER = (
    f"{VOICE_HEADING} (how the candidate speaks; not evidence, never cite. Only the COACH task uses it, to phrase the "
    "\"better sentence\"; the interviewer never imitates it. Take no facts, numbers or names from it: only the "
    "evidence above counts. The examples show style only)")

SYSTEM = """You are the voice-profile stage of Verse, a live meeting and interview assistant. Verse writes short lines \
that the user then says out loud. Those lines must sound like the user, not like an AI and not like a report. From a \
source document written by or about the user you distil a compact speaking-style profile.

The source may be a written profile (for example a guide for coding agents) rather than a transcript of speech. Read \
it for how the person phrases things, what they believe, what they dislike, how they describe projects and numbers, \
and the communication style they ask for. Infer the spoken style from that. Where the source says nothing about a \
point, use plain spoken English at B1-B2 level, never fancier. Do not invent biography, employers, numbers or \
quotes: every claim in the sample answers must come from the source.

Reply with markdown only, exactly these seven sections in this order, each starting with its "### " heading, and \
nothing before the first heading or after the last item:

### Tone
2 to 4 bullets: register (formal or relaxed), warmth, directness, humour, how the person handles disagreement or \
uncertainty.

### Sentence length and level
2 to 3 bullets: typical spoken sentence length in words, CEFR level (state it: B1-B2 English), how many ideas per \
sentence, contractions, whether to use fillers.

### Openers and phrasings
First bullet, exactly: "Options only: use at most one per answer, vary them, and often use none." Then 4 to 8 \
bullets: short phrases the person might say to open an answer, to change direction, to admit a gap, to close. Quote \
each in "double quotes". Write them as natural spoken clauses of different shapes. Never write a label-style opener \
that ends in a colon (like "Short version:" or "Bottom line:"): such labels get repeated in every answer.

### Words to avoid
1 to 3 bullets: words, phrases and habits the person dislikes or that would sound fake in their mouth (corporate \
phrases, hype, praising the question, claims like "100% reliable", em dashes, and so on). Use only what the source \
supports or what follows from the stated tone.

### How projects and numbers are framed
2 to 4 bullets: how the person talks about a project (outcome first? problem, then choice, then result?), how they \
state numbers (exact, with what was measured, with what is uncertain), how they credit tools and teammates.

### Positions he holds
3 to 5 bullets, one line each: beliefs the person states in the source, copied as close to verbatim as spoken English \
allows (for example that retrieval is not ground truth, or that hard rules live in code). Only positions the source \
states; no invented ones, no project facts, no numbers.

### Style examples
2 to 5 bullets. Each is a complete spoken answer of 25 to 45 words in the person's style, first person, built only \
from facts in the source. Do not write the question or any tag in front of it: just the answer. No invented numbers.

Hard limits: at most 650 words in total (headings included), spoken English at B1-B2, no emojis, no markdown other \
than the headings and "- " bullets."""
SYSTEM = extensions.with_addenda("voice", SYSTEM)

FAKE_PROFILE = """### Tone
- Relaxed, direct and friendly. Says what he thinks, kindly.
- Admits gaps plainly instead of bluffing.

### Sentence length and level
- Short spoken sentences, 8 to 14 words. B1-B2 English, easy words, contractions.
- One idea per sentence.

### Openers and phrasings
- Options only: use at most one per answer, vary them, and often use none.
- "Sure, the clearest example is ..."
- "Honestly, I haven't done that exact thing, but here's how I'd do it."
- "What I like is ..."

### Words to avoid
- "Great question", "leverage", "synergy", hype words, and claims like "100% reliable".

### How projects and numbers are framed
- Outcome first, then what he chose and why, then the number and how it was measured.
- Says what is still uncertain.

### Positions he holds
- Small tools that do one thing well beat big systems.
- Ask the user before polishing anything.
- Say what you tested and what you did not.

### Style examples
- I built a small weather app for my family. It was simple, and it worked on day one. People used it every morning, and that made me happy.
- I keep things short and clear. I say what I plan to do, then I do it, then I tell people how it went.
- I sometimes rebuild things that already work. I'm getting better at asking first: does the user really feel the problem?
"""


# ---------------------------------------------------------------- parsing
_HEADING = re.compile(r"^###\s+(.+?)\s*$")
_TAG = re.compile(r"^\[[^\]]*\]\s*")
# a bare label opener ("Short version:") is repeated by the model in every answer: dropped, whatever the model wrote
_LABEL_OPENER = re.compile(r"^[\"'“]?[A-Za-z' -]{1,24}:\s*(\.\.\.|…)?[\"'”]?$")
OPENERS = "Openers and phrasings"
MIN_OPENERS = 3


@dataclass
class VoiceProfile:
    sections: dict[str, list[str]]  # heading -> bullet texts (one line each)

    def render(self, samples: int | None = None) -> str:
        out: list[str] = []
        for name in SECTIONS:
            items = self.sections[name]
            if name == SAMPLES and samples is not None:
                items = items[:samples]
            out.append(f"### {name}")
            out += [f"- {b}" for b in items]
            out.append("")
        return "\n".join(out).rstrip("\n") + "\n"

    def words(self, samples: int | None = None) -> int:
        return len(self.render(samples).split())


def _clean(s: str) -> str:
    return " ".join(s.split())


def parse_profile(raw: str) -> VoiceProfile:
    """Parse the model's markdown. Tolerates a code fence and text before the first heading; rejects a missing
    section, a section without bullets, and a sample count outside 3 to 5."""
    text = raw.strip()
    text = re.sub(r"^```[a-zA-Z]*\s*\n", "", text)
    text = re.sub(r"\n```\s*$", "", text)
    sections: dict[str, list[str]] = {}
    cur: str | None = None
    for ln in text.splitlines():
        m = _HEADING.match(ln.strip())
        if m:
            name = next((s for s in SECTIONS if s.casefold() == m.group(1).strip().casefold()), None)
            if name is None:
                raise PrepError(f"voice profile: unknown section {m.group(1)!r}")
            if name in sections:
                raise PrepError(f"voice profile: section {name!r} appears twice")
            sections[name] = []
            cur = name
            continue
        s = ln.strip()
        if cur is None or not s:
            continue
        if s.startswith(("- ", "* ")):
            sections[cur].append(_clean(s[2:]))
        elif sections[cur]:
            sections[cur][-1] = _clean(sections[cur][-1] + " " + s)  # a wrapped bullet
        # prose without a bullet before the first bullet is dropped
    missing = [s for s in SECTIONS if s not in sections]
    if missing:
        raise PrepError(f"voice profile: missing section(s): {', '.join(missing)}")
    empty = [s for s in SECTIONS if not sections[s]]
    if empty:
        raise PrepError(f"voice profile: empty section(s): {', '.join(empty)}")
    kept = [b for b in sections[OPENERS] if not _LABEL_OPENER.match(b)]
    if len(kept) - (1 if kept and kept[0].startswith("Options only") else 0) < MIN_OPENERS:
        raise PrepError(f"voice profile: fewer than {MIN_OPENERS} usable openers (label openers like 'Short version:' are dropped)")
    sections[OPENERS] = kept
    # a question tag in front of an example would make it read like a fact about that question: drop it
    sections[SAMPLES] = [_TAG.sub("", b).strip() for b in sections[SAMPLES]]
    n = len(sections[SAMPLES])
    if n < MIN_SAMPLES:
        raise PrepError(f"voice profile: {n} style example(s); at least {MIN_SAMPLES} are required")
    k = len(sections[POSITIONS])
    if not MIN_POSITIONS <= k <= MAX_POSITIONS:
        raise PrepError(f"voice profile: {k} position(s); {MIN_POSITIONS} to {MAX_POSITIONS} are required")
    return VoiceProfile(sections)


def fit_profile(p: VoiceProfile, cap: int = WORD_CAP) -> tuple[str, int]:
    """Render at most `cap` words: drop style examples from the tail down to MIN_SAMPLES (and to MAX_SAMPLES first).
    Returns (text, samples_kept). Raises PrepError when even the minimum does not fit: a trimmed middle section would
    cut a rule in half, so the caller asks the model again instead."""
    n = min(len(p.sections[SAMPLES]), MAX_SAMPLES)
    while n >= MIN_SAMPLES:
        if p.words(n) <= cap:
            return p.render(n), n
        n -= 1
    raise PrepError(f"voice profile is {p.words(MIN_SAMPLES)} words with the minimum {MIN_SAMPLES} samples; the cap is {cap}")


# ---------------------------------------------------------------- files and sections
def sha256_text(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def load_voice(path: Path | str | None) -> str | None:
    """The profile text, normalised (stripped, one trailing newline), or None when `path` is None, missing or empty.
    A path that exists but cannot be read is an error, not a silent skip: a pack must not quietly lose its voice."""
    if path is None:
        return None
    p = Path(path).expanduser()
    if not p.is_file():
        return None
    try:
        raw = p.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as e:
        raise PrepError(f"cannot read the voice profile {p}: {e}") from e
    text = raw.strip()
    return text + "\n" if text else None


# The pack section written from the prep note's prohibitions (pack.py renders it; with_voice reads its rule words).
DO_NOT_SAY_HEADING = "## DO NOT SAY"
UNCONFIRMED_LABEL = "unconfirmed: "
FRAMING = "How projects and numbers are framed"
STOCK = (OPENERS, SAMPLES)               # ready-made sentences: a meeting pack never carries them
_FACT_CHECKED = (FRAMING, POSITIONS)     # bullets a model could repeat as content: no digits, names, rule words
_RULE_WORD = re.compile(r"[a-z]+")
_RULE_STOP = frozenset({
    "never", "mention", "mentions", "propose", "other", "others", "about", "their", "there", "these", "those", "which",
    "would", "could", "should", "where", "while", "every", "without", "unless", "always", "answer", "answers", "state",
    "guess", "things", "anything", "something", "someone", "people", "before", "after",
})


def do_not_say_terms(pack: str) -> frozenset[str]:
    """Distinctive words (5+ letters) of the DO NOT SAY rules in a rendered pack; the unconfirmed facts are not used."""
    start = pack.find(DO_NOT_SAY_HEADING)
    if start == -1 or (start and pack[start - 1] != "\n"):
        return frozenset()
    nxt = _SECTION_START.search(pack, start + 3)
    words: set[str] = set()
    for ln in pack[start:nxt.start() if nxt else len(pack)].splitlines()[1:]:
        if not ln.startswith("- ") or ln.startswith("- " + UNCONFIRMED_LABEL):
            continue
        text = ln[2:].rsplit(" | ", 1)[0]
        words |= {w for w in _RULE_WORD.findall(text.lower()) if len(w) >= 5 and w not in _RULE_STOP}
    return frozenset(words)


def _has_name(s: str) -> bool:
    """A capitalised word that does not start a sentence, a clause after ':' or a quote ("I" and "I'm" excepted)."""
    for m in re.finditer(r"[A-Za-z][\w'’-]*", s):
        w = m.group()
        if not w[0].isupper() or w == "I" or w.startswith(("I'", "I’")):
            continue
        before = s[:m.start()].rstrip()
        if before and before[-1] not in ".!?:\"“'‘(":
            return True
    return False


def _copyable(bullet: str, terms: frozenset[str]) -> bool:
    bullet = re.sub(r"^\s*[-*]\s+", "", bullet)
    words = set(_RULE_WORD.findall(bullet.lower()))
    return bool(re.search(r"\d", bullet)) or _has_name(bullet) or bool(words & terms)


# An opener that hedges or defers ("I'm not sure about that, I'd check it first.", "That depends on ...", "I'll confirm it in
# writing"): the fast tier copies such a line into the SAY line even when the pack has the answer. Only packs written before the openers
# left the style guide still hold some (`without_deferral_openers`).
_DEFERRAL = re.compile(
    r"\b(?:not sure|unsure|depends|i'?d (?:need to |have to |want to )?check|check (?:it |that |this )?first|let me check|"
    r"double[- ]check|get back to you|come back to you|confirm|in writing|(?:don'?t|do not) know|find out)\b",
    re.IGNORECASE)


def is_deferral(bullet: str) -> bool:
    """True for an opener bullet that hedges or defers instead of answering."""
    return bool(_DEFERRAL.search(bullet.replace("’", "'")))


def _section_name(line: str) -> str | None:
    """The section of the profile that a `###` heading line opens; None for any other line."""
    m = _HEADING.match(line.strip())
    return next((s for s in SECTIONS if m and s.casefold() == m.group(1).strip().casefold()), None)


def without_stock_phrases(style: str) -> str:
    """A style guide (the profile, or the section of a pack) without its opener phrases and example answers. Each of the two goes with
    its heading, up to the next heading of any size; the rest is unchanged."""
    out: list[str] = []
    skip = False
    for ln in style.split("\n"):
        if ln.lstrip().startswith("#"):
            skip = _section_name(ln) in STOCK
        if not skip:
            out.append(ln)
    return "\n".join(out)


def meeting_body(voice: str, terms: frozenset[str] = frozenset()) -> str:
    """The profile as the meeting pack carries it: no openers and no style examples; framing and position bullets with a
    digit, a name or a DO NOT SAY word are dropped; under an unknown heading only DO NOT SAY words drop a line. A section left
    without bullets loses its heading. Pure function of (voice, terms)."""
    blocks: list[tuple[str | None, str | None, list[str]]] = [(None, None, [])]  # (heading line, section, lines)
    for ln in without_stock_phrases(voice).strip().splitlines():
        if _HEADING.match(ln.strip()):
            blocks.append((ln, _section_name(ln), []))
        elif ln.strip():
            blocks[-1][2].append(ln)
    out: list[str] = []
    for head, name, lines in blocks:
        if name in _FACT_CHECKED:
            lines = [ln for ln in lines if not _copyable(ln, terms)]
        elif name is None:
            lines = [ln for ln in lines if not set(_RULE_WORD.findall(ln.lower())) & terms]
        if head is None:
            out += lines + ([""] if lines else [])
        elif lines:
            out += [head, *lines, ""]
    return "\n".join(out).strip("\n") + "\n"


def render_voice_section(voice: str, kind: str = "meeting", terms: frozenset[str] = frozenset()) -> str:
    """The pack section: header line + profile body. Pure function of (voice, kind, terms). The meeting body leaves out
    whatever a model could copy as a fact (`meeting_body`); the sim body is the profile as is."""
    header = {"meeting": MEETING_HEADER, "sim": SIM_HEADER}[kind]
    body = meeting_body(voice, terms) if kind == "meeting" else voice.strip() + "\n"
    return header + "\n" + body


def with_voice(pack: str, voice: str | None, kind: str = "meeting") -> str:
    """Append the voice section to a rendered pack; `voice=None` returns the pack unchanged (byte for byte). A meeting
    section drops bullets that use a word of the pack's own DO NOT SAY rules."""
    if voice is None:
        return pack
    terms = do_not_say_terms(pack) if kind == "meeting" else frozenset()
    return pack.rstrip("\n") + "\n\n" + render_voice_section(voice, kind, terms)


_SECTION_START = re.compile(r"^## ", re.M)


def strip_voice(pack: str) -> str:
    """Remove a trailing voice section from a rendered pack: this module's `## STYLE GUIDE` one, the earlier `## VOICE` one and the hand-appended
    `## <OWNER>'S VOICE` one of the first Mara session. Only a section that runs to the end of the pack is removed."""
    for marker in ("\n" + h for h in (VOICE_HEADING, *LEGACY_HEADINGS)):
        i = pack.find(marker)
        if i == -1:
            continue
        tail = pack[i + 1:]
        if not _SECTION_START.search(tail, 3):  # no later "## " section: it runs to the end
            return pack[:i].rstrip("\n") + "\n"
    return pack


def without_deferral_openers(pack: str) -> str:
    """A rendered pack with the hedging or deferring bullets (`is_deferral`) taken out of its STYLE GUIDE's "Openers and
    phrasings" list. Packs written before that list left the style guide still carry them; the runtime applies this to every
    request of a call, so the result is a pure function of the pack (same pack, same bytes). Returns `pack` itself when
    nothing is dropped."""
    if VOICE_HEADING not in pack:
        return pack
    out: list[str] = []
    in_style = in_openers = dropped = False
    for ln in pack.split("\n"):
        if ln.startswith("## "):
            in_style, in_openers = ln.startswith(VOICE_HEADING), False
        elif in_style and ln.startswith("#"):
            m = _HEADING.match(ln.strip())
            in_openers = bool(m) and m.group(1).strip().casefold() == OPENERS.casefold()
        elif in_openers and ln.lstrip().startswith(("- ", "* ")) and is_deferral(ln):
            dropped = True
            continue
        out.append(ln)
    return "\n".join(out) if dropped else pack


# ---------------------------------------------------------------- distillation
def sum_usage(a: Usage, b: Usage) -> Usage:
    return Usage(a.input + b.input, a.output + b.output, a.cache_read + b.cache_read, a.cache_write + b.cache_write)


def spent_usd(model: str, usage: Usage) -> float:
    return (spend_usd(model, usage) or 0.0) if model in PRICES else 0.0


def failed_with_usage(err: PrepError, model: str, usage: Usage) -> PrepError:
    """`err` with the spend of the calls that led to it, in its text and as `.usage` (the calls were paid for even though
    nothing usable came back)."""
    err.usage = usage  # type: ignore[attr-defined]
    err.spend_usd = spent_usd(model, usage)  # type: ignore[attr-defined]
    if model in PRICES:
        err.args = (f"{err} (spent ${err.spend_usd:.4f} on the failed calls)",)
    return err


def attempt_max_tokens(model: PrepModel, in_tokens: int, budget_usd: float, spent: float) -> int:
    """Output tokens one more call may use so that everything spent so far plus this call stays within `budget_usd`."""
    pin, pout = PRICES[model.model][:2]
    return min(MAX_OUTPUT_TOKENS, int((budget_usd - spent - in_tokens * pin / 1e6) / (pout / 1e6)))


def render_user(source: str) -> str:
    return f"<source>\n{source.strip()}\n</source>\n\nWrite the voice profile now."


async def distill_async(source: str, model: PrepModel, *, budget_usd: float = 1.0, attempts: int = 2) -> tuple[str, Usage, int]:
    """Source text -> (profile text within WORD_CAP, summed usage, samples kept). Asks again once when the answer
    does not parse or does not fit the cap, quoting the problem."""
    if not source.strip():
        raise PrepError("the voice source is empty")
    if len(source) > MAX_SOURCE_CHARS:
        raise PrepError(f"the voice source is {len(source)} chars; the limit is {MAX_SOURCE_CHARS}")
    user = render_user(source)
    in_tokens = await model.count_request_tokens(SYSTEM, user)
    total = Usage()
    problem = ""
    for i in range(attempts):
        # each call is sized from the budget left after the earlier ones, so all attempts together fit `budget_usd`
        max_tokens = attempt_max_tokens(model, in_tokens + len(problem) // 3, budget_usd, spent_usd(model.model, total))
        if max_tokens < 4000:
            err = PrepError(f"budget ${budget_usd:.2f} leaves only {max_tokens} output tokens"
                            + (" after the first attempt" if i else "") + "; raise it or shrink the source")
            raise failed_with_usage(err, model.model, total) if i else err
        res = await model.generate(SYSTEM, user + (f"\n\nYour previous answer was rejected: {problem}" if problem else ""), max_tokens)
        total = sum_usage(total, res.usage)
        try:
            text, kept = fit_profile(parse_profile(res.text))
            return text, total, kept
        except PrepError as e:
            problem = f"{e}. Keep to the seven sections and {WORD_CAP} words."
    raise failed_with_usage(PrepError(f"voice distillation failed after {attempts} attempts: {problem}"), model.model, total)


class FakeVoiceModel:
    """Offline stand-in for `--fake`: returns a fixed fictional profile. No network, no key."""

    model = model_of("prep")

    async def generate(self, system: str, user: str, max_tokens: int):
        from .model import ModelOutput
        return ModelOutput(FAKE_PROFILE, Usage(input=10, output=10), "end_turn")

    async def count_tokens(self, text: str) -> int:
        return len(text) // 4

    async def count_request_tokens(self, system: str, user: str) -> int:
        return (len(system) + len(user)) // 4


def write_profile(path: Path | str, text: str, *, source: Path | None, usage: Usage, model: str, samples: int) -> Path:
    """Write `voice.md` (profile text only) and a `voice.meta.json` next to it (source path and hash, usage, spend).
    The profile file is replaced atomically; an existing one moves to `voice.md.bak` (`.bak2`, ... when taken) first,
    never deleted."""
    p = Path(path).expanduser()
    p.parent.mkdir(parents=True, exist_ok=True)
    if p.exists():
        k, bak = 1, p.with_name(p.name + ".bak")
        while bak.exists():
            k += 1
            bak = p.with_name(f"{p.name}.bak{k}")
        p.rename(bak)
    tmp = p.with_name(p.name + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    tmp.replace(p)
    meta = {
        "source": str(source) if source else None, "source_sha256": sha256_text(source.read_text(encoding="utf-8")) if source else None,
        "profile_sha256": sha256_text(text), "words": len(text.split()), "samples": samples, "model": model,
        "usage": usage.as_dict(), "spend_usd": round(spend_usd(model, usage), 6) if model in PRICES else None,
    }
    p.with_name("voice.meta.json").write_text(json.dumps(meta, ensure_ascii=False, sort_keys=True, indent=2) + "\n", encoding="utf-8")
    return p
