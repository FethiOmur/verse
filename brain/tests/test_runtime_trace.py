"""calls.jsonl (runtime/trace.py): one complete line per model request, dropped and failed ones too, and what the lines add up to."""

from __future__ import annotations

import asyncio
import json
import os

import pytest
from test_runtime_helpers import FAST_OK, Script, lines_script, make, partial, run, session_copy, settle, turn

from verse_brain.runtime import report, trace
from verse_brain.runtime.transport import Overloaded

RUN = "1767000000.250"
KEYS = {"run", "t", "call_id", "turn_id", "tier", "role", "model", "route", "ms_first_text", "ms_done", "usage", "cost_usd", "stop_reason",
        "error", "dropped_reason", "prompt_hash", "tail", "output"}


@pytest.fixture(autouse=True)
def _logs_on(monkeypatch):
    monkeypatch.setenv("VERSE_EVENTS", "1")


def rows(sess):
    return [json.loads(ln) for ln in (sess / "calls.jsonl").read_text(encoding="utf-8").splitlines()]


async def start(b, sess, **extra):
    await b.handle({"type": "start", "session_dir": str(sess), "lang": "en", **extra})
    await b.warmed()


def test_an_answer_a_drop_and_an_error_are_three_complete_lines(tmp_path):
    sess = session_copy(tmp_path)

    def responder(info):
        if info.route == "D":
            return Script(error=Overloaded("529 overloaded_error", status=529))
        if info.route == "S":
            return lines_script(FAST_OK, per_chunk=0.2)       # still writing when the turn ends with another question
        return lines_script(FAST_OK, first_byte_delay=0.05)

    async def go():
        b, t, em = make(responder, d_retry_max_wait_s=0)
        await start(b, sess, run=RUN)
        await partial(b, "r1", "so tell me how exactly did you do it")
        await asyncio.sleep(0.05)                             # S is on its way
        await turn(b, "r1", "forget that, which database does Lantern use?")
        await settle(b, timeout=8)
        spent = b.spend
        await b.shutdown()
        return b, spent

    b, spent = run(go())
    got = rows(sess)
    assert all(r.keys() == KEYS and r["run"] == RUN for r in got)
    calls = {r["tier"]: r for r in got if r["tier"]}
    s, f, d = calls["S"], calls["F"], calls["D"]
    assert f["role"] == "answer_fast" and f["turn_id"] == "r1" and f["route"] == "direct" and f["output"] == FAST_OK
    assert "which database does Lantern use?" in f["tail"] and f["stop_reason"] == "end_turn"
    assert f["usage"] == {"input": 50, "output": 30, "cache_read": 4000, "cache_write": 0} and f["cost_usd"] > 0
    assert 40 <= f["ms_first_text"] <= f["ms_done"] and f["error"] is None and f["dropped_reason"] is None
    assert s["dropped_reason"] and s["error"] is None and "tell me how exactly" in s["tail"]
    assert d["role"] == "answer" and d["error"] == "overloaded" and d["dropped_reason"] is None and d["output"] == "" and d["route"] is None and d["ms_first_text"] is None
    assert s["prompt_hash"] == f["prompt_hash"] != d["prompt_hash"]           # the same settings, system prompt and notes
    # one line per call, and the pre-warm is there too: the lines add up to what the call cost
    assert len({r["call_id"] for r in got if r["tier"]}) == len(b.calls) == sum(1 for r in got if r["tier"])
    assert {r["role"] for r in got if not r["tier"]} == {"prewarm"}
    assert sum(r["cost_usd"] for r in got) == pytest.approx(spent, abs=1e-5)
    assert (sess / "calls.jsonl").stat().st_mode & 0o777 == 0o600


def test_a_finished_answer_that_nobody_asked_for_is_a_drop(tmp_path):
    """S finished while the turn was still open: its line waits until it is known whether it is shown."""
    sess = session_copy(tmp_path)

    async def go():
        b, t, em = make()
        await start(b, sess, run=RUN)
        await partial(b, "r1", "so tell me how exactly did you do it")
        await settle(b)
        before = [r for r in rows(sess) if r["tier"] == "S"]
        await b.shutdown()
        return before

    assert run(go()) == []
    (s,) = [r for r in rows(sess) if r["tier"] == "S"]
    assert s["dropped_reason"] and s["output"].startswith("SAY: Sure")


