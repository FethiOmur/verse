"""Continuation routing, bank-matcher heads and the endpoint gates (runtime/engine.py, runtime/embed.py, runtime/me.py).

- Tail rule (`tail_reason`): an anaphoric request for elaboration and a statement/fragment piece with no question cue of its own
  keep the card on screen (a remark of up to 7 new content words, any piece under 4); an elliptical opener addressed to the
  listener ("and your ...", "the same for ...") is a cue; a stutter in statement order ("I should I should") is no question cue;
  contractions fold in content_words.
- A continuation piece's partials are not scored by the paraphrase matcher (`partial.continues`); the final pass judges the
  joined text.
- Question heads: the final pass also scores the first words from each question anchor, with the same gates.
- The statement probe's `KIND: question` needs 3 content words or an elliptical opener; an S card needs to cover the final
  text (`s_covers`: every content word, or one respelled word on a question of 8+ words).
- A continuation piece with a question anchor of its own scores no head from the earlier piece's question.
- events.jsonl `embed` records every lane's scores and gate.

Fake embedder and fake transport only; every sentence is invented. Structural checks (calls, events, ids), never model text."""

from __future__ import annotations

import json
import shutil

import pytest
from test_runtime_embed import ESESSION, FakeEmbedder, embed_hits, idle
from test_runtime_embed import make as embed_make
from test_runtime_embed import partial as embed_partial
from test_runtime_embed import start as embed_start
from test_runtime_helpers import make, partial, run, settle, start, turn
from test_runtime_turnfixes import late_responder
from test_runtime_utterance import begin, env, events_of, question_of, responder, rturn

from verse_brain.runtime.embed import AcceptRule, gate_failed, question_anchors, question_heads, spoken_form
from verse_brain.runtime.engine import adds_content, elliptical_opener, own_cue, s_covers, tail_reason
from verse_brain.runtime.me import content_words

CHAIN = "which database did you pick for the reporting service last year"


# ------------------------------------------------------------------ content words and cues


def test_contractions_and_possessives_fold_before_the_stopword_check():
    assert content_words("that's good") == {"good"}            # "that's" -> "that", a stopword (it was "that'")
    assert content_words("the client's budget") == {"client", "budget"}
    assert content_words("we don't know") == {"know"}
    assert content_words("they're testing") == {"testing"}


def test_a_statement_order_stutter_is_no_question_cue():
    assert not own_cue("okay fine I should I should check the schedule again tomorrow")
    assert own_cue("can I ask you about the schedule")                 # question order at the start
    assert own_cue("so do you still use it")
    assert own_cue("then we move the second round to thursday if you don't mind")   # a request for permission
    assert own_cue("which tools did the team pick")                    # a question word
    assert own_cue("and your experience with Kubernetes and Terraform in production")   # an elliptical opener


def test_elliptical_openers():
    assert elliptical_opener("and your experience with Kubernetes and Terraform in production")
    assert elliptical_opener("and then the same for the frontend side React Vue Angular")
    assert elliptical_opener("okay so what about the mobile app")
    assert elliptical_opener("um as for the budget")
    assert elliptical_opener("and yourself")
    # "your" without a conjunction before it is a statement about the listener; a cut-off scrap opens with nothing
    assert not elliptical_opener("okay so your notes are with the recruiter already")
    assert not elliptical_opener("and then we we can")
    assert not elliptical_opener("so for instance the second team")


# ------------------------------------------------------------------ the tail rule


def test_an_anaphoric_request_for_elaboration_is_a_tail():
    chain = "what did you build at your last company"
    assert tail_reason("can you tell me a bit more about that", chain) == "anaphoric_ask"
    assert tail_reason("could you explain it", chain) == "anaphoric_ask"
    # before: "can you" was a question cue the chain did not hold, so the same piece re-answered
    assert tail_reason("can you tell me a bit", chain) is None
    # a new question word is a new question even with an anaphor
    assert tail_reason("and why is that", chain) is None
    # new content beyond the generic ask words re-answers
    assert tail_reason("can you tell me more about that budget and the hiring plan", chain) is None


