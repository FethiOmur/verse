"""Live nudges, runtime side: pure state for topic-triggered suggestions (docs/specs/2026-11-27-live-nudges-plan.md).

The engine owns the I/O (the tier-K call, the `nudge` / `nudge_clear` events); this module decides:

- `load(path)`: the session's `nudges.jsonl`, tolerant: a missing or malformed file means no nudges, never an error.
- `NudgeTracker.on_turn`: every final turn of `me` and `remote` (never `room`). It runs the money rule (`Until: number`
  retires a nudge once an amount of money is said, and asks to clear it when it is on screen; `money_amounts`: thousand /
  million and bare amounts need money context, counted non-money nouns never count) and stage A, the local gate: a
  still-armed nudge whose `Keys` occur in the words the newest turn added and whose `Who` / `After` / `Until` gates pass is a
  candidate; every `sweep_every` utterances (of SWEEP_MIN_WORDS words or more) without an evaluation all armed nudges are
  nominated. At most `max_candidates` go to one evaluation, with the window.
- The window: final rows are merged into utterances (consecutive rows of one speaker; a growing or repeated row adds only its
  new words; fillers and stutter dropped), then the last two utterances, or those of the last 25 s of audio if that is more,
  capped at WINDOW_WORDS words. A row that adds nothing new is not evaluated. While a nudge is cooling down nothing is.
- `defer` / `take_pending`: an evaluation that meets a K call in flight is not dropped; its candidates get one catch-up over the
  then-current window when that call returns.
- `NudgeTracker.judge`: the K call's line `NUDGE: <id> | "<quote>" | <them|me>`. A nudge fires only when the id was a
  candidate and is still armed, every checked part of the quote (split at an ellipsis) occurs in order in window utterances of
  one speaker (`find_quote`: fillers ignored, at most QUOTE_GAP words skipped, one added word per QUOTE_MISS_EVERY tolerated),
  that speaker is the one the judge stated and the one its `Who` allows, the gates still pass, no nudge fired in the last
  `cooldown_s` of audio, and the result came within `max_age_s` of the launch. Each nudge fires once per call. The sweep is
  off by default (SWEEP_EVERY 0): a nudge then needs a key in the words a turn added.
- The floor guard (`floor_s` > 0; the engine sets FLOOR_S): a nudge fired by the other side's words is held while they may
  still be explaining, and `release` shows it once their utterance closed and `floor_s` passed with no new remote speech, or
  the owner took the floor. It is dropped (and armed again) when the money rule retires it, when `max_age_s` passes since its
  evaluation launched, or when a newer nudge fires. A nudge fired by the owner's own words shows at once.

Times: the audio clock is the turns' `t_audio_end` (seconds since the run started, Swift VerseRunner); without one the tracker's
own clock since it was made stands in. The result age is measured on the tracker's clock (wall, monotonic).
"""

from __future__ import annotations

import json
import re
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

TTL_S = 25          # seconds; an int on the wire (`nudge.ttl_s`)
COOLDOWN_S = 60.0
MAX_AGE_S = 8.0
HOLD_MAX_S = 30.0        # a held fire (floor guard) stays valid this long from the moment it was held; MAX_AGE_S does not apply to it
SWEEP_EVERY = 0          # 0: no sweep, a nudge needs a key in the new words (VERSE_NUDGE_SWEEP=N turns it on)
MAX_CANDIDATES = 3
WINDOW_TURNS = 2
WINDOW_S = 25.0
WINDOW_WORDS = 120       # after fillers and stutter are removed
UTT_MAX_WORDS = 300
QUOTE_GAP = 2
SWEEP_MIN_WORDS = 4      # a backchannel ("yeah", "okay", "sorry") does not count towards the sweep
QUOTE_MAX_WORDS = 30
QUOTE_MISS_EVERY = 8     # one quoted word in eight may be missing from the window (none below eight words)
QUOTE_PART_MIN = 3       # words; a shorter part around an ellipsis is not checked
MAX_NUDGES = 8
FLOOR_S = 1.5            # the floor guard's continuation window (Swift TurnEngine continueWithinMs); the engine turns it on
FLOOR_MIN_WORDS = 3      # an owner's turn this long takes the floor (a backchannel does not)
SPEAKERS = ("me", "remote")
WHO_SPEAKER = {"me": "me", "them": "remote"}

_TOKEN = re.compile(r"[\w']+", re.UNICODE)

# --------------------------------------------------------------------------------------------- money
# One word per alternative: "a hundred" is "a" + "hundred" of the repeat. A second reading of it backtracks exponentially.
_NUMWORD = (r"(?:a|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|"
            r"seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred)")
_CURWORD = r"(?:francs?|euros?|dollars?|pounds?|bucks|chf|usd|eur|gbp|lira|liras|lire)"
_MONEY = re.compile(
    r"[$€£¥₺]\s?\d"                                                          # $80, € 5
    r"|\d[\d.,']*\s?(?:k|m|mn|bn)\b"                                          # 80k, 1.5m
    r"|\d[\d.,']*\s*(?:thousand|grand|million|billion)\b"                    # 80 thousand
    r"|\d[\d.,']*\s*" + _CURWORD + r"\b"                                     # 5000 francs
    r"|\b" + _CURWORD + r"\s?\d"                                             # CHF 90
    r"|\b" + _NUMWORD + r"(?:[\s-]+(?:" + _NUMWORD + r"|and))*\s+(?:thousand|grand|million|billion)\b"   # eighty five thousand
    r"|\b" + _NUMWORD + r"(?:[\s-]+(?:" + _NUMWORD + r"|and))*\s+" + _CURWORD + r"\b",                     # fifty euros
    re.IGNORECASE)

