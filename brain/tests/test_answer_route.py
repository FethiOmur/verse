"""The single answer route (runtime/answer_route.py): what he sees for every row of its behaviour table, when a second request is sent and
who wins, what a new piece of the same utterance does, and what a key, another call type or the other route does to an open card. Every
message is checked against protocol/messages.json. Invented calls, scripted streams, no network."""

from __future__ import annotations

import asyncio
import json
import sys
from pathlib import Path

import pytest
from test_protocol_messages import MESSAGES, problems
from test_runtime_call_type import CORE, LIBRARY, WORK
from test_runtime_helpers import make, run, settle
from test_runtime_me import bytes_of, me_spec, session_dir

from verse_brain.models import OPUS_5_6, SONNET_5_6, request_params
from verse_brain.runtime import answer_prompt as AP
from verse_brain.runtime.fake import Script, default_responder, lines_script
from verse_brain.runtime.transport import AuthFailed, BadRequest, Offline, Overloaded, RateLimited

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "eval"))
import run_answers as R  # noqa: E402

PACK = ("## FACTS\n[f001] number | Seven kiosks run today. | 7 | prep:L4\n## ANSWER BANK\n[b001] Q (en): How many kiosks run today?\n"
        "SAY: Seven kiosks run today.\n")
CARD = "ASK: How many kiosks run today\nSAY: Seven run today. [f001]\n- Two are in Utrecht. [said]\n- The rest are in Ghent. [said]"
HEDGE_S, LIMIT_S = 0.08, 1.0
Q = "so how many kiosks run today"


class Line:
    """A responder with one script per request, in the order they are sent; the last one repeats. Anything but the answers gets the usual."""

    def __init__(self, *scripts) -> None:
        self.scripts = list(scripts) or ["SKIP"]
        self.n = 0

    def __call__(self, info):
        if info.route != "W":
            return default_responder(info)
        x = self.scripts[min(self.n, len(self.scripts) - 1)]
        self.n += 1
        return lines_script(x) if isinstance(x, str) else Script(error=x) if isinstance(x, Exception) else x


def late(text: str, first: float, per: float = 0.0) -> Script:
    return lines_script(text, first_byte_delay=first, per_chunk=per)


def stalls(text: str) -> Script:
    """Writes `text` at once and then nothing more."""
    return Script(chunks=[(0.0, text), (60.0, "never")])


def slow_points(delay: float = 0.3) -> Script:
    """The SAY line at once, the points of CARD later."""
    head, rest = CARD.split("- ", 1)
    return Script(chunks=[(0.0, head), (delay, "- " + rest)])


class Call:
    """A brain on the single route in a call of one type, with the messages the app would send."""

    def __init__(self, tmp_path, *scripts, call_type="interview", mode="prepared", pack=PACK, responder=None, **cfg) -> None:
        self.dir = session_dir(tmp_path, pack, call_type=call_type)
        self.b, self.t, self.em = make(responder or Line(*scripts), **{"answer_hedge_s": HEDGE_S, "answer_limit_s": LIMIT_S, **cfg})
        self.mode = mode

    async def start(self, route="single", **extra):
        await self.b.handle({"type": "start", "protocol": 1, "session_dir": str(self.dir), "lang": "en", "follow": False, "mode": self.mode,
                             "answer_route": route, **extra})
        await self.b.warmed()
        return self

    async def turn(self, tid, text=Q, speaker="remote", wait=True, **extra):
        await self.b.handle({"type": "turn", "turn_id": tid, "speaker": speaker, "text": text, "addressee": "unknown", "t_audio_end": 1.0,
                             "kind": "statement", **extra})
        if wait:
            await settle(self.b)

    async def partial(self, tid, text, **extra):
        await self.b.handle({"type": "partial", "turn_id": tid, "speaker": "remote", "text": text, "cue": True, "t_audio_end": 0.0, **extra})

    async def control(self, action, wait=True, **extra):
        await self.b.handle({"type": "control", "action": action, **extra})
        if wait:
            await settle(self.b)

    async def readable(self):
        """Waits until there is a card he can read."""
        for _ in range(400):
            if self.cards and self.cards[-1]["state"] == "partial":
                return
            await asyncio.sleep(0.005)
        raise AssertionError("no card to read")

    @property
    def cards(self) -> list[dict]:
        return self.em.of("card")

    @property
    def states(self) -> list[tuple]:
        return [(c["state"], c.get("reason")) if "reason" in c else c["state"] for c in self.cards]

    @property
    def asked(self) -> list:
        """The answer requests, in the order they were sent."""
        return [c for c in self.t.calls if c.route == "W"]

    def check(self) -> "Call":
        """Every message follows the contract, and the cards keep its order rules."""
        last: dict[str, dict] = {}
        for m in self.em.events:
            if m["type"] in MESSAGES:
                assert problems(m) == [], m
            assert m["type"] not in ("delta", "select", "covered", "follow", "opener_status")
            if m["type"] != "card":
                continue
            was = last.get(m["card_id"])
            if was is None:
                assert m["rev"] == 1
            else:
                assert m["rev"] - was["rev"] in (0, 1) and m["origin"] == was["origin"]
                assert was["state"] in ("waiting", "partial") or was["state"] == m["state"] == "final"
                assert m["turn_id"] == was["turn_id"] or m["rev"] > was["rev"]
                if "say" in was:
                    assert (m["rev"], m["say"]) == (was["rev"], was["say"]) and m["points"][:len(was["points"])] == was["points"]
            last[m["card_id"]] = m
        assert all(m["state"] not in ("waiting", "partial") for m in last.values()), "a card was begun and not ended"
        return self


def go(coro):
    c = run(coro)
    return c.check()


def tail(info) -> list[str]:
    return info.tail.splitlines()


