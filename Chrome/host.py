#!/usr/bin/python3
"""Receive a Chrome native message and hand it to the local download queue."""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unicodedata
from urllib.parse import urlsplit, urlunsplit
from uuid import uuid4

APP = Path.home() / "Applications" / "本機影片下載器.app"
INBOX = Path.home() / "Library" / "Application Support" / "local.leo.mediaqueue" / "inbox"


def receive():
    header = sys.stdin.buffer.read(4)
    if len(header) != 4:
        raise ValueError
    size, = struct.unpack("=I", header)
    if not 0 < size <= 65_536:
        raise ValueError
    body = sys.stdin.buffer.read(size)
    if len(body) != size:
        raise ValueError
    message = json.loads(body)
    url = urlsplit(message["url"])
    if (url.scheme not in ("http", "https") or not url.hostname or url.username is not None
            or url.password is not None or not url.path.lower().endswith((".mp4", ".m3u8"))):
        raise ValueError
    title = message.get("title", "")
    title = "".join(" " if c in '/\\:*?"<>|' or unicodedata.category(c).startswith("C") else c for c in title)
    title = " ".join(title.split()).strip(" .")[:90] or "影片"
    row = {"url": urlunsplit(url._replace(fragment="")), "title": title}
    candidate = message.get("thumbnail")
    if isinstance(candidate, str) and len(candidate) <= 8192:
        try:
            image = urlsplit(candidate)
            if image.scheme in ("http", "https") and image.hostname and image.username is None and image.password is None:
                row["thumbnail"] = candidate
        except ValueError:
            pass
    return row


def queue(message):
    if not APP.is_dir():
        raise FileNotFoundError
    INBOX.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=INBOX, prefix=".pending-", mode="w", encoding="utf-8", delete=False) as pending:
        json.dump(message, pending, ensure_ascii=False)
    target = INBOX / f"{uuid4()}.json"
    Path(pending.name).rename(target)
    try:
        subprocess.run(["/usr/bin/open", "-a", str(APP)], capture_output=True, check=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        target.unlink(missing_ok=True)
        raise


def main():
    try:
        message = receive()
    except (ValueError, TypeError, KeyError, AttributeError):
        reply = {"ok": False, "message": "只能加入可直接存取的 MP4 或 HLS 網址。"}
    else:
        try:
            queue(message)
            reply = {"ok": True}
        except (OSError, subprocess.SubprocessError):
            reply = {"ok": False, "message": "無法開啟 Mac 下載器，請檢查安裝狀態。"}
    body = json.dumps(reply, ensure_ascii=False).encode()
    sys.stdout.buffer.write(struct.pack("=I", len(body)) + body)
    sys.stdout.buffer.flush()


if __name__ == "__main__":
    main()
