#!/usr/bin/env python3
"""Checks that need no image: the web app's copy of the plugin's book data
rules matches the plugin's own (concordance/book/format.lua), and the
formatting helpers.

    python3 concordance-web/tests/test_library.py     (needs luajit, or set LUA=)

The web app reads the plugin's state database and merges the versions of a
book itself (library.py), so it keeps its own list of the properties every
version shares. If the plugin's list changes, this fails until the web
app's does too.
"""

from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path

repo = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(repo / "concordance-web"), str(repo / "concordance-web/tests")]

import sample_data  # noqa: E402
from app import library  # noqa: E402
from app.formatting import format_index  # noqa: E402

LUAJIT = os.environ.get("LUA") or "luajit"

failures = 0
checks = 0


def check(cond: bool, msg: str) -> None:
    global failures, checks
    checks += 1
    if not cond:
        failures += 1
        print("FAIL:", msg)


# Properties to ask both sides about: every kind there is, and some that
# aren't shared.
SAMPLE_PROPS = [
    "status", "rating", "note", "hist", "toc.rolling", "toc.paging", "flows.rolling", "pos",
    "coll.abc123", "coll.favorites", "meta.title", "meta.series_index", "meta.unknown", "progress", "pos.rolling",
]

LUA = """
local BookFormat = require("concordance/book/format")
local Codec = require("concordance/core/codec")
local group = {}
for prop in pairs(BookFormat.GROUP_PROPS) do group[#group + 1] = prop end
table.sort(group)
local shared = {}
for _, prop in ipairs(PROPS) do shared[prop] = BookFormat.isGroupProp(prop) and true or false end
io.write(Codec.encode{ meta_keys = BookFormat.META_KEYS, group_props = group,
                       collections = BookFormat.COLLECTIONS, shared = shared })
"""


def plugin_rules() -> dict:
    lib = repo / "concordance.koplugin"
    props = "PROPS = {" + ", ".join(json.dumps(p) for p in SAMPLE_PROPS) + "}"
    out = subprocess.run(
        [LUAJIT, "-e", f"package.path = {json.dumps(str(lib) + '/?.lua')} .. ';' .. package.path",
         "-e", props, "-e", LUA],
        capture_output=True, text=True, check=False)
    if out.returncode != 0:
        sys.exit(f"{LUAJIT} failed: {out.stderr.strip()}")
    return json.loads(out.stdout)


# The plugin's book data rules -----------------------------------------------------------

rules = plugin_rules()
check(list(library.META_KEYS) == rules["meta_keys"],
      f"META_KEYS matches BookFormat.META_KEYS: {list(library.META_KEYS)} vs {rules['meta_keys']}")
check(sorted(library.GROUP_PROPS) == rules["group_props"],
      f"GROUP_PROPS matches BookFormat.GROUP_PROPS: {sorted(library.GROUP_PROPS)} vs {rules['group_props']}")
check(library.COLLECTIONS_MD5 == rules["collections"], "COLLECTIONS_MD5 matches BookFormat.COLLECTIONS")
for prop in SAMPLE_PROPS:
    check(library.is_group_prop(prop) == rules["shared"][prop],
          f"is_group_prop({prop!r}) matches BookFormat.isGroupProp ({rules['shared'][prop]})")

# Book.progress: synced progress first, the statistics otherwise ---------------------------

R = library.Record


def book_with(*editions, status=None):
    props = {"status": R(1, "d", False, "h", status)} if status else {}
    return library.Book(id=editions[0].md5, editions=list(editions), props=props)


e1, e2 = library.Edition("a" * 32), library.Edition("b" * 32)
e1.progress, e2.progress = 0.9, 0.2
b = book_with(e1, e2, status="reading")
check(b.progress == 0.9 and not b.progress_synced, "no synced progress: the furthest page in the statistics")
e1.synced_progress = R(10, "dev1", False, "h1", 0.4)
e2.synced_progress = R(20, "dev2", False, "h2", 0.55)
check(b.progress == 0.55 and b.progress_synced, "synced progress: the newest from any file")
e1.synced_progress = R(30, "dev1", True, "", None)
check(b.progress is None and not b.progress_synced, "cleared (marked unread): no progress")
check(book_with(e1, e2, status="complete").progress == 1.0, "finished: 100%")