# ---------------------------------------------------------------- the request
def test_the_live_call_and_the_replay_send_the_same_requests(tmp_path):
    """The replay is what was measured. The same call, once through each: every byte of every request is the same."""
    rows = [("r1", "remote", "Good morning to you both"), ("m1", "me", "Good morning"), ("r2", "remote", "So about the kiosks in town"),
            ("r3", "remote", "how many run today", "r2"), ("m2", "me", "Seven of them run today"), ("r4", "remote", "yeah"),
            ("r5", "remote", "and in which towns are they")]
    answers = {"Good morning to you both": "SKIP", "So about the kiosks in town": "SKIP", "how many run today": CARD, "and in which towns are they": "SKIP"}
    pack = tmp_path / "replay"
    pack.mkdir()
    (pack / "pack.md").write_text(PACK, encoding="utf-8")
    (pack / "transcript.jsonl").write_text("\n".join(json.dumps(
        {"turn_id": tid, "speaker": who, "text": text, "kind": "statement", "lang": "en", "run_start": 1e9, "t_audio_end": 10.0 * i,
         "t_wall": 1e9 + 10 * i, "ack": text == "yeah", **({"continues": of[0]} if of else {})}) for i, (tid, who, text, *of) in enumerate(rows)))
    replay = R.FakeClient(lambda req, n: R.fake_events(answers[req["messages"][0]["content"][-1]["text"].splitlines()[-2].split("TURN: ")[-1]]))
    arm = R.Arm(name="a", session=pack, pack=pack, call_type="interview", model=R.OPUS, zero_thinking=True)
    asyncio.run(R.replay(arm, replay, R.Budget(9)))

    async def live():
        c = Call(tmp_path, responder=lambda i: lines_script(answers[tail(i)[-2].split("TURN: ")[-1]]) if i.route == "W" else default_responder(i))
        await c.start()
        for tid, who, text, *of in rows:
            await c.turn(tid, text, who, **({"continues": of[0]} if of else {}), **({"ack": True} if text == "yeah" else {}))
        return c

    c = go(live())
    assert len(replay.requests) == 4 and [i.request for i in c.asked] == replay.requests
    assert [x["request"] for x in c.t.creates] == [{**r, "max_tokens": 0} for r in replay.warmed]
    assert "SAY: Seven run today." in tail(c.asked[-1])                       # the card on screen is quoted in both


def test_the_request_is_the_measured_one(tmp_path):
    async def play():
        c = await Call(tmp_path, "SKIP").start()
        await c.turn("r1")
        return c

    (i,) = go(play()).asked
    assert i.model == OPUS_5_6 and i.lane == 0
    assert {k: v for k, v in i.request.items() if k not in ("system", "messages")} == request_params("answer_single") == {
        "model": "claude-opus-5-6", "max_tokens": 800, "output_config": {"effort": "low"}, "betas": ["server-side-fallback-2026-07-01"], "fallbacks": "default"}
    assert i.request["system"][-1]["text"].endswith(AP.ZERO_THINKING)
    assert tail(i)[-2:] == [Q, "(Reply at once, without thinking.)"]


def test_the_single_route_reads_the_whole_pack_and_the_classic_one_the_short_one(tmp_path):
    async def play(route, short):
        c = Call(tmp_path, "SKIP")
        if short:
            (c.dir / "pack-classic.md").write_text("## FACTS\n[f001] short pack\n", encoding="utf-8")
        await c.start(route)
        await c.turn("r1", kind="question")
        return next(bytes_of(i.request) for i in c.t.calls if i.route in ("W", "F"))

    assert "Seven kiosks run" in run(play("single", True)) and "Seven kiosks run" in run(play("classic", False))
    text = run(play("classic", True))
    assert "short pack" in text and "Seven kiosks run" not in text


@pytest.mark.parametrize("call_type, mode, career, wishes, work, prep", [
    ("interview", "prepared", True, True, False, True), ("interview", "unprepared", True, True, False, True), ("work", "prepared", False, False, True, True),
    ("work", "unprepared", False, False, True, False), ("private", "prepared", False, False, False, True),
    ("private", "unprepared", False, False, False, False), (None, "prepared", True, False, False, True)])
def test_every_request_holds_only_what_the_call_type_may_read(tmp_path, call_type, mode, career, wishes, work, prep):
    async def play():
        c = await Call(tmp_path, CARD, call_type=call_type, mode=mode).start(me=me_spec(profile(tmp_path)))
        await c.turn("r1")
        await c.control("card_now")
        return c

    c = go(play())
    assert c.asked and c.t.creates
    for request in [i.request for i in c.asked] + [x["request"] for x in c.t.creates]:
        text = bytes_of(request)
        assert "Portuguese native" in text                                    # the identity card is always there
        assert ("small services" in text) == career and ("75K" in text) == wishes and ("Ines owns" in text) == work
        assert ("Seven kiosks run" in text) == prep
        assert "61,000" not in text or wishes


def profile(tmp_path) -> Path:
    d = tmp_path / "profile"
    d.mkdir(exist_ok=True)
    (d / "me.md").write_text(CORE, encoding="utf-8")
    (d / "me.library.jsonl").write_text("".join(json.dumps(r) + "\n" for r in LIBRARY), encoding="utf-8")
    (d / "me.facts.jsonl").write_text("", encoding="utf-8")
    (d / "work.md").write_text(WORK, encoding="utf-8")
    return d


# ---------------------------------------------------------------- the behaviour table
@pytest.mark.parametrize("answer, interview, work", [
    (CARD, ["waiting", "partial", "partial", "partial", "final"], ["waiting", "partial", "partial", "partial", "final"]),
    ("SKIP", [], []),
    ("MAYBE: Your view on kiosks", ["hint"], []),
    ("SAY: Seven run today.", ["partial", "final"], ["partial", "final"]),
    ("ASK: Your licence\nNOFACT", ["waiting", "nofact"], ["waiting", ("none", "withdrawn")]),
])
def test_what_each_first_line_shows(tmp_path, answer, interview, work):
    async def play(call_type):
        c = await Call(tmp_path, answer, call_type=call_type).start()
        await c.turn("r1")
        return c

    a, b = go(play("interview")), go(play("work"))
    assert (a.states, b.states) == (interview, work)
    assert len(a.asked) == len(b.asked) == 1
    if answer == CARD:
        assert a.cards[-1] | {"card_id": ""} == {
            "type": "card", "card_id": "", "turn_id": "r1", "rev": 1, "origin": "auto", "state": "final", "ask": "How many kiosks run today",
            "say": "Seven run today.", "points": ["Two are in Utrecht.", "The rest are in Ghent."], "covered": []}


