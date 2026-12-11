"""Finalize a local WebKit recording after its last chunk has been committed."""
import json
import os
from pathlib import Path
import subprocess
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from verify_media import verify
from video_date_quality import organize
from recording_fragments import check_timeline, ordered_track


def finalize(folder, expected, played, measured=None):
    movie = folder / "verified.mp4"
    raw = folder / "capture.mp4"
    paths = [raw] if raw.is_file() else [ordered_track(p) for p in sorted(folder.glob("track-*.mp4"))]
    ffmpeg = os.environ.get("YTDL_FFMPEG", "ffmpeg")
    ffprobe = str(Path(ffmpeg).with_name("ffprobe"))
    inputs, maps = [], {}
    for i, path in enumerate(paths):
        info = subprocess.run([ffprobe, "-v", "error", "-show_streams", "-of", "json",
                               str(path)], check=True, capture_output=True, text=True)
        for track in json.loads(info.stdout)["streams"]:
            kind = track["codec_type"]
            if kind in ("video", "audio"):
                if kind in maps:
                    raise RuntimeError("錄製期間播放器切換影音軌，保留暫存供核對。")
                maps[kind] = f"{i}:{track['index']}"
        inputs += ["-i", str(path)]
    if not {"video", "audio"} <= maps.keys():
        raise RuntimeError("錄製缺少主影片或音軌。")
    trim = ["-t", str(played)] if not expected and played > 0 else []
    subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-n", *inputs, "-map", maps["video"],
                    "-map", maps["audio"], *trim, "-c", "copy", "-movflags", "+faststart", str(movie)],
                   check=True)
    if expected and not raw.is_file():
        check_timeline(ffprobe, movie, expected)
    note = verify(movie, expected, expect_video=True, expect_audio=True, measured=measured)
    # A present AAC track can still contain only digital silence if WebKit muted playback.
    level = subprocess.run([os.environ.get("YTDL_FFMPEG", "ffmpeg"), "-nostdin", "-hide_banner",
                            "-i", str(movie), "-vn", "-af", "volumedetect", "-f", "null", "-"],
                           check=True, capture_output=True, text=True)
    peak = re.search(r"max_volume:\s*([-\d.]+) dB", level.stderr)
    if not peak or float(peak.group(1)) <= -90.0:
        raise RuntimeError("錄製音軌全程靜音，請確認播放器聲音。")
    return note


if __name__ == "__main__":
    try:
        folder, measured = Path(sys.argv[1]), {}
        note = finalize(folder, float(sys.argv[2]) or None, float(sys.argv[3]), measured)
        if len(sys.argv) > 4:
            result = organize(folder / "verified.mp4", folder.parent, sys.argv[4],
                              (measured["width"], measured["height"], measured["seconds"]))
            result["note"] = " · ".join(filter(None, [note, result["warning"]]))
            print(json.dumps(result, ensure_ascii=False))
        else:
            print(note)
    except Exception as exc:
        print(str(exc), file=sys.stderr)
        sys.exit(1)
