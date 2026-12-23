"""The merged Concordance data, read from the ingester's databases.

Books, highlights and book data are small (hundreds of books, thousands of
highlights), so they're loaded into memory and rebuilt after each import that
changed something. Readings (hundreds of thousands of rows) stay in SQLite
and are queried per page.

A "book" here is a work: every file the plugin's book identity joined (the
same UUID) is one book, with each file an edition. A file no device has an
identity record for joins the book with exactly its title and authors, as
the plugin does for statistics (title_key); its book data stays its own,
unless none of the book's files has a record. Book data that applies to
every version (status, rating, review, custom metadata, collections, when it
was last opened) is merged across editions the way the plugin does: the
record with the highest (updated, device, hash) wins. Highlights are merged
the same way, deletions included, across the files that share positions (the
same text: id_pos), and otherwise belong to their own file. Readings are
listed per edition.
"""

from __future__ import annotations

import functools
import json
import re
import sqlite3
import threading
from dataclasses import dataclass, field
from datetime import date, datetime
from pathlib import Path
from typing import NamedTuple

from .formatting import format_index

COLLECTIONS_MD5 = "collections"
# A catalog book's key: its status or rating set on a device with no file of
# it (a cloud book in Athenaeum). See docs/IDENTITY.md, "Cloud books".
CLOUD_PREFIX = "uuid:"
META_KEYS = ("title", "authors", "series", "series_index", "keywords", "language", "description")
GROUP_PROPS = {"status", "rating", "note", "hist"} | {f"meta.{k}" for k in META_KEYS}
STATUS_LABELS = {"reading": "Reading", "complete": "Finished", "abandoned": "On hold"}
SESSION_GAP = 30 * 60  # seconds between readings that start a new session

_ASCII_LOWER = str.maketrans("ABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyz")
_PUNCT_OR_CONTROL = re.compile(r"[!-/:-@\[-`{-~\x00-\x1f\x7f]")


def title_key(title, authors) -> str | None:
    """What two files must share to be joined by title: the plugin's
    Store.titleKey (ASCII lowercase, punctuation and control characters as
    spaces, spaces collapsed). None for a missing or placeholder value."""
    def norm(v) -> str:
        if not isinstance(v, str):
            return ""
        return re.sub(" +", " ", _PUNCT_OR_CONTROL.sub(" ", v.translate(_ASCII_LOWER))).strip()
    t, a = norm(title), norm(authors)
    if t in ("", "n a", "untitled") or a in ("", "n a", "unknown", "unknown author"):
        return None
    return f"{t}\0{a}"


def title_groups(group_of: dict[str, str], recorded: set, titles: list[tuple[str, str, str]]) -> dict[str, str]:
    """Files without an identity record joined by title (the plugin's
    loadGroups in stats/store.lua): md5 -> group, for each file placed so. A file
    joins the one book (identity group, or recorded file alone) with its
    title key; files without records sharing a key, with no such book, join
    each other. group_of (md5 -> group) is updated in place."""
    by_key: dict[str, list[str]] = {}
    for md5, title, authors in sorted(titles):
        key = title_key(title, authors)
        if key and md5 not in by_key.setdefault(key, []):
            by_key[key].append(md5)
    placed: dict[str, str] = {}
    for key in sorted(by_key):
        books, loose = set(), []
        for md5 in by_key[key]:
            if md5 in recorded:
                books.add(group_of.get(md5, md5))
            elif md5 not in placed:
                loose.append(md5)
        if not loose or len(books) > 1:
            continue
        members = [m for m, g in group_of.items() if g in books] or list(books)
        members += loose
        if len(members) < 2:
            continue
        grp = min(members)
        for m in members:
            group_of[m] = grp
        for m in loose:
            placed[m] = grp
    return placed


def _text(v) -> str:
    """A synced value shown as text: numbers too (a series named 1984), and
    nothing for what isn't text at all."""
    if isinstance(v, str):
        return v
    return str(v) if isinstance(v, (int, float)) and not isinstance(v, bool) else ""


def _while_created(empty):
    """For a query: empty() while its database is being created (the file is
    there before its tables are)."""
    def wrap(query):
        @functools.wraps(query)
        def run(*args, **kwargs):
            try:
                return query(*args, **kwargs)
            except sqlite3.OperationalError as e:
                if "no such table" not in str(e):
                    raise
                return empty()
        return run
    return wrap


def _day(text: str | None) -> date | None:
    """A day as SQLite gives it, or None: it has none for a time after the
    year 9999 (from a damaged or foreign file)."""
    try:
        return date.fromisoformat(text or "")
    except ValueError:
        return None


def is_group_prop(prop: str) -> bool:
    return prop in GROUP_PROPS or prop.startswith("coll.")


