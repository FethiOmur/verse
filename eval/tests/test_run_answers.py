"""The answer replay: pieces rule, records, measures and guards, on invented calls and scripted streams. No network, no key."""

import asyncio
import json
import math

import judge as J
import pytest
import run_answers as R

T0 = 1_800_000_000.0
CARD = "ASK: how many kiosks run\nSAY: Seven run today. [f001]\n- Two are in Utrecht. [f002]"


def write_session(folder, rows, lag=0.0):
    """rows: (id, speaker, close second, text, extra fields). `lag`: how much later the brain got each turn than its audio ended."""
    folder.mkdir(parents=True, exist_ok=True)
    lines, events = [], []
    for tid, speaker, at, text, *extra in rows:
        end = at - lag
        lines.append({"turn_id": tid, "speaker": speaker, "text": text, "kind": "statement", "lang": "en", "run_start": T0,
                      "t_audio_end": end, "t_wall": T0 + end, **(extra[0] if extra else {})})
        events.append({"t": T0 + at, "ev": "turn", "turn": tid, "t_audio_end": end})
    (folder / "transcript.jsonl").write_text("\n".join(map(json.dumps, lines)))
    (folder / "events.jsonl").write_text("\n".join(map(json.dumps, events)))
    (folder / "pack.md").write_text("## FACTS\n[f001] number | Seven kiosks run. | 7\n")
    return folder


def arm(folder, **kw):
    return R.Arm(**{"name": "a", "session": folder, "pack": folder, "call_type": "interview", "model": R.OPUS, "zero_thinking": True} | kw)


def go(a, answers, budget=math.inf, **kw):
    """Replays with one scripted answer per call: text, (text, seconds to first text), or an exception."""
    def script(_, n):
        x = answers[n]
        if isinstance(x, Exception):
            raise x
        return R.fake_events(*(x if isinstance(x, tuple) else (x,)))
    client = R.FakeClient(script)
    recs = asyncio.run(R.replay(a, client, R.Budget(budget), **kw))
    return client, [r for r in recs if "ms" in r], recs


def tail(request):
    return request["messages"][0]["content"][-1]["text"]


PIECES = [("r1", "remote", 10.0, "So about the kiosks in town"), ("r2", "remote", 12.0, "how many run today", {"continues": "r1"})]


# ---- the recorded call
def test_close_is_when_the_brain_had_the_turn(tmp_path):
    t = R.load_session(write_session(tmp_path / "s", [("r1", "remote", 10.0, "one two three")], lag=1.5))[0]
    assert t.close == pytest.approx(T0 + 10.0)
    (tmp_path / "s" / "events.jsonl").unlink()
    assert R.load_session(tmp_path / "s")[0].close == pytest.approx(T0 + 8.5)


def test_turn_ids_of_a_second_run_stay_apart(tmp_path):
    f = write_session(tmp_path / "s", [("r1", "remote", 10.0, "one two three")])
    row = json.loads((f / "transcript.jsonl").read_text())
    later = {**row, "run_start": T0 + 500, "t_wall": T0 + 505, "continues": None}
    (f / "transcript.jsonl").write_text(json.dumps(row) + "\n" + json.dumps(later))
    assert [t.key for t in R.load_session(f)] == ["r1", "r1@2"]


@pytest.mark.parametrize("text,extra,why", [
    ("Yeah yeah, okay right", {}, "ack"), ("I see what you mean", {"ack": True}, "ack"), ("Good point", {}, "short"),
    ("And why?", {}, None), ("Notice period", {"kind": "question"}, None), ("and the thing you", {"kind": "fragment"}, None)])
def test_prefilter(tmp_path, text, extra, why):
    assert R.filtered(R.load_session(write_session(tmp_path / "s", [("r1", "remote", 1.0, text, extra)]))[0]) == why


