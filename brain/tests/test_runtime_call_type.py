"""What a call may read, by its type (runtime/call.py `LOADS`), checked on the requests that would be sent: the live tiers, Ask this
meeting and the memory Ask. The rule that matters: what he wants next and what he earns is in no request but an interview's.

The person, the figures and the companies are invented."""

from __future__ import annotations

import asyncio
import json
from pathlib import Path

import pytest
from test_runtime_helpers import FIX, Script, partial, settle, turn
from test_runtime_me import bytes_of, lib_ready, make, me_spec, run, session_dir, start, until
from test_runtime_memory_ask import idx  # noqa: F401 - fixture

from verse_brain.runtime.summary import holds_older_notes
from verse_brain.runtime.ask import AskRuntime, FakeAskClient
from verse_brain.runtime.call import LOADS, reads_more, resolve_call_type
from verse_brain.runtime.fake import default_responder, lines_script
from verse_brain.runtime.me import identity_only, is_wish, load_me, read_work_notes, without_wishes
from verse_brain.runtime.memory_ask import MemoryAskRuntime
from verse_brain.runtime.protocol import ListEmitter, parse_line
from verse_brain.runtime.transport import BadRequest, Offline, Overloaded

CORE = """## WHO I AM
[m001] Backend engineer who likes small services. | file:dana.md#L3
[m002] Languages: Portuguese native, English C1 | alex-rivera
[m003] Current job: Engineer at Larkspur Health | alex-rivera
[m004] Contract: permanent, 61,000 euros a year gross | alex-rivera
## PROJECTS
[m201] Harbor Ledger | Payments reconciliation service | led it | Python | 41,000 payments a month | file:dana.md#L13
[m202] Left Northwind because the salary promised was not paid. | file:dana.md#L14
## NUMBERS
[m401] number | Harbor Ledger processed about 41,000 payments a month. | 41000 | file:dana.md#L13
## LOOKING FOR
[m601] Open to a move to Porto. | file:dana.md#L28
[m602] Wants 75K and more ownership. | file:dana.md#L29
## ALEX RIVERA'S NOTES
[m701] Lead with Harbor Ledger when asked about my work. | alex-rivera
"""
WORK = "# Work notes\n\n## Facts\n- Ines owns the billing service.\n<!-- not for the model: ask Ines first -->\n"
LIBRARY = [{"id": "c1a0001", "ref": "file:dana.md", "source": "dana.md", "heading": "Projects", "text": "Harbor Ledger reconciles payments."},
           {"id": "c1a0002", "ref": "file:dana.md", "source": "dana.md", "heading": "Open questions", "text": "Asked for 75K at Quayside."},
           {"id": "c1a0003", "ref": "file:dana.md", "source": "dana.md", "heading": "Interviews so far", "text": "Quayside, second round."}]
PACK = "## QUESTION BANK\n[b001] Q (en): What is the Lantern plan?\nSAY: Lantern goes live in March.\n"

WISHES = ("Porto", "75K", "61,000", "salary", "Quayside")          # what he wants next and what he earns
CAREER = ("Harbor Ledger", "small services")
WORK_LINE = "Ines owns the billing service."


@pytest.fixture
def profile(tmp_path) -> Path:
    d = tmp_path / "profile"
    d.mkdir()
    (d / "me.md").write_text(CORE, encoding="utf-8")
    (d / "me.library.jsonl").write_text("".join(json.dumps(r) + "\n" for r in LIBRARY), encoding="utf-8")
    (d / "me.facts.jsonl").write_text(json.dumps({"id": "m401", "kind": "number", "text": "Harbor Ledger payments a month", "value": "41000"}) + "\n")
    (d / "work.md").write_text(WORK, encoding="utf-8")
    return d


def held(text: str, words) -> list[str]:
    return [w for w in words if w in text]


async def ask_live(tmp_path, profile, sdir, **extra):
    b, t, em, _ = make(tmp_path)
    await start(b, sdir, me=me_spec(profile), **extra)
    if b.lib is not None:
        await lib_ready(b)
    await b.handle({"type": "partial", "turn_id": "r1", "speaker": "remote", "text": "how do you reconcile the payments", "cue": True, "t_audio_end": 0.0})
    await turn(b, "r1", "how do you reconcile the payments in that project?", kind="question")
    await settle(b)
    return b, t, em