# The money rules read the last this many characters of a turn (about five minutes of speech): their time grows with the square of
# the length on a text of number words only.
MONEY_MAX_CHARS = 4000


def says_money(text: str) -> bool:
    """True when the text names an amount of money (digits with a currency word or symbol, k, thousand, or number words
    followed by thousand / a currency word). Deterministic, English."""
    return bool(_MONEY.search((text or "")[-MONEY_MAX_CHARS:]))


# The tracker's money rule (`money_amounts` + `NudgeTracker._money`) is stricter than `says_money`: only digits with a currency
# symbol or word, number words with a currency word, and digits with a k / m suffix count by themselves. Digits or number words
# with thousand / million ("ninety thousand") and bare amounts ("one hundred seventy", "850") count only in money context (a
# money word or one of the nudge's own keys in the same turn or in the last remote turn of MONEY_CTX_MIN_WORDS words or more).
# An amount followed by a countable noun that is not money ("four thousand nightly checks", "80k downloads") never counts.
MONEY_CTX_MIN_WORDS = 3
_NUMW = r"(?:" + _NUMWORD + r")\b"
_NUMSEQ = r"\b" + _NUMW + r"(?:[\s-]+(?:" + _NUMW + r"|and\b))*"
_SCALE = r"(?:thousand|grand|million|billion)\b"
_CURRENCY_MONEY = re.compile(                                  # "150 thousand dollars", "one hundred fifty thousand dollars"
    r"[$€£¥₺]\s?\d|\d[\d.,']*\s*(?:" + _SCALE + r"\s*)?" + _CURWORD + r"\b|\b" + _CURWORD + r"\s?\d[\d.,']*|"
    + _NUMSEQ + r"(?:\s+" + _SCALE + r")?\s+" + _CURWORD + r"\b",
    re.IGNORECASE)
_KM_MONEY = re.compile(r"\d[\d.,']*\s?(?:k|m|mn|bn)\b", re.IGNORECASE)
_MORE_NUMBER = re.compile(r"(?:[\s-]+(?:" + _NUMW + r"|and\b))*", re.IGNORECASE)
_YEAR_BEFORE = frozenset({"in", "since", "until", "till"})
_UNITS = {w: i for i, w in enumerate("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen "
                                     "fifteen sixteen seventeen eighteen nineteen".split())}
_UNITS.update({w: 10 * (i + 2) for i, w in enumerate("twenty thirty forty fifty sixty seventy eighty ninety".split())})
_UNITS["a"] = 1
_SCALED_MONEY = re.compile(r"\d[\d.,']*\s*" + _SCALE + r"|" + _NUMSEQ + r"\s+" + _SCALE, re.IGNORECASE)
_BARE_DIGITS = re.compile(r"(?<![\w.,'])\d[\d.,']*\d(?![\w%])")
_BARE_WORDS = re.compile(_NUMSEQ, re.IGNORECASE)
_NUMBER_TOKENS = frozenset(
    "a one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen "
    "nineteen twenty thirty forty fifty sixty seventy eighty ninety hundred thousand grand million billion and".split())
_BIG_WORDS = frozenset("twenty thirty forty fifty sixty seventy eighty ninety hundred".split())
# Counted things that are not money (singular forms; plurals are reduced before the lookup).
_NOT_MONEY_NOUNS = frozenset(
    "test testcase case check user line download commit people person employee engineer developer dev customer client "
    "student member follower subscriber file app application game project repo repository function request record row item "
    "product country city language year month week day hour minute second time percent mile kilometer km kilo page word "
    "star view install transaction order message call meeting interview team company step point screen endpoint service "
    "server machine device unit piece model parameter token image video post ticket bug issue story sprint release feature "
    "module class query table account patient visitor session event location office partner vendor seat license question "
    "chunk validator".split())
# Words after an amount that end the look for a counted noun ("eighty thousand a year", "seven fifty per day").
_AMOUNT_STOP = frozenset("a an the per plus or for in on at of to with from is was each every base gross net".split())
# Money words for the context gate (word prefixes, as `key_hits` matches them).
MONEY_WORDS = ("rate", "salar", "pay", "paid", "budget", "compensat", "remunerat", "expect", "price", "pricing", "cost",
               "fee", "money", "income", "earn", "wage", "package", "gross", "hourly", "daily", "monthly", "annual", "bonus",
               "invoice", "charge", "offer")


def _singular(w: str) -> set[str]:
    out = {w}
    if w.endswith("ies") and len(w) > 4:
        out.add(w[:-3] + "y")
    if w.endswith("es") and len(w) > 3:
        out.add(w[:-2])
    if w.endswith("s") and len(w) > 2:
        out.add(w[:-1])
    return out


