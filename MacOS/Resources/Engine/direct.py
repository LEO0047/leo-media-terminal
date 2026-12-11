"""Любые файлы по прямой ссылке для GetTheFile: многопоточная загрузка с докачкой.

Разведка — один запрос `GET Range: bytes=0-0`: по ответу 206 видно, умеет ли сервер отдавать
куски, и сразу известен полный размер (Content-Range). Веб-страницы (text/html) отдаём yt-dlp.

Если сервер понимает Range и размер известен, файл делится на куски, которые качают N потоков
и пишут каждый в своё место заранее размеченного файла `<имя>.gtf-<хэш>.part`. Освободившийся
поток забирает половину самого большого недокачанного куска — медленное соединение не держит
хвост загрузки. Где кто остановился, лежит рядом в `.part.json`: пауза = процесс убит,
продолжение = тот же запуск, уже скачанное не качается заново (если файл на сервере не сменился —
проверяем размер, ETag и Last-Modified). Сервер без Range — один поток; обрыв там означает
начать заново, это честно сообщаем в событии retry.
"""
from __future__ import annotations

import email.utils
import hashlib
import json
import mimetypes
import os
import re
import signal
import threading
import time
from urllib.parse import unquote, urlparse

import requests

import hls

MIN_SPLIT = 1024 * 1024          # не дробим куски мельче мегабайта
READ_BLOCK = 256 * 1024
SAVE_EVERY = 1.0                 # секунд между записями состояния
MAX_STALLS = 8                   # попыток подряд без единого байта — потом ошибка
TIMEOUT = (15, 30)               # соединение, чтение

PAGE_TYPES = ("text/html", "application/xhtml+xml")


class RangeIgnored(RuntimeError):
    """Сервер ответил 200 на запрос куска — многопоточность невозможна."""


class DiskError(RuntimeError):
    """Запись на диск не удалась (обычно кончилось место) — повтор по сети не поможет."""


class DirectError(RuntimeError):
    def __init__(self, message: str, status: int | None = None):
        super().__init__(message)
        self.status = status


# --------------------------------------------------------------------------- #
#  Разведка                                                                    #
# --------------------------------------------------------------------------- #
def _filename_from_disposition(value: str) -> str | None:
    if not value:
        return None
    m = re.search(r"filename\*\s*=\s*([^']*)'[^']*'([^;]+)", value, re.I)
    if m:
        try:
            return unquote(m.group(2).strip().strip('"'), encoding=m.group(1) or "utf-8")
        except LookupError:
            return unquote(m.group(2).strip().strip('"'))
    m = re.search(r'filename\s*=\s*"([^"]+)"', value, re.I) or re.search(r"filename\s*=\s*([^;]+)", value, re.I)
    return m.group(1).strip() if m else None


def safe_name(name: str) -> str:
    name = re.sub(r'[\\/:*?"<>|\x00-\x1f]+', " ", name).strip().strip(".")
    name = re.sub(r"\s+", " ", name)
    if len(name) > 180:
        stem, ext = os.path.splitext(name)
        name = stem[:180 - len(ext)] + ext
    return name or "download"


def _guess_name(url: str, disposition: str, mime: str) -> str:
    name = _filename_from_disposition(disposition)
    if not name:
        last = [p for p in urlparse(url).path.split("/") if p]
        name = unquote(last[-1]) if last else ""
    name = safe_name(name or "download")
    if not os.path.splitext(name)[1] and mime and mime != "application/octet-stream":
        ext = mimetypes.guess_extension(mime)
        if ext:
            name += ext
    return name


def _total_from_range(value: str) -> int | None:
    m = re.match(r"bytes\s+\d+-\d+/(\d+)", value or "")
    return int(m.group(1)) if m else None