@pytest.mark.parametrize("bad, error", [("Here is a card for you", "malformed"), ("", "no_answer"), ("NOFACT", "malformed"), ("ASK: Your licence\nSAY: NONE", "say_dropped"),
                                        ("ASK: Your licence\n- only a point", "no_answer"), (Offline("reset"), "offline"),
                                        (stalls("ASK: Your lic"), "timeout")])
def test_an_unusable_answer_is_asked_once_more_on_the_other_connection(tmp_path, bad, error, monkeypatch):
    monkeypatch.setenv("VERSE_EVENTS", "1")

    async def play(second, call_type):
        c = await Call(tmp_path, bad, second, call_type=call_type, answer_hedge_s=9).start()
        await c.turn("r1")
        await c.b.shutdown()
        return c

    c = go(play(CARD, "work"))
    assert c.cards[-1]["state"] == "final" and [i.lane for i in c.asked] == [0, 1] and {i.model for i in c.asked} == {OPUS_5_6}
    lines = [json.loads(x) for x in (c.dir / "calls.jsonl").read_text().splitlines()]
    assert [x["error"] for x in lines if x["tier"] == "W"] == [error, None]
    # both fail: an interview says so on any turn, a work call only once a header was up
    header = isinstance(bad, str) and bad.startswith("ASK")
    assert go(play(bad, "interview")).states[-1] == ("none", "failed")
    assert go(play(bad, "work")).states[-1:] == ([("none", "failed")] if header else [])


def test_three_failures_in_a_row_become_one_lasting_state_until_an_answer_works(tmp_path):
    async def play():
        c = await Call(tmp_path, *["nonsense here"] * 8, "SKIP", call_type="work").start()
        for n in range(1, 6):
            await c.turn(f"r{n}")
        return c

    c = go(play())
    after_start = c.em.of("status")[2:]
    assert [(s["state"], s.get("reason")) for s in after_start] == [("error", "answers_failing"), ("ready", None)]
    assert after_start[1]["answer_route"] == "single" and c.cards == []        # silent failures count too


def test_a_turn_without_a_question_costs_nothing(tmp_path):
    async def play():
        c = await Call(tmp_path, CARD).start()
        await c.turn("r1", "I see what you mean there", ack=True)
        await c.turn("r2", "Good point")
        await c.turn("r3", lag_s=7.5)
        n = len(c.asked)
        await c.turn("r4", "And why?")                                # short, but it asks
        await c.turn("r5", "and the thing you", kind="fragment")      # real questions arrive as fragments
        return n, c

    n, c = run(play())
    assert n == 0 and [i.tail.splitlines()[-2] for i in c.check().asked] == ["And why?", "and the thing you"]


def test_a_private_call_answers_only_the_key(tmp_path):
    async def play():
        c = await Call(tmp_path, CARD, call_type="private").start()
        await c.partial("r1", "Shall we take the early")
        await c.turn("r1", "Shall we take the early ferry?", kind="question")
        silent = len(c.t.calls), len(c.cards)
        await c.control("card_now")
        return silent, c

    silent, c = run(play())
    c.check()
    assert silent == (0, 0) and {(m["origin"], m["turn_id"]) for m in c.cards} == {("now", "r1")} and c.states[-1] == "final"


# ---------------------------------------------------------------- slow, stalled, refused
def test_a_slow_request_gets_a_duplicate_and_the_first_say_line_wins(tmp_path):
    async def play(*scripts):
        c = await Call(tmp_path, *scripts).start()
        await c.turn("r1")
        return c

    c = go(play(late(CARD, 0.8), CARD))
    assert [(i.model, i.lane) for i in c.asked] == [(OPUS_5_6, 0), (OPUS_5_6, 1)] and c.asked[0].request == c.asked[1].request
    assert c.states == ["waiting", "partial", "partial", "partial", "final"] or c.states == ["partial", "partial", "partial", "final"]
    assert c.asked[1].t_open - c.asked[0].t_open >= HEDGE_S - 0.01
    assert len(go(play(CARD)).asked) == 1                              # a quick answer has none


def test_the_duplicate_decides_nothing_while_the_first_request_is_at_work(tmp_path):
    async def play(first, second):
        c = await Call(tmp_path, first, second).start()
        await c.turn("r1")
        return c

    assert go(play(late(CARD, 0.2), "SKIP")).states[-1] == "final"                      # a SKIP that came first does not count
    assert go(play(late("SKIP", 0.2), late("ASK: Something else", 0.0, 0.0))).states == []     # nor does a header alone
    assert go(play(Script(first_byte_delay=0.2, error=Offline("reset")), "SKIP")).states == []  # until the first one is gone


def test_a_stall_after_the_header_is_taken_over_with_the_header_of_the_winner(tmp_path):
    async def play(second):
        c = await Call(tmp_path, stalls("ASK: How many kiosks run today\n"), second).start()
        await c.turn("r1")
        return c

    c = go(play(CARD))
    assert [m["rev"] for m in c.cards] == [1] * len(c.cards) and c.states[0] == "waiting" and c.states[-1] == "final"
    c = go(play("ASK: Where they stand\nSAY: In Utrecht and Ghent."))
    assert [(m["state"], m["rev"], m["ask"]) for m in c.cards] == [
        ("waiting", 1, "How many kiosks run today"), ("partial", 2, "Where they stand"), ("final", 2, "Where they stand")]


@pytest.mark.parametrize("refused", [RateLimited("429", status=429, retry_after=30), Overloaded("529", status=529), Overloaded("500", status=500),
                                     BadRequest("400", status=400), lines_script("", stop_reason="refusal")])
def test_a_refused_request_goes_to_the_other_model_at_once(tmp_path, refused):
    async def play():
        c = await Call(tmp_path, refused, CARD, answer_hedge_s=9).start()
        await c.turn("r1")
        return c

    c = go(play())
    assert [i.model for i in c.asked] == [OPUS_5_6, SONNET_5_6] and c.states[-1] == "final"
    assert c.asked[1].t_open - c.asked[0].t_open < 1             # no wait for the duplicate (9 s here)
    a, b = (i.request for i in c.asked)
    assert a["system"] == b["system"] and a["messages"] == b["messages"] and b["output_config"] == {"effort": "low"}
    assert not [s for s in c.em.of("status") if s["state"] not in ("warming", "ready")]


