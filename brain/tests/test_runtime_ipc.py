"""The real process over pipes: every stdout line is flushed when emitted (read within 50 ms), stdin EOF and
`control stop` end the process. Runs `--fake` (no network, no key). Started without `-u`, so only the explicit
per-line flush can make this pass."""

from __future__ import annotations

import json
import os
import queue
import subprocess
import sys
import threading
import time
from pathlib import Path

from test_runtime_helpers import session_copy

from verse_brain.runtime.protocol import PROTOCOL, release_of

BRAIN = Path(__file__).resolve().parents[1]


def _spawn(**extra: str):
    env = {**os.environ, **extra}
    env.pop("PYTHONUNBUFFERED", None)
    return subprocess.Popen([sys.executable, "-m", "verse_brain.runtime", "--fake"], cwd=BRAIN, env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)


def _reader(p, q):
    for line in p.stdout:
        q.put((time.time(), line))
    q.put((time.time(), None))


def _send(p, msg: dict) -> None:
    p.stdin.write(json.dumps(msg) + "\n")
    p.stdin.flush()


def _collect(q, until: float) -> list[tuple[float, dict]]:
    out = []
    while time.time() < until:
        try:
            t, line = q.get(timeout=max(0.0, until - time.time()))
        except queue.Empty:
            break
        if line is None:
            break
        out.append((t, json.loads(line)))
    return out


def test_stdout_flush(tmp_path):
    sess = session_copy(tmp_path)
    p = _spawn()
    try:
        q: queue.Queue = queue.Queue()
        threading.Thread(target=_reader, args=(p, q), daemon=True).start()
        _send(p, {"type": "start", "session_dir": str(sess), "lang": "en"})
        got = _collect(q, time.time() + 10)
        while not any(e.get("state") == "ready" for _, e in got):
            more = _collect(q, time.time() + 5)
            assert more, "no ready status"
            got += more
        _send(p, {"type": "turn", "turn_id": "q1", "speaker": "remote", "text": "what did the pilot achieve?",
                  "addressee": "me", "t_audio_end": time.time()})
        got2 = _collect(q, time.time() + 1.0)  # the process is still running: nothing may wait for exit
        events = [e for _, e in got2]
        assert any(e["type"] == "delta" and e["tier"] == "F" for e in events)
        assert any(e["type"] == "delta" and e["tier"] == "D" for e in events)
        lags = [t_read - e["t"] for t_read, e in got + got2 if e["type"] == "metric"]
        assert lags and max(lags) < 0.050, max(lags)
        assert p.poll() is None
        _send(p, {"type": "control", "action": "stop"})
        assert p.wait(timeout=5) == 0
    finally:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=5)


def test_eof_exits_and_bad_lines_are_ignored():
    p = _spawn()
    try:
        p.stdin.write("not json\n{\"type\":\"nope\"}\n")
        p.stdin.flush()
        p.stdin.close()
        assert p.wait(timeout=5) == 0
        assert p.stdout.read() == ""
    finally:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=5)


def _until(q, pred, timeout: float) -> list[dict]:
    """Read events until one matches `pred`; returns everything read (empty list = timed out)."""
    seen: list[dict] = []
    end = time.time() + timeout
    while time.time() < end:
        try:
            _, line = q.get(timeout=max(0.0, end - time.time()))
        except queue.Empty:
            break
        if line is None:
            break
        seen.append(json.loads(line))
        if pred(seen[-1]):
            return seen
    return []


def test_summary_over_pipes(tmp_path):
    """Six finalized turns -> a `summary` event on the pipe; `control stop` writes summary.md and exits 0."""
    sess = session_copy(tmp_path)
    p = _spawn()
    try:
        q: queue.Queue = queue.Queue()
        threading.Thread(target=_reader, args=(p, q), daemon=True).start()
        _send(p, {"type": "start", "session_dir": str(sess), "lang": "en"})
        assert _until(q, lambda e: e.get("state") == "ready", 10), "no ready status"
        for i in range(3):
            _send(p, {"type": "turn", "turn_id": f"q{i}", "speaker": "remote", "text": f"question {i}?",
                      "addressee": "me", "t_audio_end": time.time()})
            time.sleep(0.4)
            _send(p, {"type": "turn", "turn_id": f"m{i}", "speaker": "me", "text": f"answer {i}",
                      "addressee": "unknown", "t_audio_end": time.time()})
        events = _until(q, lambda e: e["type"] == "summary", 5)
        assert events, "no summary event"
        s = [e for e in events if e["type"] == "summary"]
        assert s and s[0]["decisions"] and s[0]["actions"] and "final" not in s[0]
        assert any(e["type"] == "actions" and e["items"] for e in events)
        _send(p, {"type": "control", "action": "stop"})
        rest = _until(q, lambda e: e["type"] == "summary" and e.get("final") is not None, 5)
        assert p.wait(timeout=5) == 0
        fin = [e for e in rest if e["type"] == "summary" and e.get("final")]
        assert fin and fin[0]["path"] == str(sess / "summary.md")
        assert "## Actions" in (sess / "summary.md").read_text(encoding="utf-8")
    finally:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=5)