def probe(url: str, session: requests.Session) -> dict:
    """Один запрос первого байта: тип, размер, поддержка Range, имя файла, валидаторы."""
    try:
        r = session.get(url, headers={"Range": "bytes=0-0", "Accept-Encoding": "identity"},
                        stream=True, timeout=TIMEOUT, allow_redirects=True)
        if r.status_code == 416:   # пустой файл: первого байта нет — спрашиваем без Range
            r.close()
            r = session.get(url, headers={"Accept-Encoding": "identity"}, stream=True, timeout=TIMEOUT)
    except requests.RequestException as exc:
        raise DirectError(f"Не удалось подключиться: {exc}") from exc
    try:
        _check_status(r)
        h = r.headers
        mime = (h.get("Content-Type") or "").split(";")[0].strip().lower()
        disposition = h.get("Content-Disposition") or ""
        ranges = r.status_code == 206
        if ranges:
            size = _total_from_range(h.get("Content-Range", ""))
        else:
            size = int(h["Content-Length"]) if (h.get("Content-Length") or "").isdigit() else None
            if h.get("Content-Encoding", "identity") not in ("identity", ""):
                size = None   # сжатый ответ: длина не равна размеру файла
        return {
            "url": r.url,
            "size": size,
            "ranges": ranges and size is not None,
            "mime": mime,
            "is_page": mime in PAGE_TYPES and "attachment" not in disposition.lower(),
            "filename": _guess_name(r.url, disposition, mime),
            "etag": h.get("ETag"),
            "last_modified": h.get("Last-Modified"),
        }
    finally:
        r.close()