def test_a_break_after_the_say_line_ends_the_card_with_what_is_complete(tmp_path):
    async def play():
        c = await Call(tmp_path, stalls("ASK: How many\nSAY: Seven run today.\n- Two are in")).start()
        await c.turn("r1")
        return c

    c = go(play())
    assert c.states[-1] == "final" and c.cards[-1]["points"] == [] and len(c.asked) == 1


def test_five_late_answers_do_not_change_the_model_but_three_refusals_do(tmp_path):
    async def play(first, **cfg):
        def responder(i):
            if i.route != "W":
                return default_responder(i)
            return first() if i.model == OPUS_5_6 and i.lane == 0 else lines_script(CARD)

        c = await Call(tmp_path, responder=responder, **cfg).start()
        for n in range(5):
            await c.turn(f"r{n}")
        k = len(c.asked)
        await c.turn("r9")
        return c, c.asked[k]

    c, last = run(play(lambda: late(CARD, 0.2)))
    assert c.check() and last.model == OPUS_5_6
    c, last = run(play(lambda: late(CARD, 60), answer_hedge_s=9, answer_limit_s=0.1))       # nothing at all in the time there is
    assert c.check() and last.model == OPUS_5_6
    c, last = run(play(lambda: Script(error=Overloaded("529", status=529))))
    assert c.check() and last.model == SONNET_5_6 and [i.model for i in c.asked].count(OPUS_5_6) == 3


def test_a_rejected_key_ends_the_answers_and_the_open_card(tmp_path):
    async def play():
        c = await Call(tmp_path, AuthFailed("401", status=401)).start()
        await c.control("card_now", wait=False)
        await c.turn("r1")
        return c

    c = go(play())
    assert c.b.halted == "error" and c.em.of("status")[-1]["reason"] == "invalid_api_key" and len(c.asked) == 1


def test_without_a_connection_the_question_is_asked_again_when_it_is_back(tmp_path):
    async def play():
        c = await Call(tmp_path, Offline("down"), Offline("down"), CARD).start()
        await c.turn("r1")
        failed = list(c.states), c.em.of("status")[-1]["state"]
        c.b.offline = False
        c.b.writer.back_online()
        await settle(c.b)
        return failed, c

    failed, c = run(play())
    c.check()
    assert failed == ([("none", "failed")], "offline") and c.states[-1] == "final" and len({m["card_id"] for m in c.cards}) == 2


# ---------------------------------------------------------------- pieces of one utterance
SLOW = late(CARD, 0.05)


def test_an_acknowledgement_between_changes_nothing(tmp_path):
    async def play():
        c = await Call(tmp_path, SLOW).start()
        await c.turn("r1", wait=False)
        await asyncio.sleep(0.01)
        await c.turn("r2", "yeah", continues="r1", ack=True)
        return c

    c = go(play())
    assert len(c.asked) == 1 and c.cards[-1]["state"] == "final" and c.cards[-1]["turn_id"] == "r1"


def test_a_piece_before_the_say_line_starts_the_same_card_again_with_the_joined_words(tmp_path):
    async def play(second):
        c = await Call(tmp_path, stalls("ASK: How many kiosks run today\n"), second, answer_hedge_s=9).start()
        await c.turn("r1", "So about the kiosks in town", wait=False)
        await asyncio.sleep(0.02)
        await c.turn("r2", "how many run today", continues="r1")
        return c

    c = go(play(CARD))
    assert tail(c.asked[1])[-3:-1] == ["So about the kiosks in town", "NEWEST PIECE OF THE SAME TURN: how many run today"]
    assert len({m["card_id"] for m in c.cards}) == 1
    assert [(m["state"], m["rev"], m["turn_id"]) for m in c.cards][:2] == [("waiting", 1, "r1"), ("partial", 2, "r2")]     # the same header: said once
    changed = go(play("ASK: Where they stand\nSAY: In Ghent."))
    assert [(m["state"], m["rev"], m["ask"]) for m in changed.cards][1] == ("waiting", 2, "Where they stand")


@pytest.mark.parametrize("call_type, end", [("interview", ("hint", "withdrawn")), ("work", ("none", "withdrawn"))])
def test_a_request_they_take_back_closes_the_header(tmp_path, call_type, end):
    async def play():
        c = await Call(tmp_path, stalls("ASK: How many kiosks run today\n"), "SKIP", call_type=call_type).start()
        await c.turn("r1", wait=False)
        await asyncio.sleep(0.02)
        await c.turn("r2", "no wait that was another project", continues="r1")
        return c

    c = go(play())
    assert c.states == ["waiting", end] and (c.cards[-1]["rev"], c.cards[-1]["turn_id"]) == (2, "r2")
    assert c.cards[-1].get("ask") == ("How many kiosks run today" if call_type == "interview" else None)


def test_a_piece_after_the_say_line_leaves_the_card_and_sees_it(tmp_path):
    async def play(second):
        c = await Call(tmp_path, slow_points(), second, answer_hedge_s=9, answer_limit_s=5).start()
        await c.turn("r1", wait=False)
        await c.readable()
        await c.turn("r2", "and the ones that opened last summer", continues="r1")
        return c

    c = go(play("SKIP"))
    assert len({m["card_id"] for m in c.cards}) == 1 and c.cards[-1]["points"] == ["Two are in Utrecht.", "The rest are in Ghent."]
    assert "SAY: Seven run today." in tail(c.asked[1])
    c = go(play("ASK: The newest ones\nSAY: Two opened last summer."))
    assert [m["say"] for m in c.cards if m["state"] == "final"] == ["Seven run today.", "Two opened last summer."]


