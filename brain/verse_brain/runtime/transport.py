"""Model transport: the only module that talks to the Anthropic SDK.

Two warm lanes per model (lane 0 = primary, lane 1 = hedge), each its own `DefaultAsyncHttpxClient(http2=True,
keepalive_expiry=300)` and therefore its own HTTP/2 connection: a hedged duplicate must not ride the connection
that stalled. SDK retries are off on every client (`max_retries=0`); the runtime does D's single retry itself so it
can honour `retry-after` and drop a stale answer.

Normalized stream events: ("start", usage) | ("text", str) | ("stop", stop_reason, usage). SDK errors are mapped
to the exception classes below; no message text that could contain request data is forwarded.
"""

from __future__ import annotations

import re
import time
from dataclasses import dataclass, field
from typing import AsyncIterator, Protocol

from ..apiroute import AUTH, CONTENT, DIRECT, FALLBACK
from ..models import live_models, model_of


class TransportError(Exception):
    kind = "error"

    def __init__(self, message: str = "", *, retry_after: float | None = None, status: int | None = None):
        super().__init__(message)
        self.retry_after = retry_after
        self.status = status


class RateLimited(TransportError):
    kind = "rate_limited"


class Overloaded(TransportError):
    kind = "overloaded"


class Offline(TransportError):
    kind = "offline"


class StreamBroken(Offline):
    """A proxy stream that ended before the message was complete (apiroute.RoutedStream). To a caller it is a lost connection."""


class StreamStalled(StreamBroken):
    """A proxy that went quiet: no event for the idle limit mid-stream, or no response within prep's first-byte deadline
    (apiroute.py). The failover reason is `stalled`."""


class CreditExhausted(TransportError):
    kind = "credit_exhausted"


class AuthFailed(TransportError):
    kind = "auth"


class BadRequest(TransportError):
    kind = "bad_request"


@dataclass
class Ev:
    kind: str                     # start | text | stop (and apiroute.CONTENT, a marker only routed streams yield, never a caller)
    text: str = ""
    stop_reason: str | None = None
    usage: dict = field(default_factory=dict)
    model: str | None = None      # on `start` and `stop`: the model that answered (a server-side fallback is another one)


class CallStream(Protocol):
    headers: dict
    new_connection: bool | None

    def __aiter__(self) -> AsyncIterator[Ev]: ...

    async def aclose(self) -> None: ...


class Transport(Protocol):
    async def open_stream(self, route: str, request: dict, lane: int) -> CallStream: ...

    async def create(self, route: str, request: dict, lane: int) -> tuple[dict, dict, str | None]:
        """Non-streaming call (pre-warm / keep-alive with max_tokens 0). Returns (usage, headers, stop_reason); `headers["api_route"]` is
        the route that answered."""
        ...

    async def ping(self, model: str, lane: int) -> dict: ...

    async def aclose(self) -> None: ...


KEEP_HEADERS = ("anthropic-ratelimit-", "retry-after", "request-id")


def pick_headers(h) -> dict:
    out = {}
    for k, v in h.items():
        kl = k.lower()
        if kl.startswith(KEEP_HEADERS) and "key" not in kl and "auth" not in kl:
            out[kl] = v
    return out


def _int_usage(obj) -> dict:
    if obj is None:
        return {}
    d = obj.model_dump() if hasattr(obj, "model_dump") else dict(obj)
    return {k: v for k, v in d.items() if isinstance(v, int)}


def _retry_after(headers) -> float | None:
    try:
        v = headers.get("retry-after")
        return float(v) if v is not None else None
    except (TypeError, ValueError):
        return None


_TOKENISH = re.compile(r"(?i)\bbearer\s+\S+|\bsk-[A-Za-z0-9_\-]{8,}")


def _safe_message(msg: str) -> str:
    """An API (or proxy) error message cut for the log: every key read in this process and anything shaped like a key or a
    bearer token is removed (a proxy's error text is not the API's and may echo credentials)."""
    from ..prep.keychain import redact

    return _TOKENISH.sub("[redacted-key]", redact(msg[:400]))[:200]


SIGNED_OUT = "auth_unavailable"      # a proxy without a sign-in answers 503 with this: not a busy service, one that will never answer


