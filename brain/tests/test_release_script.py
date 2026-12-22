"""app/scripts/release.sh and bundle-app.sh: what they refuse, and what they record. Each test has its own releases folder and
applications folder; nothing is installed and no Swift build runs. Building a real pair is a manual check: `release.sh --build`."""

from __future__ import annotations

import json
import os
import plistlib
import shutil
import subprocess
import sys
from datetime import datetime, timedelta
from pathlib import Path

import pytest

SCRIPTS = Path(__file__).resolve().parents[2] / "app" / "scripts"

pytestmark = pytest.mark.skipif(sys.platform != "darwin", reason="macOS tools")


@pytest.fixture
def env(tmp_path):
    (tmp_path / "releases").mkdir()
    (tmp_path / "applications").mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith(("VERSE_", "GIT_"))}
    return env | {"VERSE_RELEASES_DIR": str(tmp_path / "releases"), "VERSE_APPLICATIONS_DIR": str(tmp_path / "applications")}


def run(env, *args, script=SCRIPTS / "release.sh"):
    return subprocess.run([str(script), *args], env=env, capture_output=True, text=True, timeout=60)


def call(env, code):
    """Runs shell code with the script's functions loaded."""
    return subprocess.run(["/bin/bash", "-c", f'source "{SCRIPTS / "release.sh"}"; {code}'], env=env, capture_output=True, text=True,
                          timeout=60)


def make_release(env, sha, **fields):
    folder = Path(env["VERSE_RELEASES_DIR"]) / sha
    folder.mkdir()
    data = {"sha": sha, "built_at": "2026-01-01T10:00:00", "protocol": None, "proven": False, "subject": f"Change {sha}"} | fields
    (folder / "RELEASE.json").write_text(json.dumps(data))
    return folder


def read_release(env, sha):
    return json.loads((Path(env["VERSE_RELEASES_DIR"]) / sha / "RELEASE.json").read_text())


def set_installed(env, sha):
    contents = Path(env["VERSE_APPLICATIONS_DIR"]) / "Verse.app" / "Contents"
    contents.mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({"VerseRelease": sha}))


@pytest.fixture
def repo(tmp_path):
    """A small repository with the scripts and the folders that a build looks at."""
    root = tmp_path / "repo"
    for name in ("brain/verse_brain/__init__.py", "brain/pyproject.toml", "brain/uv.lock", "app/Package.swift", "app/Package.resolved",
                 "app/Sources/Main.swift", "app/Resources/icon.txt", "app/Tests/Some.swift"):
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text("one\n")
    shutil.copytree(SCRIPTS, root / "app" / "scripts")
    git(root, "init", "-q")
    commit(root)
    return root


def git(root, *args):
    return subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                           *args], check=True, capture_output=True, text=True).stdout.strip()


def commit(root):
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "change")
    return git(root, "rev-parse", "HEAD")


# ---------------------------------------------------------------- build
@pytest.mark.parametrize("path", ["brain/pyproject.toml", "app/Sources/Main.swift", "brain/verse_brain/new.py", "app/Sources/New.swift"])
def test_build_refuses_what_is_not_committed(env, repo, path):
    (repo / path).write_text("two\n")
    p = run(env, "--build", script=repo / "app/scripts/release.sh")
    assert p.returncode == 1 and "commit these files first" in p.stderr and path in p.stderr
    assert list(Path(env["VERSE_RELEASES_DIR"]).iterdir()) == []


def test_only_app_changes_need_a_new_app(env, repo):
    def inputs(sha):
        code = f'source "{repo / "app/scripts/release.sh"}"; app_inputs {sha}'
        return subprocess.run(["/bin/bash", "-c", code], env=env, check=True, capture_output=True, text=True).stdout.strip()

    first = git(repo, "rev-parse", "HEAD")
    (repo / "brain/verse_brain/__init__.py").write_text("two\n")
    (repo / "app/Tests/Some.swift").write_text("two\n")
    brain_only = commit(repo)
    (repo / "app/Sources/Main.swift").write_text("two\n")
    app_too = commit(repo)
    assert inputs(first) == inputs(brain_only) != inputs(app_too)
    folder = make_release(env, "aaaaaaa", app_inputs=inputs(first))
    assert call(env, f"app_to_reuse {inputs(brain_only)}").stdout.strip() == str(folder / "Verse.app")
    assert call(env, f"app_to_reuse {inputs(app_too)}").stdout.strip() == ""


