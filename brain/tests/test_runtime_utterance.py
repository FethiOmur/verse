"""Utterance assembly and the brain's call drops (runtime/engine.py; wire fields in runtime/protocol.py).

- A remote `turn` with `continues` answers the joined text of the chain (previous pieces, then this one) as the current question;
  the previous piece's unfinished calls are discarded and never reach the app. Without the field nothing changes.
- A `fragment` turn of 8 or more words goes to the statement probe instead of being dropped.
- A statement never puts a card on screen; each piece keeps its own kind, and only an unanswered question carries over.
- The sources a line cites go to `card_done.refs`, never to the screen.
- In prepared mode the statement probe needs 5 words (a short turn with a bank hit is still answered).
- events.jsonl records owner turns, the new turn fields and every dropped call with its reason.

Structural checks only (calls, events, tails); the fake transport's canned text is never compared as model output.
"""

from __future__ import annotations

import asyncio
import json

import pytest
from test_runtime_helpers import DEEP_OK, FAST_OK, lines_script, make, session_copy, settle, run

from verse_brain.runtime.fake import Script
from verse_brain.runtime.protocol import turn_closed_by, turn_continues
from verse_brain.runtime.settings import HAIKU

FIRST = "can you tell me what your last job title"
SECOND = "really meant for the daily work"
THIRD = "with the client teams"


def is_probe(info) -> bool:
    return "STATEMENT CHECK" in info.tail


def responder(probe_text: str = "KIND: statement\nNONE", fast_delay: float = 0.0, deep_delay: float = 0.0):
    def r(info):
        if info.route == "D":
            return lines_script(DEEP_OK, first_byte_delay=deep_delay)
        if is_probe(info):
            return lines_script(probe_text)
        return lines_script(FAST_OK, first_byte_delay=fast_delay)
    return r


async def begin(b, sdir, mode: str | None = None) -> None:
    msg = {"type": "start", "session_dir": str(sdir), "lang": "en"}
    if mode is not None:
        msg["mode"] = mode
    await b.handle(msg)
    await b.warmed()


async def rturn(b, tid: str, text: str, kind: str | None = "question", speaker: str = "remote", t_end: float = 0.0, **extra):
    msg = {"type": "turn", "turn_id": tid, "speaker": speaker, "text": text, "addressee": "me", "t_audio_end": t_end, **extra}
    if kind is not None:
        msg["kind"] = kind
    await b.handle(msg)


def events_of(sdir, ev: str | None = None) -> list[dict]:
    p = sdir / "events.jsonl"
    if not p.exists():
        return []
    rows = [json.loads(x) for x in p.read_text(encoding="utf-8").splitlines() if x.strip()]
    return [r for r in rows if ev is None or r["ev"] == ev]


def question_of(info) -> str:
    tail = info.tail
    for key in ("CURRENT QUESTION", "CURRENT TURN"):
        i = tail.rfind(key)
        if i >= 0:
            return tail[i:].split(":", 1)[1].strip()
    return ""


def env(tmp_path, monkeypatch, r=None, **cfg):
    monkeypatch.setenv("VERSE_EVENTS", "1")
    b, t, em = make(r or responder(), **cfg)
    sdir = session_copy(tmp_path)
    (sdir / "events.jsonl").unlink(missing_ok=True)    # this test's copy starts with an empty log
    return b, t, em, sdir


# ---------------------------------------------------------------- protocol helpers
def test_turn_field_helpers():
    assert turn_continues({"turn_id": "r2", "continues": "r1"}) == "r1"
    assert turn_continues({"turn_id": "r2"}) is None
    assert turn_continues({"turn_id": "r2", "continues": "r2"}) is None
    assert turn_continues({"turn_id": "r2", "continues": 7}) is None
    assert turn_continues({"turn_id": "r2", "continues": ""}) is None
    for v in ("quiet", "gap", "me", "me_hold", "flush"):
        assert turn_closed_by({"closed_by": v}) == v
    assert turn_closed_by({"closed_by": "other"}) is None and turn_closed_by({}) is None