# Files joined by title ----------------------------------------------------------------------

A, B, C = "a" * 32, "b" * 32, "c" * 32
with tempfile.TemporaryDirectory() as tmp:
    lib = library.Library(Path(tmp))

    def load(**data) -> library.Library:
        sample_data.write(Path(tmp), **data)
        lib.reload()
        return lib

    pair = [(A, "Dune", "Frank Herbert"), (B, "Dune", "Frank Herbert")]
    load(books=pair, props=[(A, "status", 5, "reading"), (B, "status", 9, "complete"), (A, "rating", 5, 4)])
    b = lib.by_md5.get(A)
    check(b is not None and b is lib.by_md5.get(B), "two files without records, with the same title: one book, listed")
    check(b and b.status == "complete" and b.rating == 4, "with the newest book data of both")
    # With a recorded file, the other's book data and progress stay its own.
    load(books=pair, recorded=[A], props=[(A, "status", 5, "reading"), (B, "status", 9, "complete"),
                                          (A, "progress", 5, 0.25), (B, "progress", 9, 0.75)])
    b = lib.by_md5.get(A)
    check(b is lib.by_md5.get(B) and b.status == "reading", "joined to a recorded file: only that one's book data")
    check(b.progress == 0.25, f"and only its progress (got {b.progress})")
    load(books=pair, props=[(A, "rating", 5, 4), (A, "progress", 5, 0.25), (B, "progress", 9, 0.75)])
    check(lib.by_md5[A].progress == 0.75, "neither recorded: the newest progress of both")

# Highlights of files that share positions ----------------------------------------------------

    def hl(text, page="/p[1]", time="2024-01-01 10:00:00", **more):
        return {"datetime": time, "page": page, "pos0": page, "pos1": page + ".9", "text": text, "drawer": "lighten", **more}

    T = "2024-01-01 10:00:00"
    recorded = {"books": pair, "recorded": [A, B]}

    def texts(md5=A) -> list[str]:
        return sorted(a.text for a in lib.by_md5[md5].highlights)

    both = [(A, "rolling", T, 5, "d1", "h1", hl("old")), (B, "rolling", T, 9, "d2", "h2", hl("new"))]
    load(**recorded, highlights=both, same_text=[[A, B]])
    check(texts() == ["new"], f"one highlight in two files with the same text: listed once, as last edited (got {texts()})")
    b = lib.by_md5[A]
    check(b.highlights_in(A) == 1 and b.highlights_in(B) == 1, "and counted for both files")
    check(lib.counts["highlights"] == 1 and len(lib.annotations) == 1, "and once in the totals")
    load(**recorded, highlights=both)
    check(texts(A) == ["old"] and texts(B) == ["new"], "files without shared positions keep their own")
    load(**recorded, highlights=[both[0], (B, "rolling", T, 9, "d2", "", None)], same_text=[[A, B]])
    check(texts() == [] if A in lib.by_md5 else True, "deleted under the other file: gone")
    check(not lib.annotations, "from the list of all highlights too")
    load(**recorded, highlights=[(A, "rolling", T, 10, "d1", "h1", hl("back")), (B, "rolling", T, 9, "d2", "", None)],
         same_text=[[A, B]])
    check(texts() == ["back"], "but not when it was made again since")
    load(**recorded, highlights=[(A, "rolling", T, 9, "d1", "h1", hl("one")), (B, "rolling", T, 9, "d1", "h2", hl("two"))],
         same_text=[[A, B]])
    check(texts() == ["two"], "same time and device: the higher hash, as in the plugin")
    load(**recorded, highlights=[(A, "rolling", T, 5, "d1", "h1", hl("a")), (B, "paging", T, 9, "d1", "", None)],
         same_text=[[A, B]])
    check(texts() == ["a"], "another kind of list is separate")
    # Listed together, in reading order.
    load(**recorded, same_text=[[A, B]], highlights=[
        (A, "rolling", "1", 5, "d", "h1", hl("p1", "/p[1]", "1")), (B, "rolling", "2", 5, "d", "h2", hl("p2", "/p[2]", "2")),
        (A, "rolling", "3", 5, "d", "h3", hl("p3", "/p[3]", "3"))])
    b = lib.by_md5[A]
    check([a.text for a in b.annotations] == ["p1", "p2", "p3"] and len({a.md5 for a in b.annotations}) == 1,
          f"both files' highlights in one list, in reading order (got {[(a.md5[0], a.text) for a in b.annotations]})")
    # A replaced file's highlights stay when another file has the same text.
    one = [(A, "rolling", T, 5, "d1", "h1", hl("kept"))]
    read = {"books": pair, "recorded": [B], "readings": [(A, 1, 1000, 60), (B, 1, 900000, 60)], "highlights": one}
    load(**read, same_text=[[A, B]])
    check(texts() == ["kept"] and lib.by_md5[A].annotations[0].md5 == B, "a replaced file with the same text: still shown")
    # One item recorded under two keys, and exact copies.
    pos = f"{T}|/p[1]|/p[1].9"
    load(**recorded, highlights=[(A, "rolling", T, 5, "d1", "h1", hl("old")), (A, "rolling", pos, 9, "d2", "h2", hl("new"))])
    check(texts() == ["new"], f"one position under both forms of key: one highlight (got {texts()})")
    load(**recorded, highlights=[(A, "rolling", pos, 5, "d1", "h1", hl("x")), (A, "rolling", pos + "#2", 9, "d2", "h2", hl("x")),
                                 (A, "rolling", pos + "#3", 9, "d2", "h3", hl("x", note="n"))])
    check(len(lib.annotations) == 2, f"exact copies: one; with another note: two (got {len(lib.annotations)})")

