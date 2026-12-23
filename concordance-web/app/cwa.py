"""Book covers from a Calibre-Web Automated (or Calibre-Web) server.

Matching: Concordance's book identity records each file's UUIDs, which include
the Calibre library UUID, and that UUID is the <id> of the book's OPDS entry.
So the catalog ("all books", /opds/books/letter/00, page by page) is read
once a day into a UUID -> cover link map. Files match by UUID only, as on a
device: Athenaeum's matches by title (and of PDFs) arrive as identity links
naming the UUID. A Calibre book ID (calibre:<id>) is only unique within one
library, so a file whose UUID isn't in the catalog (from another library,
most likely) isn't matched by it.

Covers are fetched by the app (the browser never sees the CWA login), kept
in <data dir>/covers/, and checked again with If-None-Match after a week.

Book descriptions (Calibre's comments) and tags are kept from the catalog
too. Series aren't in a book's catalog entry (Calibre-Web Automated) or only
in its text (Calibre-Web: "SERIES: name [1.00]"), so the series feeds
(/opds/series/letter/00, then each series, its books in series order) are
read as well. A book's place in its series feed gives the order; its number
is only known from the entry text.
"""

from __future__ import annotations

import base64
import hashlib
import http.client
import json
import logging
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from html import unescape
from pathlib import Path

from .formatting import format_index
from .settings import Settings

log = logging.getLogger("concordance-web")

ATOM = "{http://www.w3.org/2005/Atom}"
ACQUISITION = "http://opds-spec.org/acquisition"
IMAGE = "http://opds-spec.org/image"
THUMBNAIL = "http://opds-spec.org/image/thumbnail"
CATALOG_AGE = 24 * 3600   # read the catalog again after this
COVER_AGE = 7 * 24 * 3600  # check a kept cover again after this
MAX_PAGES = 2000
MAX_COVER = 10 * 1024 * 1024
TIMEOUT = 30
USER_AGENT = "concordance-web"
MAX_SERIES = 5000
CATALOG_VERSION = 3  # 2: with descriptions; 3: with tags and series
TAG_SCHEME = "http://www.bisg.org/standards/bisac_subject/index.html"
# Calibre-Web's entry text puts these lines before the description.
_PREAMBLE_RE = re.compile(r"^(?:RATING|TAGS|SERIES):", re.I)
_SERIES_RE = re.compile(r"^SERIES:\s*(.+?)\s*\[([0-9.]+)\]\s*$", re.I | re.M)
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")


# Line breaks and paragraph ends (perhaps with a namespace prefix, from inline XHTML).
_BREAK_RE = re.compile(r"<\s*(?:(?:\w+:)?br|/(?:\w+:)?(?:p|div|li|h[1-6]|blockquote))\b[^>]*>", re.I)
_TAG_RE = re.compile(r"<[^>]*>")


def plain_text(html: str) -> str:
    """Text of a description that may be HTML: tags dropped, one blank line between paragraphs."""
    if not html:
        return ""
    text = _TAG_RE.sub("", _BREAK_RE.sub("\n", html)) if "<" in html else html
    text = unescape(text)
    paras = [" ".join(p.split()) for p in re.split(r"\n\s*\n|\n", text)]
    return "\n\n".join(p for p in paras if p)


class CWAError(Exception):
    pass


def normalize_uuid(s: str) -> str | None:
    s = (s or "").strip().lower()
    s = s.removeprefix("urn:").removeprefix("uuid:")
    return s if UUID_RE.match(s) else None


def image_type(data: bytes) -> str | None:
    if data[:3] == b"\xff\xd8\xff":
        return "image/jpeg"
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "image/png"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "image/webp"
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    return None


def origin(url: str) -> tuple[str, str, int]:
    """(scheme, host, port) of an http(s) address: the server a login is for."""
    try:
        parts = urllib.parse.urlsplit(url)
        port = parts.port or {"http": 80, "https": 443}[parts.scheme]
        if not parts.hostname:
            raise ValueError
        return parts.scheme, parts.hostname, port
    except (ValueError, KeyError):
        raise CWAError(f"{url} isn't an http:// or https:// address.") from None


def join(base: str, href: str) -> str:
    """A feed's link as an address."""
    try:
        return urllib.parse.urljoin(base, href)
    except ValueError:
        raise CWAError(f"{base} has a broken link: {href}") from None


