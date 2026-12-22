#!/bin/bash
# Builds the Verse menu-bar app in release mode and assembles app/build/Verse.app (ad-hoc signed).
#
#   app/scripts/bundle-app.sh --dev      # build + bundle; the app runs this checkout's brain/
#   VERSE_BRAIN_DIR=/path/to/brain app/scripts/bundle-app.sh [--reuse OLD.app]
#
# The brain is found at run time via VERSE_BRAIN_DIR, else the folder recorded here in Info.plist (key VerseBrainDir). An app that
# points into a git checkout runs whatever is being edited there, so that needs --dev. The app for daily use comes from
# release.sh, which gives a fixed copy of the brain, its commit in VERSE_RELEASE (key VerseRelease) and, when only the brain
# changed, an earlier app to take the binary from (--reuse: no Swift build, new Info.plist lines, signed again).
# Nothing secret goes into the bundle: the API key stays in the Keychain.
set -euo pipefail

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPO_DIR="$(cd "$APP_DIR/.." && pwd)"
BRAIN_DIR="${VERSE_BRAIN_DIR:-$REPO_DIR/brain}"
OUT="$APP_DIR/build/Verse.app"
DEV=0
REUSE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dev) DEV=1; shift ;;
    --reuse) REUSE="${2:?bundle-app: --reuse needs an app}"; shift 2 ;;
    *) echo "bundle-app: unknown argument $1" >&2; exit 2 ;;
  esac
done

if [ ! -d "$BRAIN_DIR/verse_brain" ]; then
  echo "bundle-app: brain folder not found: $BRAIN_DIR" >&2
  exit 1
fi

if [ "$DEV" = 0 ] && git -C "$BRAIN_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "bundle-app: $BRAIN_DIR is in a git checkout: every edit there would reach the app at once." >&2
  echo "bundle-app: use release.sh for the app you rely on, or --dev for a development build." >&2
  exit 1
fi

cd "$APP_DIR"
if [ -z "$REUSE" ]; then
  swift build -c release --product Verse
  BIN="$(swift build -c release --show-bin-path)/Verse"
elif [ ! -x "$REUSE/Contents/MacOS/Verse" ]; then
  echo "bundle-app: no app to reuse at $REUSE" >&2
  exit 1
fi

# Replace only our own bundle (the path is fixed under app/build).
case "$OUT" in
  */app/build/Verse.app) rm -rf "$OUT" ;;
  *) echo "bundle-app: unexpected output path $OUT" >&2; exit 1 ;;
esac
if [ -n "$REUSE" ]; then
  mkdir -p "$(dirname "$OUT")"
  ditto "$REUSE" "$OUT"
else
  mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
  cp "$BIN" "$OUT/Contents/MacOS/Verse"
  cp "$APP_DIR/Sources/VerseApp/Info.plist" "$OUT/Contents/Info.plist"
  cp "$APP_DIR/Resources/AppIcon/AppIcon.icns" "$OUT/Contents/Resources/AppIcon.icns"
  plutil -replace CFBundleIconFile -string AppIcon "$OUT/Contents/Info.plist"
  printf 'APPL????' > "$OUT/Contents/PkgInfo"

  # The microphone, audio-capture and calendar prompts in Italian and Turkish (InfoPlist.strings). macOS shows them in the system
  # language, not the in-app choice. The interface's own strings travel in Verse_VerseUI.bundle (copied below).
  for d in "$APP_DIR"/Resources/Localization/*.lproj; do
    [ -d "$d" ] && cp -R "$d" "$OUT/Contents/Resources/"
  done

  # Resource bundles SwiftPM produced for dependencies (if any) go next to the executable's resources.
  for b in "$(dirname "$BIN")"/*.bundle; do
    [ -e "$b" ] && cp -R "$b" "$OUT/Contents/Resources/"
  done
fi

plutil -replace VerseBrainDir -string "$BRAIN_DIR" "$OUT/Contents/Info.plist"
[ -z "${VERSE_RELEASE:-}" ] || plutil -replace VerseRelease -string "$VERSE_RELEASE" "$OUT/Contents/Info.plist"
# The build number is the number of commits, so a later build always has a higher one.
if BUILD_NUMBER="$(git -C "$REPO_DIR" rev-list --count "${VERSE_RELEASE:-HEAD}" 2>/dev/null)"; then
  plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$OUT/Contents/Info.plist"
fi

# Sign with a stable identity when this Mac has one: macOS ties the calendar, microphone and audio-capture permissions to the
# signature's designated requirement. An ad-hoc signature pins them to the cdhash, which changes with every build, so the
# calendar permission silently stopped applying (2 Nov: no meeting matched its invite). VERSE_SIGN_IDENTITY overrides; "-" is ad hoc.
IDENTITY="${VERSE_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)
fi
[ -z "$IDENTITY" ] && IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)
codesign --force --sign "${IDENTITY:--}" --timestamp=none "$OUT"
codesign --verify --strict "$OUT"
plutil -lint "$OUT/Contents/Info.plist" >/dev/null
echo "bundle-app: $OUT (signed: ${IDENTITY:-ad hoc})"
echo "bundle-app: bundle id $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$OUT/Contents/Info.plist"), LSUIElement $(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$OUT/Contents/Info.plist"), brain $BRAIN_DIR"