def _counted(text: str, end: int) -> bool:
    """True when the amount ending at `end` counts something that is not money: after more number words ("three thousand and
    two hundred"), the next word, or the one after a single describing word ("four thousand nightly checks"), is a counted
    noun; or a percent sign follows."""
    rest = text[end:]
    if rest.lstrip().startswith("%"):
        return True
    toks = [t for t in words(rest) if t not in FILLERS]
    i = 0
    while i < len(toks) and toks[i] != "a" and (toks[i] in _NUMBER_TOKENS or toks[i].isdigit()):   # "a day" ends it
        i += 1
    nxt = toks[i:i + 2]
    if nxt == ["per", "cent"]:
        return True
    if not nxt or nxt[0] in _AMOUNT_STOP:
        return False
    if _singular(nxt[0]) & _NOT_MONEY_NOUNS:
        return True
    return len(nxt) > 1 and bool(_singular(nxt[1]) & _NOT_MONEY_NOUNS)


def _words_value(toks: list[str]) -> int | None:
    """The value of English number words ("nineteen ninety eight" -> 1998), or None for a word that is not one."""
    total = cur = 0
    for t in toks:
        if t == "and":
            continue
        if t in _UNITS:
            cur += _UNITS[t]
        elif t == "hundred":
            cur = (cur or 1) * 100
        elif t in ("thousand", "million", "billion"):
            total += (cur or 1) * {"thousand": 1000, "million": 10 ** 6, "billion": 10 ** 9}[t]
            cur = 0
        else:
            return None
    return total + cur


def _is_year(text: str, a: int, toks: list[str]) -> bool:
    """Number words read as a year after "in" / "since" / "until": "in nineteen ninety eight", "since twenty twelve"."""
    before = words(text[:a])
    if not before or before[-1] not in _YEAR_BEFORE or not toks:
        return False
    v = _words_value(toks)
    if v is not None and 1900 <= v <= 2099:
        return True
    rest = _words_value(toks[1:]) if toks[0] in ("nineteen", "twenty") and len(toks) > 1 else None
    return rest is not None and 0 < rest < 100


def money_amounts(text: str) -> list[tuple[str, str]]:
    """The amounts in `text` that may be money, as (kind, span), in order. Kinds: "currency" (a currency symbol or word: money
    whatever follows), "km" (digits with a k / m suffix), "scaled" (digits or number words with thousand / million) and "bare"
    (a bare number of two digits or more, not a year, or number words with a tens or hundred word: "one hundred seventy",
    "seven fifty"; not digit by digit, not a percentile "P ninety five", not a year after "in" / "since" / "until").
    Amounts that count a non-money noun (`_counted`) are left out. Only "currency" and "km" are money without context."""
    text = (text or "")[-MONEY_MAX_CHARS:]
    taken: list[tuple[int, int]] = []
    out: list[tuple[int, str, str]] = []

    def free(a: int, b: int) -> bool:
        return all(b <= s or a >= e for s, e in taken)

    for kind, rx in (("currency", _CURRENCY_MONEY), ("km", _KM_MONEY), ("scaled", _SCALED_MONEY),
                     ("bare", _BARE_DIGITS), ("bare", _BARE_WORDS)):
        for m in rx.finditer(text):
            a, b = m.span()
            if not free(a, b):
                continue
            span = m.group(0)
            if kind != "currency" and (words(text[:a])[-1:] or [""])[0] == "p":
                taken.append((a, b))                                 # a percentile: "P ninety five latency"
                continue
            if kind in ("scaled", "bare") and not span[:1].isdigit():
                end = _MORE_NUMBER.match(text, b).end()              # the whole number: "two thousand" + " and fourteen"
                if _is_year(text, a, words(text[a:end])):
                    taken.append((a, end))
                    continue
            if kind == "bare":
                span = re.sub(r"(?:[\s-]+(?:and|a))+$", "", span, flags=re.IGNORECASE)    # "fifty a day": "a" is the article
                b = a + len(span)
                toks = [t for t in words(span) if t not in ("a", "and")]
                if span[:1].isdigit():
                    if re.fullmatch(r"(?:19|20)\d\d", span):          # a year
                        continue
                elif not any(t in _BIG_WORDS for t in toks):
                    continue                                         # "three of them", digit by digit ("nine two five")
            taken.append((a, b))
            if kind != "currency" and _counted(text, b):
                continue
            out.append((a, kind, span))
    return [(k, s) for _, k, s in sorted(out)]


# --------------------------------------------------------------------------------------------- records
@dataclass(frozen=True)
class Nudge:
    id: str
    title: str
    when: str
    keys: tuple[str, ...]
    say: tuple[str, ...]
    who: str = "any"
    until: str | None = None
    after_s: float = 0.0
    ref: str = ""


def _record(o: object) -> Nudge | None:
    if not isinstance(o, dict):
        return None
    nid, when, keys, say = o.get("id"), o.get("when"), o.get("keys"), o.get("say")
    if not (isinstance(nid, str) and re.fullmatch(r"n\d{3}", nid) and isinstance(when, str) and when.strip()):
        return None
    if not (isinstance(keys, list) and keys and all(isinstance(k, str) and k.strip() for k in keys)):
        return None
    if not (isinstance(say, list) and 1 <= len(say) <= 3 and all(isinstance(s, str) and s.strip() for s in say)):
        return None
    who = o.get("who", "any")
    until = o.get("until")
    after = o.get("after_s", 0)
    if who not in ("any", "me", "them") or until not in (None, "number"):
        return None
    if not isinstance(after, (int, float)) or isinstance(after, bool) or after < 0:
        return None
    title = o.get("title") if isinstance(o.get("title"), str) and o.get("title").strip() else "Nudge"
    return Nudge(nid, title.strip(), " ".join(when.split()), tuple(" ".join(k.lower().split()) for k in keys),
                 tuple(" ".join(s.split()) for s in say), who, until, float(after), str(o.get("ref") or ""))


