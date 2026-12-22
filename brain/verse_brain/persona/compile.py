"""Compile the persona into the files an unprepared call loads, and the one-time import of the hand-built general prep.

ONE mechanism (owner decision 4, 24 Nov 2026). The persona is the single source of truth; the general prep folder
(`sessions/general-core`) is read once by `read_general_core` and never written. Its records become seed entries of the persona
(`import_seed` in store.py), owner-confirmed and marked with their origin, and its STYLE GUIDE section becomes `Style guide.md`
in the persona folder. From then on `compile_persona` writes a session-shaped folder with exactly the files Swift's
`GeneralPrep.seed` copies into an adhoc session and the runtime already reads:

  pack.md          prep/pack.py `render_pack` (FACTS, GLOSSARY, ANSWER BANK), trimmed by `fit_pack` to its cap, then the style
                   guide (never trimmed)
  bank.jsonl       the better answers of the after-call review first (review.py; one per question: the owner's edit, then a
                   card he marked GOOD, then his own strong wording, then an improved answer, newer first inside a rank; each
                   names its origin and date in `origin` and `improved_at`), then the seed's answers (owner edits applied) and the
                   learned answers, renumbered b001.. in that order. An older entry for a question a better answer holds
                   (store.py `same_question` over the question and its paraphrases) is left out, and its wordings join the
                   better answer's paraphrases, so the matcher still finds it however the question is asked
  facts.jsonl      the seed's facts and every learned claim with a number, renumbered f001..
  glossary.jsonl   the seed's glossary
  snippets.jsonl   empty: the pack never had room for snippets, so none are compiled (the file stays, the app copies it)
  meta.json        {kind: "persona-core", compiled_at, counts, persona state fingerprint}
  .verse-compiled  marker: only a folder that carries it (or a new or empty one) is ever written

Left out: contested entries (an open contradiction: neither value reaches a call; it holds back no other record and stays listed
in Persona.md and on the Me page), superseded and deleted ones, and answers the owner did not edit that are raw speech recognition
(review.py `disfluent`), and improved or learned answers that name his rate or salary (`about_pay`; his own banked wording, a card
he marked GOOD and the imported prep stay). They stay in the persona; meta.json `held_back` counts them.
A source in a vault folder the owner profile forbids is dropped from its record, and an imported record that rests on nothing else
is not imported (review.py `vault_blocked`, which refuses when the profile cannot be read).

me.md wins: where a record he did not edit says what a number line of the owner's profile says, word for word but with another
figure, it gets the profile's figure (`Profile`). me.md is read from the folder of the persona's state file.

The default output folder is `<sessions root>/persona-core`, next to general-core; the app seeds unprepared calls from it when it
exists and from general-core while it does not.
"""

from __future__ import annotations

import json
import math
import re
from datetime import datetime, timezone
from pathlib import Path

from ..prep.pack import TOKEN_CAP, fit_pack
from ..prep.sources import significant_numbers
from ..prep.voice import MEETING_HEADER, VOICE_HEADING, strip_voice
from .review import _ME_LINE, about_pay, disfluent, me_line_text, number_words, seeds_blocked, vault_blocked, without_blocked
from .store import (BETTER_KINDS, RANK, PersonaError, PersonaGuardError, PersonaStore, atomic_write, one_line, same_question,
                    sha)

COMPILED_MARKER = ".verse-compiled"
COMPILED_NAME = "persona-core"
GENERAL_NAME = "general-core"
FILES = ("pack.md", "bank.jsonl", "facts.jsonl", "glossary.jsonl", "snippets.jsonl", "meta.json")
_NUM_TOKEN = re.compile(r"\d[\d.,]*\d[kKmM%]?|\d[kKmM%]?")


def _count_chars(text: str) -> int:
    return math.ceil(len(text) / 3)          # conservative, never calls the API


async def _count(text: str) -> int:
    return _count_chars(text)


# ---------------------------------------------------------------- general-core (read only)
def _jsonl(p: Path) -> list[dict]:
    if not p.is_file():
        return []
    out = []
    for ln in p.read_text(encoding="utf-8", errors="replace").splitlines():
        ln = ln.strip()
        if not ln:
            continue
        try:
            o = json.loads(ln)
        except ValueError:
            continue
        if isinstance(o, dict) and isinstance(o.get("id"), str):
            out.append(o)
    return out


