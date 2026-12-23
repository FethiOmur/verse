"""RC2 (a, b): the cached pack keeps the prepared questions, carries the prep note's prohibitions, and its STYLE GUIDE
holds no facts a model could copy.

All note text, questions and profile lines here are synthetic.
"""

import asyncio
import json
import re

from test_prep_pipeline import FakeModel, FakeVault, NOW
from verse_brain.prep import build
from verse_brain.prep import voice as V
from verse_brain.prep.ground import do_not_say
from verse_brain.prep.pack import fit_pack, heading_entry_ids, render_pack


def run(coro):
    return asyncio.run(coro)


async def count(t):
    return len(t) // 4


WORDS = "word " * 30

# 5 "### Q" blocks, each with one follow-up line; ids are dealt so heading and follow-up entries interleave
NOTE_LINES = [
    "# Synthetic intro call",
    "",
    "How to read: every \"### Q:\" heading is a likely question. A fact marked for the owner is one the reply must "
    "never guess. Never propose snapshot testing. The brackets are for me.",
    "",
    "Ground rules:",
    "- Never mention: the old shop rent or the second van.",
    "- Garden club: two seasons left. Never finished.",
    "- I never rush a reply.",
    "",
    "## Opening",
    "",
]
TOPICS = ["the weather", "your lamp shop", "the bike route", "your kite hobby", "the tea list"]
for i, t in enumerate(TOPICS):
    NOTE_LINES += [
        f"### Q: Can you tell me about {t} and how it started?",
        f"Reply: it started small with {t}.",
        f"More: What broke first in {t}? A loose part. Who helped with {t}? A friend.",
        "Note: " + ("OWNER TO CONFIRM: exact opening day of the shop (see list, row 4); leave the day out."
                    if i == 1 else "OWNER TO CONFIRM: size of the kite club (list; never deny it)."
                    if i == 3 else "context."),
        "",
    ]


def _bank():
    """b001-b015: heading entries at b001, b004, b007, b010, b013; the other ten are follow-up entries."""
    out = []
    n = 0
    for t in TOPICS:
        for q in (f"Can you tell me about {t} and how it started?", f"What broke first in {t}?", f"Who helped with {t}?"):
            n += 1
            text = f"item {n} " + WORDS
            out.append({"id": f"b{n:03d}", "lang": "en", "question": q, "opener": "opener " + text,
                        "points": [text, text, text], "paraphrases": {}, "deep": "", "sources": []})
    return out


HEADING_IDS = {"b001", "b004", "b007", "b010", "b013"}


def _bank_ids(text):
    return {m.group(1) for m in re.finditer(r"^\[(b\d{3})\] Q", text, re.M)}


# ------------------------------------------------------------------------------------------ (a) pack priority


def test_heading_entries_are_told_apart_from_follow_ups():
    assert heading_entry_ids(_bank(), NOTE_LINES) == HEADING_IDS
    assert heading_entry_ids(_bank(), ["# a note", "- no question headings here"]) == set()


def test_fit_pack_keeps_every_heading_entry_and_lists_the_trimmed_ids():
    bank = _bank()
    full, full_tokens, _ = run(fit_pack([], [], bank, [], count, cap=10**9))
    cap = int(full_tokens * 0.4)  # forces shrinking and then dropping entries
    text, tokens, cut = run(fit_pack([], [], bank, [], count, cap=cap, first=HEADING_IDS))
    assert tokens <= cap
    kept = _bank_ids(text)
    assert HEADING_IDS <= kept  # every prepared "### Q" entry is in the cached pack
    assert cut["bank"] > 0 and cut["bank_shrunk"] == len(bank) - cut["bank"]  # all shrunk before any was dropped
    assert cut["bank_ids"] == sorted({b["id"] for b in bank} - kept)  # the left-out ids are listed
    assert not HEADING_IDS & set(cut["bank_ids"])


def test_fit_pack_shrinks_to_opener_plus_one_point_before_dropping():
    bank = _bank()
    _, full_tokens, _ = run(fit_pack([], [], bank, [], count, cap=10**9))
    cap = int(full_tokens * 0.75)  # shrinking alone is enough
    text, tokens, cut = run(fit_pack([], [], bank, [], count, cap=cap, first=HEADING_IDS))
    assert tokens <= cap and cut["bank"] == 0 and cut["bank_ids"] == []
    assert _bank_ids(text) == {b["id"] for b in bank}
    assert 0 < cut["bank_shrunk"] < len(bank)
    # the follow-up entries are shrunk first; a shrunk entry keeps its opener and exactly one point
    blocks = re.split(r"(?m)^(?=\[b\d{3}\] Q)", text.split("## ANSWER BANK\n")[1].split("\n## SNIPPETS")[0])
    points = {re.match(r"\[(b\d{3})\]", b).group(1): sum(1 for ln in b.splitlines() if ln.startswith("- "))
              for b in blocks if b.strip()}
    assert all(points[i] == 3 for i in HEADING_IDS)
    assert set(points.values()) == {1, 3}
    # same input, same bytes
    assert run(fit_pack([], [], bank, [], count, cap=cap, first=HEADING_IDS))[0] == text


def test_pipeline_lists_left_out_ids_in_review_meta_and_printed_warnings(tmp_path, monkeypatch):
    import verse_brain.prep.pipeline as P

    monkeypatch.setattr(P, "PACK_CAP", 150)  # the fixture pack is ~330 tokens: bank entries are left out
    session = build(P.Path(__file__).parent / "fixtures" / "prep" / "prep_note.md", [], ["en", "it"], tmp_path / "o",
                    max_questions=80, model=FakeModel(), vault=FakeVault(), now=NOW)
    meta = json.loads((session / "meta.json").read_text(encoding="utf-8"))
    ids = meta["stats"]["pack_trimmed"]["bank_ids"]
    assert ids and meta["stats"]["pack_trimmed"]["bank"] == len(ids)
    pack = (session / "pack.md").read_text(encoding="utf-8")
    assert not set(ids) & _bank_ids(pack)
    warning = next(w for w in meta["warnings"] if "not in the cached pack pack.md" in w)
    assert all(i in warning for i in ids)
    assert warning in (session / "review.md").read_text(encoding="utf-8")


