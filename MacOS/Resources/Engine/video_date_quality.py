"""Publish one verified media file on the same volume, without changing its contents."""
import ctypes
from datetime import datetime
import errno
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import secrets
import stat
import subprocess
import tempfile
from zoneinfo import ZoneInfo

DEFAULT_ROOT = Path("/Volumes/Transcend/下載")
PREFIX = re.compile(r"^\[(2160p|1440p|1080p|720H|720M|720L|480p)\]")
VIDEO = {".mp4", ".m4v", ".mov", ".webm", ".mkv", ".ts", ".m2ts", ".mts", ".avi",
         ".mpg", ".mpeg", ".wmv", ".flv", ".3gp", ".ogv"}


def quality(width, height, seconds, size):
    if not all(math.isfinite(value) and value > 0 for value in (width, height, seconds, size)):
        raise ValueError("無法確認影片解析度、片長或大小")
    edge = min(width, height)
    for minimum, label in ((2000, "2160p"), (1300, "1440p"), (1000, "1080p")):
        if edge >= minimum:
            return label
    if edge < 700:
        return "480p"
    kbps = size * 8 / seconds / 1000
    return "720H" if kbps >= 1500 else "720M" if kbps >= 1000 else "720L"


def primary_video(streams):
    return max((s for s in streams if s.get("codec_type", "video") == "video"
                and not s.get("disposition", {}).get("attached_pic")),
               key=lambda s: s.get("disposition", {}).get("default", 0), default=None)


def measure(source):
    probe = Path(os.environ.get("YTDL_FFMPEG", "ffmpeg")).with_name("ffprobe")
    try:
        result = subprocess.run([str(probe), "-v", "error", "-select_streams", "V",
                                 "-show_entries", "stream=width,height:stream_disposition=default:format=duration",
                                 "-of", "json", str(source)], check=True, capture_output=True, timeout=30)
    except FileNotFoundError:
        helper = Path(__file__).resolve().parents[1] / "PlayTail"
        result = subprocess.run([str(helper), "--measure", str(source)], check=True, capture_output=True, timeout=30)
        return tuple(json.loads(result.stdout))
    data = json.loads(result.stdout)
    stream = primary_video(data.get("streams", []))
    if not stream:
        raise ValueError("缺少主影片軌")
    return stream["width"], stream["height"], float(data["format"]["duration"])


def identity(path):
    st = path.lstat()
    if not stat.S_ISREG(st.st_mode) or not getattr(st, "st_birthtime", 0):
        raise ValueError("來源不是一般檔案，或無可靠建立時間")
    return dict(bytes=st.st_size, birthtime=st.st_birthtime, mtime_ns=st.st_mtime_ns)


def atomic_json(path, value):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False, encoding="utf-8") as tmp:
        try:
            json.dump(value, tmp, ensure_ascii=False)
            tmp.flush()
            os.fsync(tmp.fileno())
        except BaseException:
            os.unlink(tmp.name)
            raise
    try:
        os.replace(tmp.name, path)
    finally:
        Path(tmp.name).unlink(missing_ok=True)


def mapping(root, source, name, stamp):
    key = hashlib.sha256(os.fsencode(source) + b"\0" + os.fsencode(name)).hexdigest()
    suffix = hashlib.sha256(json.dumps(stamp, sort_keys=True).encode()).hexdigest()[:20]
    return root / "work" / "video-date-quality" / (key + "-" + suffix + ".json")


def _is_marker(path, marker):
    if not os.path.lexists(path):
        return False
    st = path.lstat()
    return stat.S_ISREG(st.st_mode) and st.st_size == len(marker) and path.read_bytes() == marker


def _move(source, target, marker):
    """RENAME_EXCL on APFS, reserve our own destination entry on exFAT."""
    if not os.path.lexists(target):
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.renamex_np(os.fsencode(source), os.fsencode(target), 4) == 0:
            return
        code = ctypes.get_errno()
        if code not in (errno.ENOTSUP, errno.ENOSYS, errno.EINVAL):
            raise OSError(code, os.strerror(code), str(target))
        with target.open("xb") as out:
            out.write(marker)
            out.flush()
            os.fsync(out.fileno())
    if not _is_marker(target, marker):
        raise FileExistsError("目的地已有同名檔案，已保留來源")
    os.replace(source, target)