# ---------------------------------------------------------------- 1. continues
def test_continues_answers_the_joined_text_and_discards_the_previous_piece(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.3, deep_delay=0.3))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST, closed_by="quiet")
        await asyncio.sleep(0.05)                      # r1's F and D are in flight, nothing streamed yet
        await rturn(b, "r2", SECOND, continues="r1", closed_by="gap")
        await settle(b)
        return b, t, em, sdir

    b, t, em, sdir = run(go())
    r1_calls = [c for c in b.calls if c.turn_id == "r1"]
    assert r1_calls and all(c.discarded for c in r1_calls)
    assert not [e for e in em.events if e.get("turn_id") == "r1" and e["type"] in ("delta", "select", "opener_status")]
    fast = [c for c in t.by_route("F") if c.request["messages"][0]["content"][-1]["text"].find(SECOND) >= 0]
    assert len(fast) == 1
    q = question_of(fast[0])
    assert FIRST in q and SECOND in q and q.index(FIRST) < q.index(SECOND)
    assert {e["turn_id"] for e in em.of("delta")} == {"r2"}
    # the earlier piece is not repeated as a transcript turn above the joined question
    blocks = [x["text"] for x in fast[0].request["messages"][0]["content"][1:-1]]
    assert not any(FIRST in x for x in blocks)
    # the transcript keeps each piece as it was heard
    assert [x.text for x in b.turns] == [FIRST, SECOND]
    drops = events_of(sdir, "call_dropped")
    assert {d["id"] for d in drops if d["reason"] == "continues"} == {c.id for c in r1_calls}
    ev2 = next(r for r in events_of(sdir, "turn") if r["turn"] == "r2")
    assert ev2["continues"] == "r1" and ev2["closed_by"] == "gap" and ev2["joined_words"] == len((FIRST + " " + SECOND).split())
    ev1 = next(r for r in events_of(sdir, "turn") if r["turn"] == "r1")
    assert ev1["closed_by"] == "quiet" and "continues" not in ev1


def test_without_continues_each_turn_is_answered_alone(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.3, deep_delay=0.3))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await asyncio.sleep(0.05)
        await rturn(b, "r2", SECOND)
        await settle(b)
        return b, t, em, sdir

    b, t, em, sdir = run(go())
    assert not any(c.discarded for c in b.calls if c.turn_id == "r1")
    assert [question_of(c) for c in t.by_route("F")] == [FIRST, SECOND]
    assert not [d for d in events_of(sdir, "call_dropped") if d["reason"] == "continues"]


def test_a_chain_of_three_pieces_is_joined_in_order(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.2))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await rturn(b, "r2", SECOND, continues="r1")
        await rturn(b, "r3", THIRD, continues="r2")
        await settle(b)
        return b, t, em

    b, t, em = run(go())
    q = question_of(t.by_route("F")[-1])
    assert q == " ".join([FIRST, SECOND, THIRD])
    assert all(c.discarded for c in b.calls if c.turn_id in ("r1", "r2"))
    assert {e["turn_id"] for e in em.of("delta")} == {"r3"}


def test_a_fragment_that_continues_a_question_is_answered_with_it(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.2))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await rturn(b, "r2", "others", kind="fragment", continues="r1")
        await settle(b)
        return b, t, em

    b, t, em = run(go())
    assert question_of(t.by_route("F")[-1]) == FIRST + " others"
    assert not any(is_probe(c) for c in t.calls)
    assert {e["turn_id"] for e in em.of("delta")} == {"r2"}


def test_a_superseded_piece_launches_nothing_more(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.2))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await rturn(b, "r2", SECOND, continues="r1")
        n = len([c for c in b.calls if c.turn_id == "r1"])
        await b.handle({"type": "bank_hit", "turn_id": "r1", "bank_id": "b001", "score": 0.9})   # late hit on the old piece
        await settle(b)
        return b, n

    b, n = run(go())
    assert len([c for c in b.calls if c.turn_id == "r1"]) == n