def test_a_statement_or_fragment_piece_without_a_cue_keeps_the_card():
    remark = "okay great so the paperwork is basically all sorted then"
    assert tail_reason(remark, CHAIN, "statement") == "statement_no_cue"
    assert tail_reason(remark, CHAIN, "fragment") == "statement_no_cue"
    assert adds_content(remark, CHAIN), "without the piece's own kind it re-answers (five new content words)"
    assert tail_reason(remark, CHAIN, "question") is None
    # English only: an Italian yes/no question has no cue word the rule could see
    assert tail_reason("okay great so the paperwork is basically all sorted then", CHAIN, "statement", "it") is None
    # under four new content words any statement piece is a tail, remark or not
    assert tail_reason("the reporting one mostly", CHAIN, "statement") == "statement_no_cue"


def test_the_stutter_no_longer_makes_a_remark_a_question():
    piece = "okay fine because I should I should check the schedule again tomorrow"
    assert tail_reason(piece, CHAIN, "fragment") == "statement_no_cue"


FIRST_ASK = "which languages do you use day to day"


@pytest.mark.parametrize("piece", ["and your experience with Kubernetes and Terraform in production",
                                   "and then the same for the frontend side React Vue Angular"])
def test_an_elliptical_follow_up_sent_as_a_fragment_re_answers(piece):
    assert len(content_words(piece) - content_words(FIRST_ASK)) >= 4
    for kind in ("statement", "fragment", "question"):
        assert tail_reason(piece, FIRST_ASK, kind) is None


def test_a_statement_piece_with_four_new_words_and_no_remark_re_answers():
    # no opener, no first person, no acknowledgement: possibly a follow-up, answered as before the statement rule
    assert tail_reason("and Docker Kubernetes and Terraform as well", FIRST_ASK, "fragment") is None
    # the same words read as a remark stay a tail
    assert tail_reason("okay good I know Docker Kubernetes and Terraform as well", FIRST_ASK, "fragment") == "statement_no_cue"
    # a short elliptical follow-up with a new content word re-answers even as a question-kind piece
    assert tail_reason("and your salary", FIRST_ASK, "question") is None
    assert tail_reason("and your", FIRST_ASK, "question") == "no_new_content"


def test_a_permission_request_or_a_long_new_statement_still_replaces_the_card():
    assert tail_reason("then we move the second round to thursday if you don't mind", CHAIN, "fragment") is None
    long_statement = ("and right now the second position opens in january maybe february depending on the budget review "
                      "the finance team holds each quarter before the board meeting")
    assert len(content_words(long_statement) - content_words(CHAIN)) >= 8
    assert tail_reason(long_statement, CHAIN, "statement") is None


# ------------------------------------------------------------------ the tail rule in the engine


def test_engine_keeps_the_card_for_a_stuttered_fragment_and_an_anaphoric_ask(tmp_path, monkeypatch):
    first = "can you tell me what your last job title was"

    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await rturn(b, "r1", first)
        await settle(b)
        await rturn(b, "r2", "okay fine I should I should ask the team tomorrow", kind="fragment", continues="r1")
        await settle(b)
        await rturn(b, "r3", "could you tell me a bit more about that", kind="question", continues="r2")
        await settle(b)
        return b, t, sdir

    b, t, sdir = run(go())
    assert [question_of(c) for c in t.by_route("F")] == [first], "the first card stays: nothing is re-answered"
    tails = [(d["turn"], d["by"], d["why"]) for d in events_of(sdir, "call_dropped") if d["reason"] == "tail"]
    assert tails == [("r2", "r1", "statement_no_cue"), ("r3", "r1", "anaphoric_ask")]