# ---------------------------------------------------------------- the type of a session
@pytest.mark.parametrize("raw, unprepared, want", [
    ({"call_type": "interview"}, True, "interview"), ({"call_type": "private"}, False, "private"), ({"call_type": "work"}, False, "work"),
    (None, True, "work"), (None, False, None), ({"call_type": "career"}, False, None), ({"call_type": "career"}, True, "work"),
    ({"call_type": 3}, False, None), ({"card_lines": 2}, False, None), ("broken", False, None),
])
def test_an_unprepared_call_is_work_and_a_prepared_one_is_never_work_by_itself(tmp_path, raw, unprepared, want):
    if raw is not None:
        (tmp_path / "call.json").write_text(json.dumps(raw) if raw != "broken" else "{no", encoding="utf-8")
    assert resolve_call_type(tmp_path, unprepared) == want


# ---------------------------------------------------------------- the live requests
@pytest.mark.parametrize("call_type, unprepared, career, wishes, work, bank", [
    ("interview", False, True, True, False, True), ("interview", True, True, True, False, True),
    ("work", False, False, False, True, True), ("work", True, False, False, True, False), (None, True, False, False, True, False),
    ("private", False, False, False, False, True), ("private", True, False, False, False, False),
    (None, False, True, False, False, True),
])
def test_every_request_of_a_call_holds_only_what_its_type_may_read(tmp_path, profile, call_type, unprepared, career, wishes, work, bank):
    sdir = session_dir(tmp_path, PACK, call_type=call_type)

    async def go():
        b, t, em = await ask_live(tmp_path, profile, sdir, mode="unprepared" if unprepared else "prepared")
        await b.handle({"type": "control", "action": "card_now"})       # the only card of a private call
        await settle(b)
        return b, t, em

    b, t, em = run(go())
    assert [c for c in t.calls if c.route in ("F", "S")], "no request was built"
    for c in t.calls:
        text = bytes_of(c.request)
        assert "Portuguese native" in text                                # the identity card is always there
        assert bool(held(text, CAREER)) == career
        assert (WORK_LINE in text) == work and "not for the model" not in text
        assert ("Lantern goes live in March" in text) == bank
        if not wishes:
            assert held(text, WISHES) == [], (call_type, c.route)
    if wishes:
        assert held(bytes_of(t.calls[0].request), ("Porto", "61,000", "salary")) == ["Porto", "61,000", "salary"]
    ready = em.of("status", state="ready")[0]
    assert ready["call_type"] == ("work" if unprepared and call_type is None else call_type)
    assert ready["work_notes"] is work and (ready["notes"] is not None) == bank


def test_only_an_interview_searches_his_files(tmp_path, profile):
    async def chunks(call_type, mode="prepared"):
        b, _, _, _ = make(tmp_path)
        await start(b, session_dir(tmp_path, PACK, call_type=call_type), me=me_spec(profile), mode=mode)
        return [c.id for c in b.lib.layer.chunks] if b.lib is not None else []

    assert run(chunks("interview")) == ["c1a0001", "c1a0002", "c1a0003"]
    assert run(chunks(None)) == run(chunks("work")) == run(chunks("private")) == run(chunks(None, "unprepared")) == []


def test_only_calls_that_read_the_career_profile_report_conflicts_with_it(tmp_path, profile):
    pack = PACK + "## FACTS\n[f001] number | Harbor Ledger payments a month | 52000 | prep:L4\n"

    async def go(call_type):
        b, _, em, _ = make(tmp_path)
        await start(b, session_dir(tmp_path, pack, call_type=call_type), me=me_spec(profile))
        return em.of("notice", kind="me_conflicts")

    assert run(go("interview")) and not run(go("work"))