@dataclass
class Record:
    updated: int
    device: str
    deleted: bool
    hash: str
    value: object
    md5: str = ""  # the file it was sent for (highlights only)

    def beats(self, other: Record | None) -> bool:
        # BookStore.wins: (updated, device, hash), highest wins.
        if other is None:
            return True
        return (self.updated, self.device, self.hash) > (other.updated, other.device, other.hash)


def _position(item: dict, kind: str) -> str:
    """An item's position as text (the plugin's AnnFormat.positionKey)."""
    def number(v) -> float:
        try:
            return float(v)
        except (TypeError, ValueError):
            return 0.0

    def text(p) -> str:
        if isinstance(p, dict):
            return f"{number(p.get('x')):.3f},{number(p.get('y')):.3f}"
        return "" if p is None else str(p)
    if kind == "paging":
        return f"{item.get('page')}|{text(item.get('pos0'))}|{text(item.get('pos1'))}"
    return f"{text(item.get('pos0') or item.get('page'))}|{text(item.get('pos1'))}"


def items_of(merged: dict[str, Record], kind: str) -> list[tuple[str, Record]]:
    """The items to list for a book's highlight records (key -> Record): the
    plugin's Keys.view (ann/keys.lua), without the deleted ones. A record's
    key is its creation time ("T"), or time and position ("T|pos"), and one
    highlight can have a record under each. Those are one item, and so are
    exact copies. Each is listed under its first key, with the winner's
    content."""
    by_time: dict[str, list[str]] = {}
    for key, rec in merged.items():
        if not rec.deleted:
            by_time.setdefault(key.partition("|")[0], []).append(key)
    out: list[tuple[str, Record]] = []
    for time, keys in by_time.items():
        if len(keys) == 1:
            out.append((keys[0], merged[keys[0]]))
            continue
        keys.sort()  # so "T" is first, then "T|pos", then "T|pos#2"

        def content(rec: Record) -> str | None:
            f = rec.value
            if not isinstance(f, dict):
                return None
            return json.dumps([_position(f, kind)] + [
                f.get(k) for k in ("datetime", "text", "note", "color", "drawer", "chapter")], sort_keys=True)

        plain = merged.get(time)
        twin = None
        if plain is not None and not plain.deleted and isinstance(plain.value, dict):
            twin = f"{time}|{_position(plain.value, kind)}"
        items: list[tuple[str, Record]] = []
        for key in keys:
            rec = merged[key]
            if key == twin:  # its "T" is the first of the items
                if rec.beats(items[0][1]):
                    items[0] = (time, rec)
            else:
                items.append((key, rec))
        # Exact copies, by the content each now has.
        joined: dict[str, tuple[str, Record]] = {}
        for key, rec in items:
            c = content(rec)
            if c is None:
                out.append((key, rec))
            elif c not in joined:
                joined[c] = (key, rec)
            elif rec.beats(joined[c][1]):
                joined[c] = (joined[c][0], rec)
        out += joined.values()
    return out


@dataclass
class Annotation:
    md5: str
    kind: str  # rolling (reflowable) or paging (PDF, DjVu)
    key: str
    updated: int
    device: str
    fields: dict
    # The files it applies to: the one it was made in, and those sharing its
    # positions. md5 is the one it's listed under.
    files: frozenset = frozenset()
    book: Book | None = None

    @property
    def text(self) -> str:
        return _text(self.fields.get("text"))

    @property
    def note(self) -> str:
        return _text(self.fields.get("note"))

    @property
    def chapter(self) -> str:
        return _text(self.fields.get("chapter"))

    @property
    def color(self) -> str:
        return _text(self.fields.get("color")) or "yellow"

    @property
    def drawer(self) -> str:
        return _text(self.fields.get("drawer"))

    @property
    def is_bookmark(self) -> bool:
        return not self.fields.get("drawer") and not self.fields.get("pos0")

    @property
    def label(self) -> str:
        """A bookmark's own text: KOReader names a page bookmark "in <chapter>",
        which says nothing the chapter doesn't, so that's left out."""
        text = self.text.strip()
        chapter = self.chapter.strip()
        if not text or text in (f"in {chapter}", chapter):
            return ""
        return text

    @property
    def made_at(self) -> str:
        """When it was made, as KOReader writes it (local time)."""
        return _text(self.fields.get("datetime"))

    @property
    def created(self) -> datetime | None:
        try:
            return datetime.strptime(self.made_at, "%Y-%m-%d %H:%M:%S")
        except ValueError:
            return None

    @property
    def page_label(self) -> str:
        page = self.fields.get("page")
        return f"p. {page}" if self.kind == "paging" and isinstance(page, int) else ""

    @property
    def order(self) -> tuple:
        """Position in the book, for listing highlights in reading order."""
        page = self.fields.get("page")
        if self.kind == "paging":
            pos = self.fields.get("pos0")
            y = pos.get("y") if isinstance(pos, dict) else 0
            return (page if isinstance(page, (int, float)) else 0, y if isinstance(y, (int, float)) else 0, self.key)
        return (xpointer_key(self.fields.get("pos0") or page), self.key)


