"""The model table (models.py): every role asks only for what its model accepts, the live call keeps its settings, a job moves to another
model by one row, and no other file names a model."""

from __future__ import annotations

import asyncio
import re
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace

import pytest
from test_runtime_helpers import final_calls, make, run, session_copy, settle, start, turn

from verse_brain import models as M
from verse_brain import role_check
from verse_brain.runtime.fake import default_responder
from verse_brain.runtime.settings import ASK_ROLES, ask_params, route_params, tuple_of, warm_route

BRAIN = Path(M.__file__).resolve().parent
NEW = (M.SONNET_5_6, M.OPUS_5_6)


# ---------------------------------------------------------------- the table
@pytest.mark.parametrize("role", list(M.ROLES))
def test_every_role_sends_what_its_model_accepts(role):
    p = M.request_params(role)
    m = M.MODELS[p["model"]]
    assert p["model"] in M.PRICES and 0 < p["max_tokens"] <= m.max_output
    assert p["output_config"]["effort"] in M.EFFORTS
    assert set(p) <= {"model", "max_tokens", "thinking", "output_config", "betas", "fallbacks"}, "no tool_choice, no sampling"
    if "thinking" in p:
        assert p["thinking"]["type"] in m.thinking
    assert ("fallbacks" in p) == ("betas" in p) and (m.server_fallback or "fallbacks" not in p)
    if p["model"] in NEW:
        assert "thinking" not in p


@pytest.mark.parametrize("row", [M.Role(M.OPUS_5_6, 600, "low", "disabled"), M.Role(M.SONNET_5_6, 600, "low", "between_tools"),
                                 M.Role(M.SONNET_5_5, 600, "low", "disabled"), M.Role(M.SONNET_5_5, 600, "max", "between_tools"),
                                 M.Role(M.HAIKU, 600, "xhigh", "disabled"), M.Role(M.HAIKU, 600, "low", fallback=True),
                                 M.Role(M.OPUS_5_6, 200_000), M.Role(M.OPUS_5_6, 600, "huge"), M.Role("not-a-model", 600)])
def test_a_row_the_api_would_reject_raises(monkeypatch, row):
    monkeypatch.setitem(M.ROLES, "ask", row)
    with pytest.raises(ValueError, match="role ask"):
        M.request_params("ask")


def test_who_does_what():
    got = {r: (M.model_of(r), M.request_params(r)["output_config"]["effort"]) for r in M.ROLES}
    assert got["prep"] == got["persona"] == got["ask_opus"] == (M.OPUS_5_6, "medium")
    assert got["ask"] == got["research"] == (M.SONNET_5_6, "medium") and got["extract"] == (M.SONNET_5_6, "low")
    assert got["rolling"] == got["answer_fast"] == (M.HAIKU, "low")
    assert got["answer"] == got["final"] == got["judge"] == (M.SONNET_5_5, "medium")
    assert M.models_in_use() == (M.HAIKU, M.SONNET_5_5)
    assert ask_params("sonnet")["max_tokens"] == 6_000 and set(ASK_ROLES) == {"haiku", "sonnet", "opus"}


def test_a_role_that_rides_differs_only_in_its_cap():
    for name, row in M.ROLES.items():
        if row.rides:
            assert tuple_of(M.request_params(name)) == tuple_of(M.request_params(row.rides)), name
            assert replace(row, max_tokens=0, rides=None) == M.Role(), f"{name}: only max_tokens is its own"


def test_callers_get_their_own_copy():
    M.request_params("answer")["output_config"]["effort"] = "max"
    route_params("D")["betas"].clear()
    assert route_params("D")["output_config"] == {"effort": "medium"} and route_params("D")["betas"] == [M.FALLBACK_BETA]


def test_no_model_id_outside_the_table():
    ident = re.compile(r"claude-(?:[a-z]+-)?\d|claude-(?:opus|sonnet|haiku|fable|mythos)")
    hits = [f"{p.relative_to(BRAIN)}: {ln.strip()}" for p in BRAIN.rglob("*.py") if p.name != "models.py"
            for ln in p.read_text(encoding="utf-8").splitlines() if ident.search(ln)]
    assert hits == []


