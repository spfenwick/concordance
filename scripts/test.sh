#!/bin/sh
# Concordance's quick tests: syntax, the updater, settings sync, the Dropbox
# transport, and the web app's copy of the plugin's book data rules.
# The rest need KOReader's sources and rclone: scripts/test-concordance.sh
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
lua_bin=${LUA:-}
if [ -z "$lua_bin" ]; then
    lua_bin=$(command -v luajit || command -v lua || true)
fi
if [ -z "$lua_bin" ]; then
    echo "Lua 5.1 or LuaJIT is required (or set LUA=/path/to/interpreter)." >&2
    exit 1
fi

LUA=$lua_bin # for the tests that start another Lua
export LUA

cd "$repo_dir"
"$lua_bin" tests/check_lua_syntax.lua \
    concordance.koplugin/_meta.lua \
    concordance.koplugin/main.lua \
    concordance.koplugin/concordance/*.lua concordance.koplugin/concordance/*/*.lua \
    tools/*.lua tests/*.lua tests/concordance/*.lua concordance-web/ingest/*.lua concordance-web/tests/*.lua
"$lua_bin" tests/test_updatecore.lua
# The setup wizard's core is the same file in Athenæum and Concordance:
# compared when the other repository is checked out beside this one.
if [ -f "../athenaeum/athenaeum.koplugin/athenaeum/support/quickstartcore.lua" ]; then
    cmp -s "concordance.koplugin/concordance/quickstartcore.lua" "../athenaeum/athenaeum.koplugin/athenaeum/support/quickstartcore.lua" \
        || { echo "quickstartcore.lua differs from ../athenaeum/athenaeum.koplugin/athenaeum/support/quickstartcore.lua" >&2; exit 1; }
fi
"$lua_bin" tests/test_concordance_settings.lua
# The Dropbox transport and API, against an in-memory Dropbox.
"$lua_bin" tests/test_concordance_dropbox.lua
# The web app's copy of the plugin's book data rules (needs Python 3 and LuaJIT).
python3 concordance-web/tests/test_library.py
