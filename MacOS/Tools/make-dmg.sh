#!/bin/bash
# Упаковывает «dist/GetTheFile.app» в DMG (со ссылкой на /Applications), подписывает и,
# если задан NOTARIZE=1, нотаризует через профиль notarytool и степлит.
# Использование: Tools/make-dmg.sh   (сначала Tools/build-app.sh)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${GTF_APP:-$ROOT/dist/GetTheFile.app}"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="${DMG_OUT:-$ROOT/dist/GetTheFile-$VERSION.dmg}"

[[ -d "$APP" ]] || { echo "Нет $APP — сначала Tools/build-app.sh" >&2; exit 1; }

# Учётные данные нотаризации — не в репозитории: переменные окружения или Tools/notary.local
# (в .gitignore; образец — Tools/notary.local.example)
[[ -f "$ROOT/Tools/notary.local" ]] && source "$ROOT/Tools/notary.local"
ASC_KEY_ID="${ASC_KEY_ID:-}"
ASC_ISSUER="${ASC_ISSUER:-}"
ASC_KEY="${ASC_KEY:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"
PROFILE="${NOTARY_PROFILE:-}"

# notarytool: ключ App Store Connect API из файла — без Связки ключей (никаких окон пароля);
# если ключа нет — профиль notarytool из Связки
notarize() {
  if [[ -n "$ASC_KEY_ID" && -n "$ASC_ISSUER" && -f "$ASC_KEY" ]]; then
    xcrun notarytool submit "$1" --key "$ASC_KEY" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER" --wait
  elif [[ -n "$PROFILE" ]]; then
    xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait
  else
    echo "✗ Нет учётных данных нотаризации: задайте ASC_KEY_ID и ASC_ISSUER (ключ .p8) или NOTARY_PROFILE" \
         "в окружении или в Tools/notary.local" >&2
    exit 1
  fi
}

# Сначала нотаризуем и степлим само приложение: тогда в DMG лежит .app со своим билетом,
# и после копирования в «Программы» первый запуск проходит даже без интернета.
if [[ "${NOTARIZE:-0}" == "1" ]]; then
  echo "→ Нотаризация приложения"
  ZIP="$(mktemp -d)/GetTheFile.zip"
  ditto -c -k --keepParent "$APP" "$ZIP"
  notarize "$ZIP"
  rm -f "$ZIP"
  xcrun stapler staple "$APP"
fi

STAGE="$(mktemp -d)"
MOUNT=""
# При сбое образ не остается смонтированным, временные файлы удаляются
cleanup() {
  [[ -n "$MOUNT" && -d "$MOUNT" ]] && hdiutil detach "$MOUNT" -quiet -force || true
  rm -rf "$STAGE" "$STAGE.rw.dmg"
}
trap cleanup EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG"
# Сначала записываемый образ: у тома должна быть иконка GetTheFile (.VolumeIcon.icns + флаг custom icon)
RW="$STAGE.rw.dmg"
hdiutil create -volname "GetTheFile" -srcfolder "$STAGE" -ov -format UDRW "$RW" >/dev/null 2>&1
MOUNT="$(hdiutil attach "$RW" -nobrowse -noautoopen | awk -F'\t' '/\/Volumes\//{print $NF; exit}')"
cp "$ROOT/Resources/AppIcon.icns" "$MOUNT/.VolumeIcon.icns"
SetFile -a C "$MOUNT" 2>/dev/null || xattr -wx com.apple.FinderInfo \
  "0000000000000000040000000000000000000000000000000000000000000000" "$MOUNT"
hdiutil detach "$MOUNT" -quiet
MOUNT=""
hdiutil convert "$RW" -format UDZO -o "$DMG" >/dev/null 2>&1
rm -f "$RW"
echo "→ DMG: $DMG"

# Сначала в переменную: `codesign | awk '{exit}'` под pipefail падает по SIGPIPE.
SIGN_INFO="$(codesign -dvv "$APP" 2>&1)"
IDENTITY="$(awk -F= '/^Authority=Developer ID Application/{print $2; exit}' <<<"$SIGN_INFO")"
if [[ -n "$IDENTITY" ]]; then
  codesign --force --timestamp --sign "$IDENTITY" "$DMG"
  if [[ "${NOTARIZE:-0}" == "1" ]]; then
    echo "→ Нотаризация DMG"
    notarize "$DMG"
    xcrun stapler staple "$DMG"
    spctl -a -t open --context context:primary-signature -vv "$DMG"
  fi
fi
echo "✓ Готово: $DMG"
