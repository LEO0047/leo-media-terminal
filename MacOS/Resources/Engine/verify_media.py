"""Check the completed local file before reporting success to the queue."""
import json
import os
from pathlib import Path
import subprocess

from video_date_quality import VIDEO as VIDEO_EXTENSIONS, primary_video


AUDIO_EXTENSIONS = {".mp3", ".m4a", ".aac", ".flac", ".wav", ".ogg", ".opus"}


def verify(path, expected_duration=None, expect_video=False, expect_audio=False, measured=None):
    target = Path(path)
    video = expect_video or target.suffix.lower() in VIDEO_EXTENSIONS
    audio = expect_audio or target.suffix.lower() in AUDIO_EXTENSIONS
    if not target.is_file() or target.stat().st_size == 0:
        raise RuntimeError("找不到已完成的檔案。")
    if not video and not audio:
        return None

    ffmpeg = os.environ.get("YTDL_FFMPEG", "ffmpeg")
    ffprobe = str(Path(ffmpeg).with_name("ffprobe"))
    try:
        result = subprocess.run(
            [ffprobe, "-v", "error", "-show_streams", "-show_format", "-of", "json", str(target)],
            check=True, capture_output=True, text=True, timeout=30,
        )
        metadata = json.loads(result.stdout)
        streams = metadata["streams"]
        duration = float(metadata["format"]["duration"])
        if not 0 < duration < float("inf"):
            raise ValueError
        main_video = primary_video(streams)
        main_audio = next((s for s in streams if s["codec_type"] == "audio"), None)
        if video and not main_video or audio and not main_audio:
            raise ValueError
        if expected_duration and abs(duration - float(expected_duration)) > max(2, 0.005 * float(expected_duration)):
            raise ValueError("片長與來源不符")
        maps = []
        for stream in (main_video, main_audio):
            if stream:
                maps.extend(["-map", f"0:{stream['index']}"])
        window = min(1, duration / 3)
        for start in (0, duration / 2, max(0, duration - 2 * window)):
            subprocess.run(
                [ffmpeg, "-nostdin", "-v", "error", "-xerror", "-abort_on", "empty_output_stream",
                 "-ss", str(start), "-i", str(target), "-t", str(window), *maps, "-f", "null", "-"],
                check=True, capture_output=True, timeout=45,
            )
    except (OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError) as error:
        detail = "片長與來源不符。" if str(error) == "片長與來源不符" else "請檢查檔案的影音軌與片長。"
        raise RuntimeError(f"檔案未通過驗證。{detail} 檔案已保留。") from error

    if measured is not None and main_video:
        measured.update(width=main_video["width"], height=main_video["height"], seconds=duration)
    resolution = f" · {main_video['width']}×{main_video['height']}" if main_video else ""
    return f"已驗證{resolution} · {duration:.2f} 秒"
