"""Live nudges: the money rule's context gate (`money_amounts`, `NudgeTracker._money`) and the floor guard (a nudge fired by the
other side's words waits until they have finished). Invented sentences only."""

from __future__ import annotations

import asyncio

import pytest

from test_nudges_engine import SCRIPT, nudge_session, play, responder
from test_runtime_helpers import make, partial, run, settle, start
from verse_brain.runtime.nudges import FLOOR_S, HOLD_MAX_S, Nudge, NudgeTracker, money_amounts, says_money


class Clock:
    def __init__(self) -> None:
        self.t = 100.0

    def __call__(self) -> float:
        return self.t


PAY = Nudge("n001", "Rate", "the daily rate or pay is being discussed now", ("salary", "pay", "rate", "budget"),
            ("Tell the pilot story first.", "Then name the range."), until="number")
TOOLS = Nudge("n002", "Stack", "she describes the project or its tools", ("tooling", "stack"), ("Ask which stack they use.",))
MINE = Nudge("n003", "Launch", "the owner talks about his launch", ("launch",), ("Mention the waitlist.",), who="me")


def tracker(*nudges: Nudge, clock: Clock | None = None, **kw) -> NudgeTracker:
    return NudgeTracker(list(nudges or (PAY, TOOLS)), clock=clock or Clock(), **kw)


def answer(ev, nid: str | None = None) -> str:
    sp, text = ev.window[-1]
    return f'NUDGE: {nid or ev.candidates[0]} | "{" ".join(text.split()[-5:])}" | {"them" if sp == "remote" else "me"}'


# ------------------------------------------------------------------------------------------------ money: amounts
@pytest.mark.parametrize("text,kinds", [
    ("around 5000 euros", ["currency"]),
    ("it was $120 a day", ["currency"]),
    ("fifty dollars an hour", ["currency"]),
    ("I was thinking 80k", ["km"]),
    ("ninety thousand", ["scaled"]),
    ("one hundred seventy, maybe two hundred fifty a day", ["bare", "bare"]),
    ("about 850 per day", ["bare"]),
    ("nearly two hundred sixty thousand dollars", ["currency"]),
    ("150 thousand euros a year", ["currency"]),
])
def test_money_amount_kinds(text, kinds):
    assert [k for k, _ in money_amounts(text)] == kinds


@pytest.mark.parametrize("text", [
    "the library ships with nearly four thousand sample files",
    "there were three three thousand and six hundred open tickets by then",
    "the app passed 80k downloads last spring",
    "the service handles three million requests a day",
    "we shipped it in 2024",
    "about 30 percent of them",
    "it took two hundred days",
    "three of them stayed",
    "the audit in nineteen ninety six went smoothly",
    "I have done this since twenty nineteen",
    "we plotted the P ninety nine response times",
    "the code was nine two five",
    "about ninety per cent of it",
])
def test_counted_things_and_years_are_not_amounts(text):
    assert money_amounts(text) == []


def test_says_money_contract_is_unchanged():
    assert says_money("120 thousand") and says_money("eighty five thousand francs") and not says_money("in 2026")


# ------------------------------------------------------------------------------------------------ money: the tracker's gate
def test_a_test_count_with_thousand_never_retires_even_after_a_pay_question():
    tr = tracker()
    tr.on_turn("r1", "remote", "Which day rate would suit you for this position?", 1.0)
    res = tr.on_turn("m1", "me", "Before that, we kept almost five thousand nightly checks on the previous product", 2.0)
    assert res.retired == [] and "n001" in tr.armed


def test_a_test_count_with_thousand_and_no_money_context_never_retires():
    tr = tracker()
    tr.on_turn("r1", "remote", "Tell me how you kept the quality high on that project.", 1.0)
    assert tr.on_turn("m1", "me", "We had three thousand checks running each night", 2.0).retired == []
    assert "n001" in tr.armed


def test_a_rate_in_number_words_after_a_pay_question_retires():
    tr = tracker()
    tr.on_turn("r1", "remote", "So what would your daily rate be for this?", 1.0)
    tr.on_turn("r2", "remote", "Roughly.", 2.0)                   # a one-word remote turn sits in between
    res = tr.on_turn("m1", "me", "I'd say one hundred seventy, maybe two hundred fifty", 3.0)
    assert res.retired == ["n001"] and "n001" not in tr.armed


def test_bare_amount_without_money_context_does_not_retire():
    tr = tracker()
    tr.on_turn("r1", "remote", "How big was the team on that project?", 1.0)
    assert tr.on_turn("m1", "me", "Maybe one hundred seventy at the peak", 2.0).retired == []