def map_sdk_error(e: BaseException) -> TransportError:
    import anthropic
    import httpx2

    if isinstance(e, anthropic.RateLimitError):
        return RateLimited("429 rate_limit", retry_after=_retry_after(e.response.headers), status=429)
    if isinstance(e, (anthropic.AuthenticationError, anthropic.PermissionDeniedError)):
        return AuthFailed(f"{e.status_code} {getattr(e, 'type', '')}", status=e.status_code)
    if isinstance(e, anthropic.APIStatusError):
        etype = getattr(e, "type", None) or ""
        msg = (getattr(e, "message", "") or "").lower()
        if SIGNED_OUT in msg or SIGNED_OUT in str(getattr(e, "body", "") or "").lower():
            return AuthFailed(f"{e.status_code} {SIGNED_OUT}", status=e.status_code)
        if e.status_code == 402 or etype == "billing_error" or "credit balance" in msg:
            return CreditExhausted(f"{e.status_code} {etype}", status=e.status_code)
        if e.status_code >= 500 or etype == "overloaded_error":
            return Overloaded(f"{e.status_code} {etype}", status=e.status_code)
        # 400s: the message is the API's validation text (no key material); keep it short for the log.
        return BadRequest(f"{e.status_code} {etype}: {_safe_message(getattr(e, 'message', '') or '')}", status=e.status_code)
    if isinstance(e, (anthropic.APIConnectionError, anthropic.APITimeoutError)):
        return Offline(type(e).__name__)
    # Errors raised while iterating the SSE stream are not wrapped by the SDK: they arrive as raw httpx2 exceptions.
    # (httpx2.TimeoutException is a TransportError too; both named for clarity.)
    if isinstance(e, (httpx2.TransportError, httpx2.TimeoutException)):
        return Offline(type(e).__name__)
    return TransportError(type(e).__name__)


THINKING_BLOCKS = ("thinking", "redacted_thinking")


def served_model(ev) -> str | None:
    """The model a parsed SDK event names as the writer: `message_start`, or the `fallback` block that marks a switch in mid-answer."""
    et = getattr(ev, "type", None)
    if et == "message_start":
        return getattr(ev.message, "model", None)
    block = getattr(ev, "content_block", None) if et == "content_block_start" else None
    if getattr(block, "type", None) == "fallback":
        to = getattr(block, "to", None)
        return to.get("model") if isinstance(to, dict) else getattr(to, "model", None)
    return None


class StreamTap:
    """What apiroute.RoutedStream's idle limit reads from one SDK stream: `activity` counts every event the server sent (the
    SDK drops `ping` events before its iterator yields them, so `attach` taps its raw event iterator, best effort, to count
    those too) and `quiet_ok` is True inside a thinking block, where long silent gaps are normal. `saw` also tells the stream
    when an event is its first content (the route race's milestone: apiroute.CONTENT)."""

    def __init__(self) -> None:
        self.activity = 0
        self.quiet_ok = False
        self.content_seen = False

    def attach(self, sdk_stream) -> None:
        """Count the raw server-sent events of an SDK `AsyncStream` that has not been iterated yet (pings included)."""
        orig = getattr(sdk_stream, "_iter_events", None)
        if orig is None:
            return
        tap = self

        async def tapped():
            it = orig()
            try:
                async for sse in it:
                    tap.activity += 1
                    yield sse
            finally:
                close = getattr(it, "aclose", None)
                if close is not None:
                    await close()

        try:
            sdk_stream._iter_events = tapped
        except Exception:  # noqa: BLE001 - an SDK without that hook: only the parsed events count
            pass

    def saw(self, ev) -> bool:
        """A parsed SDK event. True when it is the stream's first content event (a content_block_start or content_block_delta of
        any kind, thinking included)."""
        self.activity += 1
        et = getattr(ev, "type", None)
        if et == "content_block_start":
            self.quiet_ok = getattr(getattr(ev, "content_block", None), "type", None) in THINKING_BLOCKS
        elif et == "content_block_stop":
            self.quiet_ok = False
        if et in ("content_block_start", "content_block_delta") and not self.content_seen:
            self.content_seen = True
            return True
        return False


