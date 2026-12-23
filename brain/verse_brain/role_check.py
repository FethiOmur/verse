"""Shows the model table, and checks by hand that every role still gets an answer.

  python -m verse_brain.role_check                          the table: role, model, settings, prices (no network, no key)
  python -m verse_brain.role_check --live                   one short request per role on every configured route (costs a few cents)
  python -m verse_brain.role_check --live --route direct --role ask --role prep

Live, each role sends its real settings from models.py with a small invented prompt, streamed. `research` also declares its web tools.
A line shows the HTTP status, the seconds to the first text and to the end, the tokens read from and written to the prompt cache,
the model that answered and the gross price. The prompt starts with the same cached text for every role: a role that shares its
model and settings with an earlier one in the list should read it, and `--rounds 2` makes every role read what it wrote itself.
The exit code is 1 when a role failed.
"""

from __future__ import annotations

import argparse
import asyncio
import sys
import time
from dataclasses import dataclass

from .models import PRICES, ROLES, request_params, rounded, spend_usd

# Long enough for the prompt cache, which starts at 512 tokens on these models.
SYSTEM = "You check a connection. Answer the user in one short sentence.\n\n" + "\n".join(
    f"Reference line {i}: the invented depot number {i} opens at {6 + i % 5} and closes at {17 + i % 4}." for i in range(1, 61))
QUESTION = "When does depot 7 open? The answer is in the reference lines; do not search for it."


@dataclass
class Result:
    role: str
    model: str
    status: int | None = None           # HTTP status; None when no answer arrived at all
    first_text_s: float | None = None
    total_s: float = 0.0
    cache_read: int = 0
    cache_write: int = 0
    served: str = ""
    stop: str | None = None
    cost_usd: float | None = None
    error: str = ""

    @property
    def ok(self) -> bool:
        return self.status == 200 and self.first_text_s is not None and self.stop != "refusal"

    def line(self) -> str:
        first = "-" if self.first_text_s is None else f"{self.first_text_s:.2f}"
        cost = "no price" if self.cost_usd is None else f"${self.cost_usd:.4f}"
        out = (f"{'ok  ' if self.ok else 'FAIL'} {self.role:<12} {self.model:<18} status {self.status or '-'}  first text {first} s  "
               f"total {self.total_s:.2f} s  cache read {self.cache_read} written {self.cache_write}  {cost}  stop {self.stop or '-'}")
        if self.served and self.served != self.model:
            out += f"  answered by {self.served}"
        return out + (f"  {self.error}" if self.error else "")


def role_request(role: str) -> dict:
    req = request_params(role)
    req["system"] = [{"type": "text", "text": SYSTEM, "cache_control": {"type": "ephemeral"}}]
    req["messages"] = [{"role": "user", "content": QUESTION}]
    if role == "research":
        from .prep.conversation_model import WEB_FETCH_TOOL, WEB_SEARCH_TOOL

        req["tools"] = [{"type": WEB_SEARCH_TOOL, "name": "web_search", "max_uses": 1},
                        {"type": WEB_FETCH_TOOL, "name": "web_fetch", "max_uses": 1}]
    return req


async def check_role(client, role: str) -> Result:
    """One request of `role` on an SDK client. Never raises: a failure is a Result with its status and error."""
    from .prep.model import Usage
    from .runtime.transport import map_sdk_error, served_model

    req = role_request(role)
    res = Result(role, req["model"], served=req["model"])
    api = client.beta.messages if req.get("betas") else client.messages
    t0 = time.monotonic()
    try:
        async with api.stream(**req) as stream:
            async for ev in stream:
                res.served = served_model(ev) or res.served
                if res.first_text_s is None and ev.type == "content_block_delta" and getattr(ev.delta, "type", None) == "text_delta":
                    res.first_text_s = time.monotonic() - t0
            final = await stream.get_final_message()
        u = final.usage
        usage = Usage(u.input_tokens or 0, u.output_tokens or 0, getattr(u, "cache_read_input_tokens", 0) or 0,
                      getattr(u, "cache_creation_input_tokens", 0) or 0)
        res.status, res.stop = 200, final.stop_reason
        res.cache_read, res.cache_write = usage.cache_read, usage.cache_write
        res.cost_usd = rounded(spend_usd(res.served, usage))
    except Exception as e:  # noqa: BLE001 - the point is to report it
        err = map_sdk_error(e)          # takes keys out of the text
        res.status, res.error = err.status, f"{err.kind}: {err}"
    res.total_s = time.monotonic() - t0
    return res


def table() -> str:
    out = []
    for role in ROLES:
        p = request_params(role)
        pin, pout, pread = PRICES[p["model"]]
        thinking = p.get("thinking", {}).get("type", "adaptive")
        out.append(f"{role:<12} {p['model']:<18} {p['max_tokens']:>6} tokens  effort {p['output_config']['effort']:<7} thinking {thinking:<14}"
                   f" ${pin:.2f} in  ${pout:.2f} out  ${pread:.2f} cache read (gross, per million)")
    return "\n".join(out)


async def live(roles: list[str], route: str, rounds: int) -> bool:
    import anthropic

    from .apiroute import PROXY, load_credentials

    ok, spent = True, 0.0
    for target, (key, url) in load_credentials().targets().items():
        name = "proxy" if target == PROXY else "direct"
        if route not in (name, "both"):
            continue
        print(f"route {name}")
        async with anthropic.AsyncAnthropic(api_key=key, base_url=url, max_retries=0, timeout=120.0) as client:
            for _ in range(rounds):
                for role in roles:
                    res = await check_role(client, role)
                    ok, spent = ok and res.ok, spent + (res.cost_usd or 0.0)
                    print(res.line(), flush=True)
    print(f"spent ${spent:.4f} gross (web searches not included)")
    return ok


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(prog="python -m verse_brain.role_check", description="The model table, and one live request per role.")
    ap.add_argument("--live", action="store_true", help="send the requests (needs the key, costs money)")
    ap.add_argument("--route", choices=("direct", "proxy", "both"), default="both")
    ap.add_argument("--role", action="append", choices=tuple(ROLES), help="only this role (repeatable)")
    ap.add_argument("--rounds", type=int, default=1, help="how often to go through the roles; 2 shows each role's own cache reads")
    a = ap.parse_args(argv)
    if not a.live:
        print(table())
        return 0
    from .prep.keychain import KeychainError

    try:
        return 0 if asyncio.run(live(a.role or list(ROLES), a.route, a.rounds)) else 1
    except KeychainError as e:
        print(f"error: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
