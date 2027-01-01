#!/bin/bash
# Builds the released app, signs it and packs it into a disk image.
#
#   scripts/package.sh --out <folder> (--identity <folder> | --developer-id <name>) [--dev]
#
# The result is <out>/LocDict.dmg with its SHA-256 next to it. The name carries no version, so that
# a link to the latest release stays the same. Nothing is installed, started or uploaded.
# Notarization by Apple is a step of its own: see RELEASING.md. It changes the disk image, so the
# SHA-256 has to be written again after it.
#
#   --dev   pack the development build instead (LocDict Next, with the logs for development), to
#           try it out next to an installed LocDict. Never for a release.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="" SIGNING=() DEV=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --identity|--developer-id) SIGNING=("$1" "$2"); shift 2 ;;
    --dev) DEV=1; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$OUT" ] && [ ${#SIGNING[@]} = 2 ] || { echo "Usage: package.sh --out <folder> (--identity <folder> | --developer-id <name>) [--dev]" >&2; exit 2; }

if [ "$DEV" = 1 ]; then
  NAME="LocDict Next" FILE="LocDict-Next"
  "$ROOT/scripts/build-app.sh" --out "$OUT/app" --dev "${SIGNING[@]}"
else
  NAME="LocDict" FILE="LocDict"
  "$ROOT/scripts/build-app.sh" --out "$OUT/app" --final "${SIGNING[@]}"
fi
APP="$OUT/app/$NAME.app"
if [ "$DEV" = 0 ]; then
  # The promise of the released app, checked on the very program that is packed: no code that
  # writes dictated text to a file.
  # Read completely first: a check that could not look is no check that found nothing.
  SYMBOLS="$(nm "$APP/Contents/MacOS/LocDict" 2>/dev/null)" && [ -n "$SYMBOLS" ] || {
    echo "The program to be packed could not be examined." >&2
    exit 1
  }
  case "$SYMBOLS" in *DevelopmentLog*)
    echo "The app to be packed contains the text log of the development build." >&2
    exit 1 ;;
  esac
fi
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"

echo "== Disk image"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/$NAME.app"
# Three things only, so that it is plain what to drag where. The license and the third-party
# notices are inside the app, which shows them. The guide describes the released app.
[ "$DEV" = 1 ] || cp "$ROOT/Installation.txt" "$STAGE/Installation.txt"
ln -s /Applications "$STAGE/Applications"
DMG="$OUT/$FILE.dmg"
rm -f "$DMG"
hdiutil create -volname "$NAME $VERSION" -srcfolder "$STAGE" -format UDZO -quiet "$DMG"
( cd "$OUT" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256" )
echo "== Package: $DMG"
cat "$DMG.sha256"
