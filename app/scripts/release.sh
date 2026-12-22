#!/bin/bash
# Builds and installs Verse as a pair: the app and the brain it runs, both from one commit.
#
#   app/scripts/release.sh --build                                     make a pair from the current commit
#   app/scripts/release.sh --install [<sha>] --next-important <when>   install a pair (the newest one without <sha>)
#   app/scripts/release.sh --back [<sha>]                              return to the previous pair (or an older one that was installed)
#   app/scripts/release.sh --proven [<sha>]                            mark the installed pair as proven in a real call
#   app/scripts/release.sh --list                                      show all pairs
#
# <when> is the next call that must not go wrong, "YYYY-MM-DD HH:MM", or none. Nothing is installed in the 24 hours before it.
#
# A pair is ~/Library/Application Support/Verse/releases/<sha>/ with brain/ (code and its own Python environment), Verse.app and
# RELEASE.json, which is written last: a folder without it is an unfinished build. The app's Info.plist names its own brain/ by
# full path, so app and brain always change together and an edit in the checkout never reaches the installed app.
# No pair is ever deleted here; --list says which ones are no longer needed.
#
# Environment overrides (for tests):
#   VERSE_RELEASES_DIR       where the pairs are kept
#   VERSE_APPLICATIONS_DIR   where Verse.app is installed; the app is opened after an install only when this is /Applications
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(cd "$APP_DIR/.." && pwd)"
RELEASES="${VERSE_RELEASES_DIR:-$HOME/Library/Application Support/Verse/releases}"
APPLICATIONS="${VERSE_APPLICATIONS_DIR:-/Applications}"
INSTALLED="$APPLICATIONS/Verse.app"
# Fixed, so that a newer Python on this Mac does not get into a release unnoticed.
PYTHON_VERSION=3.14

say() { echo "release: $*"; }
die() { echo "release: $*" >&2; exit 1; }
usage() { sed -n '4,10p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# ---------------------------------------------------------------- RELEASE.json

# json_get FILE KEY: the value, empty when it is missing or null.
json_get() {
  python3 -c 'import json, sys
v = json.load(open(sys.argv[1])).get(sys.argv[2])
print("" if v is None else str(v).lower() if isinstance(v, bool) else v)' "$1" "$2"
}

# json_set FILE KEY VALUE...: values are JSON, or plain text when they are not valid JSON. Creates the file.
json_set() {
  python3 -c 'import json, os, sys
path, rest = sys.argv[1], sys.argv[2:]
data = json.load(open(path)) if os.path.exists(path) else {}
for key, value in zip(rest[::2], rest[1::2]):
    try:
        data[key] = json.loads(value) if value in ("true", "false", "null") or key == "protocol" else value
    except ValueError:
        data[key] = value
with open(path + ".new", "w") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.replace(path + ".new", path)' "$@"
}

now() { date '+%Y-%m-%dT%H:%M:%S'; }

require_release() {
  case "$1" in ""|*[!0-9a-f]*) die "not a release: '$1' (see --list)" ;; esac
  [ -f "$RELEASES/$1/RELEASE.json" ] || die "there is no finished release $1 (see --list)"
}

# newest_release: the finished pair that was built last.
newest_release() {
  local f best="" best_at="" at
  for f in "$RELEASES"/*/RELEASE.json; do
    [ -f "$f" ] || continue
    at="$(json_get "$f" built_at)"
    if [[ "$at" > "$best_at" ]]; then best="$(basename "$(dirname "$f")")"; best_at="$at"; fi
  done
  echo "$best"
}

# installed_release: the commit of the installed app, empty when it is not from a release.
installed_release() { plutil -extract VerseRelease raw "$INSTALLED/Contents/Info.plist" 2>/dev/null || true; }

# ---------------------------------------------------------------- build

# changes_since COMMIT PATH...: what would make a build of COMMIT something else than COMMIT: modified tracked files under the
# paths, and new files where the build would pick them up (or where somebody forgot to commit them).
changes_since() {
  local sha="$1"; shift
  git -C "$REPO_DIR" diff --name-only "$sha" -- "$@" || return 1
  git -C "$REPO_DIR" ls-files --others --exclude-standard -- brain/verse_brain app/Sources app/Resources
}

# app_inputs COMMIT: a fingerprint of everything that decides what the app binary and its resources are. Equal = no Swift build.
app_inputs() {
  git -C "$REPO_DIR" ls-tree "$1" app/Package.swift app/Package.resolved app/Sources app/Resources app/scripts/bundle-app.sh \
    | shasum | cut -d' ' -f1
}

# app_to_reuse INPUTS: a finished release's app with the same inputs, empty when there is none.
app_to_reuse() {
  local f
  for f in "$RELEASES"/*/RELEASE.json; do
    if [ -f "$f" ] && [ "$(json_get "$f" app_inputs)" = "$1" ]; then echo "$(dirname "$f")/Verse.app"; return; fi
  done
}

