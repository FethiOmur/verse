"""The frozen meeting pack (the cache prefix). Deterministic: same inputs give byte-identical output.

Order (plan P1-1): instruction-free facts -> glossary -> bank (opener + points only) -> snippets -> POSITIONS -> DO NOT SAY.
No timestamps, session ids or other per-run values may appear in the pack.

POSITIONS: the bullets of the prep note's "Fixed positions" block (`ground.fixed_positions`), each with its prep ref.
Rendered only when there are any; they count toward the cap and are the last thing the trim cuts.

Conflicts (plan F1): a fact whose sources disagree is written as "conflicting in sources: A (ref) vs B (ref)" and its
own text and value are left out, so no single value is stated as fact; a bank point built on such a figure carries
the same phrase; a snippet that holds a conflicting figure is marked. Records without conflicts render as before.

DO NOT SAY (RC2 b): the prep note's explicit prohibitions and OWNER TO CONFIRM facts (`ground.do_not_say`). Rendered
only when there are any, so a note without them gives the pack as before; counts toward the cap and is never cut. An
unconfirmed item carries the note's remedy ("instead: ...") when the marker gives one. Packs written with an older header
are upgraded at runtime (`upgrade_do_not_say_header`).

Voice (V1): when a voice profile is given, its section is appended last (`voice.with_voice`) and counts toward
the cap, but it is not in the cut order below, so the trim never removes it. Without a profile the pack is unchanged.
"""

from __future__ import annotations

import math
import re
from typing import Awaitable, Callable

from .conflicts import conflict_phrase
from .voice import DO_NOT_SAY_HEADING, UNCONFIRMED_LABEL, with_voice

# `pack.md` is the whole note. The limit is the largest pack that was tried in a replayed call and answered better than the short one.
PACK_CAP = 46_000
# `pack-classic.md` is the short pack that the two-model route ("Classic answers") was tuned with.
CLASSIC_CAP = 12_000
SAFETY = 0.97  # trim to 97 % of the cap so a re-count by another tokenizer path still fits
HEADING_MATCH = 0.6  # word overlap (Jaccard) above which a bank question is the "### Q" heading it came from

Counter = Callable[[str], Awaitable[int]]

DO_NOT_SAY_HEADER = (
    f"{DO_NOT_SAY_HEADING} (from the prep note. Never state, suggest or guess any of these, not even when asked. Asked about "
    "one, give no value for it and answer with what the rest of this pack says about the topic; \"instead:\" says what to "
    "give. A question that an ANSWER BANK entry answers is not a DO NOT SAY item: answer it from that entry. Never open the "
    "SAY line with a deferral. These items win over every other source, the owner's profile and files included. Never "
    "compute a total (years, counts) from dates. \"unconfirmed\" names a fact the owner has not confirmed: give no value "
    "for it)")
# Headers of packs written before the one above. The old one told the model to "say you will confirm it in writing", which the
# fast tier copied into its SAY line; the runtime swaps it for the current header (`upgrade_do_not_say_header`), so a session
# prepared earlier gets the new rule without a paid re-prep.
LEGACY_DO_NOT_SAY_HEADERS = (
    f"{DO_NOT_SAY_HEADING} (from the prep note. Never state, suggest or guess any of these, not even when asked: say "
    "you will confirm it in writing. \"unconfirmed\" names a fact the owner has not confirmed: give no value for it)",
)
POSITIONS_HEADER = (
    "## POSITIONS (from the prep note: the owner's fixed positions for this meeting. When a question touches one, answer "
    "in line with it)")
INSTEAD_LABEL = "instead: "


def _one_line(s: str) -> str:
    return " ".join(s.split())


def _conflict_topic(f: dict) -> str:
    return f.get("topic") or _fact_label(f)


def _first_ref(rec: dict) -> str:
    srcs = rec.get("sources") or []
    return srcs[0]["ref"] if srcs else ""


def _fact_label(f: dict) -> str:
    """What a conflicted fact is about, without any of its competing values."""
    t = _one_line(f["text"])
    return t[len("Sources disagree on "):] if t.startswith("Sources disagree on ") else t


