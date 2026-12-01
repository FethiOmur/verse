"""Post-call report, damage checks (runtime/report.py): synthetic session folders with invented text, built here.

Each check reads only the newer logs (`closed_by` / `continues`, owner turns, `card{kind:"ack"}`, `call_dropped`, the app log's
`history ...` lines) or the events the brain always wrote; a session without them still gets a report and says what it skipped.
"""

from __future__ import annotations

import json
from datetime import datetime, timezone
from pathlib import Path

from verse_brain.runtime import report

T0 = 1_700_000_000.0
NAME = "damage-call"
TWENTY = " ".join(f"w{i}" for i in range(20)) + " with"


def iso(t: float) -> str:
    return datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.") + f"{int((t % 1) * 1000):03d}Z"


def row(tid, speaker, text, ta, kind="question", addressee="me", **extra):
    return {"turn_id": tid, "speaker": speaker, "text": text, "kind": kind, "addressee": addressee, "lang": "en",
            "t_audio_end": ta, "t_wall": T0 + ta, "run_start": T0, **extra}


def ev(t, name, **f):
    return {"t": T0 + t, "ev": name, **f}


def make(tmp: Path, rows: list, events: list, log: list[str] | None = None) -> tuple[Path, Path | None]:
    s = tmp / NAME
    s.mkdir()
    (s / "transcript.jsonl").write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")
    (s / "events.jsonl").write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")
    if log is None:
        return s, None
    p = tmp / "verse.log"
    p.write_text("\n".join([f"{iso(T0 - 0.5)} start session={NAME} lang=en mode=prepared route=meeting", *log,
                            f"{iso(T0 + 400)} run ended code=0"]) + "\n", encoding="utf-8")
    return s, p


def kinds(rep: dict, kind: str) -> list[dict]:
    return [p for p in rep["problems"] + rep["notes"] if p["kind"] == kind]


def three_findings_session(tmp: Path) -> tuple[Path, Path | None]:
    rows = [
        row("m1", "me", "Thanks for having me.", 5.0, kind="statement", addressee="unknown"),
        row("r1", "remote", "What is your notice period?", 10.0),
        row("r2", "remote", "And what about the salary range?", 12.0),
        row("r3", "remote", TWENTY, 30.0, kind="fragment", addressee="unknown"),
        row("r4", "remote", "That sounds like a nice setup for the team", 50.0, kind="statement", addressee="unknown"),
    ]
    events = [
        ev(1, "start", mode="prepared", route="meeting", lang="en"),
        ev(5.1, "turn", turn="m1", speaker="me", words=4, closed_by="quiet"),
        ev(10.1, "turn", turn="r1", speaker="remote", kind="question", cue=True, words=5, text="What is your notice period?",
           closed_by="quiet"),
        ev(11.0, "card", turn="r1", tier="F", id="f0001", kind="say", text="One month."),
        ev(12.1, "turn", turn="r2", speaker="remote", kind="question", cue=True, words=7, text="And what about the salary range?",
           closed_by="gap"),
        ev(13.0, "card", turn="r2", tier="F", id="f0002", kind="say", text="Open to the band."),      # r1's card lived 2 s
        ev(30.1, "turn", turn="r3", speaker="remote", kind="fragment", cue=False, words=21, text="w0 w1 w2", closed_by="quiet"),
        ev(30.2, "card_suppressed", turn="r3", reason="fragment"),
        ev(50.1, "turn", turn="r4", speaker="remote", kind="statement", cue=False, words=9, text="That sounds like a nice setup",
           closed_by="quiet"),
        ev(50.5, "probe", turn="r4", id="f0004", verdict="statement"),
        ev(50.9, "card", turn="r4", tier="F", id="f0004", kind="ack", text="Glad it sounds good."),
    ]
    return make(tmp, rows, events)


