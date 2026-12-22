#!/bin/sh
# Copies concordance.koplugin/concordance/core/codec.lua into
# tools/concordance-dump.lua (between its BEGIN and END lines), so the tool
# runs on its own. The tests fail if the copy differs from core/codec.lua.
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_dir"
src=concordance.koplugin/concordance/core/codec.lua
tool=tools/concordance-dump.lua
begin='-- BEGIN concordance/core/codec.lua'
end='-- END concordance/core/codec.lua'
grep -qxF -- "$begin" "$tool" && grep -qxF -- "$end" "$tool" || { echo "$tool: BEGIN/END lines missing" >&2; exit 1; }
# awk takes a file it can't read for an empty one.
[ -r "$src" ] && [ -s "$src" ] || { echo "$src: missing, unreadable or empty" >&2; exit 1; }
tmp=$(mktemp "$tool.XXXXXX")
trap 'rm -f "$tmp"' EXIT
awk -v src="$src" -v b="$begin" -v e="$end" '
    $0 == b { print; while ((getline line < src) > 0) print line; skip = 1; next }
    $0 == e { skip = 0 }
    !skip { print }
' "$tool" > "$tmp"
chmod 755 "$tmp"
mv "$tmp" "$tool"
echo "updated $tool"