def test_a_newer_question_takes_the_place_of_one_without_an_answer(tmp_path):
    async def play(second):
        c = await Call(tmp_path, stalls("ASK: How many kiosks run today\n"), second, answer_hedge_s=9, answer_limit_s=0.5).start()
        await c.turn("r1", wait=False)
        await asyncio.sleep(0.02)
        await c.turn("r2", "and in which towns are they")
        return c

    c = go(play("ASK: Which towns\nSAY: Utrecht and Ghent."))
    assert c.states == ["waiting", ("none", "withdrawn"), "waiting", "partial", "final"]
    assert c.cards[0]["card_id"] == c.cards[1]["card_id"] != c.cards[2]["card_id"]
    assert len(go(play("SKIP")).asked) == 3                             # a turn that asks nothing takes nothing away: r1 is tried again


# ---------------------------------------------------------------- his keys
def test_answer_now_takes_the_open_turn_and_its_end_brings_no_second_card(tmp_path):
    async def play(rest):
        c = await Call(tmp_path, CARD).start()
        await c.partial("r1", Q)
        await c.control("card_now")
        await c.turn("r1", Q + rest)
        return c

    c = go(play(""))
    assert len(c.asked) == 1 and {(m["origin"], m["turn_id"]) for m in c.cards} == {("now", "r1")}
    assert AP.KEY_PRESSED in tail(c.asked[0]) and "SKIP" in AP.KEY_PRESSED
    assert len(go(play(" and which of them did you open yourself last summer")).asked) == 2      # they went on: that is a turn of its own


def test_answer_now_with_nothing_heard(tmp_path):
    async def play():
        c = await Call(tmp_path, CARD).start()
        await c.control("card_now")
        return c

    c = go(play())
    assert c.asked == [] and c.states == [("none", "nothing_heard")] and c.cards[0]["turn_id"] == ""


def test_a_key_press_never_ends_in_silence(tmp_path):
    async def play(*scripts, call_type="work"):
        c = await Call(tmp_path, "SKIP", *scripts, call_type=call_type).start()
        await c.turn("r1")
        await c.control("card_now")
        return c

    assert go(play("SKIP", "MAYBE: x")).states == [("none", "failed")]
    assert go(play("SKIP", CARD)).states[-1] == "final"
    assert go(play("ASK: Your licence\nNOFACT")).states == ["waiting", "nofact"]           # asked for, so also in a work call


def test_answer_now_replaces_the_open_card_and_twice_is_once(tmp_path):
    async def play():
        c = await Call(tmp_path, stalls("ASK: How many kiosks run today\n"), late(CARD, 0.05), answer_hedge_s=9).start()
        await c.turn("r1", wait=False)
        await asyncio.sleep(0.02)
        await c.control("card_now", wait=False)
        await c.control("card_now")
        return c

    c = go(play())
    assert c.states[:2] == ["waiting", ("none", "withdrawn")] and c.states[-1] == "final" and len(c.asked) == 2
    assert [m["origin"] for m in c.cards][:3] == ["auto", "auto", "now"]


def test_a_new_answer_to_the_card_on_screen(tmp_path):
    async def play():
        c = await Call(tmp_path, CARD, "SKIP", CARD).start(lang_auto=True)
        await c.turn("r1", "So about the kiosks in town how many")
        await c.turn("r2", "run today", continues="r1", kind="question")
        press = {"turn": "r1", "lang": "it", "reset": True, "avoid": "whatever the app remembers"}
        await c.control("regenerate", wait=False, **press)
        await c.control("regenerate", **press)                         # one at a time
        await c.turn("r3", "and in which towns are they")
        return c

    c = go(play())
    again = c.asked[2]
    assert len(c.asked) == 4 and tail(again)[0] == "Language: Italian" == tail(c.asked[3])[0]
    assert tail(again)[-3:-1] == ["So about the kiosks in town how many", "NEWEST PIECE OF THE SAME TURN: run today"]     # the whole utterance
    k = tail(again).index(AP.ANOTHER_ANSWER)
    assert tail(again)[k + 1] == "SAY: Seven run today." and "THE CARD ON HIS SCREEN:" not in tail(again)
    assert "whatever the app remembers" not in again.tail
    assert {(m["origin"], m["turn_id"]) for m in c.cards if m["origin"] != "auto"} == {("regenerate", "r1")}


def test_a_new_answer_in_a_restarted_brain_uses_the_words_and_not_the_old_line(tmp_path):
    async def play(**extra):
        c = await Call(tmp_path, CARD).start()
        await c.control("regenerate", turn="r12", avoid="We earn a lot.", **extra)
        return c

    c = go(play(question=Q))
    assert tail(c.asked[0])[-2] == Q and "We earn a lot." not in c.asked[0].tail and c.cards[-1]["turn_id"] == "r12"
    assert go(play()).states == [("none", "nothing_heard")]


# ---------------------------------------------------------------- the call changes
def test_a_header_of_the_older_type_is_not_put_on_the_new_answer(tmp_path):
    async def play():
        c = await Call(tmp_path, stalls("ASK: The secret pay question\n"), "SAY: Seven run today.", "SKIP", answer_hedge_s=9).start(me=me_spec(profile(tmp_path)))
        await c.turn("r1", wait=False)
        for _ in range(400):
            if c.cards:
                break
            await asyncio.sleep(0.005)
        assert c.cards[-1]["ask"] == "The secret pay question"
        await c.control("call_type", call_type="work")
        n = len(c.cards)
        await c.turn("r2", "and which of them is open on a Sunday?")
        assert c.b.writer.shown and all("secret" not in (x.card.ask or "") for x in c.b.writer.shown)
        assert "secret" not in c.asked[-1].tail and n
        return c

    go(play())


@pytest.mark.parametrize("to, states, asked", [
    ("work", ["waiting", ("none", "withdrawn")], 2),                   # asked again under the new type, and there it is a SKIP
    ("private", ["waiting", ("none", "withdrawn")], 1),
])
def test_a_header_does_not_outlive_the_call_type_it_was_written_under(tmp_path, to, states, asked):
    async def play():
        c = await Call(tmp_path, stalls("ASK: How many kiosks run today\n"), "SKIP", answer_hedge_s=9).start(me=me_spec(profile(tmp_path)))
        await c.turn("r1", wait=False)
        await asyncio.sleep(0.02)
        await c.control("call_type", call_type=to)
        return c

    c = go(play())
    assert (c.states, len(c.asked)) == (states, asked) and len({m["card_id"] for m in c.cards}) == 1
    if asked == 2:
        assert "small services" in bytes_of(c.asked[0].request) and "small services" not in bytes_of(c.asked[1].request)
        assert "Call: work" in tail(c.asked[1]) and c.cards[-1]["rev"] == 2