def organized_path(root, source, name, stamp):
    """Recover only a specific previously recorded rename after a process interruption."""
    record = mapping(root, source, name, stamp)
    if not record.is_file() or record.resolve() != record:
        return None
    data = json.loads(record.read_text())
    target = Path(data["destination"])
    if (data.get("state") in ("planned", "done") and data["source"] == str(source)
            and data["original"] == stamp and target.parent.parent == root
            and target.resolve() == target and target.is_file() and identity(target) == stamp):
        return target
    return None


def organize(source, root, name=None, measured=None, original=None):
    """Return the actual retained path and any exception the caller should show."""
    source, root = Path(source).absolute(), Path(root).absolute()
    if root in source.parents:
        source = root.resolve() / source.relative_to(root)
    root = root.resolve()
    name = name or source.name
    actual, warning = source, ""
    try:
        if (not root.is_dir() or root not in source.parents or source.resolve() != source
                or name != Path(name).name or not name or name.startswith("._") or source.name.startswith("._")
                or Path(name).suffix.lower() not in VIDEO):
            raise ValueError("來源位置或影片類型不適用")
        stamp = original or identity(source)
        when = datetime.fromtimestamp(stamp["birthtime"], ZoneInfo("Asia/Taipei")).date().isoformat()
        record = mapping(root, source, name, stamp)
        if record.parent.resolve() != record.parent:
            raise ValueError("對照紀錄位置是符號連結")
        record.parent.mkdir(parents=True, exist_ok=True)
        lock_key = hashlib.sha256(os.fsencode(root)).hexdigest()
        with (Path(tempfile.gettempdir()) / ("video-date-quality-" + lock_key + ".lock")).open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            previous = json.loads(record.read_text()) if record.is_file() else {}
            if not source.exists():
                target = organized_path(root, source, name, stamp)
                if not target:
                    raise ValueError("無法從搬移紀錄確認成品位置")
                actual = target
                warning = previous.get("warning", "")
            else:
                if identity(source) != stamp:
                    raise ValueError("來源檔已變動")
                width, height, seconds = measured or measure(source)
                label = quality(width, height, seconds, stamp["bytes"])
                prefix = PREFIX.match(name)
                if prefix and prefix[1] != label:
                    warning = f"已保留原標籤 [{prefix[1]}]，實測為 [{label}]"
                target = root / when / (name if prefix else f"[{label}] {name}")
                if target.parent.resolve() != target.parent:
                    raise ValueError("目的資料夾是符號連結")
                target.parent.mkdir(exist_ok=True)
                if target.parent.stat().st_dev != source.stat().st_dev:
                    raise ValueError("來源與目的地位於不同檔案系統")
                if target == source:
                    return dict(status="organized", path=str(target), warning=warning)
                previous = dict(source=str(source), destination=str(target), original=stamp,
                                quality=label, warning=warning, marker=previous.get("marker") or secrets.token_hex(24),
                                state="planned")
                atomic_json(record, previous)
                side_target = target.with_name("._" + target.name)
                try:
                    marker = previous["marker"].encode()
                    reserved = _is_marker(target, marker)
                    if os.path.lexists(target) and not reserved:
                        raise FileExistsError("目的地已有同名檔案，已保留來源")
                    if os.path.lexists(side_target) and not reserved:
                        raise FileExistsError("目的地已有同名附屬檔，已保留來源")
                    if identity(source) != stamp:
                        raise ValueError("來源檔在歸檔期間有變動")
                    _move(source, target, marker)
                except (OSError, ValueError) as exc:
                    previous.update(state="pending", warning=str(exc))
                    atomic_json(record, previous)
                    raise
                actual = target
            side_source, side_target = (p.with_name("._" + p.name) for p in (source, actual))
            if os.path.lexists(side_source):
                if not stat.S_ISREG(side_source.lstat().st_mode):
                    raise ValueError("來源附屬檔不是一般檔案")
                _move(side_source, side_target, (previous["marker"] + "-side").encode())
            if identity(actual) != stamp:
                raise ValueError("搬移後的大小或檔案時間不一致")
            previous["state"] = "done"
            atomic_json(record, previous)
            return dict(status="organized", path=str(actual), warning=warning)
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        return dict(status="pending", path=str(actual), warning="待整理：" + str(exc))


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description="依台北建立日期與畫質整理指定的本機影片")
    parser.add_argument("files", type=Path, nargs="+")
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    args = parser.parse_args()
    pending = False
    for file in args.files:
        result = organize(file, args.root)
        print(json.dumps(result, ensure_ascii=False))
        pending |= result["status"] == "pending"
    raise SystemExit(int(pending))