def style_section(pack: str) -> str:
    """The trailing style guide of a pack (from its STYLE GUIDE heading to the end), or ""."""
    stripped = strip_voice(pack)
    if stripped == pack:
        return ""
    return pack[len(stripped.rstrip("\n")):].strip("\n")


def read_general_core(folder: Path) -> tuple[dict[str, list[dict]], str]:
    """(records by file, style guide section) of the general prep folder. Reads only; never writes there."""
    folder = Path(folder).expanduser()
    if not (folder / "pack.md").is_file():
        raise PersonaError("the general prep folder has no pack.md")
    recs = {k: _jsonl(folder / f"{k}.jsonl") for k in ("bank", "facts", "glossary", "snippets")}
    style = style_section((folder / "pack.md").read_text(encoding="utf-8", errors="replace"))
    return recs, style


def import_general_core(store: PersonaStore, folder: Path) -> dict[str, int]:
    """The one-time import: general-core's records become owner-confirmed seed entries. Call inside `store.locked()` after
    `store.load()`; saves the persona. What came from a vault folder the owner profile forbids is left out."""
    recs, style = read_general_core(folder)
    blocked = vault_blocked()
    recs = {k: [r for r in (without_blocked(x, blocked) for x in rows) if r is not None] for k, rows in recs.items()}
    counts = store.import_seed(recs, style, Path(folder).name)
    store.save()
    return counts


# ---------------------------------------------------------------- compile
def _ref(ev: dict) -> str:
    return f"call:{ev.get('skey', '')} {ev.get('stamp', '')} ({ev.get('date', '')})"


OWNER_CORRECTION = "owner correction"


def _sources(e: dict, text: str = "") -> list[dict]:
    """Where a learned entry's words come from: its verbatim quotes with their call cites, or, once the owner edited the line,
    his correction (the edited words were never said at that stamp, so they never carry its cite)."""
    if e.get("edited"):
        return [{"kind": "owner", "ref": OWNER_CORRECTION, "quote": one_line(text)}]
    return [{"kind": "persona", "ref": _ref(ev), "quote": one_line(ev.get("quote", ""))} for ev in e.get("evidence", [])[:3]]


_FIGURE = re.compile(r"\d[\d.,]*\d(?:\s?[kKmM]\b)?|\d[kKmM]\b")
UNIT_WORDS = 3                 # the words after a figure that say what it counts ("lines of code")
_SENTENCE = re.compile(r"(?:[^.!?;\n]|[.!?](?=\S))+")
_TERM = re.compile(r"[^\W_][\w'’+#-]*|[$€£₺%]")
_FILLER = frozenset("a an the it its is are has have of about around roughly nearly almost approximately".split())
# "The shop app is a live web app of about 40K lines" says of the shop app what "The shop app has 40K lines" says
_IS_A = re.compile(r"\b(is) an? (?:(?!(?:of|with|on|in|for|to|from|by|at|and|or|that|which|whose|using)\b)[\w'’-]+ )+of\b", re.I)
Said = tuple[tuple[str, ...], tuple[str, ...]]       # the words before a figure and the words after it


def figures(text: str) -> list[tuple[int, int, float, tuple[str, ...]]]:
    """(start, end, value, unit) of every figure of `text` with a unit: up to UNIT_WORDS words after it, in the same clause."""
    out = []
    for m in _FIGURE.finditer(text):
        vals = significant_numbers(m.group())
        clause = re.match(r"(?:\s+[^\W\d_][\w'’-]*)*", text[m.end():]).group()
        if len(vals) == 1 and clause:
            out.append((m.start(), m.end(), vals.pop(), tuple(clause.casefold().split()[:UNIT_WORDS])))
    return out


def _terms(text: str) -> tuple[str, ...]:
    return tuple(w for w in _TERM.findall(text.casefold()) if w not in _FILLER)


