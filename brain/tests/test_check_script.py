"""scripts/check.sh: which tests it picks for a file, and that a run without tests is a failure. Each test has its own small
repository; no Swift build runs (`swift` is a stand-in that prints what the real one prints)."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "check.sh"

pytestmark = pytest.mark.skipif(sys.platform != "darwin", reason="macOS tools")

FILES = {
    "app/Sources/UI/Panel.swift": "public struct Panel {\n    enum Inner {}\n}\n",
    "app/Sources/UI/Store.swift": "final class Store {\n    struct Panel2 {}\n}\n",
    "app/Sources/UI/Plain.swift": "func nothing() {}\n",
    "app/Tests/UITests/PanelTests.swift": "final class PanelTests: XCTestCase {\n    func testOpens() {}\n}\n",
    "app/Tests/UITests/FreeTests.swift": "@Test func storesOnce() { _ = Store() }\n",
    "brain/verse_brain/runtime/me.py": "",
    "brain/verse_brain/runtime/lines.py": "",
    "brain/tests/test_runtime_me.py": "",
    "brain/tests/test_runtime_memory.py": "",
    "brain/tests/test_other.py": "from verse_brain.runtime import kind, lines\n",
}


@pytest.fixture
def repo(tmp_path):
    for name, text in FILES.items():
        (tmp_path / name).parent.mkdir(parents=True, exist_ok=True)
        (tmp_path / name).write_text(text)
    (tmp_path / "scripts").mkdir()
    shutil.copy(SCRIPT, tmp_path / "scripts")
    return tmp_path


def check(repo, *args, swift_prints=""):
    """Runs the script. The stand-in for `swift` prints `swift_prints`, ends with 0 and keeps its arguments in swift-args."""
    tools = repo / "tools"
    tools.mkdir(exist_ok=True)
    (repo / "swift-output").write_text(swift_prints)
    (tools / "swift").write_text(f'#!/bin/bash\necho "$@" >"{repo}/swift-args"\ncat "{repo}/swift-output"\n')
    (tools / "swift").chmod(0o755)
    env = os.environ | {"PATH": f"{tools}:{os.environ['PATH']}"}
    return subprocess.run([str(repo / "scripts/check.sh"), *args], cwd=repo, env=env, capture_output=True, text=True, timeout=60)


@pytest.mark.parametrize("path, tests", [
    ("app/Sources/UI/Panel.swift", "PanelTests.swift"),
    ("app/Sources/UI/Store.swift", "FreeTests.swift"),
    ("app/Sources/UI/Plain.swift", "no direct tests"),
    ("app/Tests/UITests/PanelTests.swift", "PanelTests.swift"),
    ("brain/verse_brain/runtime/me.py", "test_runtime_me.py"),
    ("brain/verse_brain/runtime/lines.py", "test_other.py"),
])
def test_the_direct_tests_of_a_file(repo, path, tests):
    done = check(repo, "--list", path)
    assert (done.returncode, done.stdout.strip()) == (0, f"{path}: {tests}")


def test_a_mistyped_name_is_an_error(repo):
    done = check(repo, "app/Sources/UI/Panle.swift")
    assert done.returncode == 1 and "no such file" in done.stderr


def test_a_swift_run_without_tests_fails_although_swift_ends_well(repo):
    done = check(repo, "app/Sources/UI/Panel.swift", swift_prints="\t Executed 0 tests, with 0 failures\n")
    assert done.returncode == 1
    assert "0 of 1 XCTest tests ran" in done.stderr


def test_the_totals_of_all_test_targets_count(repo):
    out = """Test Case '-[UITests.PanelTests testOpens]' passed (0.010 seconds).
\t Executed 1 test, with 0 failures
\t Executed 0 tests, with 0 failures
✔ Test run with 1 test in 0 suites passed after 0.001 seconds.
✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.
"""
    done = check(repo, "app/Sources/UI/Panel.swift", "app/Sources/UI/Store.swift", swift_prints=out)
    assert "ran 1 XCTest and 1 Swift Testing" in done.stdout
    assert (repo / "swift-args").read_text().strip() == r"test --filter UITests\.PanelTests/|UITests\.storesOnce\("