def test_engine_re_answers_a_fragment_that_asks_permission(tmp_path, monkeypatch):
    first = "can you tell me what your last job title was"

    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await rturn(b, "r1", first)
        await settle(b)
        await rturn(b, "r2", "and I share these notes with the hiring manager would that be okay", kind="fragment",
                    continues="r1")
        await settle(b)
        return t, sdir

    t, sdir = run(go())
    assert len(t.by_route("F")) == 2
    assert not [d for d in events_of(sdir, "call_dropped") if d["reason"] == "tail"]


@pytest.mark.parametrize("piece", ["and your experience with Kubernetes and Terraform in production",
                                   "and then the same for the frontend side React Vue Angular"])
def test_engine_re_answers_an_elliptical_follow_up_fragment(piece, tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch)
        await begin(b, sdir)
        await rturn(b, "r1", FIRST_ASK)
        await settle(b)
        await rturn(b, "r2", piece, kind="fragment", continues="r1")
        await settle(b)
        return t, sdir

    t, sdir = run(go())
    assert [question_of(c) for c in t.by_route("F")] == [FIRST_ASK, FIRST_ASK + " " + piece], "a new F answers the joined text"
    assert not [d for d in events_of(sdir, "call_dropped") if d["reason"] == "tail"]


# ------------------------------------------------------------------ continuation pieces and the partial lanes

PIECE = "can you say a bit more about that"
CONT_RULES = [("more about that", {"b001": 0.95, "b005": 0.85})]     # the piece alone hits b001 on the fast lane


@pytest.mark.parametrize("continues", [True, False])
def test_partials_of_a_continuation_piece_are_not_scored(continues, tmp_path, monkeypatch):
    sdir = tmp_path / "s"
    shutil.copytree(ESESSION, sdir)
    (sdir / "events.jsonl").unlink(missing_ok=True)
    monkeypatch.setenv("VERSE_EVENTS", "1")

    async def go():
        fe = FakeEmbedder(CONT_RULES)
        b, t, em = embed_make(fe, late_responder())
        await b.handle({"type": "start", "session_dir": str(sdir), "lang": "en"})
        await b.warmed()
        while b.embed is not None and b.embed.state == "loading":
            await __import__("asyncio").sleep(0.01)
        await b.handle({"type": "turn", "turn_id": "r1", "speaker": "remote", "addressee": "me", "kind": "question",
                        "text": "which part of the routing service did you write yourself", "t_audio_end": 0.0})
        await settle(b)
        words = PIECE.split()
        for n in range(5, len(words) + 1):
            msg = {"type": "partial", "turn_id": "r2", "speaker": "remote", "text": " ".join(words[:n]), "cue": True,
                   "t_audio_end": 0.0}
            if continues:
                msg["continues"] = "r1"
            await b.handle(msg)
            await idle(b)
        hits_before_close = [h for h in embed_hits(em) if h["turn_id"] == "r2"]
        return fe, hits_before_close

    fe, hits = run(go())
    events = [json.loads(x) for x in (sdir / "events.jsonl").read_text().splitlines() if x.strip()]
    if continues:
        assert not hits, "a continuation piece gets no bank opener from its own few words"
        assert not [q for q in fe.queries if q.startswith("can you say")], fe.queries
        assert [(e["turn"], e["of"]) for e in events if e["ev"] == "embed_skip"] == [("r2", "r1")]
    else:
        assert [h["bank_id"] for h in hits] == ["b001"], "the same piece without `continues` hits as before"
        assert not [e for e in events if e["ev"] == "embed_skip"]


# ------------------------------------------------------------------ question heads

HEAD_TURN = "so the team ships every week can you start in March because the office is small and the project is late"
# whole turn and clause are diluted by the talk after the question; the 9-word head is a clean paraphrase of b015
HEAD_RULES = [("ships every week", {"b015": 0.86, "b002": 0.84}), ("project is late", {"b015": 0.87, "b002": 0.84}),
              ("start in march", {"b015": 0.925, "b002": 0.84})]