# ---------------------------------------------------------------- the type is chosen during the call
def test_choosing_interview_in_an_unprepared_call_brings_the_profile_and_the_standing_prep(tmp_path, profile):
    sdir = session_dir(tmp_path, call_type=None)

    async def go():
        b, t, em = await ask_live(tmp_path, profile, sdir, mode="unprepared")
        before = len(t.calls)
        (sdir / "pack.md").write_text(PACK, encoding="utf-8")          # the app copies the standing prep, then tells the brain
        await b.handle(parse_line(json.dumps({"type": "control", "action": "call_type", "call_type": "interview"})))
        await turn(b, "r2", "what would you like to do next in your career?", kind="question")
        await settle(b)
        await b.handle({"type": "control", "action": "call_type", "call_type": "work"})
        n = len(t.calls)
        await turn(b, "r3", "and who looks after the billing service today?", kind="question")
        await settle(b)
        return t.calls[:before], t.calls[before:n], t.calls[n:], em

    work, interview, again, em = run(go())
    assert all(held(bytes_of(c.request), (*CAREER, *WISHES)) == [] for c in [*work, *again])
    assert interview and all("Porto" in bytes_of(c.request) and "Lantern goes live" in bytes_of(c.request) for c in interview)
    assert again and all("Lantern goes live" not in bytes_of(c.request) and WORK_LINE in bytes_of(c.request) for c in again)
    assert "how do you reconcile" in bytes_of(interview[0].request)      # the call itself goes on
    told = em.of("metric", stage="call_type")
    assert [m["call_type"] for m in told] == ["interview", "work"] and told[0]["notes"] == {"title": "", "answers": 0}


def test_an_unknown_or_repeated_choice_changes_nothing(tmp_path, profile):
    async def go():
        b, _, em, _ = make(tmp_path)
        await start(b, session_dir(tmp_path, PACK, call_type="work"), me=me_spec(profile))
        for v in ("work", "career", None, 4):
            await b.handle({"type": "control", "action": "call_type", "call_type": v})
        return b, em

    b, em = run(go())
    assert b.call_type == "work" and em.of("metric", stage="call_type") == []


# ---------------------------------------------------------------- what an earlier type started
ASKED = "how do you reconcile the payments in that project?"


def slow(info) -> Script:
    """Every answer names the type it was written under, by what its request holds, word by word."""
    if info.route not in ("S", "F", "D"):
        return default_responder(info)
    old = "OLD" if held(bytes_of(info.request), WISHES) else "NEW"
    head = "OPENER_OK" if info.route == "D" else f"SAY: {old} first words and then some more of it."
    return lines_script(f"{head}\n- {old} a point with a few words\n- {old} another point\nBANK: none", per_chunk=0.02)


def shown(em, start: int = 0) -> str:
    return "".join(e.get("text", "") for e in em.events[start:] if e["type"] in ("delta", "nudge", "summary"))


async def change(tmp_path, profile, to, *, when, before="interview", responder=slow, **cfg):
    """A call of type `before` in which `when(brain, transport, emitter)` runs up to the moment he changes the type to `to`."""
    b, t, em, _ = make(tmp_path, responder=responder, **cfg)
    await start(b, session_dir(tmp_path, PACK, call_type=before), me=me_spec(profile))
    if b.lib is not None:
        await lib_ready(b)
    await when(b, t, em)
    n, calls = len(em.events), len(t.calls)
    await b.handle({"type": "control", "action": "call_type", "call_type": to})
    return b, t, em, n, calls


@pytest.mark.parametrize("to, again", [("work", True), ("private", False)])
@pytest.mark.parametrize("words", [0, 3])
def test_an_answer_in_flight_stops_when_the_new_type_reads_less(tmp_path, profile, to, again, words):
    async def asked(b, t, em):
        await turn(b, "r1", ASKED, kind="question")
        await until(lambda: len(shown(em).split()) > words if words else any(c.tier == "F" for c in b.calls))

    async def go():
        b, t, em, n, calls = await change(tmp_path, profile, to, when=asked)
        await settle(b)
        return b, t, em, n, t.calls[calls:]

    b, t, em, n, after = run(go())
    assert "OLD" not in shown(em, n)
    assert ("OLD" in shown(em)) == bool(words), "what was on screen stays"
    assert ("NEW" in shown(em, n)) == again and bool(after) == again
    assert all(held(bytes_of(c.request), WISHES) == [] and ASKED in c.tail for c in after)
    if again:       # half a card keeps its id on the screen, so the new one comes under another
        turns = {e["turn_id"] for e in em.events[n:] if e["type"] == "delta"}
        assert turns == ({"now-1"} if words else {"r1"})


def test_an_answer_asked_for_with_the_key_is_asked_again_in_a_private_call(tmp_path, profile):
    async def asked(b, t, em):
        await turn(b, "m1", "hello", speaker="me")
        await turn(b, "r1", ASKED, addressee="other", kind="question")
        await b.handle({"type": "control", "action": "card_now"})

    async def go():
        b, _, em, n, _ = await change(tmp_path, profile, "private", when=asked)
        await settle(b)
        return shown(em, n)

    text = run(go())
    assert "NEW" in text and "OLD" not in text