def test_ack_dropped_long_fragment_and_fast_replacement_all_appear(tmp_path):
    s, _ = three_findings_session(tmp_path)
    rep = report.analyze(s)
    assert rep["internal_errors"] == []
    # 1. the 21-word fragment no tier saw, with its drop reason
    long_ = kinds(rep, "turn_no_tier")
    assert [p["turn"] for p in long_] == ["r3"] and long_[0]["details"]["words"] == 21
    assert "fragment" in long_[0]["what"] and long_[0]["time"] == "00:30"
    # 2. r1's card was replaced by r2's after 2 s
    fast = kinds(rep, "card_replaced_fast")
    assert [p["turn"] for p in fast] == ["r1"] and fast[0]["details"]["shortest_s"] == 2.0
    assert fast[0]["details"]["replaced"][0]["replaced_by"] == "r2"
    # 3. the acknowledgement card is counted and listed, and is not an answer card (no card for r4 in the timeline)
    acks = kinds(rep, "ack_card")
    assert [p["turn"] for p in acks] == ["r4"] and acks[0]["time"] == "00:50"
    assert rep["totals"]["long_turns_no_tier"] == 1
    assert rep["totals"]["cards_replaced_fast"] == 1 and rep["totals"]["chains_with_fast_replacement"] == 1
    assert rep["totals"]["ack_cards"] == 1
    assert rep["totals"]["cards_by_tier"] == {"F": 2}
    md = report.render_markdown(rep)
    for needle in ("reached no tier", "replaced less than 5 s", "acknowledgement line", "Acknowledgement cards: 1",
                   "Remote turns of 8+ words that reached no tier: 1"):
        assert needle in md


def test_fast_replacements_are_counted_per_utterance_chain(tmp_path):
    rows = [row("r1", "remote", "Tell me about the project you led", 10.0),
            row("r2", "remote", "for the finance team specifically", 12.0, continues="r1", closed_by="quiet"),
            row("r3", "remote", "and how you measured it afterwards", 13.5, continues="r2", closed_by="quiet")]
    events = [ev(1, "start", mode="prepared", route="meeting"),
              ev(10.1, "turn", turn="r1", speaker="remote", kind="question", cue=True, words=7),
              ev(10.8, "card", turn="r1", tier="F", id="f0001", kind="say", text="One."),
              ev(12.1, "turn", turn="r2", speaker="remote", kind="question", cue=True, words=5, continues="r1"),
              ev(12.6, "card", turn="r2", tier="F", id="f0002", kind="say", text="Two."),
              ev(13.6, "turn", turn="r3", speaker="remote", kind="question", cue=True, words=6, continues="r2"),
              ev(14.2, "card", turn="r3", tier="F", id="f0003", kind="say", text="Three.")]
    s, _ = make(tmp_path, rows, events)
    rep = report.analyze(s)
    fast = kinds(rep, "card_replaced_fast")
    assert len(fast) == 1                                          # one finding for the whole utterance
    assert fast[0]["details"]["chain"] == ["r1", "r2", "r3"] and fast[0]["details"]["cards_replaced"] == 2
    assert rep["totals"]["cards_replaced_fast"] == 2 and rep["totals"]["chains_with_fast_replacement"] == 1
    assert rep["runs"][0]["timeline"][1]["continues"] == "r1"


def test_a_piece_the_next_turn_continues_is_not_a_lost_turn(tmp_path):
    rows = [row("r1", "remote", TWENTY, 10.0, kind="fragment"),
            row("r2", "remote", "and the rest of the sentence", 12.0, continues="r1")]
    events = [ev(1, "start", mode="prepared", route="meeting"),
              ev(10.1, "turn", turn="r1", speaker="remote", kind="fragment", words=21),
              ev(10.2, "call_dropped", turn="r1", tier="F", reason="continues", launched=False),
              ev(12.1, "turn", turn="r2", speaker="remote", kind="question", cue=True, words=5, continues="r1"),
              ev(12.6, "card", turn="r2", tier="F", id="f0002", kind="say", text="Answer.")]
    s, _ = make(tmp_path, rows, events)
    rep = report.analyze(s)
    assert not kinds(rep, "turn_no_tier")
    assert rep["totals"]["calls_dropped_by_reason"] == {"continues": 1}
    assert not kinds(rep, "call_dropped")                         # a continued piece is not a lost call


