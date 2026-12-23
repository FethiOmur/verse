"""The fast tier must not be handed deferrals to copy, and DO NOT SAY must say what to give instead.

- the DO NOT SAY system rule and the pack's DO NOT SAY header: no value, answer from the pack, a bank-answered question is
  not an item, never open the SAY line with a deferral, DO NOT SAY beats the owner's profile and files, no totals from dates;
- packs written with the old header are upgraded at request time, byte-stable across tiers and requests;
- an OWNER TO CONFIRM marker keeps its remedy ("instead: ...");
- the STYLE GUIDE carries no hedging openers (new packs, old packs, the ABOUT block);
- the prep note's "Fixed positions" block reaches the pack as POSITIONS, within the cap;
- the statement probe decides from the current turn alone.

All note text, profile lines and questions here are invented.
"""

import asyncio
import json

from verse_brain.prep import voice as V
from verse_brain.prep.ground import do_not_say, fixed_positions
from verse_brain.prep.pack import (DO_NOT_SAY_HEADER, LEGACY_DO_NOT_SAY_HEADERS, POSITIONS_HEADER, fit_pack, render_pack,
                                   upgrade_do_not_say_header)
from verse_brain.runtime import prompt
from verse_brain.runtime.prompt import (SYSTEMS, Turn, build_request, model_pack, render_about_block, statement_tail,
                                        system_blocks)
from verse_brain.runtime.settings import route_params


def run(coro):
    return asyncio.run(coro)


async def count(t):
    return len(t) // 4


FACTS = [{"id": "f001", "kind": "number", "text": "Kiosk count", "value": "7", "sources": [{"ref": "prep:L3"}]},
         {"id": "f002", "kind": "name", "text": "Supplier to confirm on delivery", "value": "Northmill",
          "sources": [{"ref": "prep:L4"}]}]
BANK = [{"id": "b001", "lang": "en", "question": "What is your daily rate?", "opener": "It depends on scope, so I'd like to "
         "hear your budget first.", "points": ["I price by scope.", "I send the figure after the call."], "paraphrases": {},
         "deep": "", "sources": []}]

NOTE = [
    "# Invented kiosk call",
    "",
    "Fixed positions:",
    "- Contract: a service agreement through my own studio. Both routes work.",
    "- Rate: the client's budget first. I never name a figure first.",
    "  I quote gross figures only.",
    "- Never mention: the second warehouse or the old landlord.",
    "",
    "How I speak: short.",
    "",
    "## Opening",
    "",
    "### Q: How many years have you built kiosks?",
    "Why they ask: the timeline. OWNER TO CONFIRM: total years of kiosk work to quote (list; row 2); name the dated jobs "
    "instead of a year count. Then stop.",
    "OWNER TO CONFIRM: earliest start date (see calendar).",
]

DEFER_PROFILE = """### Tone
- Calm and plain-spoken.

### Sentence length and level
- Short sentences, B1-B2 English.

### Openers and phrasings
- Options only: use at most one per answer, vary them, and often use none.
- "I'd start with what the user actually needs."
- "I'm not sure about that part, I'd check it first."
- "That depends on the weather."
- "Let me confirm that in writing."
- "Here's where I'd push back a little."

### Words to avoid
- "Leverage" and hype words.

### How projects and numbers are framed
- Result first, then how it was done.

### Positions he holds
- Small tools beat big platforms.
- Ask before polishing.
- Say what you tested.

### Style examples
- I built a small kiosk app and it worked on day one.
- I say the result first.
"""

KEPT_OPENERS = ("\"I'd start with what the user actually needs.\"", "\"Here's where I'd push back a little.\"")
DEFERRALS = ("not sure about that part", "depends on the weather", "confirm that in writing")


def _new_pack(**kw):
    return render_pack(FACTS, [], BANK, [], do_not_say=do_not_say(NOTE), **kw)


def _old_pack(voice=None):
    """A pack as the code before this change wrote it: the old DO NOT SAY header and openers that defer."""
    new = render_pack(FACTS, [], BANK, [], do_not_say=[{"kind": "rule", "text": "Never mention: the second warehouse.",
                                                        "ref": "prep:L7"}])
    old = new.replace(DO_NOT_SAY_HEADER, LEGACY_DO_NOT_SAY_HEADERS[0])
    if voice:   # the old meeting body kept hedging openers: append the section without the new filter
        old = old.rstrip("\n") + "\n\n" + V.MEETING_HEADER + "\n" + voice.split("### Style examples")[0].strip() + "\n"
    return old


# ------------------------------------------------------------------------------------------ the rule texts


def test_do_not_say_system_rule_says_what_to_give_and_never_defers():
    rule = system_blocks("F", do_not_say=True)[0]["text"][len(SYSTEMS["F"]):]
    for clause in ("give no value for it", "answer with what the meeting pack does say about the topic",
                   "A question that an answer-bank entry answers is not a DO NOT SAY item",
                   "Never open the SAY line with a deferral", "DO NOT SAY wins over every other source",
                   "ABOUT ALEX RIVERA", "Never compute a total (years of experience, a count) from dates"):
        assert clause in rule, clause
    assert "confirm it in writing" not in rule
    # S, F and C still share one system text; D gets the same rule
    assert system_blocks("S", do_not_say=True) == system_blocks("F", do_not_say=True) == system_blocks("C", do_not_say=True)
    assert system_blocks("D", do_not_say=True)[0]["text"].endswith(rule)


