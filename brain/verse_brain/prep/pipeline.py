"""build(): prep note + repos + vault -> a session folder (the contract in docs/plans/2026-10-14-verse-v1.md).

Session folder: <out>/<session-id>/{meta.json, bank.jsonl, facts.jsonl, glossary.jsonl, snippets.jsonl, pack.md,
pack-classic.md, review.md}. `pack.md` is everything that was prepared; `pack-classic.md` is the same cut to 12k tokens, for the
two-model answer route ("Classic answers"). `out` is the sessions root (default on the Mac: ~/Library/Application Support/Verse/sessions).
The folder is written under a temporary name and renamed at the end, so a failed run leaves no half session.

import_note(): the same folder straight from a note in the format of docs/note-format.md, without a model (prep/note.py). It also
holds `note.md`, the source of truth of the session, and `call.json` with the `call_type`.
"""

from __future__ import annotations

import asyncio
import hashlib
import inspect
import json
import os
import re
import shutil
import sys
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import TYPE_CHECKING, Callable

from .conflicts import apply_conflicts
from .git_digest import Commit, GitError, read_commits
from .ground import Grounded, do_not_say, fixed_positions, ground
from ..models import ROLES
from .model import MAX_OUTPUT_TOKENS, PRICES, ModelOutput, PrepError, PrepModel, Usage, spend_usd
from .nudges import FILE_NAME as NUDGES_FILE, model_lines, model_note, parse_nudges, render_jsonl, write_nudges
from .pack import CLASSIC_CAP, PACK_CAP, fit_pack, heading_entry_ids
from .parse import parse_output
from .prompt import SYSTEM, render_user
from .review import render_review
from .sections import MIN_QUOTA, Section, merge_grounded, split_note
from .sources import SourceBook
from .vault import Vault, VaultError, VaultRecord
from .voice import load_voice, sha256_text

if TYPE_CHECKING:
    from .note import Note, NotePack, Problem, TopicSize

MAX_PREP_NOTE_CHARS = 250_000  # long notes run in sections (sections.py); beyond this the note must be split by hand
GEN_EFFORT = ROLES["prep"].effort
RETRY_EFFORT = "low"
MIN_CALL_TOKENS = 4_000
BASE_CALL_TOKENS = 12_000  # room for the facts, the glossary and some thinking
TOKENS_PER_ENTRY = 1_100  # one bank entry with paraphrases, three sourced points and a deep text
MAX_VAULT_SEED_RECORDS = 12
SNIPPET_CHARS = 600
PACK_FILE, CLASSIC_FILE = "pack.md", "pack-classic.md"


def _jsonl(records: list[dict]) -> str:
    return "".join(json.dumps(r, ensure_ascii=False, sort_keys=True) + "\n" for r in sorted(records, key=lambda r: r["id"]))


def _json(obj: dict) -> str:
    return json.dumps(obj, ensure_ascii=False, sort_keys=True, indent=2) + "\n"


def _session_files(meta: dict, bank: list[dict], facts: list[dict], glossary: list[dict], snippets: list[dict], pack: str,
                   classic: str, review: str) -> dict[str, str]:
    """The files every session folder has, by name."""
    return {"meta.json": _json(meta), "bank.jsonl": _jsonl(bank), "facts.jsonl": _jsonl(facts), "glossary.jsonl": _jsonl(glossary),
            "snippets.jsonl": _jsonl(snippets), PACK_FILE: pack, CLASSIC_FILE: classic,
            "review.md": review}


def seed_queries(note: str, repos: list[Path]) -> list[str]:
    """Vault queries for the prep step: the note's title and headings, plus repo names."""
    qs: list[str] = []
    for ln in note.splitlines():
        t = ln.strip()
        if t.startswith("#"):
            qs.append(t.lstrip("#").strip())
    first = next((ln.strip().lstrip("#").strip() for ln in note.splitlines() if ln.strip()), "")
    qs = [first] + qs + [r.name for r in repos]
    out: list[str] = []
    for q in qs:
        q = re.sub(r"\s+", " ", q).strip()
        if len(q) >= 3 and q.casefold() not in {x.casefold() for x in out}:
            out.append(q[:120])
    return out[:8]


def _snippet_text(t: str) -> str:
    t = " ".join(t.split())
    if len(t) <= SNIPPET_CHARS:
        return t
    cut = t[:SNIPPET_CHARS].rsplit(" ", 1)[0]
    return cut + " ..."