def test_turns_that_reach_no_tier_on_purpose_or_that_are_short_are_not_flagged(tmp_path):
    rows = [row("r1", "remote", TWENTY, 10.0, kind="statement", addressee="other"),
            row("r2", "remote", "one two three four five six seven", 20.0, kind="fragment"),
            row("r3", "remote", TWENTY, 30.0, kind="statement"),
            row("r4", "remote", TWENTY, 40.0, kind="statement")]
    events = [ev(1, "start", mode="prepared", route="meeting"),
              ev(10.1, "turn", turn="r1", speaker="remote", kind="statement", words=21),
              ev(10.2, "card_suppressed", turn="r1", reason="for_others"),
              ev(20.1, "turn", turn="r2", speaker="remote", kind="fragment", words=7),
              ev(20.2, "card_suppressed", turn="r2", reason="fragment"),
              ev(30.1, "turn", turn="r3", speaker="remote", kind="statement", words=21),
              ev(30.2, "probe", turn="r3", id="f0003", verdict="statement"),                 # a probe is a tier
              ev(40.1, "turn", turn="r4", speaker="remote", kind="statement", words=21)]      # no tier, no reason recorded
    s, _ = make(tmp_path, rows, events)
    rep = report.analyze(s)
    assert [p["turn"] for p in kinds(rep, "turn_no_tier")] == ["r4"]
    assert "no reason recorded" in kinds(rep, "turn_no_tier")[0]["what"]


def test_regenerate_of_a_turn_older_than_the_newest_question(tmp_path):
    rows = [row("r1", "remote", "What is your notice period?", 10.0),
            row("r2", "remote", "How would you scale the pipeline?", 20.0),
            row("r3", "remote", "Why did you leave your last role?", 30.0)]
    events = [ev(1, "start", mode="prepared", route="meeting"),
              ev(10.1, "turn", turn="r1", speaker="remote", kind="question", cue=True, words=5),
              ev(11, "card", turn="r1", tier="F", id="f0001", kind="say", text="One."),
              ev(20.1, "turn", turn="r2", speaker="remote", kind="question", cue=True, words=6),
              ev(21, "card", turn="r2", tier="F", id="f0002", kind="say", text="Two."),
              ev(24, "regenerate", turn="now-1", of="r2"),                 # the newest question: fine
              ev(30.1, "turn", turn="r3", speaker="remote", kind="question", cue=True, words=6),
              ev(33, "regenerate", turn="now-2", of="r2")]                 # r3 was asked since: the old card again
    s, _ = make(tmp_path, rows, events)
    rep = report.analyze(s)
    old = kinds(rep, "regenerate_old_card")
    assert len(old) == 1 and old[0]["turn"] == "r2" and old[0]["details"]["newest_question"] == "r3"
    assert old[0]["time"] == "00:33"
    assert rep["totals"]["regenerates_of_older_turn"] == 1


def test_calls_dropped_by_reason_and_a_hint_for_the_question_without_a_card(tmp_path):
    rows = [row("r1", "remote", "What is your notice period?", 10.0)]
    events = [ev(1, "start", mode="prepared", route="meeting"),
              ev(10.1, "turn", turn="r1", speaker="remote", kind="question", cue=True, words=5, closed_by="quiet"),
              ev(10.2, "call_dropped", turn="r1", tier="F", reason="rate_bucket", launched=False),
              ev(10.3, "call_dropped", turn="r1", tier="S", id="s0001", reason="superseded", running=True),
              ev(10.4, "call_dropped", turn="r1", tier="D", id="d0002", reason="sentinel"),
              ev(10.5, "call_dropped", turn="r1", tier="D", id="d0003", reason="superseded")]
    s, _ = make(tmp_path, rows, events)
    rep = report.analyze(s)
    assert rep["totals"]["calls_dropped_by_reason"] == {"rate_bucket": 1, "sentinel": 1, "superseded": 2}
    lost = kinds(rep, "call_dropped")
    assert [p["details"]["reason"] for p in lost] == ["rate_bucket"] and lost[0]["turn"] == "r1"
    assert any("rate_bucket" in c for c in kinds(rep, "question_no_card")[0]["details"]["causes"])
    assert "rate_bucket 1" in report.render_markdown(rep)
    assert not report.analyze(s)["internal_errors"]


