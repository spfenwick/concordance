#!/usr/bin/env python3
"""Checks that need no image: the web app's copy of the plugin's book data
rules matches the plugin's own (concordance/book/format.lua), and the
formatting helpers.

    python3 concordance-web/tests/test_library.py     (needs luajit)

The web app reads the plugin's state database and merges the versions of a
book itself (library.py), so it keeps its own list of the properties every
version shares. If the plugin's list changes, this fails until the web
app's does too.
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

repo = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(repo / "concordance-web"))

from app import library  # noqa: E402
from app.formatting import format_index  # noqa: E402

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
    "coll.abc123", "coll.favorites", "meta.title", "meta.series_index", "meta.unknown", "progress",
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
        ["luajit", "-e", f"package.path = {json.dumps(str(lib) + '/?.lua')} .. ';' .. package.path",
         "-e", props, "-e", LUA],
        capture_output=True, text=True, check=False)
    if out.returncode != 0:
        sys.exit(f"luajit failed: {out.stderr.strip()}")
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