def _make_snippets(vault: Vault, bank: list[dict], glossary: list[dict], warnings: list[str]) -> list[dict]:
    """Top-k vault snippets per bank entry (k=2) and glossary term (k=1). Serial-by-key, deterministic order."""
    jobs: list[tuple[str, str | None, int]] = []  # (query, bank_id|None, limit)
    for b in bank:
        jobs.append((b["question"], b["id"], 2))
    for g in glossary:
        jobs.append((f"{g['term']} {g['line']}"[:160], None, 1))

    def run(job: tuple[str, str | None, int]) -> list[VaultRecord] | Exception:
        try:
            return vault.search(job[0], limit=job[2], budget_chars=1500)
        except Exception as e:  # noqa: BLE001
            return e

    with ThreadPoolExecutor(max_workers=3) as pool:
        results = list(pool.map(run, jobs))  # map keeps job order -> deterministic
    snippets: dict[tuple[str, str], dict] = {}
    errors = 0
    for (query, bank_id, _), res in zip(jobs, results):
        if isinstance(res, Exception):
            errors += 1
            continue
        for rec in res:
            text = _snippet_text(rec.text)
            key = (rec.source, text)
            s = snippets.get(key)
            if s is None:
                s = {"id": f"s{len(snippets) + 1:03d}", "ref": f"vault:{rec.source}", "text": text, "bank_ids": []}
                snippets[key] = s
            if bank_id and bank_id not in s["bank_ids"]:
                s["bank_ids"].append(bank_id)
    if errors:
        warnings.append(f"vault snippet lookup failed for {errors} of {len(jobs)} queries")
    return list(snippets.values())


def _collect(prep_note: Path, repos: list[Path], vault: Vault | None, warnings: list[str]):
    note = prep_note.read_text(encoding="utf-8")
    if len(note) > MAX_PREP_NOTE_CHARS:
        raise PrepError(f"prep note is {len(note)} chars; the limit is {MAX_PREP_NOTE_CHARS} (notes over ~20000 chars run "
                        f"in sections, but not without a limit). Split it into several notes instead of truncating.")
    commits: dict[str, Commit] = {}
    for r in repos:
        try:
            for c in read_commits(r):
                commits[c.hash] = c
        except GitError as e:
            warnings.append(f"git digest unavailable: {e}")
    records: dict[str, VaultRecord] = {}
    if vault is not None:
        failures = 0
        queries = seed_queries(model_note(note), repos)   # a nudge heading is not a vault query
        for q in queries:
            try:
                for rec in vault.search(q, limit=3, budget_chars=2500):
                    if len(records) < MAX_VAULT_SEED_RECORDS:
                        records.setdefault(rec.record_id, rec)
            except VaultError as e:
                failures += 1
                last = str(e)
        if failures:
            warnings.append(f"vault retrieval failed for {failures} of {len(queries)} queries (last: {last})")
    handles = {f"V{i}": rec for i, rec in enumerate(records.values(), start=1)}
    return note, commits, handles


def call_max_tokens(quota: int, n_langs: int) -> int:
    """Output budget of one generation call, sized to the number of bank entries it must write (not always 64k)."""
    return min(MAX_OUTPUT_TOKENS, BASE_CALL_TOKENS + int(quota * TOKENS_PER_ENTRY * (1 + 0.15 * n_langs)))


async def _generate(model: PrepModel, system: str, user: str, max_tokens: int, effort: str) -> ModelOutput:
    """Call the model; `effort` goes only to models whose `generate` takes it (the Anthropic client; test fakes do not)."""
    try:
        takes_effort = "effort" in inspect.signature(model.generate).parameters
    except (TypeError, ValueError):
        takes_effort = False
    if takes_effort:
        return await model.generate(system, user, max_tokens, effort=effort)  # type: ignore[call-arg]
    return await model.generate(system, user, max_tokens)


def _add_usage(total: Usage, u: Usage) -> None:
    total.input += u.input
    total.output += u.output
    total.cache_read += u.cache_read
    total.cache_write += u.cache_write