class _Redirects(urllib.request.HTTPRedirectHandler):
    """Follows redirects to http(s) only, with the login only on the same server."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        to = origin(newurl)
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        auth = req.unredirected_hdrs.get("Authorization")
        if new is not None and auth and to == origin(req.full_url):
            new.add_unredirected_header("Authorization", auth)
        return new


def _opener() -> urllib.request.OpenerDirector:
    # Not build_opener(): it also opens file:, ftp: and data: addresses.
    opener = urllib.request.OpenerDirector()
    for handler in (urllib.request.ProxyHandler, urllib.request.UnknownHandler, urllib.request.HTTPHandler,
                    urllib.request.HTTPSHandler, urllib.request.HTTPDefaultErrorHandler, _Redirects,
                    urllib.request.HTTPErrorProcessor):
        opener.add_handler(handler())
    return opener


class Client:
    """Reads one server's OPDS feeds and covers, with its login."""

    def __init__(self, url: str, username: str = "", password: str = ""):
        self.url = url
        self.username = username
        self.password = password
        self.opener = _opener()

    def get(self, url: str, headers: dict | None = None, limit: int = 20 * 1024 * 1024):
        """(status, headers, body). Raises CWAError with a readable reason.
        Only for addresses on this server: feeds could link anywhere."""
        server = origin(self.url)
        if origin(url) != server:
            raise CWAError(f"{url} is on another server than {self.url}: not read.")
        host = server[1]
        try:
            req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, **(headers or {})})
            if self.username:
                token = base64.b64encode(f"{self.username}:{self.password}".encode()).decode()
                # Unredirected: _Redirects decides where it goes from there.
                req.add_unredirected_header("Authorization", "Basic " + token)
            with self.opener.open(req, timeout=TIMEOUT) as resp:
                body = resp.read(limit + 1)
                if len(body) > limit:
                    raise CWAError(f"{url}: response too large")
                if resp.length:  # left to read: read(n) doesn't say so
                    raise CWAError(f"{url}: the reply was cut short.")
                return resp.status, resp.headers, body
        except urllib.error.HTTPError as e:
            if e.code == 304:
                return 304, e.headers, b""
            if e.code == 401:
                if e.url and origin(e.url) != server:
                    raise CWAError(f"The server sent us on to {e.url}, which wants a login. If that's its address "
                                   "now, use it here.") from None
                raise CWAError("The server refused the username or password (401).") from None
            raise CWAError(f"{url}: HTTP {e.code} {e.reason}") from None
        except urllib.error.URLError as e:
            raise CWAError(f"Can't reach {host}: {e.reason}") from None
        except (OSError, http.client.HTTPException, ValueError) as e:  # ValueError: UnicodeError too
            raise CWAError(f"Can't reach {host}: {e or type(e).__name__}") from None

    def feed(self, url: str) -> ET.Element:
        _, _, body = self.get(url, {"Accept": "application/atom+xml"})
        try:
            root = ET.fromstring(body)
        except ET.ParseError:
            raise CWAError(f"{url} isn't an OPDS feed. Use the server's OPDS address, e.g. https://books.example.com/opds") from None
        if root.tag != ATOM + "feed":
            raise CWAError(f"{url} isn't an OPDS feed.")
        return root

    @staticmethod
    def links(el: ET.Element):
        for link in el.findall(ATOM + "link"):
            yield link.get("rel") or "", link.get("href") or "", link.get("type") or ""

    def section(self, feed: ET.Element, base: str, suffix: str) -> str | None:
        for entry in feed.findall(ATOM + "entry"):
            for _, href, _ in self.links(entry):
                url = join(base, href)
                if urllib.parse.urlsplit(url).path.rstrip("/").endswith(suffix):
                    return url
        return None

    def root(self) -> tuple[str, ET.Element]:
        url = self.url.rstrip("/")
        try:
            return url, self.feed(url)
        except CWAError:
            # A server address without /opds: try with it.
            if not url.endswith("/opds"):
                try:
                    return url + "/opds", self.feed(url + "/opds")
                except CWAError:
                    pass
            raise

    def test(self) -> str:
        """Checks the address and login. Returns a summary, or raises CWAError."""
        url, root = self.root()
        if not self.section(root, url, "/books"):
            raise CWAError("That's an OPDS catalog, but not a Calibre-Web one (no \"Alphabetical Books\").")
        title = root.findtext(ATOM + "title") or "OPDS catalog"
        return f"Connected to {title.strip()} at {url}."


