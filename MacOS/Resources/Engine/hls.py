"""HLS (.m3u8) для GetTheFile — ядро m3u8dl.py, приспособленное к событиям JSON.

Цепочка та же, что в m3u8dl: master-плейлист → выбор качества → media-плейлист →
сегменты в несколько потоков (с повторами и докачкой) → расшифровка AES-128 →
склейка → ремукс в mp4 через `ffmpeg -c copy`. SAMPLE-AES и DRM не поддерживаются.

Сегменты лежат в папке `<имя>.parts` рядом с результатом: пауза = процесс убит,
продолжение = тот же запуск, уже скачанные сегменты пропускаются.
"""
from __future__ import annotations

import json
import hashlib
import os
import re
import shutil
import subprocess
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from urllib.parse import urljoin, urlparse

import requests

try:  # yt-dlp[default] ставит pycryptodomex; m3u8dl использовал pycryptodome
    from Cryptodome.Cipher import AES
except ImportError:  # pragma: no cover
    try:
        from Crypto.Cipher import AES
    except ImportError:
        AES = None

DEFAULT_UA = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/124.0 Safari/537.36"
)
JOBS = 8

# Имена, которые ничего не говорят о содержимом: почти любой CDN называет так плейлист
GENERIC_NAMES = {
    "index", "master", "manifest", "playlist", "chunklist",
    "video", "media", "stream", "main", "hls", "out",
}


def is_hls(source: str) -> bool:
    s = source.lower()
    return ".m3u8" in s or (os.path.isfile(source) and s.endswith((".m3u8", ".m3u")))


# --------------------------------------------------------------------------- #
#  Модель                                                                      #
# --------------------------------------------------------------------------- #
@dataclass
class EncryptionKey:
    method: str
    uri: str | None = None
    iv: bytes | None = None
    _cached: bytes | None = field(default=None, repr=False)
    _lock: threading.Lock = field(default_factory=threading.Lock, repr=False)

    def key_bytes(self, session: requests.Session) -> bytes:
        with self._lock:   # сегменты качаются в потоках — ключ берём один раз
            if self._cached is None:
                if self.uri is None:
                    raise ValueError("В #EXT-X-KEY нет URI ключа")
                self._cached = fetch_bytes(session, self.uri)
            return self._cached


@dataclass
class Segment:
    index: int
    url: str
    duration: float = 0.0
    key: EncryptionKey | None = None
    byte_range: tuple[int, int] | None = None
    media_sequence: int = 0
    prefix: str = ""          # «a» — сегменты отдельной аудиодорожки


@dataclass
class Variant:
    url: str
    bandwidth: int = 0
    resolution: str = ""
    codecs: str = ""
    audio_group: str = ""     # AUDIO="…" — звук лежит отдельной дорожкой (#EXT-X-MEDIA)

    @property
    def key(self) -> str:
        """Опознавательный знак варианта: URL с токенами меняется, а битрейт и кадр — нет."""
        return f"{self.bandwidth}:{self.resolution}:{self.codecs}"

    @property
    def height(self) -> int:
        m = re.search(r"\d+x(\d+)", self.resolution)
        return int(m.group(1)) if m else 0

    @property
    def label(self) -> str:
        if self.height:
            return f"{self.height}p"
        if self.bandwidth:
            return f"{self.bandwidth // 1000} kbps"
        return "Поток"


# --------------------------------------------------------------------------- #
#  Сеть                                                                        #
# --------------------------------------------------------------------------- #
def build_session(referer: str | None = None, cookies: str | None = None,
                  user_agent: str | None = None, headers: list[str] | None = None) -> requests.Session:
    s = requests.Session()
    s.headers["User-Agent"] = user_agent or DEFAULT_UA
    if referer:
        s.headers["Referer"] = referer
        parsed = urlparse(referer)
        if parsed.scheme and parsed.netloc:
            s.headers["Origin"] = f"{parsed.scheme}://{parsed.netloc}"
    for raw in headers or []:
        name, _, value = raw.partition(":")
        if name.strip():
            s.headers[name.strip()] = value.strip()
    if cookies:
        for pair in cookies.split(";"):
            name, _, value = pair.strip().partition("=")
            if name:
                s.cookies.set(name, value)
    # пул соединений под число потоков, иначе urllib3 сыплет «pool is full»
    adapter = requests.adapters.HTTPAdapter(pool_connections=JOBS, pool_maxsize=JOBS * 2)
    s.mount("http://", adapter)
    s.mount("https://", adapter)
    return s