class _Spend:
    """Money and tokens used so far across every call of one run; decides whether another call may start."""

    def __init__(self, model_name: str, budget: float) -> None:
        self.model_name = model_name
        self.budget = budget
        self.usd = 0.0
        self.usage = Usage()
        self.max_output = 0  # the largest output seen so far: the projection for the next call

    def add(self, u: Usage) -> float:
        _add_usage(self.usage, u)
        cost = spend_usd(self.model_name, u) or 0.0
        self.usd += cost
        self.max_output = max(self.max_output, u.output)
        return cost

    def plan(self, in_tokens: int, wanted: int) -> int | None:
        """max_tokens for the next call, or None when it should not start. The cap never lets the run pass the budget;
        a call is refused when the projected output (the largest seen so far, else the minimum) would not fit."""
        pin, pout = PRICES[self.model_name][:2]
        room = int((self.budget - self.usd - in_tokens * pin / 1e6) / (pout / 1e6))
        cap = min(wanted, room)
        expected = min(wanted, self.max_output) if self.max_output else MIN_CALL_TOKENS
        if cap < MIN_CALL_TOKENS or room < expected:
            return None
        return cap


async def _run_section(
    sec: Section, n_sections: int, header: list[tuple[int, str]], *, model: PrepModel, book: SourceBook,
    handles: dict, commits: dict, langs: list[str], max_questions: int, spend: _Spend, first_call: bool,
    warnings: list[str], prep_lines: list[str] | None = None,
) -> tuple[Grounded | None, dict]:
    """One section: generate, ground, and when the output hit the limit retry once with half the quota at low effort
    (the first attempt's complete blocks are kept and merged). Returns (grounded | None if no call could start, record)."""
    sectioned = n_sections > 1
    label = f"section {sec.index}/{n_sections}: " if sectioned else ""
    rec: dict = {"index": sec.index, "lines": list(sec.span), "chars": sec.chars, "quota": sec.quota, "attempts": [],
                 "status": "ok"}
    parts: list[Grounded] = []
    quota, effort = sec.quota, GEN_EFFORT
    for attempt in (1, 2):
        if sectioned:
            user = render_user(sec.lines, handles, commits, langs, quota, section=(sec.index, n_sections, *sec.span),
                               header=header)
        else:
            # `prep_lines`: the note with its nudge blocks blanked (the book keeps them for grounding)
            user = render_user(book.prep_lines if prep_lines is None else prep_lines, handles, commits, langs, quota)
        in_tokens = await model.count_request_tokens(SYSTEM, user)
        max_tokens = spend.plan(in_tokens, call_max_tokens(quota, len(langs)))
        if max_tokens is None:
            if first_call and attempt == 1:
                pin, pout = PRICES[model.model][:2]
                room = int((spend.budget - in_tokens * pin / 1e6) / (pout / 1e6))
                raise PrepError(f"budget ${spend.budget:.2f} leaves only {room} output tokens; raise it or shrink the input")
            rec["status"] = "skipped_budget" if attempt == 1 else "retry_skipped_budget"
            warnings.append(f"{label}stopped before the call: ${spend.usd:.2f} of the ${spend.budget:.2f} budget is spent and the "
                            f"next call is projected to pass it")
            break
        if getattr(model, "_progress", False):
            print(f"{label or 'prep '}attempt {attempt}: quota {quota}, max_tokens {max_tokens}, effort {effort}",
                  file=sys.stderr, flush=True)
        res = await _generate(model, SYSTEM, user, max_tokens, effort)
        cost = spend.add(res.usage)
        g = ground(parse_output(res.text), book, langs, quota)
        parts.append(g)
        rec["attempts"].append({"attempt": attempt, "quota": quota, "effort": effort, "max_tokens": max_tokens,
                                "usage": res.usage.as_dict(), "spend_usd": round(cost, 6), "stop_reason": res.stop_reason,
                                "bank": len(g.bank), "facts": len(g.facts), "terms": len(g.glossary)})
        rec["stop_reason"] = res.stop_reason
        if res.stop_reason != "max_tokens":
            break
        if attempt == 1 and quota > MIN_QUOTA:
            warnings.append(f"{label}model output hit the {max_tokens}-token limit; retrying once with quota "
                            f"{max(MIN_QUOTA, quota // 2)} at {RETRY_EFFORT} effort")
            quota, effort = max(MIN_QUOTA, quota // 2), RETRY_EFFORT
            continue
        rec["status"] = "truncated"
        warnings.append(f"{label}model output hit the {max_tokens}-token limit; the last block was cut off and dropped")
        break
    g = None
    if parts:
        g = parts[0] if len(parts) == 1 else merge_grounded(parts, max(sec.quota, max_questions))
    rec["usage"] = Usage(**{k: sum(a["usage"][k] for a in rec["attempts"]) for k in ("input", "output", "cache_read", "cache_write")}).as_dict()
    rec["spend_usd"] = round(sum(a["spend_usd"] for a in rec["attempts"]), 6)
    rec["bank"], rec["facts"], rec["terms"] = (len(g.bank), len(g.facts), len(g.glossary)) if g else (0, 0, 0)
    return g, rec


async def build_async(
    prep_note: Path, repos: list[Path], langs: list[str], out: Path, max_questions: int, *,
    model: PrepModel, vault: Vault | None, budget_usd: float = 1.0, now: datetime | None = None,
    session_id: str | None = None, voice_path: Path | None = None,
) -> Path:
    prep_note = Path(prep_note).expanduser().resolve()
    repos = [Path(r).expanduser().resolve() for r in repos]
    langs = [c.strip().lower() for c in langs if c.strip()]
    if not langs:
        raise PrepError("at least one language is required")
    warnings: list[str] = []
    now = now or datetime.now(timezone.utc)
    note, commits, handles = _collect(prep_note, repos, vault, warnings)
    book = SourceBook(prep_lines=note.splitlines(), vault=handles, commits=commits)
    # Live nudges (prep/nudges.py): compiled into nudges.jsonl, blanked in what the model sees (numbering kept), never in the pack
    nudges = parse_nudges(book.prep_lines)
    warnings += nudges.warnings
    gen_lines = model_lines(book.prep_lines, nudges)

    header, sections = split_note(model_note(note) if nudges.lines else note, max_questions)
    n_sections = len(sections)
    if n_sections == 1:
        sections[0].quota = max_questions
    spend = _Spend(model.model, budget_usd)
    parts: list[Grounded] = []
    runs: list[dict] = []
    for i, sec in enumerate(sections):
        g_sec, rec = await _run_section(sec, n_sections, header, model=model, book=book, handles=handles, commits=commits,
                                        langs=langs, max_questions=max_questions, spend=spend, first_call=(i == 0),
                                        warnings=warnings, prep_lines=gen_lines)
        runs.append(rec)
        if g_sec is not None:
            parts.append(g_sec)
        if rec["status"] in ("skipped_budget", "retry_skipped_budget"):
            for later in sections[i + 1:]:
                runs.append({"index": later.index, "lines": list(later.span), "chars": later.chars, "quota": later.quota,
                             "attempts": [], "status": "skipped_budget", "usage": Usage().as_dict(), "spend_usd": 0.0,
                             "bank": 0, "facts": 0, "terms": 0})
            warnings.append(f"budget stop: {sum(1 for r in runs if r['status'] == 'skipped_budget')} of {n_sections} sections "
                            f"were not generated; the bank covers only part of the note")
            break
    g = parts[0] if len(parts) == 1 else merge_grounded(parts, max_questions)
    res_usage, res_spend = spend.usage, spend.usd
    stop_reason = "max_tokens" if any(r.get("status") == "truncated" for r in runs) else "end_turn"
    if vault is not None:
        snippets = await asyncio.to_thread(_make_snippets, vault, g.bank, g.glossary, warnings)
    else:
        snippets = []
    try:
        conflicts = apply_conflicts(book, g, snippets)  # marks facts, bank entries and snippets; must run before the pack
    except Exception as e:  # the model calls are already paid for: a failed check must not lose the run
        conflicts = []
        warnings.append(f"conflict check failed ({type(e).__name__}: {e}); the pack has no conflict marks")
    voice = load_voice(voice_path)  # None (no path, no file) leaves the pack exactly as before
    # RC2: the note's prohibitions and OWNER TO CONFIRM facts go into the pack (a note without them changes nothing),
    # its "Fixed positions" bullets become the POSITIONS section, and the "### Q" entries are the last ones the cap may shrink
    # or drop
    rules = do_not_say(book.prep_lines)
    fitted = {}
    for name, cap in ((PACK_FILE, PACK_CAP), (CLASSIC_FILE, CLASSIC_CAP)):
        fitted[name] = _, _, cut = await fit_pack(
            g.facts, g.glossary, g.bank, snippets, model.count_tokens, cap, voice, do_not_say=rules,
            first=heading_entry_ids(g.bank, book.prep_lines), positions=fixed_positions(book.prep_lines))
        if cut["bank_ids"]:
            warnings.append(f"pack cap: {len(cut['bank_ids'])} bank entries are not in the cached pack {name} (the live matchers "
                            f"still have them): {', '.join(cut['bank_ids'])}")
        if cut["bank_shrunk"]:
            warnings.append(f"pack cap: {cut['bank_shrunk']} bank entries are in {name} with their opener and first point only")
    pack, pack_tokens, trimmed = fitted[PACK_FILE]
    classic, classic_tokens, classic_trimmed = fitted[CLASSIC_FILE]

    sid = session_id or f"{now:%Y%m%d-%H%M%S}-" + hashlib.sha256(
        (note + "|" + ",".join(langs) + "|" + ",".join(r.name for r in repos)).encode()
    ).hexdigest()[:8]
    out = Path(out).expanduser()
    out.mkdir(parents=True, exist_ok=True)
    final = out / sid
    n = 2
    while final.exists():
        final = out / f"{sid}-{n}"
        n += 1
    sid = final.name

    stats = {
        **g.stats,
        "bank_entries": len(g.bank), "facts": len(g.facts), "conflicts": len(conflicts), "glossary_terms": len(g.glossary), "snippets": len(snippets),
        "pack_tokens": pack_tokens, "pack_cap": PACK_CAP, "pack_trimmed": trimmed, "do_not_say": len(rules),
        "classic_tokens": classic_tokens, "classic_cap": CLASSIC_CAP, "classic_trimmed": classic_trimmed,
        "vault_records_given": len(handles), "commits_given": len(commits), "stop_reason": stop_reason,
        "sections": n_sections, "sections_run": sum(1 for r in runs if r["attempts"]),
        "prep_note_sha256": hashlib.sha256(note.encode()).hexdigest(),
        **({"voice_sha256": sha256_text(voice)} if voice is not None else {}),
        **({"nudges": len(nudges.records)} if nudges.lines else {}),
    }
    meta = {
        "session_id": sid, "created_at": now.isoformat(timespec="seconds"), "prep_note": str(prep_note),
        "repos": [str(r) for r in repos], "languages": langs, "prep_model": model.model,
        "prep_usage": res_usage.as_dict(), "prep_spend_usd": round(res_spend, 6), "budget_usd": budget_usd,
        "sections": runs,
        "dropped_unsourced_points": g.stats.get("points_dropped_unsourced", 0),
        "warnings": warnings, "stats": stats,
    }

    tmp = out / f".{sid}.tmp"
    if tmp.exists():
        shutil.rmtree(tmp)
    tmp.mkdir()
    try:
        review = render_review(meta, g.bank, g.facts, g.glossary, snippets, g.dropped, warnings, conflicts, nudges=nudges.records)
        for name, content in _session_files(meta, g.bank, g.facts, g.glossary, snippets, pack, classic, review).items():
            (tmp / name).write_text(content, encoding="utf-8")
        write_nudges(tmp, nudges.records)   # nothing without nudges: the folder is exactly as before
        tmp.rename(final)
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    return final


def build(
    prep_note: Path, repos: list[Path], langs: list[str], out: Path, max_questions: int = 80, *,
    model: PrepModel | None = None, vault: Vault | None = None, budget_usd: float = 1.0,
    now: datetime | None = None, session_id: str | None = None, voice_path: Path | None = None,
) -> Path:
    """Build a session folder and return its path. Without `model`, a real client is created from the
    Keychain key (service `verse-anthropic`). `voice_path`: a voice profile (prep/voice.py) whose section is appended
    to the pack when the file exists; None builds the pack without one."""
    from .keychain import read_api_key
    from .model import AnthropicPrepModel

    async def _run() -> Path:
        own = None
        m = model
        if m is None:
            own = m = AnthropicPrepModel(read_api_key(), progress=True)
        try:
            return await build_async(prep_note, repos, langs, out, max_questions, model=m, vault=vault,
                                     budget_usd=budget_usd, now=now, session_id=session_id, voice_path=voice_path)
        finally:
            if own is not None:
                await own.aclose()

    return asyncio.run(_run())


# ------------------------------------------------------------------------------------------------------------ import without a model
# prep/note.py takes the card limits from the runtime, whose prompt module imports this package: it is loaded inside the functions.

NOTE_FILE = "note.md"
CALL_FILE = "call.json"
TRANSCRIPT_FILE = "transcript.jsonl"
LEFT_OUT_KEY = "left_out_topics" # meta.json: the topics he left out, so the next import of the session does not ask again
PACK_FORMAT = 2                  # meta.json `pack_format` of an imported session; a session built by the model has none


@dataclass
class Imported:
    folder: Path
    note: Note
    pack: NotePack               # the live pack
    classic: NotePack            # the short one
    left_out: list[TopicSize]    # the topics he left out of both
    problems: list[Problem]
    call_type: str
    call_from: str               # where the call type came from, for the report


def _read_json(path: Path) -> dict:
    """The object in `path`; {} when it is missing, unreadable or not an object."""
    try:
        obj = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, ValueError):
        return {}
    return obj if isinstance(obj, dict) else {}