def test_no_detail_is_added_to_a_card_of_the_earlier_type(tmp_path, profile):
    """The fast card is complete and its deep answer is being written: it would continue the old card."""
    def responder(info):
        script = slow(info)
        if info.route == "D":
            script.first_byte_delay = 1.0
        return script

    async def answered(b, t, em):
        await turn(b, "r1", ASKED, kind="question")
        await until(lambda: any(c.tier == "F" and c.done.is_set() for c in b.calls))
        assert any(c.tier == "D" and not c.done.is_set() for c in b.calls)

    async def go():
        b, t, em, n, calls = await change(tmp_path, profile, "work", when=answered, responder=responder)
        await settle(b)
        assert b._deciding == 0
        return shown(em, n), t.calls[calls:]

    assert run(go()) == ("", [])


@pytest.mark.parametrize("before, to", [("interview", "work"), ("work", "interview"), (None, "interview")])
def test_speculation_of_an_open_turn_never_becomes_the_card_of_another_type(tmp_path, profile, before, to):
    async def speaking(b, t, em):
        await partial(b, "r1", ASKED.rstrip("?"))
        await until(lambda: any(c.tier == "S" and c.done.is_set() for c in b.calls)
                    and any(c.tier == "D" and c.done.is_set() for c in b.calls))

    async def go():
        b, t, em, n, calls = await change(tmp_path, profile, to, when=speaking, before=before, d_stable_s=0.01)
        st = b.ts["r1"]
        assert st.s_calls == [] and st.d_call is None and st.me_hits == []
        await turn(b, "r1", ASKED, kind="question")
        await settle(b)
        return shown(em, n), [c.route for c in t.calls[calls:]], em

    text, routes, em = run(go())
    assert "F" in routes and em.of("select") == []
    assert ("OLD" if to == "interview" else "NEW") in text and ("NEW" if to == "interview" else "OLD") not in text


def test_an_answer_goes_on_when_the_new_type_reads_all_that_the_old_one_did(tmp_path, profile):
    async def asked(b, t, em):
        await turn(b, "r1", ASKED, kind="question")
        await until(lambda: "NEW" in shown(em))

    async def go():
        b, t, em, _, _ = await change(tmp_path, profile, "interview", when=asked, before=None)
        await settle(b)
        return [c for c in b.calls if c.tier == "F"], shown(em)

    fast, text = run(go())
    assert len(fast) == 1 and not fast[0].discarded and "NEW another point" in text


def test_a_failed_call_of_the_earlier_type_is_not_tried_again(tmp_path, profile):
    failing = []

    def responder(info):
        if info.route == "F" and not failing:
            failing.append(info)
            return Script(first_byte_delay=0.1, error=Overloaded("busy"))
        return slow(info)

    async def asked(b, t, em):
        await turn(b, "r1", ASKED, kind="question")
        await until(lambda: bool(failing))

    async def go():
        b, t, em, n, calls = await change(tmp_path, profile, "work", when=asked, responder=responder)
        await settle(b)
        return t.calls[calls:], shown(em, n)

    after, text = run(go())
    assert after and all(held(bytes_of(c.request), WISHES) == [] for c in after) and "OLD" not in text


@pytest.mark.parametrize("cut_by", ["call_type", "answer_route"])
@pytest.mark.parametrize("wait", [0, 0.05])
def test_a_regenerate_that_is_cut_off_always_reports_its_end_once(tmp_path, profile, cut_by, wait):
    """The app ignores the button until then. `wait` 0: cut before the request was even started."""
    def responder(info):
        script = slow(info)
        if "CARD NOW" in info.tail:
            script.first_byte_delay = 0.2
        return script

    async def pressed(b, t, em):
        await turn(b, "r1", ASKED, kind="question")
        await settle(b)
        await b.handle({"type": "control", "action": "regenerate", "turn": "r1"})
        await asyncio.sleep(wait)

    async def go():
        b, t, em, _ = make(tmp_path, responder=responder)
        await start(b, session_dir(tmp_path, PACK, call_type="interview"), me=me_spec(profile), answer_route="classic")
        await lib_ready(b)
        await pressed(b, t, em)
        await b.handle({"type": "control", "action": cut_by, "call_type": "work", "answer_route": "single"})
        await settle(b)
        return em

    em = run(go())
    # its details may be on screen already: then the brain asks again under an id of its own, which ends too
    begun = [m["turn_id"] for m in em.of("metric", stage="regenerate")]
    assert begun[0] == "now-1" and [m["turn_id"] for m in em.of("metric", stage="regenerate_done")] == begun