def test_nothing_written_under_a_type_that_read_more_is_quoted_again(tmp_path):
    async def play(to):
        c = await Call(tmp_path, slow_points(), "SAY: In Ghent.", answer_hedge_s=9, answer_limit_s=5).start(me=me_spec(profile(tmp_path)))
        await c.turn("r1", wait=False)
        await c.readable()
        await c.control("call_type", wait=False, call_type=to)
        ended = c.cards[-1]["state"]
        await c.turn("r2", "and in which towns are they")
        await c.control("regenerate", turn="r1", avoid="Seven run today.")
        return ended, c

    ended, c = run(play("work"))
    c.check()
    assert ended == "final" and all("Seven run today." not in i.tail for i in c.asked[1:])       # the card stays, its words go nowhere
    ended, c = run(play("interview"))
    assert ended == "partial" and all("Seven run today." in i.tail for i in c.check().asked[1:])


OLD, NEW = "Seven run today in the secret place of mine.", "A plain line about work."


def written_under(info) -> Script:
    """Every tier of both routes. A card says OLD when its request reads the interview's profile, else NEW."""
    say = OLD if "small services" in bytes_of(info.request) else NEW
    if info.route == "W":
        return lines_script(f"ASK: How many kiosks\nSAY: {say}\n- {say}")
    if info.route in ("S", "F", "V"):
        return lines_script(f"KIND: question\nSAY: {say}\n- {say}\nBANK: none")
    return lines_script(f"OPENER_OK\n- {say}") if info.route == "D" else default_responder(info)


@pytest.mark.parametrize("first", ["single", "classic"])
@pytest.mark.parametrize("then", ["single", "classic"])
@pytest.mark.parametrize("type_first", [True, False])
@pytest.mark.parametrize("to", ["work", "private"])
def test_no_line_on_screen_crosses_to_a_type_that_reads_less_on_either_route(tmp_path, first, then, type_first, to):
    async def play():
        c = await Call(tmp_path, responder=written_under).start(first, me=me_spec(profile(tmp_path)), follow=True)
        await c.turn("r1", "so how many kiosks run today?", speaker="room", kind="question")
        before = len(c.t.calls)
        assert any(OLD in json.dumps(e) for e in c.em.events)
        steps = [("call_type", {"call_type": to}), ("answer_route", {"answer_route": then})]
        for action, extra in steps if type_first else steps[::-1]:
            await c.control(action, **extra)
        await c.turn("r2", "We are thinking about opening some new places over there next year maybe.", speaker="room")
        for action, extra in (("regenerate", {"turn": "r1", "question": "q", "avoid": OLD}), ("card_now", {})):
            await c.control(action, **extra)
        return c.t.calls[before:]

    later = run(play())
    assert [c for c in later if c.route in ("W", "F")] and [c.route for c in later if "secret place" in c.tail] == []


def test_a_card_of_an_open_turn_is_forgotten_too(tmp_path):
    """The prepared answer is on screen while they are still speaking: the turn has no end yet, and the new type may not quote it."""
    async def play(to):
        c = await Call(tmp_path, responder=written_under).start("classic", me=me_spec(profile(tmp_path)))
        await c.b.handle({"type": "partial", "turn_id": "r1", "speaker": "room", "text": "how many kiosks run", "cue": True, "t_audio_end": 0.0})
        c.b.wrote("r1", OLD)
        c.b._own.add("r1", "orig", "say", OLD, new_say=True)
        await c.control("call_type", call_type=to)
        return c.b._room_card_lines(), c.b._said, c.b._own.has_card()

    assert run(play("work")) == ([], {}, True)              # his reading of it is still told from the room
    assert run(play("interview"))[0] == [("say", OLD)]


@pytest.mark.parametrize("route", ["single", "classic"])
@pytest.mark.parametrize("known, asked_not_to_repeat", [(True, True), (False, False)])
def test_a_new_answer_avoids_only_a_line_this_brain_wrote_under_this_type(tmp_path, route, known, asked_not_to_repeat):
    async def play():
        c = await Call(tmp_path, responder=written_under, call_type="work").start(route, me=me_spec(profile(tmp_path)))
        if known:
            await c.turn("r1", "so how many kiosks run today?", kind="question")
        n = len(c.t.calls)
        await c.control("regenerate", turn="r1", question="so how many kiosks run today?", avoid=OLD)
        return [i for i in c.t.calls[n:] if i.route in ("W", "F")]

    asked = run(play())
    assert asked and all(OLD not in i.tail and (NEW in i.tail) == asked_not_to_repeat for i in asked)


@pytest.mark.parametrize("route", ["single", "classic"])
def test_a_new_answer_that_is_asked_again_under_another_type_forgets_the_old_line(tmp_path, route):
    """He pressed Regenerate, and nothing of the new answer was out when the type changed: the same question goes out again."""
    async def play():
        pressed = []

        def responder(info):
            script = written_under(info)
            script.first_byte_delay = 0.3 if pressed else 0.0
            return script

        c = await Call(tmp_path, responder=responder, answer_hedge_s=9).start(route, me=me_spec(profile(tmp_path)))
        await c.turn("r1", "so how many kiosks run today?", kind="question")
        n = len(c.t.calls)
        pressed.append(True)
        await c.control("regenerate", wait=False, turn="r1", avoid=OLD)
        for _ in range(200):
            if len(c.t.calls) > n:
                break
            await asyncio.sleep(0.005)
        k = len(c.t.calls)
        await c.control("call_type", call_type="work")
        return c.t.calls[n:k], c.t.calls[k:]

    before, after = run(play())
    assert any(OLD in i.tail for i in before) and after and all(OLD not in i.tail for i in after)