# ---------------------------------------------------------------- moving a role
def test_the_override_moves_a_role_and_all_that_ride_it(monkeypatch):
    monkeypatch.setenv("VERSE_ROLE_ANSWER", M.OPUS_5_6)
    assert {M.model_of(r) for r in ("answer", "judge", "final", "grade")} == {M.OPUS_5_6}
    assert "thinking" not in M.request_params("answer"), "Opus 5.6 rejects between_tools"
    assert M.models_in_use() == (M.HAIKU, M.OPUS_5_6) and warm_route(M.OPUS_5_6) == "D"
    monkeypatch.setenv("VERSE_ROLE_ANSWER", M.HAIKU)
    assert M.models_in_use() == (M.HAIKU,) and "fallbacks" not in M.request_params("answer")
    monkeypatch.setenv("VERSE_ROLE_ANSWER", "claude-typo")
    with pytest.raises(ValueError, match="VERSE_ROLE_ANSWER"):
        M.model_of("answer")


def test_a_call_with_the_answer_role_on_opus_runs_to_its_summary(monkeypatch, tmp_path):
    monkeypatch.setenv("VERSE_ROLE_ANSWER", M.OPUS_5_6)
    d = session_copy(tmp_path)

    async def go():
        b, t, em = make()
        await start(b, d)
        await turn(b, "r1", "How did you build the invoice pipeline?")
        await settle(b)
        await b._warm(M.OPUS_5_6, "keepalive")
        await b.handle({"type": "control", "action": "stop"})
        return b, t, em

    b, t, em = run(go())
    assert em.of("status", state="ready") and b.stopped.is_set()
    warm = [c["request"] for c in t.creates]
    assert [r["model"] for r in warm] == [M.HAIKU, M.OPUS_5_6, M.OPUS_5_6]
    assert {m for m, _ in t.pings} == {M.HAIKU, M.OPUS_5_6}
    deep = [c for c in t.calls if c.route == "D"]
    final = final_calls(t)
    assert deep and len(final) == 1 and {c.model for c in deep} == {M.OPUS_5_6}
    assert len({repr(tuple_of(r)) for r in [warm[1], warm[2], *(c.request for c in deep)]}) == 1, "one tuple, one prompt cache"
    assert all(c.model != M.SONNET_5_5 for c in t.calls)
    assert M.OPUS_5_6 in (d / "summary.md").read_text(encoding="utf-8")
    done = [e for e in em.of("metric") if e.get("stage") == "done" and e.get("tier") == "D"]
    usage = SimpleNamespace(input=50, output=30, cache_read=4000, cache_write=0)
    assert done[0]["cost_usd"] == M.rounded(M.spend_usd(M.OPUS_5_6, usage)) > 0


def test_the_live_call_is_priced_by_the_model_that_answered(monkeypatch):
    """A server-side fallback answers with another model; one the table does not know costs None in the log and nothing in the total."""
    from verse_brain.runtime import fake

    served = {"D": "claude-sonnet-5"}
    plain = fake.FakeStream.__aiter__

    async def named(self):
        async for ev in plain(self):
            if ev.kind == "start":
                ev.model = served.get(self.info.route)
            yield ev

    monkeypatch.setattr(fake.FakeStream, "__aiter__", named)

    async def go():
        b, _, em = make(default_responder)
        await start(b)
        before = b.spend
        await turn(b, "r1", "How did you build the invoice pipeline?")
        await settle(b)
        costs = {e["tier"]: e["cost_usd"] for e in em.of("metric") if e.get("stage") == "done"}
        return costs, b.spend - before

    costs, _ = run(go())
    assert costs["D"] == M.rounded((50 * 2 + 30 * 10 + 4000 * 0.20) / 1e6), "not the 0.10 cache read of the asked model"
    served["D"] = "claude-not-in-the-table"
    costs, total = run(go())
    assert costs["D"] is None and total == pytest.approx(sum(c for c in costs.values() if c), abs=1e-6)


def test_the_sdk_events_name_the_model_that_answers():
    from verse_brain.runtime.transport import served_model

    assert served_model(SimpleNamespace(type="message_start", message=SimpleNamespace(model="a"))) == "a"
    switch = SimpleNamespace(type="fallback", to={"model": "b"})
    assert served_model(SimpleNamespace(type="content_block_start", content_block=switch)) == "b"
    assert served_model(SimpleNamespace(type="content_block_start", content_block=SimpleNamespace(type="text"))) is None