# ---------------------------------------------------------------- 2. long fragments
def test_a_long_fragment_goes_to_the_statement_probe(tmp_path, monkeypatch):
    long_text = " ".join(f"word{i}" for i in range(19)) + " with"     # 20 words, ends on a fragment ender

    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await rturn(b, "f1", long_text, kind="fragment")
        await settle(b)
        return b, t, em, sdir

    b, t, em, sdir = run(go())
    assert len([c for c in t.calls if is_probe(c)]) == 1
    assert not [r for r in events_of(sdir, "card_suppressed") if r["reason"] == "fragment"]
    assert em.of("metric", stage="statement_probe", turn_id="f1")
    assert b.latest_remote_turn == "f1"


def test_a_short_fragment_is_still_dropped(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await rturn(b, "f1", "okay so we were thinking that in", kind="fragment")    # 7 words
        await settle(b)
        return t, sdir

    t, sdir = run(go())
    assert t.calls == []
    assert [r for r in events_of(sdir, "card_suppressed") if r["reason"] == "fragment"]


# ---------------------------------------------------------------- 3. no acknowledgement lines
@pytest.mark.parametrize("reply", ["KIND: statement\nSAY: Thanks, noted.", "SAY: Thanks, noted."])
def test_a_statement_puts_no_card_on_screen(reply, tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(reply))
        await begin(b, sdir)
        await rturn(b, "s1", "i will be sharing my screen in a moment", kind="statement")
        await settle(b)
        return em, sdir

    em, sdir = run(go())
    assert not em.of("delta") and not events_of(sdir, "card")
    assert [r["reason"] for r in events_of(sdir, "card_suppressed")] == ["probe_statement"]


# ---------------------------------------------------------------- 4. prepared-mode probe floor
def test_prepared_statement_below_five_words_launches_no_probe(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await rturn(b, "s1", "yep yep yep", kind="statement")
        await rturn(b, "s2", "sure that sounds good", kind="statement")           # 4 words
        await rturn(b, "s3", "that sounds really good to me", kind="statement")   # 6 words
        await settle(b)
        return t, em, sdir

    t, em, sdir = run(go())
    probes = [c for c in t.calls if is_probe(c)]
    assert len(probes) == 1 and "that sounds really good to me" in probes[0].tail
    skipped = {r["turn"] for r in events_of(sdir, "card_suppressed") if r["reason"] == "statement_skipped"}
    assert skipped == {"s1", "s2"}


def test_a_short_statement_with_a_bank_hit_is_still_answered(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await b.handle({"type": "bank_hit", "turn_id": "s1", "bank_id": "b001", "score": 0.9})
        await rturn(b, "s1", "about yourself", kind="statement")
        await settle(b)
        return t, em

    t, em = run(go())
    assert not any(is_probe(c) for c in t.calls)
    assert len(t.by_route("F")) == 1 and em.of("delta", turn_id="s1")


# ---------------------------------------------------------------- 5. what events.jsonl records
def test_owner_turns_are_logged_without_their_text(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await rturn(b, "m1", "yes I led that project for two years", kind="statement", speaker="me", t_end=12.5, closed_by="quiet")
        await settle(b)
        return sdir

    sdir = run(go())
    (row,) = [r for r in events_of(sdir, "turn") if r["turn"] == "m1"]
    assert row["speaker"] == "me" and row["words"] == 8 and row["t_audio_end"] == 12.5 and row["closed_by"] == "quiet"
    assert "text" not in row


def test_a_rate_bucket_drop_is_logged(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        b.limiters[HAIKU].try_acquire = lambda *a, **k: False
        await rturn(b, "q1", "what did the pilot achieve?")
        await settle(b)
        return sdir

    rows = [r for r in events_of(run(go()), "call_dropped") if r["reason"] == "rate_bucket"]
    assert rows and rows[0]["turn"] == "q1" and rows[0]["tier"] == "F"


def test_a_sentinel_line_is_logged(tmp_path, monkeypatch):
    def r(info):
        if info.route == "D":
            return lines_script(DEEP_OK)
        return lines_script("SAY: NONE")

    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, r)
        await begin(b, sdir)
        await rturn(b, "q1", "what did the pilot achieve?")
        await settle(b)
        return sdir

    rows = [x for x in events_of(run(go()), "call_dropped") if x["reason"] == "sentinel"]
    assert len(rows) == 1 and rows[0]["turn"] == "q1" and rows[0]["tier"] == "F" and rows[0]["id"].startswith("f")


def test_unselected_speculation_is_logged_as_superseded(tmp_path, monkeypatch):
    from test_runtime_helpers import speak

    words = "so tell me how exactly did you design the invoice extraction pipeline at your last company".split()

    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.0))
        await begin(b, sdir)
        await speak(b, "q1", words[:6], every=0.05)
        await rturn(b, "q1", "a completely different question about the budget and the people involved")
        await settle(b)
        return b, sdir

    b, sdir = run(go())
    s_ids = {c.id for c in b.calls if c.tier == "S"}
    assert s_ids
    rows = events_of(sdir, "call_dropped")
    assert {r["id"] for r in rows if r["reason"] == "superseded"} >= s_ids


# ---------------------------------------------------------------- 6. the earlier piece stays until the joined launch happens
def test_a_continuation_for_someone_else_leaves_the_earlier_answer_running(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.3, deep_delay=0.3))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await asyncio.sleep(0.05)                      # r1's F and D are in flight
        await rturn(b, "r2", SECOND, continues="r1", addressee="other")
        await settle(b)
        return b, t, em, sdir

    b, t, em, sdir = run(go())
    r1_calls = [c for c in b.calls if c.turn_id == "r1"]
    assert r1_calls and not any(c.discarded for c in r1_calls)
    assert {e["turn_id"] for e in em.of("delta")} == {"r1"}
    assert [question_of(c) for c in t.by_route("F")] == [FIRST]       # nothing was launched for the joined text
    assert not [d for d in events_of(sdir, "call_dropped") if d["reason"] == "continues"]
    assert b.ts["r1"].superseded_by is None


def test_a_refused_joined_launch_leaves_the_earlier_answer_running(tmp_path, monkeypatch):
    from verse_brain.runtime.settings import SONNET

    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.3, deep_delay=0.3))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await asyncio.sleep(0.05)
        for m in (HAIKU, SONNET):
            b.limiters[m].try_acquire = lambda *a, **k: False
        await rturn(b, "r2", SECOND, continues="r1")
        await settle(b)
        return b, em, sdir

    b, em, sdir = run(go())
    r1_calls = [c for c in b.calls if c.turn_id == "r1"]
    assert r1_calls and not any(c.discarded for c in r1_calls)
    assert {e["turn_id"] for e in em.of("delta")} == {"r1"}
    drops = events_of(sdir, "call_dropped")
    assert {d["turn"] for d in drops if d["reason"] == "rate_bucket"} == {"r2"}
    assert not [d for d in drops if d["reason"] == "continues"]