@pytest.mark.parametrize("key, to, asked", [(False, "private", False), (True, "private", True), (False, "work", True)])
def test_a_question_that_failed_offline_is_asked_again_only_where_cards_come_by_themselves(tmp_path, profile, key, to, asked):
    down = [True]

    def responder(info):
        return Script(error=Offline("down")) if down[0] and info.route in ("F", "D") else slow(info)

    async def failed(b, t, em):
        await turn(b, "r1", ASKED, addressee="other" if key else "me", kind="question")
        if key:
            await b.handle({"type": "control", "action": "card_now"})
        await settle(b)
        assert b.pending_turn is not None

    async def go():
        b, t, em, n, calls = await change(tmp_path, profile, to, when=failed, responder=responder)
        await settle(b)
        b.offline = down[0] = False
        b._retry_pending()
        await settle(b)
        return t.calls[calls:]

    assert bool(run(go())) == asked


@pytest.mark.parametrize("to, before", [("work", "interview"), ("interview", None)])
def test_notes_of_a_type_that_read_more_go_into_no_later_request(tmp_path, profile, to, before):
    notes = {"text": "DECISION: Ask for the Porto office first"}

    def responder(info):
        if info.tail.startswith("SUMMARIZE-INCREMENTAL"):
            return lines_script(notes["text"])
        if info.tail.startswith("SUMMARIZE-FINAL"):
            return Script(error=BadRequest("no")) if notes.get("fails") else lines_script("SUMMARY: They met.\nDECISION: Meet on Monday")
        return default_responder(info)

    async def noted(b, t, em):
        await turn(b, "r1", ASKED, kind="question")
        await turn(b, "m1", "with a small service", speaker="me")
        await settle(b)
        assert b.running.decisions == ["Ask for the Porto office first"]

    async def go(fails):
        notes.update(text="DECISION: Ask for the Porto office first", fails=fails)
        folder = tmp_path / str(fails)
        folder.mkdir()
        b, t, em, n, calls = await change(folder, profile, to, when=noted, before=before, responder=responder, summary_every_turns=2)
        notes["text"] = "ACTION: Dana — send the plan"
        await turn(b, "r2", "and who looks after the billing service today?", kind="question")
        await turn(b, "m2", "a colleague of mine", speaker="me")
        await settle(b)
        live = em.of("summary")[-1]
        await b.summarize()
        return b, t.calls[calls:], live, (b.session.path / "summary.md").read_text()

    for fails in (False, True):
        b, after, live, text = run(go(fails))
        asked = [c for c in after if c.tail.startswith("SUMMARIZE")]
        assert len(asked) == 2 and all(("Porto office" in c.tail) == (to == "interview") for c in asked)
        assert "ACTION: Dana — send the plan" in asked[1].tail
        assert live["decisions"] == ["Ask for the Porto office first"] and live["actions"] == ["Dana — send the plan"], "he still sees them"
        assert ("Porto office" in text) == fails and ("Meet on Monday" in text) != fails       # on disk until a merge takes their place


@pytest.mark.parametrize("second_fails", [False, True])
def test_a_summary_written_under_a_type_that_read_more_is_written_again(tmp_path, profile, second_fails):
    """No new turn after the change: the stored summary of the interview must not stand as the one of the work call."""
    answers = []

    def responder(info):
        if info.tail.startswith("SUMMARIZE-FINAL"):
            answers.append(info)
            if len(answers) == 1:
                return lines_script("SUMMARY: OLD words.\nDECISION: OLD decision")
            return Script(error=BadRequest("no")) if second_fails else lines_script("SUMMARY: NEW words.\nDECISION: NEW decision")
        return default_responder(info)

    async def summed(b, t, em):
        await turn(b, "r1", ASKED, kind="question")
        await settle(b)
        await b.summarize()

    async def go():
        b, *_ = await change(tmp_path, profile, "work", when=summed, responder=responder)
        await b.summarize()
        return (b.session.path / "summary.md").read_text()

    text = run(go())
    assert len(answers) == 2 and "OLD" not in answers[1].tail
    if second_fails:
        assert "OLD decision" in text and holds_older_notes(text)      # still there for him, and marked
    else:
        assert "NEW decision" in text and "OLD" not in text and not holds_older_notes(text)


