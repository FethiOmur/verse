"""Clause-anchored bank matching: a long unpunctuated turn carries its question at the end, and the whole turn never reaches
the threshold against a short prepared question. Each embedding job also scores the text from the last mid-turn question
cue to the end of the turn (the joined chain when the turn continues an earlier piece), with its own accept-rule state and
the same gates, and the better hit wins.

Fake embedders only (cosines set by rule or by word overlap); the "before" side of every comparison is the same engine with
the clause lane switched off (`question_clause` patched to return None). Synthetic text only."""

from __future__ import annotations

import re

import pytest
from test_runtime_embed import ESESSION, FakeEmbedder, embed_hits, idle
from test_runtime_embed import make as embed_make
from test_runtime_embed import partial as embed_partial
from test_runtime_embed import start as embed_start
from test_runtime_helpers import run, settle
from test_runtime_turnfixes import late_responder

import verse_brain.runtime.engine as engine_mod
from verse_brain.runtime.embed import PREFIX, bank_phrases, question_clause
from verse_brain.runtime.protocol import load_session

PREAMBLE = "we are a small team in the north and the office moved last year so"
ASK = "when could you start if we made an offer"
LONG_Q = f"{PREAMBLE} {ASK}"
# The preamble dilutes the whole turn (0.86, under the 0.90 threshold); the clause alone is a clean paraphrase of b015.
# First matching rule wins: a text with the preamble in it never reaches the clause rule.
DILUTED = [("office moved", {"b015": 0.86, "b002": 0.84}), ("could you start", {"b015": 0.925, "b009": 0.84})]


def lane_off(monkeypatch) -> None:
    """The engine before this fix: no clause lane."""
    monkeypatch.setattr(engine_mod, "question_clause", lambda *a, **k: None)


async def close_turn(b, tid: str, text: str, kind: str, continues: str | None = None) -> None:
    msg = {"type": "turn", "turn_id": tid, "speaker": "remote", "text": text, "addressee": "me", "kind": kind,
           "t_audio_end": 0.0}
    if continues is not None:
        msg["continues"] = continues
    await b.handle(msg)


# ------------------------------------------------------------------ the anchor


def test_clause_opens_at_the_last_mid_turn_cue_run():
    assert question_clause(LONG_Q, "en", 5) == (len(PREAMBLE.split()), ASK)
    # a run of cue words opens at its first word ("how do you", not "do you")
    assert question_clause("the team ships every week and how do you test prompt changes", "en", 5)[1] == \
        "how do you test prompt changes"
    # an auxiliary in question order opens a clause ...
    assert question_clause("the role is remote first and do you have a notice period", "en", 5)[1] == \
        "do you have a notice period"
    # ... in statement order it does not ("the result was", "is open"): the earlier clause stands
    assert question_clause("our team is small but tell me about the project and the result it had was", "en", 5)[1] == \
        "tell me about the project and the result it had was"
    # a question word in front of a subject opens a subordinate clause, not a question
    assert question_clause("how did you end up where you are today in your career", "en", 5) is None
    assert question_clause("the hiring takes three weeks and when we make an offer people start soon", "en", 5) is None
    # a question-order auxiliary a few words after a question word belongs to it
    assert question_clause("the office moved last year so how soon could you join us", "en", 5)[1] == \
        "how soon could you join us"


def test_no_clause_when_the_turn_starts_with_its_question_or_the_clause_is_short():
    assert question_clause("how did you end up where you are", "en", 5) is None        # cue run at word 0, short tail cue
    assert question_clause("so how did you end up in this field", "en", 5) is None     # only a leader word in front
    assert question_clause("we moved the office last year and how is it", "en", 5) is None   # clause under 5 words
    assert question_clause("our team ships routing tools for freight carriers every week", "en", 5) is None   # no cue
    assert question_clause(LONG_Q, "it", 5) is None                                    # no cue set for the language


# ------------------------------------------------------------------ the engine lanes


@pytest.mark.parametrize("lane", ["on", "off"])
def test_final_text_hits_on_the_clause_where_the_whole_turn_misses(lane, monkeypatch):
    if lane == "off":
        lane_off(monkeypatch)

    async def go():
        fe = FakeEmbedder(DILUTED, delay=0.2)      # the match lands before the statement probe answers
        b, t, em = embed_make(fe, late_responder(probe_delay=0.8))
        await embed_start(b)
        await close_turn(b, "r1", LONG_Q, "statement")
        await idle(b)
        await settle(b)
        return em, fe

    em, fe = run(go())
    hits = embed_hits(em)
    if lane == "off":
        assert fe.queries == [LONG_Q] and not hits, "the whole turn alone stays under the threshold"
        return
    assert fe.queries == [LONG_Q, ASK], "one job scores the whole turn and its clause"
    assert [(h["turn_id"], h["bank_id"]) for h in hits] == [("r1", "b015")]
    assert em.of("metric", stage="late_hit_rescue", turn_id="r1"), "the statement turn is answered through the late hit"
    clause = em.of("metric", stage="embed_clause", turn_id="r1")
    assert len(clause) == 1 and clause[0]["hit"] == "b015" and clause[0]["final"] is True