def load(path: str | Path) -> list[Nudge]:
    """The nudges of `path` (`<session>/nudges.jsonl`), sorted by id. A missing, unreadable or malformed file gives []: a bad
    file turns nudges off, it never stops the session. A record that breaks the schema drops the whole file too (it was not
    written by the prep step)."""
    try:
        p = Path(path)
        if not p.is_file():
            return []
        out: list[Nudge] = []
        for ln in p.read_text(encoding="utf-8").splitlines():
            if not ln.strip():
                continue
            rec = _record(json.loads(ln))
            if rec is None:
                return []
            out.append(rec)
        if len({n.id for n in out}) != len(out):
            return []
        return sorted(out, key=lambda n: n.id)[:MAX_NUDGES]
    except Exception:  # noqa: BLE001 - any problem with the file means no nudges
        return []


# --------------------------------------------------------------------------------------------- text helpers
# Speech recognition fills turns with these; they are dropped from the window and ignored when a quote is checked.
FILLERS = frozenset({"um", "umm", "uh", "uhh", "uhm", "er", "erm", "ah", "eh", "hmm", "hm", "mm", "mhm"})


def _norm_word(w: str) -> str:
    return re.sub(r"[^\w']", "", w.replace("’", "'").replace("‘", "'").lower())


def words(text: str) -> list[str]:
    return _TOKEN.findall((text or "").replace("’", "'").replace("‘", "'").lower())


def _collapse(items: list, keys: list[str]) -> list:
    """Drops an immediate repeat of the last 1-3 words ("so so so" -> "so", "well well" -> "well", "and and" -> "and"):
    recogniser stutter. `keys` are the normalised forms of `items`."""
    out, ok = [], []
    i = 0
    while i < len(items):
        for n in (3, 2, 1):
            if len(ok) >= n and i + n <= len(items) and keys[i:i + n] == ok[-n:]:
                i += n
                break
        else:
            out.append(items[i])
            ok.append(keys[i])
            i += 1
    return out


def clean_words(text: str) -> list[str]:
    """The words of a recognised turn as shown to the judge: fillers dropped, stutter collapsed, punctuation kept."""
    ws = [w for w in (text or "").split() if _norm_word(w) and _norm_word(w) not in FILLERS]
    return _collapse(ws, [_norm_word(w) for w in ws])


def norm_tokens(text: str) -> list[str]:
    """Tokens for comparing a quote with the window: lower case, no punctuation, no fillers, stutter collapsed."""
    toks = [t for t in words(text) if t not in FILLERS]
    return _collapse(toks, toks)


def key_hits(keys: tuple[str, ...], text: str) -> int:
    """How many of `keys` occur in `text`: every word of a key must start a word of the text, in order (word prefixes:
    "compensat" matches "compensation")."""
    toks = norm_tokens(text)
    n = 0
    for k in keys:
        kw = words(k)
        if not kw:
            continue
        for i in range(len(toks) - len(kw) + 1):
            if all(toks[i + j].startswith(kw[j]) for j in range(len(kw))):
                n += 1
                break
    return n


def contains_words(hay: list[str], needle: list[str]) -> bool:
    if not needle or len(needle) > len(hay):
        return False
    return any(hay[i:i + len(needle)] == needle for i in range(len(hay) - len(needle) + 1))


def find_quote(hay: list[str], quote: list[str], start: int = 0, gap: int = QUOTE_GAP) -> int:
    """The index after the match of `quote` in `hay[start:]`, or -1. The words of `quote` must occur in order, with at most
    `gap` words of `hay` skipped between two matched words (the judge may drop a filler or a repeated word the cleaning missed),
    and at most one quoted word in QUOTE_MISS_EVERY may be missing from `hay` (a word the judge added: "the start date" for
    "start date"). Both are `norm_tokens`."""
    if not quote or not hay:
        return -1
    budget = len(quote) // QUOTE_MISS_EVERY
    for s in range(start, len(hay)):
        for k in range(min(budget, len(quote) - 1) + 1):      # the first k quoted words may be the added ones
            if hay[s] != quote[k]:
                continue
            pos, misses, ok = s, k, True
            for q in quote[k + 1:]:
                nxt = next((p for p in range(pos + 1, min(len(hay), pos + 2 + gap)) if hay[p] == q), None)
                if nxt is not None:
                    pos = nxt
                elif misses < budget:
                    misses += 1
                else:
                    ok = False
                    break
            if ok:
                return pos + 1
    return -1


def quote_in(hay: list[str], quote: list[str], gap: int = QUOTE_GAP) -> bool:
    return find_quote(hay, quote, 0, gap) >= 0


_ELLIPSIS = re.compile(r"\.{2,}|…")


def quote_parts(quote: str) -> list[list[str]]:
    """The parts of a quote that are checked: split at an ellipsis ("..." or "…"); a part of fewer than QUOTE_PART_MIN words
    is ignored unless it is the only part."""
    parts = [norm_tokens(p) for p in _ELLIPSIS.split(quote or "")]
    parts = [p for p in parts if p]
    if len(parts) == 1:
        return parts
    return [p for p in parts if len(p) >= QUOTE_PART_MIN]