# ---- the pieces rule
def test_newer_piece_before_the_say_line_cancels_and_sends_the_joined_text(tmp_path):
    client, calls, _ = go(arm(write_session(tmp_path / "s", PIECES)), [("ASK: the kiosks\nSAY: Too late to read.", 1.98), CARD])
    assert [c["cancelled"] for c in calls] == [True, False]
    assert calls[0]["say"] == "" and calls[0]["ms"]["end"] == 2000 and calls[0]["usage_estimated"] and calls[0]["cost_usd"] > 0
    assert tail(client.requests[1]).splitlines()[-3:] == ["So about the kiosks in town", "NEWEST PIECE OF THE SAME TURN: how many run today",
                                                          R.AP.REPLY_AT_ONCE]


def test_newer_piece_after_the_say_line_sees_the_card(tmp_path):
    client, calls, _ = go(arm(write_session(tmp_path / "s", PIECES)), [(CARD, 0.5), "SKIP"])
    assert [c["cancelled"] for c in calls] == [False, False]
    assert "THE CARD ON HIS SCREEN:\nASK: how many kiosks run\nSAY: Seven run today." in tail(client.requests[1])


def test_only_points_that_were_complete_are_on_screen(tmp_path):
    slow = "ASK: a b\nSAY: Seven run today.\n- one\n- " + " ".join(["late"] * 14)
    _, calls, _ = go(arm(write_session(tmp_path / "s", PIECES)), [(slow, 1.75), "SKIP"])
    assert not calls[0]["cancelled"] and calls[1]["on_screen"] == ["ASK: a b", "SAY: Seven run today.", "- one"]


def test_an_acknowledgement_between_two_pieces_changes_nothing(tmp_path):
    rows = [PIECES[0], ("r2", "remote", 11.0, "yeah", {"continues": "r1"}),
            ("r3", "remote", 14.0, "how many run today", {"continues": "r2"})]
    client, calls, recs = go(arm(write_session(tmp_path / "s", rows)), [("ASK: x\nSAY: y", 2.0), "SKIP"])
    assert [c["turn"] for c in calls] == ["r1", "r3"] and not calls[0]["cancelled"]
    assert [r.get("filtered") for r in recs if "turn" in r] == [None, "ack", None]
    assert calls[1]["question"] == "So about the kiosks in town yeah how many run today" and calls[1]["root"] == "r1"


def test_a_new_utterance_does_not_cancel(tmp_path):
    rows = [PIECES[0], ("r2", "remote", 11.0, "how many run today")]
    _, calls, _ = go(arm(write_session(tmp_path / "s", rows)), [(CARD, 1.5), "SKIP"])
    assert not calls[0]["cancelled"] and calls[0]["say"] and calls[1]["on_screen"] == []


def test_card_folds_and_comes_back_only_as_a_used_card(tmp_path):
    def rows(his):
        return [("r1", "remote", 10.0, "how many kiosks run"), ("m1", "me", 15.0, his), ("r2", "remote", 50.0, "that is good news"),
                ("r3", "remote", 60.0, "we open more soon"), ("r4", "remote", 70.0, "and where are they")]
    answers = [CARD, "SKIP", "SKIP", "SKIP"]
    client, *_ = go(arm(write_session(tmp_path / "a", rows("Seven of them run today"))), answers)
    assert ["THE CARD ON HIS SCREEN" in tail(r) for r in client.requests] == [False, True, True, False]
    assert "THE LAST CARD HE USED:\nASK: how many kiosks run" in tail(client.requests[3])
    client, *_ = go(arm(write_session(tmp_path / "b", rows("Let me think about that"))), answers)
    assert "SAY:" not in tail(client.requests[3])


# ---- requests and slices
def test_transcript_holds_everything_before_the_turn_and_not_the_turn(tmp_path):
    rows = [("m1", "me", 1.0, "Hello there"), ("r1", "remote", 2.0, "how many kiosks run"), ("r2", "remote", 9.0, "and where are they")]
    client, *_ = go(arm(write_session(tmp_path / "s", rows)), ["SKIP", "SKIP"])
    blocks = [[b["text"] for b in r["messages"][0]["content"][1:-1]] for r in client.requests]
    assert blocks[0] == [R.turn_block_text(R.Turn("m1", "me", "Hello there"))]
    assert blocks[1] == [*blocks[0], "[Other side] how many kiosks run"]