def inspect(url: str, session: requests.Session, threads: int) -> dict:
    info = probe(url, session)
    if info["is_page"]:
        raise DirectError("По ссылке веб-страница, а не файл.")
    host = (urlparse(info["url"]).hostname or "").removeprefix("www.")
    return {
        "kind": "video", "file": True,
        "id": None, "title": info["filename"], "uploader": host, "extractor": "file",
        "duration": None, "views": None, "thumbnail": None, "url": url,
        "qualities": [], "audio_size": None, "has_audio": False, "is_live": False,
        "size": info["size"], "mime": info["mime"], "resumable": info["ranges"],
        "threads": max(1, min(threads, (info["size"] or 0) // MIN_SPLIT)) if info["ranges"] else 1,
    }


# --------------------------------------------------------------------------- #
#  Загрузка                                                                    #
# --------------------------------------------------------------------------- #
class Chunk:
    __slots__ = ("start", "end", "pos", "busy")

    def __init__(self, start: int, end: int, pos: int | None = None):
        self.start, self.end = start, end      # end — включительно
        self.pos = start if pos is None else pos
        self.busy = False

    @property
    def left(self) -> int:
        return max(self.end - self.pos + 1, 0)


class Job:
    """Состояние одной загрузки: куски, счётчики, файл и его «паспорт» на диске."""

    def __init__(self, part: str, info: dict, source: str):
        self.part, self.state_path = part, part + ".json"
        self.info, self.source = info, source
        self.url = info["url"]          # после редиректов; временные ссылки обновляем в refresh()
        self.refreshed_at = 0.0
        self.lock = threading.RLock()   # RLock: обработчик SIGTERM может прийти, пока замок взят
        self.chunks: list[Chunk] = []
        self.fresh = 0                  # байт скачано в этом запуске — для скорости
        self.error: BaseException | None = None
        self.stop = threading.Event()
        self.active = 0
        self.last_save = 0.0

    @property
    def done_bytes(self) -> int:
        with self.lock:
            return sum(c.pos - c.start for c in self.chunks)

    def load(self) -> bool:
        """Продолжить прошлую загрузку, если файл на сервере тот же."""
        try:
            with open(self.state_path, "r", encoding="utf-8") as f:
                saved = json.load(f)
        except (OSError, ValueError):
            return False
        same = (saved.get("size") == self.info["size"]
                and (not saved.get("etag") or not self.info["etag"] or saved["etag"] == self.info["etag"])
                and (not saved.get("last_modified") or not self.info["last_modified"]
                     or saved["last_modified"] == self.info["last_modified"]))
        if not same or not os.path.exists(self.part):
            return False
        self.chunks = [Chunk(s, e, p) for s, e, p in saved.get("chunks", [])]
        return bool(self.chunks)

    def save(self, force: bool = False) -> None:
        with self.lock:
            now = time.monotonic()
            if not force and now - self.last_save < SAVE_EVERY:
                return
            self.last_save = now
            data = {"source": self.source, "size": self.info["size"], "etag": self.info["etag"],
                    "last_modified": self.info["last_modified"],
                    "chunks": [[c.start, c.end, c.pos] for c in self.chunks]}
        tmp = f"{self.state_path}.{threading.get_ident()}.tmp"   # пишут и потоки, и главный
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f)
        os.replace(tmp, self.state_path)

    def refresh(self, session: requests.Session, failed_url: str) -> bool:
        """Ссылка после редиректа протухла (403/410) — переспросить исходную, она даст свежую."""
        with self.lock:
            if self.url != failed_url:          # другой поток уже обновил
                return True
            if time.monotonic() - self.refreshed_at < 10:
                return False
            self.refreshed_at = time.monotonic()
        try:
            fresh = probe(self.source, session)
        except DirectError:
            return False
        if fresh["size"] != self.info["size"] or fresh["url"] == failed_url:
            return False
        with self.lock:
            self.url = fresh["url"]
        return True

    def take(self) -> Chunk | None:
        """Свободный кусок; если таких нет — отрезать половину у самого большого чужого."""
        with self.lock:
            for c in self.chunks:
                if not c.busy and c.left > 0:
                    c.busy = True
                    return c
            biggest = max((c for c in self.chunks if c.busy), key=lambda c: c.left, default=None)
            if not biggest or biggest.left < 2 * MIN_SPLIT:
                return None
            mid = biggest.pos + biggest.left // 2
            new = Chunk(mid, biggest.end)
            biggest.end = mid - 1
            new.busy = True
            self.chunks.append(new)
            self.chunks.sort(key=lambda c: c.start)
            return new


def _check_status(r: requests.Response) -> None:
    if r.status_code in (401, 403):
        raise DirectError(f"來源拒絕下載（HTTP {r.status_code}）。請確認來源是否仍開放下載。", r.status_code)
    if r.status_code in (404, 410):
        raise DirectError("Файл не найден (HTTP %d): ссылка устарела или файл удалён." % r.status_code,
                          r.status_code)
    if r.status_code >= 400:
        raise DirectError(f"Сервер ответил HTTP {r.status_code}", r.status_code)


def _fatal(exc: BaseException) -> bool:
    """Ошибки, которые повтором не лечатся."""
    return isinstance(exc, (RangeIgnored, DiskError, KeyboardInterrupt, SystemExit)) \
        or getattr(exc, "status", None) in (401, 403, 404, 410, 416)


def _write(write, *args) -> None:
    try:
        write(*args)
    except OSError as exc:
        raise DiskError(f"Не удалось записать файл: {exc}") from exc


def _worker(job: Job, fd: int, session: requests.Session) -> None:
    with job.lock:
        job.active += 1
    try:
        while not job.stop.is_set():
            chunk = job.take()
            if chunk is None:
                return
            stalls = 0
            while chunk.left > 0 and not job.stop.is_set():
                before, url = chunk.pos, job.url
                try:
                    _fetch_chunk(job, fd, session, url, chunk)
                except BaseException as exc:  # noqa: BLE001
                    if getattr(exc, "status", None) in (403, 410) and job.refresh(session, url):
                        continue
                    if _fatal(exc):
                        raise
                    stalls = 0 if chunk.pos > before else stalls + 1
                    if stalls >= MAX_STALLS:
                        raise
                    job.stop.wait(min(2 ** stalls, 30))
            with job.lock:
                chunk.busy = False
    except BaseException as exc:  # noqa: BLE001
        with job.lock:
            if job.error is None:
                job.error = exc
        job.stop.set()
    finally:
        with job.lock:
            job.active -= 1


def _fetch_chunk(job: Job, fd: int, session: requests.Session, url: str, chunk: Chunk) -> None:
    end = chunk.end
    headers = {"Range": f"bytes={chunk.pos}-{end}", "Accept-Encoding": "identity"}
    with session.get(url, headers=headers, stream=True, timeout=TIMEOUT) as r:
        _check_status(r)
        if r.status_code != 206:
            raise RangeIgnored("Сервер перестал отдавать файл по частям.")
        got = re.match(r"bytes\s+(\d+)-", r.headers.get("Content-Range", ""))
        if not got or int(got.group(1)) != chunk.pos:
            raise RangeIgnored("Сервер прислал не тот кусок файла.")
        for block in r.raw.stream(READ_BLOCK, decode_content=False):
            if job.stop.is_set():
                return
            with job.lock:
                room = chunk.end - chunk.pos + 1   # конец мог сдвинуться: половину забрал другой поток
                if room <= 0:
                    return
                block = block[:room]
                _write(os.pwrite, fd, block, chunk.pos)
                chunk.pos += len(block)
                job.fresh += len(block)
            job.save()
            if chunk.left == 0:
                return
    if chunk.left > 0:
        raise requests.ConnectionError("Соединение оборвалось")


def _plan(size: int, threads: int) -> list[Chunk]:
    n = max(1, min(threads, size // MIN_SPLIT))
    step = size // n
    return [Chunk(i * step, size - 1 if i == n - 1 else (i + 1) * step - 1) for i in range(n)]


def _single(job: Job, session: requests.Session, url: str, emit) -> None:
    """Один поток: сервер без Range или размер неизвестен. Докачка — только если Range есть."""
    size = job.info["size"]
    stalls = 0
    while True:
        have = os.path.getsize(job.part) if os.path.exists(job.part) else 0
        resume = job.info["ranges"] and have > 0
        if size is not None and have == size:
            return
        headers = {"Accept-Encoding": "identity"}
        if resume:
            headers["Range"] = f"bytes={have}-"
        try:
            with session.get(url, headers=headers, stream=True, timeout=TIMEOUT) as r:
                _check_status(r)
                append = resume and r.status_code == 206
                with job.lock:
                    job.chunks = [Chunk(0, (size or 0) - 1, have if append else 0)]
                with open(job.part, "ab" if append else "wb") as f:
                    for block in r.raw.stream(READ_BLOCK, decode_content=False):
                        _write(f.write, block)
                        with job.lock:
                            job.fresh += len(block)
                            job.chunks[0].pos += len(block)
                            if size is None:
                                job.chunks[0].end = job.chunks[0].pos - 1
            have = os.path.getsize(job.part)
            if size is None or have >= size:
                return
            raise requests.ConnectionError("Соединение оборвалось")
        except BaseException as exc:  # noqa: BLE001
            if _fatal(exc):
                raise
            moved = job.info["ranges"] and os.path.exists(job.part) and os.path.getsize(job.part) > have
            stalls = 0 if moved else stalls + 1
            if stalls >= MAX_STALLS:
                if not job.info["ranges"]:
                    raise DirectError("Связь всё время обрывается, а этот сервер не умеет докачивать — "
                                      "файл каждый раз начинается заново. Нажмите «Повторить» позже.") from exc
                raise
            emit(event="retry", attempt=stalls + 1, attempts=MAX_STALLS, reason=str(exc)[:80],
                 downloaded=os.path.getsize(job.part) if job.info["ranges"] else 0)
            time.sleep(min(2 ** stalls, 30))


def download(url: str, out_dir: str, name: str | None, threads: int,
             session: requests.Session, emit) -> None:
    session.headers["Accept-Encoding"] = "identity"
    info = probe(url, session)
    if info["is_page"]:
        raise DirectError("По ссылке веб-страница, а не файл.")
    filename = safe_name(name) if name else info["filename"]
    # .part — по ссылке, а не по имени: два разных файла «download.zip» не перепутаются
    tag = hashlib.sha1(url.encode()).hexdigest()[:6]
    part = os.path.join(out_dir, f"{filename}.gtf-{tag}.part")
    emit(event="file", path=part)
    job = Job(part, info, url)
    size = info["size"]
    # По кускам — всегда, когда сервер это умеет: даже с одним потоком так надёжнее докачка
    multi = info["ranges"] and bool(size)
    threads = max(1, threads)

    if multi:
        if not job.load():
            hls.ensure_space(out_dir, size, "загрузки")
            with open(part, "wb") as f:
                f.truncate(size)   # разреженный файл: место занимают только скачанные куски
            job.chunks = _plan(size, threads)
            job.save(force=True)
        else:
            hls.ensure_space(out_dir, size - job.done_bytes, "загрузки")
    else:
        if not info["ranges"] and os.path.exists(part):
            os.remove(part)   # без Range дописать нельзя — только заново
        if size:
            hls.ensure_space(out_dir, size, "загрузки")

    # Пауза = SIGTERM: успеваем записать, кто где остановился, и только потом выходим
    def on_term(_sig, _frm):
        job.stop.set()
        if multi:
            job.save(force=True)
        os._exit(143)
    signal.signal(signal.SIGTERM, on_term)

    emit(event="stage", stage="downloading", title=filename, thumbnail=None, parts=1, file=True,
         host=(urlparse(info["url"]).hostname or "").removeprefix("www."))
    started = time.monotonic()
    window: list[tuple[float, int]] = [(started, 0)]

    def report() -> None:
        now = time.monotonic()
        with job.lock:
            fresh, active = job.fresh, job.active
        done = job.done_bytes
        window.append((now, fresh))
        while len(window) > 2 and now - window[0][0] > 5:   # скорость — за последние ~5 секунд
            window.pop(0)
        dt = now - window[0][0]
        speed = (fresh - window[0][1]) / dt if dt > 0.5 else None
        total = size or done
        eta = (total - done) / speed if speed and size else None
        emit(event="progress", downloaded=done, total=max(total, done), speed=speed, eta=eta,
             part=1, parts=1, threads=active if multi else 1)

    if multi:
        fd = os.open(part, os.O_RDWR)
        try:
            workers = [threading.Thread(target=_worker, args=(job, fd, session), daemon=True)
                       for _ in range(min(threads, 32))]
            for w in workers:
                w.start()
            while any(w.is_alive() for w in workers):
                time.sleep(0.3)
                report()
            report()
        finally:
            os.close(fd)
            job.save(force=True)
        if isinstance(job.error, RangeIgnored):
            # Сервер передумал отдавать куски — начинаем одним потоком
            os.remove(job.state_path)
            os.remove(part)
            job.info = dict(info, ranges=False)
            multi = False
        elif job.error is not None:
            raise job.error
        elif any(c.left for c in job.chunks):
            raise DirectError("Загрузка прервалась — нажмите «Повторить», скачанное продолжится.")

    if not multi:
        stop = threading.Event()

        def ticker() -> None:
            while not stop.wait(0.3):
                report()
        t = threading.Thread(target=ticker, daemon=True)
        t.start()
        try:
            _single(job, session, job.url, emit)
        finally:
            stop.set()
            t.join(timeout=1)
        report()

    got = os.path.getsize(part)
    if size is not None and got != size:
        raise DirectError(f"Размер не сошёлся: {got} из {size} байт. Нажмите «Повторить».")
    final = hls.unique_path(os.path.join(out_dir, filename))
    os.replace(part, final)
    if os.path.exists(job.state_path):
        os.remove(job.state_path)
    stamp = info.get("last_modified")
    if stamp:   # дата изменения — как у файла на сервере
        try:
            ts = email.utils.parsedate_to_datetime(stamp).timestamp()
            os.utime(final, (time.time(), ts))
        except (TypeError, ValueError, OverflowError):
            pass
    emit(event="done", path=final, size=os.path.getsize(final))