# ---------------------------------------------------------------- 7. a tail that adds nothing keeps the card on screen
def test_adds_content_rule():
    from verse_brain.runtime.engine import adds_content

    chain = "can you tell me what your last job title"
    assert not adds_content("right?", chain)
    assert not adds_content("you know", chain)
    assert not adds_content("your last job title", chain)                        # a repeat of the chain's own words
    assert not adds_content("the job title at the last company", chain)          # one new content word
    assert adds_content("and which budget did the client teams approve", chain)  # 4 new content words
    assert adds_content("and why?", chain)                                       # a new question word
    assert adds_content("do you still use it", chain)                            # question order: auxiliary + subject
    assert not adds_content("can you", chain)                                    # ... but not the one the chain already has


def tail_run(tmp_path, monkeypatch, *pieces: str, kind: str = "fragment"):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await settle(b)                                # r1's card is complete on screen
        for i, text in enumerate(pieces, 2):
            await rturn(b, f"r{i}", text, kind=kind, continues=f"r{i - 1}")
            await settle(b)
        return b, t, em, sdir
    return run(go())


def test_a_tail_after_a_shown_answer_launches_nothing(tmp_path, monkeypatch):
    b, t, em, sdir = tail_run(tmp_path, monkeypatch, "right?", "you know")
    assert [question_of(c) for c in t.by_route("F")] == [FIRST]
    assert len(t.by_route("D")) == 1
    assert not any(c.discarded for c in b.calls if c.turn_id == "r1")
    assert {e["turn_id"] for e in em.of("delta")} == {"r1"}
    tails = [d for d in events_of(sdir, "call_dropped") if d["reason"] == "tail"]
    assert [(d["turn"], d["by"]) for d in tails] == [("r2", "r1"), ("r3", "r1")]   # the chain's card stays r1's
    assert b.latest_remote_turn == "r1"
    assert not [d for d in events_of(sdir, "call_dropped") if d["reason"] == "continues"]


