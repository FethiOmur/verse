"""The trace of a call's model requests: `calls.jsonl` in the session folder, and what it says about a call.

    cd brain && .venv/bin/python -m verse_brain.runtime.trace SESSION_DIR [--run KEY]

One line per request that was sent, written when its fate is known: it was shown, dropped, or it failed. A finished answer that is held back
gets its line when it is shown or dropped. Pre-warm and keep-alive requests are there too (role `prewarm`, `keepalive`), so the costs of the
lines add up to the cost of the call.

  run, t           the recording (runtime/events.py) and when the request was sent
  call_id, turn_id as in events.jsonl; tier: the engine's letter for the job
  role             the row of models.py that wrote it; `model` is the model that answered
  route            direct | proxy | fallback (the paid API behind a proxy); null when nobody answered
  ms_first_text, ms_done   from `t`, retries included
  usage            input, output, cache_read, cache_write tokens as far as the stream got; `cost_usd` is their gross list price
  stop_reason, error, dropped_reason
  prompt_hash      equal for two requests with the same settings, system prompt and prepared notes
  hedged           single route only: this request was the duplicate of a slow one. `request` names its part (first, hedge, backup, retry) and
                   `card_id` the card; `usage_estimated`: it was closed early, so its usage is an estimate
  tail, output     the whole question block and the whole answer, so that a bad card can be asked again

The transcript part of the request is not here: transcript.jsonl has it. The file is as private as the transcript, never copy it out of the
session folder. A write that fails is ignored and never reaches the call.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from collections import Counter, defaultdict
from pathlib import Path
from typing import TYPE_CHECKING

from ..models import rounded
from ..prep.model import Usage
from .events import JsonLog

if TYPE_CHECKING:
    from .answer_route import Request
    from .engine import Call

FILE = "calls.jsonl"
TIER_ROLES = {"S": "answer_fast", "F": "answer_fast", "V": "answer_fast", "C": "follow", "D": "answer", "K": "judge", "R": "rolling",
              "A": "final"}


def prompt_hash(request: dict, pack: str) -> str:
    fixed = {k: v for k, v in request.items() if k != "messages"}
    return hashlib.sha256((json.dumps(fixed, sort_keys=True, default=str) + "\n" + pack).encode()).hexdigest()[:12]


def _ms(t: float | None, t0: float) -> int | None:
    return None if t is None else round((t - t0) * 1000)


class CallTrace(JsonLog):
    """Lines written before the run has its key (the pre-warm) wait for it."""

    def __init__(self, path: Path | None) -> None:
        super().__init__(path)
        self._waiting: list[dict] = []

    def set_run(self, run: str) -> None:
        self.run = run
        waiting, self._waiting = self._waiting, []
        for rec in waiting:
            self._add(rec)

    def _add(self, rec: dict) -> None:
        if self.run is None:
            self._waiting.append(rec)
        else:
            self.append({"run": self.run, **rec})

    def call(self, c: "Call | Request", pack: str) -> None:
        u = c.usage
        self._add({"t": round(c.t0, 3), "call_id": c.id, "turn_id": c.turn_id, "tier": c.tier, "role": TIER_ROLES.get(c.tier, c.tier),
                   "model": c.served, "route": c.api_route, "ms_first_text": _ms(c.t.get("first_delta"), c.t0), "ms_done": _ms(c.t_end, c.t0),
                   "usage": Usage(input=u.get("input_tokens") or 0, output=u.get("output_tokens") or 0,
                                  cache_read=u.get("cache_read_input_tokens") or 0,
                                  cache_write=u.get("cache_creation_input_tokens") or 0).as_dict(),
                   "cost_usd": rounded(c.cost()), "stop_reason": c.stop_reason, "error": c.error.kind if c.error else None,
                   "dropped_reason": c.dropped_reason, "prompt_hash": prompt_hash(c.request, pack),
                   "tail": c.request["messages"][-1]["content"][-1]["text"], "output": "".join(c.output), **c.trace_extra})

    def warm(self, kind: str, t0: float, t_end: float, *, model: str, route: str | None, usage: Usage, stop_reason: str | None,
             cost: float | None) -> None:
        self._add({"t": round(t0, 3), "call_id": None, "turn_id": None, "tier": None, "role": kind, "model": model, "route": route,
                   "ms_first_text": None, "ms_done": _ms(t_end, t0), "usage": usage.as_dict(), "cost_usd": rounded(cost),
                   "stop_reason": stop_reason, "error": None, "dropped_reason": None, "prompt_hash": None, "tail": None, "output": None})


# ---------------------------------------------------------------- reading it
def by_role(rows: list[dict]) -> list[dict]:
    """What the lines of calls.jsonl add up to, one entry per role and route, the dearest first. Times are those of the requests that were
    not dropped. Lenient: a field of the wrong type counts as missing."""
    from .report import num, pct

    groups: dict[tuple[str, str], list[dict]] = defaultdict(list)
    for r in rows:
        groups[str(r.get("role")), str(r.get("route") or "none")].append(r)
    out = []
    for (role, route), rs in groups.items():
        usage = [r["usage"] for r in rs if isinstance(r.get("usage"), dict)]
        tokens = {k: sum(num(u.get(k)) or 0 for u in usage) for k in ("input", "cache_read", "cache_write")}
        read, sent = tokens["cache_read"], sum(tokens.values())
        kept = [r for r in rs if not r.get("dropped_reason") and not r.get("error")]
        entry = {"role": role, "route": route, "calls": len(rs),
                 "dropped": dict(Counter(str(r["dropped_reason"]) for r in rs if r.get("dropped_reason")).most_common()),
                 "errors": dict(Counter(str(r["error"]) for r in rs if r.get("error")).most_common()),
                 "cache_share": round(read / sent, 3) if sent else None,
                 "cost_usd": round(sum(num(r.get("cost_usd")) or 0 for r in rs), 6)}
        for k in ("ms_first_text", "ms_done"):
            times = [v for r in kept if (v := num(r.get(k))) is not None]
            entry[k] = {"p50": round(pct(times, 0.5)), "p90": round(pct(times, 0.9))} if times else None
        out.append(entry)
    return sorted(out, key=lambda e: -e["cost_usd"])


def render(rows: list[dict]) -> str:
    def times(e: dict, k: str) -> str:
        return f"{e[k]['p50']} / {e[k]['p90']}" if e[k] else "-"

    def counts(d: dict) -> str:
        return ", ".join(f"{k} {n}" for k, n in d.items()) or "-"

    table = [("role", "route", "calls", "first text ms p50 / p90", "done ms p50 / p90", "cached", "cost", "dropped", "errors")]
    roles = by_role(rows)
    for e in roles:
        table.append((e["role"], e["route"], str(e["calls"]), times(e, "ms_first_text"), times(e, "ms_done"),
                      "-" if e["cache_share"] is None else f"{e['cache_share']:.0%}", f"${e['cost_usd']:.4f}", counts(e["dropped"]),
                      counts(e["errors"])))
    widths = [max(len(row[i]) for row in table) for i in range(len(table[0]))]
    out = ["  ".join(cell.ljust(w) for cell, w in zip(row, widths)).rstrip() for row in table]
    out += ["", f"{len(rows)} requests, ${sum(e['cost_usd'] for e in roles):.4f} at gross list price. Requests on the route \"proxy\" may cost less or "
                "nothing."]
    return "\n".join(out)


def main(argv: list[str] | None = None) -> int:
    from .report import read_jsonl

    ap = argparse.ArgumentParser(prog="python -m verse_brain.runtime.trace", description="What the model requests of a call took and cost.")
    ap.add_argument("session_dir", type=Path)
    ap.add_argument("--run", help="only this run (the `run` of its lines)")
    a = ap.parse_args(argv)
    rows, bad, present = read_jsonl(a.session_dir.expanduser() / FILE)
    if not present:
        print(f"no {FILE} in this folder (calls before this version have none)", file=sys.stderr)
        return 1
    runs = sorted({str(r.get("run")) for r in rows})
    if a.run:
        rows = [r for r in rows if r.get("run") == a.run]
    print(f"runs: {', '.join(runs) or 'none'}" + (f"; {bad} unreadable lines" if bad else "") + "\n")
    print(render(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
