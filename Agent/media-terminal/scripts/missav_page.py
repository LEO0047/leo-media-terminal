"""Read explicitly declared media on a public MissAV page."""
import json
import re
from html.parser import HTMLParser
from urllib.error import HTTPError, URLError
from urllib.parse import urljoin, urlsplit
from urllib.request import urlopen


class Failure(Exception):
    def __init__(self, status, message):
        self.status = status
        super().__init__(message)


def version(url):
    parsed = urlsplit(url)
    if parsed.hostname not in {"missav.ws", "www.missav.ws"}:
        return None
    slug = parsed.path.rstrip("/").rsplit("/", 1)[-1]
    return slug if re.fullmatch(r"(?:[a-zA-Z0-9]+(?:-[a-zA-Z0-9]+)+|[a-zA-Z]+[0-9]+)", slug) else None


class Player(HTMLParser):
    def __init__(self):
        super().__init__()
        self.in_player = False
        self.in_title = False
        self.title = ""
        self.schema = None
        self.objects = []
        self.sources = set()

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if tag == "title":
            self.in_title = True
        if tag == "video":
            self.in_player = a.get("id") == "player"
        if tag in {"video", "source"} and self.in_player and a.get("src"):
            self.sources.add(a["src"])
        if tag == "script" and a.get("type") == "application/ld+json":
            self.schema = ""

    def handle_data(self, data):
        if self.in_title:
            self.title += data
        if self.schema is not None:
            self.schema += data

    def handle_endtag(self, tag):
        if tag == "video":
            self.in_player = False
        if tag == "title":
            self.in_title = False
        if tag == "script" and self.schema is not None:
            try:
                value = json.loads(self.schema)
                entries = value if isinstance(value, list) else [value]
                for item in entries:
                    if isinstance(item, dict):
                        self.objects.append(item)
                        graph = item.get("@graph")
                        if isinstance(graph, list):
                            self.objects.extend(node for node in graph if isinstance(node, dict))
            except ValueError:
                pass
            self.schema = None


def extract(html, page):
    slug = version(page)
    player = Player()
    player.feed(html)
    player.close()
    code = re.search(r"([a-z]+)-?(\d+)", slug or "", re.I)
    if not code or not re.search(r"(?<![a-z0-9])" + code[1] + r"-?" + code[2] + r"(?![a-z0-9])", player.title, re.I):
        raise Failure("identity_unconfirmed", "頁面標題無法對應要求的片號。")
    candidates = set(player.sources)
    for obj in player.objects:
        if obj.get("@type") == "VideoObject" and str(obj.get("name", "")).strip() == player.title.strip():
            if isinstance(obj.get("contentUrl"), str):
                candidates.add(obj["contentUrl"])
    media = set()
    for item in candidates:
        url = urljoin(page, item)
        p = urlsplit(url)
        if p.scheme == "https" and p.hostname and not p.username and not p.password:
            if p.path.lower().endswith((".m3u8", ".mp4", ".mpd", ".m4v")) and not re.search(r"trailer|preview|sample|teaser", p.path, re.I):
                media.add(url)
    if len(media) != 1:
        raise Failure("source_unconfirmed", "頁面未列出可唯一確認的正片連結。")
    return media.pop()


def resolve(page):
    try:
        with urlopen(page, timeout=15) as response:
            if response.headers.get("cf-mitigated", "").lower() == "challenge":
                raise Failure("access_required", "網站要求完成驗證。")
            if version(response.url) != version(page):
                raise Failure("identity_unconfirmed", "播放頁重新導向到其他頁面。")
            if response.headers.get_content_type() != "text/html":
                raise Failure("source_unconfirmed", "播放頁未傳回 HTML。")
            limit = 3 * 1024 * 1024
            data = response.read(limit + 1)
            if len(data) > limit:
                raise Failure("source_unconfirmed", "播放頁超過解析上限。")
            html = data.decode(response.headers.get_content_charset() or "utf-8", errors="replace")
            if "challenges.cloudflare.com" in html and re.search(r"<title[^>]*>\s*Just a moment", html, re.I):
                raise Failure("access_required", "網站傳回驗證頁。")
            return extract(html, response.url)
    except HTTPError as e:
        if e.code in (401, 403) or e.headers.get("cf-mitigated", "").lower() == "challenge":
            raise Failure("access_required", f"播放頁回傳 HTTP {e.code}，網站要求授權或驗證。")
        raise Failure("inspect_failed", f"播放頁回傳 HTTP {e.code}。")
    except (URLError, TimeoutError):
        raise Failure("inspect_failed", "無法連線至播放頁。")
