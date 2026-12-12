#!/bin/bash
# Собирает «GetTheFile.app»: SwiftUI-оболочка (SwiftPM, universal) + Python-движок в Resources/Engine.
# Использование: Tools/build-app.sh [выходная_папка]
# Подпись: GTF_SIGN_IDENTITY или первый найденный Developer ID / Apple Development; иначе ad-hoc.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${1:-$ROOT/dist}"
APP="$OUT_DIR/GetTheFile.app"

echo "→ Сборка (arm64 + x86_64)"
SWIFT_ARCHS=(-c release --arch arm64 --arch x86_64)
( cd "$ROOT" && swift build "${SWIFT_ARCHS[@]}" )
# Папку результата спрашиваем у SwiftPM — она менялась между версиями Xcode
BIN="$( cd "$ROOT" && swift build "${SWIFT_ARCHS[@]}" --show-bin-path )/GetTheFile"
if [[ -n "$(find "$ROOT/Sources" "$ROOT/Package.swift" -newer "$BIN" -type f -print -quit)" ]]; then
  echo "✗ Бинарник старше исходников: $BIN" >&2; exit 1
fi
echo "  бинарник: $BIN ($(lipo -archs "$BIN"))"

echo "→ Бандл $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Engine"
cp "$BIN" "$APP/Contents/MacOS/GetTheFile"
install -m 755 "$ROOT/../Chrome/host.py" "$APP/Contents/Resources/chrome-host"
cp "$ROOT/../LICENSE" "$APP/Contents/Resources/LICENSE"
cp "$ROOT/../Chrome/media-sources.js" "$APP/Contents/Resources/media-sources.js"
xcrun swiftc -parse-as-library -O -target arm64-apple-macos14 "$ROOT/Tools/Playback/PlayTail.swift" -o "$OUT_DIR/.playtail-arm64"
xcrun swiftc -parse-as-library -O -target x86_64-apple-macos14 "$ROOT/Tools/Playback/PlayTail.swift" -o "$OUT_DIR/.playtail-x86_64"
lipo -create "$OUT_DIR/.playtail-arm64" "$OUT_DIR/.playtail-x86_64" -output "$APP/Contents/Resources/PlayTail"
rm "$OUT_DIR/.playtail-arm64" "$OUT_DIR/.playtail-x86_64"
cp "$ROOT/Resources/record-player.js" "$APP/Contents/Resources/"
cp "$ROOT/Resources/record-stream.js" "$APP/Contents/Resources/"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/Resources/Engine/"*.py "$APP/Contents/Resources/Engine/"
mkdir -p "$APP/Contents/Resources/Agent"
cp "$ROOT/../Agent/media-terminal/scripts/"{leo-video,leo-video-batch,leo-video-queue,missav_page.py,download-video.sh} "$APP/Contents/Resources/Agent/"
printf 'APPL????' > "$APP/Contents/PkgInfo"

SIGN_IDENTITY="${GTF_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Developer ID Application|Apple Development/{print $2; exit}')"
fi
[[ -z "$SIGN_IDENTITY" ]] && SIGN_IDENTITY="-"
echo "→ Подпись: $SIGN_IDENTITY"

SIGN_EXTRA=(--timestamp=none)
if [[ "$SIGN_IDENTITY" == Developer\ ID\ Application* ]]; then
  # Для нотаризации: Hardened Runtime + защищённая метка времени
  SIGN_EXTRA=(--timestamp --options runtime --entitlements "$ROOT/Tools/entitlements.plist")
fi
codesign --force "${SIGN_EXTRA[@]}" --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"
echo "✓ Готово: $APP"