def _write(path: Path, data: bytes) -> None:
    """Writes a file whole, or leaves the one there as it is."""
    tmp = path.with_name(path.name + ".part")
    try:
        tmp.write_bytes(data)
        tmp.replace(path)
    except OSError:
        tmp.unlink(missing_ok=True)
        raise


class CWA:
    def __init__(self, settings: Settings, data_dir: Path):
        self.settings = settings
        self.dir = Path(data_dir) / "covers"
        self.catalog_path = Path(data_dir) / "cwa_catalog.json"
        self.lock = threading.Lock()
        self.crawl_lock = threading.Lock()
        self.fetch_locks: dict[str, threading.Lock] = {}
        self.by_uuid: dict[str, str] = {}   # Calibre UUID -> cover href (absolute)
        # Calibre UUID (or "id:<n>") -> {"desc", "tags", "series", "series_index", "series_pos"}
        self.info: dict[str, dict] = {}
        self.version = 0                    # of the saved catalog
        self.catalog_url = ""               # the server the catalog was read from
        self.read_at: float | None = None
        self.books = 0
        self.last_error = ""
        self.crawling = False
        # Counts forget()s and read_again()s: what was read before one isn't kept.
        self.generation = 0
        self._load_catalog()

    # Settings ------------------------------------------------------------------------

    @property
    def url(self) -> str:
        return self.settings.get("cwa_url").strip()

    @property
    def configured(self) -> bool:
        return bool(self.url)

    def _client(self) -> Client:
        return Client(self.url, self.settings.get("cwa_username"), self.settings.get("cwa_password"))

    # Catalog -------------------------------------------------------------------------

    def refresh_catalog(self) -> None:
        """Reads the whole catalog (blocking). Errors are kept in last_error."""
        if not self.crawl_lock.acquire(blocking=False):
            return
        try:
            self.crawling = True
            # Again if the server was changed meanwhile: what was read is the old one's.
            while self.configured and not self._refresh():
                pass
        finally:
            self.crawling = False
            self.crawl_lock.release()

    def _refresh(self) -> bool:
        """Reads the catalog once. False if it was for a server since forgotten:
        then nothing of it is kept, its errors neither."""
        with self.lock:
            generation = self.generation
        client = self._client()  # the same server and login throughout, whatever is saved meanwhile
        error = ""
        try:
            by_uuid, info, count = self._crawl(client)
            with self.lock:
                if self.generation != generation:
                    return False
                self.by_uuid, self.books = by_uuid, count
                self.info, self.version = info, CATALOG_VERSION
                self.catalog_url = client.url
                self.read_at = time.time()
                self.last_error = ""
                self._save_catalog()
            log.info("CWA catalog: %d books, %d with covers, %d with descriptions, %d with tags, %d in a series",
                     count, len(by_uuid), sum(1 for i in info.values() if i.get("desc")),
                     sum(1 for i in info.values() if i.get("tags")), sum(1 for i in info.values() if i.get("series")))
        except CWAError as e:
            error = str(e)
            log.warning("CWA catalog: %s", e)
        except Exception as e:  # a bug here mustn't take the app down
            error = f"Reading the catalog failed: {e}"
            log.exception("CWA catalog")
        with self.lock:
            if self.generation != generation:
                return False
            if error:
                self.last_error = error
        return True

    def _crawl(self, client: Client):
        root_url, root = client.root()
        books_url = client.section(root, root_url, "/books")
        if not books_url:
            raise CWAError("No \"Alphabetical Books\" section: is this a Calibre-Web server?")
        index = client.feed(books_url)
        url = client.section(index, books_url, "/letter/00")
        if not url:
            raise CWAError("No \"All\" entry in the catalog's alphabetical index.")
        by_uuid: dict[str, str] = {}
        info: dict[str, dict] = {}
        count = 0
        for page_url, feed in self._pages(client, url):
            for entry in feed.findall(ATOM + "entry"):
                book = self._book_entry(entry)
                if book is None:
                    continue
                count += 1
                key, uuid, _, cover = book
                data = self._entry_info(entry)
                if key and data:
                    info[key] = data
                if cover and uuid:
                    try:
                        href = join(page_url, cover)
                        if origin(href) == origin(client.url):
                            by_uuid[uuid] = href
                    except CWAError:
                        pass  # not an address: no cover
        try:
            self._crawl_series(client, root_url, root, info)
        except CWAError as e:  # series hidden for this user, say: the rest still counts
            log.info("CWA series: %s", e)
        return by_uuid, info, count

    def _pages(self, client: Client, url: str):
        """(url, feed) for each page of a paged feed, following "next" links."""
        seen = set()
        for _ in range(MAX_PAGES):
            if url in seen:
                return
            seen.add(url)
            feed = client.feed(url)
            yield url, feed
            nxt = next((h for r, h, _ in Client.links(feed) if r == "next"), None)
            if not nxt:
                return
            url = join(url, nxt)

    def _book_entry(self, entry: ET.Element):
        """(key, uuid, calibre id, cover href) for a book entry, or None for a
        navigation entry. key is None for a book with neither UUID nor ID."""
        cover = thumb = None
        calibre_id = None
        is_book = False
        for rel, href, _ in Client.links(entry):
            if rel == THUMBNAIL:
                thumb = href
            elif rel == IMAGE:
                cover = href
            elif rel.startswith(ACQUISITION):
                is_book = True
                m = re.search(r"/download/(\d+)/", href)
                calibre_id = calibre_id or (int(m.group(1)) if m else None)
        if not is_book:
            return None
        uuid = normalize_uuid(entry.findtext(ATOM + "id") or "")
        key = uuid or (f"id:{calibre_id}" if calibre_id is not None else None)
        return key, uuid, calibre_id, cover or thumb  # the full image: the thumbnail is small

    def _entry_info(self, entry: ET.Element) -> dict:
        """What a book entry says besides its cover: desc, tags, series (if in its text)."""
        data: dict = {}
        text = self._entry_text(entry)
        m = _SERIES_RE.search(text)
        if m:
            data["series"], data["series_index"] = m.group(1), format_index(m.group(2))
        desc = "\n\n".join(p for p in text.split("\n\n") if not _PREAMBLE_RE.match(p))
        if desc:
            data["desc"] = desc
        tags = []
        for cat in entry.findall(ATOM + "category"):
            scheme = cat.get("scheme") or ""
            if scheme and scheme != TAG_SCHEME:  # custom columns, other vocabularies
                continue
            name = " ".join((cat.get("label") or cat.get("term") or "").split())
            if name and name not in tags:
                tags.append(name)
        if tags:
            data["tags"] = tags
        return data

    def _crawl_series(self, client: Client, root_url: str, root: ET.Element, info: dict) -> None:
        """Adds each book's series (and place in it) from the series feeds."""
        series_url = client.section(root, root_url, "/series")
        if not series_url:
            return
        index = client.feed(series_url)
        url = client.section(index, series_url, "/series/letter/00")
        if not url:
            return
        series: list[tuple[str, str]] = []  # (name, feed url)
        for page_url, feed in self._pages(client, url):
            for entry in feed.findall(ATOM + "entry"):
                name = " ".join((entry.findtext(ATOM + "title") or "").split())
                href = next((h for r, h, _ in Client.links(entry) if r == "subsection"), None)
                if name and href:
                    series.append((name, join(page_url, href)))
        for name, href in series[:MAX_SERIES]:
            pos = 0
            for _, feed in self._pages(client, href):
                for entry in feed.findall(ATOM + "entry"):
                    book = self._book_entry(entry)
                    if book is None:
                        continue
                    pos += 1
                    key = book[0]
                    if not key:
                        continue
                    data = info.setdefault(key, {})
                    if data.get("series") not in (None, name):
                        data.pop("series_index", None)  # the entry text named another series
                    data["series"], data["series_pos"] = name, pos

    @staticmethod
    def _entry_text(entry: ET.Element) -> str:
        """The entry's text: <content> or <summary>, as text or (X)HTML."""
        for tag in ("content", "summary"):
            el = entry.find(ATOM + tag)
            if el is None:
                continue
            if len(el):  # inline XHTML: serialize the children so paragraphs survive
                html = "".join(ET.tostring(c, encoding="unicode") for c in el)
            else:
                html = el.text or ""
            text = plain_text(html)
            if text:
                return text
        return ""

    def _save_catalog(self) -> None:
        """Called with the lock held, so that forget() can't come in between
        and have the file put back."""
        _write(self.catalog_path, json.dumps({
            "version": self.version, "url": self.catalog_url, "read_at": self.read_at,
            "books": self.books, "by_uuid": self.by_uuid, "info": self.info}).encode())

    def _load_catalog(self) -> None:
        try:
            data = json.loads(self.catalog_path.read_text())
            self.catalog_url = data.get("url", "")
            self.read_at = data.get("read_at")
            self.books = data.get("books", 0)
            self.by_uuid = dict(data.get("by_uuid", {}))
            if "info" in data:
                self.info = dict(data["info"])
            else:  # version 2: descriptions only, until it's read again
                self.info = {k: {"desc": v} for k, v in data.get("descs", {}).items()}
            self.version = data.get("version", 1)
        except (OSError, ValueError, AttributeError):
            pass

    def catalog_due(self) -> bool:
        if not self.configured:
            return False
        if self.catalog_url != self.url or not self.read_at or self.version < CATALOG_VERSION:
            return True
        return time.time() - self.read_at > CATALOG_AGE

    def forget(self) -> None:
        """Drops the catalog and kept covers (the server changed or was removed)."""
        with self.lock:  # for the files too: nothing old is written after this
            self.generation += 1
            self.by_uuid, self.books = {}, 0
            self.info, self.version = {}, 0
            self.catalog_url, self.read_at, self.last_error = "", None, ""
            self.catalog_path.unlink(missing_ok=True)
            if self.dir.exists():
                for f in self.dir.iterdir():
                    f.unlink(missing_ok=True)

    def read_again(self) -> None:
        """Has the catalog read again, with the login as it is now. What's there
        is shown meanwhile."""
        with self.lock:
            self.generation += 1  # a crawl under way has the old login
            self.read_at = None

    # Covers --------------------------------------------------------------------------

    def cover_href(self, uuids) -> str | None:
        if not self.configured or self.catalog_url != self.url:
            return None
        with self.lock:
            for u in uuids:
                href = self.by_uuid.get(u)
                if href:
                    return href
        return None

    def metadata(self, uuids) -> dict:
        """What the catalog says about a book: desc, tags, series, series_index,
        series_pos (each only if known). Empty when it isn't in the catalog."""
        if not self.configured or self.catalog_url != self.url:
            return {}
        with self.lock:
            for u in uuids:
                if u in self.info:
                    return self.info[u]
        return {}

    def description(self, uuids) -> str:
        return self.metadata(uuids).get("desc", "")

    def matched(self, books) -> int:
        return sum(1 for b in books if self.cover_href(b.uuids))

    def cover(self, href: str) -> tuple[bytes, str] | None:
        """The image at href (from the cache, fetched or checked as needed), or None."""
        key = hashlib.sha256(href.encode()).hexdigest()[:32]
        body_path, meta_path = self.dir / key, self.dir / f"{key}.json"
        with self.lock:
            flock = self.fetch_locks.setdefault(key, threading.Lock())
            generation = self.generation
        with flock:
            # Read now: forget() can delete the files at any time.
            meta, kept = {}, None
            try:
                meta = json.loads(meta_path.read_text())
                if meta.get("type"):
                    kept = body_path.read_bytes(), meta["type"]
            except (OSError, ValueError, AttributeError):
                meta = {}
            have = kept is not None
            if have and time.time() - meta.get("checked", 0) < COVER_AGE:
                return kept
            headers = {"Accept": "image/*"}
            if have and meta.get("etag"):
                headers["If-None-Match"] = meta["etag"]
            if have and meta.get("modified"):
                headers["If-Modified-Since"] = meta["modified"]
            try:
                status, resp_headers, body = self._client().get(href, headers, limit=MAX_COVER)
            except CWAError as e:
                log.info("cover %s: %s", href, e)
                return kept
            if status == 304 and have:
                meta["checked"] = time.time()
                body = None
            else:
                ctype = image_type(body)
                if not ctype:
                    return kept
                kept = body, ctype
                meta = {"type": ctype, "checked": time.time(), "href": href,
                        "etag": resp_headers.get("ETag"), "modified": resp_headers.get("Last-Modified")}
            try:
                with self.lock:
                    if self.generation == generation:
                        self.dir.mkdir(parents=True, exist_ok=True)
                        if body is not None:
                            _write(body_path, body)
                        _write(meta_path, json.dumps(meta).encode())
            except OSError as e:  # a full disk, say: it can still be shown
                log.warning("keeping cover %s: %s", href, e)
            return kept