def test_lines_from_before_the_run_has_its_key_wait_for_it(tmp_path):
    sess = session_copy(tmp_path)

    async def go():
        b, t, em = make()
        await start(b, sess)
        assert not (sess / "calls.jsonl").exists()
        await b.handle({"type": "control", "action": "run", "run": RUN})
        n = len(rows(sess))
        await b.shutdown()
        return n

    assert run(go()) == 2                                      # one pre-warm per model
    assert {r["run"] for r in rows(sess)} == {RUN}


def test_a_failing_write_never_reaches_the_call(tmp_path):
    sess = session_copy(tmp_path)
    (sess / "calls.jsonl").mkdir()

    async def go():
        b, t, em = make()
        await start(b, sess, run=RUN)
        await turn(b, "r1", "which database does Lantern use?")
        await settle(b)
        await b.handle({"type": "control", "action": "stop"})
        return em

    em = run(go())
    assert em.of("delta") and em.of("summary")[-1]["final"] is True


def test_the_event_log_is_private_also_when_it_was_not(tmp_path):
    sess = session_copy(tmp_path)
    (sess / "events.jsonl").touch(0o644)
    os.chmod(sess / "events.jsonl", 0o644)

    async def go():
        b, t, em = make()
        await start(b, sess, run=RUN)
        await b.shutdown()

    run(go())
    assert (sess / "events.jsonl").stat().st_mode & 0o777 == 0o600


def row(role, ms, *, route="direct", cost=0.01, **kw):
    return {"run": RUN, "t": 1.0, "role": role, "route": route, "ms_first_text": ms, "ms_done": ms * 2, "cost_usd": cost,
            "usage": {"input": 100, "output": 10, "cache_read": 300, "cache_write": 0}, "error": None, "dropped_reason": None, **kw}


def test_what_the_lines_add_up_to(tmp_path, capsys):
    lines = [row("answer", 1000), row("answer", 2000), row("answer", 90, dropped_reason="superseded"), row("answer", 5, error="overloaded"),
             row("answer", 700, route="proxy", cost=0.5), {"role": "answer", "route": "proxy", "usage": 3, "ms_done": "x"}]
    proxy, direct = trace.by_role(lines)
    assert proxy["route"] == "proxy" and proxy["calls"] == 2 and proxy["cost_usd"] == 0.5
    assert direct["ms_first_text"] == {"p50": 1500, "p90": 1900} and direct["cache_share"] == 0.75
    assert direct["dropped"] == {"superseded": 1} and direct["errors"] == {"overloaded": 1} and direct["cost_usd"] == 0.04
    assert trace.main([str(tmp_path)]) == 1                   # a call from before calls.jsonl
    (tmp_path / "calls.jsonl").write_text("".join(json.dumps(x) + "\n" for x in lines) + "{half")
    assert trace.main([str(tmp_path)]) == 0
    out = capsys.readouterr().out
    assert "1500 / 1900" in out and "superseded 1" in out and "1 unreadable lines" in out and "gross list price" in out


def test_the_report_splits_the_spend_when_the_trace_is_there(tmp_path):
    sess = session_copy(tmp_path)
    old = report.analyze(sess)
    assert old["totals"]["spend_per_role"] is None and report.SPEND_PER_ROLE in [b["signal"] for b in old["blind_spots"]]
    (sess / "calls.jsonl").write_text(json.dumps(row("answer", 1000)) + "\n")
    new = report.analyze(sess)
    assert [(e["role"], e["calls"]) for e in new["totals"]["spend_per_role"]] == [("answer", 1)]
    assert report.SPEND_PER_ROLE not in [b["signal"] for b in new["blind_spots"]]
    assert "answer (direct) $0.0100 in 1 calls" in report.render_markdown(new)