@pytest.mark.parametrize("offline", [False, True])
def test_classic_answers_take_back_the_error_of_the_short_card(tmp_path, offline):
    async def play():
        c = await Call(tmp_path, "nonsense here", call_type="work").start()
        for n in range(1, 4):
            await c.turn(f"r{n}")
        assert c.b.writer.failing and c.em.of("status")[-1]["reason"] == "answers_failing"
        c.b.offline = offline
        k = len(c.em.of("status"))
        await c.control("answer_route", answer_route="classic")
        told = c.em.of("status")[k:]
        await c.control("answer_route", answer_route="single")
        return c, told

    c, told = run(play())
    c.check()
    assert [(s["state"], s["answer_route"]) for s in told] == ([] if offline else [("ready", "classic")])     # offline: `ready` comes with the connection
    assert not c.b.writer.failing and c.b.writer.failures == 0 and len(c.em.of("status", state="ready")) == (1 if offline else 2)


def test_switching_the_route_ends_the_card_and_answers_with_the_route_in_force(tmp_path):
    async def play():
        c = await Call(tmp_path, stalls("ASK: How many kiosks run today\n"), CARD, answer_hedge_s=9).start()
        await c.turn("r1", wait=False)
        await asyncio.sleep(0.02)
        await c.control("answer_route", answer_route="classic")
        k = len(c.em.events)
        await c.turn("r2", "and in which towns are they", kind="question")
        classic = {e["type"] for e in c.em.events[k:]}
        await c.control("answer_route", answer_route="single")
        k = len(c.em.events)
        await c.turn("r3", "how many run today")
        return c, classic, c.em.events[k:]

    c, classic, back = run(play())
    order = [m.get("state") or m["answer_route"] for m in c.em.events if m["type"] in ("card", "answer_route")]
    assert order[:4] == ["waiting", "none", "classic", "single"] and "delta" in classic and "card" not in classic
    assert [m["state"] for m in back if m["type"] == "card"][-1] == "final" and not [m for m in back if m["type"] == "delta"]
    assert {i.model for i in c.t.calls if i.route in ("F", "D")} and len(c.asked) == 2


@pytest.mark.parametrize("to", [None, "work", "private"])
def test_a_card_from_before_the_other_route_is_gone_when_he_comes_back(tmp_path, to):
    """The app has closed it, and the call type may have changed in between: no request quotes it and his words mark nothing on it."""
    async def play():
        c = await Call(tmp_path, CARD, "SAY: In Ghent.").start(me=me_spec(profile(tmp_path)))
        await c.turn("r1")
        await c.turn("m1", "Seven run today", "me")            # he used it
        await c.control("answer_route", answer_route="classic")
        if to is not None:
            await c.control("call_type", call_type=to)
        await c.control("answer_route", answer_route="single")
        k = len(c.cards)
        await c.turn("m2", "Two are in Utrecht", "me")
        marked = c.cards[k:]
        await c.turn("r2", "and in which towns are they")
        await c.control("card_now")
        await c.control("regenerate", turn="r1", avoid="Seven run today.")
        return marked, c

    marked, c = run(play())
    later = c.check().asked[1:]
    assert marked == [] and len(later) == (2 if to == "private" else 3)
    assert all("SAY: Seven run today." not in i.tail and "ASK: How many kiosks" not in i.tail for i in later)


@pytest.mark.parametrize("back", [False, True])
def test_a_question_lost_offline_is_not_asked_again_after_the_route_changed(tmp_path, back):
    async def play(switch):
        c = await Call(tmp_path, Offline("down"), Offline("down"), CARD, offline_ping_every_s=0.02, ping_every_s=0.02).start()
        await c.turn("r1")
        assert c.b.offline and len(c.asked) == 2
        for route in (["classic", "single"] if back else ["classic"]) if switch else []:
            await c.control("answer_route", answer_route=route)
        ping = asyncio.create_task(c.b._ping_loop())
        await asyncio.sleep(0.2)
        ping.cancel()
        await settle(c.b)
        assert not c.b.offline
        return c

    c = go(play(True))
    assert c.states == [("none", "failed")] and len(c.asked) == 2
    assert len(go(play(False)).asked) == 3                     # without the switch the same ping loop does ask it again


def test_a_classic_answer_on_its_way_never_reaches_the_other_route(tmp_path):
    async def play():
        c = Call(tmp_path, responder=lambda i: late("SAY: Seven.\n- One\n- Two\nBANK: none", 0.1, 0.02))
        await c.start("classic")
        await c.turn("r1", kind="question", wait=False)
        await asyncio.sleep(0.02)
        await c.control("answer_route", answer_route="single")
        return c

    go(play())                     # `check` finds a delta


@pytest.mark.parametrize("env, asked, can, route", [
    (None, None, ["card"], "classic"), (None, "single", ["card"], "single"), ("single", None, ["card"], "single"),
    ("single", "classic", ["card"], "classic"), ("classic", "single", [], "classic"), ("off", None, [], "classic")])
def test_who_chooses_the_route(tmp_path, monkeypatch, env, asked, can, route):
    monkeypatch.delenv("VERSE_ANSWER_PATH", raising=False)
    if env is not None:
        monkeypatch.setenv("VERSE_ANSWER_PATH", env)

    async def play():
        c = Call(tmp_path, "SKIP")
        await c.b.handle({"type": "start", "protocol": 1, "session_dir": str(c.dir), "lang": "en", "follow": False,
                          **({"answer_route": asked} if asked else {})})
        await c.b.warmed()
        await c.control("answer_route", answer_route="single")
        return c

    c = run(play())
    ready = c.em.of("status", state="ready")[0]
    assert problems(ready) == [] and (ready["capabilities"], ready["answer_route"]) == (can, route)
    assert c.em.of("answer_route") == [{"type": "answer_route", "answer_route": "single" if can else "classic"}]


# ---------------------------------------------------------------- after the answer
def test_points_he_says_are_marked_also_when_the_card_is_final(tmp_path):
    async def play():
        c = await Call(tmp_path, CARD).start()
        await c.turn("r1")
        n = len(c.cards)
        await c.partial("m1", "Well", speaker="me")
        await c.partial("m1", "Well two of them are in Utrecht", speaker="me")
        await c.turn("m1", "Well two of them are in Utrecht now", speaker="me")
        return n, c

    n, c = run(play())
    assert [m["covered"] for m in c.check().cards[n:]] == [[], [0]] or [m["covered"] for m in c.cards[n:]] == [[0]]


