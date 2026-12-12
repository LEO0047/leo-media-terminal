#!/bin/bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/../.." && pwd)"
app="$HOME/Applications/本機影片下載器.app"
support="$HOME/Library/Application Support/local.leo.mediaqueue"

if [[ $# -gt 1 || ( $# -eq 1 && "${1:-}" != "--app-only" ) ]]; then
  echo "Usage: $0 [--app-only]" >&2
  exit 2
fi

if [[ "${1:-}" != "--app-only" ]]; then
  python_bin="$(command -v python3 || true)"
  for candidate in /opt/homebrew/bin/python3 /usr/local/bin/python3 "$python_bin"; do
    if [[ -x "$candidate" ]] && "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 10))'; then
      python_bin="$candidate"
      break
    fi
    python_bin=""
  done
  if [[ -z "$python_bin" ]]; then
    echo "完整安裝需要 Python 3.10 或更新版本。可先執行 brew install python。" >&2
    exit 1
  fi
fi

swift build --package-path "$repo/MacOS" -c release --jobs 2
bin="$(swift build --package-path "$repo/MacOS" -c release --show-bin-path)/GetTheFile"
mkdir -p "$HOME/Applications"
staging="$(mktemp -d "$HOME/Applications/.media-queue.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
stage="$staging/${app##*/}"
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Resources/Engine"
install -m 755 "$bin" "$stage/Contents/MacOS/GetTheFile"
xcrun swiftc -parse-as-library -O "$repo/MacOS/Tools/Playback/PlayTail.swift" -o "$stage/Contents/Resources/PlayTail"
install -m 755 "$repo/Chrome/host.py" "$stage/Contents/Resources/chrome-host"
cp "$repo/MacOS/Resources/AppIcon.icns" "$stage/Contents/Resources/AppIcon.icns"
cp "$repo/MacOS/Resources/Info.plist" "$stage/Contents/Info.plist"
cp "$repo/MacOS/Resources/Engine/"*.py "$stage/Contents/Resources/Engine/"
mkdir -p "$stage/Contents/Resources/Agent"
cp "$repo/Agent/media-terminal/scripts/"{leo-video,leo-video-batch,leo-video-queue,missav_page.py,download-video.sh} "$stage/Contents/Resources/Agent/"
cp "$repo/Chrome/media-sources.js" "$stage/Contents/Resources/media-sources.js"
cp "$repo/MacOS/Resources/record-player.js" "$stage/Contents/Resources/"
cp "$repo/MacOS/Resources/record-stream.js" "$stage/Contents/Resources/"
cp "$repo/LICENSE" "$stage/Contents/Resources/LICENSE"
codesign --force --sign "${GTF_SIGN_IDENTITY:--}" "$stage"
codesign --verify --deep --strict "$stage"
if [[ -d "$app" ]] && codesign --verify --deep --strict "$app" 2>/dev/null && diff -qr "$stage" "$app" >/dev/null; then
  echo "已安裝相同版本，沿用原 App。"
elif [[ -e "$app" ]]; then
  mkdir -p "$support/Backups"
  ditto -c -k --keepParent "$app" "$staging/previous.zip"
  mv -f "$staging/previous.zip" "$support/Backups/previous-app.zip"
  # Keep the executable and its resources available while a background batch is running.
  /usr/bin/python3 - "$stage" "$app" <<'PYTHON'
import ctypes
import os
import sys

rename_swap = 2  # RENAME_SWAP from <stdio.h>
libc = ctypes.CDLL(None, use_errno=True)
if libc.renamex_np(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), rename_swap):
    error = ctypes.get_errno()
    raise OSError(error, os.strerror(error))
PYTHON
else
  mv "$stage" "$app"
fi
codesign --verify --deep --strict "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
if [[ "${1:-}" == "--app-only" ]]; then
  echo "App: $app"
  exit 0
fi

mkdir -m 700 -p "$support/inbox"
"$python_bin" -m venv "$support/venv"
"$support/venv/bin/python3" -m pip install -q --disable-pip-version-check 'yt-dlp[default]' requests pycryptodomex

"$python_bin" - "$repo" "$app" <<'PY'
from pathlib import Path
import base64
import hashlib
import json
import sys

repo, app = map(Path, sys.argv[1:3])
extension = json.loads((repo / "Chrome/manifest.json").read_text())
hex_id = hashlib.sha256(base64.b64decode(extension["key"])).hexdigest()[:32]
extension_id = hex_id.translate(str.maketrans("0123456789abcdef", "abcdefghijklmnop"))
folder = Path.home() / "Library" / "Application Support" / "Google" / "Chrome" / "NativeMessagingHosts"
folder.mkdir(parents=True, exist_ok=True)
target = folder / "local.leo.mediaqueue.json"
value = {
    "name": "local.leo.mediaqueue",
    "description": "本機影片下載器",
    "path": str(app / "Contents/Resources/chrome-host"),
    "type": "stdio",
    "allowed_origins": [f"chrome-extension://{extension_id}/"],
}
target.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")
print("Chrome extension ID:", extension_id)
PY
echo "App: $app"
echo "Chrome: $repo/Chrome"