class _SdkStream:
    """One SDK stream as normalized events. `marks`: also yield the apiroute.CONTENT marker at the first content event (only for
    streams that apiroute.RoutedStream reads; it drops the marker)."""

    def __init__(self, raw, sdk_stream, new_connection: bool | None, tap: bool = False, marks: bool = False):
        self.headers = pick_headers(raw.headers)
        self.request_id = raw.headers.get("request-id")
        self.new_connection = new_connection
        self._stream = sdk_stream
        self._closed = False
        self._marks = marks
        self._tap = StreamTap()
        if tap:
            self._tap.attach(sdk_stream)

    @property
    def activity(self) -> int:
        return self._tap.activity

    @property
    def quiet_ok(self) -> bool:
        return self._tap.quiet_ok

    async def __aiter__(self):
        usage: dict = {}
        stop_reason = None
        model = None
        try:
            async for ev in self._stream:
                if self._tap.saw(ev) and self._marks:
                    yield Ev(CONTENT)
                et = ev.type
                model = served_model(ev) or model
                if et == "message_start":
                    usage = _int_usage(ev.message.usage)
                    yield Ev("start", usage=dict(usage), model=model)
                elif et == "content_block_delta":
                    d = ev.delta
                    if getattr(d, "type", None) == "text_delta":
                        yield Ev("text", text=d.text)
                elif et == "message_delta":
                    usage.update(_int_usage(ev.usage))
                    stop_reason = getattr(ev.delta, "stop_reason", None)
        except Exception as e:  # noqa: BLE001
            if self._closed:
                return
            raise map_sdk_error(e) from None
        yield Ev("stop", stop_reason=stop_reason, usage=usage, model=model)

    async def aclose(self) -> None:
        if not self._closed:
            self._closed = True
            try:
                await self._stream.close()
            except Exception:  # noqa: BLE001
                pass