def test_slice_keeps_the_earlier_transcript(tmp_path):
    rows = [(f"r{i}", "remote", 10.0 * i, f"this is line number {i}") for i in range(1, 6)]
    client, calls, _ = go(arm(write_session(tmp_path / "s", rows), start="r3", turns=2), ["SKIP", "SKIP"])
    assert [c["turn"] for c in calls] == ["r3", "r4"]
    assert "this is line number 2" in client.requests[0]["messages"][0]["content"][2]["text"]


def test_model_settings():
    p = arm(None).params()
    assert p["model"] == "claude-opus-5-6" and p["output_config"] == {"effort": "low"} and "thinking" not in p
    assert p["fallbacks"] == "default" and p["betas"]
    p = arm(None, model=R.PM.HAIKU, thinking="disabled").params()
    assert p["thinking"] == {"type": "disabled"} and "fallbacks" not in p and "betas" not in p


def test_opus_request_ends_its_system_prompt_with_the_zero_thinking_text(tmp_path):
    f = write_session(tmp_path / "s", [("r1", "remote", 1.0, "how many kiosks run")])
    (f / "about.md").write_text("- me:m001 Speaks Dutch")
    client, *_ = go(arm(f), ["SKIP"])
    for r in client.requests + client.warmed:
        assert r["system"][-1]["text"].endswith(R.AP.ZERO_THINKING) and "Speaks Dutch" in r["system"][-1]["text"]
    client, *_ = go(arm(f, zero_thinking=False), ["SKIP"])
    assert R.AP.ZERO_THINKING not in json.dumps(client.requests[0]) and R.AP.REPLY_AT_ONCE not in tail(client.requests[0])


# ---- failures and money
def test_errors_are_recorded_and_three_in_a_row_end_the_arm(tmp_path):
    f = write_session(tmp_path / "s", [(f"r{i}", "remote", 10.0 * i, "tell me a bit more") for i in range(1, 9)])
    fail = R.CallFailed("overloaded: 529")
    _, calls, _ = go(arm(f), [fail, "SKIP", "", fail, fail, "SKIP"])
    assert [c["error"] for c in calls] == ["overloaded: 529", None, "empty", "overloaded: 529", "overloaded: 529"]


def test_budget_stops_before_the_next_call(tmp_path):
    f = write_session(tmp_path / "s", [(f"r{i}", "remote", 10.0 * i, "tell me a bit more") for i in range(1, 9)])
    one = go(arm(f), ["SKIP"] * 8)[1][0]["cost_usd"]
    warm = R.cost_usd(R.OPUS, {"cache_creation_input_tokens": 1000})
    assert len(go(arm(f), ["SKIP"] * 8, budget=warm + 2.5 * one)[1]) == 3


def test_cost_of_opus():
    usage = {"input_tokens": 1_000_000, "output_tokens": 100_000, "cache_read_input_tokens": 1_000_000, "cache_creation_input_tokens": 200_000}
    assert R.cost_usd(R.OPUS, usage) == pytest.approx(4 + 2 + 0.2 + 1)


def test_live_stream_that_goes_silent_is_closed_at_the_cut():
    class Silent:
        dry = False
        closed = False

        async def stream(self, request):
            try:
                yield R.Ev(0.0, "text", text="ASK: a\n")
                await asyncio.sleep(30)
            finally:
                self.closed = True
    c = Silent()
    r = asyncio.run(R.run_call(c, {"model": R.OPUS}, "work", 0.05))
    assert r["cancelled"] and r["ask"] == "a" and r["ms"]["end"] == 50 and c.closed