# ------------------------------------------------------------------------------------------ (b) DO NOT SAY


def test_do_not_say_collects_prohibitions_and_unconfirmed_facts():
    rules = do_not_say(NOTE_LINES)
    texts = [r["text"] for r in rules]
    assert "Never propose snapshot testing." in texts
    assert "Never mention: the old shop rent or the second van." in texts
    assert "exact opening day of the shop" in texts  # OWNER TO CONFIRM fact, without its reference or instruction
    assert "size of the kite club" in texts  # a ";" inside the reference does not cut the fact
    assert {r["kind"] for r in rules} == {"rule", "unconfirmed"}
    # a fact that only starts with "Never", a style habit and the meta rule about the markers are not prohibitions
    assert not any("finished" in t or "rush" in t or "must never guess" in t for t in texts)
    assert all(re.fullmatch(r"prep:L\d+", r["ref"]) for r in rules)
    assert do_not_say(["# plain note", "", "## Section", "- nothing forbidden"]) == []


def test_pack_carries_a_do_not_say_section_only_when_the_note_has_one():
    rules = do_not_say(NOTE_LINES)
    plain = render_pack([], [], _bank(), [])
    with_rules = render_pack([], [], _bank(), [], do_not_say=rules)
    assert "## DO NOT SAY" not in plain and render_pack([], [], _bank(), [], do_not_say=[]) == plain
    section = with_rules.split("## DO NOT SAY")[1]
    assert "Never propose snapshot testing." in section and "exact opening day of the shop" in section
    assert "row 4" not in section


def test_fit_pack_never_trims_the_do_not_say_section():
    rules = do_not_say(NOTE_LINES)
    bank = _bank()
    _, full_tokens, _ = run(fit_pack([], [], bank, [], count, cap=10**9, do_not_say=rules))
    text, tokens, _ = run(fit_pack([], [], bank, [], count, cap=int(full_tokens * 0.4), do_not_say=rules,
                                   first=HEADING_IDS))
    assert tokens <= int(full_tokens * 0.4)
    assert all(r["text"] in text for r in rules)


def test_pipeline_pack_has_do_not_say_and_stays_byte_stable(tmp_path):
    note = tmp_path / "note.md"
    note.write_text("\n".join(NOTE_LINES) + "\n", encoding="utf-8")
    a = build(note, [], ["en"], tmp_path / "a", max_questions=20, model=FakeModel(), vault=FakeVault(), now=NOW)
    b = build(note, [], ["en"], tmp_path / "b", max_questions=20, model=FakeModel(), vault=FakeVault(), now=NOW)
    pack = (a / "pack.md").read_text(encoding="utf-8")
    assert (a / "pack.md").read_bytes() == (b / "pack.md").read_bytes()
    assert "## DO NOT SAY" in pack and "Never propose snapshot testing." in pack


# ------------------------------------------------------------------------------------------ (b) STYLE GUIDE

LEAKY_PROFILE = """### Tone
- Calm and plain-spoken.

### Sentence length and level
- Short sentences, about 8 to 14 words. B1-B2 English.

### Openers and phrasings
- Options only: use at most one per answer, vary them, and often use none.
- "Sure, a good example is ..."
- "The plain version is ..."
- "At Brightwater we did it this way."

### Words to avoid
- "Leverage", "synergy" and claims like "100% reliable".

### How projects and numbers are framed
- Result first, then how it was done.
- I quote 3 numbers per answer.

### Positions he holds
- Small tools beat big platforms.
- A snapshot suite catches every regression.
- Ship first, then ask people what they need.

### Style examples
- I keep a snapshot set of hard cases and rerun it every night on 40 inputs.
- I say the result first, then how I got there.
"""


def test_style_guide_in_the_pack_carries_no_copyable_facts():
    rules = do_not_say(NOTE_LINES)
    pack = render_pack([], [], _bank(), [], LEAKY_PROFILE, do_not_say=rules)
    style = pack[pack.index(V.VOICE_HEADING):]
    body = style.split("\n", 1)[1]
    assert "### Style examples" not in body and "rerun it every night" not in body  # example answers are claims
    assert "snapshot" not in body.lower()  # nothing the prep note forbids
    assert "Brightwater" not in body  # no names
    assert "3 numbers" not in body  # no numbers in framing or positions
    assert "### Openers" not in body and "a good example is" not in body  # ready-made phrases ended up on unrelated cards
    # the style rules themselves survive
    for kept in ("Calm and plain-spoken.", "8 to 14 words", "100% reliable",
                 "Small tools beat big platforms.", "Result first"):
        assert kept in body
    # same input, same bytes; the voice section is still the last one and strip_voice still removes it
    assert render_pack([], [], _bank(), [], LEAKY_PROFILE, do_not_say=rules) == pack
    assert V.strip_voice(pack) == render_pack([], [], _bank(), [], do_not_say=rules)


def test_style_guide_filter_also_applies_when_a_pack_is_re_voiced():
    rules = do_not_say(NOTE_LINES)
    bare = render_pack([], [], _bank(), [], do_not_say=rules)
    assert V.with_voice(bare, LEAKY_PROFILE) == render_pack([], [], _bank(), [], LEAKY_PROFILE, do_not_say=rules)