def test_scaled_amount_needs_context_from_the_last_long_remote_turn():
    tr = tracker()
    tr.on_turn("r1", "remote", "Tell me about the project you led.", 1.0)
    assert tr.on_turn("m1", "me", "It grew to ninety thousand in the first year", 2.0).retired == []
    tr2 = tracker()
    tr2.on_turn("r1", "remote", "And what salary are you hoping for?", 1.0)
    tr2.on_turn("r2", "remote", "Hmm.", 2.0)
    assert tr2.on_turn("m1", "me", "Around ninety thousand", 3.0).retired == ["n001"]


def test_a_nudge_key_in_the_same_turn_is_context():
    tr = tracker(Nudge("n001", "Budget", "the budget comes up", ("headcount plan",), ("Ask about the plan.",),
                       until="number"))
    assert tr.on_turn("r1", "remote", "Our headcount plan allows ninety thousand", 1.0).retired == ["n001"]


def test_currency_and_k_amounts_retire_without_context():
    for text in ("it should be around 5000 euros", "I was thinking 80k"):
        tr = tracker()
        tr.on_turn("r1", "remote", "Tell me about the project you led.", 1.0)
        assert tr.on_turn("m1", "me", text, 2.0).retired == ["n001"], text


# ------------------------------------------------------------------------------------------------ floor guard: tracker
def fire_from_remote(tr: NudgeTracker, text: str = "we use a custom stack for the client", t: float = 1.0, **kw):
    ev = tr.on_turn("r1", "remote", text, t, **kw).evaluation
    tr.launched(ev)
    return tr.judge(ev, answer(ev))


def test_guard_off_by_default_shows_at_once():
    tr = tracker()
    fire, why, _ = fire_from_remote(tr)
    assert why == "fired" and not fire.held and "n002" in tr.shown and tr.held is None


def test_remote_fire_waits_for_the_continuation_window():
    clock = Clock()
    tr = tracker(clock=clock, floor_s=FLOOR_S)
    fire, why, info = fire_from_remote(tr)
    assert why == "fired" and fire.held and info["held"] and "n002" not in tr.shown
    assert tr.cooling() and tr.release() == (None, "holding")
    clock.t += FLOOR_S + 0.1
    got, why = tr.release()
    assert why == "released" and got is fire and not got.held and got.turn_id == "r1" and "n002" in tr.shown


def test_open_remote_utterance_keeps_it_held():
    clock = Clock()
    tr = tracker(clock=clock, floor_s=FLOOR_S)
    fire_from_remote(tr)
    clock.t += FLOOR_S + 1
    assert tr.release(remote_open=True) == (None, "holding")


def test_a_continuation_restarts_the_window_and_the_newest_remote_turn_keeps_it():
    clock = Clock()
    tr = tracker(clock=clock, floor_s=FLOOR_S)
    fire_from_remote(tr)
    clock.t += 1.0
    tr.on_turn("r2", "remote", "and the team is spread over three offices", 2.0)
    clock.t += 1.0
    assert tr.release() == (None, "holding")             # 1 s after r2 closed
    clock.t += 0.6
    got, why = tr.release()
    assert why == "released" and got.turn_id == "r2"


def test_owner_taking_the_floor_releases_but_a_backchannel_does_not():
    tr = tracker(floor_s=FLOOR_S)
    fire_from_remote(tr)
    tr.on_turn("m1", "me", "yeah", 2.0)
    assert tr.release() == (None, "holding")
    tr.on_turn("m2", "me", "Right, that makes sense to me", 3.0)
    assert tr.release()[1] == "released"


def test_remote_turn_closed_by_the_owner_is_not_held():
    tr = tracker(floor_s=FLOOR_S)
    fire, why, _ = fire_from_remote(tr, closed_by="me")
    assert why == "fired" and not fire.held and tr.held is None


def test_a_nudge_from_the_owners_words_is_not_delayed():
    tr = tracker(PAY, MINE, floor_s=FLOOR_S)
    tr.on_turn("r1", "remote", "Tell me about your side project now please", 1.0)
    ev = tr.on_turn("m1", "me", "Sure, the launch went out last month", 2.0).evaluation
    tr.launched(ev)
    fire, why, _ = tr.judge(ev, answer(ev, "n003"))
    assert why == "fired" and not fire.held and fire.speaker == "me" and "n003" in tr.shown


def test_a_hold_outlives_the_judge_age_limit_and_shows_once_the_speaker_stops():
    clock = Clock()
    tr = tracker(clock=clock, floor_s=FLOOR_S)
    fire, why, _ = fire_from_remote(tr)
    assert why == "fired" and fire.held
    clock.t += tr.max_age_s + 4.0                        # 12 s on: past the judge's age limit, inside the hold ceiling
    assert tr.release(remote_open=True) == (None, "holding")
    got, why = tr.release(remote_open=False)
    assert why == "released" and got is fire and not got.held and "n002" in tr.shown and tr.held is None


