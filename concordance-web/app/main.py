"""Concordance web: browse the books, highlights and reading statistics Concordance
keeps on the server.

Configuration (environment):
  CONCORDANCE_READING_DIR  the server's <folder>/Reading (default /data/reading), read only
  CONCORDANCE_DATA_DIR     where the app keeps its databases (default /cache)
  SYNC_INTERVAL         seconds between imports (default 60)
  WEB_USERNAME, WEB_PASSWORD   if both set, pages need HTTP basic auth
  LUAJIT, INGEST_SCRIPT        how to run the ingester
"""

from __future__ import annotations

import asyncio
import base64
import binascii
import hashlib
import hmac
import json
import logging
import os
import re
import secrets
import sqlite3
from contextlib import asynccontextmanager
from datetime import date, datetime, timedelta
from pathlib import Path
from urllib.parse import parse_qs, quote, urlencode

from starlette.applications import Starlette
from starlette.exceptions import HTTPException
from starlette.middleware import Middleware
from starlette.requests import Request
from starlette.responses import JSONResponse, PlainTextResponse, RedirectResponse, Response
from starlette.routing import Mount, Route
from starlette.staticfiles import StaticFiles
from starlette.templating import Jinja2Templates

from . import charts, formatting
from .cwa import CWA, Client, CWAError, origin, plain_text
from .library import STATUS_LABELS, Library
from .settings import Settings
from .sync import Syncer
from .version import CONCORDANCE_VERSION, VERSION

log = logging.getLogger("uvicorn.error")  # shown in the container's log

HERE = Path(__file__).resolve().parent
READING_DIR = Path(os.environ.get("CONCORDANCE_READING_DIR", "/data/reading"))
DATA_DIR = Path(os.environ.get("CONCORDANCE_DATA_DIR", "/cache"))
INTERVAL = int(os.environ.get("SYNC_INTERVAL", "60"))
LUAJIT = os.environ.get("LUAJIT", "luajit")
INGEST_SCRIPT = os.environ.get("INGEST_SCRIPT", str(HERE.parent / "ingest" / "ingest.lua"))
USERNAME = os.environ.get("WEB_USERNAME", "")
PASSWORD = os.environ.get("WEB_PASSWORD", "")

library = Library(DATA_DIR)
settings = Settings(DATA_DIR / "settings.json")
cwa = CWA(settings, DATA_DIR)
syncer = Syncer(library, [LUAJIT, INGEST_SCRIPT, str(READING_DIR), str(DATA_DIR)], INTERVAL)

templates = Jinja2Templates(directory=str(HERE / "templates"))
env = templates.env
env.filters.update(duration=formatting.duration, when=formatting.when, day=formatting.day,
                   clock=formatting.clock, percent=formatting.percent, stars=formatting.stars,
                   day_iso=formatting.day_iso)


def cover_url(book) -> str | None:
    return f"/cover/{book.id}" if cwa.cover_href(book.uuids) else None


def books_url(request: Request, drop: str) -> str:
    """This Books list without one of its filters."""
    params = [(k, v) for k, v in request.query_params.multi_items() if k != drop and v]
    return "/books" + ("?" + urlencode(params) if params else "")


env.globals.update(STATUS_LABELS=STATUS_LABELS, syncer=syncer, cover_url=cover_url, books_url=books_url,
                   VERSION=VERSION, CONCORDANCE_VERSION=CONCORDANCE_VERSION)


def snapshot():
    """library.snapshot(), with what the catalog says attached to each book."""
    snap = library.snapshot()
    for b in snap[0].values():
        b.catalog = cwa.metadata(b.uuids)
    return snap


# Forms carry a token only this app's pages have, tied to a cookie, so that
# another site can't post them with a saved login. Not only by the browser's
# own headers: it leaves out Sec-Fetch-Site for plain HTTP addresses, and a
# proxy may change Host, so Origin can't be compared with it.
FORM_COOKIE = "concordance_form"


def form_token(cookie: str) -> str:
    return hmac.new(settings.form_key().encode(), cookie.encode(), hashlib.sha256).hexdigest()


def render(request: Request, name: str, **ctx) -> Response:
    cookie = request.cookies.get(FORM_COOKIE) or secrets.token_urlsafe(24)
    response = templates.TemplateResponse(request, name, {"form_token": form_token(cookie), **ctx})
    if not request.cookies.get(FORM_COOKIE):  # none, or an empty one
        response.set_cookie(FORM_COOKIE, cookie, httponly=True, samesite="lax", secure=request.url.scheme == "https")
    return response


# Reading times count from 1970 (which starts on 31 December west of Greenwich).
FIRST_DAY = date(1969, 12, 31)


def ts(d: date) -> int:
    return int(datetime(d.year, d.month, d.day).timestamp())