class NoSpaceError(RuntimeError):
    """Не хватает места на диске — сегменты сохраняем, чтобы повтор не качал заново."""


def _gb(n: float) -> str:
    return f"{n / 1024 ** 3:.1f} ГБ".replace(".", ",")


def ensure_space(path: str, need: int, what: str) -> None:
    free = shutil.disk_usage(path).free
    reserve = 200 * 1024 ** 2   # запас, чтобы не выбрать диск в ноль — системе тоже нужно место
    if free < need + reserve:
        raise NoSpaceError(f"Не хватает места на диске для {what}: нужно ~{_gb(need)}, свободно {_gb(free)}. "
                           f"Освободите ещё ~{_gb(need + reserve - free)} и нажмите «Повторить» — "
                           f"уже скачанное заново не качается.")


class HTTPFailure(RuntimeError):
    def __init__(self, message: str, status: int | None = None):
        super().__init__(message)
        self.status = status


def fetch_bytes(session: requests.Session, url: str, byte_range: tuple[int, int] | None = None,
                retries: int = 5, timeout: int = 30) -> bytes:
    """Скачивает URL целиком, с повторами и экспоненциальной паузой 1-2-4-8 с."""
    headers = {}
    if byte_range:
        length, offset = byte_range
        headers["Range"] = f"bytes={offset}-{offset + length - 1}"
    last: Exception | None = None
    status = None
    for attempt in range(retries):
        try:
            r = session.get(url, headers=headers, timeout=timeout)
            r.raise_for_status()
            return r.content
        except requests.HTTPError as e:
            last = e
            status = e.response.status_code if e.response is not None else None
            if status in (401, 403, 404, 410):   # доступ закрыт — повтор не поможет
                break
        except requests.RequestException as e:
            last = e
        time.sleep(min(2 ** attempt, 8))
    raise HTTPFailure(f"Не удалось скачать {url}: {last}", status)


def fetch_text(session: requests.Session, url: str) -> str:
    return fetch_bytes(session, url).decode("utf-8", errors="replace")