@pytest.mark.parametrize("fails, wait", [(False, 0.3), (True, 0.3), (True, 0.0)])
def test_a_summary_cut_by_a_change_of_type_is_marked_however_it_ends(tmp_path, profile, fails, wait):
    async def go():
        gate = {}

        def responder(info):
            if info.tail.startswith("SUMMARIZE-INCREMENTAL"):
                return lines_script("DECISION: OLD decision")
            if info.tail.startswith("SUMMARIZE-FINAL"):
                gate["asked"] = True
                return Script(first_byte_delay=wait, chunks=[(0.0, "SUMMARY: OLD words.\nDECISION: OLD end\n")], error=BadRequest("no") if fails else None)
            return default_responder(info)

        async def merging(b, t, em):
            await turn(b, "r1", ASKED, kind="question")
            await turn(b, "m1", "with a small service", speaker="me")
            await settle(b)
            gate["task"] = asyncio.create_task(b.summarize())
            await until(lambda: "asked" in gate)

        b, *_ = await change(tmp_path, profile, "work", when=merging, responder=responder, summary_every_turns=2)
        await gate["task"]
        return (b.session.path / "summary.md").read_text(), b

    text, b = run(go())
    assert "OLD" in text and holds_older_notes(text) and not b._final_events


def test_a_type_reads_more_only_when_the_other_misses_something():
    kinds = list(LOADS)
    more = {(a, b) for a in kinds for b in kinds if reads_more(a, b)}
    assert more == {("interview", "work"), ("interview", "private"), ("interview", None), ("work", "interview"), ("work", "private"),
                    ("work", None), (None, "work"), (None, "private")}


# ---------------------------------------------------------------- no card by itself
def test_a_private_call_answers_only_on_the_key(tmp_path, profile):
    async def go():
        b, t, em, _ = make(tmp_path)
        await start(b, session_dir(tmp_path, bank=True, call_type="private"), me=me_spec(profile))
        base = len(t.calls)
        await partial(b, "r1", "can you tell me how Lantern handled bad invoices")
        await asyncio.sleep(0.05)
        await turn(b, "r1", "can you tell me how Lantern handled bad invoices?", kind="question")
        await b.handle({"type": "bank_hit", "turn_id": "r1", "bank_id": "b001", "score": 1.0})
        await turn(b, "r2", "we were all wondering about it at dinner", kind="statement")
        await settle(b)
        silent = len(t.calls) - base
        await b.handle({"type": "control", "action": "card_now"})
        await settle(b)
        return silent, t, em, b

    silent, t, em, b = run(go())
    assert silent == 0
    assert [c for c in t.calls if "dinner" in c.tail], "the key still answers"
    assert [t.text for t in b.turns][0].startswith("can you tell me how Lantern")


@pytest.mark.parametrize("lag, answered", [(None, True), (1.1, True), (5.0, True), (5.1, False), ("9", True)])
def test_words_older_than_five_seconds_get_no_card_by_themselves(tmp_path, lag, answered):
    async def go():
        b, t, em, _ = make(tmp_path, embedder=False)
        await start(b, FIX)
        base = len(t.calls)
        msg = {"type": "turn", "turn_id": "r1", "speaker": "remote", "text": "how did Lantern handle bad invoices?", "addressee": "me",
               "kind": "question", "t_audio_end": 0.0, **({} if lag is None else {"lag_s": lag})}
        await b.handle(msg)
        await settle(b)
        auto = len(t.calls) - base
        await b.handle({"type": "control", "action": "card_now"})
        await settle(b)
        return auto, len(t.calls) - base

    auto, total = run(go())
    assert (auto > 0) == answered and total > auto


