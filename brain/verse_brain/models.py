"""One table for the models: what each one costs and accepts (`MODELS`), and which one does which job (`ROLES`).

This is the only file with a model id in it. `request_params(role)` builds the settings of a request and raises when a role asks
for something its model rejects; every role is checked when this module is imported, so a wrong row stops the brain at the start
and not in the middle of a call. To move a job to another model, change its row.

`rides`: a role that shares its request settings with another one, because it reads the prompt cache that role writes. Only its
output cap is its own.

Tests (and nothing else) can move a job with an environment variable: `VERSE_ROLE_ANSWER=<model id>`.
"""

from __future__ import annotations

import logging
import os
from dataclasses import dataclass, field, replace

log = logging.getLogger("verse.models")

HAIKU = "claude-haiku-5-5"
SONNET_5_5 = "claude-sonnet-5-5"
SONNET_5_6 = "claude-sonnet-5-6"
OPUS_5_5 = "claude-opus-5-5"
OPUS_5_6 = "claude-opus-5-6"

EFFORTS = ("low", "medium", "high", "xhigh", "max")

# `fallbacks: "default"` lets the API answer a declined request with another model; this beta header switches it on.
FALLBACK_BETA = "server-side-fallback-2026-07-01"


@dataclass(frozen=True)
class Model:
    """What a model accepts. `thinking`: the values of `thinking.type` it takes, each with the highest effort it goes with; leaving
    `thinking` out always works and means adaptive."""

    thinking: dict[str, str] = field(default_factory=lambda: {"adaptive": "max"})
    context: int = 1_000_000            # input and output tokens together
    max_output: int = 128_000
    server_fallback: bool = True


MODELS: dict[str, Model] = {
    HAIKU: Model(thinking={"adaptive": "max", "disabled": "high"}, server_fallback=False),
    SONNET_5_5: Model(thinking={"adaptive": "max", "between_tools": "high"}),
    SONNET_5_6: Model(),
    OPUS_5_5: Model(),
    OPUS_5_6: Model(),
}

# USD per million tokens: input, output, cache read. Gross list prices from platform.claude.com/docs/en/about-claude/pricing, read
# 2026-12-23. A cache write (5 minutes) costs 1.25x input. The last three only answer when a server-side fallback picks them.
PRICES: dict[str, tuple[float, float, float]] = {
    HAIKU: (0.10, 0.50, 0.01),
    SONNET_5_5: (2.00, 10.00, 0.10),
    SONNET_5_6: (2.00, 10.00, 0.10),
    OPUS_5_5: (4.00, 20.00, 0.20),
    OPUS_5_6: (4.00, 20.00, 0.20),
    "claude-sonnet-5": (2.00, 10.00, 0.20),
    "claude-opus-5": (5.00, 25.00, 0.50),
    "claude-opus-4-8": (5.00, 25.00, 0.50),
}
CACHE_WRITE = 1.25
# A prompt over this many tokens (cache reads and writes included) pays these prices for the whole request.
LONG_PROMPT_TOKENS = 100_000
LONG_PRICES = {HAIKU: (0.50, 2.50, 0.05)}


@dataclass(frozen=True)
class Role:
    model: str = ""
    max_tokens: int = 0
    effort: str = "medium"
    thinking: str | None = None         # `thinking.type` to send; None sends nothing (adaptive)
    fallback: bool = False              # let the API retry a declined request on another model
    rides: str | None = None            # take everything but max_tokens from this role


ROLES: dict[str, Role] = {
    # The live call. The fast card's cap was 120 until 88 measured runs showed full cards of up to 172 tokens.
    "answer_fast": Role(HAIKU, 200, "low", "disabled"),
    "follow": Role(rides="answer_fast", max_tokens=160),
    "rolling": Role(rides="answer_fast", max_tokens=400),
    "answer": Role(SONNET_5_5, 600, "medium", "between_tools", fallback=True),
    "judge": Role(rides="answer", max_tokens=100),
    "final": Role(rides="answer", max_tokens=1_500),        # a whole summary; the card's 600 would cut it
    "grade": Role(rides="answer", max_tokens=8_000),        # a practice interview's report
    # The single answer route (runtime/answer_route.py), as it was measured: these rows are the request settings of the measurement. The
    # second one answers when the first model fails. Its final summary has the time to think.
    "answer_single": Role(OPUS_5_6, 800, "low", fallback=True),
    "answer_backup": Role(SONNET_5_6, 800, "low", fallback=True),
    "final_single": Role(OPUS_5_6, 8_000, "medium", fallback=True),
    # Questions about past calls, one role per choice in the picker. The caps of the 5.6 models include their thinking.
    "ask_haiku": Role(HAIKU, 1_500, "medium", "disabled"),
    "ask": Role(SONNET_5_6, 6_000, "medium", fallback=True),
    "ask_opus": Role(OPUS_5_6, 6_000, "medium", fallback=True),
    "brief": Role(SONNET_5_6, 3_000, "low", fallback=True),
    # Before and after a call: nobody waits for the first word.
    "persona": Role(OPUS_5_6, 16_000, "medium", fallback=True),
    "prep": Role(OPUS_5_6, 64_000, "medium"),
    "extract": Role(SONNET_5_6, 8_000, "low"),
    "research": Role(SONNET_5_6, 16_000, "medium"),
}
LIVE_ROLES = ("answer_fast", "answer")      # every other live job rides one of these
SINGLE_ROLES = ("answer_single", "answer_backup")