# --------------------------------------------------------------------------- #
#  Парсер                                                                      #
# --------------------------------------------------------------------------- #
def parse_attributes(line: str) -> dict[str, str]:
    """BANDWIDTH=800000,RESOLUTION=1280x720,CODECS="avc1,mp4a" — запятые в кавычках не режем."""
    return {m.group(1): m.group(2).strip('"')
            for m in re.finditer(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)', line)}


def is_master_playlist(text: str) -> bool:
    return "#EXT-X-STREAM-INF" in text


def parse_master(text: str, base_url: str) -> list[Variant]:
    variants: list[Variant] = []
    lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
    for i, line in enumerate(lines):
        if not line.startswith("#EXT-X-STREAM-INF"):
            continue
        attrs = parse_attributes(line)
        for nxt in lines[i + 1:]:
            if not nxt.startswith("#"):
                variants.append(Variant(url=urljoin(base_url, nxt),
                                        bandwidth=int(attrs.get("BANDWIDTH", 0) or 0),
                                        resolution=attrs.get("RESOLUTION", ""),
                                        codecs=attrs.get("CODECS", ""),
                                        audio_group=attrs.get("AUDIO", "")))
                break
    # от худшего к лучшему: по высоте, затем по битрейту
    return sorted(variants, key=lambda v: (v.height, v.bandwidth))


def parse_audio_renditions(text: str, base_url: str) -> dict[str, list[dict]]:
    """#EXT-X-MEDIA:TYPE=AUDIO — отдельные звуковые дорожки по группам (у вариантов AUDIO="группа")."""
    groups: dict[str, list[dict]] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line.startswith("#EXT-X-MEDIA:"):
            continue
        attrs = parse_attributes(line.split(":", 1)[1])
        if attrs.get("TYPE") != "AUDIO" or not attrs.get("URI"):
            continue
        groups.setdefault(attrs.get("GROUP-ID", ""), []).append({
            "url": urljoin(base_url, attrs["URI"]),
            "default": attrs.get("DEFAULT", "").upper() == "YES",
            "name": attrs.get("NAME", ""),
        })
    return groups


def parse_media(text: str, base_url: str, prefix: str = "") -> tuple[list[Segment], Segment | None]:
    """Media-плейлист читается сверху вниз; теги действуют на ближайшую строку с URL."""
    segments: list[Segment] = []
    key: EncryptionKey | None = None
    duration = 0.0
    brange: tuple[int, int] | None = None
    next_offset = 0
    media_sequence = 0
    init: Segment | None = None
    index = 0
    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            continue
        if line.startswith("#EXT-X-MEDIA-SEQUENCE:"):
            media_sequence = int(line.split(":", 1)[1])
        elif line.startswith("#EXT-X-KEY:"):
            attrs = parse_attributes(line.split(":", 1)[1])
            method = attrs.get("METHOD", "NONE")
            if method == "NONE":
                key = None
            else:
                iv_hex = attrs.get("IV")
                key = EncryptionKey(method=method,
                                    uri=urljoin(base_url, attrs["URI"]) if attrs.get("URI") else None,
                                    iv=bytes.fromhex(iv_hex[2:]) if iv_hex else None)
        elif line.startswith("#EXT-X-MAP:"):
            attrs = parse_attributes(line.split(":", 1)[1])
            if attrs.get("URI"):
                # init может быть куском общего файла: BYTERANGE="616@0". Без диапазона
                # скачался бы весь файл целиком — и звук/видео задвоились бы после склейки.
                rng = None
                if attrs.get("BYTERANGE"):
                    length_str, _, offset_str = attrs["BYTERANGE"].partition("@")
                    rng = (int(length_str), int(offset_str or 0))
                init = Segment(index=-1, url=urljoin(base_url, attrs["URI"]), byte_range=rng, prefix=prefix)
        elif line.startswith("#EXTINF:"):
            duration = float(line.split(":", 1)[1].split(",")[0])
        elif line.startswith("#EXT-X-BYTERANGE:"):
            length_str, _, offset_str = line.split(":", 1)[1].partition("@")
            length = int(length_str)
            offset = int(offset_str) if offset_str else next_offset
            brange = (length, offset)
            next_offset = offset + length
        elif not line.startswith("#"):
            segments.append(Segment(index=index, url=urljoin(base_url, line), duration=duration,
                                    key=key, byte_range=brange, media_sequence=media_sequence + index,
                                    prefix=prefix))
            index += 1
            duration = 0.0
            brange = None
    return segments, init


def load_playlist(source: str, session: requests.Session, base_url: str | None) -> tuple[str, str]:
    if re.match(r"^https?://", source):
        return fetch_text(session, source), source
    with open(source, "r", encoding="utf-8", errors="replace") as f:
        text = f.read()
    if not base_url and not re.search(r"^https?://", text, re.M):
        raise ValueError("В локальном плейлисте относительные пути — укажите базовый URL в заголовках.")
    return text, base_url or ""


def default_title(source: str) -> str:
    """«…/lesson-12/720p/index.m3u8» → «lesson-12»: служебные имена и метки качества пропускаем."""
    path = urlparse(source).path if re.match(r"^https?://", source) else source
    for raw in reversed([p for p in path.split("/") if p]):
        stem = re.split(r"[.:]", raw)[0]
        stem = re.sub(r"[^\w-]", "_", stem).strip("_-")
        if re.fullmatch(r"\d+p?|\d+x\d+", stem):
            continue
        if stem and stem.lower() not in GENERIC_NAMES:
            return stem
    return "video"


# --------------------------------------------------------------------------- #
#  Разведка                                                                    #
# --------------------------------------------------------------------------- #
def inspect(source: str, session: requests.Session, base_url: str | None) -> dict:
    text, base = load_playlist(source, session, base_url)
    qualities = []
    duration = 0.0
    if is_master_playlist(text):
        variants = parse_master(text, base)
        if not variants:
            raise ValueError("Master-плейлист есть, но вариантов качества в нём не нашлось.")
        try:   # длительность одинаковая у всех вариантов — нужна только для оценки размера
            segs, _ = parse_media(fetch_text(session, variants[-1].url), variants[-1].url)
            duration = sum(s.duration for s in segs)
        except Exception:  # noqa: BLE001
            duration = 0.0
        heights = [v.height for v in variants]
        for idx in reversed(range(len(variants))):
            v = variants[idx]
            h = v.height
            # одна высота в нескольких битрейтах/кодеках — различаем по битрейту
            extra = f" · {v.bandwidth / 1e6:.1f} Мбит/с".replace(".", ",") if heights.count(h) > 1 and v.bandwidth else ""
            badge = "4K" if h >= 2160 else "2K" if h >= 1440 else "HD" if h >= 720 else "SD" if h >= 480 else ""
            label = {2160: "4K", 1440: "2K", 1080: "Full HD", 720: "HD", 480: "SD"}.get(h)
            qualities.append({
                "height": h, "variant": idx,
                "label": (f"{label} ({h}p)" if label else v.label) + extra,
                "badge": badge,
                "size": int(v.bandwidth * duration / 8) if duration and v.bandwidth else None,
                "fps": None,
            })
        encrypted = None
    else:
        segs, _ = parse_media(text, base)
        if not segs:
            raise ValueError("В плейлисте не найдено ни одного сегмента.")
        duration = sum(s.duration for s in segs)
        encrypted = any(s.key for s in segs)
    return {
        "kind": "video", "id": None, "title": default_title(source), "uploader": "",
        "extractor": "HLS", "duration": duration or None, "views": None, "thumbnail": None,
        "url": source, "qualities": qualities, "audio_size": None, "has_audio": True,
        "is_live": "#EXT-X-ENDLIST" not in text and not is_master_playlist(text),
        "hls": True, "encrypted": encrypted,
    }


# --------------------------------------------------------------------------- #
#  Загрузка                                                                    #
# --------------------------------------------------------------------------- #
def decrypt(data: bytes, seg: Segment, session: requests.Session) -> bytes:
    key = seg.key
    if key.method != "AES-128":
        raise RuntimeError(f"Шифрование {key.method} не поддерживается (DRM).")
    if AES is None:
        raise RuntimeError("Поток зашифрован, а модуль AES не установлен — переустановите движок.")
    # без IV в теге стандарт HLS велит брать номер сегмента big-endian
    iv = key.iv or seg.media_sequence.to_bytes(16, "big")
    plain = AES.new(key.key_bytes(session), AES.MODE_CBC, iv).decrypt(data)
    if plain:
        pad = plain[-1]
        if 1 <= pad <= 16 and plain[-pad:] == bytes([pad]) * pad:
            plain = plain[:-pad]
    return plain


def segment_path(tmp_dir: str, seg: Segment) -> str:
    return os.path.join(tmp_dir, f"{seg.prefix}{seg.index:06d}.part")


def download_segment(session: requests.Session, seg: Segment, tmp_dir: str) -> tuple[int, bool]:
    """Возвращает (размер, был ли сегмент уже на диске)."""
    path = segment_path(tmp_dir, seg)
    if os.path.exists(path) and os.path.getsize(path) > 0:
        return os.path.getsize(path), True
    data = fetch_bytes(session, seg.url, byte_range=seg.byte_range)
    if seg.key:
        data = decrypt(data, seg, session)
    tmp = path + ".tmp"   # запись через переименование: обрыв не оставит «полусегмент»
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, path)
    return len(data), False