def statements(text: str) -> list[tuple[int, int, float, tuple[str, ...], Said]]:
    """`figures` of `text`, each with what is said of it: the words around it from the start of its sentence to the next comma."""
    out = []
    for s in _SENTENCE.finditer(text):
        for a, b, value, unit in figures(s.group()):
            said = (_terms(_IS_A.sub(r"\1", s.group()[:a])), _terms(re.split(r",\s", s.group()[b:])[0]))
            out.append((s.start() + a, s.start() + b, value, unit, said))
    return out


class Profile:
    """The figures of me.md's `number` lines, for the records that state another one. A record's figure gives way in two cases only:
    its sentence says the same as the profile line, word for word (`_FILLER` and the figure aside); or its sentence names nothing
    ("It has 40K lines of code"), the record is about the line's subject, a persona fact states that old figure of the subject, and
    neither a fact nor the record states the same figure of anything else. When in doubt the figure stays: a stale number is a
    smaller fault than the figure of one thing told of another."""

    def __init__(self, me_text: str, store: PersonaStore) -> None:
        self.lines: dict[Said, tuple[float, str, dict]] = {}       # what is said -> (value, the figure as written, the source)
        unclear: set[Said] = set()
        for m in filter(None, map(_ME_LINE.match, me_text.splitlines())):
            f = me_line_text(m.group(2)).split(" | ")
            if len(f) < 2 or f[0] != "number" or len(significant_numbers(f[1])) != 1:
                continue
            for a, b, value, _, said in statements(f[1]):
                if said in self.lines and abs(self.lines[said][0] - value) > 1e-9:
                    unclear.add(said)                              # the profile disagrees with itself
                elif said[0]:                                      # a line that names no subject says nothing about a record
                    self.lines[said] = (value, f[1][a:b], {"kind": "me", "ref": f"me:{m.group(1)}", "quote": f[1]})
        self.stated: dict[tuple[float, tuple[str, ...]], set[Said]] = {}      # a figure -> what the persona's facts say it of
        for e in store.live("seed_fact", "claim"):
            for _, _, value, unit, said in statements(store.fields(e).get("text", "")):
                self.stated.setdefault((value, unit), set()).add(said)
                if e.get("edited") and said in self.lines and abs(self.lines[said][0] - value) > 1e-9:
                    unclear.add(said)                              # his own edit of the persona says otherwise
        for said in unclear:
            self.lines.pop(said, None)

    def _hits(self, text: str, about: list[tuple[str, ...]], others: dict) -> list[tuple[int, int, str, dict]]:
        out = []
        for a, b, value, unit, said in statements(text):
            line = said
            if not said[0]:
                named = {x for x in self.stated.get((value, unit), set()) | others.get((value, unit), set()) if x[0]}
                line = next(iter(named)) if len(named) == 1 else said
                n = len(line[0])
                if line[1] != said[1] or not any(q[i:i + n] == line[0] for q in about for i in range(len(q) - n + 1)):
                    continue
            new = self.lines.get(line)
            if new and abs(new[0] - value) > 1e-9:
                out.append((a, b, new[1], new[2]))
        return out

    def use(self, rec: dict, *about: str) -> dict:
        """The record with the profile's figures; the profile line takes the place of the sources that state the old one. `about`:
        what the record is about, in words (a bank record's questions, a claim's topic)."""
        if not self.lines:
            return rec
        keys = [k for k in ("opener", "deep", "text", "line") if isinstance(rec.get(k), str)]
        texts = [rec[k] for k in keys] + [p for p in rec.get("points") or [] if isinstance(p, str)]
        topics = [_terms(x) for x in about]
        others: dict = {}
        for t in texts:
            for _, _, value, unit, said in statements(t):
                others.setdefault((value, unit), set()).add(said)
        hits = lambda t: self._hits(t, topics, others)  # noqa: E731
        found = {src["ref"]: src for t in texts for _, _, _, src in hits(t)}
        if not found:
            return rec

        def fix(text: str) -> str:
            for a, b, figure, _ in reversed(hits(text)):
                text = text[:a] + figure + text[b:]
            return text

        out = {**rec, **{k: fix(rec[k]) for k in keys}}
        if "points" in rec:
            out["points"] = [fix(p) if isinstance(p, str) else p for p in rec["points"]]
        out["sources"] = [*found.values(), *(s for s in rec.get("sources") or [] if not hits(str(s.get("quote", ""))))]
        return out