# check_brain DIR: one short call against the brain, offline (--fake: no network, no key) and away from the user's own files.
# Prints the protocol number the brain reports, empty when it reports none.
check_brain() {
  "$1/.venv/bin/python" - "$1" <<'PY'
import json, os, queue, subprocess, sys, tempfile, threading, time

brain = sys.argv[1]
with tempfile.TemporaryDirectory() as tmp:
    session = os.path.join(tmp, "session")
    os.mkdir(session)
    with open(os.path.join(session, "pack.md"), "w") as f:
        f.write("# Release check\n\nThe team ships every Thursday.\n")
    env = {k: v for k, v in os.environ.items() if not k.startswith("VERSE_")}
    env["HOME"] = tmp
    p = subprocess.Popen([os.path.join(brain, ".venv/bin/python"), "-u", "-m", "verse_brain.runtime", "--fake"], cwd=brain, env=env,
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    lines = queue.Queue()

    def read():
        for line in p.stdout:
            lines.put(line)
        lines.put(None)

    threading.Thread(target=read, daemon=True).start()

    def send(msg):
        p.stdin.write(json.dumps(msg) + "\n")
        p.stdin.flush()

    def wait_for(what, match, seconds=30):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            try:
                line = lines.get(timeout=max(0.01, end - time.monotonic()))
            except queue.Empty:
                break
            if line is None:
                sys.exit(f"the brain ended before {what}")
            event = json.loads(line)
            if match(event):
                return event
        sys.exit(f"the brain gave no {what} within {seconds} s")

    try:
        send({"type": "start", "session_dir": session, "lang": "en"})
        ready = wait_for("ready status", lambda e: e.get("state") == "ready")
        send({"type": "turn", "turn_id": "t1", "speaker": "remote", "text": "How often does your team ship a new version?",
              "addressee": "me", "kind": "question", "t_audio_end": time.time()})
        wait_for("answer", lambda e: e.get("type") in ("delta", "card") and e.get("turn_id") == "t1")
        send({"type": "control", "action": "stop"})
        code = p.wait(timeout=30)
        if code != 0:
            sys.exit(f"the brain ended with code {code}")
        print(ready.get("protocol") or "")
    finally:
        if p.poll() is None:
            p.kill()
            p.wait()
PY
}

# copy_app FROM TO: puts a signed app in place. The new copy is complete and verified before the old one is touched.
copy_app() {
  local from="$1" to="$2"
  rm -rf "$to.new"
  ditto "$from" "$to.new" || die "could not copy $from"
  codesign --verify --strict "$to.new" || die "the copy of $from has no valid signature"
  if [ -e "$to" ]; then
    rm -rf "$to.old"
    mv "$to" "$to.old" || die "could not replace $to"
  fi
  if ! mv "$to.new" "$to"; then
    [ ! -e "$to.old" ] || mv "$to.old" "$to"
    die "could not put the app at $to"
  fi
  rm -rf "$to.old"
}

build() {
  local sha dir changed inputs reuse protocol
  command -v uv >/dev/null || die "uv is missing (https://docs.astral.sh/uv)"
  sha="$(git -C "$REPO_DIR" rev-parse --short HEAD)"
  changed="$(changes_since "$sha" brain app)" || die "git could not compare the files"
  [ -z "$changed" ] || die "commit these files first, a release is exactly one commit:
$changed"
  dir="$RELEASES/$sha"
  if [ -f "$dir/RELEASE.json" ]; then say "$sha is already built: $dir"; return; fi
  if [ -e "$dir" ]; then
    say "removing the unfinished build in $dir"
    rm -rf "$dir"
  fi

  # The brain comes from the commit, not from the working tree. Its environment is made in its final place: one that is moved
  # keeps the old paths.
  say "building $sha in $dir"
  mkdir -p "$dir"
  git -C "$REPO_DIR" archive "$sha" brain/verse_brain brain/pyproject.toml brain/uv.lock | tar -x -C "$dir"
  env -u VIRTUAL_ENV -u UV_PROJECT_ENVIRONMENT \
    uv sync --quiet --locked --no-dev --managed-python --python "$PYTHON_VERSION" --project "$dir/brain"
  protocol="$(check_brain "$dir/brain")" || die "the brain of $sha failed its check"
  say "brain ready, one offline call answered"

  inputs="$(app_inputs "$sha")"
  reuse="$(app_to_reuse "$inputs")"
  if [ -n "$reuse" ]; then
    say "the app did not change: using the binary of $(basename "$(dirname "$reuse")")"
    VERSE_BRAIN_DIR="$dir/brain" VERSE_RELEASE="$sha" "$APP_DIR/scripts/bundle-app.sh" --reuse "$reuse"
  else
    VERSE_BRAIN_DIR="$dir/brain" VERSE_RELEASE="$sha" "$APP_DIR/scripts/bundle-app.sh"
    # The Swift build reads the working tree and takes minutes.
    changed="$(changes_since "$sha" app)" || die "git could not compare the files"
    [ -z "$changed" ] || die "these files changed during the build, build again:
$changed"
  fi
  copy_app "$APP_DIR/build/Verse.app" "$dir/Verse.app"

  json_set "$dir/RELEASE.json" sha "$sha" built_at "$(now)" protocol "${protocol:-null}" proven false \
    subject "$(git -C "$REPO_DIR" log -1 --format=%s "$sha")" app_inputs "$inputs"
  say "$sha is ready. Install it with: app/scripts/release.sh --install $sha --next-important <when>"
}

# ---------------------------------------------------------------- install and back

# check_freeze WHEN: refuses an install in the 24 hours before the next important call.
check_freeze() {
  python3 -c 'import sys
from datetime import datetime, timedelta
when = sys.argv[1]
if when == "none":
    sys.exit(0)
try:
    call = datetime.strptime(when, "%Y-%m-%d %H:%M")
except ValueError:
    sys.exit("release: --next-important takes \"YYYY-MM-DD HH:MM\" or none")
left = call - datetime.now()
if left < timedelta(0):
    sys.exit(f"release: {when} is over: name the next important call, or none")
if left < timedelta(hours=24):
    sys.exit(f"release: the call at {when} is less than 24 hours away, nothing is installed before it")' "$1" || exit 1
}

# refuse_during_call: a running brain is a live call, or a prep or summary that a swap would cut off.
refuse_during_call() {
  local pids
  pids="$(pgrep -f -- '-m verse_brain\.' || true)"
  [ -z "$pids" ] || die "Verse is in a call or still working on one (process $(echo $pids)), try again later"
}

app_is_running() { ps -axo comm= | grep -Fx "$INSTALLED/Contents/MacOS/Verse" >/dev/null; }

quit_app() {
  app_is_running || return 0
  osascript -e "ignoring application responses" -e "tell application \"$INSTALLED\" to quit" -e "end ignoring" || true
  local i
  for i in $(seq 40); do
    app_is_running || return 0
    sleep 0.5
  done
  die "Verse did not quit. Quit it yourself, then run this again"
}

# swap SHA: makes SHA the installed pair and remembers the one before it.
swap() {
  local sha="$1" dir="$RELEASES/$1" before
  [ "$(plutil -extract VerseBrainDir raw "$dir/Verse.app/Contents/Info.plist")" = "$dir/brain" ] \
    || die "the app of $sha does not name its own brain, build it again"
  "$dir/brain/.venv/bin/python" -c 'import sys' || die "the Python environment of $sha does not start"
  refuse_during_call
  before="$(installed_release)"
  quit_app
  copy_app "$dir/Verse.app" "$INSTALLED"
  if [ -n "$before" ] && [ "$before" != "$sha" ]; then echo "$before" > "$RELEASES/previous"; fi
  json_set "$dir/RELEASE.json" installed_at "$(now)"
  say "$sha is installed${before:+ (before: $before)}"
  if [ "$APPLICATIONS" = /Applications ]; then open "$INSTALLED"; fi
}

install_release() {
  local sha="" next=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --next-important) [ $# -ge 2 ] || usage; next="$2"; shift 2 ;;
      -*) usage ;;
      *) sha="$1"; shift ;;
    esac
  done
  [ -n "$next" ] || die "say when the next important call is: --next-important \"YYYY-MM-DD HH:MM\" or none"
  check_freeze "$next"
  sha="${sha:-$(newest_release)}"
  require_release "$sha"
  swap "$sha"
  json_set "$RELEASES/$sha/RELEASE.json" next_important "$next"
}

