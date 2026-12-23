"""The me layer at run time (docs/specs/2026-10-16-verse-anytime-calls-design.md 2.2).

`prep/me.py` builds the files; this module reads them for a session:

- `load_me(spec)`: `me.md` (the core), its meta, the NUMBERS facts, the library chunks and, when they match the embedding
  model, their vectors. `None` when `me.md` is missing (the session then runs without the layer, with a `me_missing` notice).
- `MeLayer.about_block(pack)`: the ABOUT <OWNER> system block. A pure function of the files and of whether the pack has a
  style guide of its own, so every request of a session, and every session started with the same files, shares its bytes.
- the identity card: the basics about him (languages, home city, job, ...) that only he writes, as `Label: value` lines in WHO I AM.
  They lead the ABOUT block; `missing_identity(core)` names the required ones he has not given.
- `MeLayer.for_call(call_type)`: the part of the layer that this kind of call may read (runtime/call.py `LOADS`). What he wants next
  and what he earns is in no request but an interview's.
- `conflicts(me_facts, pack)`: me NUMBERS that disagree with the pack's FACTS (the pack wins; this only reports).
- `LibraryPath`: retrieval of the top chunks for a remote turn on the brain's embedding thread. It never blocks the loop
  and never delays F; D may wait a few ms for the result on the final text.
- `.emb` codec: float16 vectors keyed by the embedding model's sha256 (the file is written by `prep/me.py`).
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import os
import re
import struct
import time
from dataclasses import dataclass, field, replace
from operator import mul
from pathlib import Path
from typing import Callable

from ..owner import OWNER
from ..prep.sources import numbers_in
from ..prep.voice import load_voice
from .call import LOADS
from .embed import PREFIX, EmbedPath, EmbedUnavailable, Embedder, unit
from .prompt import PRIORITIES_HEADING, pack_has_style_guide, render_about_block

log = logging.getLogger("verse.runtime.me")

FACT_KINDS = ("number", "date", "name")


# ---------------------------------------------------------------- data
@dataclass(frozen=True)
class Chunk:
    id: str
    ref: str          # "vault:300-Projects/X/X.md" | "file:NAME.md": what a pack snippet of the same source would carry
    source: str       # short name shown in the tail
    heading: str
    text: str


@dataclass(frozen=True)
class Hit:
    chunk: Chunk
    score: float


@dataclass
class MeLayer:
    core: str
    voice: str | None
    tokens: int
    built_at: str
    facts: list[dict] = field(default_factory=list)
    chunks: list[Chunk] = field(default_factory=list)
    emb_path: Path | None = None
    work: str = ""               # work.md

    def about_block(self, pack: str) -> str:
        """ABOUT <OWNER>: the identity card, then his notes (<OWNER>'S NOTES) under PRIORITIES, then the rest of the core. The
        STYLE GUIDE (voice.md) goes in only when the pack has none."""
        return render_about_block(priorities_first(self.core), None if pack_has_style_guide(pack) else self.voice)

    def for_call(self, call_type: str | None) -> "MeLayer":
        """The layer as a call of this type reads it; an interview reads all of it but the work notes."""
        loads = LOADS[call_type]
        if loads.wishes:
            return replace(self, work="")
        if loads.career:
            core = without_wishes(self.core)
            return replace(self, core=core, tokens=max(1, len(core) // 4), chunks=[], work="",
                           facts=[f for f in self.facts if not is_private(str(f.get("text", "")))])
        core = identity_only(self.core)
        if loads.work and self.work:
            core += "\n" + WORK_HEADING + "\n" + self.work + "\n"
        return replace(self, core=core, tokens=max(1, len(core) // 4), chunks=[], facts=[], work=self.work if loads.work else "")

    def info(self) -> dict:
        return {"tokens": self.tokens, "built_at": self.built_at}


_NOTES_HEADING = OWNER.notes_heading.casefold()
_WHO_HEADING = "who i am"

# The identity card, in the order it is shown (Swift: `IdentityField` in MeModel.swift, the same labels in the same order). Pay and
# prices are not in it on purpose: the card goes into every call, also one with his employer. They belong in LOOKING FOR.
IDENTITY_LABELS = ("Name", "Home city", "Citizenship", "Languages", "Current job", "Team", "Team size", "In this job since", "Studies",
                   "Experience", "Contract", "Countries visited")
_IDENTITY_NAMES = frozenset(x.casefold() for x in IDENTITY_LABELS)
REQUIRED_IDENTITY = ("Home city", "Languages", "Current job", "Studies", "Experience")
IDENTITY_HEADING = "IDENTITY (he confirmed these himself; when another line of this profile differs, these are right)"
_UNKNOWN = frozenset({"", "-", "?", "unknown", "tbd"})
_LINE_ID = re.compile(r"^\[m\d{3}\]\s*")


def identity_entry(line: str) -> tuple[str, str] | None:
    """(label, value) of an identity line, `[m084] Languages: ... | <owner tag>:2026-10-16`; None for any other line of WHO I AM. Only a
    line he wrote counts (his source tag, or no source at all), so a generated line never passes for one he confirmed. A value
    that says it is not known is ""."""
    body, bar, src = _LINE_ID.sub("", line.strip()).rpartition(" | ")
    if not bar:
        body = src
    elif src.strip().split(":")[0] != OWNER.source_tag:
        return None
    label, colon, value = body.partition(":")
    name = next((x for x in IDENTITY_LABELS if x.casefold() == label.strip().casefold()), None)
    if not colon or name is None:
        return None
    value = value.strip()
    return name, "" if value.casefold() in _UNKNOWN else value


def _who_lines(core: str) -> list[str]:
    out, in_who = [], False
    for ln in core.splitlines():
        s = ln.strip()
        if s.startswith("## "):
            in_who = s[3:].strip().casefold() == _WHO_HEADING
        elif in_who and s:
            out.append(s)
    return out


def missing_identity(core: str) -> list[str]:
    """The required identity labels `me.md` has no value for. They are reported, never guessed."""
    have = {e[0] for e in map(identity_entry, _who_lines(core)) if e and e[1]}
    return [x for x in REQUIRED_IDENTITY if x not in have]


def priorities_first(core: str) -> str:
    """`me.md` in the order a call reads it: the identity card, then the lines of `## <OWNER>'S NOTES` under the PRIORITIES heading,
    then the rest (each line appears once; an identity line without a value is left out). A pure function of `core`: the same
    text gives the same bytes. A core with neither comes back untouched."""
    identity: list[tuple[int, str]] = []
    notes: list[str] = []
    rest: list[str] = []
    found = False
    section = ""
    for ln in core.splitlines():
        s = ln.strip()
        if s.startswith("## "):
            section = s[3:].strip().casefold()
            if section == _NOTES_HEADING:
                continue
        elif section == _NOTES_HEADING:
            if s:
                notes.append(s)
            continue
        elif section == _WHO_HEADING and (e := identity_entry(s)) is not None:
            found = True
            if e[1]:
                identity.append((IDENTITY_LABELS.index(e[0]), s))
            continue
        rest.append(ln)
    if not notes and not found:
        return core
    parts = []
    if identity:
        parts.append(IDENTITY_HEADING + "\n" + "\n".join(s for _, s in sorted(identity, key=lambda x: x[0])))
    if notes:
        parts.append(PRIORITIES_HEADING + "\n" + "\n".join(notes))
    return "\n\n".join([*parts, "\n".join(rest).strip()]) + "\n"


WORK_FILE = "work.md"
WORK_CHARS = 8000        # about two pages
WORK_HEADING = OWNER.fill("WORK NOTES (written by {owner}: people, what he owns, current work; the meeting pack wins when they differ)")

# An amount as money is written (55k, 55 bin, 55.000, 55 000, 55000), but not a year. A currency may stand right against it (EUR55000, 55kEUR).
_CODE = r"(?:eur|euros?|usd|dollars?|chf|francs?|gbp|pounds?|tl|(?-i:TRY)|lir[ae]|avro)(?![^\W\d_])"
_AMOUNT = rf"\d[\d.,]*\s?(?:k|bin|mila|thousand)(?:\b|(?={_CODE}))|(?<!\d)\d{{1,3}}(?:[.,'’\s]\d{{3}})+(?!\d)|(?<!\d)(?!(?:19|20)\d\d(?!\d))\d{{4,}}"
_CURRENCY = rf"[€$£₺]|(?<![^\W\d_]){_CODE}"
_PERIOD = r"al mese|all['’]anno|annu[oi]|mensil[ei]|ayl[ıi]k|y[ıi]ll[ıi]k|ayda|y[ıi]lda"
_BY_DAY = r"giornalier[oaie]|orari[oae]?|günlük|günlüğü|günde|saatlik|saati|saatte|haftalık|(?:dai|hour|week|month|year|annual)ly"
# What he earns or asks for, and where else he applies, in the three languages he writes in: for the lines that stand outside LOOKING FOR
# all the same. Used only to leave text out, so a line too many is the cheap mistake.
_WISH = re.compile(
    r"\b(?:salar(?:y|ies)|pay(?:s|check|cheque|slip)?|(?:under|over)?paid|compensation|remuneration|wages?|earnings|stipend\w*|gross|"
    r"(?:day|daily|hour|hourly|month|monthly|annual|yearly|freelance)(?:ly)? rates?|rate card|"
    r"RAL|retribuzion[ei]|compens[oi]|lord[oaie]|nett[oaie]|maaş\w*|ücret\w*|brüt\w*|"
    r"interview\w*|recruit\w*|job (?:search|hunt|offers?|applications?)|offer letter|appl(?:y|ied|ying) (?:for|to|at)|hiring|"
    r"notice period|relocat\w*|colloqui\w*|candidatur\w*|preavviso|mülakat\w*|başvur\w*|iş aray\w*|ihbar süre\w*)\b"
    r"|\b(?:ask|want|expect|offer|target|range|floor|minimum|said|named)\w*\b[^.\n]{0,40}\b\d{2,3}(?:[.,]\d{3}\b|\s?k\b)"
    r"|\bearn(?:s|ed|ing)?\b[^.\n]{0,40}\d"
    rf"|\b(?:made|guadagn\w+|percep\w+|kazan\w+)\b[^.\n]{{0,20}}(?:{_AMOUNT})|(?:{_AMOUNT})[^.\n]{{0,20}}\bkazan\w+"
    rf"|(?:{_AMOUNT})\s?(?:{_CURRENCY})?\s*(?:/|\bal |\ball['’]\s?)\s*(?:mese|anno|ay|yıl)\b"
    rf"|(?:{_AMOUNT})\s?(?:{_CURRENCY})?\s*(?:{_PERIOD})\b"
    rf"|\b(?:{_PERIOD})\s+(?:{_CURRENCY})?\s?(?:{_AMOUNT})\s*(?:{_CURRENCY}|$|[|,;.)])"
    r"|(?:[€$£]|\b(?:eur|euros?|usd|chf|gbp)\b)\s?\d[\d.,]*\s?k?\s*(?:/|an? |per )\s*(?:year|month|day|hour|annum)"
    r"|\d\s?k?\s?(?:[€$£]|euros?\b|eur\b|usd\b|chf\b|gbp\b)?\s*(?:/|\ban? |\bper )\s*(?:year|month|day|hour|annum)\b"
    # a rate by the day or the hour, with the currency on either side, also right against the number (430€ al giorno, EUR95/ora)
    rf"|\d\s?k?\s?(?:{_CURRENCY})?\s*(?:/\s?|\ba |\bal |\ball['’]\s?)(?:giorno|ora|giornata|gün|saat|h|hr)\b"
    rf"|\d\s?k?\s?(?:{_CURRENCY})\s*(?:{_BY_DAY}|(?:an? |per |/\s?)(?:year|month|week|day|hour|annum))\b"
    rf"|(?:{_CURRENCY})\s?\d[\d.,]*\s?k?\s*(?:{_BY_DAY})\b"
    rf"|\b(?:{_BY_DAY})\s+(?:{_CURRENCY})\s?\d"
    rf"|\b(?:{_BY_DAY})\s+\d[\d.,]*\s?k?\s*(?:{_CURRENCY}|$|[|,;.)])",
    re.IGNORECASE)


def is_wish(text: str) -> bool:
    """The text is about his pay or about a job he looks for."""
    return _WISH.search(text) is not None


# "8 yıllık" and "12 aylık" are lengths of time: a Turkish period word counts after three digits or more. Next to one of the words of _PAID
# also a figure that could be a year is pay ("2000 net").
_PAID = (r"(?:(?<![.\w])net|gross|pm|(?:month|week|dai|hour|year|annual)ly|annual|(?:an? |per |/\s?)(?:month|week|day|hour|year|annum)|"
         r"(?:al |/\s?)giorno|(?:all['’]|/\s?)ora|giornalier[oi]|orari[oa]|günlük|saatlik|haftalık)\b")
_MONEY = re.compile(rf"{_AMOUNT}|{_CURRENCY}|\d{{3,}}\s*(?:{_PERIOD})\b|\b(?:{_PERIOD})\s+\d|\d{{3}}[^\d\n]{{0,20}}{_PAID}|\b{_PAID}[^\d\n]{{0,20}}\d{{3}}"
                    r"|\d\s*(?:al (?:mese|giorno)|all['’](?:anno|ora)|annu[oi]|mensili|"
                    r"/\s?(?:mese|anno|giorno|ora|ay|yıl|gün|saat|month|mo|year|yr|day|hour|h))\b"
                    r"|\b(?:günlük|saatlik|haftada)\s+\d|\d\s*(?:p\.\s?a\.|(?:hour|dai|week|month|year)ly\b|orari[oae]?\b|a settimana\b)", re.IGNORECASE)
# Contract and Current job are where pay gets written, so there every digit counts, except those of a year that is written as one ("since 2018").
_PAY_LABELS = frozenset({"contract", "current job"})
# Numbers in words count too, and so does a rate without a number.
_ANY_NUMBER = re.compile(
    r"\d|\b(?:twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|grand|million|yirmi|otuz|k[ıi]rk|elli|altm[ıi]ş|yetmiş|seksen|doksan)\b|\w*(?:mila|mille|cento|milione)\b"
    r"|\w*(?:venti|trenta|quaranta|cinquanta|sessanta|settanta|ottanta|novanta)\w*"
    r"|\b(?:(?:on|yirmi|otuz|k[ıi]rk|elli|altm[ıi]ş|yetmiş|seksen|doksan|bir|iki|üç|dört|beş|altı|yedi|sekiz|dokuz|yüz)*(?:bin|yüz))(?:e|i|den|lik)?\b"
    rf"|\b(?:{_PERIOD}|a month|a year|per (?:month|year|hour|day)|p\.\s?a\.|gross|(?<!\.)net|lord[oi]|nett[oi]|brüt)(?!\w)", re.IGNORECASE)
_YEAR = re.compile(r"\b(?:since|until|dal)\s+(?:[^\W\d_]+\s+)?(?:19|20)\d\d(?![\w./-]*\d)|(?<![\w./-])(?:19|20)\d\d['’]?[^\W\d_]*\s+beri\b", re.IGNORECASE)


def is_private(line: str) -> bool:
    """A line of the profile that only an interview reads. The identity card goes into every call, so there anything that looks like money
    counts, whoever wrote the line; losing a harmless value is the cheap mistake."""
    body = _LINE_ID.sub("", line.strip())
    label, _, value = (body.rpartition(" | ")[0] or body).partition(":")
    name = label.strip().casefold()
    if is_wish(line) or (name in _IDENTITY_NAMES and _MONEY.search(value)):
        return True
    return name in _PAY_LABELS and _ANY_NUMBER.search(_YEAR.sub(" ", value)) is not None


def without_wishes(core: str) -> str:
    """The career profile without the LOOKING FOR section and without any other line about pay or applications."""
    out, skip = [], False
    for ln in core.splitlines():
        if ln.strip().startswith("## "):
            skip = ln.strip()[3:].strip().casefold() == "looking for"
        if not skip and not is_private(ln):
            out.append(ln)
    return "\n".join(out).strip() + "\n"


def identity_only(core: str) -> str:
    """The identity card alone, in the form a call reads it. Without a card: his name, never a line of the career profile."""
    lines = [(e[0], s) for s in _who_lines(core) if (e := identity_entry(s)) and e[1] and not is_private(s)]
    lines.sort(key=lambda x: IDENTITY_LABELS.index(x[0]))
    return IDENTITY_HEADING + "\n" + ("\n".join(s for _, s in lines) or f"Name: {OWNER.display_name}") + "\n"


def read_work_notes(path: Path) -> str:
    """`work.md` without its comments, cut at a whole line; "" while he has none."""
    try:
        text = re.sub(r"<!--.*?-->", "", path.read_text(encoding="utf-8"), flags=re.S).strip()
    except (OSError, UnicodeDecodeError):
        return ""
    if len(text) > WORK_CHARS:
        log.warning("%s is longer than %d characters; the rest is left out", WORK_FILE, WORK_CHARS)
        text = text[:WORK_CHARS].rsplit("\n", 1)[0].rstrip()
    return text


def _read_jsonl(p: Path | None) -> list[dict]:
    if p is None or not p.is_file():
        return []
    out = []
    try:
        lines = p.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError):
        return []                      # unreadable or not UTF-8: the same as a missing file, the layer goes on without it
    for ln in lines:
        if ln.strip():
            try:
                rec = json.loads(ln)
            except json.JSONDecodeError:
                continue
            if isinstance(rec, dict):
                out.append(rec)
    return out


def load_me(spec: object) -> MeLayer | None:
    """Read the layer named by `start.me` ({core, library, facts}). None when there is no usable core file."""
    if not isinstance(spec, dict) or not isinstance(spec.get("core"), str):
        return None
    core_p = Path(spec["core"]).expanduser()
    try:
        core = core_p.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None
    if not core.strip():
        return None
    meta: dict = {}
    try:
        loaded = json.loads(core_p.with_name("me.meta.json").read_text(encoding="utf-8"))
        if isinstance(loaded, dict):
            meta = loaded
    except (OSError, json.JSONDecodeError, UnicodeDecodeError):
        pass
    try:
        voice = load_voice(core_p.with_name("voice.md"))
    except Exception:  # noqa: BLE001 - an unreadable voice file must not take the layer down
        voice = None
    lib_p = Path(spec["library"]).expanduser() if isinstance(spec.get("library"), str) else None
    facts_p = Path(spec["facts"]).expanduser() if isinstance(spec.get("facts"), str) else None
    chunks = [Chunk(str(r["id"]), str(r.get("ref", "")), str(r.get("source", "")), str(r.get("heading", "")),
                    str(r.get("text", ""))) for r in _read_jsonl(lib_p) if r.get("id") and r.get("text")]
    tokens = meta.get("tokens")
    return MeLayer(core=core, voice=voice, tokens=int(tokens) if isinstance(tokens, int) else max(1, len(core) // 4),
                   built_at=str(meta.get("built_at") or ""), facts=_read_jsonl(facts_p), chunks=chunks,
                   emb_path=lib_p.with_suffix(".emb") if lib_p is not None else None, work=read_work_notes(core_p.with_name(WORK_FILE)))


# ---------------------------------------------------------------- conflicts with the pack
_STOP = frozenset("""the and for with from that this have has had was were are been into about over per each than then
their there they them your you our out any all but not can did does how why who what when where which will would
should could also just more most much only other some such very""".split())
_WORD = re.compile(r"[\w']+", re.UNICODE)
_PACK_FACT = re.compile(r"^\[(f\d+)\]\s+(\w+)\s+\|\s+(.*?)\s+\|\s+(.*?)\s+\|\s+.*$")


# Contraction and possessive endings folded off before the stopword check ("that's" -> "that", a stopword; "client's" ->
# "client"). Without it "that's" stayed a content word of its own ("that'" after the plural fold).
_CONTRACTION = re.compile(r"(?:'s|'re|'ve|'ll|'d|'m|n't)$")


def content_words(text: str) -> set[str]:
    out = set()
    for w in _WORD.findall(text.lower()):
        w = _CONTRACTION.sub("", w).strip("'")
        if len(w) < 3 or w in _STOP or w.isdigit():
            continue
        if len(w) > 4 and w.endswith("s") and not w.endswith("ss"):
            w = w[:-1]
        out.add(w)
    return out


def jaccard(a: set[str], b: set[str]) -> float:
    return len(a & b) / len(a | b) if a and b else 0.0


def pack_number_facts(pack: str) -> list[dict]:
    """The pack's `[fNNN] number | text | value | ref` lines. A fact marked as conflicting in its sources has no value
    field and is skipped: the pack already says it does not know."""
    out = []
    for ln in pack.splitlines():
        m = _PACK_FACT.match(ln.strip())
        if m and m.group(2) == "number":
            out.append({"id": m.group(1), "text": m.group(3), "value": m.group(4)})
    return out


def conflicts(me_facts: list[dict], pack: str, min_jaccard: float = 0.5) -> list[dict]:
    """Pairs (me NUMBERS fact, pack FACT) whose labels share >= `min_jaccard` of their content words (Jaccard) while their
    numbers differ. Each me fact reports its best-matching pack fact once."""
    pfacts = pack_number_facts(pack)
    if not pfacts:
        return []
    pw = [(f, content_words(f["text"]), numbers_in(str(f["value"]))) for f in pfacts]
    items = []
    for mf in me_facts:
        if mf.get("kind") != "number":
            continue
        mw, mn = content_words(str(mf.get("text", ""))), numbers_in(str(mf.get("value", "")))
        if not mw or not mn:
            continue
        best = None
        for f, fw, fn in pw:
            j = jaccard(mw, fw)
            if j >= min_jaccard and fn and fn != mn and (best is None or j > best[0]):
                best = (j, f)
        if best is not None:
            items.append({"me": mf["id"], "pack": best[1]["id"], "topic": best[1]["text"]})
    return items


# ---------------------------------------------------------------- .emb codec
def model_sha(path: str | os.PathLike) -> str | None:
    """sha256 of the embedding model file, or None when there is no such file. Memoised by (path, size, mtime)."""
    p = Path(path).expanduser()
    try:
        st = p.stat()
    except OSError:
        return None
    key = (str(p), st.st_size, st.st_mtime_ns)
    hit = _SHA_CACHE.get(key)
    if hit is None:
        h = hashlib.sha256()
        with p.open("rb") as f:
            for blk in iter(lambda: f.read(1 << 20), b""):
                h.update(blk)
        hit = _SHA_CACHE[key] = h.hexdigest()
    return hit


_SHA_CACHE: dict[tuple, str] = {}


def write_emb(path: Path, ids: list[str], vecs: list[list[float]], sha: str) -> None:
    """Header line (JSON: model sha, dim, chunk ids in order) + the unit vectors as little-endian float16."""
    dim = len(vecs[0]) if vecs else 0
    head = json.dumps({"model_sha": sha, "dim": dim, "ids": ids}, separators=(",", ":"))
    body = b"".join(struct.pack(f"<{dim}e", *v) for v in vecs)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_bytes(head.encode("utf-8") + b"\n" + body)
    tmp.replace(path)


def read_emb(path: Path | None, sha: str | None) -> dict[str, list[float]] | None:
    """chunk id -> unit vector, or None when the file is missing, damaged or was made with another model (`sha`)."""
    if path is None or sha is None or not path.is_file():
        return None
    try:
        raw = path.read_bytes()
        nl = raw.index(b"\n")
        head = json.loads(raw[:nl].decode("utf-8"))
        if head.get("model_sha") != sha:
            return None
        dim, ids = int(head["dim"]), list(head["ids"])
        body = raw[nl + 1:]
        if dim <= 0 or len(body) != len(ids) * dim * 2:
            return None
        out = {}
        for i, cid in enumerate(ids):
            out[cid] = unit(list(struct.unpack_from(f"<{dim}e", body, i * dim * 2)))
        return out
    except (OSError, ValueError, KeyError, struct.error, UnicodeDecodeError):
        return None


# ---------------------------------------------------------------- retrieval on the embedding thread
@dataclass
class LibJob:
    turn_id: str
    text: str
    queued: float
    final: bool = False


class LibraryPath:
    """Top-k chunks of the library for a remote turn. Rides the brain's embedding thread (`EmbedPath.run_job`), one query at a
    time, newest first: while one runs, a newer queued job replaces an older one. `on_result(job, hits, ms, wait_ms)` runs
    on the event loop. Without an embedder, or when the model fails, the path stays off and the core is all there is."""

    def __init__(self, layer: MeLayer, embed: EmbedPath, spawn: Callable, model_path: str,
                 on_result: Callable[[LibJob, list[Hit], float, float], None], metric: Callable[..., None],
                 *, floor: float, k: int, batch: int = 16) -> None:
        self.layer = layer
        self.embed = embed
        self._spawn = spawn
        self._model_path = model_path
        self._on_result = on_result
        self._metric = metric
        self.floor = floor
        self.k = k
        self.batch = batch
        self.state = "off"       # off | loading | ready | unavailable
        self.vecs: dict[str, list[float]] = {}
        self._pending: LibJob | None = None
        self._busy = False

    @property
    def ready(self) -> bool:
        return self.state == "ready"

    def start(self) -> None:
        if not self.layer.chunks or self.state != "off":
            return
        self.state = "loading"
        self._spawn(self._load())

    async def _load(self) -> None:
        t0 = time.perf_counter()
        try:
            sha = await self.embed.run_job(lambda e: model_sha(self._model_path))
            vecs = read_emb(self.layer.emb_path, sha) or {}
            missing = [c for c in self.layer.chunks if c.id not in vecs]
            for i in range(0, len(missing), self.batch):
                part = missing[i:i + self.batch]
                got = await self.embed.run_job(lambda e, part=part: [unit(e.embed(PREFIX + c.text)) for c in part])
                vecs.update({c.id: v for c, v in zip(part, got)})   # type: ignore[arg-type]
        except Exception as e:  # noqa: BLE001 - EmbedUnavailable or anything the engine throws: the layer's core still works
            self.state = "unavailable"
            self._pending = None
            self._metric("", "me_library_unavailable", reason=f"{type(e).__name__}: {e}"[:160])
            return
        self.vecs = vecs
        self.state = "ready"
        self._metric("", "me_library_ready", chunks=len(self.layer.chunks), embedded_now=len(missing),
                     ms=round((time.perf_counter() - t0) * 1000, 1))
        self._kick()

    def submit(self, turn_id: str, text: str, final: bool = False) -> bool:
        """Queue a query (a queued, not yet started one is replaced). False when the path cannot serve it."""
        if self.state not in ("loading", "ready"):
            return False
        self._pending = LibJob(turn_id, text, time.perf_counter(), final)
        self._kick()
        return True

    def _kick(self) -> None:
        if self._busy or self._pending is None or not self.ready:
            return
        self._busy = True
        self._spawn(self._drain())

    def _query(self, e: Embedder, job: LibJob) -> tuple[list[Hit], float, float]:
        t0 = time.perf_counter()
        qv = unit(e.embed(PREFIX + job.text.strip()))
        scored = []
        for c in self.layer.chunks:
            v = self.vecs.get(c.id)
            if v is not None:
                scored.append((sum(map(mul, qv, v)), c))
        scored.sort(key=lambda x: -x[0])
        hits = [Hit(c, s) for s, c in scored[:self.k] if s >= self.floor]
        return hits, (time.perf_counter() - t0) * 1000, (t0 - job.queued) * 1000

    async def _drain(self) -> None:
        try:
            while self._pending is not None and self.ready:
                job, self._pending = self._pending, None
                try:
                    hits, ms, wait_ms = await self.embed.run_job(lambda e, job=job: self._query(e, job))   # type: ignore[misc]
                except Exception as e:  # noqa: BLE001
                    self.state = "unavailable"
                    self._metric("", "me_library_unavailable", reason=f"{type(e).__name__}: {e}"[:160])
                    return
                self._on_result(job, hits, ms, wait_ms)
        finally:
            self._busy = False


# ---------------------------------------------------------------- which hits go into a tail
_SNIPPET_REF = re.compile(r"^\[s\d+\]\s+(.*?)\s+\|", re.M)      # a ref may hold spaces: up to the first " | "


def pack_snippet_refs(pack: str) -> set[str]:
    return {m.group(1).lower() for m in _SNIPPET_REF.finditer(pack)}


def _same_source(chunk_ref: str, snippet_ref: str) -> bool:
    a, b = chunk_ref.lower(), snippet_ref.lower()
    if a == b:
        return True
    ta, tb = a.split(":", 1)[-1], b.split(":", 1)[-1]
    return bool(ta) and bool(tb) and (ta.endswith(tb) or tb.endswith(ta))


def select_hits(hits: list[Hit], snippet_refs: set[str], limit: int, max_chars: int) -> list[Hit]:
    """The hits that go into one tail: skip chunks whose source the pack already carries as a snippet, keep `limit` at most
    and stay inside `max_chars` of text (about a quarter of that in tokens)."""
    out, used = [], 0
    for h in hits:
        if any(_same_source(h.chunk.ref, r) for r in snippet_refs):
            continue
        if len(out) >= limit or (out and used + len(h.chunk.text) > max_chars):
            break
        out.append(h)
        used += len(h.chunk.text)
    return out