def _call(sess: Path, messages: list[dict]) -> list[dict]:
    """A whole call in one go: the lines are queued during the pre-warm and answered in order; `stop` ends the process."""
    p = _spawn(VERSE_EVENTS="1")
    out, err = p.communicate("".join(json.dumps(m) + "\n" for m in messages), timeout=20)
    assert p.returncode == 0, err
    return [json.loads(ln) for ln in out.splitlines()]


def _rows(path: Path) -> list[dict]:
    return [json.loads(ln) for ln in path.read_text(encoding="utf-8").splitlines()]


def test_two_runs_in_one_folder_keep_both_summaries_and_name_their_run(tmp_path):
    sess = session_copy(tmp_path)
    runs = ["1767000000.250", "1767007200.000"]
    for key in runs:
        ready = _call(sess, [
            {"type": "start", "session_dir": str(sess), "lang": "en", "protocol": PROTOCOL},
            {"type": "control", "action": "run", "run": key},
            {"type": "turn", "turn_id": "r1", "speaker": "remote", "text": "How often do you ship?", "addressee": "me",
             "kind": "question", "t_audio_end": 1.0},
            {"type": "control", "action": "stop"}])
        ready = next(e for e in ready if e.get("state") == "ready")
        assert ready["protocol"] == PROTOCOL and ready["release"] is None      # a checkout is not a release
    assert all((sess / f"summary-{k}.md").is_file() for k in runs)
    md = (sess / "summary.md").read_text()
    assert md.count("The pilot starts with one depot") == 2 and md.count("\n## Earlier run, ") == 1 and md.count("\n## Actions") == 1
    events, calls = _rows(sess / "events.jsonl"), _rows(sess / "calls.jsonl")
    assert [e["run"] for e in events if e["ev"] == "turn"] == runs
    assert "run" not in next(e for e in events if e["ev"] == "start")          # not known yet
    assert {c["run"] for c in calls} == set(runs) and all(c["t"] > 0 for c in calls)
    assert [c["run"] for c in calls if c["role"] == "final"] == runs


def test_another_protocol_number_is_a_clear_error_and_no_call(tmp_path):
    sess = session_copy(tmp_path)
    out = _call(sess, [{"type": "start", "session_dir": str(sess), "lang": "en", "protocol": PROTOCOL + 1},
                       {"type": "control", "action": "stop"}])
    (status,) = [e for e in out if e["type"] == "status"]
    assert status["state"] == "error" and status["reason"] == "protocol_mismatch"
    assert f"protocol {PROTOCOL + 1}, this brain {PROTOCOL}" in status["message"]
    assert not (sess / "events.jsonl").exists()


def test_the_release_is_read_beside_the_installed_brain(tmp_path):
    package = tmp_path / "abc1234" / "brain" / "verse_brain"
    package.mkdir(parents=True)
    assert release_of(package) is None
    record = tmp_path / "abc1234" / "RELEASE.json"
    record.write_text('{"sha": "abc1234", "protocol": 1}')
    assert release_of(package) == "abc1234"
    record.write_text("[]")
    assert release_of(package) is None


def test_shown_is_logged_without_any_text(tmp_path):
    sess = session_copy(tmp_path)
    shown = {"card_id": "f0001", "turn_id": "r1", "words": 38, "points": 2, "body_height": 141.5, "ms_since_turn_end": 900,
             "reason": "new", "me_active": False, "say_words_said": 0, "reading_line": "say"}
    _call(sess, [{"type": "start", "session_dir": str(sess), "lang": "en", "run": "1767000000.250"}, {"type": "shown", **shown},
                 {"type": "shown", **shown, "turn_id": "a whole sentence somebody said", "words": "38", "me_active": 1, "text": "secret"},
                 {"type": "control", "action": "stop"}])
    a, b = [e for e in _rows(sess / "events.jsonl") if e["ev"] == "shown"]
    assert a.pop("t") > 0 and a == {"ev": "shown", "run": "1767000000.250", **shown}
    assert not {"turn_id", "words", "me_active", "text"} & b.keys() and b["card_id"] == "f0001"


def test_a_run_key_that_is_no_key_never_reaches_a_file_name(tmp_path):
    sess = session_copy(tmp_path)
    _call(sess, [{"type": "start", "session_dir": str(sess), "lang": "en", "run": "../../x"},
                 {"type": "control", "action": "run", "run": 1767000000.25},
                 {"type": "turn", "turn_id": "r1", "speaker": "remote", "text": "Hello?", "addressee": "me", "t_audio_end": 1.0},
                 {"type": "control", "action": "stop"}])
    (own,) = sess.glob("summary-*.md")
    assert abs(float(own.stem.removeprefix("summary-")) - time.time()) < 60      # the time the brain was started
