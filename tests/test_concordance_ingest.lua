-- The web app's ingester (concordance-web/ingest/ingest.lua) with full disks
-- and unreadable files: only a bad segment is recorded as bad. Then the
-- groups of files that are one book, and the web app's highlights (which
-- library.py merges itself) against the plugin's own store.
-- Run through scripts/test-concordance.sh, which sets KOREADER_SRC.

local S = dofile("tests/concordance/support.lua")
local check = S.check
if not pcall(require, "lfs") then
    dofile("tests/concordance/skip.lua")("concordance ingester test", "needs LuaFileSystem")
    return
end

local Codec = require("concordance/core/codec")
local Zstd = require("concordance/core/zstd")

local TMP = assert(os.getenv("CONCORDANCE_TMP"), "CONCORDANCE_TMP not set") .. "/ingest"
S.rmrf(TMP)
local READING, DATA = TMP .. "/Reading", TMP .. "/data"
local DEV = READING .. "/devices/dev2/"
S.mkdirp(DEV)
S.mkdirp(DATA)

local md5 = string.rep("a", 32)
local function segment(i)
    return assert(Zstd.compress(table.concat({
        Codec.headerLine("dev2", 1700000000), Codec.bookLine{ md5 = md5, title = "T", authors = "A", pages = 90, last_open = i },
        Codec.eventLine(md5, i, 5000 + i, 30, 90), Codec.trailerLine(1, 1) }, "\n") .. "\n"))
end
local function put(i, data) S.writeFile(DEV .. Codec.segmentName(i), data) end

-- Runs the ingester; what fails (a path's part and how: see
-- S.withBadDisk) is set up inside it. Returns its summary and exit status.
local function ingest(part, how)
    local prelude = ""
    if part then
        prelude = "arg = arg or {}; local S = dofile('tests/concordance/support.lua'); local run = S.withBadDisk; "
            .. "local real = io.open; run('" .. part .. "', '" .. how .. "', function() BAD_OPEN = io.open end); io.open = BAD_OPEN"
    end
    local out = S.sh("CONCORDANCE_LIB=concordance.koplugin KOREADER_BASE=" .. S.q(S.base) .. " KOREADER_STATS="
        .. S.q(S.koreader .. "/plugins/statistics.koplugin/main.lua") .. " " .. (os.getenv("LUA") or "luajit")
        .. " -e " .. S.q(prelude) .. " concordance-web/ingest/ingest.lua " .. S.q(READING) .. " " .. S.q(DATA)
        .. " 2>" .. S.q(TMP .. "/err.txt") .. "; echo $?")
    local line, status = out:match("^(.-)\n?(%d+)\n$")
    local summary = Codec.decode(line or "")
    if not summary then print(out, S.readFile(TMP .. "/err.txt")) end
    return summary or { imported = {}, errors = {}, bad = {} }, tonumber(status)
end
local function count(what)
    local c = S.SQ3.open(DATA .. "/" .. (what == "bad_segments" and "state" or "statistics") .. ".sqlite3")
    local n = tonumber(c:rowexec("SELECT count(*) FROM " .. what .. ";"))
    c:close()
    return n
end

put(1, segment(1))
put(2, segment(2))