def _phrases(rec: dict) -> list[str]:
    out = [str(rec.get("question", ""))]
    for v in (rec.get("paraphrases") or {}).values():
        out += [str(p) for p in v or [] if isinstance(p, str)]
    return [p for p in out if p.strip()]


BETTER_ORIGIN = {"improved": "improved after", "adopted": "his words", "kept": "kept card (GOOD mark)",
                 "edited": "owner correction"}


def better_records(store: PersonaStore, profile: Profile) -> tuple[list[dict], int]:
    """One bank record per question from the better answers, best first (see the module doc); (records, held back)."""
    cands = []
    for e in store.live(*BETTER_KINDS):
        rank = "edited" if e.get("edited") else e["kind"]
        cands.append((RANK[rank], str(e.get("date", "")), e["id"], rank, e))
    cands.sort(key=lambda c: (c[0], c[1], c[2]), reverse=True)
    out: list[dict] = []
    held = 0
    for _, day, iid, rank, e in cands:
        f = store.fields(e)
        if rank != "edited" and disfluent(f["opener"], *f["points"]):
            held += 1                                 # left out before it can take the question from a clean answer
            continue
        lang = e.get("lang") or "en"
        if rank == "improved" and _states_pay(lang, f["text"], f["question"], *f["paraphrases"]):
            held += 1
            continue
        rec = {"id": "", "lang": lang, "question": f["question"], "paraphrases": {lang: [p for p in f["paraphrases"] if p]},
               "opener": f["opener"], "points": f["points"] or [f["opener"]], "deep": f["text"],
               "origin": f"{BETTER_ORIGIN[rank]} {day} (persona:{iid})", "improved_at": day, "rank": rank}
        if rank == "edited":
            rec["sources"] = [{"kind": "owner", "ref": OWNER_CORRECTION, "quote": one_line(f["text"])}]
        elif rank == "improved":
            rec["sources"] = [{"kind": "confirmed", "ref": s.get("id", ""), "quote": one_line(s.get("text", ""))[:200]}
                              for s in e.get("sources", [])]
        elif rank == "adopted":
            rec["sources"] = [{"kind": "persona", "ref": f"call:{e.get('skey', '')} {e.get('stamp', '')} ({day})",
                               "quote": one_line(f["text"])}]
        else:
            rec["sources"] = [{"kind": "card", "ref": f"card {e.get('card', '')} marked GOOD ({day})", "quote": one_line(f["text"])}]
        if any(same_question(_phrases(rec), _phrases(w)) for w in out):
            continue                                  # a better-ranked answer already holds this question
        out.append(rec if rank == "edited" else profile.use(rec, *_phrases(rec)))
    return out, held


def _states_pay(lang: str, answer: str, *asked: str) -> bool:
    """An answer about his rate or salary that names a figure."""
    return about_pay(answer, *asked) and bool(_NUM_TOKEN.search(answer) or number_words(answer, lang))


def _absorb(winner: dict, loser: dict) -> None:
    """The outranked entry's wordings become the better answer's paraphrases (deduplicated, by language)."""
    para = winner.setdefault("paraphrases", {})
    have = {p.casefold() for p in _phrases(winner)}
    lang = loser.get("lang") or winner.get("lang") or "en"
    for p in [str(loser.get("question", ""))] + [x for x in (loser.get("paraphrases") or {}).get(lang, []) if isinstance(x, str)]:
        if p.strip() and p.casefold() not in have:
            para.setdefault(lang, []).append(p)
            have.add(p.casefold())
    for k, v in (loser.get("paraphrases") or {}).items():
        if k == lang:
            continue
        for p in v or []:
            if isinstance(p, str) and p.strip() and p.casefold() not in have:
                para.setdefault(k, []).append(p)
                have.add(p.casefold())


def _values(text: str) -> str:
    return ", ".join(dict.fromkeys(m.group() for m in _NUM_TOKEN.finditer(text)))


