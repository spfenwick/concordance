"""Formatting helpers, also used as Jinja filters."""

from __future__ import annotations

import math
from datetime import date, datetime


def format_index(v) -> str:
    """A series number as people write it: 3, 1.5 (not 3.0, 3.00 or 1.50).
    Anything that isn't a finite number comes back as text, trimmed."""
    if v is None:
        return ""
    try:
        n = float(v)
    except (TypeError, ValueError):
        return str(v).strip()
    if not math.isfinite(n):
        return str(v).strip()
    return str(int(n)) if n.is_integer() else f"{n:g}"


def duration(seconds: int | float | None, short: bool = False) -> str:
    s = int(seconds or 0)
    if s < 60:
        return f"{s} s" if s else "0 min"
    minutes = round(s / 60)
    h, m = divmod(minutes, 60)
    if short:
        return f"{h} h" if h and not m else (f"{h}h{m:02d}" if h else f"{m} min")
    if not h:
        return f"{m} min"
    return f"{h} h {m} min" if m else f"{h} h"


def moment(ts: int | float | datetime) -> datetime | None:
    """A time as a date, or None for one no date can say (after the year 9999)."""
    if isinstance(ts, datetime):
        return ts
    try:
        return datetime.fromtimestamp(ts)
    except (OSError, OverflowError, ValueError):
        return None


def when(ts: int | float | datetime | None) -> str:
    """A date, relative when recent."""
    if ts is None:
        return ""
    dt = moment(ts)
    if dt is None:
        return ""
    days = (date.today() - dt.date()).days
    if days == 0:
        return f"today {dt:%H:%M}"
    if days == 1:
        return "yesterday"
    if 0 < days < 7:
        return f"{days} days ago"
    if dt.year == date.today().year:
        return f"{dt:%-d %b}"
    return f"{dt:%-d %b %Y}"


def day(ts: int | float | datetime | None) -> str:
    if ts is None:
        return ""
    dt = moment(ts)
    return f"{dt:%-d %b %Y}" if dt else ""


def clock(ts: int | float | None) -> str:
    dt = None if ts is None else moment(ts)
    return f"{dt:%H:%M}" if dt else ""


def percent(v: float | None) -> str:
    return "" if v is None else f"{round(v * 100)}%"


def stars(n: int | None) -> str:
    return "" if not n else "★" * n + "☆" * (5 - n)


def day_iso(ts: int | float | None) -> str:
    dt = None if ts is None else moment(ts)
    return dt.date().isoformat() if dt else ""
