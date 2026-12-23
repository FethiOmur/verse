"""Model access for the prep stage: one streamed request per role (models.py), plus free token counting.

Client setup follows bench/api/bench_api.py (SDK 1.x runs on httpx2). Prep is not latency-bound, so the SDK's
default retries stay on (except on a proxy that has a fallback: apiroute.py). The API keys are passed to the SDK clients and
nowhere else.
"""

from __future__ import annotations

import sys
from dataclasses import dataclass, field
from typing import Protocol

from ..models import HAIKU, PRICES, spend_usd  # noqa: F401 - other modules import them from here
from ..models import ROLES, model_of, models_in_use, request_params

MAX_OUTPUT_TOKENS = ROLES["prep"].max_tokens


class PrepError(RuntimeError):
    pass


@dataclass
class Usage:
    input: int = 0
    output: int = 0
    cache_read: int = 0
    cache_write: int = 0

    def as_dict(self) -> dict:
        return {"input": self.input, "output": self.output, "cache_read": self.cache_read, "cache_write": self.cache_write}


@dataclass
class ModelOutput:
    text: str
    usage: Usage = field(default_factory=Usage)
    stop_reason: str | None = "end_turn"
    model: str | None = None      # the model that wrote it, when it is not the client's own (`PrepModel.model`)


class PrepModel(Protocol):
    model: str

    async def generate(self, system: str, user: str, max_tokens: int) -> ModelOutput:
        """A model may also accept `effort: str` ("low" | "medium" | "high"); the prep pipeline passes it only to models
        whose `generate` has that parameter (pipeline._generate)."""
        ...

    async def count_tokens(self, text: str) -> int:
        """Tokens of `text` as a user message (the pack cap)."""
        ...

    async def count_request_tokens(self, system: str, user: str) -> int: ...


class AnthropicPrepModel:
    """`api_key` is the Anthropic key or an `apiroute.Credentials`; a bare key follows the configured route
    (apiroute.credentials_for). With a base URL each request is tried on the proxy (SDK retries off, short connect timeout) and,
    when the proxy fails, made again from scratch on the direct API with the Anthropic key: prep keeps the whole answer before using it, so a stream that broke
    half way is simply restarted. Subclasses run their own requests through `_routed(fn)`. `role` names the row of models.py whose
    model and settings the requests use."""

    def __init__(self, api_key, role: str = "prep", progress: bool = False) -> None:
        import anthropic
        import httpx2

        from ..apiroute import DIRECT, PROXY, PROXY_CONNECT_TIMEOUT_S, credentials_for

        creds = credentials_for(api_key)
        self._router = creds.router()
        self._clients: dict[str, object] = {}
        for target, (key, url) in creds.targets().items():
            http = anthropic.DefaultAsyncHttpxClient(
                http2=True,
                limits=httpx2.Limits(max_connections=10, max_keepalive_connections=10, keepalive_expiry=300),
            )
            proxy = target == PROXY and creds.has_fallback   # a dead proxy must fail over, not burn the SDK's retries
            self._clients[target] = anthropic.AsyncAnthropic(
                api_key=key, base_url=url, http_client=http, max_retries=0 if proxy else 2,
                timeout=anthropic.Timeout(600.0, connect=PROXY_CONNECT_TIMEOUT_S if proxy else 10.0))
        self._client = self._clients.get(DIRECT) or self._clients[PROXY]   # the primary route's client
        del creds
        self.role = role
        self.model = model_of(role)
        self._progress = progress

    async def _routed(self, fn):
        """`await fn(client)` on the route the router picks; a proxy failure is retried from scratch on the fallback. With a
        fallback the proxy's client carries a first-byte deadline (`_FirstByteClient`), so a stalled proxy costs that deadline
        instead of the 600 s read timeout."""
        from ..apiroute import PROXY, call_routed

        primary = self._router.primary
        deadline = self._router.first_byte_s if self._router.has_fallback else None

        def client_for(t: str):
            c = self._client if t == primary else self._clients[t]
            return _FirstByteClient(c, deadline, self._router.sleep) if t == PROXY and deadline is not None else c

        return await call_routed(self._router, lambda t: fn(client_for(t)))

    async def generate(self, system: str, user: str, max_tokens: int, effort: str | None = None,
                       role: str | None = None) -> ModelOutput:
        """`effort` and `role` replace the client's own for this request. Thinking counts toward max_tokens and has no budget of its
        own: a lower effort is what keeps it from eating the answer."""
        params = request_params(role or self.role, max_tokens=max_tokens, effort=effort)
        return await self._routed(lambda c: self._generate_on(c, params, system, user))

    async def _generate_on(self, client, params: dict, system: str, user: str) -> ModelOutput:
        parts: list[str] = []
        shown = 0
        async with client.messages.stream(
            **params,
            system=system,
            messages=[{"role": "user", "content": user}],
        ) as stream:
            async for chunk in stream.text_stream:
                parts.append(chunk)
                if self._progress:
                    n = sum(map(len, parts))
                    if n - shown >= 4000:
                        shown = n
                        print(f"  ... {n} chars", file=sys.stderr, flush=True)
            final = await stream.get_final_message()
        u = final.usage
        usage = Usage(
            input=u.input_tokens or 0,
            output=u.output_tokens or 0,
            cache_read=getattr(u, "cache_read_input_tokens", 0) or 0,
            cache_write=getattr(u, "cache_creation_input_tokens", 0) or 0,
        )
        if final.stop_reason == "refusal":
            raise PrepError("the model refused the prep request (stop_reason=refusal)")
        return ModelOutput("".join(parts), usage, final.stop_reason, params["model"])

    async def count_tokens(self, text: str) -> int:
        # The pack is read by the models of the live call: size it for the larger count.
        counts = []
        for m in models_in_use():
            r = await self._routed(lambda c, m=m: c.messages.count_tokens(model=m, messages=[{"role": "user", "content": text}]))
            counts.append(r.input_tokens)
        return max(counts)

    async def count_request_tokens(self, system: str, user: str) -> int:
        r = await self._routed(lambda c: c.messages.count_tokens(
            model=self.model, system=system, messages=[{"role": "user", "content": user}]))
        return r.input_tokens

    async def aclose(self) -> None:
        for c in {id(c): c for c in (self._client, *self._clients.values())}.values():
            await c.close()