def test_bundle_refuses_a_brain_in_a_checkout(env, repo):
    p = run(env, script=repo / "app/scripts/bundle-app.sh")
    assert p.returncode == 1 and "is in a git checkout" in p.stderr and "--dev" in p.stderr


# ---------------------------------------------------------------- install rules
@pytest.mark.parametrize("hours, message", [(None, ""), (25, ""), (23, "less than 24 hours"), (-1, "is over")])
def test_nothing_is_installed_in_the_day_before_an_important_call(env, hours, message):
    when = "none" if hours is None else (datetime.now() + timedelta(hours=hours)).strftime("%Y-%m-%d %H:%M")
    p = call(env, f'check_freeze "{when}"')
    assert p.returncode == (1 if message else 0) and message in p.stderr


def test_the_day_before_rule_needs_a_real_date(env):
    p = call(env, 'check_freeze "tomorrow"')
    assert p.returncode == 1 and "YYYY-MM-DD HH:MM" in p.stderr


def test_a_running_brain_blocks_the_swap(env):
    # The words are arguments of a process that only sleeps: the check looks at command lines.
    p = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", "-m", "verse_brain.runtime"])
    try:
        r = call(env, "refuse_during_call")
        assert r.returncode == 1 and str(p.pid) in r.stderr
    finally:
        p.kill()
        p.wait()


def test_back_goes_only_to_a_pair_that_was_installed(env):
    assert "no previous release" in run(env, "--back").stderr
    make_release(env, "aaaaaaa")
    p = run(env, "--back", "aaaaaaa")
    assert p.returncode == 1 and "never installed" in p.stderr


def test_an_unfinished_build_is_not_a_release(env):
    (Path(env["VERSE_RELEASES_DIR"]) / "bbbbbbb").mkdir()
    p = run(env, "--proven", "bbbbbbb")
    assert p.returncode == 1 and "no finished release" in p.stderr
    assert run(env, "--proven", "../x").returncode == 1


# ---------------------------------------------------------------- records
def test_proven_marks_the_installed_pair(env):
    make_release(env, "aaaaaaa", installed_at="2026-01-01T20:00:00")
    set_installed(env, "aaaaaaa")
    assert run(env, "--proven").returncode == 0
    data = read_release(env, "aaaaaaa")
    assert data["proven"] is True and data["proven_at"] and data["subject"] == "Change aaaaaaa"


def test_list_names_what_is_kept_and_what_is_not_needed(env):
    installed = {"installed_at": "2026-02-01T20:00:00"}
    make_release(env, "1111111", built_at="2026-01-01T10:00:00", proven=True, proven_at="2026-01-02T10:00:00", **installed)
    make_release(env, "2222222", built_at="2026-01-03T10:00:00", **installed)
    make_release(env, "3333333", built_at="2026-01-04T10:00:00", **installed)
    make_release(env, "4444444", built_at="2026-01-05T10:00:00", **installed)
    make_release(env, "5555555", built_at="2026-01-06T10:00:00")
    (Path(env["VERSE_RELEASES_DIR"]) / "6666666").mkdir()
    (Path(env["VERSE_RELEASES_DIR"]) / "previous").write_text("3333333\n")
    set_installed(env, "4444444")
    p = run(env, "--list")
    rows = {line.split()[0]: line for line in p.stdout.splitlines()}
    assert list(rows) == ["5555555", "4444444", "3333333", "2222222", "1111111", "6666666"]
    assert "[installed]" in rows["4444444"] and "[previous]" in rows["3333333"] and "[proven]" in rows["1111111"]
    assert "[no longer needed]" in rows["2222222"] and "[" not in rows["5555555"] and "unfinished" in rows["6666666"]


def test_a_number_as_a_commit_stays_text(env):
    """A short commit can be digits only; read as a number it would lose zeros and no longer name its folder."""
    folder = make_release(env, "0012345")
    assert call(env, f'json_set "{folder}/RELEASE.json" sha 0012345 protocol 3 proven true').returncode == 0
    data = read_release(env, "0012345")
    assert data["sha"] == "0012345" and data["protocol"] == 3 and data["proven"] is True