# ---- measures
def rec(turn, verdict="skip", say="", root=None, close=0.0, cancelled=False, ask="", filtered=None, ms=None, text_s=()):
    return {"turn": turn, "root": root or turn, "close": close, "filtered": filtered, "verdict": verdict, "ask": ask, "say": say,
            "points": [], "points_ms": [], "add": "", "refs": [], "dropped": [], "cancelled": cancelled, "error": None, "nofact": False,
            "text_s": list(text_s), "ms": ms or {}}


def test_score():
    recs = [rec("r1", "ask", "x"), rec("r2"), rec("r3", "ask", cancelled=True, root="r3"), rec("r4", "ask", "x", root="r3"),
            rec("r5", "ask", "x"), rec("r6", "maybe"), rec("r7", None, filtered="short"), rec("r8", "ask", "x")]
    wanted = {"r1": True, "r2": True, "r3": True, "r4": False, "r5": False, "r6": True, "r7": True}
    s = R.score(recs, R.Labels(wanted), 0.5)
    assert s["ends"] == {"ask": 2, "maybe": 1, "skip": 1, "filtered": 1, "failed": 0}
    assert s["missed"] == ["r2", "r6", "r7"]
    assert (s["unwanted_turns"], s["unlabelled_cards"], s["unwanted_per_hour"]) == (["r5"], 1, 2)    # r4 answers r3
    assert R.score(recs, R.Labels(wanted, complete=True), 0.5)["unwanted_turns"] == ["r5", "r8"]


def test_a_header_without_an_answer_is_a_failure(monkeypatch):
    class Stalls:
        dry = False

        def __init__(self, text):
            self.text = text

        async def stream(self, request):
            yield R.Ev(0.0, "text", text=self.text)
            await asyncio.sleep(30)

    def ends(call):
        return {k for k, n in R.score([rec("r1") | call], R.Labels({"r1": True}), 1)["ends"].items() if n}
    monkeypatch.setattr(R, "CALL_TIMEOUT_S", 0.05)
    after = {t: asyncio.run(R.run_call(Stalls(t), {"model": R.OPUS}, "work", None)) for t in ("ASK: a\n", "ASK: a\nSAY: Seven.\n")}
    assert all(c["verdict"] == "ask" and c["error"] == "timeout" for c in after.values())
    assert [ends(c) for c in after.values()] == [{"failed"}, {"ask"}]       # a complete SAY line was on screen before the stall
    assert ends(rec("r1", "ask", ask="a") | {"stop_reason": "max_tokens"}) == {"failed"}
    assert ends(rec("r1", "ask", ask="a") | {"nofact": True}) == {"ask"}


def test_intervals():
    assert R.wilson(22, 29) == pytest.approx((0.579, 0.878), abs=0.002)
    assert R.poisson(10) == pytest.approx((4.79, 18.39), abs=0.03)
    assert R.poisson(0)[0] == 0 and R.wilson(0, 0) is None


def test_header_is_withdrawn_and_changed():
    recs = [rec("r1", "ask", ask="the kiosks", cancelled=True, ms={"ask": 800}),
            rec("r2", "ask", ask="the kiosk count", say="Seven.", root="r1", close=2, ms={"ask": 900, "say": 1300}),
            rec("r3", "ask", ask="Oslo", cancelled=True, close=10, ms={"ask": 800}), rec("r4", root="r3", close=12)]
    u = R.utterances(recs)
    assert u["header_changes"] == 1 and u["ask_withdrawn"] == ["r4"]
    assert u["ask_to_say_s"]["p50"] == pytest.approx(2.5)


def test_hedge():
    fast = rec("r1", "ask", "x", ms={"first_line": 700, "say": 1000}, text_s=[0.6, 0.7, 1.0])
    slow = rec("r2", "ask", "x", ms={"first_line": 3000, "say": 3500}, text_s=[2.9, 3.0, 3.5])
    stall = rec("r3", "ask", "x", ms={"first_line": 700, "say": 5000}, text_s=[0.6, 0.7, 5.0])
    second = [rec(t, "ask", "x", ms={"say": 1000}) for t in ("r1", "r2", "r3")]
    row = next(r for r in R.hedge([fast, slow, stall], second) if r["at_s"] == 1.0)
    assert (row["pairs"], row["started"], row["p50"]) == (3, 2, 2.0)       # r2: 1.0 + 1.0; r3 stops at 0.7, so 1.7 + 1.0
    assert row["p90"] == pytest.approx(2.7)


