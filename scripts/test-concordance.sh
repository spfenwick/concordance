#!/bin/sh
# Tests for concordance.koplugin's statistics and annotations sync.
#
#   scripts/test-concordance.sh           unit tests + integration test
#   scripts/test-concordance.sh unit      unit tests only
#   scripts/test-concordance.sh bench     5-year benchmark (slow)
#
# Needs LuaJIT, libsqlite3, LuaFileSystem, and for the integration test and
# benchmark, rclone (as the WebDAV server). KOReader's sources are used for
# its statistics plugin and lua-ljsqlite3: set KOREADER_SRC to a folder with
# koreader/ and koreader-base/ checkouts, or the commits pinned in
# concordance-web/Dockerfile are fetched into .cache/. The keep-alive test
# also needs LuaSocket (a KOReader emulator build beside this repository, or
# lua-socket).
#
# A test that lacks what it needs is skipped; CONCORDANCE_NO_SKIP=1 makes
# that a failure.
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_dir"
lua_bin=${LUA:-$(command -v luajit || true)}
if [ -z "$lua_bin" ]; then
    echo "concordance tests need LuaJIT (or set LUA=)." >&2
    exit 1
fi

LUA=$lua_bin # for the tests that start another Lua
export LUA

# The commit the web image's Dockerfile pins, so that both are tested against
# the same KOReader, and a change there can't fail a release here.
pinned() {
    rev=$(sed -n "s/^ARG $1=\([0-9a-f]\{40\}\)\$/\1/p" concordance-web/Dockerfile)
    [ -n "$rev" ] || { echo "no $1 in concordance-web/Dockerfile" >&2; return 1; }
    echo "$rev"
}
checkout() { # repository, commit
    dir="$KOREADER_SRC/$1"
    if [ ! -d "$dir/.git" ]; then
        git init -q "$dir"
        git -C "$dir" remote add origin "https://github.com/koreader/$1"
    fi
    if [ "$(git -C "$dir" rev-parse -q --verify HEAD || true)" != "$2" ]; then
        git -C "$dir" fetch -q --depth 1 origin "$2"
        git -C "$dir" -c advice.detachedHead=false checkout -q --detach "$2"
    fi
}
if [ -z "${KOREADER_SRC:-}" ]; then
    KOREADER_SRC="$repo_dir/.cache/koreader-src"
    koreader_rev=$(pinned KOREADER_REV)
    base_rev=$(pinned KOREADER_BASE_REV)
    checkout koreader "$koreader_rev"
    checkout koreader-base "$base_rev"
fi
export KOREADER_SRC

# A folder made here is removed again, unless a test failed.
if [ -z "${CONCORDANCE_TMP:-}" ]; then
    CONCORDANCE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/concordance-test.XXXXXX")
    finish() {
        status=$?
        case $status in
            0|130|143) rm -rf "$CONCORDANCE_TMP" ;;
            *) echo "The tests' files are kept in $CONCORDANCE_TMP" >&2 ;;
        esac
        exit "$status"
    }
    trap finish EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
fi
export CONCORDANCE_TMP

"$lua_bin" tests/check_lua_syntax.lua \
    concordance.koplugin/*.lua concordance.koplugin/concordance/*.lua concordance.koplugin/concordance/*/*.lua \
    tools/*.lua tests/*.lua tests/concordance/*.lua concordance-web/ingest/*.lua concordance-web/tests/*.lua

what=${1:-all}
case "$what" in
    unit) "$lua_bin" tests/test_concordance.lua && "$lua_bin" tests/test_concordance_ann.lua && "$lua_bin" tests/test_concordance_book.lua && "$lua_bin" tests/test_concordance_coll.lua && "$lua_bin" tests/test_concordance_hist.lua && "$lua_bin" tests/test_concordance_id.lua && "$lua_bin" tests/test_concordance_versions.lua && "$lua_bin" tests/test_concordance_converge.lua && "$lua_bin" tests/test_concordance_dump.lua && "$lua_bin" tests/test_concordance_problems.lua ;;
    bench) "$lua_bin" tests/bench_concordance.lua ;;
    *)
        "$lua_bin" tests/test_concordance.lua
        "$lua_bin" tests/test_concordance_ann.lua
        "$lua_bin" tests/test_concordance_book.lua
        "$lua_bin" tests/test_concordance_coll.lua
        "$lua_bin" tests/test_concordance_hist.lua
        "$lua_bin" tests/test_concordance_id.lua
        "$lua_bin" tests/test_concordance_versions.lua
        "$lua_bin" tests/test_concordance_converge.lua
        "$lua_bin" tests/test_concordance_integration.lua
        "$lua_bin" tests/test_concordance_settings_dav.lua
        "$lua_bin" tests/test_concordance_keepalive.lua
        "$lua_bin" tests/test_concordance_plugin.lua
        "$lua_bin" tests/test_concordance_dump.lua
        "$lua_bin" tests/test_concordance_problems.lua
        "$lua_bin" tests/test_concordance_ingest.lua
        ;;
esac