def upgrade_do_not_say_header(pack: str) -> str:
    """`pack` with a legacy DO NOT SAY header line replaced by the current one; any other pack is returned as is. A pure
    function of the pack, so every request of a call gets the same bytes."""
    for old in LEGACY_DO_NOT_SAY_HEADERS:
        if pack.startswith(old + "\n"):
            pack = DO_NOT_SAY_HEADER + pack[len(old):]
        else:
            pack = pack.replace("\n" + old + "\n", "\n" + DO_NOT_SAY_HEADER + "\n", 1)
    return pack


def _positions_lines(positions: list[dict] | None, do_not_say: list[dict] | None) -> list[str]:
    """The POSITIONS section; a position that is word for word one of the DO NOT SAY rules is left to that section."""
    rules = {_one_line(r["text"]).casefold() for r in (do_not_say or []) if r.get("kind") == "rule"}
    items = [p for p in (positions or []) if _one_line(p["text"]) and _one_line(p["text"]).casefold() not in rules]
    if not items:
        return []
    return ["", POSITIONS_HEADER, *(f"- {_one_line(p['text'])} | {p['ref']}" for p in items)]


def render_pack(facts: list[dict], glossary: list[dict], bank: list[dict], snippets: list[dict],
                voice: str | None = None, do_not_say: list[dict] | None = None,
                positions: list[dict] | None = None) -> str:
    phrase = {f["id"]: conflict_phrase(f["conflict"]) for f in facts if f.get("status") == "conflict" and f.get("conflict")}
    out: list[str] = []
    out.append("## FACTS")
    for f in sorted(facts, key=lambda r: r["id"]):
        if f["id"] in phrase:
            out.append(f"[{f['id']}] {f['kind']} | {_conflict_topic(f)} | {phrase[f['id']]}")
        else:
            out.append(f"[{f['id']}] {f['kind']} | {_one_line(f['text'])} | {_one_line(f['value'])} | {_first_ref(f)}")
    out.append("")
    out.append("## GLOSSARY")
    for g in sorted(glossary, key=lambda r: r["id"]):
        out.append(f"[{g['id']}] {_one_line(g['term'])}: {_one_line(g['line'])} | {_first_ref(g)}")
    out.append("")
    out.append("## ANSWER BANK")
    for b in sorted(bank, key=lambda r: r["id"]):
        out.append(f"[{b['id']}] Q ({b['lang']}): {_one_line(b['question'])}")
        out.append(f"SAY: {_one_line(b['opener'])}")
        marks = {c["point"]: c["facts"] for c in b.get("conflict_points", [])}
        for i, p in enumerate(b["points"]):
            tail = "; ".join(phrase[x] for x in marks.get(i, []) if x in phrase)
            out.append(f"- {_one_line(p)}" + (f" [{tail}]" if tail else ""))
    out.append("")
    out.append("## SNIPPETS")
    for s in sorted(snippets, key=lambda r: r["id"]):
        mark = " | (holds conflicting figures: see FACTS)" if s.get("conflict") else ""
        out.append(f"[{s['id']}] {s['ref']}{mark} | {_one_line(s['text'])}")
    out += _positions_lines(positions, do_not_say)
    if do_not_say:
        out.append("")
        out.append(DO_NOT_SAY_HEADER)
        for r in do_not_say:
            label = UNCONFIRMED_LABEL if r["kind"] == "unconfirmed" else ""
            instead = f" ({INSTEAD_LABEL}{_one_line(r['instead'])})" if r.get("instead") else ""
            out.append(f"- {label}{_one_line(r['text'])}{instead} | {r['ref']}")
    return with_voice("\n".join(out) + "\n", voice)


# ---------------------------------------------------------------------------------------------- bank priority
_Q_HEADING = re.compile(r"^###\s+Q\d*\s*[:.)-]?\s*(.+?)\s*$")
_WORDS = re.compile(r"[a-z0-9]+")


def _word_set(s: str) -> set[str]:
    return set(_WORDS.findall(s.casefold()))