# The way back is a repair, so the 24-hour rule does not apply; in return it only goes to a pair that was installed before.
back() {
  local sha="${1:-}"
  if [ -z "$sha" ]; then
    [ -f "$RELEASES/previous" ] || die "there is no previous release to go back to"
    sha="$(cat "$RELEASES/previous")"
  fi
  require_release "$sha"
  [ -n "$(json_get "$RELEASES/$sha/RELEASE.json" installed_at)" ] || die "$sha was never installed: use --install"
  swap "$sha"
}

proven() {
  local sha="${1:-$(installed_release)}"
  [ -n "$sha" ] || die "the installed app is not from a release"
  require_release "$sha"
  [ -n "$(json_get "$RELEASES/$sha/RELEASE.json" installed_at)" ] || die "$sha was never installed, so no call can have proven it"
  json_set "$RELEASES/$sha/RELEASE.json" proven true proven_at "$(now)"
  say "$sha is marked as proven"
}

list() {
  local brain
  if [ -z "$(installed_release)" ] && brain="$(plutil -extract VerseBrainDir raw "$INSTALLED/Contents/Info.plist" 2>/dev/null)"; then
    echo "The installed app is not from a release. It runs the brain in $brain"
  fi
  python3 -c 'import json, os, subprocess, sys
root, installed = sys.argv[1:]
releases, unfinished = [], []
for name in sorted(os.listdir(root)) if os.path.isdir(root) else []:
    folder = os.path.join(root, name)
    if not os.path.isdir(folder):
        continue
    try:
        with open(os.path.join(folder, "RELEASE.json")) as f:
            releases.append(json.load(f))
    except FileNotFoundError:
        unfinished.append(name)
releases.sort(key=lambda r: r["built_at"], reverse=True)
try:
    previous = open(os.path.join(root, "previous")).read().strip()
except FileNotFoundError:
    previous = ""
last_proven = max((r for r in releases if r.get("proven")), key=lambda r: r["proven_at"], default={}).get("sha")
if not releases:
    print("No releases yet.")
for i, r in enumerate(releases):
    sha = r["sha"]
    marks = [word for word, on in (("installed", sha == installed), ("previous", sha == previous), ("proven", r.get("proven"))) if on]
    if i and sha not in (installed, previous, last_proven):
        marks.append("no longer needed")
    size = subprocess.run(["du", "-sm", os.path.join(root, sha)], capture_output=True, text=True).stdout.split()[0]
    print("{}  built {}  {:>4} MB  protocol {}  {}{}".format(
        sha, r["built_at"][:16].replace("T", " "), size, r.get("protocol") or "-",
        "[" + ", ".join(marks) + "]  " if marks else "", r.get("subject", "")))
for name in unfinished:
    print(f"{name}  unfinished build")' "$RELEASES" "$(installed_release)"
}

main() {
  [ $# -ge 1 ] || usage
  local command="$1"; shift
  case "$command" in
    --build) [ $# -eq 0 ] || usage; build ;;
    --install) install_release "$@" ;;
    --back) [ $# -le 1 ] || usage; back "$@" ;;
    --proven) [ $# -le 1 ] || usage; proven "$@" ;;
    --list) [ $# -eq 0 ] || usage; list ;;
    *) usage ;;
  esac
}

# Sourcing the file gives the functions without running anything (tests).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
