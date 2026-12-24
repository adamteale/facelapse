#!/bin/bash
# Builds dist/Facelapse.app and dist/Facelapse-<version>.zip.
#
#   scripts/build_app.sh [version]
#
# SIGN_IDENTITY   a "Developer ID Application" identity; without it the app is
#                 signed for local use only and macOS warns on first open.
# NOTARY_PROFILE  a notarytool keychain profile; needs SIGN_IDENTITY.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-0.0.0}"
VERSION="${VERSION#v}"
APP=dist/Facelapse.app
ZIP="dist/Facelapse-$VERSION.zip"

swift build -c release --product facelapse-player
BIN="$(swift build -c release --show-bin-path)/facelapse-player"

rm -rf "$APP" "$ZIP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/tools/requirements"
cp "$BIN" "$APP/Contents/MacOS/Facelapse"
cp scripts/Info.plist "$APP/Contents/Info.plist"
cp scripts/AppIcon.icns LICENSE "$APP/Contents/Resources/"
for tool in setup.sh tool_paths.py bake_state.py relight_blend.py relight_tier.py \
            run_frontalize.py mp_realign.py even_pass.py; do
    cp "tools/$tool" "$APP/Contents/Resources/tools/"
done
cp tools/requirements/*.txt "$APP/Contents/Resources/tools/requirements/"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$(git rev-list --count HEAD 2>/dev/null || echo 1)" \
    "$APP/Contents/Info.plist"

if [ -n "${SIGN_IDENTITY:-}" ]; then
    codesign --force --options runtime --timestamp \
        --entitlements scripts/Facelapse.entitlements --sign "$SIGN_IDENTITY" "$APP"
else
    codesign --force --sign - "$APP"
fi
codesign --verify --strict "$APP"
"$APP/Contents/MacOS/Facelapse" --check-shaders

ditto -c -k --keepParent "$APP" "$ZIP"
if [ -n "${NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    rm "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
fi
echo "$ZIP"