def test_a_continuation_with_real_content_re_answers_the_joined_question(tmp_path, monkeypatch):
    more = "and which budget did the client teams approve"
    b, t, em, sdir = tail_run(tmp_path, monkeypatch, "right?", more, kind="question")
    qs = [question_of(c) for c in t.by_route("F")]
    assert qs == [FIRST, " ".join([FIRST, "right?", more])]
    assert b.ts["r1"].superseded_by == "r3" and b.ts["r2"].superseded_by == "r3"
    assert {e["turn_id"] for e in em.of("delta")} == {"r1", "r3"}
    assert [d["turn"] for d in events_of(sdir, "call_dropped") if d["reason"] == "tail"] == ["r2"]


def test_a_short_new_question_re_answers(tmp_path, monkeypatch):
    b, t, em, sdir = tail_run(tmp_path, monkeypatch, "and why?", kind="question")
    assert [question_of(c) for c in t.by_route("F")] == [FIRST, FIRST + " and why?"]
    assert not [d for d in events_of(sdir, "call_dropped") if d["reason"] == "tail"]


def test_a_tail_before_the_answer_shows_still_re_answers(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.3, deep_delay=0.3))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await asyncio.sleep(0.05)                      # nothing of r1's answer is on screen yet
        await rturn(b, "r2", "right?", kind="fragment", continues="r1")
        await settle(b)
        return t, sdir

    t, sdir = run(go())
    assert [question_of(c) for c in t.by_route("F")] == [FIRST, FIRST + " right?"]
    assert not [d for d in events_of(sdir, "call_dropped") if d["reason"] == "tail"]


# ---------------------------------------------------------------- 8. each piece keeps its own kind
ASIDE = "and we moved the whole reporting team to the new office in spring"


def test_a_statement_after_a_shown_answer_gives_no_new_answer(tmp_path, monkeypatch):
    """The answer is on screen: what they say next is judged by its own words, and the running detail tier is left alone."""
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(deep_delay=0.4))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await asyncio.sleep(0.2)                       # r1's first lines are on screen, its D still runs
        await rturn(b, "r2", ASIDE, kind="statement", continues="r1")
        await settle(b)
        return b, t, em, sdir

    b, t, em, sdir = run(go())
    assert [question_of(c) for c in t.by_route("F") if not is_probe(c)] == [FIRST]
    (probe,) = [c for c in t.calls if is_probe(c)]
    assert question_of(probe) == ASIDE, "the joined text would ask the answered question again"
    assert any(FIRST in x["text"] for x in probe.request["messages"][0]["content"][:-1]), "the question stays in the transcript"
    assert {e["turn_id"] for e in em.of("delta")} == {"r1"} and em.of("delta", tier="D")
    assert not [d for d in events_of(sdir, "call_dropped") if d["reason"] == "continues"]


def test_a_statement_before_any_line_is_answered_with_the_question(tmp_path, monkeypatch):
    """Joining cancels the first call, so its question carries over: one answer, to the joined text."""
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.3, deep_delay=0.3))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await asyncio.sleep(0.05)
        await rturn(b, "r2", ASIDE, kind="statement", continues="r1")
        await settle(b)
        return t, em

    t, em = run(go())
    assert not [c for c in t.calls if is_probe(c)]
    assert question_of(t.by_route("F")[-1]) == FIRST + " " + ASIDE
    assert {e["turn_id"] for e in em.of("delta")} == {"r2"}


