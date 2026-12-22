-- The web app's ingester (concordance-web/ingest/ingest.lua) with full disks
-- and unreadable files: only a bad segment is recorded as bad.
-- Run through scripts/test-concordance.sh, which sets KOREADER_SRC.

local S = dofile("tests/concordance/support.lua")
local check = S.check
if not pcall(require, "lfs") then
    print("concordance ingester test: skipped (needs LuaFileSystem)")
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

S.finish("concordance ingester test")