_STEP = re.compile(r"([^/\[\]]+)(?:\[(\d+)\])?")


def xpointer_key(xp) -> tuple:
    """A sort key for a CREngine XPointer like /body/DocFragment[12]/body/p[3]/text().45.

    Sibling indexes count per tag name, so this is document order within a
    chapter only roughly; chapters (DocFragments) come out right.
    """
    if not isinstance(xp, str):
        return ()
    path, _, offset = xp.partition(".")
    key = [int(m.group(2) or 1) for m in _STEP.finditer(path)]
    key.append(int(offset) if offset.isdigit() else 0)
    return tuple(key)


@dataclass
class Edition:
    md5: str
    title: str = ""
    authors: str = ""
    pages: int | None = None
    kinds: set = field(default_factory=set)
    read_time: int = 0
    pages_read: int = 0
    first_read: int | None = None
    last_read: int | None = None
    progress: float | None = None  # furthest page read / total pages (statistics)
    # The reading progress devices sync (the book data's "progress",
    # KOReader's percent_finished), the newest record of this file's; a
    # clear (marked unread in ZenOS) included.
    synced_progress: Record | None = None
    # Book identity: what devices said about this file (docs/IDENTITY.md).
    uuids: set = field(default_factory=set)
    sig: str | None = None  # body signature, read from the file itself
    sources: set = field(default_factory=set)  # "file", "sidecar", "link"
    reported_by: set = field(default_factory=set)  # device IDs that sent a fact
    text: str | None = None  # "A", "B", …: files with the same text share a letter
    by_title: bool = False  # no identity record: joined by title and authors
    # How it's joined to the book's other files (see Book.levels): "pos" (same
    # book ID and text), "id" (same book ID), "title", or "own" (the recorded
    # file only title-joined files were joined to). pos_set: its id_pos group.
    level: str = "own"
    pos_set: str | None = None
    last_opened: int = 0  # latest open on any device (statistics, history), 0 if unknown
    # Replaced: no device reports having this file, and another file of the
    # book was opened after it. Its highlights are left out (see Book.superseded).
    superseded: bool = False

    @property
    def cloud(self) -> bool:
        """Not a file: a catalog book's key (CLOUD_PREFIX), which holds what was
        set for it on a device without a file of it."""
        return self.md5.startswith(CLOUD_PREFIX)