def _saved_call_type(folder: Path) -> str | None:
    from .note import CALL_TYPES

    value = _read_json(folder / CALL_FILE).get("call_type")
    return value if value in CALL_TYPES else None


def series_call_type(out: Path, session: str) -> tuple[str, str] | None:
    """(call type, session) of the newest other session of the same series that has one."""
    from .note import series_name

    series = series_name(session)
    if not series or not out.is_dir():
        return None
    found = []
    for d in out.iterdir():
        if d.name != session and d.is_dir() and not d.name.startswith(".") and series_name(d.name) == series and (t := _saved_call_type(d)):
            created = _read_json(d / "meta.json").get("created_at")
            found.append((created if isinstance(created, str) else "", d.name, t))
    if not found:
        return None
    _, name, call_type = max(found)
    return call_type, name


def _free_name(out: Path, sid: str) -> str:
    n = 2
    while (out / f"{sid}-{n}").exists():
        n += 1
    return f"{sid}-{n}"


def session_note(folder: Path) -> Path:
    """The note a prepared session was built from: its own `note.md`, else the file `meta.json` names."""
    own = folder / NOTE_FILE
    if own.is_file():
        return own
    named = _read_json(folder / "meta.json").get("prep_note")
    if isinstance(named, str) and named and Path(named).is_file():
        return Path(named)
    raise PrepError(f"{folder.name} has no note to import again ({named or 'none is named in its meta.json'}); the session was left alone")