def test_a_hold_past_the_ceiling_is_dropped_and_armed_again():
    clock = Clock()
    tr = tracker(clock=clock, floor_s=FLOOR_S)
    fire_from_remote(tr)
    clock.t += tr.hold_max_s + 0.1
    assert tr.hold_max_s == HOLD_MAX_S > tr.max_age_s
    got, why = tr.release(remote_open=True)
    assert why == "stale" and got.nudge.id == "n002"
    assert tr.held is None and "n002" in tr.armed and "n002" not in tr.fired and not tr.cooling()


def test_the_judge_still_drops_a_result_older_than_the_age_limit():
    clock = Clock()
    tr = tracker(clock=clock, floor_s=FLOOR_S)
    ev = tr.on_turn("r1", "remote", "we use a custom stack for the client", 1.0).evaluation
    tr.launched(ev)
    clock.t += tr.max_age_s + 0.1
    assert tr.judge(ev, answer(ev))[1] == "stale" and tr.held is None


def test_money_retires_a_held_nudge():
    tr = tracker(floor_s=FLOOR_S)
    ev = tr.on_turn("r1", "remote", "what about the salary for this role", 1.0).evaluation
    tr.launched(ev)
    assert tr.judge(ev, answer(ev, "n001"))[0].held
    tr.on_turn("r2", "remote", "we can do 90k", 2.0)
    got, why = tr.release()
    assert why == "retired" and got.nudge.id == "n001" and "n001" not in tr.armed


def test_a_newer_fire_drops_the_held_one():
    clock = Clock()
    tr = tracker(clock=clock, floor_s=FLOOR_S, cooldown_s=0.0)
    fire_from_remote(tr)
    ev = tr.on_turn("r2", "remote", "and the salary band is fixed", 2.0).evaluation
    tr.launched(ev)
    fire, why, _ = tr.judge(ev, answer(ev, "n001"))
    assert why == "fired" and fire.held and tr.held is fire
    assert tr.dropped == [("n002", "r1", "superseded")] and "n002" in tr.armed


# ------------------------------------------------------------------------------------------------ floor guard: engine
async def _k_done(b) -> None:
    for _ in range(200):
        if b._nudge_call is not None and b._nudge_call.done.is_set():
            return
        await asyncio.sleep(0.01)
    raise AssertionError("K call did not finish")


def test_engine_holds_until_the_other_side_has_finished(tmp_path):
    async def go():
        b, t, em = make(responder())
        clock = [1000.0]
        b._clock = lambda: clock[0]
        await start(b, nudge_session(tmp_path))
        await play(b, SCRIPT[:2])
        await b.handle({"type": "turn", "turn_id": "r2", "speaker": "remote", "addressee": "me", "t_audio_end": 20.0,
                        "closed_by": "quiet", "text": "Fine, so now the pay for this position."})
        await _k_done(b)
        assert em.of("nudge") == [] and b.nudges.held is not None
        await partial(b, "r3", "and before that I should say the team", cue=False)    # she keeps talking
        clock[0] += 2.0
        await asyncio.sleep(0.3)
        assert em.of("nudge") == []
        await b.handle({"type": "turn", "turn_id": "r3", "speaker": "remote", "addressee": "me", "t_audio_end": 24.0,
                        "closed_by": "quiet", "text": "and before that I should say the team is small."})
        await asyncio.sleep(0.3)
        assert em.of("nudge") == []                        # inside the continuation window
        clock[0] += FLOOR_S + 0.1
        await asyncio.sleep(0.3)
        assert [(e["id"], e["turn_id"]) for e in em.of("nudge")] == [("n001", "r3")]
        await settle(b)
    run(go())


def test_engine_owner_turn_releases_at_once(tmp_path):
    async def go():
        b, t, em = make(responder())
        clock = [1000.0]
        b._clock = lambda: clock[0]
        await start(b, nudge_session(tmp_path))
        await play(b, SCRIPT[:2])
        await b.handle({"type": "turn", "turn_id": "r2", "speaker": "remote", "addressee": "me", "t_audio_end": 20.0,
                        "text": "Fine, so now the pay for this position."})
        await _k_done(b)
        assert em.of("nudge") == []
        await b.handle({"type": "turn", "turn_id": "m2", "speaker": "me", "t_audio_end": 26.0,
                        "text": "Happy to, I have a story about that first."})
        assert [(e["id"], e["turn_id"]) for e in em.of("nudge")] == [("n001", "r2")]
        await settle(b)
    run(go())