# ---------------------------------------------------------------- the prep client
class RecordingClient:
    """Stands in for the SDK client: records each request and answers "ok"."""

    def __init__(self, turns=None):
        self.requests, self.counted = [], []
        self.messages = self
        self.beta = SimpleNamespace(messages=self)
        self.turns = turns or []

    def stream(self, **kw):
        self.requests.append(kw)
        content, stop = self.turns[len(self.requests) - 1] if self.turns else ([{"type": "text", "text": "ok"}], "end_turn")
        usage = SimpleNamespace(input_tokens=700, output_tokens=5, cache_read_input_tokens=0, cache_creation_input_tokens=0)
        return RecordingStream(SimpleNamespace(usage=usage, stop_reason=stop, content=content, model=kw["model"]))

    async def count_tokens(self, **kw):
        self.counted.append(kw["model"])
        return SimpleNamespace(input_tokens=1)


class RecordingStream:
    def __init__(self, final):
        self.final = final
        self.text_stream = self._text()

    async def __aenter__(self):
        return self

    async def __aexit__(self, *a):
        return False

    async def _text(self):
        yield "ok"

    async def __aiter__(self):
        yield SimpleNamespace(type="message_start", message=self.final)
        yield SimpleNamespace(type="content_block_delta", delta=SimpleNamespace(type="text_delta", text="ok"))

    async def get_final_message(self):
        return self.final


def conversation_model(client):
    from verse_brain.prep.conversation_model import AnthropicConversationModel

    m = AnthropicConversationModel("sk-ant-test-not-a-real-key")
    m._client = client
    return m


def test_prep_extract_and_research_each_send_their_own_role():
    c = RecordingClient()
    m = conversation_model(c)

    async def go():
        return (await m.generate("s", "u", 9_000, effort="low"), await m.extract("s", "u", 8_000),
                await m.research("s", "u", 2, 1, 16_000), await m.count_tokens("pack"))

    wrote, read, found, _ = asyncio.run(go())
    settings = [{k: v for k, v in r.items() if k not in ("system", "messages", "tools")} for r in c.requests]
    assert settings == [M.request_params("prep", max_tokens=9_000, effort="low"), M.request_params("extract"),
                        M.request_params("research")]
    assert (wrote.model, read.model, found.model) == (M.OPUS_5_6, M.SONNET_5_6, M.SONNET_5_6) and m.model == M.OPUS_5_6
    assert c.counted == [M.HAIKU, M.SONNET_5_5], "the pack is sized for the models that read it in the call"


def test_a_paused_research_turn_goes_back_without_its_thinking():
    """The second request offers fewer searches. A thinking block is bound to the tools it was written with, so sending it back would be
    a 400 on the 5.6 models."""
    search = {"type": "server_tool_use", "name": "web_search", "input": {"query": "invented company"}}
    c = RecordingClient([([{"type": "thinking", "thinking": "", "signature": "x"}, search], "pause_turn"),
                         ([{"type": "text", "text": "done"}], "end_turn")])
    asyncio.run(conversation_model(c).research("s", "u", 3, 0, 1_000))
    first, second = c.requests
    assert first["tools"] != second["tools"]
    assert second["messages"][-1] == {"role": "assistant", "content": [search]}


# ---------------------------------------------------------------- the check by hand
def test_role_check_reports_each_role_and_survives_a_failure(capsys):
    async def go(client):
        return [await role_check.check_role(client, r) for r in M.ROLES]

    c = RecordingClient()
    res = asyncio.run(go(c))
    assert all(r.ok and r.status == 200 and r.first_text_s is not None and r.cost_usd > 0 for r in res)
    assert [r["model"] for r in c.requests] == [M.model_of(r) for r in M.ROLES]
    assert [bool(r.get("tools")) for r in c.requests] == [r == "research" for r in M.ROLES]

    class Down(RecordingClient):
        def stream(self, **kw):
            raise ConnectionError("refused")

    bad = asyncio.run(role_check.check_role(Down(), "ask"))
    assert not bad.ok and bad.status is None and bad.line().startswith("FAIL ask")
    assert role_check.main([]) == 0                       # without --live: only the table
    out = capsys.readouterr().out
    assert all(re.search(rf"^{r} ", out, re.M) for r in M.ROLES)