def test_question_anchors_and_heads():
    assert question_anchors(HEAD_TURN, "en") == [6]
    assert question_heads(HEAD_TURN, "en", 5) == [(6, "can you start in March because the office is")]
    # word 0 is an anchor when it is a cue; a head nearly the length of the turn is a prefix of it and is left out
    assert question_anchors("what would you change about the product if you joined", "en") == [0]
    assert question_heads("what would you change about the product if you joined", "en", 5) == []
    # the cap keeps the last anchors; a head shorter than min_words is left out
    text = "how big is the team and do you ship weekly and which tools do you use for tests and deploys there right now"
    assert question_anchors(text, "en") == [0, 6, 11]       # "which tools do you": the auxiliary's anchor moves back to "which"
    assert [a for a, _ in question_heads(text, "en", 5, cap=None)] == [0, 6, 11]
    assert [a for a, _ in question_heads(text, "en", 5, cap=1)] == [11]
    assert [a for a, _ in question_heads(text, "en", 5, cap=None, min_trail=5)] == [0, 6]
    assert question_heads(HEAD_TURN, "it", 5) == []
    # `first`: anchors before that word (an earlier piece's question) are left out
    joined = "which cloud provider does the team run on and can you start in March because the office is small and it is late"
    assert [a for a, _ in question_heads(joined, "en", 5)] == [0, 9]
    assert [a for a, _ in question_heads(joined, "en", 5, first=8)] == [9]


CLOUD_ASK = "which cloud provider does the team run on"
CLOUD_PIECE = "and can you start in March because the office is small and it is late"


@pytest.mark.parametrize("own_anchor", [True, False])
def test_a_continuation_with_its_own_question_scores_no_head_from_the_earlier_piece(own_anchor, tmp_path, monkeypatch):
    sdir = tmp_path / "s"
    shutil.copytree(ESESSION, sdir)
    (sdir / "events.jsonl").unlink(missing_ok=True)
    monkeypatch.setenv("VERSE_EVENTS", "1")
    piece = CLOUD_PIECE if own_anchor else "and the hosting bills of last year in detail"

    async def go():
        fe = FakeEmbedder([])
        b, t, em = embed_make(fe, late_responder())
        await b.handle({"type": "start", "session_dir": str(sdir), "lang": "en"})
        await b.warmed()
        while b.embed is not None and b.embed.state == "loading":
            await __import__("asyncio").sleep(0.01)
        await b.handle({"type": "turn", "turn_id": "r1", "speaker": "remote", "addressee": "me", "kind": "question",
                        "text": CLOUD_ASK, "t_audio_end": 0.0})
        await idle(b)
        await settle(b)
        n = len(fe.queries)
        await b.handle({"type": "turn", "turn_id": "r2", "speaker": "remote", "addressee": "me", "kind": "question",
                        "text": piece, "continues": "r1", "t_audio_end": 0.0})
        await idle(b)
        await settle(b)
        return fe.queries[n:]

    queries = run(go())
    old_head = " ".join((CLOUD_ASK + " " + piece).split()[:9])
    assert CLOUD_ASK + " " + piece in queries, "the joined text is scored"
    if own_anchor:
        assert old_head not in queries
        assert "can you start in March because the office is" in queries
    else:
        assert old_head in queries, "a question cut in two keeps the head that opens in the earlier piece"


def test_spoken_forms_are_written_as_the_bank_writes_them():
    assert spoken_form("do you write c sharp and dot net") == "do you write C# and .NET"
    assert spoken_form("we use C-Sharp and asp dot net core") == "we use C# and ASP.NET core"
    assert spoken_form("it runs on c plus plus") == "it runs on C++"
    assert spoken_form("the sharp edge of the design") == "the sharp edge of the design"
    assert spoken_form("see example.net") == "see example.net"


