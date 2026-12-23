"""F2 incremental summary: model-line parsing, the dedupe-merged running list, and the `summary.md` renderer.

The rolling pass (Haiku, S/F tuple) and the final pass (Sonnet, D tuple) both answer in plain-text lines:

    SUMMARY: <2-3 sentences>                   (final pass only)
    DECISION: <what was decided>
    ACTION: <owner> — <what, by when if stated>
    OPEN: <an unresolved question>
    CONFLICT: <a fact said in the meeting that differs from the fact sheet>   (final pass only)

`Running` keeps one list per kind and drops repeats by normalised text (case, punctuation and spacing ignored).

A session folder can hold several runs (a call stopped and started again). Each writes its own `summary-<run>.md`, and `summary.md`, the file
everybody reads, is put together from them (`write_run`): the newest run as always, each earlier one as a `## Earlier run, <date time>` section.
"""

from __future__ import annotations

import os
import re
import time
import unicodedata
from dataclasses import dataclass, field
from pathlib import Path

from .events import open_private

KINDS = ("SUMMARY", "DECISION", "ACTION", "OPEN", "CONFLICT")
MAX_ITEMS = 40  # per list: keeps the "already recorded" tail of the next pass bounded

_LINE = re.compile(r"^[\W_]*(SUMMARY|DECISION|ACTION|OPEN|CONFLICT)\s*[*_]*\s*:\s*[*_]*\s*(.*?)[\s*_]*$",
                   re.IGNORECASE | re.DOTALL)
_SEP = re.compile(r"\s+[-–—]{1,2}\s+")


# In the draft line of a summary with notes made while the call could still read more about him. They stay on disk for him; a reader that
# sends the summary to a model leaves it out.
OLDER_NOTES = "with notes from before the call type changed"


def holds_older_notes(markdown: str) -> bool:
    return any(ln.startswith("> DRAFT:") and OLDER_NOTES in ln for ln in markdown.splitlines())


def norm(text: str) -> str:
    """Dedupe key: NFKC, case-folded, punctuation and dashes dropped, whitespace collapsed."""
    s = unicodedata.normalize("NFKC", text).casefold()
    s = re.sub(r"[^\w\s]|_", " ", s)
    return " ".join(s.split())


def canon_action(text: str) -> str:
    """`<owner> — <item>` with one canonical separator; an owner-less action gets `Unassigned`."""
    if _SEP.search(text):
        return _SEP.sub(" — ", text, count=1)
    return f"Unassigned — {text}"


def parse_line(line: str) -> tuple[str, str] | None:
    """(KIND, text) for a summary line, None for anything else (NONE, chatter, empty items)."""
    m = _LINE.match(line.strip())
    if not m:
        return None
    kind, text = m.group(1).upper(), " ".join(m.group(2).split())
    if not text or text.casefold().rstrip(".") == "none":
        return None
    if kind == "ACTION":
        text = canon_action(text)
    return kind, text


@dataclass
class Running:
    decisions: list[str] = field(default_factory=list)
    actions: list[str] = field(default_factory=list)
    open: list[str] = field(default_factory=list)
    conflicts: list[str] = field(default_factory=list)
    text: str = ""

    _FIELD = {"DECISION": "decisions", "ACTION": "actions", "OPEN": "open", "CONFLICT": "conflicts"}

    def _items(self, kind: str) -> list[str]:
        return getattr(self, self._FIELD[kind])

    def add(self, kind: str, text: str) -> bool:
        """Add one item unless its normalised text is already in that list. True if the list changed."""
        if kind == "SUMMARY":
            changed = text != self.text
            self.text = text
            return changed
        items = self._items(kind)
        key = norm(text)
        if not key or len(items) >= MAX_ITEMS or any(norm(x) == key for x in items):
            return False
        items.append(text)
        return True

    def merge_lines(self, parsed: list[tuple[str, str]]) -> bool:
        changed = False
        for kind, text in parsed:
            if kind == "SUMMARY":  # the rolling pass has no summary line; only the final pass sets the text
                self.text = text
            else:
                changed |= self.add(kind, text)
        return changed

    def lists(self) -> dict:
        return {"decisions": list(self.decisions), "actions": list(self.actions), "open": list(self.open)}

    def is_empty(self) -> bool:
        return not (self.decisions or self.actions or self.open or self.conflicts or self.text)

    def copy(self) -> "Running":
        return Running(list(self.decisions), list(self.actions), list(self.open), list(self.conflicts), self.text)

    def plus(self, other: "Running") -> "Running":
        """Both lists as one, this one first. The text is the other's when it has one."""
        out = self.copy()
        for kind, name in self._FIELD.items():
            for x in getattr(other, name):
                out.add(kind, x)
        out.text = other.text or self.text
        return out

    def as_lines(self) -> list[str]:
        """The running list as model-format lines (the 'already recorded' / 'draft notes' block of a tail)."""
        return ([f"DECISION: {x}" for x in self.decisions] + [f"ACTION: {x}" for x in self.actions]
                + [f"OPEN: {x}" for x in self.open])


def parse_lines(lines: list[str]) -> list[tuple[str, str]]:
    return [p for p in (parse_line(ln) for ln in lines) if p is not None]