@dataclass
class Book:
    id: str  # the first MD5 of its group, used in URLs
    editions: list[Edition]
    props: dict[str, Record]
    annotations: list[Annotation] = field(default_factory=list)
    # Annotations of superseded files: their positions don't fit the files
    # read now, so they're not shown anywhere.
    superseded: list[Annotation] = field(default_factory=list)
    collections: list[str] = field(default_factory=list)  # collection ids
    uuids: list[str] = field(default_factory=list)  # from book identity, for matching a catalog
    # What the library's catalog (Calibre-Web) says: desc, tags, series,
    # series_index, series_pos. Set by the app; KOReader's own metadata wins.
    catalog: dict = field(default_factory=dict, repr=False)

    @property
    def md5s(self) -> list[str]:
        return [e.md5 for e in self.editions]

    @property
    def cloud_only(self) -> bool:
        """No device has a file of it: only what was set for its catalog book."""
        return all(e.cloud for e in self.editions)

    def value(self, prop: str):
        rec = self.props.get(prop)
        return None if rec is None or rec.deleted else rec.value

    @property
    def title(self) -> str:
        return _text(self.value("meta.title")) or self._main.title or "Untitled"

    @property
    def authors(self) -> str:
        return _text(self.value("meta.authors")) or self._main.authors or ""

    @property
    def author_list(self) -> list[str]:
        return [a.strip() for a in re.split(r"\n|;", self.authors) if a.strip()]

    @property
    def series_name(self) -> str:
        s = _text(self.value("meta.series")).strip()
        if s:
            return s
        return self.catalog.get("series") or ""

    @property
    def series_index(self) -> str:
        """Its number in the series, as written (3, 1.5), or "" if unknown."""
        if _text(self.value("meta.series")).strip():
            idx = self.value("meta.series_index")
            return format_index(idx) if isinstance(idx, (int, float, str)) and str(idx).strip() else ""
        return self.catalog.get("series_index") or ""

    @property
    def series_order(self) -> float:
        """Where it comes in its series, for sorting: its number, else its
        place in the catalog's series list."""
        try:
            return float(self.series_index)
        except ValueError:
            pos = self.catalog.get("series_pos") if self.catalog.get("series") == self.series_name else None
            return float(pos) if isinstance(pos, (int, float)) else float("inf")

    @property
    def series(self) -> str:
        s, idx = self.series_name, self.series_index
        return f"{s} #{idx}" if s and idx else s

    @property
    def tags(self) -> list[str]:
        """Its tags: those set in KOReader (keywords), else the catalog's."""
        kw = _text(self.value("meta.keywords"))
        if kw.strip():
            out: list[str] = []
            for t in re.split(r"[\n,;]", kw):
                t = " ".join(t.split())
                if t and t.casefold() not in (o.casefold() for o in out):
                    out.append(t)
            return out
        return list(self.catalog.get("tags") or [])

    @property
    def description(self) -> str:
        return _text(self.value("meta.description"))

    @property
    def status(self) -> str | None:
        return _text(self.value("status")) or None

    @property
    def status_label(self) -> str:
        return STATUS_LABELS.get(self.status or "", "")

    @property
    def rating(self) -> int | None:
        r = self.value("rating")
        return r if isinstance(r, int) else None

    @property
    def review(self) -> str:
        return _text(self.value("note"))

    @property
    def last_opened(self) -> int | None:
        h = self.value("hist")
        if isinstance(h, (int, float)):
            return int(h)
        return self.last_read

    @property
    def _main(self) -> Edition:
        # The edition read the most names the book when nothing else does.
        return max(self.editions, key=lambda e: (e.read_time, bool(e.title)))

    @property
    def read_time(self) -> int:
        return sum(e.read_time for e in self.editions)

    @property
    def first_read(self) -> int | None:
        times = [e.first_read for e in self.editions if e.first_read]
        return min(times) if times else None

    @property
    def last_read(self) -> int | None:
        times = [e.last_read for e in self.editions if e.last_read]
        return max(times) if times else None

    @property
    def progress(self) -> float | None:
        """How far it's been read: the newest synced progress from any of its
        files (none after it was cleared), else the furthest page in the
        statistics (books no device has sent progress for: Concordance
        before 0.4.2)."""
        if self.status == "complete":
            return 1.0
        rec = self._synced_progress
        if rec is not None:
            return None if rec.deleted else rec.value
        p = [e.progress for e in self.editions if e.progress is not None]
        return max(p) if p else None

    @property
    def progress_synced(self) -> bool:
        """Whether progress comes from the synced value (not the statistics)."""
        rec = self._synced_progress
        return self.status != "complete" and rec is not None and not rec.deleted

    @property
    def _synced_progress(self) -> Record | None:
        best = None
        alone = all(e.by_title for e in self.editions)
        for e in self.editions:
            if e.by_title and not alone:
                continue  # its book data stays its own (see Library._load)
            if e.synced_progress is not None and e.synced_progress.beats(best):
                best = e.synced_progress
        return best

    @property
    def highlights(self) -> list[Annotation]:
        return [a for a in self.annotations if not a.is_bookmark]

    def highlights_in(self, md5: str) -> int:
        """How many of its highlights apply to this file of it."""
        return sum(1 for a in self.highlights if md5 in a.files)

    @property
    def bookmarks(self) -> list[Annotation]:
        return [a for a in self.annotations if a.is_bookmark]

    @property
    def notes_count(self) -> int:
        return sum(1 for a in self.annotations if a.note and not a.is_bookmark)

    @property
    def joined_by(self) -> list[str]:
        """The UUIDs that tie this book's files together: those in two or more."""
        seen: dict[str, int] = {}
        for e in self.editions:
            for u in e.uuids:
                seen[u] = seen.get(u, 0) + 1
        return sorted(u for u, n in seen.items() if n > 1)

    @property
    def levels(self) -> list[dict]:
        """Its files grouped by how they're joined (docs/IDENTITY.md, "Two levels"):
        each set sharing positions, then the rest sharing the book ID, then
        files joined by title. Each: level, texts (letters), editions."""
        out: list[dict] = []
        by_set: dict[str, dict] = {}
        rest: dict[str, dict] = {}
        for e in self.editions:  # most read first, so are its groups
            if e.level == "pos":
                g = by_set.get(e.pos_set)
                if g is None:
                    g = by_set[e.pos_set] = {"level": "pos", "texts": [], "editions": []}
                    out.append(g)
            else:
                g = rest.setdefault(e.level, {"level": e.level, "texts": [], "editions": []})
            g["editions"].append(e)
            if e.text and e.text not in g["texts"]:
                g["texts"].append(e.text)
        order = {"own": 0, "id": 1, "title": 2}
        return out + sorted(rest.values(), key=lambda g: order[g["level"]])

    @property
    def texts(self) -> int:
        """How many different texts its files have (as far as known)."""
        return len({e.text for e in self.editions if e.text})

    @property
    def unread_texts(self) -> int:
        """Files whose text hasn't been read (no signature)."""
        return sum(1 for e in self.editions if not e.sig)

    def search_text(self) -> str:
        return "\n".join([self.title, self.authors, self.series, *self.tags]).casefold()