def test_gate_failed_names_the_first_gate_that_rejects():
    rule = AcceptRule(0.90, 0.005, 3, support=0.855, isolation=0.045)
    assert gate_failed(rule, 0.89, 0.80, 0.88, 0.09) == "threshold"
    assert gate_failed(rule, 0.92, 0.918, 0.88, 0.09) == "margin"
    assert gate_failed(rule, 0.92, 0.85, 0.85, 0.09) == "support"
    assert gate_failed(rule, 0.92, 0.85, 0.88, 0.03) == "isolation"
    assert gate_failed(rule, 0.92, 0.85, 0.88, 0.09) is None


@pytest.mark.parametrize("heads", [True, False])
def test_final_pass_hits_on_a_head_where_whole_turn_and_clause_miss(heads, tmp_path, monkeypatch):
    sdir = tmp_path / "s"
    shutil.copytree(ESESSION, sdir)
    (sdir / "events.jsonl").unlink(missing_ok=True)
    monkeypatch.setenv("VERSE_EVENTS", "1")

    async def go():
        fe = FakeEmbedder(HEAD_RULES)
        b, t, em = embed_make(fe, late_responder(), embed_heads=heads)
        await b.handle({"type": "start", "session_dir": str(sdir), "lang": "en"})
        await b.warmed()
        while b.embed is not None and b.embed.state == "loading":
            await __import__("asyncio").sleep(0.01)
        await embed_partial(b, "r1", HEAD_TURN)          # partials never score heads
        await idle(b)
        partial_queries = list(fe.queries)
        await b.handle({"type": "turn", "turn_id": "r1", "speaker": "remote", "addressee": "me", "kind": "question",
                        "text": HEAD_TURN, "t_audio_end": 0.0})
        await idle(b)
        await settle(b)
        return em, fe, partial_queries

    em, fe, partial_queries = run(go())
    head = "can you start in March because the office is"
    assert head not in partial_queries
    events = [json.loads(x) for x in (sdir / "events.jsonl").read_text().splitlines() if x.strip()]
    embeds = [e for e in events if e["ev"] == "embed"]
    assert [e["final"] for e in embeds] == [False, True]
    final = embeds[-1]
    lanes = {ln["lane"]: ln for ln in final["lanes"]}
    assert lanes["whole"]["gate"] == "threshold" and lanes["clause"]["gate"] == "threshold"
    assert lanes["clause"]["at"] == 6
    if heads:
        assert [(h["bank_id"]) for h in embed_hits(em)] == ["b015"]
        assert lanes["head"]["at"] == 6 and lanes["head"]["gate"] == "ok" and lanes["head"]["hit"] == "b015"
        assert (final["hit"], final["lane"]) == ("b015", "head")
        for k in ("top", "s1", "second", "s2", "support", "isolation", "words"):
            assert k in lanes["head"]
    else:
        assert not embed_hits(em) and "head" not in lanes and "hit" not in final


# ------------------------------------------------------------------ the statement probe's content-word gate


@pytest.mark.parametrize("text,escalates", [("and then we we can", False),
                                            ("so the new office opens in Berlin next spring", True),
                                            ("and your notice period then", True)])     # 2 content words, elliptical
def test_probe_question_needs_three_content_words(text, escalates, tmp_path, monkeypatch):
    async def go():
        b, t, em, sdir = env(tmp_path, monkeypatch, responder("KIND: question\nSAY: Here is the answer.\n- A point."))
        await begin(b, sdir)
        await rturn(b, "r1", text, kind="statement")
        await settle(b)
        return t, em, sdir

    t, em, sdir = run(go())
    (probe,) = events_of(sdir, "probe")
    if escalates:
        assert probe["verdict"] == "question" and not probe.get("demoted")
        assert em.of("delta", turn_id="r1") and len(t.by_route("D")) == 1
    else:
        assert probe["verdict"] == "statement" and probe["demoted"] is True and probe["content_words"] < 3
        assert not em.of("delta", turn_id="r1"), "nothing of the demoted probe reaches the screen"
        assert not t.by_route("D")


# ------------------------------------------------------------------ S coverage at the endpoint


LONG_Q = "so how long have you been using Kotlin at your current job"