def build(store: PersonaStore, me_text: str = "") -> dict:
    """The compiled records (pure: reads the loaded store, writes nothing). `me_text` is me.md, whose figures win."""
    profile = Profile(me_text, store)
    winners, held = better_records(store, profile)
    seeds = {k: store.live(k) for k in ("seed_bank", "seed_fact", "seed_glossary")}
    blocked = seeds_blocked([e for es in seeds.values() for e in es])

    def seed(e: dict) -> dict | None:
        """The seed's record without forbidden sources. One that rests on nothing else is left out (None), unless the owner
        edited it: then only the fields of his own line stay."""
        d = dict(e.get("data") or {})
        kept = without_blocked(d, blocked)
        if kept is not None or not e.get("edited"):
            return kept
        d = {"lang": d.get("lang") or "en", "sources": [{"kind": "owner", "ref": OWNER_CORRECTION, "quote": ""}]}
        if e["kind"] == "seed_bank":
            say = store.fields(e).get("opener", "")
            d.update(points=[say], deep=say)
        elif e["kind"] == "seed_fact":
            d["kind"] = "owner"
        return d

    cands: list[tuple[dict, bool]] = []              # (record, may stand in the bank)
    for e in seeds["seed_bank"]:
        d = seed(e)
        if d is None:
            held += 1
            continue
        f = store.fields(e)
        d["question"], d["opener"] = f.get("question", d.get("question", "")), f.get("opener", d.get("opener", ""))
        d["origin"] = e.get("origin", "")
        d.setdefault("lang", "en")
        d.setdefault("points", [])
        mine = bool(e.get("edited"))
        cands.append((d if mine else profile.use(d, *_phrases(d)),
                      mine or not disfluent(d["opener"], *(p for p in d["points"] if isinstance(p, str)))))
    for e in store.live("answer"):
        f = store.fields(e)
        evs = e.get("evidence") or [{}]
        lang = evs[0].get("lang") or "en"
        question = (e.get("questions") or [f["topic"]])[0]
        paras = [q for q in [*(e.get("questions") or [])[1:], f["topic"]] if q and q != question]
        rec = {"id": "", "lang": lang, "question": question, "paraphrases": {lang: paras},
               "opener": f["text"], "points": [f["text"]], "deep": f["text"], "sources": _sources(e, f["text"]),
               "origin": f"persona:{e['id']}"}
        mine = bool(e.get("edited"))
        cands.append((rec if mine else profile.use(rec, *_phrases(rec)),
                      mine or not (disfluent(f["text"]) or _states_pay(lang, f["text"], question, *paras))))
    bank: list[dict] = list(winners)
    outranked = 0
    for rec, ok in cands:
        winner = next((w for w in winners if same_question(_phrases(rec), _phrases(w))), None)
        if winner is not None:
            _absorb(winner, rec)
            outranked += 1
        elif ok:
            bank.append(rec)
        else:
            held += 1
    for i, rec in enumerate(bank, start=1):
        rec["id"] = f"b{i:03d}"
    facts: list[dict] = []
    for e in seeds["seed_fact"]:
        d = seed(e)
        if d is None:
            held += 1
            continue
        f = store.fields(e)
        d["text"], d["value"] = f.get("text", d.get("text", "")), f.get("value", d.get("value", ""))
        if not e.get("edited") and (new := profile.use(d)) is not d:
            d = {**new, "value": _values(new["text"])}
        d["id"] = f"f{len(facts) + 1:03d}"
        d["origin"] = e.get("origin", "")
        facts.append(d)
    for e in store.live("claim"):
        f = store.fields(e)
        if not significant_numbers(f["text"]):
            continue
        rec = {"id": f"f{len(facts) + 1:03d}", "kind": "number", "text": f["text"],
               "sources": _sources(e, f"{f['topic']}: {f['text']}"), "origin": f"persona:{e['id']}"}
        if not e.get("edited"):
            rec = profile.use(rec, f["topic"])
        facts.append({**rec, "text": f"{f['topic']}: {rec['text']}", "value": _values(rec["text"])})
    glossary: list[dict] = []
    for e in seeds["seed_glossary"]:
        d = seed(e)
        if d is None:
            held += 1
            continue
        f = store.fields(e)
        d["term"], d["line"] = f.get("term", d.get("term", "")), f.get("line", d.get("line", ""))
        if not e.get("edited"):
            d = profile.use(d, d["term"])
        d["id"] = f"g{len(glossary) + 1:03d}"
        glossary.append(d)
    style_lines = [store.fields(e)["text"] for e in store.live("style", "preference")]
    return {"bank": bank, "facts": facts, "glossary": glossary, "style": store.style_text(), "style_lines": style_lines,
            "held_back": held, "better": len(winners), "outranked": outranked}