def test_pack_header_says_what_to_give_and_never_defers():
    for clause in ("give no value for it", "answer with what the rest of this pack says about the topic",
                   "A question that an ANSWER BANK entry answers is not a DO NOT SAY item",
                   "Never open the SAY line with a deferral", "win over every other source",
                   "Never compute a total (years, counts) from dates", "\"instead:\" says what to give"):
        assert clause in DO_NOT_SAY_HEADER, clause
    assert "confirm it in writing" not in DO_NOT_SAY_HEADER
    assert all("confirm it in writing" in h for h in LEGACY_DO_NOT_SAY_HEADERS)


# ------------------------------------------------------------------------------------------ old packs at runtime


def _pack_block(req):
    return req["messages"][0]["content"][0]["text"]


def test_an_old_pack_gets_the_new_header_and_loses_hedging_openers_in_every_request():
    old = _old_pack(DEFER_PROFILE)
    assert LEGACY_DO_NOT_SAY_HEADERS[0] in old and all(d in old for d in DEFERRALS)
    reqs = [build_request(r, route_params("D" if r == "D" else "F"), old, [Turn("t1", "remote", "hello")], f"tail {r}")
            for r in ("S", "F", "C", "D", "F")]
    blocks = {_pack_block(q) for q in reqs}
    assert len(blocks) == 1     # one cached pack block for every tier and every request
    block = blocks.pop()
    assert DO_NOT_SAY_HEADER in block and LEGACY_DO_NOT_SAY_HEADERS[0] not in block
    assert not any(d in block for d in DEFERRALS)
    assert all(k in block for k in KEPT_OPENERS) and "Options only" in block
    # everything outside the header line and the opener list is untouched: a fact that holds "confirm" stays
    assert "Supplier to confirm on delivery" in block and "I send the figure after the call." in block
    assert block == prompt.PACK_HEADER + model_pack(old) + prompt.TRANSCRIPT_HEADER
    assert model_pack(old).count("\n## ") == old.count("\n## ")
    # the system text still carries the rule (the heading is unchanged) and stays one byte string per tier
    sys_text = [json.dumps(q["system"]) for q in reqs]
    assert sys_text[0] == sys_text[1] == sys_text[2] == sys_text[4] and "Never open the SAY line" in sys_text[3]


def test_model_pack_leaves_a_current_pack_alone_and_is_idempotent():
    new = _new_pack(voice=DEFER_PROFILE)
    assert model_pack(new) == new
    old = _old_pack(DEFER_PROFILE)
    assert model_pack(model_pack(old)) == model_pack(old)
    assert upgrade_do_not_say_header(new) == new
    assert V.without_deferral_openers(new) == new
    plain = render_pack(FACTS, [], BANK, [])
    assert model_pack(plain) == plain and _pack_block(build_request("F", route_params("F"), plain, [], "t")) == \
        prompt.PACK_HEADER + plain + prompt.TRANSCRIPT_HEADER


def test_the_old_header_is_only_rewritten_as_a_whole_line():
    quoted = "## SNIPPETS\n[s001] note | someone wrote: " + LEGACY_DO_NOT_SAY_HEADERS[0] + " in a draft\n"
    assert upgrade_do_not_say_header(quoted) == quoted
    first = LEGACY_DO_NOT_SAY_HEADERS[0] + "\n- x | prep:L1\n"
    assert upgrade_do_not_say_header(first) == DO_NOT_SAY_HEADER + "\n- x | prep:L1\n"


# ------------------------------------------------------------------------------------------ the STYLE GUIDE


def test_is_deferral_tells_hedges_from_openers():
    for line in ("\"I'm not sure about that part, I'd check it first.\"", "\"That depends on the stakes.\"",
                 "\"It depends.\"", "\"I'll get back to you on that.\"", "\"Let me check and confirm it in writing.\"",
                 "\"I don’t know that yet.\"", "\"I'd need to check.\""):
        assert V.is_deferral(line), line
    for line in KEPT_OPENERS + ("\"What I like is ...\"", "\"So the next step is simple.\"",
                                "\"Options only: use at most one per answer, vary them, and often use none.\""):
        assert not V.is_deferral(line), line


def test_new_packs_and_the_about_block_carry_no_openers():
    pack = _new_pack(voice=DEFER_PROFILE)
    style = pack[pack.index(V.VOICE_HEADING):]
    assert not any(x in style for x in (*DEFERRALS, *KEPT_OPENERS, "Options only")) and "Calm and plain-spoken" in style
    about = render_about_block("## WHO I AM\n- [m101] kiosk builder", DEFER_PROFILE)
    assert not any(x in about for x in (*DEFERRALS, *KEPT_OPENERS, "Options only")) and "Calm and plain-spoken" in about
    # the voice profile itself is not changed, and the sim pack (coach) keeps it as is
    assert all(d in V.render_voice_section(DEFER_PROFILE, "sim") for d in DEFERRALS)