@pytest.mark.parametrize("lane", ["on", "off"])
def test_partials_hit_on_the_clause_after_the_consecutive_gate(lane, monkeypatch):
    """Growing partials: the clause lane keeps its own run and hits on the third consecutive passing partial (the base
    lane's gate, unchanged); the whole-turn lane never passes."""
    if lane == "off":
        lane_off(monkeypatch)
    ask = ASK.split()
    partials = [f"{PREAMBLE} {' '.join(ask[:n])}" for n in (5, 6, 7, 8)]

    async def go():
        fe = FakeEmbedder(DILUTED)
        b, t, em = embed_make(fe, late_responder())
        await embed_start(b)
        seen = []
        for p in partials:
            await embed_partial(b, "r1", p)
            await idle(b)
            seen.append(len(embed_hits(em)))
        return em, seen

    em, seen = run(go())
    if lane == "off":
        assert seen == [0, 0, 0, 0]
        return
    assert seen == [0, 0, 1, 1], "hit on the third clause evaluation, sent once"
    assert [(h["turn_id"], h["bank_id"]) for h in embed_hits(em)] == [("r1", "b015")]
    assert not any(m["accepted"] for m in em.of("metric", stage="embed")), "the whole-turn lane never passed its gates"


def test_a_new_anchor_restarts_the_clause_run():
    """Two passing evaluations on one clause, then the clause opens at a later cue: its run starts over, so the hit needs
    three evaluations of the new clause."""
    first = "we are a small team in the north and the office moved so when could you start if we"
    later = first + " made an offer and how soon could you join us here"
    rules = [("office moved", {"b015": 0.86}), ("could you start", {"b015": 0.925}), ("how soon", {"b015": 0.925})]

    async def go():
        fe = FakeEmbedder(rules)
        b, t, em = embed_make(fe, late_responder())
        await embed_start(b)
        seen = []
        for p in (first, first + " made", later, later + " today", later + " today please"):
            await embed_partial(b, "r1", p)
            await idle(b)
            seen.append(len(embed_hits(em)))
        return em, seen

    em, seen = run(go())
    at = [m["at"] for m in em.of("metric", stage="embed_clause", turn_id="r1")]
    assert len(set(at)) == 2, at
    assert seen == [0, 0, 0, 0, 1], "two evaluations of the old clause do not count for the new one"


def test_joined_chain_of_a_continuing_turn_is_anchored():
    """The question is cut in two pieces: the first ends on "when could you", the second ("start if we made an offer") is
    under the word floor alone. The joined chain's clause hits; the first piece alone did not."""
    head = PREAMBLE + " when could you"
    tail = "start if we made an offer"

    def go_with(off: bool, monkeypatch):
        if off:
            lane_off(monkeypatch)

        async def go():
            fe = FakeEmbedder(DILUTED)
            b, t, em = embed_make(fe, late_responder())
            await embed_start(b)
            await close_turn(b, "r1", head, "statement")
            await idle(b)
            await settle(b)
            assert not embed_hits(em), "the first piece alone: whole turn diluted, its clause under the floor"
            await close_turn(b, "r2", tail, "fragment", continues="r1")
            await idle(b)
            await settle(b)
            return em
        return run(go())

    with pytest.MonkeyPatch.context() as mp:
        em_off = go_with(True, mp)
    assert not embed_hits(em_off), "before: the joined chain scored whole stays under the threshold"
    with pytest.MonkeyPatch.context() as mp:
        em_on = go_with(False, mp)
    assert [(h["turn_id"], h["bank_id"]) for h in embed_hits(em_on)] == [("r2", "b015")]


@pytest.mark.parametrize("whole,clause,want", [(0.915, 0.95, "b015"), (0.95, 0.915, "b001")])
def test_the_better_of_the_two_hits_is_taken(whole, clause, want):
    rules = [("office moved", {"b001": whole}), ("could you start", {"b015": clause})]

    async def go():
        fe = FakeEmbedder(rules)
        b, t, em = embed_make(fe, late_responder())
        await embed_start(b)
        await close_turn(b, "r1", LONG_Q, "statement")
        await idle(b)
        await settle(b)
        return em

    em = run(go())
    assert [h["bank_id"] for h in embed_hits(em)] == [want], "one hit, from the lane with the higher top-1"