def streaks(daily: dict[date, int], today: date) -> tuple[int, int]:
    """(current streak, longest streak) in days with any reading."""
    days = sorted(d for d, s in daily.items() if s > 0)
    longest = run = 0
    prev = None
    for d in days:
        run = run + 1 if prev and (d - prev).days == 1 else 1
        longest = max(longest, run)
        prev = d
    current = 0
    d = today if daily.get(today) else today - timedelta(days=1)
    while daily.get(d):
        current += 1
        d -= timedelta(days=1)
    return current, longest


def books_by_day(by_md5, start: date, end: date) -> dict[date, list[tuple]]:
    """{day: [(book, seconds, pages)], longest first} for days in [start, end]."""
    out = {}
    for d, per_md5 in library.daily_books(ts(start), ts(end + timedelta(days=1))).items():
        merged: dict[str, list] = {}
        for md5, (secs, pages) in per_md5.items():
            b = by_md5.get(md5)
            if b:
                row = merged.setdefault(b.id, [b, 0, 0])
                row[1] += secs
                row[2] += pages
        out[d] = sorted((tuple(r) for r in merged.values()), key=lambda r: -r[1])
    return out


def month_calendar(by_md5, month: date, today: date) -> dict:
    """A Monday-first month grid: weeks of (day, [(book, seconds, pages)]); None pads the edges."""
    last = (month.replace(day=28) + timedelta(days=4)).replace(day=1) - timedelta(days=1)
    read = books_by_day(by_md5, month, min(last, today))
    cells: list = [None] * month.weekday()
    cells += [(month + timedelta(days=i), read.get(month + timedelta(days=i), []))
              for i in range(last.day)]
    cells += [None] * (-len(cells) % 7)
    prev = (month - timedelta(days=1)).replace(day=1)
    nxt = last + timedelta(days=1)
    return {"month": month, "weeks": [cells[i:i + 7] for i in range(0, len(cells), 7)],
            "prev": prev if prev >= FIRST_DAY.replace(day=1) else None, "next": nxt if nxt <= today else None}


# Pages ---------------------------------------------------------------------------------
#
# Anything that reads a database or a file runs in a thread: here it would hold
# up every other request, and the importer's progress.

async def home(request: Request):
    books, by_md5, _, annotations, daily, counts = snapshot()
    today = date.today()
    try:
        month = date.fromisoformat(request.query_params.get("month", "") + "-01")
    except ValueError:
        month = today.replace(day=1)
    if month > today or month < FIRST_DAY.replace(day=1):
        month = today.replace(day=1)

    # Pages per day over the last two weeks.
    first = today - timedelta(days=13)
    recent_days = await asyncio.to_thread(books_by_day, by_md5, first, today)
    month_cal = await asyncio.to_thread(month_calendar, by_md5, month, today)
    page_items, page_links = [], []
    for i in range(14):
        d = first + timedelta(days=i)
        pages = sum(p for _, _, p in recent_days.get(d, []))
        page_items.append((f"{d:%a %-d}", pages, f"{d:%a %-d %b}"))
        page_links.append(f"/day/{d.isoformat()}")
    pages_chart = charts.bars(page_items, aria="Pages read per day, last two weeks", unit=("page", "pages"),
                              width=960, height=180, links=page_links)
    week = today - timedelta(days=today.weekday())

    def since(d0: date) -> int:
        return sum(s for d, s in daily.items() if d0 <= d <= today)

    current, longest = streaks(daily, today)
    tiles = [
        ("Today", formatting.duration(daily.get(today, 0))),
        ("This week", formatting.duration(since(week))),
        ("This month", formatting.duration(since(today.replace(day=1)))),
        (f"{today.year}", formatting.duration(since(today.replace(month=1, day=1)))),
        ("Streak", f"{current} day{'s' if current != 1 else ''}"),
        ("Longest streak", f"{longest} days"),
    ]
    recent = sorted((b for b in books.values() if b.last_opened), key=lambda b: -b.last_opened)
    reading = [b for b in recent if b.status not in ("complete", "abandoned")][:6]
    return render(request, "home.html", tiles=tiles, reading=reading, recent=recent[:12],
                  highlights=annotations[:8], counts=counts,
                  calendar=charts.calendar(daily, today, link="/day/"), legend=charts.calendar_legend(),
                  pages_chart=pages_chart, pages_total=sum(v for _, v, _ in page_items),
                  month_cal=month_cal, today=today)


SORTS = {
    "recent": ("Last opened", lambda b: -(b.last_opened or 0)),
    "title": ("Title", lambda b: b.title.casefold()),
    "author": ("Author", lambda b: (b.authors.casefold(), b.title.casefold())),
    "time": ("Time read", lambda b: -b.read_time),
    "highlights": ("Highlights", lambda b: -len(b.highlights)),
    "rating": ("Rating", lambda b: (-(b.rating or 0), b.title.casefold())),
    "series": ("Series", lambda b: (not b.series_name, b.series_name.casefold(), b.series_order, b.title.casefold())),
}