def _overlap(a: list[str], b: list[str]) -> int:
    """The longest k with a[-k:] == b[:k]."""
    for k in range(min(len(a), len(b)), 0, -1):
        if a[-k:] == b[:k]:
            return k
    return 0


_NUDGE_LINE = re.compile(r"^\s*\**\s*NUDGE\s*:\s*(.*?)\s*$", re.IGNORECASE)
_PICK = re.compile(r"^\[?(n\d{3})\]?\s*\|\s*(.*)$", re.IGNORECASE)
_CLOSERS = {'"': '"', "“": "”\"", "'": "'’", "‘": "’'", "`": "`"}
_WHO_FIELD = re.compile(r"^\s*\|\s*[\[(<]?\s*(them|me)\s*[\])>]?\s*[.!]?\s*$", re.IGNORECASE)
_NEGATED = re.compile(r"\b(not|no|isn't|aren't|doesn't|none)\b", re.IGNORECASE)


@dataclass
class Verdict:
    """The K call's line, parsed. `id` None: no pick (`why` says: none, garbage, not_quotation, unclosed, negated)."""
    id: str | None
    quote: str | None = None
    who: str | None = None              # "them" | "me" as the judge stated it; None when the field is missing or other
    why: str = "none"


def parse_output(text: str) -> Verdict:
    """`NUDGE: <id> | "<quote>" | <them|me>` -> a pick; `NUDGE: none`, no NUDGE line or a malformed one -> no pick. Only the first
    NUDGE line counts. The text after the id must start as a quotation; the quote ends at the last matching closing mark before
    the who field. A line that says the moment is not happening (a negation after the quote) is none."""
    for ln in (text or "").splitlines():
        m = _NUDGE_LINE.match(ln)
        if not m:
            continue
        body = m.group(1)
        if re.match(r"^\[?none\b", body, re.IGNORECASE):
            return Verdict(None, why="none")
        p = _PICK.match(body)
        if not p:
            return Verdict(None, why="garbage")
        nid, rest = p.group(1).lower(), p.group(2).strip()
        if not rest or rest[0] not in _CLOSERS:
            return Verdict(None, why="not_quotation")
        after = rest[1:]
        bar = after.rfind("|")
        seg = after[:bar] if bar >= 0 else after
        ci = max(seg.rfind(c) for c in _CLOSERS[rest[0]])
        if ci < 0:
            return Verdict(None, why="unclosed")
        quote = seg[:ci].strip()
        trailing = seg[ci + 1:]
        if _NEGATED.search(trailing):
            return Verdict(None, quote=quote, why="negated")
        if not quote:
            return Verdict(None, why="not_quotation")
        w = _WHO_FIELD.match(after[bar:]) if bar >= 0 and not trailing.strip() else None
        return Verdict(nid, quote, w.group(1).lower() if w else None, "pick")
    return Verdict(None, why="garbage")


# --------------------------------------------------------------------------------------------- tracker
@dataclass
class Evaluation:
    """One stage-B request: what the K call is asked about, as it was when it was launched."""
    turn_id: str
    candidates: list[str]
    window: list[tuple[str, str]]        # (speaker, text) of merged utterances, oldest first
    reason: str                          # "keys" | "sweep" | "keys+sweep" | "catch_up"
    t0: float = 0.0                      # tracker clock at launch (set by `launched`)


@dataclass
class TurnResult:
    retired: list[str] = field(default_factory=list)    # nudges the money rule retired with this turn
    clear: list[str] = field(default_factory=list)      # of those, the ones on screen now: send `nudge_clear`
    evaluation: Evaluation | None = None                 # stage B is wanted for these candidates
    key_hits: list[str] = field(default_factory=list)   # candidates nominated by a key word
    new_words: int = 0                                   # words this turn added to the conversation (0: a repeat)


@dataclass
class Fire:
    nudge: Nudge
    turn_id: str
    quote: str
    speaker: str
    held: bool = False          # waiting for the floor (the floor guard): not shown until `NudgeTracker.release` says so


@dataclass
class _Utt:
    """Consecutive final turns of one speaker, merged: the recogniser sends growing and repeated rows ("we could try" then
    "we could try the second one"), so a row's words are appended only where they extend what is already there."""
    speaker: str
    words: list[str]
    norms: list[str]
    t_end: float | None
    counted: bool = False        # counted towards the sweep (once it holds SWEEP_MIN_WORDS words)