# ------------------------------------------------------------------ precision: statements gain no hits


STOP = frozenset("""a an the and so to of in on for with at by from we you i us our your it its is are be been do did does that
this there here have has had was were would could can will if me my what when how why who which where about just really very
like now then also all more than they them their he she his her or but not no as up out into over get got make""".split())


def _content(text: str) -> list[str]:
    return [w for w in re.findall(r"[a-z']+", text.lower()) if w not in STOP]


class OverlapEmbedder(FakeEmbedder):
    """Cosine with an entry = 0.80 + 0.17 x the share of the query's content words found in that entry's phrases: a text
    made of one entry's words scores high, preamble dilutes it. Topic words inside a statement raise its score too, which
    is what a wrongly anchored clause would exploit."""

    def __init__(self) -> None:
        super().__init__([])
        sess = load_session(ESESSION)
        self.vocab = {bid: {w for p in bank_phrases(rec, "en") for w in _content(p)} for bid, rec in sess.bank.items()}

    def embed(self, text: str) -> list[float]:
        body = text[len(PREFIX):] if text.startswith(PREFIX) else text
        if body in self.docs:
            return self._doc(self.docs[body])
        self.queries.append(body)
        q = _content(body)
        d = {bid: 0.17 * (sum(w in v for w in q) / len(q) if q else 0.0) for bid, v in self.vocab.items()}
        norm = sum(x * x for x in d.values())
        if norm > 0.039:                       # keep the query a valid unit vector (FakeEmbedder._query)
            d = {k: x * (0.039 / norm) ** 0.5 for k, x in d.items()}
        return self._query({k: self.BASE + x for k, x in d.items()})


# Long statements in the style of an interviewer's monologue, several with topic words of the bank and mid-turn wh-words.
STATEMENTS = [
    "our team builds routing tools for freight carriers and what we care about most is shipping small changes every week",
    "the hiring process usually takes three weeks and when we make an offer people often start within a month or so",
    "we evaluate every release with the product team before it goes out which keeps the system stable for the drivers",
    "the role sits in the platform group where most of the work is on the prompt pipeline and the evaluation tooling",
    "my background is in operations and I joined the company two years ago when the first version of the tool shipped",
    "we have offices in two cities and the team you would join is the one that owns the billing system and its releases",
    "what I like about this team is that people own their projects from the first draft to the release in production",
    "the next step after this call is a technical interview where you meet two engineers who work on the routing engine",
    "the position is fully remote and the earliest projects would be about the notice system that tells drivers about delays",
    "last quarter we changed how prompts are tested and the regressions we used to see after every change mostly went away",
]
# Long questions with the ask at the end, each a paraphrase of one entry.
QUESTIONS = [
    ("we are a small team in the north and the office moved last year so when could you start if we made an offer", "b015"),
    ("the platform group owns the routing engine and the billing system so how do you test prompt changes", "b009"),
    ("thanks for joining today I will tell you a bit about the company later but first can you walk us through your background",
     "b001"),
]


def _count_hits(monkeypatch, turns: list[str], off: bool) -> tuple[int, list[str], int]:
    with monkeypatch.context() as mp:
        if off:
            lane_off(mp)

        async def go():
            b, t, em = embed_make(OverlapEmbedder(), late_responder())
            await embed_start(b)
            for i, text in enumerate(turns):
                await close_turn(b, f"r{i}", text, "statement")
                await idle(b)
                await settle(b)
            return em

        em = run(go())
    hits = embed_hits(em)
    return len(hits), [h["bank_id"] for h in hits], len(em.of("metric", stage="embed_clause"))


def test_statements_gain_no_hits_and_questions_gain_recall(monkeypatch):
    before, _, _ = _count_hits(monkeypatch, STATEMENTS, off=True)
    after, ids, clauses = _count_hits(monkeypatch, STATEMENTS, off=False)
    assert clauses >= 3, "some statements do carry a mid-turn cue, so the clause lane was exercised on them"
    assert after <= before, f"statements: {before} hits before, {after} after ({ids})"
    q_before, _, _ = _count_hits(monkeypatch, [q for q, _ in QUESTIONS], off=True)
    q_after, q_ids, _ = _count_hits(monkeypatch, [q for q, _ in QUESTIONS], off=False)
    assert q_before == 0, "the fake dilutes long turns like the real model: no whole-turn hit"
    assert q_ids == [want for _, want in QUESTIONS], f"every question reaches its entry through the clause ({q_ids})"
    assert q_after > q_before