def test_hedge_keeps_the_turns_the_second_request_does_not_help():
    first = [rec(f"r{i}", "ask", "x", ms={"first_line": 700, "say": 1000}, text_s=[0.7, 1.0]) for i in range(8)]
    first += [rec(f"r{i}", "ask", "x", ms={"first_line": 3000, "say": 5000}, text_s=[3.0, 5.0]) for i in (8, 9)]
    second = [rec(f"r{i}", "ask", "x", ms={"say": 1000}) for i in range(8)]
    for late in (rec("r8"), rec("r8", "ask") | {"nofact": True}, rec("r8", None) | {"error": "timeout"}, rec("r8", "ask", cancelled=True)):
        row = R.hedge(first, [*second, late, late | {"turn": "r9"}])[0]
        assert (row["pairs"], row["started"], row["unrescued"], row["p50"], row["p90"]) == (10, 2, 0, 1.0, 5.0)
    assert R.hedge(first, second)[0]["pairs"] == 8                         # the second run ended before r8


def test_hedge_counts_a_failure_nobody_rescued():
    good = rec("r1", "ask", "x", ms={"first_line": 700, "say": 1000}, text_s=[0.7, 1.0])
    failed = rec("r2", None) | {"error": "overloaded: 529"}
    header = rec("r3", "ask", ask="a", ms={"first_line": 700}, text_s=[0.7])                       # cut at max_tokens after ASK
    decided = [rec("r4"), rec("r5", "ask") | {"nofact": True}, rec("r6", "ask", cancelled=True)]
    first = [good, failed, header, *decided]
    row = R.hedge(first, [rec(c["turn"]) for c in first])[0]
    assert (row["pairs"], row["unrescued"], row["p50"], row["p90"]) == (3, 2, math.inf, math.inf)
    row = R.hedge(first, [rec(c["turn"], "ask", "x", ms={"say": 1000}) for c in first])[0]
    assert (row["pairs"], row["unrescued"]) == (3, 0) and row["p90"] == pytest.approx(2.7)
    assert R.hedge([good, good | {"turn": "r7"}, failed], [good, rec("r7"), rec("r2")])[0]["p50"] == 1.0       # not NaN


def test_line_problems():
    good = rec("r1", "ask", "Seven run today.") | {"refs": [["f001"]]}
    assert R.line_problems(good, 10) == []
    assert R.line_problems({**good, "say": "The question is about kiosks."}, 10) == ["comment"]
    assert R.line_problems({**good, "refs": [[]]}, 10) == ["no_source"]


def test_baseline_reads_what_was_shown(tmp_path):
    f = write_session(tmp_path / "s", [("r1", "remote", 0.0, "how many kiosks"), ("r2", "remote", 1800.0, "that is good news")])
    with open(f / "events.jsonl", "a") as fh:
        fh.write("\n" + json.dumps({"ev": "card_done", "turn": "r2", "tier": "F", "say": "Thanks"}))
    s = R.baseline(f, R.Labels({"r1": True}, complete=True))["score"]
    assert s["missed"] == ["r1"] and s["unwanted_per_hour"] == pytest.approx(2)


# ---- config, output, whole runs
def config(tmp_path, arms, **more):
    p = tmp_path / "arms.json"
    p.write_text(json.dumps({"arms": arms, **more}))
    return p


BASE = {"name": "opus", "session": "s", "call_type": "interview", "model": "claude-opus-5-6"}


@pytest.mark.parametrize("change", [{"thinking": "disabled"}, {"model": "claude-nobody"}, {"call_type": "career"}, {"modle": "x"},
                                    {"name": "../x"}, {"pack": "nowhere"}])