# Withdrawn links, and pages in more than one row --------------------------------------

with tempfile.TemporaryDirectory() as folder:
    A, B = "a" * 32, "b" * 32
    lib = library.Library(Path(folder))
    U = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    pair = [(A, "Emma", "Jane Austen"), (B, "Emma", "Jane Austen")]
    both = [(A, 1, 1000, 60), (B, 1, 2000, 60)]
    sample_data.write(folder, books=pair, readings=both, recorded=[A], links=[(B, "link", U, 0)])
    lib.reload()
    check(lib.by_md5[A] is not lib.by_md5[B] and lib.by_md5[B].editions[0].sources == {"link"}, "a linked file is a book of its own")
    sample_data.write(folder, books=pair, readings=both, recorded=[A], links=[(B, "link", U, 0), (B, "unlink", U, 0)])
    lib.reload()
    book = lib.by_md5[B]
    e = next(e for e in book.editions if e.md5 == B)
    check(e.sources == set() and e.reported_by == set(), f"a withdrawn link isn't shown (got {e.sources}, {e.reported_by})")
    check(book is lib.by_md5[A], "and its file joins by title again")
    check(not e.superseded, "nor does it make the file one that was replaced")
    sample_data.write(folder, books=pair, readings=both, recorded=[A], links=[(B, "link", U, 0), (B, "unlink", U, 0), (B, "link", U, 1)])
    lib.reload()
    check(lib.by_md5[B].editions[0].sources == {"link"} and lib.by_md5[B] is not lib.by_md5[A], "one made again counts")

    # Two rows of one file (KOReader makes another when the title changes).
    sample_data.write(folder, books=[(A, "Emma", "Jane Austen"), (B, "Emma!", "Jane Austen")],
                      readings=[(A, 1, 1000, 60), (B, 1, 2000, 60)])
    conn = sqlite3.connect(Path(folder) / "statistics.sqlite3")
    conn.execute("UPDATE book SET md5 = ?", (A,))
    conn.commit()
    conn.close()
    day = next(iter(lib.daily_books(0, 10000).values()))
    check(day[A][1] == lib.period_stats(0, 10000)["by_md5"][A][1] == 2, f"a day's pages are counted as a period's are (got {day})")

# format_index ---------------------------------------------------------------------------

for given, want in [
    (3, "3"), (3.0, "3"), ("3", "3"), ("3.00", "3"), (" 3 ", "3"), (1.5, "1.5"), ("1.50", "1.5"),
    ("0.25", "0.25"), (0, "0"), ("2.10", "2.1"), (None, ""), ("", ""), ("IV", "IV"), (" Part 2 ", "Part 2"),
    ("inf", "inf"), ("nan", "nan"),
]:
    got = format_index(given)
    check(got == want, f"format_index({given!r}) == {want!r} (got {got!r})")

print(f"concordance-web library tests: {checks} checks, {failures} failures")
sys.exit(1 if failures else 0)