class AnthropicTransport:
    """Real transport. The API keys are handed to the SDK clients and kept nowhere else.

    `api_key` is a key or an `apiroute.Credentials`; a bare key follows the configured route (apiroute.credentials_for). With a
    base URL there is one set of lanes per route (proxy, fallback) and `apiroute.Router` picks the route per request; with a
    fallback the proxy's clients connect with a short timeout so a refused or dead local port fails over at once, and a proxy
    that accepts the connection and then stalls is caught by the stall guards (apiroute.py: a stream races the fallback after
    `HEDGE_S` without its first content, a started stream stalls after `IDLE_S` without an event; pre-warm, keep-alive and ping race
    after `CALL_HEDGE_S`). Without one this is the single direct set.

    Lane hedge and route race (engine.Brain.hedged_stream): while a stream's open is racing the proxy against the fallback
    (`route_racing`), the engine does not start its lane-1 duplicate, which would go to the same proxy; the race already sends
    the duplicate to a different host over a different connection."""

    def __init__(self, api_key, lanes: int = 2) -> None:
        import anthropic
        import httpx2

        from ..apiroute import PROXY, PROXY_CONNECT_TIMEOUT_S, credentials_for

        creds = credentials_for(api_key)
        self.router = creds.router()
        self._live_direct = False             # `set_direct`
        self._racing: dict[int, set] = {}      # id(request) -> its RoutedStreams whose open is under way
        self._anthropic = anthropic
        self._http: dict[tuple[str, str, int], object] = {}
        self._clients: dict[tuple[str, str, int], object] = {}
        for target, (key, url) in creds.targets().items():
            connect = PROXY_CONNECT_TIMEOUT_S if target == PROXY and creds.has_fallback else 10.0
            for model in live_models():
                for lane in range(lanes):
                    http = anthropic.DefaultAsyncHttpxClient(
                        http2=True,
                        limits=httpx2.Limits(max_connections=4, max_keepalive_connections=4, keepalive_expiry=300),
                    )
                    timeout = anthropic.Timeout(60.0 if model == model_of("answer") else 30.0, connect=connect)
                    self._http[(target, model, lane)] = http
                    self._clients[(target, model, lane)] = anthropic.AsyncAnthropic(
                        api_key=key, base_url=url, http_client=http, max_retries=0, timeout=timeout)
        del creds

    def set_event_sink(self, sink) -> None:
        """Route changes go to `sink(ev, **fields)` (the live runtime's events.jsonl)."""
        self.router.sink = sink

    def set_direct(self, on: bool) -> None:
        """Leave the configured proxy out from the next request on (the single answer route): no race, no switch, no cool-off."""
        self._live_direct = on

    @property
    def _direct_target(self) -> str | None:
        """The clients that go straight to the API, when every request does."""
        if not self.router.base_url:
            return self.router.primary
        return FALLBACK if self._live_direct else None

    def route_state(self) -> dict:
        """`api_route` and `route_reason` of a `ready` status: where live requests go, and why not to a proxy that is set up."""
        if not self.router.base_url:
            return {"api_route": "direct"}
        if self._live_direct:
            return {"api_route": "direct", "route_reason": "by_choice"}
        if self.router.on_fallback:
            return {"api_route": "direct", "route_reason": "proxy_auth" if self.router.last_reason == AUTH else "proxy_failed"}
        return {"api_route": "proxy"}

    # -- connection tracking: lets the metrics prove that no connection is opened at t = 0
    def _conn_ids(self, target: str, model: str, lane: int) -> set[int]:
        try:
            pool = self._http[(target, model, lane)]._transport._pool  # httpx2 internals; best effort
            return {id(c) for c in pool.connections}
        except Exception:  # noqa: BLE001
            return set()

    def _messages(self, target: str, request: dict, lane: int):
        c = self._clients[(target, request["model"], lane)]
        return c.beta.messages if request.get("betas") else c.messages

    async def _open(self, target: str, route: str, request: dict, lane: int) -> CallStream:
        from ..apiroute import PROXY

        model = request["model"]
        before = self._conn_ids(target, model, lane)
        try:
            raw = await self._messages(target, request, lane).with_raw_response.create(**request, stream=True)
            after = self._conn_ids(target, model, lane)
            new = bool(after - before) if (before or after) else None
            sdk_stream = await raw.parse()
        except TransportError:
            raise
        except Exception as e:  # noqa: BLE001
            raise map_sdk_error(e) from None
        # With a base URL every stream is read by apiroute.RoutedStream, which races on the first content: mark it.
        return _SdkStream(raw, sdk_stream, new, tap=target == PROXY, marks=self._direct_target is None)

    async def open_stream(self, route: str, request: dict, lane: int) -> CallStream:
        from ..apiroute import RoutedStream

        if (direct := self._direct_target) is not None:
            return await self._open(direct, route, request, lane)   # no base URL, or left out: the direct path, unwrapped
        rs = RoutedStream(self.router, lambda target: self._open(target, route, request, lane), key=request.get("model"))
        # Keyed by id(request): the engine passes the very same `call.request` object to both lanes, which is what lets
        # `route_racing` see lane 0's race from lane 1's decision. A copy of the request per lane would silently disable the
        # stand-down (the lane hedge would then go to the proxy too).
        opening = self._racing.setdefault(id(request), set())
        opening.add(rs)
        try:
            return await rs.open()
        finally:
            opening.discard(rs)
            if not opening and self._racing.get(id(request)) is opening:
                del self._racing[id(request)]

    def route_racing(self, request: dict) -> bool:
        """True while an `open_stream` of this very request (the same object) races the proxy against the fallback and the
        proxy attempt is still pending (apiroute.RoutedStream.racing)."""
        return any(rs.racing for rs in self._racing.get(id(request), ()))

    async def _create(self, target: str, route: str, request: dict, lane: int) -> tuple[dict, dict, str | None]:
        try:
            raw = await self._messages(target, request, lane).with_raw_response.create(**request)
            msg = await raw.parse()
        except Exception as e:  # noqa: BLE001
            raise map_sdk_error(e) from None
        return _int_usage(msg.usage), {**pick_headers(raw.headers), "api_route": target}, msg.stop_reason

    async def create(self, route: str, request: dict, lane: int) -> tuple[dict, dict, str | None]:
        from ..apiroute import call_routed

        if (direct := self._direct_target) is not None:
            usage, headers, stop = await self._create(direct, route, request, lane)
            return usage, {**headers, "api_route": DIRECT}, stop
        return await call_routed(self.router, lambda target: self._create(target, route, request, lane),
                                 hedge_s=self.router.call_hedge_s, key=request.get("model"))

    async def _ping(self, target: str, model: str, lane: int) -> dict:
        t0 = time.perf_counter()
        try:
            raw = await self._clients[(target, model, lane)].messages.with_raw_response.count_tokens(
                model=model, messages=[{"role": "user", "content": "ping"}])
        except Exception as e:  # noqa: BLE001
            raise map_sdk_error(e) from None
        return {"ms": round((time.perf_counter() - t0) * 1000, 1), "headers": pick_headers(raw.headers)}

    async def ping(self, model: str, lane: int) -> dict:
        from ..apiroute import call_routed

        if (direct := self._direct_target) is not None:
            return await self._ping(direct, model, lane)
        return await call_routed(self.router, lambda target: self._ping(target, model, lane), hedge_s=self.router.call_hedge_s,
                                 key=model)

    async def aclose(self) -> None:
        for c in self._clients.values():
            try:
                await c.close()
            except Exception:  # noqa: BLE001
                pass