# ---------------------------------------------------------------- questions after the call
@pytest.mark.parametrize("name, call_type, career, wishes, work, prep", [
    ("sample-first-interview", "interview", True, True, False, True), ("sample-standup", "work", False, False, True, True),
    ("sample-old-session", None, True, False, False, True), ("sample-family", "private", False, False, False, True),
    ("adhoc-20261005-1000-meeting", None, False, False, True, False), ("adhoc-20261005-1100-room", "interview", True, True, False, True),
])
def test_ask_this_meeting_reads_what_the_call_itself_could(tmp_path, profile, name, call_type, career, wishes, work, prep):
    d = tmp_path / name
    d.mkdir()
    (d / "pack.md").write_text(PACK, encoding="utf-8")
    if call_type:
        (d / "call.json").write_text(json.dumps({"call_type": call_type}), encoding="utf-8")

    async def go():
        rt = AskRuntime(FakeAskClient(), ListEmitter())
        await rt.handle({"type": "ask_start", "session_dir": str(d), "owner_name": "Alex Rivera", "title": "Sample", "date": "",
                         "me": {"core": str(profile / "me.md")}, "transcript": [], "model": "sonnet"})
        return bytes_of(rt.build_request("sonnet", "What did I promise?"))

    text = run(go())
    assert "Portuguese native" in text and "What did I promise?" in text
    assert bool(held(text, CAREER)) == career and (WORK_LINE in text) == work and ("Lantern goes live" in text) == prep
    assert bool(held(text, WISHES)) == wishes


def test_the_memory_ask_never_reads_what_he_wants_next_or_earns(idx, tmp_path, profile):  # noqa: F811
    async def go():
        rt = MemoryAskRuntime(FakeAskClient(), ListEmitter(), no_embed=True)
        await rt.handle({"type": "memory_ask_start", "db": str(idx[0]), "chat": str(tmp_path / "chat.jsonl"), "owner_name": "Alex Rivera",
                         "me": {"core": str(profile / "me.md")}, "scope": {"kind": "all"}, "model": "sonnet"})
        return bytes_of(rt.build_request("sonnet", "What did we decide?"))

    text = run(go())
    assert "Portuguese native" in text and "Harbor Ledger" in text and held(text, WISHES) == []


# ---------------------------------------------------------------- the pieces
def test_a_profile_without_an_identity_card_leaves_a_work_call_his_name_only():
    core = "## WHO I AM\n[m001] Backend engineer who likes small services. | file:dana.md#L3\n"
    assert identity_only(core).splitlines()[1:] == ["Name: Alex Rivera"]


@pytest.mark.parametrize("line", ["Asked for 60K gross.", "Wants €70k.", "RAL 45.000", "Il preavviso è di un mese", "Maaş beklentisi var",
                                  "It pays 400 euros a day", "Daily rate: 400", "Second interview at Quayside", "I am applying to Quayside"])
def test_lines_about_pay_and_applications_are_recognised(line):
    assert is_wish(line)


PAID = ["permanent, 61k", "61 p.a.", "45 hourly", "45 orari", "950 a settimana", "haftada 950", "EUR 61,000", "61.000 €", "permanent, 61 000", "permanent, 61000", "3.100 al mese", "61 all'anno", "61 mila annui",
        "aylık 3100", "yıllık 61 bin", "61 bin yıllık", "3100/ay", "61,000 TRY", "3 100 mensili",
        # the currency against the number
        "EUR61,000", "EUR61000", "CHF92000", "TL61000", "USD95", "95USD", "61kEUR", "61.000EUR", "€1950",
        # a figure that could be a year
        "2000 net", "net 2000", "2000 monthly", "permanent, 1950 net a month", "since 2021, 1950 net", "1950 aylık",
        # by the day and by the hour
        "430 al giorno", "95 all'ora", "günlük 430", "saatlik 95", "95/ora"]


@pytest.mark.parametrize("value", PAID)
@pytest.mark.parametrize("source", ["alex-rivera:2026-10-16", "file:dana.md#L3"])
def test_an_identity_line_with_an_amount_is_in_no_call_but_an_interview(value, source):
    core = f"## WHO I AM\n[m001] Home city: Porto | alex-rivera\n[m002] Contract: {value} | {source}\n"
    for text in (identity_only(core), without_wishes(core)):
        assert "Porto" in text and "Contract" not in text


@pytest.mark.parametrize("value", PAID)
def test_an_amount_is_left_out_under_every_identity_label(value):
    assert "Experience" not in identity_only(f"## WHO I AM\n[m002] Experience: {value} | alex-rivera:2026-10-16\n")