@dataclass
class Collection:
    id: str
    name: str
    books: list[Book] = field(default_factory=list)


def _decode(value: str | None):
    if value is None:
        return None
    try:
        return json.loads(value)
    except ValueError:
        return None


class Snapshot(NamedTuple):
    """Everything loaded, as it was at one moment (see Library.snapshot)."""
    books: dict[str, Book]          # by the book's id
    by_md5: dict[str, Book]         # by each of its files' MD5
    collections: dict[str, Collection]
    annotations: list               # newest first
    daily: dict[date, int]          # seconds read
    counts: dict[str, int]


class Library:
    def __init__(self, data_dir: Path):
        self.data_dir = Path(data_dir)
        self.stats_path = self.data_dir / "statistics.sqlite3"
        self.state_path = self.data_dir / "state.sqlite3"
        self.lock = threading.Lock()
        self.books: dict[str, Book] = {}
        self.by_md5: dict[str, Book] = {}
        self.collections: dict[str, Collection] = {}
        self.annotations: list[Annotation] = []
        self.daily: dict[date, int] = {}
        self.loaded_at: datetime | None = None
        self.counts: dict = {}

    # Connections ------------------------------------------------------------------

    def _connect(self, path: Path) -> sqlite3.Connection | None:
        if not path.exists():
            return None
        conn = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=10)
        return conn

    def stats(self) -> sqlite3.Connection | None:
        return self._connect(self.stats_path)

    # Loading ------------------------------------------------------------------------

    def reload(self) -> None:
        state = self._connect(self.state_path)
        stats = self.stats()
        if state is None or stats is None:
            return
        try:
            loaded = self._load(state, stats)
        except sqlite3.OperationalError as e:
            # The first import is still creating them: loaded once it's done.
            if self.loaded_at is not None or "no such table" not in str(e):
                raise
            return
        finally:
            state.close()
            stats.close()
        with self.lock:
            (self.books, self.by_md5, self.collections, self.annotations, self.daily, self.counts) = loaded
            self.loaded_at = datetime.now()

    def _load(self, state: sqlite3.Connection, stats: sqlite3.Connection):
        editions: dict[str, Edition] = {}

        def edition(md5: str) -> Edition:
            e = editions.get(md5)
            if e is None:
                e = editions[md5] = Edition(md5)
            return e

        def name(md5: str, title, authors):
            # "N/A" is what KOReader's statistics have for a book without one.
            e = edition(md5)
            if title and title != "N/A" and not e.title:
                e.title = title
            if authors and authors != "N/A" and not e.authors:
                e.authors = authors

        # Titles, best source first: statistics (the newest row per MD5), then
        # what highlights, book data and identity records carried.
        for md5, title, authors, pages in stats.execute(
                "SELECT md5, title, authors, pages FROM book WHERE md5 IS NOT NULL ORDER BY last_open DESC"):
            name(md5, title, authors)
            if pages and edition(md5).pages is None:
                edition(md5).pages = pages
        for md5, title, authors in state.execute("SELECT md5, title, authors FROM ann_books"):
            name(md5, title, authors)
        for md5, title, authors in state.execute(
                "SELECT md5, title, authors FROM book_books WHERE md5 <> ?", (COLLECTIONS_MD5,)):
            name(md5, title, authors)
        for md5, title, authors in state.execute("SELECT md5, title, authors FROM id_facts"):
            name(md5, title, authors)

        # Reading totals per file.
        for md5, secs, pages, first, last in stats.execute("""
                SELECT b.md5, sum(p.duration), count(DISTINCT p.id_book || ':' || p.page),
                       min(p.start_time), max(p.start_time + p.duration)
                FROM page_stat_data p JOIN book b ON b.id = p.id_book
                WHERE b.md5 IS NOT NULL GROUP BY b.md5"""):
            e = edition(md5)
            e.read_time, e.pages_read, e.first_read, e.last_read = secs or 0, pages or 0, first, last
            e.last_opened = max(e.last_opened, last or 0)
        for md5, opened in stats.execute(
                "SELECT md5, max(last_open) FROM book WHERE md5 IS NOT NULL GROUP BY md5"):
            if isinstance(opened, (int, float)):
                edition(md5).last_opened = max(edition(md5).last_opened, int(opened))
        # Progress: the furthest page read, as a share of the book.
        for md5, ratio in stats.execute("""
                SELECT b.md5, max(CAST(p.page AS REAL) / p.total_pages)
                FROM page_stat_data p JOIN book b ON b.id = p.id_book
                WHERE p.total_pages > 0 AND b.md5 IS NOT NULL GROUP BY b.md5"""):
            edition(md5).progress = min(ratio, 1.0) if ratio is not None else None

        # Book data, per file.
        props: dict[str, dict[str, Record]] = {}
        for md5, prop, updated, device, deleted, hsh, value in state.execute(
                "SELECT md5, prop, updated, device, deleted, hash, value FROM book_merged"):
            if md5 != COLLECTIONS_MD5:
                edition(md5)
            rec = props.setdefault(md5, {})[prop] = Record(updated, device, bool(deleted), hsh, _decode(value))
            if prop == "progress" and md5 != COLLECTIONS_MD5 and (rec.deleted or (
                    isinstance(rec.value, (int, float)) and 0 <= rec.value <= 1)):
                e = edition(md5)
                if rec.beats(e.synced_progress):
                    e.synced_progress = rec
            if prop == "hist" and md5 != COLLECTIONS_MD5 and not rec.deleted and isinstance(rec.value, (int, float)):
                edition(md5).last_opened = max(edition(md5).last_opened, int(rec.value))

        # Annotations: key by key, the winner across the files that share
        # positions, deletions included (the plugin's loadEffective).
        pos_of = dict(state.execute("SELECT md5, grp FROM id_pos"))
        pos_files: dict[str, set] = {}
        for md5, grp in pos_of.items():
            pos_files.setdefault(grp, set()).add(md5)
        effective: dict[tuple, dict[str, Record]] = {}
        for md5, kind, key, updated, device, deleted, hsh, fields in state.execute(
                "SELECT md5, kind, key, updated, device, deleted, hash, fields FROM ann_merged ORDER BY md5"):
            rec = Record(updated, device, bool(deleted), hsh, _decode(fields), md5)
            if not deleted:
                edition(md5).kinds.add(kind)
            grp = pos_of.get(md5)
            recs = effective.setdefault(("pos", grp, kind) if grp else ("file", md5, kind), {})
            if rec.beats(recs.get(key)):
                recs[key] = rec
        annotations: list[Annotation] = []
        for (_, _, kind), recs in effective.items():
            for key, rec in items_of(recs, kind):
                if isinstance(rec.value, dict):
                    files = frozenset(pos_files.get(pos_of.get(rec.md5), ())) | {rec.md5}
                    annotations.append(Annotation(rec.md5, kind, key, rec.updated, rec.device, rec.value, files))

        # The UUIDs of each file (book identity: the file's own, and links from
        # Athenaeum naming its catalog book), for finding covers.
        file_uuids: dict[str, set] = {}
        for uuid, md5 in state.execute("SELECT uuid, md5 FROM id_uuids"):
            file_uuids.setdefault(md5, set()).add(uuid.lower())
        # A link counts while its number is above every unlink's of the same
        # match (id/store.lua); withdrawn ones aren't shown.
        unlinked = {(md5, uuids): n for md5, uuids, n in state.execute(
            "SELECT md5, uuids, max(ifnull(n, 0)) FROM id_facts WHERE src = 'unlink' GROUP BY md5, uuids")}
        for md5, src, sig, device, uuids, n in state.execute(
                "SELECT md5, src, sig, device, uuids, ifnull(n, 0) FROM id_facts"):
            e = editions.get(md5)
            if src == "unlink" or (src == "link" and n <= unlinked.get((md5, uuids), -1)):
                continue
            if e is not None:
                e.sources.add(src)
                e.reported_by.add(device)
                if sig and not e.sig:
                    e.sig = sig

        # Groups: files the plugin joined as one book, then files without an
        # identity record by title.
        group_of: dict[str, str] = {}
        for md5, grp in state.execute("SELECT md5, grp FROM id_groups"):
            group_of[md5] = grp
        in_group = set(group_of)
        # As the plugin has it: a file with only withdrawn links has no record.
        recorded = set(file_uuids)
        # Files a device read on its disk: a "file" fact. Neither a "sidecar"
        # fact (a sidecar's MD5 whose file was replaced by another) nor a
        # "link" (another plugin matching a file to a catalog book, often by
        # title) says the text with that MD5 is still there.
        on_disk = {md5 for (md5,) in state.execute(
            "SELECT DISTINCT md5 FROM id_facts WHERE src = 'file'")}
        by_title = title_groups(group_of, recorded, list(stats.execute(
            "SELECT DISTINCT md5, title, authors FROM book WHERE md5 IS NOT NULL")))
        for md5 in by_title:
            if md5 in editions:
                editions[md5].by_title = True
        members: dict[str, list[str]] = {}
        for md5 in editions:
            members.setdefault(group_of.get(md5, md5), []).append(md5)

        books: dict[str, Book] = {}
        by_md5: dict[str, Book] = {}
        for md5s in members.values():
            md5s.sort()
            eds = sorted((editions[m] for m in md5s), key=lambda e: -e.read_time)
            # A catalog book's key isn't a file: its book data counts (merged
            # below, over md5s), but it's only listed when there's no file.
            files = [e for e in eds if not e.cloud]
            file_md5s = [m for m in md5s if not editions[m].cloud]
            merged: dict[str, Record] = {}
            # Joined to a recorded file by title: for statistics only. With no
            # recorded file, the files' book data is all there is of the book.
            alone = all(m in by_title for m in md5s)
            for m in md5s:
                if m in by_title and not alone:
                    continue
                for prop, rec in props.get(m, {}).items():
                    if not is_group_prop(prop):
                        continue
                    if rec.beats(merged.get(prop)):
                        merged[prop] = rec
            book = Book(id=(file_md5s or md5s)[0], editions=files or eds, props=merged)
            letters: dict[str, str] = {}
            for e in eds:  # the most-read file's text is A
                e.uuids = file_uuids.get(e.md5, set())
                e.pos_set = pos_of.get(e.md5)
                e.level = ("title" if e.md5 in by_title else "pos" if e.pos_set
                           else "id" if e.md5 in in_group else "own")
                if e.sig:
                    e.text = letters.setdefault(e.sig, chr(ord("A") + len(letters)))
            for e in eds:  # the most-read file's identifiers first
                book.uuids += sorted(file_uuids.get(e.md5, set()) - set(book.uuids))
            book.collections = sorted(p[5:] for p, r in merged.items() if p.startswith("coll.") and not r.deleted and r.value)
            books[book.id] = book
            for m in md5s:
                by_md5[m] = book

        # Superseded files: a book's file that no device reports having on disk
        # (no "file" identity fact), and either
        # - another of its files was opened after it,
        # - a device reports its sidecar now belongs to another file (a
        #   "sidecar" fact: the file was replaced in place, and KOReader keeps
        #   reading the new one under the old MD5, so nothing is opened later),
        #   or
        # - it has identity facts, none of them "file" (only a "link" from
        #   another plugin, say), and another of its files is on disk. A stray
        #   old copy opened once on a device that never scanned it would
        #   otherwise count as the newest file and keep its highlights shown.
        # Its highlights point into a text that's gone, so they're left out,
        # unless another file of the book is known to have the same text. PDFs
        # and other files identity doesn't read only count as superseded by a
        # file opened later.
        replaced = {md5 for (md5,) in state.execute(
            "SELECT DISTINCT md5 FROM id_facts WHERE src = 'sidecar'")}
        for b in books.values():
            newest = max(e.last_opened for e in b.editions)
            present = {e.md5 for e in b.editions if e.md5 in on_disk}
            for e in b.editions:
                e.superseded = e.md5 not in on_disk and (
                    e.md5 in replaced or (len(b.editions) > 1 and e.last_opened < newest)
                    or (e.md5 in recorded and bool(present)))
        shown: list[Annotation] = []
        for a in annotations:
            a.book = by_md5[a.md5]
            # Those of files sharing positions are one list, under the
            # most-read one that isn't replaced.
            fits = [e.md5 for e in a.book.editions if e.md5 in a.files and not e.superseded]
            if not fits:
                a.book.superseded.append(a)
            else:
                a.md5 = fits[0]
                a.book.annotations.append(a)
                shown.append(a)
        annotations = shown
        for b in books.values():
            b.annotations.sort(key=lambda a: (b.md5s.index(a.md5), a.kind, a.order))

        # Books with nothing to show (no title, readings, highlights or data)
        # are left out: an MD5 only named by an identity fact, say.
        for bid in [bid for bid, b in books.items()
                    if not b.read_time and not b.annotations and not b.superseded and not b.props]:
            for m in books[bid].md5s:
                by_md5.pop(m, None)
            del books[bid]

        # Collections.
        collections: dict[str, Collection] = {}
        for prop, rec in props.get(COLLECTIONS_MD5, {}).items():
            if prop.startswith("coll.") and not rec.deleted and isinstance(rec.value, dict):
                cid = prop[5:]
                collections[cid] = Collection(cid, _text(rec.value.get("name")) or cid)
        for b in books.values():
            for cid in b.collections:
                if cid not in collections:
                    collections[cid] = Collection(cid, "Favorites" if cid == "favorites" else cid)
                collections[cid].books.append(b)
        for c in collections.values():
            c.books.sort(key=lambda b: b.title.casefold())

        daily = {}
        for day, secs in stats.execute("""
                SELECT date(start_time, 'unixepoch', 'localtime'), sum(duration)
                FROM page_stat_data GROUP BY 1"""):
            if d := _day(day):
                daily[d] = secs

        annotations.sort(key=lambda a: a.created or datetime.min, reverse=True)
        counts = {
            "books": len(books),
            "highlights": sum(1 for a in annotations if not a.is_bookmark),
            "notes": sum(1 for a in annotations if a.note and not a.is_bookmark),
            "bookmarks": sum(1 for a in annotations if a.is_bookmark),
            "readings": stats.execute("SELECT count(*) FROM page_stat_data").fetchone()[0],
            "files": len(editions),
            "versions": sum(1 for b in books.values() if len(b.editions) > 1),
        }
        return books, by_md5, collections, annotations, daily, counts

    # Queries ---------------------------------------------------------------------

    def snapshot(self) -> Snapshot:
        with self.lock:
            return Snapshot(self.books, self.by_md5, self.collections, self.annotations, self.daily, self.counts)

    @_while_created(list)
    def sessions(self, md5s: list[str]) -> list[dict]:
        """Reading sessions of these files, newest first."""
        conn = self.stats()
        if conn is None or not md5s:
            return []
        try:
            marks = ",".join("?" * len(md5s))
            rows = conn.execute(f"""
                SELECT b.md5, p.page, p.start_time, p.duration, p.total_pages
                FROM page_stat_data p JOIN book b ON b.id = p.id_book
                WHERE b.md5 IN ({marks}) ORDER BY p.start_time""", md5s).fetchall()
        finally:
            conn.close()
        sessions: list[dict] = []
        cur = None
        for md5, page, start, dur, total in rows:
            if cur is None or start - cur["end"] > SESSION_GAP or md5 != cur["md5"]:
                cur = {"md5": md5, "start": start, "end": start + dur, "time": 0, "pages": set(),
                       "first": page, "last": page, "total": total}
                sessions.append(cur)
            cur["end"] = max(cur["end"], start + dur)
            cur["time"] += dur
            cur["pages"].add(page)
            cur["last"] = page
            cur["total"] = total or cur["total"]
        for s in sessions:
            s["pages"] = len(s["pages"])
        sessions.reverse()
        return sessions

    @_while_created(dict)
    def daily_for(self, md5s: list[str]) -> dict[date, int]:
        conn = self.stats()
        if conn is None or not md5s:
            return {}
        try:
            marks = ",".join("?" * len(md5s))
            return {day: s for d, s in conn.execute(f"""
                SELECT date(p.start_time, 'unixepoch', 'localtime'), sum(p.duration)
                FROM page_stat_data p JOIN book b ON b.id = p.id_book
                WHERE b.md5 IN ({marks}) GROUP BY 1""", md5s) if (day := _day(d))}
        finally:
            conn.close()

    @_while_created(dict)
    def daily_books(self, start: int, end: int) -> dict[date, dict[str, tuple[int, int]]]:
        """For readings starting in [start, end): {day: {md5: (seconds, pages)}}.
        Pages are the distinct pages of that file seen that day."""
        conn = self.stats()
        if conn is None:
            return {}
        out: dict[date, dict[str, tuple[int, int]]] = {}
        try:
            for day, md5, secs, pages in conn.execute("""
                    SELECT date(p.start_time, 'unixepoch', 'localtime'), b.md5, sum(p.duration),
                           count(DISTINCT p.id_book || ':' || p.page)
                    FROM page_stat_data p JOIN book b ON b.id = p.id_book
                    WHERE p.start_time >= ? AND p.start_time < ? AND b.md5 IS NOT NULL
                    GROUP BY 1, 2""", (start, end)):
                if d := _day(day):
                    out.setdefault(d, {})[md5] = (secs or 0, pages or 0)
        finally:
            conn.close()
        return out

    @staticmethod
    def _no_period() -> dict:
        return {"by_md5": {}, "hours": [0] * 24, "weekdays": [0] * 7}

    @_while_created(lambda: Library._no_period())
    def period_stats(self, start: int, end: int) -> dict:
        """Totals for readings starting in [start, end): by book, hour and weekday."""
        conn = self.stats()
        if conn is None:
            return self._no_period()
        try:
            by_md5 = {m: (s, p) for m, s, p in conn.execute("""
                SELECT b.md5, sum(p.duration), count(DISTINCT p.id_book || ':' || p.page)
                FROM page_stat_data p JOIN book b ON b.id = p.id_book
                WHERE p.start_time >= ? AND p.start_time < ? GROUP BY b.md5""", (start, end))}
            hours = [0] * 24
            for h, s in conn.execute("""
                    SELECT CAST(strftime('%H', start_time, 'unixepoch', 'localtime') AS INTEGER), sum(duration)
                    FROM page_stat_data WHERE start_time >= ? AND start_time < ? GROUP BY 1""", (start, end)):
                if h is not None:
                    hours[h] = s
            weekdays = [0] * 7  # Monday first
            for w, s in conn.execute("""
                    SELECT CAST(strftime('%w', start_time, 'unixepoch', 'localtime') AS INTEGER), sum(duration)
                    FROM page_stat_data WHERE start_time >= ? AND start_time < ? GROUP BY 1""", (start, end)):
                if w is not None:
                    weekdays[(w + 6) % 7] = s
        finally:
            conn.close()
        return {"by_md5": by_md5, "hours": hours, "weekdays": weekdays}