def test_config_mistakes_stop_before_any_call(tmp_path, change):
    write_session(tmp_path / "s", PIECES)
    assert R.load_config(config(tmp_path, [BASE]))[0][0].name == "opus"
    with pytest.raises(R.ConfigError):
        R.load_config(config(tmp_path, [BASE | change]))


def test_output_never_lands_in_a_checkout_or_in_the_app_folder(tmp_path):
    (tmp_path / "repo" / ".git").mkdir(parents=True)
    for bad in (tmp_path / "repo" / "a" / "b", R.HERE / "out", R.Path.home() / "Library/Application Support/Verse/sessions/x"):
        with pytest.raises(R.ConfigError):
            R.private_dir(bad)
        assert not (bad.exists() and bad.name in ("b", "x"))
    assert R.private_dir(tmp_path / "ok").stat().st_mode & 0o077 == 0


def test_live_needs_a_budget(tmp_path):
    write_session(tmp_path / "s", PIECES)
    with pytest.raises(SystemExit):
        R.main(["--config", str(config(tmp_path, [BASE])), "--out", str(tmp_path / "o"), "--live"])
    assert not (tmp_path / "o").exists()


def test_dry_run_and_judge_from_the_command_line(tmp_path, capsys, monkeypatch):
    monkeypatch.setattr(J.checks, "keychain_key", lambda: pytest.fail("a dry run must not read the key"))
    secret = "kiosks on the canal"
    write_session(tmp_path / "s", [(f"r{i}", "remote", 5.0 * i, f"{secret} number {i}") for i in range(1, 30)])
    before = {p: p.read_bytes() for p in (tmp_path / "s").iterdir()}
    cfg = config(tmp_path, [BASE | {"zero_thinking": True, "repeat": 2}], hedge=[["opus#1", "opus#2"]])
    args = ["--config", str(cfg), "--out", str(tmp_path / "o"), "--dry-run"]
    assert R.main(args) == 0
    summary = json.loads((tmp_path / "o" / "summary.json").read_text())
    assert summary["dry_run"] is True and [a["arm"] for a in summary["arms"]] == ["opus#1", "opus#2"]
    assert summary["arms"][0]["calls"] == 29 and summary["hedge"]["opus#1 + opus#2"][0]["pairs"] > 0
    with pytest.raises(R.ConfigError):          # results are never overwritten
        R.main(args)
    assert R.main([*args, "--judge"]) == 0
    assert len(R._rows(tmp_path / "o" / "judge.jsonl")) == sum(a["cards"] for a in summary["arms"]) > 0
    assert secret not in capsys.readouterr().out
    assert before == {p: p.read_bytes() for p in (tmp_path / "s").iterdir()}


# ---- the blind judge
ITEMS = [{"i": n, "context": ["[Other side] hello"], "question": "how many", "card": ["SAY: Seven."]} for n in (1, 2)]


def test_judge_request_is_blind_and_fits_the_model():
    c = J.FakeJudgeClient()
    verdicts, _ = J.judge_cards("material", ITEMS, c)
    assert len(verdicts) == 2 and verdicts[0]["answers"] is True
    r = c.requests[0]
    assert r["model"] == "claude-opus-5-6" and "thinking" not in r
    assert "opus" not in json.dumps([r["system"], r["messages"]]).lower()
    cards = [("a", n) for n in range(20)] + [("b", n) for n in range(20)]
    batches = J.shuffled_batches(cards, 8, 0)
    assert sorted(x for b in batches for x in b) == cards and len({arm for arm, _ in batches[0]}) == 2


@pytest.mark.parametrize("text", ["no list", "[{\"i\": 1}]", "[1]"])
def test_unusable_judge_text_is_an_error_that_still_costs(text):
    c = J.FakeJudgeClient()
    orig = c._create

    def broken(**kw):
        m = orig(**kw)
        m.content[0].text = text
        m.usage.output_tokens = 1000
        return m
    c.beta.messages.create = broken
    with pytest.raises(J.JudgeError) as e:
        J.judge_cards("material", ITEMS, c)
    assert e.value.cost == pytest.approx(0.02)