def test_points_beyond_two_only_when_he_is_asked_to_tell(tmp_path):
    three = "ASK: {}\nSAY: I open kiosks.\n- One in Ghent.\n- One in Utrecht.\n- One in Porto."

    async def play(ask):
        c = await Call(tmp_path, three.format(ask)).start()
        await c.turn("r1")
        return c

    assert len(go(play("How many kiosks run")).cards[-1]["points"]) == 2
    assert len(go(play("Tell them about the kiosks")).cards[-1]["points"]) == 3


def test_every_request_has_its_own_line_and_the_total_counts_them_all(tmp_path, monkeypatch):
    monkeypatch.setenv("VERSE_EVENTS", "1")

    async def play():
        c = await Call(tmp_path, late(CARD, 0.3), CARD, Overloaded("529", status=529), CARD).start(run="1767000000.250")
        await c.turn("r1")
        await c.turn("r2", "and in which towns are they")
        await c.control("stop")
        return c

    c = go(play())
    rows = [json.loads(x) for x in (c.dir / "calls.jsonl").read_text().splitlines()]
    mine = [r for r in rows if r["tier"] == "W"]
    assert sorted((r["request"], r["hedged"], r["dropped_reason"], r["error"]) for r in mine if r["turn_id"] == "r1") == [
        ("first", False, "lost", None), ("hedge", True, None, None)]
    assert [(r["request"], r["role"], r["error"]) for r in mine if r["turn_id"] == "r2"] == [
        ("first", "answer_single", "overloaded"), ("backup", "answer_backup", None)]
    assert len(mine) == len(c.asked) and all(r["run"] and r["card_id"] and r["prompt_hash"] for r in mine)
    lost = next(r for r in mine if r["dropped_reason"] == "lost")
    assert lost["usage_estimated"] is (c.b.writer._usual_usage != {}) or lost["cost_usd"] == 0
    assert sum(r["cost_usd"] for r in rows) == pytest.approx(c.b.spend, abs=1e-5)
    told = sum(e["cost_usd"] or 0 for e in c.em.of("metric", stage="done")) + sum(e["cost_usd"] or 0 for e in c.em.of("metric", stage="prewarm"))
    assert told == pytest.approx(c.b.spend, abs=1e-5)                    # what the app adds up


def test_the_summary_is_written_by_the_answer_model_and_the_cards_are_in_the_log(tmp_path, monkeypatch):
    monkeypatch.setenv("VERSE_EVENTS", "1")

    async def play():
        c = await Call(tmp_path, CARD).start()
        await c.turn("r1")
        await c.b.handle({"type": "card_mark", "card": c.cards[-1]["card_id"], "mark": "bad"})
        await c.control("stop")
        return c

    c = go(play())
    final = next(i for i in c.t.calls if i.tail.startswith("SUMMARIZE-FINAL"))
    assert final.model == OPUS_5_6 and c.em.of("summary")[-1]["final"] is True and OPUS_5_6 in (c.dir / "summary.md").read_text()
    events = [json.loads(x) for x in (c.dir / "events.jsonl").read_text().splitlines()]
    done = next(e for e in events if e["ev"] == "card_done")
    assert done["say"] == "Seven run today." and done["refs"] == ["f001", "said"] and done["id"] == c.cards[-1]["card_id"]
    assert next(e for e in events if e["ev"] == "card_mark")["turn"] == "r1"
    assert next(e for e in events if e["ev"] == "decision")["verdict"] == "answer"


def test_room_route_his_own_reading_is_no_question(tmp_path):
    async def play():
        c = await Call(tmp_path, "ASK: Your plan\nSAY: We start in Utrecht with seven kiosks and grow from there.").start(route_="room")
        c.b.route_kind = "room"
        await c.turn("r1", "so what is your plan for the kiosks", speaker="room")
        await c.turn("r2", "we start in Utrecht with seven kiosks and grow from there", speaker="room")
        n = len(c.asked)
        await c.control("route", route="room", room_auto="off")
        await c.turn("r3", "so which town comes after that one", speaker="room")
        return n, c

    n, c = run(play())
    c.check()
    assert n == 1 and len(c.asked) == 1 and [t.speaker for t in c.b.turns] == ["room", "me", "room"]


# ---------------------------------------------------------------- a text that is completed later
def test_a_completed_turn_is_read_by_the_next_answer_and_starts_nothing(tmp_path, monkeypatch):
    monkeypatch.setenv("VERSE_EVENTS", "1")

    async def play():
        c = await Call(tmp_path, CARD).start()
        await c.turn("r1", "You keep the old kiosks for the summer")
        n = len(c.asked), len(c.cards)
        await c.b.handle({"type": "turn_amend", "turn_id": "r1", "text": "You keep the old kiosks for the summer?"})
        await settle(c.b)
        assert (len(c.asked), len(c.cards)) == n
        await c.b.handle({"type": "turn_amend", "turn_id": "r9", "text": "Nobody said this?"})
        await c.turn("r2", "and how many are there", continues="r1")
        return c

    c = go(play())
    assert [t.text for t in c.b.turns] == ["You keep the old kiosks for the summer?", "and how many are there"]
    assert "You keep the old kiosks for the summer?" in "\n".join(tail(c.asked[-1]))
    logged = [json.loads(x) for x in (c.dir / "events.jsonl").read_text(encoding="utf-8").splitlines()]
    assert [(e["turn"], e["text"]) for e in logged if e["ev"] == "turn_amend"] == [("r1", "You keep the old kiosks for the summer?")]


def test_a_completed_room_turn_keeps_his_own_reading_out(tmp_path):
    async def play():
        c = await Call(tmp_path, CARD).start(route="single")
        await c.turn("r1", "how many run in Ghent", speaker="room")          # what the room route left of a longer turn
        await c.b.handle({"type": "turn_amend", "turn_id": "r1", "text": "Seven run today. how many run in Ghent?"})
        return c

    assert [t.text for t in go(play()).b.turns] == ["how many run in Ghent?"]