def voice_block(style: str, learned: list[str]) -> str:
    """The pack's style guide: the imported one as the owner keeps it, then the style and preference entries learned from calls."""
    style = style.strip()
    if learned:
        extra = "Learned from my calls:\n" + "\n".join(f"- {one_line(x)}" for x in learned)
        style = (style + "\n\n" + extra) if style else f"{MEETING_HEADER}\n{extra}"
    if style and not style.startswith(VOICE_HEADING):
        style = f"{MEETING_HEADER}\n{style}"
    return style


async def compile_async(store: PersonaStore, out: Path, now: datetime | None = None) -> dict:
    """Compile the loaded persona into `out`. Refused when the persona is empty or `out` is a folder Verse did not compile."""
    out = Path(out).expanduser()
    check_out(out)
    me = store.state_path.parent / "me.md"
    rec = build(store, me.read_text(encoding="utf-8", errors="replace") if me.is_file() else "")
    if not (rec["bank"] or rec["facts"]):
        raise PersonaError("the persona is empty: nothing to compile (unprepared calls keep using the general prep)")
    voice = voice_block(rec["style"], rec["style_lines"])
    reserve = _count_chars(voice) + 2 if voice else 0
    pack, tokens, trimmed = await fit_pack(rec["facts"], rec["glossary"], rec["bank"], [], _count,
                                           max(1000, TOKEN_CAP - reserve))
    if voice:
        pack = pack.rstrip("\n") + "\n\n" + voice + "\n"
    now = now or datetime.now(timezone.utc)
    jl = lambda rows: "".join(json.dumps(r, ensure_ascii=False, sort_keys=True) + "\n" for r in rows)  # noqa: E731
    counts = {**{k: len(rec[k]) for k in ("bank", "facts", "glossary")}, "snippets": 0,
              "unsettled": sum(1 for c in store.entries("contradiction") if c.get("state") == "open")}
    meta = {"kind": "persona-core", "mode": "unprepared", "source": "persona", "compiled_at": now.isoformat(timespec="seconds"),
            "persona_fp": sha(json.dumps(store.state.get("entries", {}), sort_keys=True, ensure_ascii=False)),
            "counts": counts, "held_back": rec["held_back"], "pack_tokens_est": _count_chars(pack), "pack_trimmed": trimmed,
            "better": rec["better"], "outranked": rec["outranked"]}
    out.mkdir(parents=True, exist_ok=True)
    marker = out / COMPILED_MARKER
    if not marker.exists():
        atomic_write(marker, json.dumps({"verse": "persona-core", "version": 1}) + "\n")
    for name, text in (("pack.md", pack), ("bank.jsonl", jl(rec["bank"])), ("facts.jsonl", jl(rec["facts"])),
                       ("glossary.jsonl", jl(rec["glossary"])), ("snippets.jsonl", ""),
                       ("meta.json", json.dumps(meta, ensure_ascii=False, indent=2, sort_keys=True) + "\n")):
        atomic_write(out / name, text)
    return {"out": str(out), **counts, "pack_tokens_est": meta["pack_tokens_est"]}


def check_out(out: Path) -> None:
    if out.name == GENERAL_NAME:
        raise PersonaGuardError("the general prep folder is never written")
    if out.is_symlink():
        raise PersonaGuardError("the compile folder is a symbolic link")
    if out.exists():
        if not out.is_dir():
            raise PersonaGuardError("the compile target is not a folder")
        if not (out / COMPILED_MARKER).is_file() and any(out.iterdir()):
            raise PersonaGuardError("the compile folder is not empty and was not written by Verse")