def pick_variant(variants: list[Variant], height: int, index: int | None) -> Variant:
    if index is not None and 0 <= index < len(variants):
        return variants[index]
    if height <= 0 or not any(v.height for v in variants):
        return variants[-1]
    # ближайшая высота; среди равных — с большим битрейтом
    return min(variants, key=lambda v: (abs(v.height - height), -v.bandwidth))


def unique_path(path: str) -> str:
    if not os.path.exists(path):
        return path
    stem, ext = os.path.splitext(path)
    n = 2
    while os.path.exists(f"{stem} ({n}){ext}"):
        n += 1
    return f"{stem} ({n}){ext}"


def _stream_parts(parts: list[str], dst_stdin) -> None:
    for path in parts:
        with open(path, "rb") as f:
            shutil.copyfileobj(f, dst_stdin, length=1024 * 1024)


def _run_ffmpeg(cmd: list[str], parts: list[str], tmp_dir: str) -> tuple[int, str]:
    """ffmpeg читает склейку сегментов из stdin: промежуточный merged.bin на диске не нужен."""
    err_path = os.path.join(tmp_dir, "ffmpeg.log")
    with open(err_path, "wb") as err:
        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=err)
        try:
            _stream_parts(parts, proc.stdin)
        except BrokenPipeError:
            pass   # ffmpeg упал раньше — причина будет в логе
        finally:
            try:
                proc.stdin.close()
            except BrokenPipeError:
                pass
        code = proc.wait()
    with open(err_path, "r", encoding="utf-8", errors="replace") as f:
        log = f.read().strip()
    os.remove(err_path)
    return code, log