# The ways books are grouped (the tabs beside Books): page path -> (title,
# the books' names for it, the /books filter it links to).
GROUPS = {
    "authors": ("Authors", lambda b: b.author_list, "author"),
    "series": ("Series", lambda b: [b.series_name] if b.series_name else [], "series"),
    "tags": ("Tags", lambda b: b.tags, "tag"),
}
GROUP_SORTS = {
    "name": ("Name", lambda g: g["name"].casefold()),
    "books": ("Books", lambda g: (-len(g["books"]), g["name"].casefold())),
    "recent": ("Last opened", lambda g: (-(g["last_opened"] or 0), g["name"].casefold())),
    "time": ("Time read", lambda g: (-g["read_time"], g["name"].casefold())),
}


def group_books(books, names_of) -> list[dict]:
    """Books by each name names_of gives them (case aside: the name most
    books use is shown)."""
    groups: dict[str, dict] = {}
    for b in books:
        for name in names_of(b):
            g = groups.setdefault(name.casefold(), {"names": {}, "books": [], "ids": set()})
            g["names"][name] = g["names"].get(name, 0) + 1
            if b.id not in g["ids"]:
                g["ids"].add(b.id)
                g["books"].append(b)
    out = []
    for g in groups.values():
        name = max(g["names"], key=lambda n: (g["names"][n], n))
        items = g["books"]
        opened = [b.last_opened for b in items if b.last_opened]
        out.append({"name": name, "books": items, "read_time": sum(b.read_time for b in items),
                    "finished": sum(1 for b in items if b.status == "complete"),
                    "last_opened": max(opened) if opened else None})
    return out


async def books_page(request: Request):
    books, _, collections, _, _, _ = snapshot()
    q = request.query_params.get("q", "").strip()
    status = request.query_params.get("status", "")
    coll = request.query_params.get("coll", "")
    author = request.query_params.get("author", "").strip()
    series = request.query_params.get("series", "").strip()
    tag = request.query_params.get("tag", "").strip()
    sort = request.query_params.get("sort", "") or ("series" if series else "recent")
    items = list(books.values())
    if q:
        terms = q.casefold().split()
        items = [b for b in items if all(t in b.search_text() for t in terms)]
    if status == "none":
        items = [b for b in items if not b.status]
    elif status:
        items = [b for b in items if b.status == status]
    if coll:
        items = [b for b in items if coll in b.collections]
    if author:
        items = [b for b in items if author.casefold() in (a.casefold() for a in b.author_list)]
    if series:
        items = [b for b in items if b.series_name.casefold() == series.casefold()]
    if tag:
        items = [b for b in items if tag.casefold() in (t.casefold() for t in b.tags)]
    items.sort(key=SORTS.get(sort, SORTS["recent"])[1])
    picked = [(label, key, value) for label, key, value in
              (("Author", "author", author), ("Series", "series", series), ("Tag", "tag", tag)) if value]
    return render(request, "books.html", books=items, q=q, status=status, coll=coll, sort=sort, picked=picked,
                  sorts=SORTS, collections=sorted(collections.values(), key=lambda c: c.name.casefold()),
                  total=len(books))


async def groups_page(request: Request):
    kind = request.url.path.strip("/")
    title, names_of, param = GROUPS[kind]
    books, *_ = snapshot()
    sort = request.query_params.get("sort", "name")
    groups = group_books(books.values(), names_of)
    groups.sort(key=GROUP_SORTS.get(sort, GROUP_SORTS["name"])[1])
    for g in groups:
        g["books"].sort(key=SORTS["series"][1] if kind == "series" else SORTS["recent"][1])
    return render(request, "groups.html", kind=kind, title=title, param=param, groups=groups,
                  sort=sort, sorts=GROUP_SORTS, total=len(books), catalog=cwa.configured)


