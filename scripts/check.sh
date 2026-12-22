#!/bin/bash
# Checks a change: runs the direct tests of the files you name, then one fake call from start to summary (no network, no key).
#
#   scripts/check.sh FILE...          source files, test files, or both
#   scripts/check.sh --list FILE...   only show which tests belong to them
#
# The direct tests of a file are the test files named after it (OverlayModel.swift: OverlayModelTests.swift; runtime/me.py:
# test_runtime_me.py). When there are none, they are the test files that use a type it declares, or that import the module.
# A test file stands for itself. A framework that should have run tests and ran none is a failure: a filter that matches nothing
# exits green by itself.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHON="$REPO/brain/.venv/bin/python"

die() { echo "check: $*" >&2; exit 1; }

LIST=0
if [ "${1:-}" = --list ]; then LIST=1; shift; fi
[ $# -gt 0 ] || { sed -n '4,5p' "$0" | sed 's/^# *//' >&2; exit 2; }

# ---------------------------------------------------------------- which tests

# Prints one line per item: "swift FILTER", "count FRAMEWORK N", "python FILE", "show TEXT".
PLAN="$(python3 - "$REPO" "$PWD" "$@" <<'PY'
import re, sys
from pathlib import Path

repo, cwd, files = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:]
swift_tests = sorted((repo / "app/Tests").glob("*/**/*.swift"))
python_tests = sorted([*(repo / "brain/tests").glob("test_*.py"), *(repo / "eval/tests").glob("test_*.py")])
DECLARED = re.compile(r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|final|open|indirect|nonisolated)\s+)*(?:class|struct|enum|actor|protocol)\s+(\w+)",
                      re.M)


def using(names, tests):
    found = re.compile(r"\b(?:%s)\b" % "|".join(map(re.escape, names))) if names else None
    return [t for t in tests if found and found.search(t.read_text())]


def named(pattern, tests):
    return [t for t in tests if re.fullmatch(pattern, t.name)]


def direct_tests(path):
    rel = path.relative_to(repo)
    if path in python_tests:
        return [path]
    if path.suffix == ".swift":
        if path in swift_tests and swift_names(path)[0]:
            return [path]
        return (named(re.escape(path.stem) + r"([A-Z]\w*)?Tests\.swift", swift_tests)
                or [t for t in using(DECLARED.findall(path.read_text()), swift_tests) if t != path])
    if path.suffix == ".xcstrings":
        return named(r"(L10n|LocalizationLint)Tests\.swift", swift_tests)
    if path.suffix == ".sh":
        return named(rf"test_{re.escape(path.stem.replace('-', '_'))}_script\.py", python_tests)
    if path.suffix == ".py":
        package = path.parent.name
        by_name = [t for t in named(rf"test_({package}_)?{re.escape(path.stem)}(_\w+)?\.py", python_tests)
                   if rel.parts[0] == t.relative_to(repo).parts[0]]
        # `from verse_brain.runtime.lines import x`, `from verse_brain.runtime import lines`, `import lines` (eval).
        parent = ".".join(rel.with_suffix("").parts[1:-1])
        dotted = f"{parent}.{path.stem}" if parent else path.stem
        imports = re.compile(rf"^\s*(?:from {re.escape(dotted)} import|import {re.escape(dotted)}\b"
                             + (rf"|from {re.escape(parent)} import [^#\n]*\b{re.escape(path.stem)}\b" if parent else "") + ")", re.M)
        return by_name or [t for t in python_tests if imports.search(t.read_text())]
    return []


def swift_names(path):
    """The filters for the tests of one file, and how many test functions it has in each framework."""
    target, text = path.relative_to(repo / "app/Tests").parts[0], path.read_text()
    filters, xctest, testing, owner = [], 0, 0, None
    attribute = False
    for line in text.splitlines():
        code = line.split("//")[0]
        if line[:1] not in ("", " ", "}", ")") and (m := re.search(r"\b(?:class|struct|enum|actor|extension)\s+(\w+)", code)):
            owner = m[1]
        elif line.startswith("}"):
            owner = None
        attribute = attribute or bool(re.search(r"@Test\b", code))
        if m := re.search(r"\bfunc\s+(\w+)", code):
            if attribute:
                testing += 1
                filters.append(rf"{target}\.{owner}/" if owner else rf"{target}\.{m[1]}\(")
            elif owner and m[1].startswith("test") and "private" not in code and re.search(r"func\s+\w+\(\)", code):
                xctest += 1
                filters.append(rf"{target}\.{owner}/")
            attribute = False
    return sorted(set(filters)), xctest, testing


chosen = {}
for name in files:
    path = (cwd / name).resolve()
    if not path.is_file():
        # Deleted files have no tests of their own; a mistyped name must not look like a green check.
        sys.exit(f"check: no such file: {name}")
    if not path.is_relative_to(repo):
        sys.exit(f"check: not in this checkout: {name}")
    tests = direct_tests(path)
    for t in tests:
        chosen[t] = True
    print("show", f"{path.relative_to(repo)}: {', '.join(t.name for t in tests) or 'no direct tests'}")