def remux(parts: list[str], audio_file: str | None, dst: str, ffmpeg: str, audio: str | None,
          bitrate: int, tmp_dir: str) -> None:
    """Видео-сегменты идут в ffmpeg через stdin; отдельная звуковая дорожка — файлом audio_file."""
    head = [ffmpeg, "-y", "-loglevel", "error"]
    feed = parts
    if audio:
        codec = ["-c:a", "libmp3lame"] if audio == "mp3" else ["-c:a", "aac"]
        if audio_file:   # звук отдельно — видео не нужно вовсе
            feed = []
            src = ["-i", audio_file]
        else:
            src = ["-i", "pipe:0"]
        attempts = [head + src + ["-vn"] + codec + ["-b:a", f"{bitrate}k", dst]]
    else:
        src = ["-i", "pipe:0"]
        if audio_file:
            src += ["-i", audio_file, "-map", "0:v:0", "-map", "1:a:0"]
        tail = ["-c", "copy", "-movflags", "+faststart", dst]
        # ADTS (в TS) → ASC (в MP4); если звук не AAC — второй заход без фильтра
        attempts = [head + src + ["-bsf:a", "aac_adtstoasc"] + tail, head + src + tail]
    log = ""
    for cmd in attempts:
        code, log = _run_ffmpeg(cmd, feed, tmp_dir)
        if code == 0:
            return
        if os.path.exists(dst):
            os.remove(dst)   # недописанный файл ffmpeg — наш, оставлять битый mp4 незачем
        if "No space left" in log:
            break
    if "No space left" in log:
        raise NoSpaceError("Не хватает места на диске для склейки. Освободите место и нажмите «Повторить» — "
                           "сегменты сохранены, заново качать не придётся.")
    raise RuntimeError("ffmpeg не справился со склейкой: " + (log.splitlines()[-1] if log else "без подробностей")[:200])


def _resolve(source: str, session: requests.Session, base_url: str | None, height: int,
             variant_index: int | None) -> dict:
    """Плейлисты для загрузки: media-плейлист выбранного варианта и, если есть, отдельный звук."""
    text, base = load_playlist(source, session, base_url)
    plan = {"video": [text, base], "audio": None, "bandwidth": 0, "variant": "media"}
    if is_master_playlist(text):
        variants = parse_master(text, base)
        if not variants:
            raise ValueError("Master-плейлист есть, но вариантов качества в нём не нашлось.")
        v = pick_variant(variants, height, variant_index)
        plan["bandwidth"] = v.bandwidth
        plan["variant"] = v.key
        plan["video"] = [fetch_text(session, v.url), v.url]
        renditions = parse_audio_renditions(text, base).get(v.audio_group) if v.audio_group else None
        if renditions:
            r = next((x for x in renditions if x["default"]), renditions[0])
            plan["audio"] = [fetch_text(session, r["url"]), r["url"]]
    return plan