class _FirstByteClient:
    """A prep model's proxy client with a first-byte deadline (apiroute.PREP_FIRST_BYTE_S): `messages.stream(...)` must deliver
    its response headers, and `messages.count_tokens(...)` its answer, within `seconds`, else transport.StreamStalled, which
    `call_routed` turns into a restart on the fallback (reason `stalled`). Only the start is bounded: a long thinking phase
    after the headers is normal and is left to the read timeout. Everything else passes through to the SDK client."""

    def __init__(self, client, seconds: float, sleep) -> None:
        self._client = client
        self.messages = _FirstByteMessages(client.messages, seconds, sleep)

    def __getattr__(self, name: str):
        return getattr(self._client, name)


class _FirstByteMessages:
    def __init__(self, messages, seconds: float, sleep) -> None:
        self._messages, self._seconds, self._sleep = messages, seconds, sleep

    def stream(self, **kw):
        return _FirstByteStream(self._messages.stream(**kw), self._seconds, self._sleep)

    async def count_tokens(self, **kw):
        from ..apiroute import within

        return await within(self._messages.count_tokens(**kw), self._seconds, self._sleep)

    def __getattr__(self, name: str):
        return getattr(self._messages, name)


class _FirstByteStream:
    """`async with` around an SDK stream manager whose entry (the request up to the response headers) is bounded."""

    def __init__(self, manager, seconds: float, sleep) -> None:
        self._manager, self._seconds, self._sleep = manager, seconds, sleep

    async def __aenter__(self):
        from ..apiroute import within

        async def close_unused(_stream) -> None:      # headers arrived just as the deadline cancelled the entry
            await self._manager.__aexit__(None, None, None)

        return await within(self._manager.__aenter__(), self._seconds, self._sleep, "response headers", discard=close_unused)

    async def __aexit__(self, *exc):
        return await self._manager.__aexit__(*exc)