def too_long(tokens: int, sizes: list[TopicSize]) -> str:
    """What he reads when the whole note is longer than the live pack may be: by how much, and what each topic takes."""
    rest = max(0, tokens - sum(s.tokens for s in sizes))
    return "\n".join([f"the note is too long for the live model: about {tokens:,} tokens, at most {PACK_CAP:,}",
                      *(f"  {i}. {s.name}: {s.answers} answers, about {s.tokens:,} tokens" for i, s in enumerate(sizes, start=1)),
                      f"  always kept: facts, rules, positions, your questions, your update, terms and style, about {rest:,} tokens"])


def import_note(
    path: Path | None, out: Path, *, call: str | None = None, session_id: str | None = None, from_session: str | None = None,
    lang: str | None = None, voice_path: Path | None = None, whole_pack: bool = False, now: datetime | None = None,
    ask: Callable[[], str] | None = None, leave_out: list[str] | None = None,
    ask_leave_out: Callable[[int, list[TopicSize]], list[str]] | None = None,
) -> Imported:
    """Build a session folder from a note, or build a prepared session again (`from_session`: its name under `out`, with its own
    note unless `path` gives another). Everything is decided before the first write, so an error leaves nothing behind.

    The call type comes from `call`, else the note, else the session's own `call.json`, else the last session of the same series, else
    `ask()`. Without any of them the import stops.

    `pack.md` holds the whole note. Nothing is cut from it that he did not name: when the note is longer than PACK_CAP, the topics to leave
    out come from `leave_out` and from the last import of this session, together, then from `ask_leave_out(tokens, topics)`, whose empty
    answer keeps everything. Without an answer the import stops. `whole_pack` keeps everything without asking. A note that fits gets back
    every topic that `leave_out` does not name."""
    from .note import (CALL_TYPES, bank_records, check_note, fact_records, read_note, render_note_pack, report_lines, session_name,
                       term_records, topic_sizes, without_topics)

    out = Path(out).expanduser()
    now = now or datetime.now(timezone.utc)
    for name in (session_id, from_session):
        if name is not None and not re.fullmatch(r"[^\W_][\w.-]*", name):
            raise PrepError(f"not a session name: {name!r} (letters, digits, '-', '_' and '.')")
    if from_session is not None:
        if not (out / from_session).is_dir():
            raise PrepError(f"no session {from_session} in {out}")
        path = path or session_note(out / from_session)
    if path is None:
        raise PrepError("give a note, or a prepared session to import again")
    path = Path(path).expanduser().resolve()
    note = read_note(path)
    if not note.title:
        raise PrepError("the note has no title: its first line must be `# <title>`")
    if lang:
        note.language = lang

    sid = from_session or session_id or session_name(note, f"{now.astimezone():%Y-%m-%d}")
    final = out / sid
    old_meta = _read_json(final / "meta.json")
    if (final / TRANSCRIPT_FILE).exists():
        raise PrepError(f"{sid} already has a transcript, so it stays as it is. For a new session add: --session-id {_free_name(out, sid)}")
    if final.exists() and from_session is None and old_meta.get("prep_note") != str(path):
        raise PrepError(f"{sid} exists and was not made from this note. For a new session add: --session-id {_free_name(out, sid)}; "
                        f"to replace what is prepared there: --from-session {sid}")
    text = "\n".join(note.lines) + "\n"
    own_note = path == (final / NOTE_FILE).resolve()
    # the version of the file outside the session that was imported last; what differs from it in the session's note.md is his edit
    file_sha = old_meta.get("prep_note_file_sha256") if own_note else sha256_text(text)
    if from_session is None and (final / NOTE_FILE).is_file():
        kept = sha256_text("\n".join(read_note(final / NOTE_FILE).lines) + "\n")
        if kept not in (file_sha, old_meta.get("prep_note_file_sha256")):
            raise PrepError(f"{final / NOTE_FILE} was edited after the import, and this import would overwrite the edits. To use the edited "
                            f"note: --from-session {sid} without a file; to replace it with this file: give both the file and --from-session {sid}")

    call_file = final / CALL_FILE
    directives = _read_json(call_file)
    if call_file.exists() and not directives and call_file.read_text(encoding="utf-8", errors="replace").strip() not in ("", "{}"):
        raise PrepError(f"{call_file} is not a JSON object; correct or remove it first")
    if call:
        call_type, call_from = call, "given"
    elif note.call_type:
        call_type, call_from = note.call_type, "from the note"
    elif saved := _saved_call_type(final):
        call_type, call_from = saved, "as before"
    elif last := series_call_type(out, sid):
        call_type, call_from = last[0], f"as in {last[1]}"
    else:
        call_type, call_from = (ask().strip().lower() if ask else ""), "your answer"
    if call_type not in CALL_TYPES:
        raise PrepError(f"the call type is missing, nothing was written. Add a line `Call: {' | '.join(CALL_TYPES)}` under the title, or "
                        f"--call {'|'.join(CALL_TYPES)}")

    voice = load_voice(voice_path)
    sizes = topic_sizes(note)

    def without(names: list[str]) -> tuple[Note, NotePack]:
        kept = without_topics(note, names)
        return kept, render_note_pack(kept, None, voice)

    names = list(leave_out or [])
    kept, pack = without(names)           # also says so when a name is wrong
    before = old_meta.get(LEFT_OUT_KEY)
    if isinstance(before, list) and not whole_pack and without([])[1].tokens > PACK_CAP:
        names += [s.name for s in sizes if s.name in before]
        kept, pack = without(names)
    while not whole_pack and pack.tokens > PACK_CAP:
        if ask_leave_out is None:
            in_pack = {s.name for s in topic_sizes(kept)}
            out_already = [s.name for s in sizes if s.name not in in_pack]
            again = " ".join(f'--leave-out "{n}"' for n in [*out_already, "TOPIC"])
            raise PrepError(f"{too_long(pack.tokens, topic_sizes(kept))}\n"
                            + (f"  already left out: {'; '.join(out_already)}\n" if out_already else "")
                            + f"Nothing was written. Import it again with {again} (repeat it for more topics), or with --whole-pack to keep everything")
        more = ask_leave_out(pack.tokens, topic_sizes(kept))
        if not more:
            break
        names += more
        kept, pack = without(names)
    still = {s.name for s in topic_sizes(kept)}
    left_out = [s for s in sizes if s.name not in still]
    classic = render_note_pack(kept, CLASSIC_CAP, voice)
    problems = check_note(note)
    bank, facts, terms = bank_records(note), fact_records(note), term_records(note)
    warnings = [f"L{p.line}: {p.text}" for p in note.problems] + list(note.nudges.warnings)
    if pack.tokens > PACK_CAP:
        warnings.append(f"the pack has about {pack.tokens} tokens, more than the {PACK_CAP} that were tried: you kept everything")
    if classic.left_out:
        warnings.append(f"the pack for Classic answers holds {CLASSIC_CAP} tokens: {len(classic.entries_out)} answers are not in it and "
                        f"{len(classic.left_out) - len(classic.entries_out)} other parts are shortened or left out (listed in review.md)")
    if classic.tokens > CLASSIC_CAP:
        warnings.append(f"the pack for Classic answers has about {classic.tokens} tokens, more than {CLASSIC_CAP}: facts, rules, positions, "
                        "your questions and your update are never cut")
    meta = {
        "session_id": sid, "created_at": now.isoformat(timespec="seconds"), "prep_note": old_meta.get("prep_note", str(path)) if own_note else str(path),
        "prep_note_file_sha256": file_sha,
        "repos": [], "languages": [note.language], "prep_model": None, "prep_usage": Usage().as_dict(), "prep_spend_usd": 0, "budget_usd": 0,
        "sections": [], "dropped_unsourced_points": 0, "warnings": warnings, "pack_format": PACK_FORMAT,
        **({LEFT_OUT_KEY: [s.name for s in left_out]} if left_out else {}),
        "stats": {
            "bank_entries": len(bank), "facts": len(note.facts), "conflicts": 0, "glossary_terms": len(terms), "snippets": 0,
            "pack_tokens": pack.tokens, "pack_tokens_estimated": True, "pack_cap": PACK_CAP,
            "pack_trimmed": _trimmed(note, pack), "do_not_say": len(note.never_say),
            "classic_tokens": classic.tokens, "classic_cap": CLASSIC_CAP, "classic_trimmed": _trimmed(note, classic),
            "question_blocks": note.q_blocks, "prep_note_sha256": sha256_text(text),
            **({"voice_sha256": sha256_text(voice)} if voice is not None else {}),
            **({"nudges": len(note.nudges.records)} if note.nudges.lines else {}),
        },
    }
    review = render_review(meta, bank, facts, terms, [], [], warnings, nudges=note.nudges.records, check=report_lines(note, problems),
                           left_out=[f"L{s.line}: the topic \"{s.name}\" with {s.answers} answers is left out, as you chose" for s in left_out],
                           shortened=classic.left_out)
    files = _session_files(meta, bank, facts, terms, [], pack.text, classic.text, review)
    files[NOTE_FILE] = text
    files[CALL_FILE] = _json({**directives, "call_type": call_type})
    if note.nudges.records:
        files[NUDGES_FILE] = render_jsonl(note.nudges.records)
    _write_import(final, files)
    return Imported(final, note, pack, classic, left_out, problems, call_type, call_from)


def _trimmed(note: Note, pack: NotePack) -> dict:
    """The answers of the note that a pack does not hold."""
    ids = [e.id for e in note.entries if f"[{e.id}] Q: " not in pack.text]
    return {"bank": len(ids), "bank_ids": ids}


def _write_import(final: Path, files: dict[str, str]) -> None:
    """Writes a new folder in one step. In a folder that exists each file is replaced whole and the rest of the folder stays."""
    final.parent.mkdir(parents=True, exist_ok=True)
    tmp = final.with_name(f".{final.name}.tmp")
    if tmp.exists():
        shutil.rmtree(tmp)
    tmp.mkdir()
    try:
        for name, content in files.items():
            (tmp / name).write_text(content, encoding="utf-8")
        if final.exists():
            for name in files:
                os.replace(tmp / name, final / name)
            if NUDGES_FILE not in files:
                (final / NUDGES_FILE).unlink(missing_ok=True)      # compiled from the earlier version of the note
            tmp.rmdir()
        else:
            tmp.rename(final)
    except BaseException:
        shutil.rmtree(tmp, ignore_errors=True)
        raise