def test_a_monologue_after_an_answer_stays_a_statement(tmp_path, monkeypatch):
    more = "then the finance people asked for monthly numbers from every single region"

    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await settle(b)
        await rturn(b, "r2", ASIDE, kind="statement", continues="r1")
        await rturn(b, "r3", more, kind="statement", continues="r2")
        await settle(b)
        return t, em

    t, em = run(go())
    assert question_of([c for c in t.calls if is_probe(c)][-1]) == ASIDE + " " + more, "the statement pieces are still one utterance"
    assert {e["turn_id"] for e in em.of("delta")} == {"r1"}


def test_a_short_follow_up_sent_as_a_fragment_reaches_the_probe(tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder("KIND: question\n" + FAST_OK))
        await begin(b, sdir)
        await rturn(b, "r1", FIRST)
        await settle(b)
        await rturn(b, "r2", "and why?", kind="fragment", continues="r1")
        await settle(b)
        return b, em

    b, em = run(go())
    assert {e["turn_id"] for e in em.of("delta")} == {"r1", "r2"} and b.latest_remote_turn == "r2"


@pytest.mark.parametrize("press", ["while_open", "after_close"])
def test_a_statement_after_a_card_now_answer_gives_no_new_answer(press, tmp_path, monkeypatch):
    """The card he asked for with the key answers the turn: the question must not be asked again with the next piece."""
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        if press == "while_open":
            await b.handle({"type": "partial", "turn_id": "r1", "speaker": "remote", "text": FIRST})
        else:
            await rturn(b, "r1", FIRST, kind="statement")
            await settle(b)                            # the probe took it for a statement: no card until he presses
        await b.handle({"type": "control", "action": "card_now"})
        await settle(b)
        if press == "while_open":
            await rturn(b, "r1", FIRST)
            await settle(b)
        n = len(t.calls)
        await rturn(b, "r2", ASIDE, kind="statement", continues="r1")
        await settle(b)
        await rturn(b, "r3", "right?", kind="fragment", continues="r1")
        await settle(b)
        return b, t.calls[n:], em, sdir

    b, later, em, sdir = run(go())
    assert [(is_probe(c), question_of(c)) for c in later] == [(True, ASIDE)]
    assert {e["turn_id"] for e in em.of("delta")} == {"now-1"}
    assert [(d["turn"], d["by"]) for d in events_of(sdir, "call_dropped") if d["reason"] == "tail"] == [("r3", "now-1")]


def test_a_statement_before_a_card_now_line_gives_one_joined_answer(tmp_path, monkeypatch):
    """The key's card has no line out yet: the joined text is answered, and the key's call gives way like any earlier piece."""
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder(fast_delay=0.3, deep_delay=0.3))
        await begin(b, sdir)
        await b.handle({"type": "partial", "turn_id": "r1", "speaker": "remote", "text": FIRST})
        await b.handle({"type": "control", "action": "card_now"})
        await rturn(b, "r1", FIRST)
        await asyncio.sleep(0.05)
        await rturn(b, "r2", ASIDE, kind="statement", continues="r1")
        await settle(b)
        return t, em

    t, em = run(go())
    assert question_of(t.by_route("F")[-1]) == FIRST + " " + ASIDE
    assert {e["turn_id"] for e in em.of("delta")} == {"r2"}


def test_a_card_now_on_half_a_question_does_not_answer_the_whole(tmp_path, monkeypatch):
    more = FIRST + " was and which client teams you worked with"

    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await b.handle({"type": "partial", "turn_id": "r1", "speaker": "remote", "text": FIRST})
        await b.handle({"type": "control", "action": "card_now"})
        await settle(b)
        await rturn(b, "r1", more)
        await settle(b)
        return b, em

    b, em = run(go())
    assert {e["turn_id"] for e in em.of("delta")} == {"now-1", "r1"} and b.ts["r1"].answered_by is None