class NudgeTracker:
    def __init__(self, nudges: list[Nudge], clock: Callable[[], float] = time.monotonic, *, ttl_s: float = TTL_S,
                 cooldown_s: float = COOLDOWN_S, max_age_s: float = MAX_AGE_S, sweep_every: int = SWEEP_EVERY,
                 max_candidates: int = MAX_CANDIDATES, floor_s: float = 0.0, hold_max_s: float = HOLD_MAX_S) -> None:
        self.nudges = {n.id: n for n in nudges}
        self.floor_s = floor_s                   # the floor guard's continuation window; 0: off (a fire shows at once)
        self.held: Fire | None = None            # a fire waiting for the other side to finish (`release`)
        self.held_t0 = 0.0                      # its evaluation's launch time (for the held_s metric)
        self.held_since = 0.0                   # tracker clock when it was held (the hold ceiling)
        self.hold_max_s = hold_max_s
        self._held_prev_fire: float | None = None
        self.dropped: list[tuple[str, str, str]] = []   # (id, turn, why) of held fires dropped inside `judge`; the engine drains it
        self._floor = ""                         # who spoke last: "remote" (closed at `_remote_closed_at`) or "me"
        self._remote_closed_at: float | None = None
        self._money_ctx = ""                     # the last remote turn of MONEY_CTX_MIN_WORDS words or more
        self.armed: set[str] = set(self.nudges)
        self.fired: list[str] = []
        self.retired: set[str] = set()
        self.clock = clock
        self.t_start = clock()
        self.ttl_s, self.cooldown_s, self.max_age_s = ttl_s, cooldown_s, max_age_s
        self.sweep_every, self.max_candidates = sweep_every, max_candidates
        self.utts: list[_Utt] = []
        self._seen: set[str] = set()
        self.last_turn_id = ""
        self.last_remote_turn_id = ""
        self.finals_since_eval = 0               # utterances (speaker changes) since the last evaluation: the sweep counter
        self.audio_now: float | None = None
        self.last_fire_audio: float | None = None
        self.shown: dict[str, float] = {}        # id -> tracker clock when it was sent
        self.pending: list[str] | None = None    # candidates of evaluations skipped while a K call was in flight
        self._nominated: dict[str, int] = {}     # id -> evaluation count when last nominated (the sweep's rotation)
        self._evals = 0

    # ---- clocks
    def _audio(self) -> float:
        return self.audio_now if self.audio_now is not None else self.clock() - self.t_start

    def _note_audio(self, t: object) -> float | None:
        if isinstance(t, (int, float)) and not isinstance(t, bool):
            self.audio_now = float(t) if self.audio_now is None else max(self.audio_now, float(t))
            return float(t)
        return None

    def cooling(self) -> bool:
        """A nudge fired less than `cooldown_s` of audio ago: nothing can fire, so nothing is evaluated."""
        return self.last_fire_audio is not None and self._audio() - self.last_fire_audio < self.cooldown_s

    # ---- gates
    def _gates(self, n: Nudge, speaker: str | None = None) -> bool:
        if n.id not in self.armed:
            return False
        if self._audio() < n.after_s:
            return False
        if speaker is not None and n.who != "any" and WHO_SPEAKER[n.who] != speaker:
            return False
        return True

    def _money(self, text: str, speaker: str) -> tuple[list[str], list[str]]:
        """The `Until: number` rule for one final turn (`money_amounts`): a currency or k / m amount retires every such nudge;
        a scaled or bare amount retires only a nudge with money context, i.e. a money word or one of its own keys in this turn
        or in the last remote turn of MONEY_CTX_MIN_WORDS words or more (not simply the previous turn: a one-word turn can sit
        in between)."""
        retired, clear = [], []
        ctx = [text] + ([self._money_ctx] if self._money_ctx else [])
        if speaker == "remote" and len(words(text)) >= MONEY_CTX_MIN_WORDS:
            self._money_ctx = text
        kinds = {k for k, _ in money_amounts(text)}
        if not kinds:
            return retired, clear
        anyone = bool(kinds & {"currency", "km"}) or any(key_hits(MONEY_WORDS, t) for t in ctx)
        now = self.clock()
        for n in self.nudges.values():
            if n.until != "number" or n.id in self.retired:
                continue
            if not (anyone or any(key_hits(n.keys, t) for t in ctx)):
                continue
            self.retired.add(n.id)
            if n.id in self.armed:
                self.armed.discard(n.id)
                retired.append(n.id)
            elif n.id in self.shown and now - self.shown[n.id] < self.ttl_s:
                retired.append(n.id)
                clear.append(n.id)
                self.shown.pop(n.id, None)
        return retired, clear

    # ---- the conversation as merged utterances
    def _add(self, speaker: str, text: str, t: float | None) -> tuple[str, str, bool]:
        """Adds a row; returns (the text it added, that text plus up to 3 words before it for multi-word keys, whether a new
        utterance started). A row that only repeats what the utterance already holds adds nothing."""
        ws = clean_words(text)
        ns = [_norm_word(w) for w in ws]
        if not ws:
            return "", "", False
        u = self.utts[-1] if self.utts else None
        if u is not None and u.speaker == speaker:
            if t is not None:
                u.t_end = t if u.t_end is None else max(u.t_end, t)
            if contains_words(u.norms, ns):
                return "", "", False
            k = _overlap(u.norms, ns)
            u.words += ws[k:]
            u.norms += ns[k:]
            del u.words[:-UTT_MAX_WORDS], u.norms[:-UTT_MAX_WORDS]
            return " ".join(ws[k:]), " ".join(ws[max(0, k - 3):]), False
        self.utts.append(_Utt(speaker, list(ws), list(ns), t))
        del self.utts[:-30]
        return " ".join(ws), " ".join(ws), True

    def window(self) -> list[tuple[str, str]]:
        """The last WINDOW_TURNS utterances, or those that ended in the last WINDOW_S seconds of audio when that is more,
        capped at WINDOW_WORDS words (the oldest words go first)."""
        if not self.utts:
            return []
        k = max(0, len(self.utts) - WINDOW_TURNS)
        t_new = self.utts[-1].t_end
        if t_new is not None:
            while k > 0 and self.utts[k - 1].t_end is not None and t_new - self.utts[k - 1].t_end <= WINDOW_S:
                k -= 1
        out: list[tuple[str, str]] = []
        budget = WINDOW_WORDS
        for u in reversed(self.utts[k:]):
            if budget <= 0:
                break
            w = u.words[-budget:]
            budget -= len(w)
            out.append((u.speaker, " ".join(w)))
        out.reverse()
        return [(sp, t) for sp, t in out if t]

    # ---- input
    def observe(self, speaker: str, text: str, t_audio_end: object = None) -> list[str]:
        """A turn from before this process (history replay): it joins the window and the money rule, nothing is evaluated."""
        if speaker not in SPEAKERS:
            return []
        self._add(speaker, text, self._note_audio(t_audio_end))
        return self._money(text, speaker)[0]

    def on_turn(self, turn_id: str, speaker: str, text: str, t_audio_end: object = None,
                closed_by: str | None = None) -> TurnResult:
        """`closed_by`: the turn's `closed_by` (protocol TURN_CLOSED_BY), for the floor guard."""
        res = TurnResult()
        if speaker not in SPEAKERS or (turn_id and turn_id in self._seen):
            return res        # a repeated final of the same turn counts once
        if turn_id:
            self._seen.add(turn_id)
            self.last_turn_id = turn_id
            if speaker == "remote":
                self.last_remote_turn_id = turn_id
        self._note_floor(speaker, text, closed_by)
        t = self._note_audio(t_audio_end)
        res.retired, res.clear = self._money(text, speaker)
        added, joined, _ = self._add(speaker, text, t)
        u = self.utts[-1] if self.utts else None
        if u is not None and not u.counted and len(u.words) >= SWEEP_MIN_WORDS:
            u.counted = True
            self.finals_since_eval += 1
        res.new_words = len(added.split())
        if not added or self.cooling():
            return res
        hits = []
        for n in self.nudges.values():
            if self._gates(n, speaker):
                h = sum(1 for k in n.keys if key_hits((k,), joined if " " in k else added))
                if h:
                    hits.append((-h, n.id))
        cands = [nid for _, nid in sorted(hits)][: self.max_candidates]
        res.key_hits = list(cands)
        reason = "keys" if cands else ""
        if 0 < self.sweep_every <= self.finals_since_eval and len(cands) < self.max_candidates:
            rest = sorted((nid for nid in self.armed if nid not in cands and self._gates(self.nudges[nid])),
                          key=lambda nid: (self._nominated.get(nid, -1), nid))
            if rest:
                cands += rest[: self.max_candidates - len(cands)]
                reason = "keys+sweep" if reason else "sweep"
        if cands:
            res.evaluation = Evaluation(turn_id, cands, self.window(), reason)
        return res

    def defer(self, ev: Evaluation) -> None:
        """`ev` could not be launched (a K call is in flight): its candidates wait for one catch-up when that call returns."""
        old = [c for c in (self.pending or []) if c not in ev.candidates]
        self.pending = (list(ev.candidates) + old)[: self.max_candidates]

    def take_pending(self) -> Evaluation | None:
        """The catch-up evaluation over the window as it is now, or None (nothing pending, cooling down, or none still armed)."""
        cands, self.pending = self.pending, None
        if not cands or self.cooling():
            return None
        cands = [c for c in cands if self._gates(self.nudges[c])]
        return Evaluation(self.last_turn_id, cands, self.window(), "catch_up") if cands else None

    def launched(self, ev: Evaluation) -> None:
        """The K call for `ev` went out: the sweep counter starts again and the nominated nudges go to the back of the rotation."""
        self._evals += 1
        ev.t0 = self.clock()
        self.finals_since_eval = 0
        for nid in ev.candidates:
            self._nominated[nid] = self._evals

    def locate(self, window: list[tuple[str, str]], quote: str) -> tuple[str | None, str]:
        """(speaker of the utterance holding the quote, "") or (None, reason). Every checked part of the quote (`quote_parts`)
        must occur in the window in order; all of them in utterances of one speaker."""
        parts = quote_parts(quote)
        if not parts:
            return None, "quote_not_in_window"
        hays = [norm_tokens(t) for _, t in window]
        ui, ti = 0, 0
        speakers: set[str] = set()
        for part in parts:
            while ui < len(hays):
                end = find_quote(hays[ui], part, ti)
                if end >= 0:
                    speakers.add(window[ui][0])
                    ti = end
                    break
                ui, ti = ui + 1, 0
            else:
                return None, "quote_not_in_window"
        if len(speakers) != 1:
            return None, "who_mismatch"
        return speakers.pop(), ""

    def judge(self, ev: Evaluation, output: str, remote_open: bool = False) -> tuple[Fire | None, str, dict]:
        """(fire | None, reason, details) for the K call's output. A fire is already recorded (the nudge is spent). With the
        floor guard on, a fire from the other side's words while they may still be speaking comes back with `fire.held` (and
        `details["held"]`): not shown yet, `release` decides (`remote_open`: a remote utterance is open now).
        Reasons without a pick: none, garbage, not_quotation, unclosed, negated. Rejected picks: not_candidate, retired,
        not_armed, no_who (the who field is missing), quote_too_long, quote_not_in_window, who_mismatch (the stated speaker is
        not the one whose words hold the quote), who (the nudge's `Who` excludes that speaker), gates, stale, cooldown."""
        v = parse_output(output)
        info: dict = {"id": v.id, "quote": v.quote, "who": v.who}
        if v.id is None:
            return None, v.why, info
        nid, quote = v.id, v.quote or ""
        if nid not in ev.candidates:
            return None, "not_candidate", info
        n = self.nudges.get(nid)
        if n is None or nid not in self.armed:
            return None, "retired" if nid in self.retired else "not_armed", info
        if v.who is None:
            return None, "no_who", info
        if len(words(_ELLIPSIS.sub(" ", quote))) > QUOTE_MAX_WORDS:
            return None, "quote_too_long", info
        where, why = self.locate(ev.window, quote)
        if where is None:
            return None, why, info
        if WHO_SPEAKER[v.who] != where:
            return None, "who_mismatch", info
        if n.who != "any" and WHO_SPEAKER[n.who] != where:
            return None, "who", info
        if not self._gates(n):
            return None, "gates", info
        age = self.clock() - ev.t0
        info["age_s"] = round(age, 3)
        if age > self.max_age_s:
            return None, "stale", info
        if self.cooling():
            return None, "cooldown", info
        if self.held is not None:              # a newer nudge fires: the one waiting for the floor is dropped
            self.dropped.append((self.held.nudge.id, self.held.turn_id, "superseded"))
            self._unhold()
        prev = self.last_fire_audio
        self.armed.discard(nid)
        self.fired.append(nid)
        self.last_fire_audio = self._audio()
        fire = Fire(n, ev.turn_id, quote, where)
        if where == "remote" and not self.floor_free(remote_open):
            # the other side's words fired it and they may still be explaining: it waits for the floor (`release`). It counts
            # as a fire for the cooldown meanwhile; dropped, it is armed again and the cooldown undone.
            fire.held = info["held"] = True
            self.held, self.held_t0, self.held_since, self._held_prev_fire = fire, ev.t0, self.clock(), prev
            return fire, "fired", info
        self.shown[nid] = self.clock()
        return fire, "fired", info

    # ---- the floor guard
    def _note_floor(self, speaker: str, text: str, closed_by: str | None) -> None:
        if speaker == "remote":
            if closed_by in ("me", "me_hold"):          # Swift closed it because the owner started to speak
                self._floor, self._remote_closed_at = "me", None
            else:
                self._floor, self._remote_closed_at = "remote", self.clock()
        elif speaker == "me" and len(norm_tokens(text)) >= FLOOR_MIN_WORDS:   # a backchannel does not take the floor
            self._floor, self._remote_closed_at = "me", None

    def floor_free(self, remote_open: bool = False) -> bool:
        """May a nudge fired by the other side's words show now? Always with the guard off (`floor_s` 0). Otherwise not while a
        remote utterance is open (`remote_open`, from the engine's partials), and not within `floor_s` of the last remote
        turn's close unless the owner has taken the floor since."""
        if self.floor_s <= 0:
            return True
        if remote_open:
            return False
        if self._floor == "remote" and self._remote_closed_at is not None:
            return self.clock() - self._remote_closed_at >= self.floor_s
        return True

    def _unhold(self) -> None:
        h, self.held = self.held, None
        if h is None:
            return
        nid = h.nudge.id
        if nid in self.fired:
            self.fired.remove(nid)
        if nid not in self.retired:
            self.armed.add(nid)
        self.last_fire_audio = self._held_prev_fire

    def release(self, remote_open: bool = False) -> tuple[Fire | None, str]:
        """The held fire's fate now: (fire, "released") shows it (its `turn_id` becomes the newest remote turn, so the card
        of the utterance that freed the floor keeps it on screen instead of taking it down); (fire, "retired" | "stale") drops it (the money rule retired it, or it has been
        held longer than `hold_max_s`; `max_age_s` only bounds the judge call, not the hold); (None, "holding") or (None, "") when nothing is held."""
        h = self.held
        if h is None:
            return None, ""
        if h.nudge.id in self.retired:
            self._unhold()
            return h, "retired"
        if self.clock() - self.held_since > self.hold_max_s:
            self._unhold()
            return h, "stale"
        if not self.floor_free(remote_open):
            return None, "holding"
        self.held, h.held = None, False
        self.shown[h.nudge.id] = self.clock()
        if self.last_remote_turn_id:
            h.turn_id = self.last_remote_turn_id
        return h, "released"


# --------------------------------------------------------------------------------------------- fakes
_CAND = re.compile(r"^\[(n\d{3})\] When: ", re.MULTILINE)
WINDOW_HEADER = "LATEST TURNS (only these count):"
WINDOW_END = "END OF LATEST TURNS"


def fake_judge_line(tail: str) -> str:
    """A K answer for fake transports (tests, eval arm A): the first candidate, quoting the last words of the newest window
    turn and naming its speaker. Not a model of the judge's judgement: it only exercises the plumbing."""
    cands = _CAND.findall(tail or "")
    lines = (tail or "").splitlines()
    try:
        win = lines[lines.index(WINDOW_HEADER) + 1: lines.index(WINDOW_END)]
    except ValueError:
        return "NUDGE: none"
    win = [ln for ln in win if ln.strip()]
    if not cands or not win:
        return "NUDGE: none"
    m = re.match(r"^\[([^\]]*)\]\s*(.*)$", win[-1])
    if not m:
        return "NUDGE: none"
    who = "them" if m.group(1) == "Other side" else "me"
    w = m.group(2).split()[-6:]
    return f'NUDGE: {cands[0]} | "{" ".join(w)}" | {who}' if w else "NUDGE: none"