# ------------------------------------------------------------------------------------------ the remedy


def test_an_unconfirmed_fact_keeps_the_remedy_of_its_marker():
    recs = {r["text"]: r for r in do_not_say(NOTE) if r["kind"] == "unconfirmed"}
    assert set(recs) == {"total years of kiosk work to quote", "earliest start date"}
    assert recs["total years of kiosk work to quote"]["instead"] == "name the dated jobs instead of a year count"
    assert "instead" not in recs["earliest start date"]     # a marker without a remedy gets none
    pack = _new_pack()
    line = next(ln for ln in pack.splitlines() if "total years of kiosk work" in ln)
    assert line == ("- unconfirmed: total years of kiosk work to quote (instead: name the dated jobs instead of a year "
                    "count) | prep:L14")
    assert "row 2" not in pack and "calendar" not in pack and "Then stop" not in pack
    # remedy words never reach the STYLE GUIDE filter (only rule lines do)
    assert "dated" not in V.do_not_say_terms(pack)


# ------------------------------------------------------------------------------------------ POSITIONS


def test_fixed_positions_reads_the_block_with_refs_and_continuations():
    pos = fixed_positions(NOTE)
    assert [p["ref"] for p in pos] == ["prep:L4", "prep:L5", "prep:L7"]
    assert pos[1]["text"] == "Rate: the client's budget first. I never name a figure first. I quote gross figures only."
    heading_form = ["# t", "", "## Fixed positions", "", "- Remote only.", "- Weekly demos.", "Some prose.", "- not a position"]
    assert [p["text"] for p in fixed_positions(heading_form)] == ["Remote only.", "Weekly demos."]
    assert fixed_positions(["# t", "", "## Opening", "- a bullet"]) == []


def test_pack_carries_positions_before_do_not_say_and_leaves_rules_to_that_section():
    rules, pos = do_not_say(NOTE), fixed_positions(NOTE)
    pack = render_pack(FACTS, [], BANK, [], do_not_say=rules, positions=pos)
    assert pack.index(POSITIONS_HEADER) < pack.index("## DO NOT SAY")
    section = pack[pack.index(POSITIONS_HEADER):pack.index("## DO NOT SAY")]
    assert "- Contract: a service agreement through my own studio. Both routes work. | prep:L4" in section
    assert "I quote gross figures only. | prep:L5" in section
    assert "second warehouse" not in section and "second warehouse" in pack[pack.index("## DO NOT SAY"):]
    # no positions: the pack is byte for byte what it was
    assert render_pack(FACTS, [], BANK, [], do_not_say=rules, positions=[]) == render_pack(FACTS, [], BANK, [],
                                                                                            do_not_say=rules)
    assert render_pack(FACTS, [], BANK, [], do_not_say=rules, positions=pos) == pack     # deterministic


def test_fit_pack_counts_positions_and_cuts_them_last():
    rules, pos = do_not_say(NOTE), fixed_positions(NOTE)
    facts = [{"id": f"f{i:03d}", "kind": "number", "text": f"Invented measure {i} " + "word " * 12, "value": str(i),
              "sources": [{"ref": f"prep:L{i}"}]} for i in range(1, 41)]
    full, full_tokens, _ = run(fit_pack(facts, [], BANK, [], count, cap=10**9, do_not_say=rules, positions=pos))
    assert POSITIONS_HEADER in full
    text, tokens, cut = run(fit_pack(facts, [], BANK, [], count, cap=int(full_tokens * 0.6), do_not_say=rules,
                                     positions=pos))
    assert tokens <= int(full_tokens * 0.6) and cut["facts"] > 0 and cut["positions"] == 0
    assert all(p["text"] in text for p in pos[:2])
    tiny, _, cut2 = run(fit_pack(facts, [], BANK, [], count, cap=1, do_not_say=rules, positions=pos))
    assert cut2["facts"] == len(facts) and cut2["positions"] > 0 and DO_NOT_SAY_HEADER in tiny


# ------------------------------------------------------------------------------------------ statement probe


def test_statement_probe_decides_from_the_current_turn_alone():
    tail = statement_tail("and they run it they run", "en")
    assert "Decide from the CURRENT TURN alone, never from an earlier question in the transcript" in tail
    statement_part = tail[tail.index("KIND: statement for everything else"):]
    for kind in ("a goodbye", "a cut-off phrase that asks nothing yet", "an answer to a question Alex Rivera asked"):
        assert kind in statement_part.split("Then write one line only")[0], kind
    assert tail.endswith("CURRENT TURN (finished): and they run it they run")
    # the instructions live in the tail only: the system text is the question path's
    assert system_blocks("F") == [{"type": "text", "text": SYSTEMS["F"]}]