_OUR_FILE = re.compile(r"^(a?\d{6}\.part(\.tmp)?|a?init\.mp4(\.tmp)?|audio\.bin|merged\.bin|output\.\w+|ffmpeg\.log)$")


def _clear_segments(tmp_dir: str) -> None:
    """Сменилось качество — сегменты прошлого варианта не подходят. Удаляем только свои файлы."""
    for name in os.listdir(tmp_dir):
        if _OUR_FILE.match(name):
            os.remove(os.path.join(tmp_dir, name))


def _fetch_init(session: requests.Session, init: Segment | None, path: str) -> str | None:
    if not init:
        return None
    if not os.path.exists(path):
        data = fetch_bytes(session, init.url, byte_range=init.byte_range)
        with open(path + ".tmp", "wb") as f:
            f.write(data)
        os.replace(path + ".tmp", path)
    return path


def download(source: str, out_dir: str, name: str | None, fmt: str, height: int, variant_index: int | None,
             bitrate: int, session: requests.Session, base_url: str | None, emit) -> None:
    title = re.sub(r'[\\/:*?"<>|\n\r]+', " ", (name or default_title(source))).strip()[:120] or "video"
    ext = fmt if fmt in ("mp3", "m4a") else "mp4"
    # папка сегментов — по имени без уникализации, чтобы продолжение нашло её снова
    source_id = hashlib.sha256(source.encode()).hexdigest()[:12]
    tmp_dir = os.path.join(out_dir, f"{title}.{source_id}.parts")
    os.makedirs(tmp_dir, exist_ok=True)
    emit(event="file", path=tmp_dir)
    stale = os.path.join(tmp_dir, "merged.bin")   # хвост старой версии склейки — только место занимает
    if os.path.exists(stale):
        os.remove(stale)

    # Плейлисты кладём рядом с сегментами: ссылки .m3u8 обычно временные, и повтор после
    # ошибки склейки должен собрать уже скачанное, даже если ссылка успела протухнуть.
    cache_path = os.path.join(tmp_dir, "playlist.json")
    cached = None
    if os.path.exists(cache_path):
        try:
            with open(cache_path, "r", encoding="utf-8") as f:
                cached = json.load(f)
        except (OSError, ValueError):
            cached = None
    try:
        plan = _resolve(source, session, base_url, height, variant_index)
    except Exception:  # noqa: BLE001
        if not cached:
            raise
        plan = cached
    if cached and cached.get("variant") != plan.get("variant"):
        _clear_segments(tmp_dir)
    with open(cache_path, "w", encoding="utf-8") as f:
        json.dump(plan, f)

    segments, init_url = parse_media(plan["video"][0], plan["video"][1])
    if not segments:
        raise ValueError("В плейлисте не найдено ни одного сегмента.")
    audio_segments: list[Segment] = []
    audio_init_url = None
    if plan.get("audio"):
        audio_segments, audio_init_url = parse_media(plan["audio"][0], plan["audio"][1], prefix="a")
    if ext != "mp4" and audio_segments:
        segments, init_url = [], None   # нужен только звук — видео не качаем

    # Место: недокачанное + итоговый файл (для звука итог в разы меньше)
    if plan.get("bandwidth"):
        estimate = int(plan["bandwidth"] * sum(s.duration for s in segments or audio_segments) / 8)
        have = sum(os.path.getsize(segment_path(tmp_dir, s)) for s in segments + audio_segments
                   if os.path.exists(segment_path(tmp_dir, s)))
        output = estimate // 8 if ext != "mp4" else estimate
        ensure_space(out_dir, max(estimate - have, 0) + output, "загрузки и склейки")
    emit(event="stage", stage="downloading", title=title, thumbnail=None, parts=1)

    init_file = _fetch_init(session, init_url, os.path.join(tmp_dir, "init.mp4"))
    audio_init = _fetch_init(session, audio_init_url, os.path.join(tmp_dir, "ainit.mp4"))

    everything = segments + audio_segments
    total = len(everything)
    state = {"done": 0, "bytes": 0, "fresh": 0}
    lock = threading.Lock()
    started = time.monotonic()
    stop = threading.Event()

    def report() -> None:
        with lock:
            done, size, fresh = state["done"], state["bytes"], state["fresh"]
        elapsed = time.monotonic() - started
        speed = fresh / elapsed if elapsed > 0 and fresh else None
        estimate = int(size / done * total) if done else 0
        eta = (elapsed / max(done, 1)) * (total - done) if done else None
        emit(event="progress", downloaded=size, total=max(estimate, size), speed=speed, eta=eta,
             part=1, parts=1, segments=done, segments_total=total)

    def ticker() -> None:   # прогресс по часам, а не по событиям: сегменты приходят пачками
        while not stop.wait(0.3):
            report()

    t = threading.Thread(target=ticker, daemon=True)
    t.start()
    try:
        with ThreadPoolExecutor(max_workers=JOBS) as pool:
            futures = [pool.submit(download_segment, session, s, tmp_dir) for s in everything]
            try:
                for fut in as_completed(futures):
                    size, cached_seg = fut.result()
                    with lock:
                        state["done"] += 1
                        state["bytes"] += size
                        if not cached_seg:
                            state["fresh"] += size
            except BaseException:
                for f in futures:
                    f.cancel()
                raise
    finally:
        stop.set()
        t.join(timeout=1)
    report()

    parts = ([init_file] if init_file else []) + [segment_path(tmp_dir, s) for s in segments]
    audio_parts = ([audio_init] if audio_init else []) + [segment_path(tmp_dir, s) for s in audio_segments]
    total_bytes = sum(os.path.getsize(p) for p in parts + audio_parts)
    ffmpeg = os.environ.get("YTDL_FFMPEG") or shutil.which("ffmpeg")
    if not ffmpeg and (ext != "mp4" or audio_parts):
        raise RuntimeError("Не найден ffmpeg — установите его в «Проверке окружения» (меню «Загрузки»).")
    audio_bytes = sum(os.path.getsize(p) for p in audio_parts)
    ensure_space(out_dir, (total_bytes // 8 if ext != "mp4" else total_bytes) + audio_bytes, "склейки")

    emit(event="stage", stage="merging" if ext == "mp4" else "converting")
    if ffmpeg:
        audio_file = None
        if audio_parts:   # дорожка звука небольшая — склеиваем её в файл, видео идёт потоком
            audio_file = os.path.join(tmp_dir, "audio.bin")
            with open(audio_file, "wb") as dst:
                _stream_parts(audio_parts, dst)
        # пишем внутрь .parts и переименовываем в конце: пауза посреди склейки не оставит
        # битый файл под итоговым именем, а повтор просто начнёт склейку заново
        work = os.path.join(tmp_dir, f"output.{ext}")
        if os.path.exists(work):
            os.remove(work)
        remux(parts, audio_file, work, ffmpeg, ext if ext != "mp4" else None, bitrate, tmp_dir)
        final = unique_path(os.path.join(out_dir, f"{title}.{ext}"))
        os.replace(work, final)
    else:
        # без ffmpeg — сырая склейка (может плохо перематываться)
        final = unique_path(os.path.join(out_dir, f"{title}.{'mp4' if init_url else 'ts'}"))
        with open(final, "wb") as dst:
            _stream_parts(parts, dst)

    emit(event="done", path=final, size=os.path.getsize(final),
         expected_duration=sum(segment.duration for segment in segments or audio_segments),
         expect_video=ext == "mp4", expect_audio=bool(audio_parts) or ext != "mp4")
    shutil.rmtree(tmp_dir, ignore_errors=True)
