#!/bin/bash
# Builds everything and runs all automatic tests. Exit code 0 means everything is green.
#
#   scripts/check.sh           texts inside the app, package build + tests, then the app
#   scripts/check.sh --fast    the same without the app
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "== Texts inside the app"
# The app shows copies of these files. The originals are the ones to edit.
same_text() {  # $1: original, $2: copy
  cmp -s "$ROOT/$1" "$ROOT/$2" && return
  echo "FAILED: $2 differs from $1. Update it: cp \"$ROOT/$1\" \"$ROOT/$2\"" >&2
  exit 1
}
same_text LICENSE App/Resources/License.txt
same_text THIRD-PARTY-NOTICES.md App/Resources/ThirdPartyNotices.txt

echo "== Package: build"
swift build --package-path "$ROOT/LocDictKit"
echo "== Package: tests"
swift test --package-path "$ROOT/LocDictKit"

if [ "${1:-}" != "--fast" ]; then
  echo "== App and helper: build"
  xcodebuild -project "$ROOT/LocDict.xcodeproj" -scheme LocDict -configuration Debug \
    -destination "platform=macOS,arch=arm64" -derivedDataPath "$ROOT/.derived" -quiet build
fi
echo "== All checks passed"