for _, how in ipairs({ "write", "close" }) do
    local r, status = ingest("segment.tmp", how)
    check(status == 1 and not r.ok and tostring(r.errors[1]):find("No space left", 1, true),
        "no room to unpack (" .. how .. "): stopped with an error (" .. tostring(r.errors[1]) .. ")")
    check(#r.bad == 0 and count("bad_segments") == 0, "and nothing recorded as bad")
end

local r, status = ingest(Codec.segmentName(1), "read")
check(status == 1 and not r.ok and #r.errors == 1 and #r.bad == 0 and count("bad_segments") == 0,
    "a segment that can't be read: an error, not a bad segment")
check(r.imported.stats == 1 and count("page_stat_data") == 1, "and the others are imported")

r, status = ingest()
check(status == 0 and r.ok and count("page_stat_data") == 2, "it's imported once it can be read")

r, status = ingest(".write-test", "write")
check(status == 1 and tostring(r.errors[1]):find("No space left", 1, true), "a full data folder is said to be full")

-- A bad one, then written again with the same size.
local good = segment(3)
put(3, string.rep("x", #good))
os.execute("touch -d '2020-01-01' " .. S.q(DEV .. Codec.segmentName(3)))
r, status = ingest()
check(status == 0 and #r.bad == 1 and count("bad_segments") == 1, "a bad segment is recorded")
r = ingest()
check(#r.bad == 0 and count("bad_segments") == 1, "and not tried again")
put(3, good)
r = ingest()
check(r.imported.stats == 1 and count("page_stat_data") == 3, "until it's written again, though its size is the same")

-- Book identity: the groups are brought in line whatever happens after -----------------------

local IdFormat = require("concordance/id/format")
local other = string.rep("b", 32)
local function sql(db, ...)
    local c = S.SQ3.open(DATA .. "/" .. db .. ".sqlite3")
    for _, statement in ipairs({ ... }) do c:prepare(statement):step() end -- exec() would split a trigger
    c:close()
end
local function groups()
    local c = S.SQ3.open(DATA .. "/state.sqlite3")
    local a, b = tonumber(c:rowexec("SELECT count(*) FROM id_groups;")), tonumber(c:rowexec("SELECT count(*) FROM id_pos;"))
    c:close()
    return a .. "/" .. b
end

local lines = { IdFormat.headerLine("dev2", 1700000000, 1) }
for _, m in ipairs({ md5, other }) do
    lines[#lines + 1] = IdFormat.recordLine{ md5 = m, src = "file", uuids = { "1a2b3c4d-0000-4000-8000-000000000001" },
                                             sig = string.rep("c", 32), title = "T", authors = "A" }
end
lines[#lines + 1] = IdFormat.trailerLine(2)
S.writeFile(DEV .. IdFormat.segmentName(1), assert(Zstd.compress(table.concat(lines, "\n") .. "\n")))
put(4, segment(4))
sql("statistics", "CREATE TRIGGER broken BEFORE INSERT ON page_stat_data BEGIN SELECT RAISE(ABORT, 'broken'); END;")
r, status = ingest()
check(status == 1 and #r.errors == 1, "the readings can't be imported: stopped (" .. tostring(r.errors[1]) .. ")")
check(groups() == "2/2", "the files are joined all the same (" .. groups() .. ")")
sql("statistics", "DROP TRIGGER broken;")
ingest()
-- As an older version left it: the identity segment imported, the groups not.
sql("state", "DELETE FROM id_groups;", "DELETE FROM id_pos;")
r, status = ingest()
check(status == 0 and groups() == "2/2", "groups left out of date are put right by the next run (" .. groups() .. ")")
check(r.changed == true, "and the web app is told to load them")
r = ingest()
check(r.changed == false, "with nothing new, nothing changed")

-- Highlights: library.py lists what the plugin would put in each file ------------------------

local AnnStore = require("concordance/ann/store")
local AnnFormat = require("concordance/ann/format")
if S.sh("command -v python3") == "" then
    dofile("tests/concordance/skip.lua")("web app highlights", "needs Python 3")
else
    local seed = 7
    local function rand(n) seed = (seed * 1103515245 + 12345) % 2147483648; return math.floor(seed / 65536) % n end
    local store = AnnStore.new{ sq3 = S.SQ3, state_path = DATA .. "/state.sqlite3", md5 = function(x) return x end }
    local files = {}
    local c = S.SQ3.open(DATA .. "/state.sqlite3")
    c:exec("DELETE FROM ann_merged; DELETE FROM id_groups; DELETE FROM id_pos; BEGIN;")
    local ins = c:prepare("INSERT OR REPLACE INTO ann_merged (md5, kind, key, updated, device, deleted, hash, fields) VALUES (?, ?, ?, ?, ?, ?, ?, ?);")
    for book = 1, 60 do
        local kind = book % 3 == 0 and "paging" or "rolling"
        for file = 1, 3 do -- the first two share positions
            local m = string.format("%016x%016x", book, file)
            files[#files + 1] = { m, kind }
            c:exec(string.format("INSERT INTO id_groups VALUES ('%s', '%016x%016x');", m, book, 1))
            if file < 3 then c:exec(string.format("INSERT INTO id_pos VALUES ('%s', '%016x%016x');", m, book, 1)) end
            for _ = 1, 8 do
                local item = { datetime = "2024-01-01 10:00:0" .. rand(2), text = "t" .. rand(2), drawer = "lighten",
                               note = rand(3) == 0 and "n" or nil }
                if kind == "paging" then
                    item.page, item.pos0, item.pos1 = 1 + rand(2), { x = 1.00049 + rand(2), y = 2 }, { x = 3, y = 4.5 }
                else
                    item.page, item.pos0, item.pos1 = "/p[" .. rand(2) .. "]", "/p[" .. rand(2) .. "]", "/q"
                end
                local key = item.datetime
                if rand(3) > 0 then key = key .. "|" .. AnnFormat.positionKey(item, kind) end
                if key ~= item.datetime and rand(3) == 0 then key = key .. "#2" end
                local gone = rand(4) == 0
                ins:reset():bind(m, kind, key, 100 + rand(3), "dev" .. rand(2), gone and 1 or 0, "h" .. rand(1000),
                                 not gone and AnnFormat.fieldsJson(item) or nil):step()
            end
        end
    end
    ins:close()
    c:exec("COMMIT;")
    c:close()
    S.writeFile(TMP .. "/list.py", [[
import sys
from pathlib import Path
sys.path.insert(0, "concordance-web")
from app.library import Library
lib = Library(Path(sys.argv[1]))
lib.reload()
out = set()
for book in lib.books.values():
    for a in book.annotations + book.superseded:
        for md5 in a.files:
            out.add("\t".join([md5, a.key, str(a.fields.get("page")), a.text, a.note]))
print("\n".join(sorted(out)))
]])
    local web = {}
    local n_web, n_plugin, wrong = 0, 0, {}
    for line in S.sh("python3 " .. S.q(TMP .. "/list.py") .. " " .. S.q(DATA)):gmatch("[^\n]+") do
        web[line], n_web = true, n_web + 1
    end
    for _, f in ipairs(files) do
        for _, op in ipairs(store:plan(f[1], f[2], {})) do
            n_plugin = n_plugin + 1
            local line = table.concat({ f[1], op.key, tostring(op.item.page), op.item.text, op.item.note or "" }, "\t")
            if not web[line] then wrong[#wrong + 1] = line end
        end
    end
    check(n_plugin > 200 and n_web == n_plugin and #wrong == 0, string.format(
        "the web app lists the highlights the plugin does (%d, the plugin %d, %d differ: %s)", n_web, n_plugin, #wrong, tostring(wrong[1])))
end

S.finish("concordance ingester test")
