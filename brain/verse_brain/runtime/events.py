"""The session event log: `events.jsonl` in the session folder (docs/specs/2026-10-16-verse-anytime-calls-design.md 2.1).

A live call decides many things silently: whether a room text was the owner reading his card or the other person, whether it was a
question and why (a cue, the statement probe, nothing), which cards were shown and which were held or dropped. Before this log
the session folder held only `transcript.jsonl` and `spend.json`, so a card that came at the wrong moment, or did not come, could
not be explained afterwards. One JSON object per line, flushed per line, text only (the first 80 characters of a transcript text,
the first 60 of a card line, up to 240 of a finished card's lines in `card_done`; never audio). The log is a diagnosis aid: a write that fails is ignored and never reaches the call.

A line carries `t` (epoch seconds) and `run`, the key of the recording it belongs to: the transcript's `run_start` with three decimals, as
a string. Turn and call ids start again with every run. The first `start` line of a call has no `run`: the app only knows it once it listens.
"""

from __future__ import annotations

import json
import os
import re
import time
from pathlib import Path

TEXT_CHARS = 80      # transcript text in a log line
CARD_CHARS = 60      # card line in a log line
CARD_FULL_CHARS = 240   # a line of the finished card (`card_done`): what the app's transcript shows under the row it answered


def clip(text: object, n: int = TEXT_CHARS) -> str:
    s = " ".join(str(text).split())
    return s if len(s) <= n else s[:n].rstrip() + "…"


_RUN_KEY = re.compile(r"\d{1,12}\.\d{3}")


def run_key(v: object) -> str | None:
    """`v` when it is a run key ("1766480400.250"), else None. A key is part of a file name (runtime/summary.py)."""
    return v if isinstance(v, str) and _RUN_KEY.fullmatch(v) else None


def open_private(path: Path, mode: str = "a"):
    """`path` for text writing ("a" or "w"), readable by the owner only, also when it exists already."""
    f = open(path, mode, encoding="utf-8", opener=lambda p, flags: os.open(p, flags, 0o600))
    try:
        os.fchmod(f.fileno(), 0o600)
    except OSError:
        pass            # not his file, or a disk without modes: the text matters more
    return f


class JsonLog:
    """Append-only JSON lines. `JsonLog(None)` (no session folder) keeps nothing. A write that fails is ignored."""

    def __init__(self, path: Path | None) -> None:
        self.path = path
        self.run: str | None = None
        self._fh = None
        self.lines = 0

    def append(self, rec: dict) -> None:
        if self.path is None:
            return
        try:
            if self._fh is None:
                self._fh = open_private(self.path)
            self._fh.write(json.dumps(rec, ensure_ascii=False, separators=(",", ":")) + "\n")
            self._fh.flush()
            self.lines += 1
        except (OSError, ValueError, TypeError):
            pass

    def close(self) -> None:
        if self._fh is not None:
            try:
                self._fh.close()
            except OSError:
                pass
            self._fh = None
        self.path = None


class EventLog(JsonLog):
    def write(self, ev: str, **fields) -> None:
        self.append({"t": round(time.time(), 3), "ev": ev, **({"run": self.run} if self.run else {}),
                     **{k: v for k, v in fields.items() if v is not None}})
