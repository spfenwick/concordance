"""Small databases for the tests, with the tables and columns library.py
reads (the ingester makes the real ones, with the plugin's stores)."""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

STATS = """
CREATE TABLE book (id INTEGER PRIMARY KEY, md5 TEXT, title TEXT, authors TEXT, pages INTEGER, last_open INTEGER);
CREATE TABLE page_stat_data (id_book INTEGER, page INTEGER, start_time INTEGER, duration INTEGER, total_pages INTEGER);
"""
STATE = """
CREATE TABLE ann_books (md5 TEXT, title TEXT, authors TEXT);
CREATE TABLE book_books (md5 TEXT, title TEXT, authors TEXT);
CREATE TABLE id_facts (md5 TEXT, src TEXT, uuids TEXT, sig TEXT, device TEXT, title TEXT, authors TEXT, n INTEGER);
CREATE TABLE id_uuids (uuid TEXT, md5 TEXT);
CREATE TABLE id_groups (md5 TEXT, grp TEXT);
CREATE TABLE id_pos (md5 TEXT, grp TEXT);
CREATE TABLE book_merged (md5 TEXT, prop TEXT, updated INTEGER, device TEXT, deleted INTEGER, hash TEXT, value TEXT);
CREATE TABLE ann_merged (md5 TEXT, kind TEXT, key TEXT, updated INTEGER, device TEXT, deleted INTEGER, hash TEXT, fields TEXT);
"""


def write(data_dir: Path, books=(), readings=(), props=(), recorded=(),
          highlights=(), same_text=(), links=()) -> None:
    """books: (md5, title, authors); readings: (md5, page, start, seconds);
    props: (md5, prop, updated, value); recorded: MD5s with an identity record;
    highlights: (md5, kind, key, updated, device, hash, fields or None if deleted);
    same_text: lists of MD5s that are one book and share positions; links:
    (md5, "link" or "unlink", uuid, number)."""
    data_dir = Path(data_dir)
    data_dir.mkdir(parents=True, exist_ok=True)
    for name in ("statistics.sqlite3", "state.sqlite3"):
        (data_dir / name).unlink(missing_ok=True)
    stats = sqlite3.connect(data_dir / "statistics.sqlite3")
    stats.executescript(STATS)
    ids = {}
    for i, (md5, title, authors) in enumerate(books, 1):
        ids[md5] = i
        stats.execute("INSERT INTO book VALUES (?, ?, ?, ?, 100, 1)", (i, md5, title, authors))
    for md5, page, start, secs in readings:
        stats.execute("INSERT INTO page_stat_data VALUES (?, ?, ?, ?, 100)", (ids[md5], page, start, secs))
    stats.commit()
    stats.close()
    state = sqlite3.connect(data_dir / "state.sqlite3")
    state.executescript(STATE)
    for md5 in recorded:
        state.execute("INSERT INTO id_facts VALUES (?, 'file', ?, NULL, 'dev', NULL, NULL, NULL)", (md5, f"id-{md5}"))
        state.execute("INSERT INTO id_uuids VALUES (?, ?)", (f"id-{md5}", md5))
    last = {}
    for md5, src, uuid, n in links:
        state.execute("INSERT INTO id_facts VALUES (?, ?, ?, NULL, 'linker', NULL, NULL, ?)", (md5, src, uuid, n))
        last.setdefault((md5, uuid), {"link": -1, "unlink": -1})[src] = n
    for (md5, uuid), n in last.items():
        if n["link"] > n["unlink"]:  # as the plugin keeps it: what counts
            state.execute("INSERT INTO id_uuids VALUES (?, ?)", (uuid, md5))
    for md5, prop, updated, value in props:
        state.execute("INSERT INTO book_merged VALUES (?, ?, ?, 'dev', 0, 'h', ?)", (md5, prop, updated, json.dumps(value)))
    for md5, kind, key, updated, device, hsh, fields in highlights:
        state.execute("INSERT INTO ann_merged VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                      (md5, kind, key, updated, device, int(fields is None), hsh, fields and json.dumps(fields)))
    for md5s in same_text:
        for md5 in md5s:
            for table in ("id_groups", "id_pos"):
                state.execute(f"INSERT INTO {table} VALUES (?, ?)", (md5, min(md5s)))
    state.commit()
    state.close()
