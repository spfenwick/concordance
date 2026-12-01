#!/bin/sh
# Concordance's quick tests: syntax, the updater, settings sync, and the
# web app's copy of the plugin's book data rules.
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

cd "$repo_dir"
"$lua_bin" tests/check_lua_syntax.lua \
    concordance.koplugin/_meta.lua \
    concordance.koplugin/main.lua \
    concordance.koplugin/concordance/*.lua concordance.koplugin/concordance/*/*.lua
"$lua_bin" tests/test_updatecore.lua
"$lua_bin" tests/test_concordance_settings.lua
# The web app's copy of the plugin's book data rules (needs Python 3 and LuaJIT).
python3 concordance-web/tests/test_library.py
