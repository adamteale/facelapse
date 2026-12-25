#!/bin/bash
# Uses a packaged app from end to end, as someone who downloaded it would have it.
#
#   scripts/test_app.sh dist/Facelapse-<version>.zip
set -euo pipefail
ZIP="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cd "$(dirname "$0")/.."

FOLDER="$(mktemp -d)"
trap 'rm -rf "$FOLDER"' EXIT
ditto -x -k "$ZIP" "$FOLDER"
APP="$FOLDER/Facelapse.app"
codesign --verify --strict "$APP"
# An app signed with a Developer ID refuses the tests' driver, so they use
# this copy with a plain signature. The program itself is the same.
codesign --force --sign - "$APP"

FACELAPSE_APP="$APP" swift test --filter FacelapseEndToEndTests
