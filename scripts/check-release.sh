#!/bin/bash
# Builds the app the way it is released and the way it is built for development, and checks what
# the user was promised: the text log of the development build, which writes dictated text to a
# file, is not part of the released app.
#
#   scripts/check-release.sh
#
# Nothing is signed and nothing is started. Exit code 0 means the promise holds.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BINARY="Build/Products/Release/LocDict Next.app/Contents/MacOS/LocDictNext"

build() {  # $1: folder for the build, further arguments: build settings
  local folder="$1"; shift
  xcodebuild -project "$ROOT/LocDict.xcodeproj" -scheme LocDict -configuration Release \
    -destination "platform=macOS,arch=arm64" -derivedDataPath "$folder" -quiet \
    CODE_SIGNING_ALLOWED=NO "$@" build
}

# How many symbols of the text log the program contains.
# Read completely first: a check that could not look is no check that found nothing.
text_log_symbols() {
  local symbols
  symbols="$(nm "$1" 2>/dev/null)" && [ -n "$symbols" ] || { echo "The program $1 could not be examined." >&2; return 1; }
  printf '%s\n' "$symbols" | grep -c "DevelopmentLog" || true
}

echo "== Release build"
build "$ROOT/.derived-release"
released=$(text_log_symbols "$ROOT/.derived-release/$BINARY")

echo "== Development build (release with DEVLOG)"
build "$ROOT/.derived-dev" 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEVLOG'
development=$(text_log_symbols "$ROOT/.derived-dev/$BINARY")

echo "Text log in the released app: $released symbols (must be 0)"
echo "Text log in the development build: $development symbols (must be more than 0)"
if [ "$released" -ne 0 ] || [ "$development" -eq 0 ]; then
  echo "== FAILED"
  exit 1
fi
echo "== Release check passed"