def test_s_covers_rule():
    assert not s_covers("so do you still", "so do you still use Kotlin daily", 0.2)
    # one content word missing from a short question: within the edit share, but not covered
    assert not s_covers("do you still use", "do you still use Kotlin", 0.2)                      # 1 edit of 5 words
    assert not s_covers("so do you still use Kotlin", "so do you still use Kotlin daily", 0.2)   # 1 edit of 7 words
    assert s_covers("how long have you used Kotlin", "how long have you used Kotlin um", 0.2)   # every content word held
    assert s_covers("anything", "anything", 0.2)
    # 8+ words: one respelled word within the share is covered; two differing content words are not
    assert s_covers(LONG_Q.replace("Kotlin", "Cotlin"), LONG_Q, 0.2)
    assert not s_covers(LONG_Q.replace("Kotlin", "Cotlin").replace("job", "jab"), LONG_Q, 0.2)
    assert not s_covers("so how long have you been using", LONG_Q, 0.2)                          # 5 edits of 12
    assert s_covers("do you still use", "do you still use Kotlin", 1.0)                          # share 1: the rule is off


@pytest.mark.parametrize("partial_text,final_text,kept", [
    ("so do you still", "so do you still use Kotlin daily", False),
    ("so do you still use Kotlin", "so do you still use Kotlin daily", False),
    (LONG_Q.replace("Kotlin", "Cotlin"), LONG_Q, True)])
def test_s_card_is_kept_only_when_its_input_covers_the_question(partial_text, final_text, kept):

    async def go():
        b, t, em = make()
        await start(b)
        await partial(b, "q1", partial_text)
        await __import__("asyncio").sleep(0.05)
        await turn(b, "q1", final_text, kind="question")
        await settle(b)
        return b, t, em

    b, t, em = run(go())
    assert len(t.by_route("S")) == 1
    assert question_of(t.by_route("S")[0]) == partial_text
    if kept:
        assert em.of("select", turn_id="q1") and not t.by_route("F")
    else:
        assert not em.of("select", turn_id="q1")
        assert [question_of(c) for c in t.by_route("F")] == [final_text], "F answers the whole question"


# ------------------------------------------------------------------ the recorded decisions re-decide the call


def test_recorded_embed_lines_re_decide_the_call(tmp_path, monkeypatch):
    """eval/rescore_bank.py --events re-decides a call from its events.jsonl `embed` lines with the engine's step and gates:
    on the head test's recording it finds the same hit, from the same lane."""
    import sys
    from pathlib import Path
    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "eval"))
    try:
        import rescore_bank
    finally:
        sys.path.pop(0)
    from verse_brain.runtime.settings import Config

    sdir = tmp_path / "s"
    shutil.copytree(ESESSION, sdir)
    (sdir / "events.jsonl").unlink(missing_ok=True)
    monkeypatch.setenv("VERSE_EVENTS", "1")

    async def go():
        fe = FakeEmbedder(HEAD_RULES)
        b, t, em = embed_make(fe, late_responder())
        await b.handle({"type": "start", "session_dir": str(sdir), "lang": "en"})
        await b.warmed()
        while b.embed is not None and b.embed.state == "loading":
            await __import__("asyncio").sleep(0.01)
        await b.handle({"type": "turn", "turn_id": "r1", "speaker": "remote", "addressee": "me", "kind": "question",
                        "text": HEAD_TURN, "t_audio_end": 0.0})
        await idle(b)
        await settle(b)

    run(go())
    rows = [json.loads(x) for x in (sdir / "events.jsonl").read_text().splitlines() if x.strip()]
    (res,) = rescore_bank.events_redecide(rows, Config().embed_rule("en"))
    assert res["recorded"] == ("b015", "head")
    assert res["redecided"][:2] == ("b015", "head") and res["redecided"][3] is True
    # under a stricter rule the same recording shows nothing
    strict = Config(embed_threshold=0.95).embed_rule("en")
    assert rescore_bank.events_redecide(rows, strict)[0]["redecided"] is None