def render_markdown(r: Running, *, text: str, meta: dict, note: str | None) -> str:
    """`summary.md`. `note` marks a draft (the Sonnet merge did not complete) and says why."""
    stamp = time.strftime("%Y-%m-%d %H:%M", time.localtime())
    bits = [f"generated {stamp}"]
    if meta.get("session"):
        bits.append(f"session {meta['session']}")
    if meta.get("turns") is not None:
        bits.append(f"{meta['turns']} finalized turns")
    if meta.get("model"):
        bits.append(f"merged by {meta['model']}" if note is None else f"rolling notes from {meta['model']}")
    out = ["# Meeting summary", "", "_" + " · ".join(bits) + "_", ""]
    if note:
        out += [f"> DRAFT: {note}", ""]

    def section(title: str, items: list[str]) -> None:
        out.extend([f"## {title}", ""])
        out.extend(f"- {x}" for x in items) if items else out.append("- (none)")
        out.append("")

    out += ["## Summary", "", text.strip() if text.strip() else "(not available)", ""]
    section("Decisions", r.decisions)
    section("Actions", r.actions)
    section("Open questions", r.open)
    section("Conflicts with the fact sheet", r.conflicts)
    fol = meta.get("follow")
    if fol is not None:
        out += ["## Metrics", "",
                f"- Follow my answer: {fol.get('diverged', 0)} divergences, {fol.get('refresh', 0)} refreshes, "
                f"{fol.get('c_calls', 0)} follow calls (Haiku), {fol.get('covered', 0)} points struck through", ""]
    return "\n".join(out).rstrip() + "\n"


# ---------------------------------------------------------------- the files of a session's runs
_RUN_FILE = re.compile(r"summary-(before-)?(\d+\.\d{3})\.md")
_EARLIER = "## Earlier run, "
_GENERATED = re.compile(r"^_generated (\d{4}-\d\d-\d\d \d\d:\d\d)", re.M)
_EMPTY = ("- (none)", "(not available)", "")


def write_run(folder: Path, run: str, md: str) -> Path:
    """Writes `md`, the summary of run `run` (again: a draft first, then the merge), and puts `summary.md` together. Returns the path of
    `summary.md`. An OSError leaves the old `summary.md` as it was."""
    path = folder / "summary.md"
    _keep_unknown(folder, run)
    _replace(folder / f"summary-{run}.md", md)
    _replace(path, assemble(folder, run, md))
    return path


def assemble(folder: Path, run: str, md: str) -> str:
    """`md`, then the other runs of the folder, newest first. With no other run it is `md` itself."""
    out = [md.rstrip() + "\n"]
    labels: dict[str, int] = {}
    for _, before, key, text in sorted(_run_files(folder), reverse=True):
        body = _condensed(text) if before or key != run else ""
        if not body:
            continue
        stamp = _GENERATED.search(text) if before else None
        label = stamp[1] if stamp else time.strftime("%Y-%m-%d %H:%M", time.localtime(float(key)))
        labels[label] = labels.get(label, 0) + 1
        mark = f"> DRAFT: {OLDER_NOTES}\n\n" if holds_older_notes(text) else ""
        out.append(f"{_EARLIER}{label}{f' ({labels[label]})' if labels[label] > 1 else ''}\n\n{mark}{body}\n")
    return "\n".join(out)


def _run_files(folder: Path) -> list[tuple[float, bool, str, str]]:
    """(order, is a copy of an unknown summary, run key, text). Such a copy is older than the run that made it."""
    out = []
    for p in folder.glob("summary-*.md"):
        if m := _RUN_FILE.fullmatch(p.name):
            out.append((float(m[2]) - (0.0005 if m[1] else 0), bool(m[1]), m[2], p.read_text(encoding="utf-8", errors="replace")))
    return out


def _keep_unknown(folder: Path, run: str) -> None:
    """A `summary.md` whose run left no file of its own (an older release wrote it, or he edited it) is copied aside first."""
    try:
        text = (folder / "summary.md").read_text(encoding="utf-8", errors="replace")
    except FileNotFoundError:
        return
    newest = _newest(text)
    if any(t.rstrip() == newest for _, before, _, t in _run_files(folder) if not before):
        return
    copy = folder / f"summary-before-{run}.md"
    if not copy.exists():
        _replace(copy, text)


def _newest(text: str) -> str:
    return text.split("\n" + _EARLIER, 1)[0].rstrip()


def _condensed(text: str) -> str:
    """The summary of an earlier run without its title, metrics and empty sections, its headings one level down: the readers cut
    `summary.md` at `## `, and a second `## Actions` would pass for the newest one."""
    top, *sections = re.split(r"^## ", _newest(text), flags=re.M)
    out = []
    for s in sections:
        title, _, body = s.partition("\n")
        body = body.strip()
        if title.strip() == "Metrics" or body in _EMPTY:
            continue
        out.append(body if title.strip() == "Summary" else f"### {title.strip()}\n\n{body}")
    if out:
        out[:0] = [ln for ln in top.splitlines() if ln.startswith("> DRAFT")]
    return "\n\n".join(out)


def _replace(path: Path, text: str) -> None:
    tmp = path.with_name(f".{path.name}.tmp")
    with open_private(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, path)