totals = [0, 0]
for t in chosen:
    if t.suffix == ".py":
        print("python", t)
        continue
    filters, xctest, testing = swift_names(t)
    totals = [totals[0] + xctest, totals[1] + testing]
    for f in filters:
        print("swift", f)
print("count", *totals)
PY
)" || exit 1

echo "$PLAN" | sed -n 's/^show /  /p'
[ "$LIST" = 0 ] || exit 0

SWIFT="$(echo "$PLAN" | sed -n 's/^swift //p' | paste -sd '|' -)"
PYTHON_FILES=()
while IFS= read -r f; do [ -z "$f" ] || PYTHON_FILES+=("$f"); done < <(echo "$PLAN" | sed -n 's/^python //p')
read -r _ XCTESTS TESTINGS < <(echo "$PLAN" | grep '^count ')

WORK="$(mktemp -d "${TMPDIR:-/tmp}/verse-check.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# ---------------------------------------------------------------- Swift

if [ -n "$SWIFT" ]; then
  echo "check: swift test, $((XCTESTS + TESTINGS)) test functions"
  code=0
  # Without this the tests would take the user's own name and notes heading from owner.json: the class that sets it for a whole
  # run (OwnerPin.swift) is not loaded when a filter leaves it out.
  echo '{}' >"$WORK/owner.json"
  (cd "$REPO/app" && VERSE_OWNER_FILE="$WORK/owner.json" swift test --filter "$SWIFT") >"$WORK/swift.log" 2>&1 || code=$?
  # Every test target runs in a process of its own and prints its own totals, most of them 0.
  ran_xctest="$(grep -cE "^Test Case '.*' (passed|failed|skipped) " "$WORK/swift.log" || true)"
  ran_testing=0
  for n in $(sed -nE 's/^.*Test run with ([0-9]+) tests? .*$/\1/p' "$WORK/swift.log"); do ran_testing=$((ran_testing + n)); done
  if [ "$code" != 0 ]; then
    grep -E 'error:|Fatal error|✘|recorded an issue' "$WORK/swift.log" | head -40 >&2 || tail -40 "$WORK/swift.log" >&2
    die "the Swift tests failed (exit $code, ran $ran_xctest XCTest and $ran_testing Swift Testing)"
  fi
  [ "$XCTESTS" = 0 ] || [ "$ran_xctest" -gt 0 ] || die "0 of $XCTESTS XCTest tests ran"
  [ "$TESTINGS" = 0 ] || [ "$ran_testing" -gt 0 ] || die "0 of $TESTINGS Swift Testing tests ran"
  echo "check: Swift passed, ran $ran_xctest XCTest and $ran_testing Swift Testing"
fi

# ---------------------------------------------------------------- Python

[ -x "$PYTHON" ] || die "no Python environment at $PYTHON"

# pytest itself fails when a file has no tests (exit 5).
if [ ${#PYTHON_FILES[@]} -gt 0 ]; then
  (cd "$REPO/brain" && "$PYTHON" -m pytest "${PYTHON_FILES[@]}") >"$WORK/python.log" 2>&1 \
    || { tail -40 "$WORK/python.log" >&2; die "the Python tests failed"; }
  echo "check: Python passed, $(tail -1 "$WORK/python.log")"
fi

# ---------------------------------------------------------------- one fake call

mkdir "$WORK/session"
printf '# Check\n\nThe team ships every Thursday.\n' >"$WORK/session/pack.md"
# HOME is the temporary folder, so the brain finds no profile, key or settings of the user.
printf '%s\n' "{\"type\": \"start\", \"session_dir\": \"$WORK/session\", \"lang\": \"en\"}" \
  "{\"type\": \"turn\", \"turn_id\": \"t1\", \"speaker\": \"remote\", \"text\": \"How often does your team ship a new version?\", \"addressee\": \"me\", \"kind\": \"question\", \"t_audio_end\": $(date +%s)}" \
  '{"type": "control", "action": "stop"}' \
  | (cd "$REPO/brain" && env -i PATH="$PATH" HOME="$WORK" "$PYTHON" -u -m verse_brain.runtime --fake) >"$WORK/call.jsonl" 2>"$WORK/call.err" \
  || { tail -20 "$WORK/call.err" >&2; die "the fake call failed"; }
python3 - "$WORK" <<'PY' || die "the fake call did not get from start to summary"
import json, sys
from pathlib import Path

work = Path(sys.argv[1])
events = [json.loads(line) for line in (work / "call.jsonl").read_text().splitlines()]
steps = {
    "ready": any(e.get("type") == "status" and e.get("state") == "ready" for e in events),
    "an answer": any(e.get("type") in ("delta", "card") and e.get("turn_id") == "t1" for e in events),
    "the final summary": any(e.get("type") == "summary" and e.get("final") for e in events),
    "summary.md": (work / "session/summary.md").is_file(),
}
if missing := [name for name, seen in steps.items() if not seen]:
    sys.exit("check: missing: " + ", ".join(missing))
PY
echo "check: fake call passed, from start to summary"