@pytest.mark.parametrize("label", ["Contract", "Current job"])
@pytest.mark.parametrize("value", ["permanent, sixty-one thousand", "altmış bin", "sessantamila", "duemilacinquecento al mese", "altmışbin", "sixty grand", "sixty-one a year", "quarantacinque lordi", "elli bin", "permanent, 2000", "permanent, 1950-2050", "permanent, 430", "up to 95", "9 an hour", "permanent, 5", "B2B, level 3",
                                   "since 2000 net", "since 1950 a month", "since 2000 al mese", "since 2018, 7 a day", "permanent since 04/2023",
                                   "from 2023-04-01", "since 2018-2020", "since 2000.50", "since 2000k", "1950 aylık", "2000 brüt, 2018'den beri"])
def test_any_number_but_a_plain_year_in_the_contract_or_the_job_is_left_out(label, value):
    assert label not in identity_only(f"## WHO I AM\n[m002] {label}: {value} | alex-rivera:2026-10-16\n")


@pytest.mark.parametrize("value", ["permanent since 2023", "since March 2023", "2023'ten beri", "2018'den beri", "dal 2019", ".NET engineer since 2018", "Robin Labs, permanent", "part-time contract", "University security team", "works on site", "tempo indeterminato", "süresiz sözleşme",
                                   "Engineer at Larkspur Health"])
def test_a_plain_year_in_the_contract_or_the_job_stays(value):
    for label in ("Contract", "Current job"):
        assert value in identity_only(f"## WHO I AM\n[m002] {label}: {value} | alex-rivera:2026-10-16\n")


@pytest.mark.parametrize("value", ["8 years, since 2018", "8 yıllık deneyim", "12 aylık sözleşme", "BSc, 108/110, 2014-2018", "Portuguese native, English C1", "12",
                                   "permanent since 04/2023", "41 countries", "MSc 2016", ".NET since 2018"])
def test_an_identity_line_without_an_amount_stays(value):
    core = f"## WHO I AM\n[m002] Experience: {value} | alex-rivera:2026-10-16\n"
    assert value in identity_only(core) and value in without_wishes(core)


@pytest.mark.parametrize("line", ["3.100 euro al mese", "61.000 all'anno", "61 mila annui", "aylık 3.100 euro", "yıllık 61 bin", "Contratto da 61k/anno", "EUR3100 al mese",
                                  # by the day and by the hour, and the currency against the number
                                  "430 al giorno", "430€ al giorno", "EUR430/giorno", "Made 61k at Larkspur", "Guadagnavo 61 mila euro", "Ayda 85 bin kazanıyordum", "95 all'ora", "95EUR all'ora", "430 euro giornalieri", "günlük 430",
                                  "günlük 430TL", "saatlik ₺950", "saati 95 TL", "430TL/gün", "95TL saatlik", "430TRY a day", "CHF95/h", "EUR61000 yearly"])
def test_pay_periods_in_italian_and_turkish_are_recognised(line):
    assert is_wish(line)


@pytest.mark.parametrize("line", ["Payments service, 41,000 payments a month", "Raised $125K for a start-up", "The crawl cost 7.20 euros", "Cut latency from 130 ms to 80 ms",
                                  "The application serves 12,000 monthly users", "Speaks Italian B1", "12 aylık bir proje", "Elaborava 41.000 pagamenti al mese",
                                  "günlük 430 ödeme işliyor", "saatlik 95 istek", "ogni giorno 300 ordini", "100 km/h on a track", "Made 3 apps", "3 ödül kazandı", "Haftada 3 gün Torino"])
def test_ordinary_career_lines_stay(line):
    assert not is_wish(line)


def test_the_layer_without_a_work_file_and_with_a_long_one(tmp_path, profile):
    assert "# Work notes" in load_me(me_spec(profile)).for_call("work").core
    (profile / "work.md").unlink()
    assert "WORK NOTES" not in load_me(me_spec(profile)).for_call("work").core
    long = tmp_path / "long.md"
    long.write_text("- one line of notes\n" * 1000, encoding="utf-8")
    text = read_work_notes(long)
    assert 7000 < len(text) <= 8000 and text.endswith("one line of notes")


def test_only_an_interview_loads_wishes():
    assert [k for k, v in LOADS.items() if v.wishes] == ["interview"]
    assert "LOOKING FOR" not in without_wishes(CORE)
