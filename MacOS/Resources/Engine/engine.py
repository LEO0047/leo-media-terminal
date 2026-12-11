#!/usr/bin/env python3
"""Движок GetTheFile — логика cli/getfile.py для графического приложения.

Приложение запускает этот скрипт отдельным процессом и читает из stdout JSON:
  version                      → {"yt_dlp": ..., "python": ...}
  inspect URL                  → одно JSON-описание: видео (качества с размерами) или плейлист
  download --url U --format F  → поток событий JSON Lines (progress/stage/file/retry/done/error)

Ссылка на файл (не на страницу с видео) — архив, образ, PDF, прямой .mp4 — идёт в direct.py:
загрузка в несколько потоков по HTTP Range с докачкой. Что перед нами, решает один запрос
первого байта: text/html — страница для yt-dlp, всё остальное — файл.

Скачивание переживает обрывы googlevideo так же, как CLI: YouTube убивает ссылку на
поток примерно через два десятка мегабайт (HTTP 403), лечится новым заходом с
переизвлечением URL и дозаписью `.part`. Пауза = приложение убивает процесс, продолжение =
тот же запуск ещё раз (continuedl допишет файл с места остановки).
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import os
import re
import shutil
import sys
import time

sys.dont_write_bytecode = True  # Keep the signed app bundle read-only at runtime.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # -I не кладёт папку скрипта в путь

try:
    from yt_dlp import YoutubeDL
    from yt_dlp.version import __version__ as YTDLP_VERSION
except ImportError:
    print(json.dumps({"event": "error", "message": "Не установлен yt-dlp"}), flush=True)
    sys.exit(2)

MAX_ATTEMPTS = 6      # заходов на одну ссылку при обрывах googlevideo
THREADS = 8           # потоков на загрузку по умолчанию (файлы, сегменты HLS, фрагменты yt-dlp)
RETRY_PAUSE = 2       # секунд между заходами
EMIT_EVERY = 0.25     # не чаще стольких секунд шлём прогресс

_ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
_RETRYABLE_RE = re.compile(
    r"403|429|50[0234]|timed out|timeout|connection|unable to download video data|"
    r"fragment|incomplete|content too short|read error|reset by peer",
    re.IGNORECASE,
)

# Понятные формулировки для частых отказов («ссылка всегда скачается» — неправда)
_HUMAN_ERRORS = [
    (re.compile(r"no space left|errno 28|enospc|не хватает места", re.I),
     "Не хватает места на диске. Освободите место и нажмите «Повторить» — скачанное продолжится."),
    (re.compile(r"ffmpeg (is )?not (found|installed)|ffprobe and ffmpeg not found|ffmpeg not found", re.I),
     "Не найден ffmpeg — установите его в «Проверке окружения» (меню «Загрузки»)."),
    (re.compile(r"sign in to confirm you.re not a bot", re.I),
     "YouTube просит подтвердить, что вы не бот. Попробуйте позже."),
    (re.compile(r"only works when logged-in|login required|log in to|sign in to view|--cookies|account credentials", re.I),
     "Сайт отдаёт это видео только после входа в аккаунт — без него скачать не получится."),
    (re.compile(r"private video", re.I), "Видео приватное — доступа нет."),
    (re.compile(r"members[- ]only|join this channel", re.I), "Видео только для спонсоров канала."),
    (re.compile(r"confirm your age|age[- ]restricted|inappropriate", re.I),
     "Возрастное ограничение: YouTube требует вход в аккаунт."),
    (re.compile(r"not available in your country|geo", re.I), "Видео недоступно в вашей стране."),
    (re.compile(r"premiere|live event will begin|is upcoming", re.I), "Трансляция или премьера ещё не началась."),
    (re.compile(r"requested format is not available", re.I), "Выбранный формат недоступен для этого видео."),
    (re.compile(r"drm", re.I), "Видео защищено DRM — скачать нельзя."),
    (re.compile(r"unsupported url", re.I), "Эта ссылка не поддерживается."),
    (re.compile(r"video unavailable|has been removed|does not exist|not found|404", re.I),
     "Видео недоступно или удалено."),
    (re.compile(r"getaddrinfo|nodename nor servname|network is unreachable", re.I),
     "Нет подключения к интернету."),
    (re.compile(r"connection broken|incompleteread|connection aborted|connection reset|read timed out", re.I),
     "Связь с сервером оборвалась. Нажмите «Повторить» — скачанное продолжится с места остановки."),
]


from video_date_quality import DEFAULT_ROOT, VIDEO, organize


def emit(**event) -> None:
    if event.get("event") == "done":
        from verify_media import verify
        emit(event="stage", stage="verifying")
        measured = {}
        result = verify(event["path"], event.pop("expected_duration", None),
                        event.pop("expect_video", False), event.pop("expect_audio", False), measured)
        if result:
            event["verification"] = result
        path = Path(event["path"])
        if path.suffix.lower() in VIDEO:
            archived = organize(path, path.parent, measured=tuple(measured[k] for k in ("width", "height", "seconds")) if measured else None)
            event["path"] = archived["path"]
            event["organization"] = archived["status"]
            if archived["warning"]:
                event["verification"] = " · ".join(filter(None, [result, archived["warning"]]))
    sys.stdout.write(json.dumps(event, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def clean_message(exc: Exception | str) -> str:
    text = _ANSI_RE.sub("", str(exc)).strip()
    text = re.sub(r"^ERROR:\s*", "", text)
    text = re.sub(r"^\[[^\]]+\]\s*[\w-]+:\s*", "", text)  # «[youtube] abc123: …»
    return text.splitlines()[0] if text else "Неизвестная ошибка"


def human_error(exc: Exception | str) -> str:
    raw = clean_message(exc)
    if raw.startswith("Не хватает места"):   # уже с цифрами — отдаём как есть
        return raw
    for rx, text in _HUMAN_ERRORS:
        if rx.search(raw):
            return text
    return raw


def _is_retryable(exc: Exception) -> bool:
    """Обрыв/403 от googlevideo — лечится ретраем; «видео недоступно» — нет."""
    return not re.search(r"\b(?:401|403)\b", str(exc)) and bool(_RETRYABLE_RE.search(str(exc)))


class _Logger:
    """yt-dlp пишет в stdout сам — уводим всё в stderr, stdout только для JSON."""

    def debug(self, msg: str) -> None:
        pass

    def info(self, msg: str) -> None:
        pass

    def warning(self, msg: str) -> None:
        sys.stderr.write(f"WARNING: {_ANSI_RE.sub('', msg)}\n")

    def error(self, msg: str) -> None:
        sys.stderr.write(f"{_ANSI_RE.sub('', msg)}\n")


def _base_opts() -> dict:
    opts: dict = {
        "quiet": True,
        "no_warnings": False,
        "noprogress": True,
        "logger": _Logger(),
    }
    ffmpeg = os.environ.get("YTDL_FFMPEG")
    if ffmpeg:
        opts["ffmpeg_location"] = ffmpeg
    return opts


# --------------------------------------------------------------------------- #
#  Разведка ссылки                                                             #
# --------------------------------------------------------------------------- #
def _fsize(f: dict, duration: float | None = None) -> int | None:
    size = f.get("filesize") or f.get("filesize_approx")
    if not size and duration and f.get("tbr"):
        size = int(f["tbr"] * 1000 / 8 * duration)   # HLS-форматы размер не сообщают
    return size


def _quality_label(h: int) -> tuple[str, str]:
    if h >= 4320:
        return f"8K ({h}p)", "8K"
    if h >= 2160:
        return f"4K ({h}p)", "4K"
    if h >= 1440:
        return f"2K ({h}p)", "2K"
    if h >= 1080:
        return f"Full HD ({h}p)", "HD"
    if h >= 720:
        return f"HD ({h}p)", "HD"
    if h >= 480:
        return f"SD ({h}p)", "SD"
    return f"{h}p", ""


def _thumb(info: dict) -> str | None:
    vid = info.get("id")
    ie = (info.get("ie_key") or info.get("extractor_key") or "").lower()
    if vid and "youtube" in ie and not info.get("thumbnail"):
        return f"https://i.ytimg.com/vi/{vid}/mqdefault.jpg"
    if info.get("thumbnail"):
        return info["thumbnail"]
    thumbs = [t for t in (info.get("thumbnails") or []) if t.get("url")]
    return thumbs[-1]["url"] if thumbs else None


def resolve_entry_url(entry: dict) -> str:
    url = entry.get("url") or ""
    if url.startswith("http"):
        return url
    vid = entry.get("id")
    ie = (entry.get("ie_key") or "").lower()
    if vid and "youtube" in ie:
        return f"https://www.youtube.com/watch?v={vid}"
    return entry.get("webpage_url") or url or (vid or "")


def describe_video(info: dict, url: str) -> dict:
    """Курирует сырой список форматов в короткое меню качеств (как formats.analyze бота)."""
    formats = info.get("formats") or []
    dur = info.get("duration")
    videos = [f for f in formats if f.get("vcodec") not in (None, "none") and f.get("height")]
    audios = [f for f in formats
              if f.get("acodec") not in (None, "none") and f.get("vcodec") in (None, "none")]
    best_audio = max(audios, key=lambda f: ((f.get("abr") or 0), (_fsize(f, dur) or 0)), default=None)
    audio_size = _fsize(best_audio, dur) if best_audio else None

    qualities = []
    for h in sorted({int(f["height"]) for f in videos}, reverse=True):
        if h < 144:
            continue
        cands = [f for f in videos if int(f["height"]) == h]
        # m3u8 не трогаем, если есть прямые https-потоки: их и выберет yt-dlp
        direct = [f for f in cands if not str(f.get("protocol", "")).startswith("m3u8")] or cands
        bv = max(direct, key=lambda f: ((f.get("tbr") or 0), (_fsize(f, dur) or 0)))
        vs = _fsize(bv, dur)
        progressive = bv.get("acodec") not in (None, "none")
        size = vs if progressive else ((vs + (audio_size or 0)) if vs is not None else None)
        label, badge = _quality_label(h)
        qualities.append({"height": h, "label": label, "badge": badge, "size": size,
                          "fps": bv.get("fps")})
        if len(qualities) >= 7:
            break

    return {
        "kind": "video",
        "id": info.get("id"),
        "title": info.get("title") or "Без названия",
        "uploader": info.get("uploader") or info.get("channel") or "",
        "extractor": info.get("extractor_key") or info.get("extractor") or "",
        "duration": info.get("duration"),
        "views": info.get("view_count"),
        "thumbnail": _thumb(info),
        "url": info.get("webpage_url") or url,
        "qualities": qualities,
        "audio_size": audio_size,
        "has_audio": best_audio is not None or any(
            f.get("acodec") not in (None, "none") for f in formats),
        "is_live": bool(info.get("is_live")),
    }


def describe_playlist(info: dict, url: str) -> dict:
    entries = []
    for e in info.get("entries") or []:
        if not e:
            continue
        entries.append({
            "id": e.get("id") or "",
            "title": e.get("title") or e.get("id") or "—",
            "url": resolve_entry_url(e),
            "duration": e.get("duration"),
            "uploader": e.get("uploader") or e.get("channel") or "",
            "thumbnail": _thumb(e),
        })
    return {
        "kind": "playlist",
        "id": info.get("id"),
        "title": info.get("title") or "Плейлист",
        "uploader": info.get("uploader") or info.get("channel") or "",
        "url": info.get("webpage_url") or url,
        "thumbnail": entries[0]["thumbnail"] if entries else None,
        "entries": entries,
    }


def _hls_session(a: argparse.Namespace):
    import hls
    hls.JOBS = max(1, a.threads)   # пул соединений сессии и число потоков сегментов
    return hls, hls.build_session(referer=a.referer, cookies=a.cookies, headers=a.header)


# Видеосайты: страница, а не файл — спрашивать сервер о типе незачем (и некоторые режут такие запросы)
_VIDEO_SITES = re.compile(
    r"(^|\.)(youtube\.com|youtu\.be|vk\.com|vkvideo\.ru|vk\.ru|rutube\.ru|dzen\.ru|tiktok\.com|"
    r"dailymotion\.com|twitch\.tv|instagram\.com|ok\.ru|reddit\.com|bilibili\.com|bilibili\.tv|"
    r"soundcloud\.com|coub\.com|x\.com|twitter\.com|facebook\.com|fb\.watch|vimeo\.com)$", re.I)


def _probe_file(a: argparse.Namespace):
    """(direct, session, сведения) если по ссылке файл; иначе None — пусть разбирается yt-dlp."""
    from urllib.parse import urlparse
    host = urlparse(a.url).hostname or ""
    if not a.url.lower().startswith(("http://", "https://")) or _VIDEO_SITES.search(host):
        return None
    _, session = _hls_session(a)
    import direct
    try:
        info = direct.probe(a.url, session)
    except Exception:  # noqa: BLE001
        return None   # сервер не ответил на короткий запрос — yt-dlp попробует сам и объяснит ошибку
    if info["is_page"]:
        a.is_page = True
        return None
    return direct, session, info


def _direct_error(exc: Exception) -> str:
    if type(exc).__name__ in ("DirectError", "NoSpaceError"):
        return str(exc)
    return human_error(exc)


def cmd_inspect_file(a: argparse.Namespace) -> int:
    try:
        import direct
        _, session = _hls_session(a)
        data = direct.inspect(a.url, session, a.threads)
    except Exception as exc:  # noqa: BLE001
        emit(event="error", message=_direct_error(exc), raw=clean_message(exc))
        return 1
    emit(event="info", **data)
    return 0


def cmd_download_file(a: argparse.Namespace) -> int:
    out_dir = os.path.expanduser(a.dir)
    os.makedirs(out_dir, exist_ok=True)
    try:
        import direct
        _, session = _hls_session(a)
        direct.download(a.url, out_dir, a.name, a.threads, session, emit)
    except Exception as exc:  # noqa: BLE001
        emit(event="error", message=_direct_error(exc), raw=clean_message(exc))
        return 1
    return 0


def cmd_inspect_hls(a: argparse.Namespace) -> int:
    try:
        hls, session = _hls_session(a)
        data = hls.inspect(a.url, session, a.base_url)
    except Exception as exc:  # noqa: BLE001
        emit(event="error", message=_hls_error(exc), raw=clean_message(exc))
        return 1
    emit(event="info", **data)
    return 0


def _hls_error(exc: Exception) -> str:
    status = getattr(exc, "status", None)
    if status in (401, 403):
        return f"來源拒絕存取（HTTP {status}）。"
    if status in (404, 410):
        return "Плейлист не найден (HTTP %d): ссылки на .m3u8 часто временные — возьмите свежую." % status
    if type(exc).__name__ == "NoSpaceError":
        return str(exc)
    return human_error(exc)


def cmd_download_hls(a: argparse.Namespace) -> int:
    out_dir = os.path.expanduser(a.dir)
    os.makedirs(out_dir, exist_ok=True)
    try:
        hls, session = _hls_session(a)
        hls.download(a.url, out_dir, a.name, a.format, a.height, a.variant, a.bitrate,
                     session, a.base_url, emit)
    except Exception as exc:  # noqa: BLE001
        emit(event="error", message=_hls_error(exc), raw=clean_message(exc))
        return 1
    return 0


def cmd_inspect(url: str, is_page: bool = False) -> int:
    opts = _base_opts()
    opts.update({"extract_flat": "in_playlist", "skip_download": True})
    try:
        with YoutubeDL(opts) as ydl:
            info = ydl.extract_info(url, download=False)
    except Exception as exc:  # noqa: BLE001
        message = human_error(exc)
        if is_page and re.search(r"unsupported url", str(exc), re.I):
            message = ("По ссылке обычная веб-страница: видео на ней не найдено, и это не файл. "
                       "Если на странице есть кнопка «Скачать» — скопируйте её адрес "
                       "(правый клик → «Скопировать адрес ссылки») и вставьте сюда.")
        emit(event="error", message=message, raw=clean_message(exc))
        return 1
    if not info:
        emit(event="error", message="Не удалось получить сведения о ссылке.")
        return 1
    if info.get("_type") == "playlist":
        data = describe_playlist(info, url)
        if not data["entries"]:
            emit(event="error", message="Плейлист пуст или недоступен.")
            return 1
    else:
        data = describe_video(info, url)
    emit(event="info", **data)
    return 0


# --------------------------------------------------------------------------- #
#  Скачивание                                                                  #
# --------------------------------------------------------------------------- #
def build_opts(fmt: str, height: int, out_dir: str, bitrate: int, compat: bool) -> dict:
    opts = _base_opts()
    opts.update({
        "outtmpl": os.path.join(out_dir, "%(title).100B.%(ext)s"),
        "noplaylist": True,           # каждый элемент качаем как одиночный
        "windowsfilenames": True,     # безопасные имена файлов
        "retries": 10,
        "fragment_retries": 10,
        "concurrent_fragment_downloads": THREADS,
        "continuedl": True,           # дописывать .part, а не начинать заново
        "updatetime": False,          # дата файла — момент скачивания, а не загрузки на YouTube
    })
    cap = f"[height<={height}]" if height > 0 else ""
    if fmt in ("mp3", "m4a"):
        opts["format"] = "ba[ext=m4a]/ba/b" if fmt == "m4a" else "ba/b"
        opts["postprocessors"] = [
            {"key": "FFmpegExtractAudio", "preferredcodec": fmt, "preferredquality": str(bitrate)},
            {"key": "FFmpegMetadata"},
        ]
    elif fmt == "webm":
        opts["format"] = f"bv*{cap}[ext=webm]+ba[ext=webm]/bv*{cap}+ba/b{cap}/bv*+ba/b"
        opts["merge_output_format"] = "webm/mkv"
        opts["postprocessors"] = [{"key": "FFmpegMetadata"}]
    else:  # mp4
        opts["format"] = f"bv*{cap}+ba/b{cap}/bv*+ba/b"
        opts["merge_output_format"] = "mp4"
        opts["postprocessors"] = [{"key": "FFmpegMetadata"}]
        if compat:
            # При равном разрешении — H.264 + AAC: такой MP4 играет QuickTime и превью Finder.
            # 4K/2K на YouTube бывают только в VP9/AV1 — там разрешение важнее кодека.
            opts["format_sort"] = ["res", "fps", "vcodec:h264", "acodec:aac"]
    return opts


def cmd_download(a: argparse.Namespace) -> int:
    out_dir = os.path.expanduser(a.dir)
    os.makedirs(out_dir, exist_ok=True)
    opts = build_opts(a.format, a.height, out_dir, a.bitrate, a.compat)
    opts["concurrent_fragment_downloads"] = max(1, a.threads)

    # Прогресс считаем по каждому формату отдельно: видео и звук качаются порознь.
    downloaded: dict[str, int] = {}
    totals: dict[str, int] = {}
    plan: dict[str, int] = {}
    files: set[str] = set()
    final_paths: list[str] = []
    last_emit = [0.0]
    state = {"speed": None, "eta": None}

    def _overall() -> tuple[int, int]:
        keys = set(plan) | set(totals) | set(downloaded)
        done = sum(downloaded.values())
        total = sum(totals.get(k) or plan.get(k) or 0 for k in keys)
        return done, max(total, done)

    def _hook(d: dict) -> None:
        info = d.get("info_dict") or {}
        fid = str(info.get("format_id") or d.get("filename") or "?")
        for key in ("tmpfilename", "filename"):
            path = d.get(key)
            if path and path not in files:
                files.add(path)
                emit(event="file", path=path)
        got = d.get("downloaded_bytes") or 0
        if got > downloaded.get(fid, 0):
            downloaded[fid] = got
        total = d.get("total_bytes") or d.get("total_bytes_estimate")
        if total:
            totals[fid] = int(total)
        if d.get("status") == "finished":
            totals[fid] = max(downloaded.get(fid, 0), totals.get(fid, 0))
            downloaded[fid] = totals[fid]
        state["speed"] = d.get("speed")
        state["eta"] = d.get("eta")
        now = time.monotonic()
        if d.get("status") == "finished" or now - last_emit[0] >= EMIT_EVERY:
            last_emit[0] = now
            done, total_all = _overall()
            emit(event="progress", downloaded=done, total=total_all,
                 speed=state["speed"], eta=state["eta"],
                 part=min(len([k for k in downloaded if totals.get(k) == downloaded[k]]) + 1,
                          max(len(plan), 1)),
                 parts=max(len(plan), 1))

    def _pp_hook(d: dict) -> None:
        if d.get("status") != "started":
            return
        name = d.get("postprocessor") or ""
        stage = {"Merger": "merging", "ExtractAudio": "converting",
                 "FFmpegMetadata": "finishing", "MoveFiles": "finishing"}.get(name)
        if stage:
            emit(event="stage", stage=stage)

    def _post_hook(path: str) -> None:
        final_paths.append(path)

    opts["progress_hooks"] = [_hook]
    opts["postprocessor_hooks"] = [_pp_hook]
    opts["post_hooks"] = [_post_hook]

    stale = 0   # сколько заходов подряд не сдвинули байты
    for attempt in range(1, a.attempts + 1):
        before = sum(downloaded.values())
        try:
            with YoutubeDL(opts) as ydl:
                # Каждый заход заново извлекает ссылку — в этом и лечение 403.
                info = ydl.extract_info(a.url, download=False)
                if info and info.get("_type") == "playlist":
                    raise ValueError("Это плейлист — выберите элементы в разделе «Плейлисты».")
                requested = (info or {}).get("requested_formats") or [info or {}]
                plan.clear()
                for f in requested:
                    if f.get("format_id"):
                        plan[str(f["format_id"])] = _fsize(f, (info or {}).get("duration")) or 0
                if attempt == 1:
                    need = sum(plan.values()) * (2 if len(plan) > 1 or a.format in ("mp3", "m4a") else 1)
                    free = shutil.disk_usage(out_dir).free
                    if need and free < need + 200 * 1024 ** 2:
                        raise RuntimeError(
                            ("Не хватает места на диске: нужно ~%.1f ГБ, свободно %.1f ГБ. "
                             "Освободите место и нажмите «Повторить»." % (need / 1024 ** 3, free / 1024 ** 3))
                            .replace(".", ",", 2))
                emit(event="stage", stage="downloading", title=(info or {}).get("title"),
                     thumbnail=_thumb(info or {}), parts=max(len(plan), 1))
                ydl.process_ie_result(info, download=True)
                path = final_paths[-1] if final_paths else ydl.prepare_filename(info)
            size = os.path.getsize(path) if path and os.path.exists(path) else None
            emit(event="done", path=path, size=size, expected_duration=(info or {}).get("duration"),
                 expect_video=a.format in ("mp4", "webm"), expect_audio=a.format in ("mp3", "m4a"))
            return 0
        except Exception as exc:  # noqa: BLE001
            if not _is_retryable(exc) or attempt == a.attempts:
                emit(event="error", message=human_error(exc), raw=clean_message(exc))
                return 1
            stale = 0 if sum(downloaded.values()) > before else stale + 1
            if stale >= 2:  # два захода подряд без прогресса — дальше бессмысленно
                emit(event="error", message=human_error(exc), raw=clean_message(exc))
                return 1
            emit(event="retry", attempt=attempt + 1, attempts=a.attempts,
                 reason=clean_message(exc)[:80], downloaded=sum(downloaded.values()))
            time.sleep(RETRY_PAUSE)
    return 1


def main() -> int:
    p = argparse.ArgumentParser(prog="engine")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("version")
    pi = sub.add_parser("inspect")
    pi.add_argument("url")
    pd = sub.add_parser("download")
    for sp in (pi, pd):   # HLS: заголовки для серверов, которые без них отдают 403
        sp.add_argument("--referer")
        sp.add_argument("--cookies")
        sp.add_argument("--header", action="append")
        sp.add_argument("--base-url")
        sp.add_argument("--hls", action="store_true", help="считать ссылку HLS-плейлистом")
        sp.add_argument("--file", action="store_true", help="качать как файл, без yt-dlp")
        sp.add_argument("--threads", type=int, default=THREADS, help="потоков на загрузку")
    pd.add_argument("--url", required=True)
    pd.add_argument("--format", choices=["mp4", "webm", "mp3", "m4a"], default="mp4")
    pd.add_argument("--height", type=int, default=0, help="0 — максимальное качество")
    pd.add_argument("--dir", default=str(DEFAULT_ROOT))
    pd.add_argument("--bitrate", type=int, default=192)
    pd.add_argument("--compat", action="store_true", help="предпочитать H.264/AAC")
    pd.add_argument("--attempts", type=int, default=MAX_ATTEMPTS)
    pd.add_argument("--name", help="имя файла: без расширения для HLS, полное для --file")
    pd.add_argument("--variant", type=int, help="номер варианта из master-плейлиста (HLS)")
    a = p.parse_args()

    if a.cmd == "download" and DEFAULT_ROOT in [Path(a.dir), *Path(a.dir).parents] and not DEFAULT_ROOT.is_dir():
        emit(event="error", message="找不到 Transcend 下載資料夾，請先掛載硬碟。")
        return 1
    if a.cmd == "version":
        emit(event="version", yt_dlp=YTDLP_VERSION, python=sys.version.split()[0])
        return 0
    import hls
    use_hls = a.hls or (hls.is_hls(a.url) and not a.file)
    if use_hls:
        return cmd_inspect_hls(a) if a.cmd == "inspect" else cmd_download_hls(a)
    if a.file:
        return cmd_inspect_file(a) if a.cmd == "inspect" else cmd_download_file(a)
    a.is_page = False
    found = _probe_file(a)
    # Прямой .mp4/.mp3, а просят другой аудиоформат (пакет ссылок) — нужна конвертация, это yt-dlp
    if found and a.cmd == "download" and a.format in ("mp3", "m4a") \
            and found[2]["mime"].startswith(("video/", "audio/")):
        found = None
    if a.cmd == "inspect":
        return cmd_inspect_file(a) if found else cmd_inspect(a.url, a.is_page)
    return cmd_download_file(a) if found else cmd_download(a)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