def heading_entry_ids(bank: list[dict], prep_lines: list[str]) -> set[str]:
    """Ids of the bank entries that answer a "### Q" heading of the prep note (the rest come from follow-up lines or
    other prose). An entry matches when its question shares most words with a heading's question. Prep ids are dealt
    round-robin across the note's sections, so the id order says nothing about which entries were prepared."""
    heads = [_word_set(m.group(1)) for ln in prep_lines if (m := _Q_HEADING.match(ln.strip()))]
    heads = [h for h in heads if h]
    out: set[str] = set()
    for b in bank:
        q = _word_set(b["question"])
        if q and any(len(q & h) / len(q | h) >= HEADING_MATCH for h in heads):
            out.add(b["id"])
    return out


def _shrunk(b: dict) -> dict:
    """An entry cut to its opener plus its first point (the matchers still read the full record from bank.jsonl)."""
    return {**b, "points": b["points"][:1]}


async def fit_pack(
    facts: list[dict], glossary: list[dict], bank: list[dict], snippets: list[dict],
    count: Counter, cap: int = PACK_CAP, voice: str | None = None, do_not_say: list[dict] | None = None,
    first: set[str] | None = None, positions: list[dict] | None = None,
) -> tuple[str, int, dict]:
    """Render the pack and trim it to `cap` tokens. Cut order: lowest-priority snippets first (priority = number of
    bank entries a snippet serves, then id); then bank entries are shrunk to opener plus one point, lowest priority
    first, until every entry is shrunk; only then are bank entries dropped, lowest priority first; then glossary tail,
    then facts tail, then (last of all) the POSITIONS tail. Bank priority: the ids in `first` (the "### Q" entries,
    `heading_entry_ids`) before the others, each class by id. Returns (text, tokens, trimmed): counts per section, plus
    "bank_shrunk" (entries cut to one point) and "bank_ids" (the sorted ids of the dropped bank entries, so the owner can
    see what the pack lacks). The DO NOT SAY and voice sections (if any) count toward the cap and are never cut."""
    target = int(cap * SAFETY)
    first = first or set()
    snips = sorted(snippets, key=lambda s: (-len(s.get("bank_ids", [])), s["id"]))  # best first
    ranked = sorted(bank, key=lambda r: (r["id"] not in first, r["id"]))  # best first
    keep = {"snippets": list(snips), "bank": ranked,
            "glossary": sorted(glossary, key=lambda r: r["id"]), "facts": sorted(facts, key=lambda r: r["id"]),
            "positions": list(positions or [])}  # positions keep the note's order: its first ones are kept longest
    cut = {"snippets": 0, "bank": 0, "glossary": 0, "facts": 0, "positions": 0}
    shrunk: set[str] = set()
    dropped: list[str] = []

    def render() -> str:
        view = [_shrunk(b) if b["id"] in shrunk else b for b in keep["bank"]]
        return render_pack(keep["facts"], keep["glossary"], view, keep["snippets"], voice, do_not_say, keep["positions"])

    text = render()
    tokens = await count(text)
    for _ in range(80):
        if tokens <= target:
            break
        over = tokens - target
        per_char = tokens / max(1, len(text))
        growable = [b for b in keep["bank"] if b["id"] not in shrunk and len(b["points"]) > 1]
        if not keep["snippets"] and growable:
            # shrink from the low-priority end; the saving of one entry is the text of its later points
            saving = sum(len(_one_line(p)) + 3 for b in growable for p in b["points"][1:]) / len(growable)
            k = min(len(growable), max(1, math.ceil(over / max(1.0, saving * per_char))))
            shrunk.update(b["id"] for b in growable[len(growable) - k:])
        else:
            section = next((k for k in ("snippets", "bank", "glossary", "facts", "positions") if keep[k]), None)
            if section is None:
                break
            items = keep[section]
            avg_chars = max(1, sum(len(_one_line(str(x))) for x in items) // len(items))
            avg_tokens = max(1.0, avg_chars * per_char)
            k = min(len(items), max(1, math.ceil(over / avg_tokens)))
            if section == "bank":
                dropped += [b["id"] for b in items[len(items) - k:]]
            del items[len(items) - k:]
            cut[section] += k
        text = render()
        tokens = await count(text)
    cut["bank_shrunk"] = len(shrunk - set(dropped))
    cut["bank_ids"] = sorted(dropped)
    return text, tokens, cut