# ---------------------------------------------------------------- 9. sources never reach the screen
def test_sources_are_logged_and_not_shown(tmp_path, monkeypatch):
    def r(info):
        if info.route == "D":
            return lines_script("OPENER_OK\n- Entry time fell to two minutes (prep:L14, f010).\n- (b003)")
        return lines_script("SAY: I led the pilot (2 weeks) for a year. (b012)\n- It ran in six depots [me:m412]\nBANK: none")

    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, r)
        await begin(b, sdir)
        await rturn(b, "q1", "what did the pilot achieve?")
        await settle(b)
        return em, sdir

    em, sdir = run(go())
    lines = {tier: "".join(e["text"] + ("\n" if e["line_done"] else "") for e in em.of("delta", tier=tier)).splitlines() for tier in "FD"}
    assert lines == {"F": ["SAY: I led the pilot (2 weeks) for a year.", "- It ran in six depots"],
                     "D": ["- Entry time fell to two minutes."]}
    done = {r["tier"]: r for r in events_of(sdir, "card_done")}
    assert done["F"]["refs"] == ["b012", "me:m412"] and done["D"]["refs"] == ["prep:L14", "f010"]
    assert done["F"]["say"] == "I led the pilot (2 weeks) for a year."


# ---------------------------------------------------------------- 10. acknowledgements are not answer cards
def test_ack_cards_are_not_counted_as_answer_cards():
    from verse_brain.persona.rows import session_card_records

    events = [
        {"ev": "card", "turn": "s1", "tier": "F", "id": "f0001", "kind": "ack", "text": "Thanks, noted."},
        {"ev": "card", "turn": "q1", "tier": "F", "id": "f0002", "kind": "say", "text": "I led the pilot for a year."},
    ]
    assert [(c.id, c.turn) for c in session_card_records(events)] == [("f0002", "q1")]


# ---------------------------------------------------------------- 11. DO NOT SAY in the system prompt
def test_do_not_say_rule_only_with_a_pack_that_has_the_section():
    import json as _json

    from verse_brain.prep.pack import render_pack
    from verse_brain.runtime.prompt import SYSTEMS, SYSTEMS_ME, Turn, build_request, render_about_block
    from verse_brain.runtime.settings import route_params

    facts = [{"id": "f001", "kind": "number", "text": "Team size", "value": "12", "sources": [{"ref": "prep:L3"}]}]
    plain = render_pack(facts, [], [], [])
    ruled = render_pack(facts, [], [], [], do_not_say=[{"kind": "rule", "text": "the salary range", "ref": "prep:L9"}])
    for route in ("S", "F", "C", "D"):
        params = route_params("D" if route == "D" else "F")
        assert [b["text"] for b in build_request(route, params, plain, [], "tail")["system"]] == [SYSTEMS[route]]
        text = build_request(route, params, ruled, [], "tail")["system"][0]["text"]
        assert text.startswith(SYSTEMS[route]) and "DO NOT SAY" in text[len(SYSTEMS[route]):]
        rule = text[len(SYSTEMS[route]):]
        assert "give no value for it" in rule and "Never open the SAY line with a deferral" in rule
        assert "confirm it in writing" not in rule   # the old rule handed the fast tier a deferral to copy
        about = render_about_block("## WHO I AM\n- [m101] engineer | owner")
        me = build_request(route, params, ruled, [], "tail", about=about)["system"][0]["text"]
        assert me.startswith(SYSTEMS_ME[route]) and "DO NOT SAY" in me[len(SYSTEMS_ME[route]):]
    sys_of = lambda r, turns, tail: _json.dumps(build_request(r, route_params("F"), ruled, turns, tail)["system"])  # noqa: E731
    # S, F and C keep one system prompt (one cache entry), and it does not change between the requests of a call
    assert sys_of("S", [], "a") == sys_of("F", [], "a") == sys_of("C", [Turn("t1", "remote", "hi")], "b")
