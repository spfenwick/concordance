-- Exercises concordance.koplugin's settings sync: list patterns, JSON, the sync engine with
-- simulated devices and a folder standing in for the server, the Dropbox
-- and WebDAV clients against a fake HTTP layer, and the plugin's flow
-- against stubbed KOReader modules.
--
-- Needs LuaFileSystem and md5sum; skipped without them.

package.path = "concordance.koplugin/?.lua;" .. package.path

local function sh(cmd)
    local pipe = io.popen(cmd)
    local out = pipe:read("*a")
    pipe:close()
    return out
end

local have_lfs, lfs = pcall(require, "lfs")
if not have_lfs or sh("command -v md5sum") == "" then
    dofile("tests/concordance/skip.lua")("concordance settings", "needs LuaFileSystem and md5sum")
    return
end
package.loaded["libs/libkoreader-lfs"] = lfs

local failures, count = 0, 0
local function check(cond, msg)
    count = count + 1
    if not cond then
        failures = failures + 1
        print("FAIL: " .. msg)
    end
end

local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local function write(path, data)
    os.execute("mkdir -p " .. q(path:match("^(.*)/[^/]+$")))
    local f = assert(io.open(path, "w"))
    f:write(data)
    f:close()
end
local function read(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end
local function exists(path) return lfs.attributes(path) ~= nil end
local function touch(path, t) lfs.touch(path, t, t) end

local Engine = require("concordance/settings/engine")
local Remote = require("concordance/settings/remote")
local DropboxApi = require("concordance/sync/dropboxapi")
local Util = require("concordance/util")
require("tests/concordance/folder_remote")

-- Patterns ------------------------------------------------------------------

local function m(lines, path) return Engine.kind(Engine.compile(lines), path) end
check(m({ "/settings/gestures.lua" }, "settings/gestures.lua") == "sync", "exact path")
check(not m({ "/settings/gestures.lua" }, "settings/x/gestures.lua"), "only that path")
check(m({ "/settings/ZenOS/**" }, "settings/ZenOS/a/b.lua"), "** crosses folders")
check(not m({ "/settings/ZenOS/*" }, "settings/ZenOS/a/b.lua"), "* stays in a folder")
check(m({ "/settings/ZenOS/*" }, "settings/ZenOS/b.lua"), "* in a folder")
check(m({ "/patches/2-*.lua" }, "patches/2-fold-8-fix.lua") and not m({ "/patches/2-*.lua" }, "patches/1-x.lua"),
    "* in a name")
check(m({ "/{a,b}.lua" }, "b.lua") and not m({ "/{a,b}.lua" }, "c.lua"), "{a,b}")
check(m({ "/x?.lua" }, "x1.lua") and not m({ "/x?.lua" }, "x12.lua"), "?")
check(m({ "/a-b.lua" }, "a-b.lua") and not m({ "/a.lua" }, "aXlua"), "magic characters literal")
check(not m({ "# /a.lua", "", "  ; /b.lua" }, "a.lua"), "comments and blank lines")
check(m({ "  /a.lua  " }, "a.lua"), "spaces trimmed")
check(m({ "/[ab].lua" }, "a.lua") and not m({ "/[!ab].lua" }, "a.lua"), "character classes")
check(m({ "< /fonts/**", "/fonts/**" }, "fonts/x.ttf") == "pull" and m({ "</fonts/**" }, "fonts/a.ttf") == "pull",
    "< lines: only pulled, and they win")
do
    local rules = Engine.compile({ "gestures.lua", "//plugins/x.lua", "/settings/", "/../x", "/a//b", "/",
        "/{ok,../bad}.lua", "/settings/ok.lua" })
    check(#rules.bad == 7 and #rules.sync == 1, "bad lines refused: " .. #rules.bad)
    check(rules.bad[1]:find("doesn't start with /", 1, true) and rules.bad[2]:find("single /", 1, true)
        and rules.bad[3]:find("/**", 1, true), "and why: " .. table.concat(rules.bad, "; "))
end

-- Never synced, and how pulled files are put in place.
check(Engine.excluded("settings/concordance/device.lua") and Engine.excluded("settings/concordance/state.sqlite3-wal")
    and Engine.excluded("settings/concordance/settings-sync/state.tsv"), "Concordance's own files never synced")
check(not Engine.excluded("settings/concordance/settings.lua") and not Engine.excluded(Engine.LIST),
    "its shared settings and the list are")
check(Engine.excluded("settings.reader.lua") and not Engine.excluded("defaults.custom.lua")
    and not Engine.excluded("settings/reader.lua") and not Engine.excluded("settings.reader.lua.old"),
    "KOReader's main settings never synced")
check(Engine.excluded("cache/x.lua") and Engine.excluded("plugins/concordance.koplugin/main.lua")
    and Engine.excluded("plugins/knuthplass.koplugin/main.lua") and not Engine.excluded("plugins/assistant.koplugin/main.lua"),
    "the cache and plugins that update themselves never synced")
local function how(path) local staged, restart = Engine.behaviour(path) return staged, restart end
check(how("settings/gestures.lua") == true and how("defaults.custom.lua") == true, "settings and the rest: staged")
check(how("plugins/a.koplugin/main.lua") == false and select(2, how("plugins/a.koplugin/main.lua")) == true
    and select(2, how("data/dict/d.ifo")) == true, "plugins, dictionaries: written now, restart")
check(how("styletweaks/t.css") == false and select(2, how("styletweaks/t.css")) == false, "style tweaks: no restart")
check(how(Engine.LIST) == false and select(2, how(Engine.LIST)) == false, "the list: in place at once")

-- JSON ------------------------------------------------------------------------

-- JSON escapes written as U"00e9" (a backslash, u, and the hex digits).
local function U(hex) return "\\" .. "u" .. hex end
local fonts_path = "/Fonts/" .. string.char(0xC3, 0x89) .. " " .. string.char(0xC3, 0xBC) .. " "
    .. string.char(0xE5, 0xAD, 0x97) .. ".ttf"
local emoji = string.char(0xF0, 0x9F, 0x98, 0x80)
check(DropboxApi.encode({ path = fonts_path })
    == '{"path":"/Fonts/' .. U"00c9" .. " " .. U"00fc" .. " " .. U"5b57" .. '.ttf"}',
    "JSON escapes non-ASCII: " .. DropboxApi.encode({ path = fonts_path }))
check(DropboxApi.encode({ p = emoji }) == '{"p":"' .. U"d83d" .. U"de00" .. '"}', "JSON surrogate pairs")
local decoded = DropboxApi.decode([[{"a": [1, 2.5, true, null, "x"], "b": {}}]])
check(decoded and decoded.a[1] == 1 and decoded.a[2] == 2.5 and decoded.a[3] == true, "JSON decode")
local d2 = DropboxApi.decode('{"s": "x\\"' .. U"00e9" .. U"d83d" .. U"de00" .. '\\n"}')
check(d2 and d2.s == 'x"' .. string.char(0xC3, 0xA9) .. emoji .. "\n", "JSON decode escapes")
check(DropboxApi.decode("{bad") == nil, "JSON decode error")

-- Manifest --------------------------------------------------------------------

local man = { ["settings/gestures.lua"] = { h = "abc", s = 3, t = 100, by = "Kobo" } }
local back = Engine.parseManifest(Engine.formatManifest(man))
check(back["settings/gestures.lua"].h == "abc" and back["settings/gestures.lua"].t == 100
    and back["settings/gestures.lua"].by == "Kobo", "manifest round trip")
local old_man, old_why = Engine.parseManifest("#\tSettings sync manifest\t2\nsettings\tgestures.lua\tabc\t3\t1\tKobo\t\n")
check(old_man == nil and old_why:find("older version"), "an old file list refused: " .. tostring(old_why))

-- Paths from the server: only plain ones inside KOReader's folder.
for _, bad in ipairs({ "", "/etc/passwd", "settings/../../../etc/passwd", "settings/x/../concordance/device.lua",
                       "fonts/../patches/9-evil.lua", "..", "./a", "a//b", "a/", "a\tb", "a\nb" }) do
    check(not Engine.safePath(bad), "path refused: " .. bad)
end
check(Engine.safePath("settings/gestures.lua") and Engine.safePath("fonts/a..b/c.ttf")
    and Engine.safePath("settings/.hidden"), "plain paths accepted")
local evil = Engine.parseManifest(table.concat({
    "#\tConcordance manifest\t3",
    "settings/gestures.lua\tabc\t3\t100\tKobo\t",
    "settings/../../../etc/passwd\tabc\t3\t100\tKobo\t",
    "fonts/../patches/9-evil.lua\tabc\t3\t100\tKobo\t",
    "/abs.lua\tabc\t3\t100\tKobo\t",
}, "\n") .. "\n")
local evil_n = 0
for _ in pairs(evil) do evil_n = evil_n + 1 end
check(evil_n == 1 and evil["settings/gestures.lua"], "file list entries with .. or a leading / dropped")

-- The engine --------------------------------------------------------------------

-- A space and a quote, to check paths are handled.
local base = sh("mktemp -d"):gsub("%s+$", "") .. "/it's here"
os.execute("mkdir -p " .. q(base))
local server_dir = base .. "/server"
os.execute("mkdir -p " .. q(server_dir))

local function md5(path) return Engine.md5Files({ path })[path] end
local server = { type = "folder", address = server_dir, versioner = md5 }
local ROOT = "/KOReader/Files"
local remote_root = server_dir .. ROOT
local files_root = remote_root .. "/files"

local function device(name)
    local kodir = base .. "/" .. name .. "/koreader"
    os.execute("mkdir -p " .. q(kodir))
    return { name = name, kodir = kodir, paths = Engine.paths(kodir) }
end

local function sync(dev, opts)
    local remote = assert(Remote.new(server, ROOT))
    return Engine.sync({ paths = dev.paths, remote = remote, device = dev.name }, opts)
end

local A, B, C = device("A"), device("B"), device("C")

-- A's files and list.
write(A.paths.list, table.concat({
    "# A's list",
    "/settings/gestures.lua",
    "/settings/ZenOS/**",
    "/plugins/shared.koplugin/**",
    "/plugins/assistant.koplugin/configuration.lua",
    "/plugins/concordance.koplugin/**",
    "/patches/2-mine.lua",
    "< /fonts/**",
    "/data/dict/**",
    "/styletweaks/**",
}, "\n") .. "\n")
write(A.kodir .. "/settings/gestures.lua", "return { a = 1 }\n")
write(A.kodir .. "/settings/ZenOS/config.lua", "return {}\n")
write(A.kodir .. "/settings/unlisted.lua", "return {}\n")
write(A.kodir .. "/plugins/shared.koplugin/main.lua", "-- shared\n")
write(A.kodir .. "/plugins/big.koplugin/main.lua", "-- big\n")
write(A.kodir .. "/plugins/assistant.koplugin/configuration.lua", "return { key = 1 }\n")
write(A.kodir .. "/plugins/assistant.koplugin/main.lua", "-- assistant\n")
write(A.kodir .. "/plugins/concordance.koplugin/main.lua", "-- updates itself\n")
write(A.kodir .. "/patches/2-mine.lua", "-- mine\n")
write(A.kodir .. "/patches/2-a-only.lua", "-- unlisted\n")
write(A.kodir .. "/fonts/a.ttf", "font a\n")
write(A.kodir .. "/data/dict/d.ifo", "dict\n")
write(A.kodir .. "/styletweaks/t.css", "p {}\n")

-- First sync from A: everything listed goes up.
local r = sync(A)
check(not r.fatal and #r.errors == 0, "A's first sync\n" .. r.log)
check(read(files_root .. "/" .. Engine.LIST) == read(A.paths.list), "the list uploaded")
check(read(files_root .. "/settings/gestures.lua") == "return { a = 1 }\n", "settings uploaded")
check(exists(files_root .. "/settings/ZenOS/config.lua"), "listed folder uploaded")
check(not exists(files_root .. "/settings/unlisted.lua"), "unlisted setting not uploaded")
check(exists(files_root .. "/plugins/shared.koplugin/main.lua"), "listed plugin uploaded")
check(exists(files_root .. "/plugins/assistant.koplugin/configuration.lua"), "plugin file uploaded")
check(not exists(files_root .. "/plugins/assistant.koplugin/main.lua"), "rest of the plugin not")
check(not exists(files_root .. "/plugins/big.koplugin"), "unlisted plugin not uploaded")
check(not exists(files_root .. "/plugins/concordance.koplugin")
    and r.log:find("plugins/concordance.koplugin/: updates itself, never synced", 1, true),
    "a plugin that updates itself not uploaded, and the log says so")
check(exists(files_root .. "/patches/2-mine.lua") and not exists(files_root .. "/patches/2-a-only.lua"),
    "only listed patches uploaded")
check(not exists(files_root .. "/fonts"), "fonts not uploaded")
check(exists(files_root .. "/data/dict/d.ifo") and exists(files_root .. "/styletweaks/t.css"),
    "dict and style tweaks uploaded")
check(exists(remote_root .. "/manifest.tsv"), "manifest uploaded")
check(r.uploaded == 8, "8 uploads: " .. r.uploaded)
check(not exists(A.kodir .. "/koreader") and exists(A.paths.state .. "/state.tsv") and exists(A.paths.cache),
    "state in settings/concordance/settings-sync, hashes in cache/concordance")

-- Nothing to do the second time.
r = sync(A)
check(not r.fatal and r.uploaded == 0 and r.downloaded == 0, "A's second sync does nothing\n" .. r.log)

-- Fonts only ever come from the server: put some there.
write(files_root .. "/fonts/shared.ttf", "shared\n")
write(files_root .. "/fonts/sub/deep.otf", "deep\n")

-- B: a new device with its own settings, patch, plugin and font, no list.
write(B.kodir .. "/settings/gestures.lua", "return { b = 2 }\n")
write(B.kodir .. "/patches/2-b-only.lua", "-- B's\n")
write(B.kodir .. "/plugins/own.koplugin/main.lua", "-- B's own\n")
write(B.kodir .. "/fonts/b-only.ttf", "b\n")
touch(B.kodir .. "/settings/gestures.lua", os.time() - 3600) -- older than A's
r = sync(B)
check(not r.fatal and #r.errors == 0, "B's first sync\n" .. r.log)
check(read(B.paths.list) == read(A.paths.list), "the list downloaded first")
check(r.pending and r.restart, "settings wait for a restart")
check(read(B.kodir .. "/settings/gestures.lua") == "return { b = 2 }\n", "settings not in place yet")
check(#r.conflicts == 0 and #r.held == 1 and r.held[1].path == "settings/gestures.lua"
    and r.held[1].newer == "server" and r.held[1].by == "A",
    "both had gestures.lua: held for B to choose, A's is newer")
check(r.log:find("? settings/gestures.lua: changed here and on A (newer there)", 1, true), "the log says so\n" .. r.log)
check(exists(B.kodir .. "/plugins/assistant.koplugin/configuration.lua"), "plugin file downloaded")
check(exists(B.kodir .. "/plugins/own.koplugin/main.lua"), "unlisted plugin kept")
check(exists(B.kodir .. "/patches/2-mine.lua") and exists(B.kodir .. "/patches/2-b-only.lua"),
    "listed patch downloaded, own kept")
check(read(B.kodir .. "/fonts/shared.ttf") == "shared\n" and exists(B.kodir .. "/fonts/sub/deep.otf"),
    "fonts downloaded")
check(exists(B.kodir .. "/fonts/b-only.ttf"), "own font kept")
check(not exists(files_root .. "/fonts/b-only.ttf"), "own font not uploaded")
check(read(B.kodir .. "/styletweaks/t.css") == "p {}\n", "style tweaks downloaded")

-- A sync waits for the restart.
r = sync(B)
check(r.fatal and r.fatal:find("restart"), "sync refused while settings wait")

-- Settling the conflict touches only that file, so it runs while settings
-- wait. Without a choice it stays held.
check(#sync(B, { preview = true }).held == 1, "still held")
local manifest_before = read(remote_root .. "/manifest.tsv")
r = sync(B, { resolve = "newest", only = { "settings/gestures.lua" } })
check(not r.fatal and #r.held == 0 and #r.conflicts == 1 and r.conflicts[1].kept == "A"
    and r.downloaded == 1 and r.uploaded == 0, "settled: A's is newer\n" .. r.log)
check(read(B.kodir .. "/settings/gestures.lua") == "return { b = 2 }\n", "staged for the restart, like any setting")
check(read(remote_root .. "/manifest.tsv") == manifest_before, "nothing else sent")

-- The restart.
local ok, apply_log = Engine.applyPending(B.paths)
check(ok, "settings put in place\n" .. tostring(apply_log))
check(read(B.kodir .. "/settings/gestures.lua") == "return { a = 1 }\n", "A's gestures in place")
check(exists(B.kodir .. "/settings/ZenOS/config.lua"), "listed folder in place")
check(not Engine.isPending(B.paths), "nothing waiting")
check(Engine.applyPending(B.paths) == nil, "nothing to put in place twice")
-- A pending list that names files outside KOReader's folder, or ones never
-- synced, changes nothing.
do
    local outside = B.kodir .. "/../outside-" .. tostring(os.time()) .. ".txt"
    write(outside, "keep\n")
    write(B.kodir .. "/settings/concordance/device.lua", "return 1\n")
    Engine.writeFile(B.paths.pending, "delete\t../" .. outside:match("[^/]+$") .. "\n"
        .. "delete\tsettings/x/../concordance/device.lua\n"
        .. "delete\tsettings/concordance/device.lua\n")
    local ok_evil, evil_log = Engine.applyPending(B.paths)
    check(ok_evil and evil_log:find("not a path to change", 1, true), "bad pending entries refused")
    check(exists(outside), "file outside KOReader's folder kept")
    check(exists(B.kodir .. "/settings/concordance/device.lua"), "never-synced file kept")
    check(not Engine.isPending(B.paths), "refused entries not tried again")
    os.remove(outside)
    os.remove(B.kodir .. "/settings/concordance/device.lua")
end
local conflict_copy = sh("find " .. q(B.paths.conflicts) .. " -name gestures.lua"):gsub("%s+$", "")
check(conflict_copy ~= "" and read(conflict_copy) == "return { b = 2 }\n"
    and conflict_copy:find("/settings/gestures.lua$"), "B's own gestures kept in conflicts/: " .. conflict_copy)

r = sync(B)
check(not r.fatal and r.uploaded == 0 and r.downloaded == 0 and #r.conflicts == 0,
    "B's next sync does nothing\n" .. r.log)

-- A catches up on the fonts put on the server.
r = sync(A)
check(r.downloaded == 2 and exists(A.kodir .. "/fonts/sub/deep.otf"), "A gets the server's fonts\n" .. r.log)

-- An edit on B reaches A.
write(B.kodir .. "/styletweaks/t.css", "p { margin: 0 }\n")
check(sync(B).uploaded == 1, "B uploads its tweak")
r = sync(A)
check(r.downloaded == 1 and read(A.kodir .. "/styletweaks/t.css") == "p { margin: 0 }\n", "A gets it\n" .. r.log)
check(not r.restart, "style tweaks need no restart")

-- A changed patch.
write(A.kodir .. "/patches/2-mine.lua", "-- mine, changed\n")
r = sync(A)
check(r.uploaded == 1 and read(files_root .. "/patches/2-mine.lua") == "-- mine, changed\n", "sync sends it")
r = sync(B)
check(r.downloaded == 1 and r.restart and not r.pending and read(B.kodir .. "/patches/2-mine.lua") == "-- mine, changed\n",
    "B gets the patch at once and needs a restart")

-- A changed list reaches B and is used in the same sync.
write(A.paths.list, read(A.paths.list) .. "/patches/2-a-only.lua\n")
r = sync(A)
check(r.uploaded == 2 and exists(files_root .. "/patches/2-a-only.lua"), "A's longer list and its new patch\n" .. r.log)
r = sync(B)
check(r.downloaded == 2 and read(B.paths.list) == read(A.paths.list) and exists(B.kodir .. "/patches/2-a-only.lua"),
    "B gets the list, and what's newly listed\n" .. r.log)

-- C has never had assistant's configuration: it gets it, rather than
-- deleting it everywhere.
write(C.kodir .. "/plugins/assistant.koplugin/main.lua", "-- assistant\n")
r = sync(C)
check(not r.fatal and r.deleted_server == 0, "C deletes nothing on the server\n" .. r.log)
check(exists(C.kodir .. "/plugins/assistant.koplugin/configuration.lua"), "C gets the configuration")
check(exists(files_root .. "/plugins/assistant.koplugin/configuration.lua"), "still on the server")
Engine.applyPending(C.paths)

-- A deletion on A reaches B, staged for settings.
os.remove(A.kodir .. "/settings/ZenOS/config.lua")
os.remove(A.kodir .. "/plugins/assistant.koplugin/configuration.lua")
r = sync(A)
check(r.deleted_server == 2, "A's deletions go to the server\n" .. r.log)
check(not exists(files_root .. "/settings/ZenOS/config.lua"), "deleted on the server")
r = sync(B)
check(r.deleted_here == 2 and r.pending, "B deletes them\n" .. r.log)
check(not exists(B.kodir .. "/plugins/assistant.koplugin/configuration.lua"), "plugin file deleted at once")
check(exists(B.kodir .. "/settings/ZenOS/config.lua"), "setting deleted only at the restart")
Engine.applyPending(B.paths)
check(not exists(B.kodir .. "/settings/ZenOS/config.lua"), "setting deleted at the restart")

-- Changed on one side, deleted on the other: the change wins.
write(C.kodir .. "/settings/ZenOS/config.lua", "return { c = 3 }\n")
r = sync(C)
check(r.uploaded == 1 and read(files_root .. "/settings/ZenOS/config.lua") == "return { c = 3 }\n",
    "an edit beats a deletion\n" .. r.log)

-- Both changed: held until A chooses; the rest of the sync goes ahead.
write(A.kodir .. "/styletweaks/t.css", "A\n")
touch(A.kodir .. "/styletweaks/t.css", os.time() - 60)
write(A.kodir .. "/styletweaks/u.css", "U\n")
write(B.kodir .. "/styletweaks/t.css", "B\n")
do local rb = sync(B) check(rb.uploaded == 1, "B uploads first\n" .. rb.log) end
r = sync(A)
check(#r.conflicts == 0 and #r.held == 1 and r.held[1].path == "styletweaks/t.css" and r.held[1].newer == "server",
    "held, B's is newer\n" .. r.log)
check(read(A.kodir .. "/styletweaks/t.css") == "A\n" and read(files_root .. "/styletweaks/t.css") == "B\n",
    "both left as they are")
check(r.uploaded == 1 and exists(files_root .. "/styletweaks/u.css"), "the rest synced")
Engine.applyPending(A.paths) -- C's edit, pulled in the same sync
Engine.applyPending(B.paths) -- and by B, as it uploaded
do local r2 = sync(A) check(#r2.held == 1, "held again by the next sync\n" .. r2.log) end

-- Keep this device's, though older: sent to the server, B's saved here.
r = sync(A, { resolve = "here", only = { "styletweaks/t.css" } })
check(#r.conflicts == 1 and r.conflicts[1].kept == "this device" and r.uploaded == 1, "A's kept\n" .. r.log)
check(read(files_root .. "/styletweaks/t.css") == "A\n", "A's on the server")
check(r.conflicts[1].copy and read(r.conflicts[1].copy) == "B\n", "B's saved")
check(#sync(A).held == 0, "settled here")
r = sync(B)
check(r.downloaded == 2 and #r.held == 0 and read(B.kodir .. "/styletweaks/t.css") == "A\n",
    "settled everywhere (B gets A's, and u.css)\n" .. r.log)

-- Keep the server's, though older.
write(A.kodir .. "/styletweaks/t.css", "A2\n")
write(B.kodir .. "/styletweaks/t.css", "B2\n")
touch(B.kodir .. "/styletweaks/t.css", os.time() - 60)
do local rb = sync(B) check(rb.uploaded == 1, "B uploads first\n" .. rb.log) end
r = sync(A, { resolve = "server", only = { "styletweaks/t.css" } })
check(#r.conflicts == 1 and r.conflicts[1].kept == "B" and read(A.kodir .. "/styletweaks/t.css") == "B2\n",
    "the server's kept\n" .. r.log)
check(r.conflicts[1].copy and read(r.conflicts[1].copy) == "A2\n", "A's saved")

-- Keep the newest.
write(A.kodir .. "/styletweaks/t.css", "A3\n")
touch(A.kodir .. "/styletweaks/t.css", os.time() - 60)
write(B.kodir .. "/styletweaks/t.css", "B3\n")
do local rb = sync(B) check(rb.uploaded == 1, "B uploads first\n" .. rb.log) end
r = sync(A, { resolve = "newest", only = { "styletweaks/t.css" } })
check(#r.conflicts == 1 and r.conflicts[1].kept == "B", "B's is newer")
check(read(A.kodir .. "/styletweaks/t.css") == "B3\n", "A gets B's")
check(r.conflicts[1] and r.conflicts[1].copy and read(r.conflicts[1].copy) == "A3\n", "A's saved")

-- Fonts: changes on the server come down; deletions on the server and
-- fonts deleted here stay as they are.
write(files_root .. "/fonts/shared.ttf", "shared, updated\n")
os.remove(files_root .. "/fonts/sub/deep.otf")
os.remove(B.kodir .. "/fonts/b-only.ttf")
Engine.applyPending(B.paths)
r = sync(B)
check(read(B.kodir .. "/fonts/shared.ttf") == "shared, updated\n", "changed font downloaded")
check(exists(B.kodir .. "/fonts/sub/deep.otf"), "font deleted on the server kept")
check(not Engine.parseManifest(read(remote_root .. "/manifest.tsv"))["fonts/sub/deep.otf"],
    "and it leaves the manifest")
os.remove(B.kodir .. "/fonts/shared.ttf")
Engine.applyPending(B.paths)
r = sync(B)
check(not exists(B.kodir .. "/fonts/shared.ttf") and r.downloaded == 0, "font deleted here stays deleted\n" .. r.log)
Engine.applyPending(B.paths)

-- Preview changes nothing.
write(A.kodir .. "/styletweaks/new.css", "new\n")
Engine.applyPending(A.paths)
r = sync(A, { preview = true })
check(r.uploaded >= 1 and r.log:find("new.css", 1, true), "preview lists the change\n" .. r.log)
check(not exists(files_root .. "/styletweaks/new.css"), "preview uploads nothing")

-- No list anywhere: nothing synced.
local D = device("D")
write(D.kodir .. "/patches/2-d.lua", "-- D\n")
local d_server = { type = "folder", address = base .. "/other", versioner = md5 }
r = Engine.sync({ paths = D.paths, remote = Remote.new(d_server, ROOT), device = "D" })
check(not r.fatal and #r.skipped == 1 and r.uploaded == 0, "no list: nothing synced\n" .. r.log)
check(not exists(base .. "/other" .. ROOT .. "/files"), "no files uploaded")

-- Bad lines are reported and skipped; the rest is synced.
write(D.paths.list, "gestures.lua\n//patches/2-d.lua\n/patches/2-d.lua\n")
r = Engine.sync({ paths = D.paths, remote = Remote.new(d_server, ROOT), device = "D" })
check(#r.errors == 2 and r.uploaded == 2 and r.log:find("doesn't start with /", 1, true),
    "bad lines reported, the rest synced\n" .. r.log)

-- Another device saving the file list mid-sync: the sync runs again.
local remote = Remote.new(server, ROOT)
local put = remote.put
local interfered = false
remote.put = function(self, path, local_path, opts)
    if path == "manifest.tsv" and not interfered then
        interfered = true
        -- Someone else's sync finishes first.
        write(files_root .. "/styletweaks/other.css", "other\n")
        local text = read(remote_root .. "/manifest.tsv") .. "styletweaks/other.css\t"
            .. md5(files_root .. "/styletweaks/other.css") .. "\t6\t1\tX\t\n"
        write(remote_root .. "/manifest.tsv", text)
    end
    return put(self, path, local_path, opts)
end
r = Engine.sync({ paths = A.paths, remote = remote, device = "A" })
check(not r.fatal, "sync after a clash\n" .. r.log)
local manifest = Engine.parseManifest(read(remote_root .. "/manifest.tsv"))
check(manifest["styletweaks/other.css"] and manifest["styletweaks/new.css"],
    "both devices' changes in the file list")
check(read(A.kodir .. "/styletweaks/other.css") == "other\n", "the other device's file downloaded")

-- Files already on the server from before: not uploaded again when
-- they're the same, which Dropbox's content hashes tell.
local F = device("F")
local f_dir = base .. "/old-dropbox"
write(F.paths.list, "/patches/*.lua\n/data/dict/**\n")
write(F.kodir .. "/data/dict/big.dict", string.rep("dictionary ", 500000)) -- over 4 MB
write(F.kodir .. "/patches/2-same.lua", "-- same\n")
write(F.kodir .. "/patches/2-differs.lua", "-- here\n")
write(F.kodir .. "/patches/2-new.lua", "-- new\n")
write(f_dir .. ROOT .. "/files/data/dict/big.dict", string.rep("dictionary ", 500000))
write(f_dir .. ROOT .. "/files/patches/2-same.lua", "-- same\n")
write(f_dir .. ROOT .. "/files/patches/2-differs.lua", "-- ther\n") -- same size, different
local f_server = { type = "folder", address = f_dir, versioner = md5, dropbox_like = true }
r = Engine.sync({ paths = F.paths, remote = Remote.new(f_server, ROOT), device = "F" }, { preview = true })
check(r.already_there == 2 and r.log:find("= data/dict/big.dict (already on the server)", 1, true),
    "preview shows files already there\n" .. r.log)
r = Engine.sync({ paths = F.paths, remote = Remote.new(f_server, ROOT), device = "F" })
check(not r.fatal and r.already_there == 2 and r.uploaded == 3,
    "same files not uploaded; differing and new ones are (and the list)\n" .. r.log)
check(read(f_dir .. ROOT .. "/files/patches/2-differs.lua") == "-- here\n", "differing file uploaded")
manifest = Engine.parseManifest(read(f_dir .. ROOT .. "/manifest.tsv"))
check(manifest["data/dict/big.dict"] and manifest["patches/2-same.lua"], "files already there are in the file list")
r = Engine.sync({ paths = F.paths, remote = Remote.new(f_server, ROOT), device = "F" })
check(r.uploaded == 0 and r.downloaded == 0 and r.already_there == 0, "then nothing to do\n" .. r.log)

-- A new device that already has the same files downloads nothing.
local G = device("G")
Engine.applyPending(A.paths) -- A up to date first
os.execute("cp -R " .. q(A.kodir) .. "/. " .. q(G.kodir))
-- Keep the list; forget A's sync history.
os.execute("rm -rf " .. q(G.paths.state) .. " " .. q(G.kodir .. "/cache"))
os.execute("cp -R " .. q(B.kodir .. "/fonts") .. " " .. q(G.kodir)) -- B has the server's fonts
r = sync(G)
check(not r.fatal and r.downloaded == 0 and r.uploaded == 0 and #r.conflicts == 0,
    "first sync of a device with the same files: nothing transferred\n" .. r.log)
r = sync(G)
check(r.downloaded == 0 and r.uploaded == 0, "and nothing the next time")

-- Fonts in the manifest, and moving to another server.
do
    local dbx = { type = "folder", address = base .. "/fm-dropbox", versioner = md5, dropbox_like = true }
    local dav = { type = "folder", address = base .. "/fm-webdav", versioner = md5 } -- IDs: size and time
    local function fsync(dev, srv)
        local res = Engine.sync({ paths = dev.paths, remote = Remote.new(srv, ROOT), device = dev.name })
        Engine.applyPending(dev.paths)
        return res
    end
    local function fonts(dir) return base .. "/" .. dir .. ROOT .. "/files/fonts/" end
    local FA, FB, FC = device("FA"), device("FB"), device("FC")
    for _, dev in ipairs({ FA, FB, FC }) do write(dev.paths.list, "< /fonts/**\n") end
    write(fonts("fm-dropbox") .. "one.ttf", "one\n")
    write(fonts("fm-dropbox") .. "sub/two.otf", "two\n")
    write(FB.kodir .. "/fonts/one.ttf", "one\n") -- installed by hand before
    r = fsync(FA, dbx)
    check(r.downloaded == 2, "fonts downloaded\n" .. r.log)
    local fm = Engine.parseManifest(read(base .. "/fm-dropbox" .. ROOT .. "/manifest.tsv"))
    check(fm["fonts/one.ttf"] and fm["fonts/one.ttf"].h == md5(FA.kodir .. "/fonts/one.ttf") and fm["fonts/one.ttf"].fp
        and fm["fonts/sub/two.otf"], "fonts in the manifest with hash and server ID")
    r = fsync(FB, dbx)
    check(r.downloaded == 1 and read(FB.kodir .. "/fonts/sub/two.otf") == "two\n",
        "a font already here isn't downloaded\n" .. r.log)

    -- The files copied to a server with IDs of its own.
    os.execute("cp -R " .. q(base .. "/fm-dropbox") .. " " .. q(base .. "/fm-webdav"))
    for __, f in ipairs({ "one.ttf", "sub/two.otf" }) do touch(fonts("fm-webdav") .. f, os.time() - 3600) end
    r = fsync(FA, dav)
    check(not r.fatal and r.downloaded == 0 and r.uploaded == 0, "new server: no fonts downloaded\n" .. r.log)
    local moved_fp = Engine.parseManifest(read(base .. "/fm-webdav" .. ROOT .. "/manifest.tsv"))["fonts/one.ttf"]
    r = fsync(FB, dav)
    check(r.downloaded == 0 and r.uploaded == 0, "nor on the next device\n" .. r.log)
    check(moved_fp and moved_fp.fp ~= fm["fonts/one.ttf"].fp, "the manifest has the new server's IDs")

    -- A font replaced on the server, the same size: its ID changes.
    write(fonts("fm-webdav") .. "one.ttf", "ONE\n")
    touch(fonts("fm-webdav") .. "one.ttf", os.time() - 60)
    r = fsync(FA, dav)
    check(r.downloaded == 1 and read(FA.kodir .. "/fonts/one.ttf") == "ONE\n",
        "replaced font downloaded\n" .. r.log)
    r = fsync(FB, dav)
    check(r.downloaded == 1 and read(FB.kodir .. "/fonts/one.ttf") == "ONE\n", "on every device")
    r = fsync(FB, dav)
    check(r.downloaded == 0, "once")

    -- A new device with a different font of the same name and size.
    write(FC.kodir .. "/fonts/sub/two.otf", "TWO\n")
    r = fsync(FC, dav)
    check(read(FC.kodir .. "/fonts/sub/two.otf") == "two\n", "a different font the same size is replaced")

    -- A device that synced fonts before they were in the manifest.
    local FD = device("FD")
    write(FD.paths.list, "< /fonts/**\n")
    local plain = { type = "folder", address = base .. "/fm-plain", versioner = md5 }
    write(fonts("fm-plain") .. "old.ttf", "old\n")
    write(fonts("fm-plain") .. "gone.ttf", "gone\n")
    write(FD.kodir .. "/fonts/old.ttf", "old\n")
    local function id(f) -- the plain test server's ID: size and time
        local attr = lfs.attributes(fonts("fm-plain") .. f)
        return attr.size .. ":" .. attr.modification
    end
    write(FD.paths.state .. "/state.tsv", "pull\tfonts/old.ttf\t" .. id("old.ttf") .. "\n"
        .. "pull\tfonts/gone.ttf\t" .. id("gone.ttf") .. "\n")
    r = fsync(FD, plain)
    check(r.downloaded == 0 and not exists(FD.kodir .. "/fonts/gone.ttf"),
        "earlier state: nothing downloaded, a deleted font stays deleted\n" .. r.log)
    fm = Engine.parseManifest(read(base .. "/fm-plain" .. ROOT .. "/manifest.tsv"))
    check(fm["fonts/old.ttf"] and not fm["fonts/gone.ttf"], "and the font it has goes in the manifest")
end

-- Files anywhere in KOReader's folder: a plugin's configuration (written
-- at once, then a restart) and a file at the top (put in place at the next
-- start, like settings).
do
    local ko_server = { type = "folder", address = base .. "/ko", versioner = md5 }
    local ko_files = base .. "/ko" .. ROOT .. "/files"
    local function ksync(dev)
        return Engine.sync({ paths = dev.paths, remote = Remote.new(ko_server, ROOT), device = dev.name })
    end
    local CONF = "/plugins/assistant.koplugin/configuration.lua"
    local TOP = "/defaults.custom.lua"
    local H, I, J = device("H"), device("I"), device("J")
    write(H.paths.list, "/settings/gestures.lua\n" .. CONF .. "\n" .. TOP .. "\n")
    write(H.kodir .. "/settings/gestures.lua", "return {}\n")
    write(H.kodir .. CONF, "return { key = 1 }\n")
    write(H.kodir .. TOP, "return { top = 1 }\n")

    r = ksync(H)
    check(not r.fatal and #r.errors == 0 and r.uploaded == 4, "all uploaded with the list\n" .. r.log)
    check(read(ko_files .. CONF) == "return { key = 1 }\n" and read(ko_files .. TOP) == "return { top = 1 }\n",
        "kept on the server by their path in KOReader's folder")

    write(I.kodir .. "/plugins/assistant.koplugin/main.lua", "-- assistant\n")
    r = ksync(I)
    check(not r.fatal and r.downloaded == 4 and r.pending and r.restart, "pulled\n" .. r.log)
    check(read(I.kodir .. CONF) == "return { key = 1 }\n", "the plugin's configuration in place at once")
    check(not exists(I.kodir .. TOP), "the top file not before the restart")
    check(Engine.applyPending(I.paths), "put in place")
    check(read(I.kodir .. TOP) == "return { top = 1 }\n", "the top file in place at the restart")

    -- An edit on I reaches H.
    write(I.kodir .. CONF, "return { key = 2 }\n")
    r = ksync(I)
    check(r.uploaded == 1, "I uploads its edit\n" .. r.log)
    r = ksync(H)
    check(r.downloaded == 1 and r.restart and read(H.kodir .. CONF) == "return { key = 2 }\n", "H gets it\n" .. r.log)

    -- A device that already has the same files transfers nothing.
    write(J.paths.list, read(H.paths.list))
    write(J.kodir .. "/settings/gestures.lua", "return {}\n")
    write(J.kodir .. CONF, "return { key = 2 }\n")
    write(J.kodir .. TOP, "return { top = 1 }\n")
    r = ksync(J)
    check(not r.fatal and r.downloaded == 0 and r.uploaded == 0 and not r.pending,
        "same files already here: nothing transferred\n" .. r.log)

    -- A deletion on H reaches I.
    os.remove(H.kodir .. TOP)
    r = ksync(H)
    check(r.deleted_server == 1 and not exists(ko_files .. TOP), "deleted on the server\n" .. r.log)
    r = ksync(I)
    check(r.deleted_here == 1 and r.pending and exists(I.kodir .. TOP), "I deletes it at the restart\n" .. r.log)
    Engine.applyPending(I.paths)
    check(not exists(I.kodir .. TOP), "deleted at the restart")
end

-- Concordance's own device ID and database are never synced, even when the
-- list names them; its shared settings are.
do
    local own_server = { type = "folder", address = base .. "/own", versioner = md5 }
    local own_files = base .. "/own" .. ROOT .. "/files"
    local function osync(dev)
        return Engine.sync({ paths = dev.paths, remote = Remote.new(own_server, ROOT), device = dev.name })
    end
    local M, N = device("M"), device("N")
    for _, dev in ipairs({ M, N }) do
        write(dev.paths.list, "/settings/**\n/cache/**\n")
        write(dev.kodir .. "/settings/concordance/device.lua", 'return { device_id = "' .. dev.name .. '" }\n')
        write(dev.kodir .. "/settings/concordance/state.sqlite3", dev.name .. " db\n")
        write(dev.kodir .. "/settings/concordance/state.sqlite3-wal", dev.name .. " wal\n")
        write(dev.kodir .. "/cache/x.lua", dev.name .. "\n")
    end
    write(M.kodir .. "/settings/concordance/settings.lua", "return { root = \"/KOReader\" }\n")

    r = osync(M)
    check(not r.fatal and #r.errors == 0 and r.uploaded == 2, "only the list and the shared settings uploaded\n" .. r.log)
    check(exists(own_files .. "/settings/concordance/settings.lua"), "shared settings on the server")
    check(not exists(own_files .. "/settings/concordance/device.lua")
        and not exists(own_files .. "/settings/concordance/state.sqlite3")
        and not exists(own_files .. "/settings/concordance/state.sqlite3-wal")
        and not exists(own_files .. "/settings/concordance/settings-sync")
        and not exists(own_files .. "/cache"), "device ID, database, sync state and cache not uploaded")
    check(r.log:find("settings/concordance/device.lua: Concordance's own, never synced", 1, true), "the log says so\n" .. r.log)

    -- One on the server anyway (put there by hand): not pulled, and the
    -- device's own left alone.
    local man_path = base .. "/own" .. ROOT .. "/manifest.tsv"
    local own_man = Engine.parseManifest(read(man_path))
    write(own_files .. "/settings/concordance/device.lua", 'return { device_id = "X" }\n')
    own_man["settings/concordance/device.lua"] = { h = md5(own_files .. "/settings/concordance/device.lua"), s = 27, t = os.time(), by = "X" }
    write(man_path, Engine.formatManifest(own_man))
    r = osync(N)
    check(not r.fatal and #r.errors == 0 and r.downloaded == 1 and r.uploaded == 0, "N pulls only the shared settings\n" .. r.log)
    Engine.applyPending(N.paths)
    check(read(N.kodir .. "/settings/concordance/settings.lua") == "return { root = \"/KOReader\" }\n", "shared settings arrive")
    check(read(N.kodir .. "/settings/concordance/device.lua") == 'return { device_id = "N" }\n'
        and read(N.kodir .. "/settings/concordance/state.sqlite3") == "N db\n", "N's own ID and database left alone")
    r = osync(M)
    check(not r.fatal and r.downloaded == 0 and r.uploaded == 0 and r.deleted_server == 0 and r.deleted_here == 0
        and read(M.kodir .. "/settings/concordance/device.lua") == 'return { device_id = "M" }\n', "M unchanged\n" .. r.log)
end

-- Two devices syncing at the same time (tests/concordance/settings_race.lua):
-- the server refuses writes over another version.
do
    package.path = "tests/concordance/?.lua;" .. package.path
    local Race = require("settings_race")
    local race_dir = base .. "/race-server"
    local points = Race.run{
        check = check, base = base .. "/race-devices",
        remote = function(root)
            return Remote.new({ type = "folder", address = race_dir, versioner = md5 }, root)
        end,
        read = function(root, path) return read(race_dir .. root .. "/" .. path) end,
    }
    check(points > 30, "B syncs at every point of A's sync: " .. points)
end

-- What a try has put in place is still told of when the sync starts again,
-- or gives up: a plugin pulled, one deleted, a conflict settled.
for _, kind in ipairs({ "once", "always" }) do
    local dir = base .. "/again-" .. kind
    local function newRemote() return Remote.new({ type = "folder", address = dir, versioner = md5 }, ROOT) end
    local function rsync(dev, remote, opts)
        return Engine.sync({ paths = dev.paths, remote = remote or newRemote(), device = dev.name }, opts)
    end
    local X, Y = device("RX" .. kind), device("RY" .. kind)
    write(X.paths.list, "/plugins/**\n/styletweaks/**\n")
    write(X.kodir .. "/plugins/old.koplugin/main.lua", "old")
    write(X.kodir .. "/styletweaks/both.css", "0")
    rsync(X)
    rsync(Y)
    os.remove(X.kodir .. "/plugins/old.koplugin/main.lua")
    write(X.kodir .. "/plugins/new.koplugin/main.lua", "new")
    write(X.kodir .. "/styletweaks/both.css", "X's")
    rsync(X)
    write(Y.kodir .. "/styletweaks/both.css", "Y's edit")
    write(Y.kodir .. "/styletweaks/mine.css", "mine")
    -- X changes the file list just before Y checks it again.
    local remote, lists = newRemote(), 0
    local get = remote.get
    remote.get = function(self, path, ...)
        if path == "manifest.tsv" then
            lists = lists + 1
            if lists % 2 == 0 and (lists == 2 or kind == "always") then
                write(X.kodir .. "/styletweaks/x" .. lists .. ".css", "x")
                rsync(X)
            end
        end
        return get(self, path, ...)
    end
    r = rsync(Y, remote, { resolve = "server" })
    check((r.fatal ~= nil) == (kind == "always"), kind .. ": " .. tostring(r.fatal))
    check(r.restart, kind .. ": a restart is still asked for\n" .. r.log)
    -- The plugin, both.css and what X added before each new try.
    check(r.downloaded == (kind == "once" and 3 or 6) and r.deleted_here == 1,
        kind .. ": counted once each: " .. r.downloaded .. ", " .. r.deleted_here .. "\n" .. r.log)
    check(#r.conflicts == 1 and r.conflicts[1].path == "styletweaks/both.css", kind .. ": the conflict too: " .. #r.conflicts)
    check(r.log:find("new.koplugin", 1, true), kind .. ": and in the log")
end

-- A file deleted here (as another device deleted it), then put back on the
-- server before the sync ends: it's pulled again, not deleted there.
for _, how in ipairs({ "starts again", "ends with an error" }) do
    local dir = base .. "/restored " .. how
    local function newRemote() return Remote.new({ type = "folder", address = dir, versioner = md5 }, ROOT) end
    local function rsync(dev, remote)
        return Engine.sync({ paths = dev.paths, remote = remote or newRemote(), device = dev.name })
    end
    local X, Y = device("PX" .. how), device("PY" .. how)
    local FILE = "/plugins/p.koplugin/main.lua"
    write(X.paths.list, "/plugins/**\n/styletweaks/**\n")
    write(X.kodir .. FILE, "v1")
    rsync(X)
    rsync(Y)
    os.remove(X.kodir .. FILE)
    rsync(X)
    write(Y.kodir .. "/styletweaks/mine.css", "mine")
    local remote, lists = newRemote(), 0
    local get = remote.get
    remote.get = function(self, path, ...)
        if path == "manifest.tsv" then
            lists = lists + 1
            if lists == 2 then
                write(X.kodir .. FILE, "v1")
                rsync(X)
                if how == "ends with an error" then return nil, "offline" end
            end
        end
        return get(self, path, ...)
    end
    r = rsync(Y, remote)
    if how == "ends with an error" then
        check(r.fatal and not exists(Y.kodir .. FILE), "a sync that " .. how .. ": deleted here")
        r = rsync(Y)
    end
    check(not r.fatal and r.deleted_server == 0 and read(dir .. ROOT .. "/files" .. FILE) == "v1",
        "a sync that " .. how .. ": the file put back stays on the server\n" .. r.log)
    check(read(Y.kodir .. FILE) == "v1", "a sync that " .. how .. ": and is pulled again")
end

-- Pulled settings put in place while the disk is so full that pending.tsv
-- can't be written: the next start finishes, and settings can sync again.
do
    local Q = device("Full")
    local function staged(name, text) write(Q.paths.staging .. "/settings/" .. name, text) end
    staged("a.lua", "new a")
    staged("b.lua", "new b")
    write(Q.kodir .. "/settings/a.lua", "old a")
    write(Q.paths.pending, "copy\tsettings/a.lua\tsync\t\ncopy\tsettings/b.lua\tsync\t\n")
    local real = io.open
    io.open = function(path, mode)
        if mode and mode:sub(1, 1) == "w" and (path:find("b.lua", 1, true) or path:find("pending", 1, true)) then
            return nil, path .. ": No space left on device", 28
        end
        return real(path, mode)
    end
    local ran, done, log = pcall(Engine.applyPending, Q.paths)
    io.open = real
    check(ran and done == false and read(Q.kodir .. "/settings/a.lua") == "new a", "a full disk: one in place, one not")
    check(log and log:find("couldn't note what's in place", 1, true), "and the log says so: " .. tostring(log))
    write(Q.kodir .. "/settings/a.lua", "changed since")
    check(Engine.applyPending(Q.paths) == true and not Engine.isPending(Q.paths), "finished at the next start")
    check(read(Q.kodir .. "/settings/a.lua") == "changed since" and read(Q.kodir .. "/settings/b.lua") == "new b",
        "without touching the one already in place")
end

-- Discarding pulled settings: files new here, changed and deleted.
do
    local dir = base .. "/discard"
    local function dsync(dev, opts)
        return Engine.sync({ paths = dev.paths, device = dev.name,
            remote = Remote.new({ type = "folder", address = dir, versioner = md5 }, ROOT) }, opts)
    end
    local function server_has(name) return read(dir .. ROOT .. "/files/settings/s/" .. name) end
    local X, Y = device("DX"), device("DY")
    write(X.paths.list, "/settings/s/**\n")
    write(X.kodir .. "/settings/s/changed.lua", "1\n")
    write(X.kodir .. "/settings/s/deleted.lua", "1\n")
    dsync(X)
    dsync(Y)
    Engine.applyPending(Y.paths)
    write(X.kodir .. "/settings/s/changed.lua", "2, longer\n")
    write(X.kodir .. "/settings/s/new.lua", "new\n")
    os.remove(X.kodir .. "/settings/s/deleted.lua")
    dsync(X)
    local function pulledAll(what)
        local res = dsync(Y)
        check(res.pending and res.downloaded == 2 and res.deleted_here == 1 and res.uploaded == 0
            and res.deleted_server == 0 and #res.held == 0, what .. "\n" .. res.log)
        check(server_has("new.lua") == "new\n" and server_has("changed.lua") == "2, longer\n"
            and not server_has("deleted.lua"), what .. ": the server's files as they were")
    end
    pulledAll("pulled")
    check(Engine.discardPending(Y.paths) == true and not Engine.isPending(Y.paths) and not exists(Y.paths.staging),
        "discarded, with the staged files")
    check(read(Y.kodir .. "/settings/s/changed.lua") == "1\n" and exists(Y.kodir .. "/settings/s/deleted.lua")
        and not exists(Y.kodir .. "/settings/s/new.lua"), "the device's files as they were")
    pulledAll("pulled again after discarding")

    -- Waiting since before the update: no note of what the state was.
    local text = read(Y.paths.pending):gsub("(%a+\t[^\t\n]+)[^\n]*", "%1")
    write(Y.paths.pending, text)
    check(text:find("copy\tsettings/s/new.lua\n", 1, true), "as an older version wrote it")
    Engine.discardPending(Y.paths)
    r = dsync(Y)
    check(r.uploaded == 0 and r.deleted_server == 0 and r.downloaded == 1 and r.deleted_here == 1
        and #r.held == 1 and r.held[1].path == "settings/s/changed.lua",
        "from an older version: nothing sent or deleted on the server; asks about the changed one\n" .. r.log)
    -- Settling the conflict while they wait, then discarding: asked again.
    dsync(Y, { resolve = "server", only = { "settings/s/changed.lua" } })
    Engine.discardPending(Y.paths)
    r = dsync(Y)
    check(#r.held == 1 and r.uploaded == 0, "a settled conflict discarded is asked about again\n" .. r.log)
end

-- Links in KOReader's folder: not followed, and what's behind them neither
-- sent nor taken as deleted.
do
    local dir = base .. "/links"
    local function lsync(dev)
        return Engine.sync({ paths = dev.paths, device = dev.name,
            remote = Remote.new({ type = "folder", address = dir, versioner = md5 }, ROOT) })
    end
    local X, Y = device("LX"), device("LY")
    write(X.paths.list, "/styletweaks/**\n/patches/2-x.lua\n")
    write(X.kodir .. "/styletweaks/sub/a.css", "a\n")
    write(X.kodir .. "/patches/2-x.lua", "-- x\n")
    lsync(X)
    lsync(Y)
    -- Now both are links on X, and there's one out of KOReader's folder.
    write(base .. "/outside/secret.css", "secret\n")
    os.execute("mv " .. q(X.kodir .. "/styletweaks/sub") .. " " .. q(base .. "/moved-sub")
        .. " && ln -s " .. q(base .. "/moved-sub") .. " " .. q(X.kodir .. "/styletweaks/sub")
        .. " && ln -s " .. q(base .. "/outside") .. " " .. q(X.kodir .. "/styletweaks/out")
        .. " && ln -s . " .. q(X.kodir .. "/styletweaks/loop")
        .. " && mv " .. q(X.kodir .. "/patches") .. " " .. q(base .. "/moved-patches")
        .. " && ln -s " .. q(base .. "/moved-patches") .. " " .. q(X.kodir .. "/patches"))
    r = lsync(X)
    check(not r.fatal and #r.errors == 0 and r.uploaded == 0 and r.deleted_server == 0 and r.downloaded == 0,
        "links: nothing sent, nothing deleted\n" .. r.log)
    check(not exists(dir .. ROOT .. "/files/styletweaks/out") and not exists(dir .. ROOT .. "/files/styletweaks/loop"),
        "what links lead to isn't sent")
    check(r.log:find("styletweaks/out: a link, not synced", 1, true) and r.log:find("patches: a link, not synced", 1, true),
        "the log says so\n" .. r.log)
    -- Y's changes and deletions don't reach through the links.
    write(Y.kodir .. "/styletweaks/sub/a.css", "a, changed\n")
    os.remove(Y.kodir .. "/patches/2-x.lua")
    lsync(Y)
    r = lsync(X)
    check(r.downloaded == 0 and r.deleted_here == 0 and read(base .. "/moved-sub/a.css") == "a\n"
        and exists(base .. "/moved-patches/2-x.lua"), "nothing written or deleted through a link\n" .. r.log)
end

-- A file deleted on another device that can't be deleted here: tried again,
-- not sent back.
do
    local dir = base .. "/undeletable"
    local function usync(dev)
        return Engine.sync({ paths = dev.paths, device = dev.name,
            remote = Remote.new({ type = "folder", address = dir, versioner = md5 }, ROOT) })
    end
    local X, Y = device("UX"), device("UY")
    write(X.paths.list, "/styletweaks/**\n")
    write(X.kodir .. "/styletweaks/a.css", "a\n")
    usync(X)
    usync(Y)
    os.remove(X.kodir .. "/styletweaks/a.css")
    usync(X)
    local real_remove = os.remove
    os.remove = function(path) -- luacheck: ignore
        if path:find("UY/koreader/styletweaks/a.css", 1, true) then return nil, "Read-only file system" end
        return real_remove(path)
    end
    r = usync(Y)
    check(#r.errors == 1 and r.errors[1]:find("Read%-only") and r.deleted_here == 0, "the failed delete is reported\n" .. r.log)
    r = usync(Y)
    check(#r.errors == 1 and r.uploaded == 0, "and tried again, not sent back\n" .. r.log)
    os.remove = real_remove -- luacheck: ignore
    r = usync(Y)
    check(r.deleted_here == 1 and r.uploaded == 0 and not exists(Y.kodir .. "/styletweaks/a.css"), "then deleted\n" .. r.log)
end

-- Redirects and slow downloads --------------------------------------------------

do
    local H = { Authorization = "Basic x" }
    local function to(url, location) return Remote.redirect(url, location, H) end
    local u, h = to("https://a.example/x/y?q", "/z")
    check(u == "https://a.example/z" and h == H, "redirect on the same server keeps the login")
    u, h = to("https://a.example/x/y", "https://A.example:443/z")
    check(u and h == H, "the same server written otherwise")
    u, h = to("https://a.example/x/y", "z")
    check(u == "https://a.example/x/z" and h == H, "a relative one: " .. tostring(u))
    for _, other in ipairs({ "https://b.example/z", "//b.example/z", "https://a.example:8443/z", "https://a.example@b.example/z" }) do
        u, h = to("https://a.example/x/y", other)
        check(u and next(h) == nil, "no login for another server: " .. other)
    end
    u, h = to("http://a.example/x", "https://a.example/x")
    check(u and next(h) == nil, "nor for another scheme")
    check(not to("https://a.example/x", "http://a.example/x"), "never from HTTPS to HTTP")
    check(not to("https://a.example/x", "file:///etc/passwd") and not to("https://a.example/x", nil), "only HTTP(S)")

    -- The request itself, with a stand-in for LuaSocket.
    local asked, answers, clock = {}, {}, 1000
    local real_time = os.time
    local names = { "socket", "socket.http", "ltn12", "socketutil" }
    local was = {}
    for _, name in ipairs(names) do was[name] = package.loaded[name] end
    package.loaded["socket"] = { skip = function(_, _, ...) return ... end }
    package.loaded["ltn12"] = { source = { string = function(s) return function() local x = s s = nil return x end end } }
    package.loaded["socketutil"] = { FILE_BLOCK_TIMEOUT = 15, FILE_TOTAL_TIMEOUT = 60,
        set_timeout = function() end, reset_timeout = function() end }
    package.loaded["socket.http"] = { request = function(o)
        table.insert(asked, o)
        local a = table.remove(answers, 1)
        for _, chunk in ipairs(a.chunks or {}) do
            clock = clock + (a.seconds or 0)
            local fine, serr = o.sink(chunk)
            if not fine then return nil, serr end
        end
        o.sink(nil)
        return 1, a[1], a.headers or {}, "HTTP/1.1 " .. a[1]
    end }
    os.time = function(t) if t then return real_time(t) end return clock end -- luacheck: ignore
    local file = base .. "/redirected"
    answers = { { 302, headers = { location = "https://b.example/f" }, chunks = { "moved" } }, { 200, chunks = { "da", "ta" } } }
    local code = Remote.request{ url = "https://a.example/f", method = "GET", headers = H, sink_path = file }
    check(code == 200 and read(file) == "data" and #asked == 2 and asked[1].redirect == false
        and asked[1].headers.Authorization and asked[2].url == "https://b.example/f"
        and not asked[2].headers.Authorization, "a download redirected to another server: followed without the login")
    asked, answers = {}, { { 302, headers = { location = "https://a.example/g" } } }
    code = Remote.request{ url = "https://a.example/f", method = "PUT", headers = H, body = "x" }
    check(code == 302 and #asked == 1, "only downloads are redirected")
    asked, answers = {}, {}
    for _ = 1, 9 do table.insert(answers, { 302, headers = { location = "/f" } }) end
    code, err = Remote.request{ url = "https://a.example/f", method = "GET", headers = H }
    check(not code and err:find("redirects"), "a redirect loop ends")
    -- 20 s between chunks: a trickle stops, a big file goes on.
    local big = string.rep("x", 1024 * 1024)
    answers = { { 200, seconds = 20, chunks = { "a", "b", "c", "d", "e", "f" } } }
    code, err = Remote.request{ url = "https://a.example/f", method = "GET", sink_path = file }
    check(not code and err == "too slow", "a trickling download is given up: " .. tostring(err))
    answers = { { 200, seconds = 20, chunks = { big, big, big, big, big, big } } }
    code = Remote.request{ url = "https://a.example/f", method = "GET", sink_path = file }
    check(code == 200 and lfs.attributes(file, "size") == 6 * #big, "a big one may take longer")
    os.time = real_time -- luacheck: ignore
    for _, name in ipairs(names) do package.loaded[name] = was[name] end
end

-- Dropbox and WebDAV ------------------------------------------------------------

local real_request = Remote.request
local requests, responses = {}, {}
Remote.request = function(opts)
    table.insert(requests, opts)
    local resp = table.remove(responses, 1) or { 500 }
    if opts.sink_path and resp.file then write(opts.sink_path, resp.file) end
    return resp[1], resp.headers or {}, resp.body or ""
end
package.loaded["ffi/sha2"] = { bin_to_base64 = function(s) return "b64(" .. s .. ")" end }
local some_file = remote_root .. "/manifest.tsv"

local db = Remote.new({ type = "dropbox", password = "refresh", address = "key:secret" }, "/KOReader/Settings/")
responses = { { 200, body = [[{"access_token": "tok"}]] }, { 200, file = "data",
    headers = { ["dropbox-api-result"] = [[{"rev": "r1"}]] } } }
local tmp = base .. "/dl"
local got, rev = db:get("settings/Été.lua", tmp)
check(got and rev == "r1" and read(tmp) == "data", "Dropbox download")
check(requests[1].headers.Authorization == "Basic b64(key:secret)", "Dropbox token refresh")
check(requests[2].headers["Dropbox-API-Arg"]
    == '{"path":"/KOReader/Settings/settings/' .. U"00c9" .. "t" .. U"00e9" .. '.lua"}',
    "Dropbox path escaped: " .. tostring(requests[2].headers["Dropbox-API-Arg"]))
check(requests[2].headers.Authorization == "Bearer tok", "Dropbox token used")
responses = { { 409, file = [[{"error_summary": "path/not_found/.."}]] } }
local _, err = db:get("manifest.tsv", tmp)
check(err == "not_found" and not exists(tmp), "Dropbox missing file")
responses = { { 409, body = [[{"error_summary": "path/conflict/file/.."}]] } }
_, err = db:put("manifest.tsv", some_file, { version = "r1" })
check(err == "conflict", "Dropbox upload conflict")
check(requests[#requests].headers["Dropbox-API-Arg"]:find([["mode":{".tag":"update","update":"r1"}]], 1, true),
    "Dropbox conditional upload")
responses = {
    { 200, body = [[{"entries": [{".tag": "file", "path_display": "/koreader/settings/fonts/a.ttf", "size": 3, "content_hash": "h1"},
        {".tag": "folder", "path_display": "/KOReader/Settings/fonts/sub"}], "has_more": true, "cursor": "c"}]] },
    { 200, body = [[{"entries": [{".tag": "file", "path_display": "/KOReader/Settings/fonts/sub/b.ttf", "size": 4, "content_hash": "h2"}], "has_more": false}]] },
}
local listed = db:list("fonts")
check(listed and listed["a.ttf"] and listed["a.ttf"].fp == "h1" and listed["sub/b.ttf"].size == 4,
    "Dropbox listing, any case, two pages")
responses = { { 200, body = [[{"entries": [], "has_more": true, "cursor": "c"}]] },
    { 409, body = [[{"error_summary": "path/not_found/"}]] } }
local cut, cut_err = db:list("fonts")
check(cut == nil and cut_err:find("not_found", 1, true), "a folder that goes away while it's listed is an error, not an empty one")
responses = { { 409, body = [[{"error_summary": "path/not_found/"}]] } }
cut = db:list("fonts")
check(cut and next(cut) == nil, "one that isn't there is empty")
do -- a folder typed with other capitals than Dropbox has, outside ASCII
    local other = Remote.new({ type = "dropbox", password = "refresh", address = "key:secret" }, "/" .. "\195\137dition/Files")
    responses = { { 200, body = [[{"access_token": "tok", "expires_in": 14400}]] },
        { 200, body = [[{"entries": [{".tag": "file", "path_display": "/]] .. "\195\169" .. [[dition/files/fonts/a.ttf", "size": 3, "content_hash": "h1"}], "has_more": false}]] } }
    local got_e = other:list("fonts")
    check(got_e and got_e["a.ttf"] and got_e["a.ttf"].fp == "h1", "Dropbox listing, É typed where the folder has é")
end
responses = { { 409, body = [[{"error_summary": "path_lookup/not_found/"}]] } }
check(db:delete("x") == true, "Dropbox delete of a missing file")

requests = {}
local dav = Remote.new({ type = "webdav", address = "https://dav.example/remote.php/dav/", username = "u", password = "p" },
    "/KOReader/Settings")
responses = { { 412 } }
_, err = dav:put("manifest.tsv", some_file, { version = '"e1"' })
check(err == "conflict" and requests[1].headers["If-Match"] == '"e1"', "WebDAV conditional upload")
check(requests[1].url == "https://dav.example/remote.php/dav/KOReader/Settings/manifest.tsv",
    "WebDAV URL: " .. tostring(requests[1].url))
check(requests[1].headers.Authorization == "Basic b64(u:p)", "WebDAV login")
responses = { { 201 } }
dav:put("new", some_file, { create = true })
check(requests[2].headers["If-None-Match"] == "*", "WebDAV create only")
requests = {}
responses = { { 405 }, { 405 }, { 201 }, { 201 } }
check(dav:mkdirs("settings/My Dir"), "WebDAV folders")
check(requests[4] and requests[4].url == "https://dav.example/remote.php/dav/KOReader/Settings/settings/My%20Dir/",
    "WebDAV folder URL encoded: " .. tostring(requests[4] and requests[4].url))
local before = #requests
dav:mkdirs("settings/My Dir")
check(#requests == before, "WebDAV folders made once each")
requests = {}
responses = {
    { 207, body = [[<d:multistatus xmlns:d="DAV:">
<d:response><d:href>/remote.php/dav/KOReader/Settings/fonts/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>
<d:response><d:href>/remote.php/dav/KOReader/Settings/fonts/A%20b.ttf</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>5</d:getcontentlength><d:getetag>&quot;e5&quot;</d:getetag></d:prop></d:propstat></d:response>
<d:response><d:href>https://dav.example/remote.php/dav/KOReader/Settings/fonts/sub/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>
</d:multistatus>]] },
    { 207, body = [[<D:multistatus xmlns:D="DAV:">
<D:response><D:href>/remote.php/dav/KOReader/Settings/fonts/sub/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat></D:response>
<D:response><D:href>/remote.php/dav/KOReader/Settings/fonts/sub/c.otf</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>7</D:getcontentlength><D:getlastmodified>Mon</D:getlastmodified></D:prop></D:propstat></D:response>
<D:response><D:href>/remote.php/dav/KOReader/Settings/fonts/sub/b%20&amp;%20c.ttf</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>3</D:getcontentlength><D:getlastmodified>Tue</D:getlastmodified></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat><D:propstat><D:prop><D:getetag></D:getetag></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat></D:response>
</D:multistatus>]] },
}
listed = dav:list("fonts")
check(listed and listed["A b.ttf"] and listed["A b.ttf"].fp == '"e5"' and listed["A b.ttf"].size == 5,
    "WebDAV listing")
check(listed and listed["sub/c.otf"] and listed["sub/c.otf"].fp == "7:Mon", "WebDAV listing of subfolders")
check(requests[1] and requests[1].headers.Depth == "1", "WebDAV one level at a time")
check(requests[1] and requests[1].url == "https://dav.example/remote.php/dav/KOReader/Settings/fonts/"
    and requests[2] and requests[2].url:sub(-5) == "/sub/", "WebDAV folder URLs end with a slash")
check(listed and listed["sub/b & c.ttf"] and listed["sub/b & c.ttf"].fp == "3:Tue",
    "WebDAV names with XML entities; an empty ETag isn't an ID")
-- A server that indents its answer, gives empty properties and ones it doesn't have.
responses = { { 207, body = [[<?xml version="1.0"?>
<D:multistatus xmlns:D="DAV:">
  <D:response>
    <D:href>
      https://dav.example/remote.php/dav/KOReader/Settings/fonts/
    </D:href>
    <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
  </D:response>
  <D:response>
    <D:href>
      https://dav.example/remote.php/dav/KOReader/Settings/fonts/d.ttf
    </D:href>
    <D:propstat>
      <D:prop><D:resourcetype/><D:getetag/><D:getcontentlength> 9 </D:getcontentlength><D:getlastmodified>
        Wed
      </D:getlastmodified></D:prop>
      <D:status>HTTP/1.1 200 OK</D:status>
    </D:propstat>
  </D:response>
  <D:response><D:href>/remote.php/dav/KOReader/Settings/fonts/e.ttf</D:href>
    <D:propstat><D:prop><D:getetag>none</D:getetag></D:prop><D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>
    <D:propstat><D:prop><D:getcontentlength>4</D:getcontentlength><D:getlastmodified>Thu</D:getlastmodified></D:prop>
      <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
  </D:response>
</D:multistatus>]] } }
listed = dav:list("fonts")
check(listed and listed["d.ttf"] and listed["d.ttf"].size == 9 and listed["d.ttf"].fp == "9:Wed",
    "WebDAV listing, indented: " .. tostring(listed and listed["d.ttf"] and listed["d.ttf"].fp))
check(listed and listed["e.ttf"] and listed["e.ttf"].fp == "4:Thu", "a property the server doesn't have isn't used")
requests = {}
responses = { { 400, body = "<html><body><h1>Bad Request</h1><p>Invalid Depth header</p></body></html>" } }
listed, err = dav:list("fonts")
check(not listed and err:find("/KOReader/Settings/fonts", 1, true) and err:find("400") and err:find("Invalid Depth header"),
    "WebDAV listing error says where and what the server said: " .. tostring(err))
-- Deleting only the version looked at.
responses = { { 409, body = [[{"error_summary": "path_write/conflict/file/.."}]] } }
_, err = db:delete("x", { version = "r1" })
check(err == "conflict" and requests[#requests].body:find('"parent_rev":"r1"', 1, true), "Dropbox deletes only that version")
responses = { { 412 } }
_, err = dav:delete("x", { version = '"e1"' })
check(err == "conflict" and requests[#requests].headers["If-Match"] == '"e1"', "WebDAV deletes only that version")

-- Listings: entities in names, and folders.
responses = { { 207, body = [[<D:multistatus xmlns:D="DAV:">
<D:response><D:href>/remote.php/dav/KOReader/Settings/s/caf&#233;&#x5B57;&nope;&#zz;.lua</D:href><D:propstat><D:prop><D:resourcetype/><D:iscollection>0</D:iscollection><D:getcontentlength>5</D:getcontentlength><D:getetag>"e"</D:getetag></D:prop></D:propstat></D:response>
</D:multistatus>]] } }
listed, err = dav:list("s")
check(listed and listed["caf" .. string.char(0xC3, 0xA9, 0xE5, 0xAD, 0x97) .. "&nope;&#zz;.lua"],
    "names with numeric entities, and what isn't one left alone; <iscollection> isn't a folder: " .. tostring(err))

do -- A login in the address, used when there's no username.
    local inside = Remote.new({ type = "webdav", address = "https://me:p%40ss@dav.example.com/dav/" }, "/KOReader/Files")
    local plain = Remote.new({ type = "webdav", address = "https://dav.example.com/dav", username = "me", password = "p@ss" }, "/KOReader/Files")
    check(inside:url("f") == plain:url("f") and inside:authHeaders().Authorization == plain:authHeaders().Authorization
        and inside:authHeaders().Authorization, "a login in a WebDAV address: the same requests as in its own fields")
end

-- Whether the server checks versions; if it doesn't, a lock.
do
    local start = { token = "aa11", mine = { bb22 = true }, device = "Kobo", versioned = true }
    local function dates(age)
        return { date = "Wed, 01 Mar 2028 00:10:00 GMT",
            ["last-modified"] = age == 0 and "Wed, 01 Mar 2028 00:10:00 GMT" or "Tue, 29 Feb 2028 23:50:00 GMT" }
    end
    check(Util.httpDate(dates(0).date) - Util.httpDate(dates(1)["last-modified"]) == 1200, "dates over a leap day")
    requests, responses = {}, { { 412 } }
    check(dav:startSending(start) and not dav.lock and requests[1].headers["If-Match"], "a server that checks needs no lock")
    requests, responses = {}, { { 201 }, { 204 }, { 201 }, { 201 }, { 200, body = "aa11\nKobo\n", headers = dates(0) } }
    check(dav:startSending(start) and dav.lock, "one that doesn't: locked")
    check(requests[4].method == "MOVE" and requests[4].headers.Overwrite == "F"
        and requests[4].headers.Destination == "https://dav.example/remote.php/dav/KOReader/Settings/sending.lock",
        "with a MOVE that doesn't overwrite")
    responses = { { 200, body = "cc33\nKindle\n", headers = dates(0) } }
    check(not dav:keepSending(true), "noticed when another device has taken it")
    local function taken(owner, age)
        requests, dav.lock = {}, nil
        responses = { { 201 }, { 204 }, { 201 }, { 412 }, { 200, body = owner .. "\nKindle\n", headers = dates(age) }, { 204 },
            { 204 }, { 201 }, { 201 }, { 200, body = "aa11\nKobo\n", headers = dates(0) } }
        return dav:startSending(start)
    end
    local locked, busy, who = taken("cc33", 0)
    check(not locked and busy == "busy" and who == "Kindle" and #requests == 6, "another device's lock is left alone")
    check(taken("cc33", 1), "an old one is taken over")
    check(taken("bb22", 0), "and this device's own, from a sync that was stopped")
    dav.lock = nil
end
Remote.request = real_request

-- A folder without a manifest (moved, not copied there yet): what the
-- device remembers about the old one doesn't make its files look deleted.
do
    local G = device("MovedDev")
    write(G.paths.list, "/settings/gestures.lua\n")
    write(G.kodir .. "/settings/gestures.lua", "return { g = 1 }\n")
    write(G.paths.state .. "/state.tsv", "sync\tsettings/gestures.lua\t" .. md5(G.kodir .. "/settings/gestures.lua") .. "\n"
        .. "sync\t" .. Engine.LIST .. "\t" .. md5(G.paths.list) .. "\n")
    local r = Engine.sync({ paths = G.paths, remote = assert(Remote.new(server, "/Moved")), device = "G" })
    check(exists(G.kodir .. "/settings/gestures.lua") and exists(G.paths.list)
        and r.deleted_here == 0 and r.uploaded == 2 and exists(server_dir .. "/Moved/files/settings/gestures.lua"),
        "no manifest: nothing deleted here, files uploaded\n" .. r.log)
end

-- The plugin ----------------------------------------------------------------------

-- A device with Concordance's own files.
local P = device("P")
local own_state = P.kodir .. "/settings/concordance"
write(P.paths.list, "/settings/gestures.lua\n")
write(P.paths.state .. "/state.tsv", "sync\tsettings/gestures.lua\tg1\n")
write(own_state .. "/device.lua", 'return { device_id = "abcdef0123456789", status = { last_success = 7 } }\n')
write(own_state .. "/settings.lua", 'return { allow_wifi = true }\n')
write(P.kodir .. "/settings/gestures.lua", "return { p = 1 }\n")
touch(P.kodir .. "/settings/gestures.lua", os.time() - 7200) -- the server's is newer

local shown, notified, restarts, flushed, broadcast = {}, {}, {}, 0, {}
local toasts, closed = {}, {}
local saved = {}
_G.G_reader_settings = {
    readSetting = function(_, key) return saved[key] end,
    saveSetting = function(_, key, value) saved[key] = value end,
    flush = function() flushed = flushed + 1 end,
}
local function stub(name, value) package.loaded[name] = value end
stub("datastorage", {
    getDataDir = function() return P.kodir end,
    getSettingsDir = function() return P.kodir .. "/settings" end,
})
local cs_servers = {
    { name = "Mine", type = "folder", address = server_dir, versioner = md5 },
    { name = "Box", type = "dropbox", password = "x", address = "k:s" },
}
-- LuaSettings: Cloud storage's servers, and other files read with dofile
-- and written as a Lua table.
local function serialize(v)
    if type(v) == "table" then
        local out = {}
        for k, x in pairs(v) do table.insert(out, string.format("[%s] = %s", serialize(k), serialize(x))) end
        return "{ " .. table.concat(out, ", ") .. " }"
    end
    return type(v) == "string" and string.format("%q", v) or tostring(v)
end
stub("luasettings", { open = function(_, path)
    if path:find("cloudstorage%.lua$") then return { readSetting = function() return cs_servers end } end
    local ok, data = pcall(dofile, path)
    return {
        data = ok and type(data) == "table" and data or {},
        flush = function(self) write(path, "return " .. serialize(self.data) .. "\n") end,
    }
end })
stub("dispatcher", { registerAction = function() end })
stub("ui/event", { new = function(_, name) return { name = name } end })
-- Messages that stay until tapped (no timeout) are what the user is told.
stub("ui/widget/infomessage", {
    new = function(_, o)
        -- The toast while settings sync runs isn't a result.
        if o.text == "Syncing settings…" or o.text == "Checking what would change…" then table.insert(toasts, o)
        elseif not o.timeout then table.insert(notified, o.text) end
        return o
    end,
})
stub("ui/widget/confirmbox", { new = function(_, o) return o end })
stub("ui/widget/textviewer", { new = function(_, o) o.viewer = true return o end })
stub("ui/widget/buttondialog", { new = function(_, o) o.button_dialog = true return o end })
stub("ui/network/manager", { runWhenOnline = function(_, fn) fn() end, isConnected = function() return false end })
-- Notifications time out, so the plugin shouldn't use them.
stub("ui/widget/notification", { notify = function() error("a notification that times out") end })
stub("device", { model = "Test" })
stub("datetime", { secondsToDateTime = function(t) return tostring(t) end })
-- The sync's task, and the widget a tap on cancels it.
local trap_widgets = {}
stub("ui/trapper", {
    wrap = function(_, fn) fn() end,
    dismissableRunInSubprocess = function(_, task, widget)
        table.insert(trap_widgets, widget)
        return true, task()
    end,
})
stub("ui/uimanager", {
    show = function(_, w) table.insert(shown, w) end,
    close = function(_, w) closed[w] = true end,
    forceRePaint = function() end,
    nextTick = function(_, fn) fn() end,
    scheduleIn = function() end,
    broadcastEvent = function(_, ev) table.insert(broadcast, ev.name) end,
    askForRestart = function(_, text) table.insert(restarts, text) end,
})
local WidgetContainer = {}
function WidgetContainer:extend(o) return setmetatable(o or {}, { __index = self }) end
function WidgetContainer:new(o)
    o = setmetatable(o or {}, { __index = self })
    if o.init then o:init() end
    return o
end
stub("ui/widget/container/widgetcontainer", WidgetContainer)
stub("logger", { info = function() end, warn = function(...) if os.getenv("VERBOSE") then print(...) end end,
                 dbg = function() end })
stub("gettext", setmetatable({}, { __call = function(_, s) return s end }))
stub("ffi/util", {
    template = function(fmt, ...)
        local args = { ... }
        return (fmt:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
    end,
})

-- This stand-in KOReader has only what settings sync uses, so Concordance's
-- start-up check would rightly find the rest missing. Its messages are kept
-- out of this test's (tests/test_concordance_problems.lua covers them).
require("concordance/problems").enable = function() end

-- A copy of the plugin.
local plugin_copy = base .. "/plugins/concordance.koplugin"
os.execute("mkdir -p " .. q(plugin_copy) .. " && cp -r concordance.koplugin/. " .. q(plugin_copy))

local function loadPlugin()
    local Plugin = dofile(plugin_copy .. "/main.lua")
    return Plugin:new{ ui = { menu = { registerToMainMenu = function() end } } }
end

local plugin = loadPlugin()
local Settings = require("concordance/plugin")
Settings.TYPES.folder = "Folder"
check(Settings.deviceState().device_id == "abcdef0123456789" and Settings.deviceState().status.last_success == 7,
    "device ID and status read")
check(Settings.settings().allow_wifi == true, "settings read")
check(Settings.autoStats() and Settings.autoAnnotations(), "automatic syncs on by default")
check(#restarts == 0 and #notified == 0 and flushed == 0, "nothing to report at start")

local menu_items = {}
plugin:addToMainMenu(menu_items)
-- item("Status:") at the top; item("Settings sync", "Sync now") in a submenu.
local function item(...)
    local path = { ... }
    local list = menu_items.concordance.sub_item_table_func()
    for i, text in ipairs(path) do
        local found
        for _, it in ipairs(list) do
            local t = it.text or (it.text_func and it.text_func())
            if t and t:find(text, 1, true) then found = it break end
        end
        if not found or i == #path then return found end
        list = found.sub_item_table or found.sub_item_table_func()
    end
end
check(item("Settings sync", "Sync now") and item("Settings sync", "Preview changes") and item("Settings sync", "Log"),
    "settings sync's items under Settings sync")
check(item("What to sync", "Reading statistics").checked_func()
    and item("What to sync", "Highlights, notes and bookmarks").checked_func(), "what to sync shown on")
item("What to sync", "Reading statistics").callback()
check(Settings.settings().auto_stats == false and not Settings.autoStats() and Settings.autoAnnotations(),
    "statistics turned off alone")
item("What to sync", "Reading statistics").callback()
check(Settings.autoStats(), "and on again")
check(item("Server:", "Folder on server: /KOReader"), "folder shown under the server")
check(Settings.settingsRoot() == "/KOReader/Files", "settings in <folder>/Files")
check(Settings.remoteRoot() == "KOReader/Reading", "statistics in <folder>/Reading")
check(Settings.server() == nil and select(2, Settings.server()):find("no server chosen"), "no server until one is chosen")
Settings.settings().server = { name = "Mine", type = "folder" }
check(Settings.server().name == "Mine", "the server once chosen")
Settings.settings().server = { name = "Box", type = "dropbox" }
check(Settings.server().name == "Box", "chosen server")
check(Settings.statsServer() and Settings.statsServer().name == "Box", "statistics sync to Dropbox too")
Settings.settings().server = { name = "Mine", type = "folder" }
local none, why = Settings.statsServer()
check(none == nil and why:find("Dropbox or WebDAV"), "statistics need Dropbox or WebDAV: " .. tostring(why))
Settings.settings().server = { name = "Mine", type = "folder" }

-- Preview, then its Sync now button.
plugin:syncSettings(true)
local viewer = shown[#shown]
check(viewer and viewer.viewer and viewer.title:find("would make") and #broadcast == 0,
    "preview shows what would change")
check(#toasts == 1 and toasts[1].text == "Checking what would change…" and closed[toasts[1]],
    "a toast while checking, closed when done")
check(trap_widgets[1] == toasts[1], "tapping the toast cancels the check")
local row = viewer and viewer.buttons_table and viewer.buttons_table[1] or {}
check(#row == 2 and row[2].text == "Sync now", "preview offers Sync now")
if row[2] then row[2].callback() end
check(closed[viewer] and #toasts == 2 and toasts[2].text == "Syncing settings…" and closed[toasts[2]], "Sync now closes the preview")

check(broadcast[1] == "FlushSettings" and flushed == 1, "sync saves settings first")
-- gestures.lua changed here and on the server: which to keep?
local dialog = shown[#shown]
check(dialog and dialog.button_dialog and dialog.title:find("settings/gestures.lua", 1, true)
    and #restarts == 0, "asks which versions to keep, before anything else")
local choices = {}
for _, b in ipairs(dialog and dialog.buttons or {}) do table.insert(choices, b[1].text) end
check(table.concat(choices, "|") == "Keep the server's versions|Keep this device's versions|Keep the newest versions|Decide later",
    "the choices: " .. table.concat(choices, "|"))
-- Later: left as it is, and the report says so.
local before_later = #notified
dialog.buttons[4][1].callback()
check(closed[dialog] and #notified == before_later + 1 and notified[#notified]:find("left as they are", 1, true),
    "decided later: " .. tostring(notified[#notified]))
check(read(P.kodir .. "/settings/gestures.lua") == "return { p = 1 }\n" and not Engine.isPending(P.paths),
    "gestures left alone")
-- Again, and the newest (the server's) kept.
plugin:onConcordanceSettings()
dialog = shown[#shown]
check(dialog and dialog.button_dialog, "asked again by the next sync")
dialog.buttons[3][1].callback()
check(#restarts == 1, "sync asks to restart for pulled settings")
check(Engine.isPending(P.paths), "settings waiting")
check(read(P.kodir .. "/settings/gestures.lua") == "return { p = 1 }\n", "not in place before restart")

local broadcasts = #broadcast
plugin:onConcordanceSettings()
check(#restarts == 2 and #broadcast == broadcasts, "sync refused while settings wait")
check(item("Settings sync (restart to finish)", "Discard pulled settings"), "menu offers to discard, under Settings sync")

-- Discarding them says what happens next; then they're pulled again.
do
    item("Settings sync (restart to finish)", "Discard pulled settings").callback()
    check(not Engine.isPending(P.paths) and notified[#notified]:find("nothing changed on the server", 1, true),
        "discarded: " .. tostring(notified[#notified]))
    check(read(P.kodir .. "/settings/gestures.lua") == "return { p = 1 }\n", "this device's settings kept")
    plugin:onConcordanceSettings()
    dialog = shown[#shown]
    check(dialog and dialog.button_dialog, "the next sync asks again")
    dialog.buttons[1][1].callback()
    check(Engine.isPending(P.paths) and #restarts == 3, "pulled again")
end

-- One sync at a time, and the restart is offered however a sync ends.
do
    local Trapper = package.loaded["ui/trapper"]
    local real_run = Trapper.dismissableRunInSubprocess
    local runs, asked = 0, #restarts
    Trapper.dismissableRunInSubprocess = function()
        runs = runs + 1
        plugin:syncSettings(true) -- a gesture while it runs
        return true, { log = "" }
    end
    local said = #notified
    plugin:syncSettings(true)
    check(runs == 1 and notified[said + 1] == "Settings are syncing already.", "a second sync is refused while one runs")
    local function ends(what, ...)
        local n = select("#", ...)
        local results = { ... }
        Trapper.dismissableRunInSubprocess = function() return unpack(results, 1, n) end
        asked = #restarts
        plugin:syncSettings(false, { resolve = "newest", only = {}, previous = { restart = true, pending = true } })
        check(#restarts == asked + 1, "restart offered after " .. what)
    end
    ends("a cancelled sync", false)
    ends("one that stopped", true, nil)
    ends("one that failed", true, { fatal = "No connection", log = "" })
    ends("one with errors", true, { errors = { "x: y" }, log = "" })
    Trapper.dismissableRunInSubprocess = function() error("no process") end
    asked = #restarts
    plugin:syncSettings(false, { resolve = "newest", only = {} })
    check(notified[#notified]:find("no process", 1, true) and #restarts == asked + 1, "an error is told")
    -- The question about conflicts, closed by tapping beside it.
    Trapper.dismissableRunInSubprocess = function()
        return true, { held = { { path = "a", newer = "here" } }, restart = true, pending = true, log = "" }
    end
    asked = #restarts
    plugin:syncSettings(false, { only = {} })
    check(#restarts == asked and shown[#shown].tap_close_callback, "asks first")
    shown[#shown].tap_close_callback()
    check(#restarts == asked + 1 and restarts[#restarts]:find("left as they are", 1, true), "closed: like Decide later")
    Trapper.dismissableRunInSubprocess = real_run
end

-- The next start puts them in place.
local notified_before_start = #notified
plugin = loadPlugin()
check(read(P.kodir .. "/settings/gestures.lua") ~= "return { p = 1 }\n", "put in place at start")
check(#notified == notified_before_start, "put in place quietly: " .. tostring(notified[#notified]))

plugin:onConcordanceSettings()
check(notified[#notified] == "Settings already up to date." or (notified[#notified] or ""):find("^Uploaded"),
    "sync after the restart: " .. tostring(notified[#notified]))
local before = #notified
plugin:onConcordanceSettings()
check(#notified == before + 1 and notified[#notified] == "Settings already up to date.",
    "nothing to sync: says so: " .. tostring(notified[#notified]))

Settings.settings().server = { name = "Box", type = "dropbox" }
Remote.request = function() return 401, {}, "{}" end
plugin:onConcordanceSettings()
check(notified[#notified] and notified[#notified]:find("Dropbox login failed"),
    "login failure reported: " .. tostring(notified[#notified]))
Remote.request = real_request

cs_servers = {}
plugin:onConcordanceSettings()
check(notified[#notified]:find("Cloud storage"), "no server: points to Cloud storage")

-- The setup wizard's Concordance steps (concordance/quickstart.lua).
do
    local Quickstart = require("concordance/quickstart")
    local Plugin = require("concordance/plugin")
    local WebDav = require("concordance/sync/webdav")
    package.loaded["socket.http"] = package.loaded["socket.http"] or {}
    local real_new, real_connected = WebDav.new, package.loaded["ui/network/manager"].isConnected
    local answer = { entries = { { name = "Reading" } } }
    WebDav.new = function(o)
        answer.asked = o
        return { list = function() return answer.entries, answer.err, answer.code end }
    end
    package.loaded["ui/network/manager"].isConnected = function() return true end
    local function dialog() -- the wizard's screen now up
        for i = #shown, 1, -1 do if shown[i].button_dialog then return shown[i] end end
    end
    local function tap(label)
        local d = dialog()
        for _, row in ipairs(d.buttons) do
            for _, b in ipairs(row) do
                if b.text:find(label, 1, true) then b.callback() return true end
            end
        end
        error("no button " .. label .. " on: " .. tostring(d.title))
    end
    local saved_server, saved_dev = Plugin.settings().server, Plugin.deviceState().quickstart_done
    local saved_cs = cs_servers
    cs_servers = {}
    Plugin.settings().server = nil
    Plugin.deviceState().quickstart_done = nil
    check(Quickstart.needed(), "no server chosen: the wizard is needed")
    check(not Quickstart.athenaeumHosts(), "without Athenæum, Concordance runs it")

    -- No server: where to add one.
    local synced = 0
    Quickstart.afterSync = function() synced = synced + 1 end
    Quickstart.run()
    check(dialog().title:find("Set up Concordance", 1, true), "welcome screen")
    tap("Set up now")
    check(dialog().title:find("Add your Dropbox or WebDAV server in Cloud storage first", 1, true),
        "no server: where to add one")
    tap("Open Cloud storage")
    check(broadcast[#broadcast] == "ShowCloudStorageList", "opens Cloud storage")
    -- One added: offered with one tap.
    cs_servers = {
        { name = "Home", type = "webdav", address = "https://dav.example.com/dav/", username = "me", password = "pw" } }
    tap("Look again")
    check(dialog().title:find("Use Home?", 1, true) and not dialog().title:find("pw", 1, true),
        "one WebDAV server: offered, password not shown")
    tap("Use it")
    check(answer.asked and answer.asked.username == "me" and answer.asked.root == "KOReader", "the server checked, in the folder")
    check(dialog().title:find("Folder on the server", 1, true), "then the folder")
    tap("Use this folder")
    check(dialog().title:find("What to sync", 1, true), "then what to sync")
    tap("Highlights, notes and bookmarks") -- off
    local position_offered = false
    for _, row in ipairs(dialog().buttons) do
        for _, b in ipairs(row) do if b.text:find("Reading position", 1, true) then position_offered = true end end
    end
    check(not position_offered, "reading position isn't offered (KOReader's progress sync's)")
    tap("Next")
    check(dialog().title:find("Sync server: Home (other devices have synced there)", 1, true)
        and dialog().title:find("Sync: Reading statistics, Book status, collections and history", 1, true),
        "summary before Finish: " .. dialog().title)
    check(Plugin.settings().server == nil, "nothing saved before Finish")
    tap("Back")
    check(dialog().title:find("What to sync", 1, true), "Back goes to the previous step")
    tap("Next")
    tap("Finish")
    local kept = Plugin.settings().server
    check(kept and kept.type == "webdav" and kept.address == "https://dav.example.com/dav" and kept.username == "me"
        and kept.password == nil, "Finish: the server saved by address and username, no password")
    check(Plugin.settings().auto_annotations == false and Plugin.settings().sync_books == true
        and Plugin.settings().auto_stats == nil and not Plugin.syncHighlights() and Plugin.syncBooks(),
        "Finish: what to sync saved")
    check(Plugin.deviceState().quickstart_done == true and not Quickstart.needed(), "done: not asked again")
    check(synced == 1, "the first sync started")

    -- A failed check: what to do; Skip leaves the server unset and passes over its folder.
    Plugin.settings().server = nil
    answer.entries, answer.err, answer.code = nil, "HTTP 401", 401
    Quickstart.run({ from_menu = true })
    tap("Use it")
    check(dialog().title:find("refused the username or password", 1, true), "a refused login is said")
    tap("Back")
    check(dialog().title:find("Use Home?", 1, true), "Back from it: the server, not the step before")
    tap("Use it")
    cs_servers[1] = { name = "Home", type = "webdav", address = "https://dav.example.com/dav/", username = "me", password = "corrected" }
    tap("Try again")
    check(answer.asked.password == "corrected", "Try again: with what Cloud storage has now")
    local home = cs_servers[1]
    cs_servers = {}
    tap("Try again")
    check(dialog().title:find("Add your Dropbox or WebDAV server", 1, true), "Try again, the server gone: the servers there are")
    cs_servers = { home }
    tap("Look again")
    tap("Use it")
    tap("Use it anyway")
    tap("Back") -- the folder step, back to the server
    check(dialog().title:find("Use Home?", 1, true), "back to the server")
    tap("Skip")
    check(dialog().title:find("Ready", 1, true), "no server: its folder and what to sync passed over")
    tap("Finish")
    check(Plugin.settings().server == nil and synced == 1, "skipped: nothing saved, no sync")
    -- 404: the folder isn't there yet, fine.
    answer.entries, answer.err, answer.code = nil, "HTTP 404", 404
    Quickstart.run({ from_menu = true })
    tap("Use it")
    check(dialog().title:find("Folder on the server", 1, true), "no folder yet: fine, on to the folder")
    tap("Cancel")
    -- Offline: connect, or use it without checking.
    package.loaded["ui/network/manager"].isConnected = function() return false end
    Quickstart.run({ from_menu = true })
    tap("Use it")
    check(dialog().title:find("Not connected", 1, true), "offline: asked")
    tap("Back")
    check(dialog().title:find("Use Home?", 1, true), "Back from it: the server")
    tap("Use it")
    tap("Use it without checking")
    tap("Use this folder")
    tap("Next")
    check(dialog().title:find("(not checked)", 1, true), "summary says it wasn't checked")
    tap("Cancel")
    check(Plugin.settings().server == nil, "cancelled: nothing saved")

    -- A Dropbox server: offered and checked like WebDAV, its address (the
    -- app key and secret) never shown.
    package.loaded["ui/network/manager"].isConnected = function() return true end
    local Dropbox = require("concordance/sync/dropbox")
    local real_dropbox = Dropbox.new
    local dbx = { entries = {} }
    Dropbox.new = function(o)
        dbx.asked = o
        return { list = function() return dbx.entries, dbx.err, dbx.code end }
    end
    cs_servers = { { name = "Box", type = "dropbox", password = "refresh", address = "key:secret" } }
    Quickstart.run({ from_menu = true })
    check(dialog().title:find("Use Box?\nDropbox", 1, true) and not dialog().title:find("secret", 1, true),
        "one Dropbox server: offered, its key and secret not shown: " .. dialog().title)
    dbx.entries, dbx.err, dbx.code = nil, "Dropbox login failed (400)", nil
    tap("Use it")
    check(dbx.asked and dbx.asked.root == "KOReader" and dbx.asked.server.name == "Box", "the Dropbox server checked, in the folder")
    check(dialog().title:find("Dropbox refused the login", 1, true) and not dialog().title:find("secret", 1, true),
        "a refused Dropbox login is said")
    tap("Try again")
    dbx.entries, dbx.err, dbx.code = {}, nil, nil
    check(dialog().title:find("Dropbox refused the login", 1, true), "still refused")
    tap("Try again")
    check(dialog().title:find("Folder on the server", 1, true), "Dropbox answers: on to the folder")
    tap("Use this folder")
    tap("Next")
    tap("Finish")
    kept = Plugin.settings().server
    check(kept and kept.type == "dropbox" and kept.name == "Box" and kept.address == nil and kept.password == nil,
        "Finish: Dropbox saved by name, nothing secret")
    Dropbox.new = real_dropbox
    Plugin.settings().server = nil

    -- Don't ask again.
    Plugin.deviceState().quickstart_done = nil
    Quickstart.run()
    tap("Don't ask again")
    check(Plugin.deviceState().quickstart_done == true, "don't ask again: remembered on this device")

    WebDav.new, package.loaded["ui/network/manager"].isConnected = real_new, real_connected
    cs_servers = saved_cs
    Plugin.settings().server, Plugin.deviceState().quickstart_done = saved_server, saved_dev
    Plugin.saveSettings()
    Plugin.saveDeviceState()
end

-- A starter list for a device without one.
do
    local kodir = base .. "/starter"
    os.execute("mkdir -p " .. q(kodir .. "/settings/ZenOS") .. " " .. q(kodir .. "/settings/athenaeum"))
    local sp = Engine.paths(kodir)
    check(Engine.listEmpty(sp), "no sync.txt: empty")
    local f = assert(io.open(kodir .. "/settings/athenaeum/shared.lua", "w"))
    f:write("return {}\n") f:close()
    local text = Engine.starterList(sp)
    check(text:find("/settings/gestures.lua\n", 1, true) and text:find("/styletweaks/**\n", 1, true)
        and text:find("/settings/ZenOS/**\n", 1, true) and text:find("/settings/athenaeum/shared.lua\n", 1, true),
        "starter list: gestures, style tweaks, and ZenOS and Athenæum when they're there")
    check(Engine.compile((function() local t = {} for l in text:gmatch("[^\n]+") do t[#t + 1] = l end return t end)()).bad[1] == nil,
        "starter list compiles without bad lines")
    check(Engine.writeStarterList(sp) and not Engine.listEmpty(sp), "starter list written")
    local f2 = assert(io.open(sp.list, "w")) f2:write("# only a comment\n\n") f2:close()
    check(Engine.listEmpty(sp), "a list of only comments is empty")
    f2 = assert(io.open(sp.list, "w")) f2:write("; the other kind\n # and this\n") f2:close()
    check(Engine.listEmpty(sp), "a comment can start with ; too")
    os.execute("rm -rf " .. q(kodir .. "/settings/ZenOS") .. " " .. q(kodir .. "/settings/athenaeum"))
    check(not Engine.starterList(sp):find("ZenOS", 1, true) and not Engine.starterList(sp):find("athenaeum", 1, true),
        "without ZenOS and Athenæum: not listed")
end

os.execute("rm -rf " .. q(base:match("^(.*)/[^/]+$")))
print(string.format("concordance settings: %d checks, %d failures", count, failures))
if failures > 0 then os.exit(1) end