def role_settings(name: str) -> Role:
    """The row of a role with `rides` and the test override resolved. An override whose model rejects the role's thinking setting
    leaves that setting out."""
    row = ROLES[name]
    owner = row.rides or name
    base = ROLES[owner]
    model = os.environ.get(f"VERSE_ROLE_{owner.upper()}")
    if model and model != base.model:
        if model not in MODELS:
            raise ValueError(f"VERSE_ROLE_{owner.upper()}: unknown model {model!r}")
        m = MODELS[model]
        base = replace(base, model=model, thinking=base.thinking if base.thinking in m.thinking else None,
                       fallback=base.fallback and m.server_fallback)
    return replace(base, max_tokens=row.max_tokens)


def model_of(role: str) -> str:
    return role_settings(role).model


def models_in_use() -> tuple[str, ...]:
    """The models of a live call on the classic route, each once: what gets a pre-warm and a keep-alive there."""
    return tuple(dict.fromkeys(model_of(r) for r in LIVE_ROLES))


def live_models() -> tuple[str, ...]:
    """Every model a live call may need, on either answer route (he can switch in the call): what gets connections and a rate limiter."""
    return tuple(dict.fromkeys(model_of(r) for r in (*LIVE_ROLES, *SINGLE_ROLES)))


def request_params(role: str, *, max_tokens: int | None = None, effort: str | None = None) -> dict:
    """The settings of one request of `role`: model, max_tokens, effort and, where the row says so, thinking and the server-side
    fallback. `max_tokens=0` is the pre-warm form. Raises ValueError for a combination the API answers with a 400."""
    r = role_settings(role)
    m = MODELS.get(r.model)
    if m is None:
        raise ValueError(f"role {role}: unknown model {r.model!r}")
    cap = r.max_tokens if max_tokens is None else max_tokens
    level = effort or r.effort
    if level not in EFFORTS:
        raise ValueError(f"role {role}: unknown effort {level!r}")
    if not 0 <= cap <= m.max_output:
        raise ValueError(f"role {role}: {r.model} writes at most {m.max_output} tokens, not {cap}")
    p: dict = {"model": r.model, "max_tokens": cap}
    if r.thinking is not None:
        top = m.thinking.get(r.thinking)
        if top is None:
            raise ValueError(f"role {role}: {r.model} rejects thinking {r.thinking!r}")
        if EFFORTS.index(level) > EFFORTS.index(top):
            raise ValueError(f"role {role}: {r.model} rejects thinking {r.thinking!r} at effort {level}")
        p["thinking"] = {"type": r.thinking}
    p["output_config"] = {"effort": level}
    if r.fallback:
        if not m.server_fallback:
            raise ValueError(f"role {role}: {r.model} has no server-side fallback")
        p["betas"] = [FALLBACK_BETA]
        p["fallbacks"] = "default"
    return p


_unpriced: set[str] = set()


def spend_usd(model: str, u) -> float | None:
    """The gross cost of one request in USD (`u`: prep/model.py Usage). None for a model without a price: it is logged once and never
    priced as another one."""
    price = PRICES.get(model)
    if price is None:
        if model not in _unpriced:
            _unpriced.add(model)
            log.warning("no price for model %s: its cost is not counted", model)
        return None
    if model in LONG_PRICES and u.input + u.cache_read + u.cache_write > LONG_PROMPT_TOKENS:
        price = LONG_PRICES[model]
    pin, pout, pread = price
    return (u.input * pin + u.cache_write * pin * CACHE_WRITE + u.cache_read * pread + u.output * pout) / 1e6


def rounded(usd: float | None) -> float | None:
    """A cost as the logs and events carry it."""
    return None if usd is None else round(usd, 6)


for _role in ROLES:
    request_params(_role)
