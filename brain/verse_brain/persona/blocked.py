"""Which imported persona entries may be used at all: a record that rests on a vault folder the owner profile forbids is not
read, sent or compiled. Every reader of seed entries goes through `PersonaStore.seeds`, which applies this."""

from __future__ import annotations

import json

from ..prep.vault import VaultError, blocked_names, blocked_source
from .store import PersonaError


def vault_blocked():
    """`ref -> bool`: a record's `vault:` ref lies in a folder the owner profile forbids. Fails closed: a profile that cannot be
    read, or that is not the one this process started with, says nothing about what is forbidden, so it raises."""
    from ..owner import OWNER, load_owner, owner_file

    try:
        ok = isinstance(json.loads(owner_file().read_text(encoding="utf-8")), dict)
    except (OSError, ValueError):
        ok = False
    now = load_owner()
    if not ok or (now.forbidden_vault_folders, now.private_project_folders, now.projects_folder) != (
            OWNER.forbidden_vault_folders, OWNER.private_project_folders, OWNER.projects_folder):
        raise PersonaError("the owner profile cannot be read: which vault folders are forbidden is not known")
    try:
        forbidden, private = blocked_names()
    except VaultError as e:
        raise PersonaError(str(e)) from None
    return lambda ref: (str(ref or "").startswith("vault:")
                        and blocked_source(str(ref).removeprefix("vault:"), forbidden, private))


def _refs(rec: dict) -> list[str]:
    return [str(s.get("ref", "")) for s in rec.get("sources") or [] if isinstance(s, dict)] + [str(rec.get("ref", ""))]


def without_blocked(rec: dict, blocked) -> dict | None:
    """The record without its sources in forbidden vault folders; None when it rests on nothing else."""
    if blocked(rec.get("ref")):
        return None
    srcs = rec.get("sources")
    if not srcs:
        return rec
    keep = [s for s in srcs if not (isinstance(s, dict) and blocked(s.get("ref")))]
    return {**rec, "sources": keep} if keep else None


def seeds_blocked(seeds: list[dict]):
    """`vault_blocked()` when an imported entry names a vault file; without one the owner profile is not needed."""
    named = any(r.startswith("vault:") for e in seeds for r in _refs(e.get("data") or {}))
    return vault_blocked() if named else lambda ref: False
