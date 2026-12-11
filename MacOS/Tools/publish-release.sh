#!/bin/bash
# Публикует нотаризованный DMG релизом на GitHub (LEO0047/leo-media-terminal).
# К релизу прикладываются два одинаковых файла:
#   GetTheFile-<версия>.dmg — для истории версий;
#   GetTheFile.dmg          — постоянное имя: на него ведёт ссылка сайта
#   https://github.com/LEO0047/leo-media-terminal/releases/latest/download/GetTheFile.dmg
# Использование: Tools/publish-release.sh [заметки.md]   (сначала build-app.sh и NOTARIZE=1 make-dmg.sh)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="${GTF_REPO:-LEO0047/leo-media-terminal}"
APP="$ROOT/dist/GetTheFile.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="$ROOT/dist/GetTheFile-$VERSION.dmg"
NOTES="${1:-}"

[[ -f "$DMG" ]] || { echo "Нет $DMG — сначала NOTARIZE=1 Tools/make-dmg.sh" >&2; exit 1; }
# Без билета нотаризации Gatekeeper на чужом Mac не пустит — такой DMG не публикуем
xcrun stapler validate "$DMG" >/dev/null || { echo "✗ $DMG не нотаризован" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp "$DMG" "$STAGE/GetTheFile.dmg"

NOTE_ARGS=(--generate-notes)
[[ -n "$NOTES" ]] && NOTE_ARGS=(--notes-file "$NOTES")

echo "→ Релиз v$VERSION в $REPO"
gh release create "v$VERSION" "$DMG" "$STAGE/GetTheFile.dmg" --repo "$REPO" \
  --title "LEO 媒體終端 $VERSION" --latest "${NOTE_ARGS[@]}"

LATEST="https://github.com/$REPO/releases/latest/download/GetTheFile.dmg"
GOT="$(gh release download "v$VERSION" --repo "$REPO" --pattern GetTheFile.dmg --output - | shasum -a 256 | awk '{print $1}')"
WANT="$(shasum -a 256 "$DMG" | awk '{print $1}')"
[[ "$GOT" == "$WANT" ]] || { echo "✗ $LATEST отдаёт не этот файл" >&2; exit 1; }
echo "✓ $LATEST → v$VERSION ($WANT)"