def test_island_pinned_time_from_the_app_log(tmp_path):
    rows = [row("r1", "remote", "What is your notice period?", 10.0),
            row("r2", "remote", "How would you scale the pipeline?", 40.0)]
    events = [ev(1, "start", mode="prepared", route="meeting"),
              ev(10.1, "turn", turn="r1", speaker="remote", kind="question", cue=True, words=5),
              ev(11, "card", turn="r1", tier="F", id="f0001", kind="say", text="One."),
              ev(40.1, "turn", turn="r2", speaker="remote", kind="question", cue=True, words=6),
              ev(41, "card", turn="r2", tier="F", id="f0002", kind="say", text="Two."),
              ev(90, "turn", turn="m1", speaker="me", words=3)]
    log = [f"{iso(T0 + 20)} history back key=r1:f0001",
           f"{iso(T0 + 25)} history back key=r0:f0000",                 # still pinned: not a new pin
           f"{iso(T0 + 50)} history live key=r2:f0002 by=newer-turn",   # 30 s pinned, r2 was asked meanwhile
           f"{iso(T0 + 60)} history back key=r1:f0001",
           f"{iso(T0 + 63)} history live key=r2:f0002 by=forward"]      # 3 s: in the total, no problem line
    s, lp = make(tmp_path, rows, events, log)
    rep = report.analyze(s, log_path=lp)
    pins = kinds(rep, "island_pinned")
    assert len(pins) == 1 and pins[0]["details"]["s"] == 30.0 and pins[0]["time"] == "00:20"
    assert pins[0]["details"]["questions_while_pinned"] == ["r2"]
    assert rep["totals"]["pinned_s"] == 33.0
    assert rep["runs"][0]["damage"]["island_pinned"]["pins"] == 2
    assert "Island pinned on an earlier answer: 33 s" in report.render_markdown(rep)


def test_pin_still_open_when_the_run_ends(tmp_path):
    rows = [row("r1", "remote", "What is your notice period?", 10.0)]
    events = [ev(1, "start", mode="prepared", route="meeting"),
              ev(10.1, "turn", turn="r1", speaker="remote", kind="question", cue=True, words=5),
              ev(100, "turn", turn="m1", speaker="me", words=3)]
    s, lp = make(tmp_path, rows, events, [f"{iso(T0 + 20)} history back key=r1:f0001"])
    rep = report.analyze(s, log_path=lp)
    pin = kinds(rep, "island_pinned")[0]
    assert pin["details"]["s"] == 80.0 and "until the run ended" in pin["what"]


def test_old_session_without_the_new_fields_still_reports_and_lists_what_it_skipped(tmp_path):
    rows = [row("r1", "remote", "What is your notice period?", 10.0),
            row("r2", "remote", "And what about the salary range?", 12.0)]
    events = [ev(1, "start", mode="prepared", route="meeting"),
              ev(10.1, "turn", turn="r1", speaker="remote", kind="question", cue=True, text="What is your notice period?"),
              ev(11.0, "card", turn="r1", tier="F", id="f0001", kind="say", text="One month."),
              ev(12.1, "turn", turn="r2", speaker="remote", kind="question", cue=True, text="And the salary range?"),
              ev(13.0, "card", turn="r2", tier="F", id="f0002", kind="say", text="Open to the band.")]
    s, lp = make(tmp_path, rows, events, [f"{iso(T0 + 1)} brain status ready warm"])
    rep = report.analyze(s, log_path=lp)
    assert rep["internal_errors"] == []
    assert kinds(rep, "card_replaced_fast")                          # needs no new field: still counted (per turn)
    assert rep["totals"]["ack_cards"] is None and rep["totals"]["pinned_s"] is None
    assert rep["totals"]["calls_dropped_by_reason"] is None
    skipped = {x["check"] for x in rep["checks_skipped"]}
    assert {"acknowledgement cards", "calls dropped, by reason", "time the island was pinned on an earlier answer",
            "cards replaced under 5 s, per utterance chain"} <= skipped
    md = report.render_markdown(rep)
    assert "Skipped: acknowledgement cards" in md and "Acknowledgement cards: not checked" in md


def test_garbage_in_the_new_fields_never_crashes(tmp_path):
    rows = [row("r1", "remote", TWENTY, 10.0, kind="fragment", continues=5, closed_by=["x"]),
            row("r2", "remote", "short one", 12.0, continues="r2")]            # a turn that continues itself
    events = [ev(1, "start", mode="prepared", route="meeting"),
              ev(10.1, "turn", turn="r1", speaker="remote", kind="fragment", words="many", continues=7, closed_by={}),
              ev(10.2, "call_dropped", reason=None, tier=3),
              ev(10.3, "card", turn="r1", tier="F", id="f1", kind="ack", text=None),
              ev(12.1, "turn", turn="r2", speaker="remote", kind="question", continues="r2", words=2),
              ev(12.2, "regenerate", turn="now-1", of="nope")]
    s, lp = make(tmp_path, rows, events, ["history back key=", f"{iso(T0 + 3)} history ??? key="])
    rep = report.analyze(s, log_path=lp)
    assert rep["internal_errors"] == []
    report.render_markdown(rep)
