#!/bin/bash
# Builds the app and signs it.
#
#   scripts/build-app.sh --out <folder> (--identity <folder> | --developer-id <name>) [--dev] [--final]
#
#   --identity      sign with the self-signed identity made by make-signing-identity.sh
#   --developer-id  sign with an Apple "Developer ID Application" identity from the keychain,
#                   with a secure timestamp, as notarization requires
#   --dev           the development build: optimized like a release, plus the logs for development
#                   (see DevelopmentLog.swift). Without it: no log at all.
#   --final         the names of the released app (LocDict). Without it: the names of the
#                   development build (LocDict Next), which never collide with an installed app.
#
# Nothing is started and nothing is installed. The signed app is in <out>.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDENTITY="" DEVELOPER_ID="" OUT="" DEV=0 FINAL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --identity) IDENTITY="$2"; shift 2 ;;
    --developer-id) DEVELOPER_ID="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --dev) DEV=1; shift ;;
    --final) FINAL=1; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done
usage() { echo "Usage: build-app.sh --out <folder> (--identity <folder> | --developer-id <name>) [--dev] [--final]" >&2; exit 2; }
[ -n "$OUT" ] || usage
[ -n "$IDENTITY" ] || [ -n "$DEVELOPER_ID" ] || usage
[ -z "$IDENTITY" ] || [ -z "$DEVELOPER_ID" ] || usage
# This script builds, it never installs: an Applications folder is no place for its result.
# Checked on the whole path, also on the part of it that does not exist yet.
PROBE="$OUT"; REST=""
while [ ! -d "$PROBE" ]; do REST="/$(basename "$PROBE")$REST"; PROBE="$(dirname "$PROBE")"; done
case "$(cd "$PROBE" && pwd -P)$REST/" in
  */Applications/*) echo "An Applications folder is not a place for --out." >&2; exit 2 ;;
esac
[ "$DEV" = 0 ] || [ "$FINAL" = 0 ] || { echo "The released app has no logs for development: --dev and --final do not go together." >&2; exit 2; }

DERIVED="$ROOT/.derived-release"
SETTINGS=()
if [ "$DEV" = 1 ]; then
  DERIVED="$ROOT/.derived-dev"
  SETTINGS+=('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEVLOG')
fi
if [ "$FINAL" = 1 ]; then
  DERIVED="$ROOT/.derived-final"
  # The names of the released app. The values for development builds are in Config/Identity.xcconfig.
  SETTINGS+=("APP_NAME=LocDict" "APP_EXECUTABLE_NAME=LocDict" "APP_BUNDLE_IDENTIFIER=com.locdict.mac")
fi

echo "== Build"
xcodebuild -project "$ROOT/LocDict.xcodeproj" -scheme LocDict -configuration Release \
  -destination "platform=macOS,arch=arm64" -derivedDataPath "$DERIVED" -quiet \
  CODE_SIGNING_ALLOWED=NO ${SETTINGS[@]+"${SETTINGS[@]}"} build

BUILT="$(find "$DERIVED/Build/Products/Release" -maxdepth 1 -name "*.app" | head -1)"
[ -d "$BUILT" ] || { echo "No app was built" >&2; exit 1; }
mkdir -p "$OUT"
APP="$OUT/$(basename "$BUILT")"
# Only an earlier result of this script is replaced, never another app of the same name.
if [ -e "$APP" ]; then
  OLD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)"
  NEW="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$BUILT/Contents/Info.plist")"
  [ "$OLD" = "$NEW" ] || { echo "$APP is another app ($OLD). It is not replaced." >&2; exit 1; }
fi
rm -rf "$APP"
ditto "$BUILT" "$APP"
# The helper tool gets its final name here: the project copies it into the app under the name
# of the development build. The app finds it by its place, not by its name.
if [ "$FINAL" = 1 ] && [ -f "$APP/Contents/Helpers/locdict-next" ]; then
  mv "$APP/Contents/Helpers/locdict-next" "$APP/Contents/Helpers/locdict"
fi

# The debug information in the programs names the folders of the Mac that built them. The app has no
# use for it: it is removed here, before signing, and the result is checked.
echo "== Strip"
find "$APP/Contents/MacOS" "$APP/Contents/Helpers" -type f -perm +111 -print0 2>/dev/null |
  while IFS= read -r -d '' program; do
    strip -S "$program" 2>/dev/null || { echo "The debug information could not be removed from $program" >&2; exit 1; }
  done
# Looked for: the home folder of whoever builds, and the folder of this source code.
# -a: programs are searched too. `strings` would not do: it leaves out the part with the debug information.
found=0
LC_ALL=C grep -a -r -l -F -e "$HOME/" -e "$ROOT/" "$APP" >&2 || found=$?
# grep: 0 = found, 1 = nothing found, anything else = it could not read everything.
if [ "$found" -eq 0 ]; then echo "The app contains a path of the Mac that built it, in the files above." >&2; exit 1; fi
[ "$found" -eq 1 ] || { echo "The app could not be searched for paths of this Mac." >&2; exit 1; }

echo "== Sign"
if [ -n "$IDENTITY" ]; then
  KEYCHAIN="$IDENTITY/signing.keychain-db"
  [ -f "$KEYCHAIN" ] || { echo "No identity in $IDENTITY (run make-signing-identity.sh first)" >&2; exit 2; }
  security unlock-keychain -p "$(cat "$IDENTITY/keychain-password")" "$KEYCHAIN"
  NAME="$(security find-certificate -a "$KEYCHAIN" | sed -n 's/.*"labl"<blob>="\(.*\)"/\1/p' | head -1)"
  sign() { codesign --force --keychain "$KEYCHAIN" --sign "$NAME" --options runtime --timestamp=none "$@"; }
else
  sign() { codesign --force --sign "$DEVELOPER_ID" --options runtime --timestamp "$@"; }
fi
# From the inside out: first what is inside the app, then the app.
if [ -d "$APP/Contents/Helpers" ]; then
  find "$APP/Contents/Helpers" -type f -perm +111 -print0 | while IFS= read -r -d '' tool; do sign "$tool"; done
fi
sign --entitlements "$ROOT/Config/App.entitlements" "$APP"

echo "== Check"
codesign --verify --deep --strict "$APP"
codesign --display --requirements - "$APP" 2>/dev/null | sed -n 's/^designated => /Requirement: /p'
echo "== Signed app: $APP"