def _long_book_chart(daily: dict[date, int], first: date, last: date):
    """Years of reading, by month, or by year from ten years on. A device's
    clock can be far off, so over a century only the years with reading."""
    totals: dict[tuple[int, int], int] = {}
    by_month = last.year - first.year <= 10
    for d, s in daily.items():
        key = (d.year, d.month if by_month else 1)
        totals[key] = totals.get(key, 0) + s
    if by_month:
        keys = [(y, m) for y in range(first.year, last.year + 1) for m in range(1, 13)
                if (first.year, first.month) <= (y, m) <= (last.year, last.month)]
        items = [(f"{date(y, m, 1):%b %Y}", totals.get((y, m), 0), f"{date(y, m, 1):%B %Y}") for y, m in keys]
    else:
        years = range(first.year, last.year + 1) if last.year - first.year <= 100 else sorted(y for y, _ in totals)
        items = [(str(y), totals.get((y, 1), 0), str(y)) for y in years]
    unit = "month" if by_month else "year"
    return charts.bars(items, label_every=max(1, len(items) // 8), aria=f"Reading time per {unit}",
                       width=960, height=200), f"per {unit}"


def _book_chart(daily: dict[date, int], first: date, last: date):
    span = (last - first).days + 1
    if span <= 90:
        items = []
        for i in range(span):
            d = first + timedelta(days=i)
            items.append((f"{d:%-d %b}", daily.get(d, 0), f"{d:%a %-d %b %Y}"))
        return charts.bars(items, label_every=max(1, span // 8), aria="Reading time per day",
                           width=960, height=200), "per day"
    if span > 3 * 366:
        return _long_book_chart(daily, first, last)
    weeks: dict[date, int] = {}
    for d, s in daily.items():
        monday = d - timedelta(days=d.weekday())
        weeks[monday] = weeks.get(monday, 0) + s
    start = first - timedelta(days=first.weekday())
    n = (last - start).days // 7 + 1
    items = [(f"{start + timedelta(weeks=i):%-d %b}", weeks.get(start + timedelta(weeks=i), 0),
              f"Week of {start + timedelta(weeks=i):%-d %b %Y}") for i in range(n)]
    return charts.bars(items, label_every=max(1, n // 8), aria="Reading time per week",
                       width=960, height=200), "per week"


async def book_page(request: Request):
    _, by_md5, collections, _, _, _ = snapshot()
    book = by_md5.get(request.path_params["id"])
    if book is None:
        raise HTTPException(404, "No such book")
    if book.id != request.path_params["id"]:
        return RedirectResponse(f"/book/{book.id}", 301)
    sessions = await asyncio.to_thread(library.sessions, book.md5s)
    chart = scope = None
    if sessions:
        daily = await asyncio.to_thread(library.daily_for, book.md5s)
        if daily:
            chart, scope = _book_chart(daily, min(daily), max(daily))
    chapters: list[tuple[str, str, list]] = []  # (edition md5, chapter, highlights)
    for a in book.annotations:
        if not chapters or chapters[-1][0] != a.md5 or chapters[-1][1] != a.chapter:
            chapters.append((a.md5, a.chapter, []))
        chapters[-1][2].append(a)
    # A description set in KOReader comes first, then the library's (Calibre-Web).
    description = plain_text(book.description) or cwa.description(book.uuids)
    return render(request, "book.html", book=book, sessions=sessions, chart=chart, chart_scope=scope,
                  chapters=chapters, collections=collections, description=description,
                  multi=len({a.md5 for a in book.annotations}) > 1)


async def book_markdown(request: Request):
    _, by_md5, _, _, _, _ = snapshot()
    book = by_md5.get(request.path_params["id"])
    if book is None:
        raise HTTPException(404, "No such book")
    lines = [f"# {book.title}", ""]
    if book.authors:
        lines += [f"*{book.authors}*", ""]
    if book.review:
        lines += ["## Review", "", book.review, ""]
    chapter = None
    for a in book.annotations:
        if a.chapter != chapter:
            chapter = a.chapter
            lines += [f"## {chapter or 'Highlights'}", ""]
        if a.is_bookmark:
            lines += ["🔖 *Bookmark*" + (f": {a.label}" if a.label else ""), ""]
        else:
            lines += ["> " + a.text.replace("\n", "\n> "), ""]
        if a.note:
            lines += [a.note, ""]
        meta = " · ".join(x for x in (a.page_label, a.made_at) if x)
        if meta:
            lines += [f"<sub>{meta}</sub>", ""]
    name = "".join(c if c.isalnum() or c in " -_" else "_" for c in book.title).strip() or "highlights"
    # Headers are Latin-1: the full name encoded, and a plain one for old browsers.
    plain = "".join(c if c.isascii() else "_" for c in name) if any(c.isascii() and c.isalnum() for c in name) else "highlights"
    return PlainTextResponse("\n".join(lines), media_type="text/markdown; charset=utf-8",
                             headers={"Content-Disposition": f'attachment; filename="{plain}.md"; '
                                                            f"filename*=UTF-8''{quote(name, safe='')}.md"})


PAGE_SIZE = 50
COLORS = ("yellow", "orange", "red", "purple", "blue", "cyan", "green", "olive", "gray")


async def highlights_page(request: Request):
    _, _, _, annotations, _, _ = snapshot()
    q = request.query_params.get("q", "").strip()
    color = request.query_params.get("color", "")
    notes = request.query_params.get("notes", "")
    kind = request.query_params.get("kind", "")
    if kind not in ("highlights", "bookmarks"):
        kind = ""
    items = annotations
    if kind:
        items = [a for a in items if a.is_bookmark == (kind == "bookmarks")]
    if q:
        terms = q.casefold().split()
        items = [a for a in items
                 if all(t in f"{a.text}\n{a.note}\n{a.chapter}\n{a.book.title}\n{a.book.authors}".casefold()
                        for t in terms)]
    if color:
        items = [a for a in items if not a.is_bookmark and a.color == color]
    if notes:
        items = [a for a in items if a.note]
    try:
        page = max(1, int(request.query_params.get("page", "1")))
    except ValueError:
        page = 1
    pages = max(1, (len(items) + PAGE_SIZE - 1) // PAGE_SIZE)
    page = min(page, pages)
    shown = items[(page - 1) * PAGE_SIZE: page * PAGE_SIZE]
    used = sorted({a.color for a in annotations if not a.is_bookmark},
                  key=lambda c: COLORS.index(c) if c in COLORS else 99)
    return render(request, "highlights.html", items=shown, total=len(items), q=q, color=color,
                  notes=notes, kind=kind, page=page, pages=pages, colors=used)


async def day_page(request: Request):
    try:
        d = date.fromisoformat(request.path_params["day"])
    except ValueError:
        raise HTTPException(404, "Not a date")
    books, by_md5, _, annotations, daily, _ = snapshot()
    last = max((date.today(), *daily))  # later than today: a device's clock is ahead
    if not FIRST_DAY <= d <= last:
        raise HTTPException(404, "No reading then")
    end = ts(d + timedelta(days=1)) if d < date.max else ts(d) + 86400
    stats = await asyncio.to_thread(library.period_stats, ts(d), end)
    read = {}
    for md5, (secs, pages) in stats["by_md5"].items():
        b = by_md5.get(md5)
        if b:
            t, p = read.get(b.id, (0, 0))
            read[b.id] = (t + secs, p + pages)
    rows = sorted(((books[i], t, p) for i, (t, p) in read.items()), key=lambda r: -r[1])
    made = [a for a in annotations if a.created and a.created.date() == d]
    hours = [(f"{h:02d}", s, f"{h:02d}:00–{h:02d}:59") for h, s in enumerate(stats["hours"])]
    return render(request, "day.html", day=d, rows=rows, total=daily.get(d, 0), highlights=made,
                  hours=charts.bars(hours, height=120, label_every=3, aria="Reading time per hour"),
                  prev=d - timedelta(days=1) if d > FIRST_DAY else None,
                  next=d + timedelta(days=1) if d < last else None)


async def stats_page(request: Request):
    books, by_md5, _, _, daily, counts = snapshot()
    today = date.today()
    years = sorted({d.year for d in daily if d <= today} | {today.year}, reverse=True)
    sel = request.query_params.get("year", str(today.year))
    if sel == "all":
        start, end = date(min(years), 1, 1), today
        bars = charts.bars([(str(y), sum(s for d, s in daily.items() if d.year == y), str(y))
                            for y in sorted(years)], aria="Reading time per year",
                            width=960, height=200)
        bars_title = "Per year"
        cal = None
        label = "All time"
    else:
        try:
            year = int(sel)
        except ValueError:
            year = today.year
        if year not in years:
            raise HTTPException(404, "No reading that year")
        start, end = date(year, 1, 1), min(date(year, 12, 31), today) if year == today.year else date(year, 12, 31)
        months = []
        for m in range(1, 13):
            secs = sum(s for d, s in daily.items() if d.year == year and d.month == m)
            months.append((date(year, m, 1).strftime("%b"), secs, date(year, m, 1).strftime("%B %Y")))
        bars = charts.bars(months, aria=f"Reading time per month, {year}", width=960, height=200)
        bars_title = "Per month"
        cal_end = date(year, 12, 31) if year < today.year else today
        weeks = ((cal_end - (date(year, 1, 1) - timedelta(days=date(year, 1, 1).weekday()))).days // 7) + 1
        cal = charts.calendar({d: s for d, s in daily.items() if d.year == year}, cal_end, weeks=weeks, link="/day/",
                              first=date(year, 1, 1))
        label = str(year)
        sel = str(year)
    period = await asyncio.to_thread(library.period_stats, ts(start), ts(end + timedelta(days=1)))
    per_book: dict[str, list] = {}
    for md5, (secs, pages) in period["by_md5"].items():
        b = by_md5.get(md5)
        if b:
            row = per_book.setdefault(b.id, [b, 0, 0])
            row[1] += secs
            row[2] += pages
    top = sorted(per_book.values(), key=lambda r: -r[1])
    in_range = {d: s for d, s in daily.items() if start <= d <= end}
    total = sum(in_range.values())
    days_read = sum(1 for s in in_range.values() if s)
    _, longest = streaks(in_range, end)
    finished = [b for b in books.values() if b.status == "complete" and b.props.get("status")
                and (at := formatting.moment(b.props["status"].updated)) and start <= at.date() <= end]
    tiles = [
        ("Time read", formatting.duration(total)),
        ("Days with reading", str(days_read)),
        ("Per reading day", formatting.duration(total / days_read if days_read else 0)),
        ("Books opened", str(len(top))),
        ("Finished", str(len(finished))),
        ("Longest streak", f"{longest} days"),
    ]
    hours = charts.bars([(f"{h:02d}", s, f"{h:02d}:00–{h:02d}:59") for h, s in enumerate(period["hours"])],
                        height=150, label_every=3, aria="Reading time by hour of day", width=420)
    names = ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun")
    weekdays = charts.bars([(n, s, n) for n, s in zip(names, period["weekdays"])], height=150,
                           aria="Reading time by day of the week", width=420)
    return render(request, "stats.html", years=years, sel=sel, label=label, tiles=tiles, bars=bars,
                  bars_title=bars_title, calendar=cal, legend=charts.calendar_legend(), hours=hours,
                  weekdays=weekdays, top=top, finished=finished, counts=counts)


async def collections_page(request: Request):
    _, _, collections, _, _, _ = snapshot()
    items = sorted(collections.values(), key=lambda c: (c.id != "favorites", c.name.casefold()))
    return render(request, "collections.html", collections=items)


def read_devices() -> list[dict]:
    """What the ingester found in each device folder (devices.json)."""
    try:
        return json.loads((DATA_DIR / "devices.json").read_text())
    except (OSError, ValueError):
        return []


# In the order shown. "koreader" is KOReader itself (its short version, such
# as "2025.10-58": year, month, point release, commits since).
PLUGIN_NAMES = {"concordance": "Concordance", "athenaeum": "Athenæum", "zenos": "ZenOS",
                "koreader": "KOReader"}


def _device_versions(d: dict) -> dict[str, str]:
    """A device's versions (the ones given as text)."""
    return {k: v for k, v in (d.get("versions") or {}).items() if isinstance(v, str)}

_KOREADER_VERSION = re.compile(r"v?(\d{4})\.(\d{2})(?:\.(\d+))?(?:-(\d+))?")
_VERSION = re.compile(r"\d+(?:\.\d+)*")


def _version_key(v: str, plugin: str = "") -> tuple:
    """"0.10.2" sorts after "0.9.1". Anything after the numbers is a pre-release
    tag: "4.4.0-custom70" sorts after "4.4.0-custom1" (by the tag's first
    number) and before "4.4.0" itself.
    KOReader's "2025.10-58" sorts after "2025.10" and before "2025.10.1"."""
    if plugin == "koreader":
        m = _KOREADER_VERSION.match(v)
        return tuple(int(g or 0) for g in m.groups()) if m else ()
    # (numbers, 1 for a release or 0 for a pre-release, the tag's number):
    # "4.4.0-custom70" is ((4, 4, 0), 0, 70) and "4.4.0" is ((4, 4, 0), 1, 0).
    m = _VERSION.match(v)
    if not m:
        return ()
    numbers = tuple(int(p) for p in m.group().split("."))
    tag = v[m.end():]
    if not tag:
        return numbers, 1, 0
    n = re.search(r"\d+", tag)
    return numbers, 0, int(n.group()) if n else 0


def plugin_versions(devices: list[dict]) -> dict[str, list[dict]]:
    """Each device's plugin versions, Concordance first, marked when older than
    the newest any device reports."""
    newest: dict[str, tuple] = {}
    for d in devices:
        for plugin, v in _device_versions(d).items():
            newest[plugin] = max(newest.get(plugin, ()), _version_key(v, plugin))
    order = list(PLUGIN_NAMES)
    out = {}
    for d in devices:
        vs = _device_versions(d)
        out[d.get("id")] = [
            {"name": PLUGIN_NAMES.get(k, k), "version": v, "behind": _version_key(v, k) < newest[k]}
            for k, v in sorted(vs.items(), key=lambda kv: (order.index(kv[0]) if kv[0] in order else len(order), kv[0]))
        ]
    return out


async def versions_page(request: Request):
    books, *_ = snapshot()
    items = sorted((b for b in books.values() if len(b.editions) > 1), key=lambda b: b.title.casefold())
    names = {d.get("id"): d.get("name") for d in await asyncio.to_thread(read_devices)}
    return render(request, "versions.html", books=items, device_names=names,
                  same=sum(1 for b in items if b.texts <= 1 and not b.unread_texts),
                  differ=sum(1 for b in items if b.texts > 1))


def read_segments() -> tuple[list, dict]:
    """The importer's records: segments it couldn't read, and how many it has
    read of each device."""
    bad, seen = [], {}
    state = DATA_DIR / "state.sqlite3"
    if state.exists():
        conn = sqlite3.connect(f"file:{state}?mode=ro", uri=True, timeout=10)
        try:
            bad = conn.execute("SELECT device_id, name, reason FROM bad_segments ORDER BY device_id, name").fetchall()
            for dev, n in conn.execute("SELECT device_id, count(*) FROM seen_segments GROUP BY device_id"):
                seen[dev] = n
        except sqlite3.Error:
            pass
        finally:
            conn.close()
    return bad, seen


async def status_page(request: Request):
    devices = await asyncio.to_thread(read_devices)
    bad, seen = await asyncio.to_thread(read_segments)
    *_, counts = snapshot()
    names = {d.get("id"): d.get("name") for d in devices}
    return render(request, "status.html", devices=devices, bad=bad, seen=seen, counts=counts,
                  device_names=names, plugin_versions=plugin_versions(devices),
                  state=syncer.state, reading_dir=READING_DIR, loaded_at=library.loaded_at, interval=INTERVAL)


def sync_state() -> dict:
    st = syncer.state
    return {"running": st.running, "runs": st.runs, "error": st.last_error,
            "loaded": library.loaded_at.isoformat() if library.loaded_at else ""}


async def sync_state_page(request: Request):
    """The importer's state, for the top bar's script: it waits for an import
    to finish, then reloads the page if the data or the error changed."""
    return JSONResponse(sync_state(), headers={"Cache-Control": "no-store"})


async def sync_now(request: Request):
    """Check for new data (the top bar's button). Asked for by the page's
    script (Accept: application/json): the state, and `until`, the number
    of finished imports that includes the one asked for (one more, or two
    while one runs: that one may have looked before the new data came).
    Without the script, back to the page it was pressed on."""
    form = await read_form(request)
    state = sync_state()
    state["until"] = state["runs"] + (2 if state["running"] else 1)
    syncer.trigger()
    if "application/json" in request.headers.get("accept", ""):
        return JSONResponse(state, headers={"Cache-Control": "no-store"})
    back = str(form.get("next") or "")
    # Only a path on this site: never somewhere else.
    if not back.startswith("/") or back.startswith("//") or "\\" in back:
        back = "/status"
    return RedirectResponse(back, 303)


async def cover(request: Request):
    _, by_md5, _, _, _, _ = snapshot()
    book = by_md5.get(request.path_params["id"])
    href = book and cwa.cover_href(book.uuids)
    if not href:
        raise HTTPException(404, "No cover")
    got = await asyncio.to_thread(cwa.cover, href)
    if not got:
        raise HTTPException(404, "No cover")
    data, ctype = got
    return Response(data, media_type=ctype, headers={"Cache-Control": "private, max-age=86400"})


catalog_wake = asyncio.Event()


async def catalog_loop():
    """Reads the CWA catalog when it's due (daily) or asked for."""
    while True:
        if cwa.catalog_due():
            await asyncio.to_thread(cwa.refresh_catalog)
        try:
            await asyncio.wait_for(catalog_wake.wait(), timeout=600)
        except asyncio.TimeoutError:
            pass
        catalog_wake.clear()


async def settings_page(request: Request, error: str = "", typed: dict | None = None):
    """typed: what was in a form that wasn't saved, to show again."""
    books, *_ = snapshot()
    typed = typed or {k: settings.get(k) for k in ("cwa_url", "cwa_username")}
    return render(request, "settings.html", cwa=cwa, typed=typed, error=error,
                  notice=request.query_params.get("notice", ""),
                  has_password=bool(settings.get("cwa_password")),
                  matched=cwa.matched(books.values()) if cwa.read_at else 0, total=len(books))


async def read_form(request: Request) -> dict[str, str]:
    """A URL-encoded form's fields (the only kind these pages send). Refused
    without the token of a page of this app (see form_token)."""
    body = await request.body()
    if len(body) > 64 * 1024:
        raise HTTPException(413, "Form too large")
    form = {k: v[-1] for k, v in parse_qs(body.decode("utf-8", "replace"), keep_blank_values=True).items()}
    cookie = request.cookies.get(FORM_COOKIE)
    if not cookie or not hmac.compare_digest(form.get("form_token", "").encode(), form_token(cookie).encode()):
        raise HTTPException(403, "This form is out of date, or came from another site. Go back, reload the page and try again.")
    return form


async def settings_save(request: Request):
    form = await read_form(request)
    action = form.get("action", "save")
    if action == "refresh":
        cwa.read_at = None
        catalog_wake.set()
        return RedirectResponse("/settings?notice=Reading+the+catalog%E2%80%A6", 303)
    if action == "remove":
        settings.update(cwa_url="", cwa_username="", cwa_password="")
        await asyncio.to_thread(cwa.forget)
        return RedirectResponse("/settings?notice=Covers+turned+off.", 303)
    url = str(form.get("cwa_url", "")).strip()
    user = str(form.get("cwa_username", "")).strip()
    password = str(form.get("cwa_password", ""))
    if not url:
        settings.update(cwa_url="", cwa_username=user, cwa_password="")
        await asyncio.to_thread(cwa.forget)
        return RedirectResponse("/settings?notice=Covers+turned+off.", 303)
    # An empty password keeps the saved one, unless asked, or for another
    # server: that one mustn't be sent a login that isn't its own.
    unsent = False
    if not password and user and not form.get("clear_password"):
        password = settings.get("cwa_password")
        if password and not same_server(url, settings.get("cwa_url")):
            password, unsent = "", True
    # Tested before it's saved.
    try:
        message = await asyncio.to_thread(Client(url, user, password).test)
    except CWAError as e:
        error = f"{e} Nothing was saved."
        if unsent:
            error += " This is another server than before, so enter the password for it too."
        return await settings_page(request, error, {"cwa_url": url, "cwa_username": user})
    # Another account may see other books.
    changed_account = (url, user) != (settings.get("cwa_url"), settings.get("cwa_username"))
    settings.update(cwa_url=url, cwa_username=user, cwa_password=password)
    await asyncio.to_thread(cwa.forget if changed_account else cwa.read_again)
    catalog_wake.set()
    return RedirectResponse("/settings?notice=" + quote(message + " Reading the catalog for covers…"), 303)


def same_server(a: str, b: str) -> bool:
    try:
        return origin(a) == origin(b)
    except CWAError:
        return False


async def health(request: Request):
    return PlainTextResponse("ok")


# Basic auth ------------------------------------------------------------------------------

class SameOrigin:
    """Refuses form posts a browser says are from other sites. Not all say so:
    read_form checks each form's token too."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] == "http" and scope["method"] == "POST":
            site = dict(scope["headers"]).get(b"sec-fetch-site", b"").decode("latin-1")
            if site and site not in ("same-origin", "none"):
                return await PlainTextResponse("Cross-site request refused", 403)(scope, receive, send)
        return await self.app(scope, receive, send)


class BasicAuth:
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http" or not (USERNAME and PASSWORD) or scope["path"] == "/health":
            return await self.app(scope, receive, send)
        header = dict(scope["headers"]).get(b"authorization", b"")
        if header.startswith(b"Basic "):
            try:
                user, _, pw = base64.b64decode(header[6:]).partition(b":")
            except binascii.Error:
                user = pw = b""
            # As bytes: compare_digest refuses text outside ASCII.
            if secrets.compare_digest(user, os.fsencode(USERNAME)) and secrets.compare_digest(pw, os.fsencode(PASSWORD)):
                return await self.app(scope, receive, send)
        response = PlainTextResponse("Sign in required", 401,
                                     headers={"WWW-Authenticate": 'Basic realm="Concordance", charset="UTF-8"'})
        await response(scope, receive, send)


def auth_warning(username: str, password: str) -> str:
    if bool(username) == bool(password):
        return ""
    return (f"{'WEB_USERNAME' if username else 'WEB_PASSWORD'} is set, but not "
            f"{'WEB_PASSWORD' if username else 'WEB_USERNAME'}: anyone can open these pages. Set both to require a login.")


class SecurityHeaders:
    """On every response: no guessing of types, no showing it in another site's frame."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        async def send_with(message):
            if message["type"] == "http.response.start":
                message = {**message, "headers": [*message.get("headers", []), (b"x-content-type-options", b"nosniff"),
                                                  (b"x-frame-options", b"DENY")]}
            await send(message)
        await self.app(scope, receive, send_with if scope["type"] == "http" else send)


@asynccontextmanager
async def lifespan(app):
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    warning = auth_warning(USERNAME, PASSWORD)
    if warning:
        log.warning(warning)
    syncer.start()
    catalog = asyncio.create_task(catalog_loop())
    yield
    catalog.cancel()
    await syncer.stop()


app = Starlette(
    routes=[
        Route("/", home),
        Route("/books", books_page),
        Route("/authors", groups_page),
        Route("/series", groups_page),
        Route("/tags", groups_page),
        Route("/book/{id}", book_page),
        Route("/book/{id}/highlights.md", book_markdown),
        Route("/highlights", highlights_page),
        Route("/day/{day}", day_page),
        Route("/stats", stats_page),
        Route("/collections", collections_page),
        Route("/versions", versions_page),
        Route("/status", status_page),
        Route("/sync", sync_now, methods=["POST"]),
        Route("/sync/state", sync_state_page),
        Route("/settings", settings_page),
        Route("/settings", settings_save, methods=["POST"]),
        Route("/cover/{id}", cover),
        Route("/health", health),
        Mount("/static", StaticFiles(directory=str(HERE / "static")), name="static"),
    ],
    middleware=[Middleware(SecurityHeaders), Middleware(BasicAuth), Middleware(SameOrigin)],
    lifespan=lifespan,
)
