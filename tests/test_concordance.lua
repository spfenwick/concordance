-- Unit tests for concordance.koplugin: the segment codec, the merge, book
-- identity, the export diff, segment validation, the network job against an
-- in-memory server, and the engine's one-at-a-time rule.
--
-- Statistics databases are created and written by KOReader's own
-- statistics.koplugin code (see tests/concordance/support.lua).
-- Run through scripts/test-concordance.sh, which sets KOREADER_SRC.

local S = dofile("tests/concordance/support.lua")
local check = S.check

local Codec = require("concordance/core/codec")
local Store = require("concordance/stats/store")
local NetJob = require("concordance/sync/netjob")
local Engine = require("concordance/sync/engine")
local WebDav = require("concordance/sync/webdav")

local TMP = assert(os.getenv("CONCORDANCE_TMP"), "CONCORDANCE_TMP not set")
S.rmrf(TMP)
S.mkdirp(TMP)

-- Codec ------------------------------------------------------------------------

do
    local samples = {
        "plain", "", "Ünïcødé — “quotes” 日本語 😀", 'quote " backslash \\ slash /',
        "tab\tnewline\ncr\rnul\0bell\7", "\127del",
    }
    for _, s in ipairs(samples) do
        local enc = Codec.encode(s)
        check(not enc:find("[%z\1-\31]"), "no raw control characters in " .. enc)
        check(Codec.decode(enc) == s, "string round trip: " .. enc)
    end
    check(Codec.decode('"\\ud83d\\ude00"') == "😀", "surrogate pair")
    check(Codec.decode('"\\u00e9"') == "é", "\\u escape")
    check(Codec.decode('"\\ud83d"') == nil, "lone surrogate rejected")
    check(Codec.encode({ b = 1, a = { 1, 2, 3 }, c = "x" }) == '{"a":[1,2,3],"b":1,"c":"x"}', "sorted keys, arrays")
    check(Codec.encode(1700000000) == "1700000000", "integers stay integers")
    check(Codec.encode(1.5) == "1.5", "floats")
    for _, bad in ipairs({ "{", "[1,]", "{\"a\":1,}", "01", "1.", "-", "-01", "1e", "1e+", "1.e5", "1-2", "1.2.3",
                           "1e5e5", "1e999", "-1e999", "[1-2]", "\"\\x\"", "nul", "{\"a\":1}x",
                           "{\"a\":1,\"a\":2}", "\"a\nb\"" }) do
        check(Codec.decode(bad) == nil, "rejects " .. bad)
    end
    local t = Codec.decode('{"x":[true,false,null],"y":-1.5e3,"z":{}}')
    check(t and t.x[1] == true and t.x[2] == false and t.y == -1500, "decodes literals and numbers")

    local line = Codec.eventLine("0123456789abcdef0123456789abcdef", 12, 1700000000, 45, 300)
    local fast = Codec.parseLine(line)
    local slow = Codec.decode(line)
    check(fast and fast.md5 == slow.md5 and fast.page == 12 and fast.start == 1700000000
        and fast.dur == 45 and fast.tp == 300, "event fast path matches the general parser")
    check(Codec.parseLine('{"t":"e","md5":"x","page":-1,"start":1,"dur":1,"tp":1}') == nil, "negative page rejected")
    check(Codec.parseLine('{"t":"e","md5":"x","page":1,"start":1,"dur":1.5,"tp":1}') == nil, "fractional duration rejected")
    check(Codec.parseLine('{"t":"e","md5":"x","page":1,"start":1,"dur":1}') == nil, "missing field rejected")
    check(Codec.parseLine('{"t":"b","md5":"x","title":5}') == nil, "non-string title rejected")
    check(Codec.segmentName(7) == "seg-0000000007.jsonl.zst" and Codec.segmentSeq("seg-0000000007.jsonl.zst") == 7, "segment names")
    check(Codec.segmentSeq("seg-1.jsonl.part") == nil and Codec.segmentSeq("meta.json") == nil, "non-segments ignored")
    check(Codec.segmentSeq("seg-0000000007.jsonl") == nil, "0.2.2's uncompressed segments not taken for these")

    -- zstd
    local Zstd = require("concordance/core/zstd")
    local text = string.rep('{"t":"e","md5":"0123456789abcdef0123456789abcdef","page":1,"start":1,"dur":5,"tp":9}\n', 500)
    local packed = assert(Zstd.compress(text))
    check(#packed < #text / 10 and Zstd.decompress(packed) == text, "zstd round trip (" .. #text .. " -> " .. #packed .. ")")
    check(Zstd.decompress("") == nil and Zstd.decompress("this is not a segment\n") == nil, "not zstd: refused")
    check(Zstd.decompress(packed:sub(1, #packed - 5)) == nil, "truncated zstd: refused")
    local small_ok, small_err = Zstd.decompress(packed, 1000)
    check(small_ok == nil and small_err:find("more than"), "too big to unpack: refused before allocating")
    local zin, zout, zback = TMP .. "/z.jsonl", TMP .. "/z.jsonl.zst", TMP .. "/z2.jsonl"
    S.writeFile(zin, text)
    check(Zstd.compressFile(zin, zout) == #packed and Zstd.decompressFile(zout, zback) and S.readFile(zback) == text,
        "zstd file round trip")
    check(WebDav._base64("user:pässword") == "dXNlcjpww6Rzc3dvcmQ=" and WebDav._base64("ab") == "YWI="
        and WebDav._base64("abc") == "YWJj" and WebDav._base64("a") == "YQ==", "base64")
end

-- Writing files whole (Util.writeFile) ---------------------------------------------

do
    local Util = require("concordance/util")
    local path = TMP .. "/whole.txt"
    check(Util.writeFile(path, "first") == true and S.readFile(path) == "first", "writeFile writes the file")
    check(Util.writeFile(path, "second", ".part") and S.readFile(path) == "second"
        and not S.readFile(path .. ".part") and not S.readFile(path .. ".tmp"), "replaces it, leaving no temporary file")
    local ok, err = Util.writeFile(TMP .. "/no-such-folder/x.txt", "data")
    check(ok == nil and type(err) == "string", "a file that can't be written gives an error (" .. tostring(err) .. ")")
    S.mkdirp(TMP .. "/a-folder")
    ok, err = Util.writeFile(TMP .. "/a-folder", "data")
    check(ok == nil and err and not S.readFile(TMP .. "/a-folder.tmp"),
        "a failed rename gives an error and removes the temporary file (" .. tostring(err) .. ")")
end

-- Segment files ------------------------------------------------------------------

local function segment(lines)
    local path = TMP .. "/seg-" .. tostring(math.random(1e9)) .. ".jsonl"
    S.writeFile(path, table.concat(lines, "\n") .. "\n")
    return path
end
local HEADER = Codec.headerLine("dev1", 1700000000)
local BOOK = Codec.bookLine{ md5 = "m1", title = "T", authors = "A", pages = 10, last_open = 5 }
local EV = Codec.eventLine("m1", 1, 100, 10, 10)

do
    check(Codec.readSegment(segment{ HEADER, BOOK, EV, Codec.trailerLine(1, 1) }) ~= nil, "valid segment")
    local cases = {
        { "no header", { BOOK, EV, Codec.trailerLine(1, 1) } },
        { "no trailer (truncated)", { HEADER, BOOK, EV } },
        { "count mismatch", { HEADER, BOOK, EV, Codec.trailerLine(1, 2) } },
        { "event before book", { HEADER, EV, BOOK, Codec.trailerLine(1, 1) } },
        { "garbage line", { HEADER, BOOK, "{nope", EV, Codec.trailerLine(1, 1) } },
        { "half a line", { HEADER, BOOK, EV:sub(1, 20) } },
        { "data after trailer", { HEADER, BOOK, EV, Codec.trailerLine(1, 1), EV } },
        { "major version 2", { (HEADER:gsub('"v":1', '"v":2')), BOOK, EV, Codec.trailerLine(1, 1) } },
        { "no device in header", { Codec.headerLine(nil, 1700000000), BOOK, EV, Codec.trailerLine(1, 1) } },
        { "bad device in header", { Codec.headerLine('a"b', 1700000000), BOOK, EV, Codec.trailerLine(1, 1) } },
        { "binary", { "\31\139\8\0\0\0" } },
        { "empty", { "" } },
    }
    for _, c in ipairs(cases) do
        local ok, err = Codec.readSegment(segment(c[2]))
        check(ok == nil and err, "rejects segment: " .. c[1])
    end
    local skipped = Codec.readSegment(segment{ (HEADER:gsub('"minor":0', '"minor":3')), BOOK,
        '{"t":"del","md5":"m1","before":50}', EV, Codec.trailerLine(1, 1) })
    check(skipped and skipped.events == 1, "unknown record type skipped within major version 1")
end

-- Merge and identity -----------------------------------------------------------------

local n_dev = 0
local function device(name)
    n_dev = n_dev + 1
    local d = S.newDevice(name, TMP .. "/dev" .. n_dev .. "-" .. name)
    d.store = Store.new{ sq3 = S.SQ3, stats_path = d.db, state_path = d.state }
    return d
end

local seg_n = 0
-- Exports from `d` (and marks exported, as after a confirmed upload).
local function export(d, max_events)
    seg_n = seg_n + 1
    local path = TMP .. "/export-" .. seg_n .. ".jsonl"
    local res = d.store:export{ device_id = d.name, out_path = path, now = 1700000000, max_events = max_events or 100000 }
    if not res then return nil end
    d.store:markExported(path, d.name, "seg-" .. seg_n, res.size, nil, 1700000000)
    return path, res
end

local function import(d, path, from)
    local s, err, kind = d.store:importSegment(path, from or "other", path:match("[^/]+$"), nil, nil, 1700000000)
    return s, err, kind
end

local BOOK1 = { title = "Der Zauberberg — Ünïcødé 📚", authors = "Thomas Mann", md5 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", pages = 100 }
local BOOK2 = { title = "Book Two", authors = "N/A", md5 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", pages = 50 }

do -- basic propagation, idempotence, unicode
    local A, B = device("A"), device("B")
    A:read(BOOK1, { { 1, 1000, 30 }, { 2, 1030, 40 }, { 3, 1070, 25 } })
    A:read(BOOK2, { { 1, 2000, 10 } })
    local seg = export(A)
    check(seg ~= nil, "A exports")
    local s = import(B, seg, "A")
    check(s and s.inserted == 4 and s.books_new == 2, "B inserts 4 events and 2 books")
    check(B:dump() == A:dump(), "B equals A after import")
    local again = import(B, seg, "A")
    check(again and again.inserted == 0 and again.updated == 0, "second import changes nothing")
    check(B:dump() == A:dump(), "idempotent")
    local c = B:open()
    check(c:rowexec("SELECT title FROM book WHERE md5 = '" .. BOOK1.md5 .. "'") == BOOK1.title, "unicode title kept exactly")
    c:close()
    local ok, why = B:totalsMatch()
    check(ok, "totals match KOReader after import: " .. tostring(why))
    check(export(B) == nil, "imported events aren't exported back")
end

do -- order independence, larger duration wins with its total_pages
    local A, B, C = device("A"), device("B"), device("C")
    -- Same key on all three with different durations / layouts.
    A:read(BOOK1, { { 5, 5000, 20 }, { 6, 5020, 30 } })
    B:read(BOOK1, { { 5, 5000, 50 }, { 7, 6000, 10 } })
    C:read(BOOK1, { { 5, 5000, 35 }, { 8, 7000, 12 } })
    -- B saw it with a different page count (layout)
    local cb = B:open()
    cb:exec("UPDATE page_stat_data SET total_pages = 200 WHERE start_time = 5000;")
    cb:close()
    local segs = { A = export(A), B = export(B), C = export(C) }
    local orders = { { "A", "B", "C" }, { "C", "B", "A" }, { "B", "A", "C" }, { "C", "A", "B" } }
    local dumps = {}
    for i, order in ipairs(orders) do
        local D = device("D" .. i)
        for _, from in ipairs(order) do import(D, segs[from], from) end
        dumps[i] = D:dump()
        local ok, why = D:totalsMatch()
        check(ok, "totals match in order " .. i .. ": " .. tostring(why))
    end
    for i = 2, #dumps do check(dumps[i] == dumps[1], "same result in import order " .. i) end
    check(dumps[1]:find(BOOK1.md5 .. "|5|5000|50|200", 1, true), "largest duration wins, with its total_pages")
    -- Each device converges to the same too.
    import(A, segs.B, "B"); import(A, segs.C, "C")
    import(B, segs.A, "A"); import(B, segs.C, "C")
    import(C, segs.B, "B"); import(C, segs.A, "A")
    check(A:dump() == dumps[1] and B:dump() == dumps[1] and C:dump() == dumps[1], "all devices converge")
    for _, d in ipairs({ A, B, C }) do check(export(d) == nil, d.name .. " has nothing to echo") end
end

do -- equal durations: larger total_pages wins either way
    local A, B = device("A"), device("B")
    A:read(BOOK1, { { 1, 100, 30 } })
    B:read(BOOK1, { { 1, 100, 30 } })
    local cb = B:open(); cb:exec("UPDATE page_stat_data SET total_pages = 300;"); cb:close()
    local sa, sb = export(A), export(B)
    import(A, sb, "B"); import(B, sa, "A")
    check(A:dump() == B:dump() and A:dump():find("|300$"), "tie broken by total_pages")
end

do -- book identity: same md5, different title/authors locally
    local A, B = device("A"), device("B")
    A:read(BOOK1, { { 1, 1000, 30 } })
    local renamed = { title = "Magic Mountain", authors = "Mann, Thomas", md5 = BOOK1.md5, pages = 120,
                      series = "Local series" }
    B:read(renamed, { { 2, 2000, 40 } })
    -- A opened it later, with other series metadata
    local ca = A:open()
    ca:exec("UPDATE book SET last_open = last_open + 1000, series = 'Remote series', language = 'de';")
    ca:close()
    import(B, export(A), "A")
    local c = B:open()
    check(tonumber(c:rowexec("SELECT count(*) FROM book")) == 1, "no duplicate book row")
    local title, authors, series, pages = c:rowexec("SELECT title, authors, series, pages FROM book")
    c:close()
    check(title == "Magic Mountain" and authors == "Mann, Thomas", "local title and authors kept (KOReader looks the row up by them)")
    check(series == "Remote series", "newer series taken")
    check(tonumber(pages) == 120, "local page count kept")
    check(B:count("SELECT count(*) FROM page_stat_data") == 2, "events merged into the local row")
    -- KOReader opening the book on B still finds the same row.
    local id = B:read(renamed, { { 3, 3000, 5 } })
    check(id == 1 and B:count("SELECT count(*) FROM book") == 1, "KOReader still finds its row")
    local ok, why = B:totalsMatch()
    check(ok, "totals after identity merge: " .. tostring(why))
end

do -- several local rows for one md5: all events end up in the newest
    local A, B = device("A"), device("B")
    B:read({ title = "Old title", authors = "X", md5 = BOOK1.md5, pages = 100 }, { { 1, 1000, 10 } })
    B:read({ title = "New title", authors = "X", md5 = BOOK1.md5, pages = 100 }, { { 2, 2000, 10 } })
    local cb = B:open(); cb:exec("UPDATE book SET last_open = 50 WHERE title = 'Old title';"); cb:close()
    A:read(BOOK1, { { 1, 1000, 25 }, { 3, 3000, 5 } })
    import(B, export(A), "A")
    local c = B:open()
    local new_dur = tonumber(c:rowexec("SELECT duration FROM page_stat_data p JOIN book b ON b.id = p.id_book WHERE b.title = 'New title' AND start_time = 1000"))
    local new_rows = tonumber(c:rowexec("SELECT count(*) FROM page_stat_data p JOIN book b ON b.id = p.id_book WHERE b.title = 'New title'"))
    local old_rows = tonumber(c:rowexec("SELECT count(*) FROM page_stat_data p JOIN book b ON b.id = p.id_book WHERE b.title = 'Old title'"))
    local old_book = tonumber(c:rowexec("SELECT count(*) FROM book WHERE title = 'Old title'"))
    local dups = tonumber(c:rowexec("SELECT count(*) FROM page_stat_data WHERE start_time = 1000"))
    c:close()
    check(new_dur == 25 and dups == 1, "existing key moved to the newest row with the longer duration, not duplicated")
    check(new_rows == 3 and old_rows == 0, "every event of the md5 is in the most recently opened row")
    check(old_book == 1, "the older row is left (empty), not deleted")
    local ok, why = B:totalsMatch()
    check(ok, "totals after gathering rows: " .. tostring(why))
end

do -- rows split differently on two devices end up with the same totals
    -- Like a title changing case: A has one row with everything, B made a
    -- second row for the new title and has events in both.
    local A, B = device("A"), device("B")
    local old = { title = "Owned By The Alphas", authors = "JC", md5 = BOOK2.md5, pages = 50 }
    local new = { title = "Owned by the Alphas", authors = "JC", md5 = BOOK2.md5, pages = 50 }
    B:read(old, { { 1, 1000, 30 }, { 2, 1100, 30 } })
    B:read(new, { { 3, 2000, 40 } })
    local cb = B:open(); cb:exec("UPDATE book SET last_open = 50 WHERE title = 'Owned By The Alphas';"); cb:close()
    A:read(new, { { 4, 3000, 20 } })
    import(A, export(B), "B")
    import(B, export(A), "A")
    local function bookTime(d, title)
        local c = d:open()
        local t = tonumber(c:rowexec("SELECT coalesce(total_read_time, 0) FROM book WHERE title = '" .. title .. "'"))
        c:close()
        return t
    end
    check(bookTime(A, "Owned by the Alphas") == 120 and bookTime(B, "Owned by the Alphas") == 120,
        "same book time on both devices")
    check(bookTime(B, "Owned By The Alphas") == 0, "older row on B now empty")
    -- Opening the older title again makes it the newest: everything follows it.
    B:read(old, { { 5, 4000, 10 } })
    local cb2 = B:open(); cb2:exec("UPDATE book SET last_open = 9e9 WHERE title = 'Owned By The Alphas';"); cb2:close()
    A:read(new, { { 6, 5000, 10 } })
    import(B, export(A), "A")
    check(bookTime(B, "Owned By The Alphas") == 140 and bookTime(B, "Owned by the Alphas") == 0,
        "events follow the row opened most recently")
    local ok, why = B:totalsMatch()
    check(ok, "totals: " .. tostring(why))
end

do -- foreign books converge on the newest metadata whatever the order, until opened locally
    local A, B = device("A"), device("B")
    A:read({ title = "Title A", authors = "Au", md5 = BOOK2.md5, pages = 50 }, { { 1, 100, 10 } })
    B:read({ title = "Title B", authors = "Au", md5 = BOOK2.md5, pages = 60 }, { { 2, 200, 10 } })
    -- Opened at different times (the simulated devices all run in the same second).
    local ca = A:open(); ca:exec("UPDATE book SET last_open = last_open - 1000;"); ca:close()
    local cb = B:open(); cb:exec("UPDATE book SET last_open = last_open + 500;"); cb:close()
    local sa, sb = export(A), export(B)
    local titles = {}
    for i, order in ipairs({ { sa, sb }, { sb, sa } }) do
        local D = device("F" .. i)
        import(D, order[1]); import(D, order[2])
        local c = D:open()
        titles[i] = c:rowexec("SELECT title || '/' || pages FROM book")
        c:close()
    end
    check(titles[1] == "Title B/60" and titles[2] == "Title B/60", "foreign book takes the newest record in any order")
    local D = device("F3")
    import(D, sa)
    D:read({ title = "Title A", authors = "Au", md5 = BOOK2.md5, pages = 55 }, { { 3, 300, 10 } }) -- opened locally
    import(D, sb)
    local c = D:open()
    check(c:rowexec("SELECT title FROM book") == "Title A", "once opened locally, the title stays local")
    c:close()
end

do -- export diff
    local A, B = device("A"), device("B")
    A:read(BOOK1, { { 1, 1000, 30 }, { 2, 1100, 30 } })
    local _, r1 = export(A)
    check(r1 and r1.events == 2, "first export has both events")
    check(export(A) == nil, "nothing new, nothing exported")
    A:read(BOOK1, { { 3, 1200, 30 } })
    local _, r2 = export(A)
    check(r2 and r2.events == 1, "only the new event exported")
    -- An event (e.g. from KOReader's own cloud sync) got longer locally
    local c = A:open(); c:exec("UPDATE page_stat_data SET duration = 99 WHERE start_time = 1000;"); c:close()
    local seg, r3 = export(A)
    check(r3 and r3.events == 1, "a longer duration is exported again")
    import(B, seg)
    -- Events with an older start_time inserted later are still found
    A:read(BOOK1, { { 9, 500, 12 } })
    local _, r4 = export(A)
    check(r4 and r4.events == 1, "late-inserted older event exported")
    -- Books without md5 are skipped
    local c2 = A:open()
    c2:exec("INSERT INTO book (title, authors, md5, pages, last_open) VALUES ('nomd5', 'x', NULL, 10, 1);")
    c2:exec("INSERT INTO page_stat_data VALUES (last_insert_rowid(), 1, 9999, 10, 10);")
    c2:close()
    check(export(A) == nil, "events of books without md5 aren't exported")
    -- The cap splits big exports
    local D = device("cap")
    local sessions = {}
    for i = 1, 250 do sessions[i] = { i, 10000 + i * 60, 30 } end
    D:read(BOOK1, sessions)
    local _, c1 = export(D, 100)
    local _, c2r = export(D, 100)
    local _, c3 = export(D, 100)
    check(c1.events == 100 and c1.more and c2r.events == 100 and c3.events == 50 and not c3.more and export(D, 100) == nil,
        "export cap: 100 + 100 + 50, then nothing")
end

do -- skipping the diff when page_stat_data is unchanged
    local A = device("A")
    A:read(BOOK1, { { 1, 1000, 30 } })
    local path = TMP .. "/fp.jsonl"
    local res = A.store:export{ device_id = "A", out_path = path, now = 1, max_events = 100 }
    check(res and res.fp, "export returns a fingerprint")
    -- KOReader writes more reading while the upload is in progress
    A:read(BOOK1, { { 2, 2000, 30 } })
    A.store:markExported(path, "A", "seg-1", res.size, nil, 1)
    A.store:markClean(res.fp)
    local again, _, why = A.store:export{ device_id = "A", out_path = path, now = 1, max_events = 100 }
    check(again and again.events == 1, "rows written during the upload are still exported (" .. tostring(why) .. ")")
    A.store:markExported(path, "A", "seg-2", again.size, nil, 1)
    A.store:markClean(again.fp)
    local none, _, why2 = A.store:export{ device_id = "A", out_path = path, now = 1, max_events = 100 }
    check(none == nil and why2 == "unchanged", "unchanged table: diff skipped")
    local none2, _, why3 = A.store:export{ device_id = "A", out_path = path, now = 1, max_events = 100, force_diff = true }
    check(none2 == nil and why3 == "nothing new", "forced diff runs")
    -- An import keeps it clean
    local B = device("B")
    B:read(BOOK2, { { 1, 5000, 20 } })
    local bseg = export(B)
    local imp, imp_err = import(A, bseg, "B")
    check(imp ~= nil, "import into a clean table succeeds: " .. tostring(imp_err))
    check(A.store:seenSegments()["B"] ~= nil, "and the segment is recorded as seen")
    local _, _, why4 = A.store:export{ device_id = "A", out_path = path, now = 1, max_events = 100 }
    check(why4 == "unchanged", "after an import into a clean table, the diff is still skipped")
    check(A:count("SELECT count(*) FROM page_stat_data") == 3, "and the import happened")
    local c = A:open(); c:exec("VACUUM;"); c:exec("UPDATE page_stat_data SET duration = duration + 1 WHERE start_time = 1000;"); c:close()
    local more = A.store:export{ device_id = "A", out_path = path, now = 1, max_events = 100 }
    check(more and more.events == 1, "a change after the fingerprint is found")
end

do -- a bad segment changes nothing and isn't marked seen
    local B = device("B")
    B:read(BOOK1, { { 1, 1000, 30 } })
    local before = B:dump()
    local bad = segment{ HEADER, Codec.bookLine{ md5 = "zz", title = "Z", last_open = 1 },
                         Codec.eventLine("zz", 1, 5, 5, 5), Codec.eventLine("zz", 2, 6, 5, 5) } -- no trailer
    local s, err, kind = import(B, bad, "X")
    check(s == nil and kind == "format" and err:find("truncated"), "truncated segment rejected as bad format")
    check(B:dump() == before and B:count("SELECT count(*) FROM book") == 1, "nothing written from a bad segment")
    check(next(B.store:seenSegments()) == nil, "bad segment not marked seen")
    local cs = S.SQ3.open(B.state)
    check(tonumber(cs:rowexec("SELECT count(*) FROM exported")) == 0, "exported unchanged by a bad segment")
    cs:close()
end

do -- importSegments: several segments in one transaction, a bad one among them left out
    local A, B = device("A"), device("B")
    A:read(BOOK1, { { 1, 1000, 30 } })
    local path = TMP .. "/batch-fp.jsonl"
    local res = A.store:export{ device_id = "A", out_path = path, now = 1, max_events = 100 }
    A.store:markExported(path, "A", "seg-1", res.size, nil, 1)
    A.store:markClean(res.fp)
    B:read(BOOK2, { { 1, 5000, 20 } })
    local s1 = export(B)
    B:read(BOOK2, { { 2, 5100, 20 }, { 3, 5200, 20 } })
    local s2 = export(B)
    local bad = segment{ HEADER, Codec.bookLine{ md5 = "zz", title = "Z", last_open = 1 },
                         Codec.eventLine("zz", 1, 5, 5, 5) } -- no trailer
    local items = { { path = s1, device = "B", name = "b-1" }, { path = bad, device = "B", name = "b-bad" },
                    { path = s2, device = "B", name = "b-2" } }
    local i = 0
    local results = A.store:importSegments(function() i = i + 1; return items[i] end, 1)
    check(results and #results == 3, "a result for each segment")
    check(results[1].summary and results[1].summary.inserted == 1, "first segment imported")
    check(results[2].kind == "format" and not results[2].summary, "bad segment reported as bad format")
    check(results[3].summary and results[3].summary.inserted == 2, "the one after the bad one imported")
    check(results[2].item == items[2], "results carry their items")
    local seen = A.store:seenSegments().B or {}
    check(seen["b-1"] and seen["b-2"] and not seen["b-bad"], "good segments seen, the bad one not")
    check(A:count("SELECT count(*) FROM book WHERE md5 = 'zz'") == 0, "nothing of the bad segment written")
    check(A:count("SELECT count(*) FROM page_stat_data") == 4, "all good events in")
    local _, _, why = A.store:export{ device_id = "A", out_path = path, now = 1, max_events = 100 }
    check(why == "unchanged", "a batch into a clean table keeps it clean")
    local ok, totals_why = A:totalsMatch()
    check(ok, "totals match KOReader after a batch: " .. tostring(totals_why))

    -- Database trouble: nothing of the batch stays in.
    local C = device("C")
    local before = C:dump()
    local j = 0
    local none, err, kind = C.store:importSegments(function()
        j = j + 1
        if j == 1 then return items[1] end
        if j == 2 then error("disk on fire") end
    end, 1)
    check(none == nil and kind == "db" and tostring(err):find("disk on fire"), "an error stops the batch as database trouble")
    check(C:dump() == before and next(C.store:seenSegments()) == nil, "and nothing of it is in")
end

do -- importSegments in parts: a big segment merged over several calls, as if whole
    local A = device("BigA")
    local BOOK3 = { title = "Book Three", authors = "C", md5 = "cccccccccccccccccccccccccccccccc", pages = 900 }
    local s1, s2 = {}, {}
    for i = 1, 400 do s1[i] = { i, 10000 + i * 60, 30 } end
    for i = 1, 300 do s2[i] = { i, 90000 + i * 60, 20 } end
    A:read(BOOK1, s1)
    A:read(BOOK3, s2)
    local big = export(A)
    local function parts(d, path, name, between)
        local cursor, n, final = {}, 0, nil
        while true do
            local given = false
            local results = assert(d.store:importSegments(function()
                if given then return nil end
                given = true
                return { path = path, device = "BigA", name = name, cursor = cursor }
            end, 1, { stop = function() return true end }))
            n = n + 1
            final = results[#results]
            if not final.partial then break end
            if between then between(n) end
            if n == 1 then
                check(not (d.store:seenSegments().BigA or {})[name], "not seen while partly in")
            end
        end
        return n, final
    end
    local X, Y = device("BigWhole"), device("BigParts")
    assert(X.store:importSegment(big, "BigA", "big", nil, nil, 1))
    local n, final = parts(Y, big, "big")
    check(n >= 5, "merged in parts: " .. n)
    check(final.summary and final.summary.events == 700 and final.summary.inserted == 700,
        "the last part's summary covers the whole segment: " .. tostring(final.summary and final.summary.events))
    check(Y:dump() == X:dump(), "the same as merged whole")
    check((Y.store:seenSegments().BigA or {}).big, "seen once its last part is in")
    local ok, why = Y:totalsMatch()
    check(ok, "totals right after the last part: " .. tostring(why))

    -- Reading on this device between parts: both kept.
    local Z, W = device("BigLocal"), device("BigLocalWhole")
    n = parts(Z, big, "big", function(k) if k == 2 then Z:read(BOOK1, { { 7, 500000, 45 } }) end end)
    assert(W.store:importSegment(big, "BigA", "big", nil, nil, 1))
    W:read(BOOK1, { { 7, 500000, 45 } })
    check(Z:dump() == W:dump(), "a reading here between parts is kept, with all of the segment")
    ok, why = Z:totalsMatch()
    check(ok, "and the totals count both: " .. tostring(why))

    -- A book's row deleted between parts (its statistics reset here): the
    -- rest of its readings go to a row of its own, none left without one.
    local R = device("BigReset")
    parts(R, big, "big", function(k)
        if k == 3 then
            local c = R:open()
            c:exec("DELETE FROM page_stat_data WHERE id_book IN (SELECT id FROM book WHERE md5 = '" .. BOOK1.md5 .. "');")
            c:exec("DELETE FROM book WHERE md5 = '" .. BOOK1.md5 .. "';")
            c:close()
        end
    end)
    check(R:count("SELECT count(*) FROM page_stat_data WHERE id_book NOT IN (SELECT id FROM book)") == 0
        and R:count("SELECT count(*) FROM book WHERE md5 = '" .. BOOK1.md5 .. "'") == 1,
        "a row deleted between parts: the rest go to a new row, none lost")

    -- Bad at the end (the trailer's count wrong): the parts before stay,
    -- it's reported bad and isn't seen.
    local lines = {}
    for l in io.lines(big) do lines[#lines + 1] = l end
    lines[#lines] = lines[#lines]:gsub('"events":%d+', '"events":1')
    local badbig = segment(lines)
    local V = device("BigBad")
    local _, last = parts(V, badbig, "badbig")
    check(last.kind == "format" and not (V.store:seenSegments().BigA or {}).badbig, "bad at the end: reported bad, not seen")
    check(V:count("SELECT count(*) FROM page_stat_data") > 0, "what came before in it stays in")

    -- A big import gives up the "all exported" mark: the next export
    -- looks at everything, and finds nothing of its own to send.
    local Q = device("BigClean")
    Q:read(BOOK2, { { 1, 7000, 20 } })
    local qpath = TMP .. "/bigclean.jsonl"
    local qres = Q.store:export{ device_id = "Q", out_path = qpath, now = 1, max_events = 100 }
    Q.store:markExported(qpath, "Q", "seg-1", qres.size, nil, 1)
    Q.store:markClean(qres.fp)
    local cache = {}
    local given = false
    assert(Q.store:importSegments(function()
        if given then return nil end
        given = true
        return { path = big, device = "BigA", name = "big" }
    end, 1, { drop_clean = true, cache = cache }))
    check(Q.store:_getMeta("clean_fingerprint") == nil, "a big import drops the mark")
    local _, _, qwhy = Q.store:export{ device_id = "Q", out_path = qpath, now = 1, max_events = 100 }
    check(qwhy == "nothing new", "the next export looks, and finds nothing to send: " .. tostring(qwhy))

    -- Several small segments then a big one in one batch: the small ones
    -- done, the big one partly, in one call.
    local U = device("BigBatch")
    local B2 = device("Small")
    B2:read(BOOK2, { { 1, 5000, 20 } })
    local small = export(B2)
    local items = { { path = small, device = "Small", name = "small" },
                    { path = big, device = "BigA", name = "big", cursor = {} } }
    local i = 0
    local results = assert(U.store:importSegments(function() i = i + 1; return items[i] end, 1,
        { stop = function() return true end }))
    check(#results == 2 and results[1].summary and results[2].partial, "a small one done and a big one begun in a batch")
end

do -- pruneBad forgets bad segments from an older reader, and ones since imported
    local B = device("B")
    B.store:recordBad("X", "id-1.jsonl.zst", 10, "e", "unsupported format version 2", 301000) -- older reader
    B.store:recordBad("X", "id-2.jsonl.zst", 10, "e", "truncated", 302000) -- still bad
    B.store:recordBad("X", "id-3.jsonl.zst", 10, "e", "truncated", 302000) -- then imported
    B.store:markSeen("X", { { name = "id-3.jsonl.zst", size = 11, etag = "f", events = 1 } }, 1)
    B.store:pruneBad({ 302000 })
    local bad = B.store:badSegments(302000)
    check(bad.X and bad.X["id-2.jsonl.zst"] and not bad.X["id-3.jsonl.zst"], "pruneBad keeps only what's still bad")
    check(next(B.store:badSegments(301000)) == nil, "pruneBad drops an older version's")
end

do -- our totals query is KOReader's
    local norm = function(s) return (s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")) end
    local theirs = S.koreaderTotalsQuery()
    check(theirs and norm(theirs) == norm(Store.BOOK_TOTALS_QUERY), "BOOK_TOTALS_QUERY matches statistics.koplugin")
end

-- Network job against an in-memory server ---------------------------------------------

local function memTransport(files)
    local t = { files = files or {}, bytes_up = 0, bytes_down = 0, requests = 0, log = {} }
    local function isDir(p) return t.files[p] == true end
    local function note(what) t.requests = t.requests + 1; table.insert(t.log, what) end
    function t:list(path)
        note("list " .. path)
        if path ~= "" and not isDir(path) then return nil, "HTTP 404", 404 end
        local out = {}
        for p, v in pairs(self.files) do
            local parent, name = p:match("^(.*)/([^/]+)$")
            if not parent then parent, name = "", p end
            if parent == path then out[#out + 1] = { name = name, is_dir = v == true, size = v ~= true and #v or nil } end
        end
        return out
    end
    function t:stat(path)
        note("stat " .. path)
        local v = self.files[path]
        if type(v) ~= "string" then return nil, "HTTP 404", 404 end
        return { size = #v }
    end
    -- t.no_size: a server that doesn't report sizes.
    local stat_with_size = t.stat
    function t:stat(path)
        local st, err, code = stat_with_size(self, path)
        if st and self.no_size then st.size = nil end
        return st, err, code
    end
    function t:mkdir(path) note("mkdir " .. path); if path ~= "" then self.files[path] = true end return true end
    function t:put(path, lp) note("put " .. path); self.files[path] = S.readFile(lp); return true end
    function t:put_new(path, lp)
        note("put_new " .. path)
        if self.files[path] then return false end
        self.files[path] = S.readFile(lp)
        return true
    end
    function t:get(path, lp)
        note("get " .. path)
        if type(self.files[path]) ~= "string" then return nil, "HTTP 404", 404 end
        S.writeFile(lp, self.files[path])
        return true, {}
    end
    function t:delete(path) note("delete " .. path); self.files[path] = nil; return true end
    return t
end

do
    local tmp = TMP .. "/netjob"
    S.mkdirp(tmp)
    local pending = TMP .. "/pending.jsonl"
    S.writeFile(pending, "x")
    local meta = TMP .. "/meta.json"
    S.writeFile(meta, "{}")
    local function seenSet(spec)
        local out = {}
        for dev, nums in pairs(spec) do
            out[dev] = {}
            for _, n in ipairs(nums) do out[dev][Codec.segmentName(n)] = { size = 1 } end
        end
        return out
    end
    local function names(r)
        local got = {}
        for _, d in ipairs(r.downloads) do got[d.device .. "/" .. d.name] = S.readFile(d.path) end
        return got
    end
    -- A server that reports no sizes: the upload counts, marked unchecked.
    do
        local tn = memTransport()
        tn.no_size = true
        local rn = NetJob.run({ device_id = "dev1", pending = { path = pending, size = 1 }, meta_path = meta,
                                seen = {}, tmp_dir = tmp, full_list = true }, tn)
        check(rn.ok and rn.uploaded and rn.uploaded.verified and rn.uploaded.unchecked,
            "no size from the server: upload accepted, marked unchecked")
    end
    -- Empty server, first sync (full listing)
    local t = memTransport()
    local r = NetJob.run({ device_id = "dev1", pending = { path = pending, size = 1 }, meta_path = meta,
                           seen = {}, tmp_dir = tmp, full_list = true }, t)
    check(r.ok and r.uploaded and r.uploaded.name == "seg-0000000001.jsonl.zst" and r.uploaded.verified,
        "empty server: folders made, first segment uploaded and verified")
    check(t.files["devices/dev1/meta.json"] == "{}", "meta.json written")
    check(r.full_listed, "full listing done")

    -- Ordinary sync: meta.json written only when it changed, keeping a
    -- higher packed number the server's copy has.
    do
        local tm = memTransport({ devices = true, ["devices/dev1"] = true, ["devices/dev1/seg-0000000001.jsonl.zst"] = "x",
                                  ["devices/dev1/meta.json"] = '{"deviceName":"Old","packed":{"stats":7}}' })
        local m = TMP .. "/regular-meta.json"
        S.writeFile(m, Codec.encode{ deviceName = "New", versions = { concordance = "1.0.0" }, packed = { ann = 2 } })
        local seen1 = { dev1 = { ["seg-0000000001.jsonl.zst"] = { size = 1 } } }
        local rm = NetJob.run({ device_id = "dev1", meta_path = m, seen = seen1, tmp_dir = tmp, expect_own = true }, tm)
        check(rm.ok and not rm.meta_written and tm.files["devices/dev1/meta.json"]:find("Old", 1, true),
            "ordinary sync, meta.json unchanged: not written")
        rm = NetJob.run({ device_id = "dev1", meta_path = m, seen = seen1, tmp_dir = tmp, expect_own = true,
                          rewrite_meta = true }, tm)
        local got = Codec.decode(tm.files["devices/dev1/meta.json"])
        check(rm.ok and rm.meta_written and not rm.full_listed and got.deviceName == "New"
            and got.versions.concordance == "1.0.0", "ordinary sync, meta.json changed: written")
        check(got.packed.stats == 7 and got.packed.ann == 2, "the server's higher packed number kept")
        check(Codec.decode(S.readFile(m)).packed.stats == nil, "local meta.json left as it was")
    end

    -- Full listing: restored device continues after its highest segment, gets its lost ones back
    t.files["devices/dev1/seg-0000000005.jsonl.zst"] = "old"
    t.files["devices/dev1/.upload-dead.part"] = "half"
    t.files["devices/dev2"] = true
    t.files["devices/dev2/seg-0000000001.jsonl.zst"] = "abc"
    t.files["devices/dev2/seg-0000000002.jsonl.zst"] = "abcd"
    t.files["devices/bad id!"] = true
    local seen = { dev1 = { ["seg-0000000001.jsonl.zst"] = { size = 1 } }, dev2 = { ["seg-0000000001.jsonl.zst"] = { size = 3 } } }
    r = NetJob.run({ device_id = "dev1", pending = { path = pending, size = 1 }, meta_path = meta, seen = seen, tmp_dir = tmp,
                     full_list = true,
                     bad = { dev2 = { ["seg-0000000002.jsonl.zst"] = { size = 99 } } } }, t)
    check(r.uploaded and r.uploaded.name == "seg-0000000002.jsonl.zst",
        "upload takes the first free number above the highest this device used")
    check(t.files["devices/dev1/.upload-dead.part"] == nil, "leftover temporary upload deleted")
    local got = names(r)
    check(got["dev1/seg-0000000005.jsonl.zst"] == "old", "own unseen segment downloaded (restore from backup)")
    check(got["dev2/seg-0000000002.jsonl.zst"] == "abcd", "bad entry with another size is retried")
    check(not got["dev2/seg-0000000001.jsonl.zst"] and not got["dev1/seg-0000000002.jsonl.zst"], "seen and just-uploaded segments skipped")
    check(#r.devices == 2, "invalid device folder names ignored")

    -- Ordinary sync: no folder listings, next segments asked for by name
    t.files["devices/dev2/seg-0000000003.jsonl.zst"] = "three"
    t.files["devices/dev2/seg-0000000004.jsonl.zst"] = "four"
    t.log, t.requests = {}, 0
    r = NetJob.run({ device_id = "dev1", meta_path = meta, tmp_dir = tmp,
                     seen = seenSet{ dev1 = { 1, 2, 5 }, dev2 = { 1, 2 } } }, t)
    got = names(r)
    check(got["dev2/seg-0000000003.jsonl.zst"] == "three" and got["dev2/seg-0000000004.jsonl.zst"] == "four" and #r.downloads == 2,
        "probing downloads the next segments in order")
    check(t.requests == 6 and not r.full_listed,
        "ordinary sync: 1 listing + 2 downloads + 1 miss per device, and 1 past dev1's gap (" .. t.requests .. " requests)")
    -- Nothing new: one listing plus one miss per device
    t.log, t.requests = {}, 0
    r = NetJob.run({ device_id = "dev1", meta_path = meta, tmp_dir = tmp,
                     seen = seenSet{ dev1 = { 1, 2, 5 }, dev2 = { 1, 2, 3, 4 } } }, t)
    check(#r.downloads == 0 and t.requests == 4, "nothing new: 4 small requests")

    -- Own record behind (restored), ordinary sync: name taken, so list and continue after the highest
    t.files["devices/dev1/seg-0000000003.jsonl.zst"] = "lost"
    r = NetJob.run({ device_id = "dev1", pending = { path = pending, size = 1 }, meta_path = meta, tmp_dir = tmp,
                     seen = seenSet{ dev1 = { 1, 2, 5 }, dev2 = { 1, 2, 3, 4 } } }, t)
    check(r.uploaded and r.uploaded.name == "seg-0000000006.jsonl.zst" and t.files["devices/dev1/seg-0000000003.jsonl.zst"] == "lost",
        "upload above the highest number this device used, not in a gap below it")
    check(names(r)["dev1/seg-0000000003.jsonl.zst"] == "lost" and #r.downloads == 1, "and the lost own segment is downloaded")
    -- Own record further behind: the name is taken, so list and take the first free one above
    r = NetJob.run({ device_id = "dev1", pending = { path = pending, size = 1 }, meta_path = meta, tmp_dir = tmp,
                     seen = seenSet{ dev1 = { 1 }, dev2 = { 1, 2, 3, 4 } } }, t)
    check(r.uploaded and r.uploaded.name == "seg-0000000004.jsonl.zst" and t.files["devices/dev1/seg-0000000003.jsonl.zst"] == "lost",
        "taken name: not overwritten, the first free number above it taken")
    -- A stray number far ahead doesn't make readers skip the real next ones
    t.files["devices/dev2/seg-0000000900.jsonl.zst"] = "stray"
    t.files["devices/dev2/seg-0000000005.jsonl.zst"] = "five"
    r = NetJob.run({ device_id = "dev1", meta_path = meta, tmp_dir = tmp,
                     seen = seenSet{ dev1 = { 1, 2, 3, 4, 5 }, dev2 = { 1, 2, 3, 4 } },
                     bad = seenSet{ dev2 = { 900 } } }, t)
    check(names(r)["dev2/seg-0000000005.jsonl.zst"] == "five", "probing continues from the first unseen number")

    -- A gap above everything this device has of dev2: dev2 packed 3 to 8
    -- into 9 and deleted them before this device got any of them.
    do
        local gt = memTransport()
        gt.files["devices"] = true
        gt.files["devices/dev1"] = true
        gt.files["devices/dev1/seg-0000000001.jsonl.zst"] = "own"
        gt.files["devices/dev2"] = true
        gt.files["devices/dev2/meta.json"] = Codec.encode{ deviceName = "Two", packed = { stats = 9 } }
        gt.files["devices/dev2/seg-0000000001.jsonl.zst"] = "one"
        gt.files["devices/dev2/seg-0000000002.jsonl.zst"] = "two"
        gt.files["devices/dev2/seg-0000000009.jsonl.zst"] = "pack"
        gt.files["devices/dev2/seg-0000000010.jsonl.zst"] = "ten"
        local gseen = seenSet{ dev1 = { 1 }, dev2 = { 1, 2 } }
        local base = { device_id = "dev1", meta_path = meta, tmp_dir = tmp, seen = gseen }
        local function run(extra)
            local p = {}
            for k, v in pairs(base) do p[k] = v end
            for k, v in pairs(extra or {}) do p[k] = v end
            gt.log, gt.requests = {}, 0
            return NetJob.run(p, gt)
        end
        local function listedDev2()
            for _, l in ipairs(gt.log) do if l == "list devices/dev2" then return true end end
            return false
        end
        -- Not knowing dev2 packed anything: the gap looks like the end.
        r = run()
        check(r.ok and #r.downloads == 0 and not listedDev2(), "a gap above the highest known, nothing packed past it: the end")
        -- Knowing dev2's highest pack is 9: its folder is listed once, and
        -- the pack and what came after downloaded.
        r = run{ packed = { dev2 = { stats = 9 } } }
        local got = names(r)
        check(got["dev2/seg-0000000009.jsonl.zst"] == "pack" and got["dev2/seg-0000000010.jsonl.zst"] == "ten"
            and #r.downloads == 2 and listedDev2() and not r.full_listed,
            "an ordinary sync lists the folder past a gap below a pack, and gets the pack and what follows")
        -- Learnt from dev2's meta.json in the same sync (read for its name).
        r = run{ named = {} }
        got = names(r)
        check(r.device_packed and r.device_packed.dev2 and r.device_packed.dev2.stats == 9,
            "dev2's highest pack read from its meta.json")
        check(got["dev2/seg-0000000009.jsonl.zst"] == "pack" and got["dev2/seg-0000000010.jsonl.zst"] == "ten",
            "and used in the same sync")
        -- Once past the pack, nothing new: no listing, one miss.
        r = run{ seen = seenSet{ dev1 = { 1 }, dev2 = { 1, 2, 9, 10 } }, packed = { dev2 = { stats = 9 } } }
        -- (1 listing of devices/, 1 miss for dev1, and for dev2 1 miss in
        -- the gap, then 1 after the highest known.)
        check(#r.downloads == 0 and not listedDev2() and gt.requests == 4,
            "past the pack: no listing (" .. gt.requests .. " requests)")
        -- A pack known bad doesn't make every sync list the folder: the
        -- walk carries on after it.
        r = run{ packed = { dev2 = { stats = 9 } }, bad = seenSet{ dev2 = { 9 } } }
        got = names(r)
        check(got["dev2/seg-0000000010.jsonl.zst"] == "ten" and #r.downloads == 1 and not listedDev2(),
            "a bad pack: carried on past it, no listing")
        -- Other streams' packs don't count.
        r = run{ packed = { dev2 = { ann = 9 } } }
        check(#r.downloads == 0 and not listedDev2(), "another stream's pack: the end")
    end

    -- Same size as the known-bad copy: skipped
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     bad = { dev2 = { ["seg-0000000002.jsonl.zst"] = { size = 4 } } } }, t)
    check(not names(r)["dev2/seg-0000000002.jsonl.zst"], "known-bad segment not downloaded again")
    -- Download budget
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, max_download_bytes = 1, full_list = true }, t)
    check(#r.downloads == 1 and r.remote_more, "download budget stops early and says there's more")
    -- Annotations: their own numbering and probing, next to the statistics
    local at = memTransport()
    local apend = TMP .. "/ann-pending.jsonl.zst"
    S.writeFile(apend, "ann")
    r = NetJob.run({ device_id = "dev1", pending = { path = pending, size = 1 }, meta_path = meta, seen = {},
                     tmp_dir = tmp, full_list = true, ann = { pending = { path = apend, size = 3 } } }, at)
    check(r.uploaded and r.uploaded.name == "seg-0000000001.jsonl.zst" and r.ann_uploaded
        and r.ann_uploaded.name == "ann-0000000001.jsonl.zst" and r.ann_uploaded.verified, "both streams uploaded, each as number 1")
    at.files["devices/dev2"] = true
    at.files["devices/dev2/seg-0000000001.jsonl.zst"] = "s1"
    at.files["devices/dev2/ann-0000000001.jsonl.zst"] = "a1"
    at.files["devices/dev2/ann-0000000002.jsonl.zst"] = "a2"
    local aseen = { dev1 = { ["seg-0000000001.jsonl.zst"] = { size = 1 }, ["ann-0000000001.jsonl.zst"] = { size = 3 } } }
    at.log, at.requests = {}, 0
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = aseen, tmp_dir = tmp, ann = {} }, at)
    local by = {}
    for _, d in ipairs(r.downloads) do by[d.device .. "/" .. d.name] = d.stream end
    check(by["dev2/seg-0000000001.jsonl.zst"] == "stats" and by["dev2/ann-0000000001.jsonl.zst"] == "ann"
        and by["dev2/ann-0000000002.jsonl.zst"] == "ann" and #r.downloads == 3, "probing finds each stream's next segments")
    check(at.requests == 8, "ordinary sync with annotations: 1 listing + 3 downloads + 1 miss per stream and device (" .. at.requests .. ")")
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = aseen, tmp_dir = tmp }, at)
    check(#r.downloads == 1 and r.downloads[1].stream == "stats", "annotation sync off: annotation segments left alone")
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     ann = { bad = { dev2 = { ["ann-0000000002.jsonl.zst"] = { size = 2 } } } } }, at)
    local names2 = names(r)
    check(names2["dev2/ann-0000000001.jsonl.zst"] and not names2["dev2/ann-0000000002.jsonl.zst"], "known-bad annotation segment skipped")

    -- Unreachable server
    local down = memTransport()
    down.list = function() return nil, "connection refused" end
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp }, down)
    check(r.ok == false and r.error:find("refused"), "offline server reported")
end

-- A big segment merged in parts: totals are right after each -----------------------------------
do
    local d = device("Parts")
    local X, Y = string.rep("d", 32), string.rep("e", 32)
    local lines = { Codec.headerLine("dev9", 1700000000),
        Codec.bookLine{ md5 = X, title = "First", authors = "A", pages = 100, last_open = 5 },
        Codec.bookLine{ md5 = Y, title = "Second", authors = "A", pages = 3000, last_open = 5 } }
    for i = 1, 10 do lines[#lines + 1] = Codec.eventLine(X, i, 1000 + i, 10, 100) end
    for i = 1, 3000 do lines[#lines + 1] = Codec.eventLine(Y, i, 5000 + i, 10, 3000) end
    lines[#lines + 1] = Codec.trailerLine(2, 3010)
    local path = TMP .. "/parts.jsonl"
    S.writeFile(path, table.concat(lines, "\n") .. "\n")
    local cursor = {}
    local function part()
        local given = false
        return assert(d.store:importSegments(function()
            if given then return nil end
            given = true
            return { path = path, device = "dev9", name = "seg-1", size = 1, cursor = cursor }
        end, 1, { stop = function() return true end }))[1]
    end
    local r = part()
    check(r.partial, "stopped part way")
    local ok, why = d:totalsMatch()
    check(ok, "totals right after a part: " .. tostring(why))
    local parts = 1
    while r.partial and parts < 1000 do r = part(); parts = parts + 1 end
    check(r.summary and parts > 1, "carried on to the end, in " .. parts .. " parts")
    ok, why = d:totalsMatch()
    check(ok, "totals right at the end: " .. tostring(why))
    local n = 0
    for _ in pairs(r.summary and r.summary.affected or {}) do n = n + 1 end
    check(n == 2, "both books reported as changed (" .. n .. ")")

    -- Stopped, then done again from the start after a restart.
    d = device("Restarted")
    cursor = {}
    part()
    assert(d.store:importSegment(path, "dev9", "seg-1", 1, nil, 1))
    ok, why = d:totalsMatch()
    check(ok, "stopped, then imported again after a restart: totals right: " .. tostring(why))

    -- Totals an earlier version left wrong.
    local c = d:open()
    c:exec("UPDATE book SET total_read_time = 0, total_read_pages = 0 WHERE md5 = '" .. X .. "';")
    c:close()
    local wrong = d.store:recomputeAllTotals()
    n = 0
    for _ in pairs(wrong) do n = n + 1 end
    check(n == 1 and d:totalsMatch(), "wrong totals found and put right (" .. n .. ")")
    check(next(d.store:recomputeAllTotals()) == nil, "and only those")
end

-- A pack imported again (see NetJob.maybePacked): what was missed comes in,
-- what the user deleted here since stays deleted.
do
    local X, Y = string.rep("d", 32), string.rep("e", 32)
    local function pack(name, x_pages)
        local lines = { Codec.headerLine("dev9", 1700000000),
            Codec.bookLine{ md5 = X, title = "Kept", authors = "A", pages = 100, last_open = 5 },
            Codec.bookLine{ md5 = Y, title = "Deleted", authors = "A", pages = 100, last_open = 5 } }
        for i = 1, x_pages do lines[#lines + 1] = Codec.eventLine(X, i, 1000 + i, 10, 100) end
        for i = 1, 200 do lines[#lines + 1] = Codec.eventLine(Y, i, 5000 + i, 10, 100) end
        lines[#lines + 1] = Codec.trailerLine(2, x_pages + 200)
        S.writeFile(TMP .. "/" .. name, table.concat(lines, "\n") .. "\n")
        return TMP .. "/" .. name
    end
    local before, after = pack("again-1.jsonl", 4), pack("again-2.jsonl", 9)
    for _, in_parts in ipairs({ false, true }) do
        local d = device("Again" .. tostring(in_parts))
        assert(d.store:importSegment(before, "dev9", "seg-1", 1, nil, 1))
        local c = d:open()
        c:exec("DELETE FROM page_stat_data WHERE id_book = (SELECT id FROM book WHERE md5 = '" .. Y .. "');"
            .. " DELETE FROM book WHERE md5 = '" .. Y .. "';")
        c:exec("DELETE FROM page_stat_data WHERE page = 2;")
        c:close()
        local cursor, r = {}, nil
        repeat
            local given = false
            r = assert(d.store:importSegments(function()
                if given then return nil end
                given = true
                return { path = after, device = "dev9", name = "seg-2", size = 1, cursor = cursor, keep_deleted = true }
            end, 1, { stop = function() return in_parts end }))[1]
        until not r.partial
        local what = in_parts and " (in parts)" or ""
        check(d:count("SELECT count(*) FROM page_stat_data;") == 8, "imported again: the 5 missed come in, the deleted don't" .. what
            .. " (" .. d:count("SELECT count(*) FROM page_stat_data;") .. ")")
        check(d:count("SELECT count(*) FROM book WHERE md5 = '" .. Y .. "';") == 0, "nor the deleted book's row" .. what)
        assert(d.store:importSegment(after, "dev9", "seg-3", 1, nil, 1))
        check(d:count("SELECT count(*) FROM page_stat_data;") == 209, "an ordinary import (a rebuild) brings all of it back" .. what)
    end
end

-- Engine: one sync at a time, one more if asked meanwhile -----------------------------------

do
    local tasks = {}
    local runs, spawned = 0, 0
    local fake_store = {
        export = function() return nil end,
        seenSegments = function() return {} end,
        badSegments = function() return {} end,
    }
    local e = Engine.new{
        store = fake_store, work_dir = TMP .. "/engine", tmp_dir = TMP .. "/engine/in",
        logger = { info = function() end, warn = function() end, dbg = function() end },
        schedule = function(_, fn) table.insert(tasks, fn) end,
        now = function() return 0 end,
        canRun = function() return true end,
        flush = function() runs = runs + 1 end,
        getDeviceId = function() return "dev1" end,
        spawn = function(fn) spawned = spawned + 1; return { fn = fn } end,
        isDone = function(h)
            if not h.ran then h.ran = true; h.fn(); collectgarbage("restart") end
            return true
        end,
        kill = function() end,
        makeTransport = function() return memTransport() end,
        saveStatus = function() end,
    }
    local function drain() while #tasks > 0 do table.remove(tasks, 1)() end end
    check(e:request("a") == "started", "first request starts")
    check(e:request("b") == "queued" and e:request("c") == "queued" and e:request("d") == "queued", "requests while running are queued")
    drain()
    check(runs == 2, "exactly one more run after the queued requests (got " .. runs .. ")")
    check(not e.running, "idle afterwards")
    check(e:request("e") == "started", "next request starts again")
    drain()
    check(runs == 3, "and runs once")
end

-- Engine: how long each stage holds the UI loop is logged when a sync ends -----------------

do
    local tasks, lines = {}, {}
    local now_ms = 0
    local e = Engine.new{
        store = {
            -- Reading the database takes 40 ms (in the subprocess).
            export = function() now_ms = now_ms + 40; return nil end,
            seenSegments = function() return {} end,
            badSegments = function() return {} end,
        },
        work_dir = TMP .. "/engine-timing", tmp_dir = TMP .. "/engine-timing/in",
        logger = { info = function(...) lines[#lines + 1] = table.concat({ ... }, " ") end,
                   warn = function() end, dbg = function() end },
        schedule = function(_, fn) table.insert(tasks, fn) end,
        now = function() return 0 end,
        clock = function() return now_ms end,
        canRun = function() return true end,
        flush = function() now_ms = now_ms + 5 end,
        getDeviceId = function() return "dev1" end,
        spawn = function(fn) return { fn = fn } end,
        isDone = function(h)
            if not h.ran then h.ran = true; h.fn(); collectgarbage("restart") end
            return true
        end,
        kill = function() end,
        makeTransport = function() return memTransport() end,
        -- Saving the status takes 7 ms of the finish.
        saveStatus = function() now_ms = now_ms + 7 end,
    }
    e:request("timing")
    while #tasks > 0 do table.remove(tasks, 1)() end
    local log = table.concat(lines, "\n")
    check(log:find("Concordance timing: export 5 ms (flush 5, prepare 0,", 1, true),
        "the export's time is logged, split into parts")
    check(not log:find("statistics 40", 1, true) and log:find("Concordance timing: statistics export 40 ms (in the background)", 1, true),
        "reading the statistics database is in the subprocess, not the UI loop")
    check(log:find("Concordance timing: collect 0 ms", 1, true), "the collect step's time is logged")
    check(log:find("Concordance timing: finish 7 ms (", 1, true) and log:find("save status 7", 1, true),
        "the finish's time is logged, split into parts")
    check(log:find("Concordance timing: network 0 s (in the background)", 1, true), "the network step's time is logged")
end

do -- without WAL, the statistics are read in the main process
    local tasks, lines = {}, {}
    local now_ms = 0
    local e = Engine.new{
        store = {
            statsWal = function() return false end,
            export = function() now_ms = now_ms + 40; return nil end,
            seenSegments = function() return {} end,
            badSegments = function() return {} end,
        },
        work_dir = TMP .. "/engine-nowal", tmp_dir = TMP .. "/engine-nowal/in",
        logger = { info = function(...) lines[#lines + 1] = table.concat({ ... }, " ") end,
                   warn = function() end, dbg = function() end },
        schedule = function(_, fn) table.insert(tasks, fn) end,
        now = function() return 0 end,
        clock = function() return now_ms end,
        canRun = function() return true end,
        flush = function() end,
        getDeviceId = function() return "dev1" end,
        spawn = function(fn) return { fn = fn } end,
        isDone = function(h)
            if not h.ran then h.ran = true; h.fn(); collectgarbage("restart") end
            return true
        end,
        kill = function() end,
        makeTransport = function() return memTransport() end,
        saveStatus = function() end,
    }
    e:request("nowal")
    while #tasks > 0 do table.remove(tasks, 1)() end
    local log = table.concat(lines, "\n")
    check(log:find("Concordance timing: export 40 ms", 1, true) and log:find("statistics 40", 1, true),
        "without WAL the export reads the statistics on the UI loop")
    check(not log:find("statistics export", 1, true), "and not in the background")
    check(log:find("sync (nowal) done", 1, true), "the sync still succeeds")

    local D = device("WalCheck")
    check(D.store:statsWal(), "KOReader's statistics database (WAL where the device allows) is seen as WAL")
    local c = D:open(); c:exec("PRAGMA journal_mode = DELETE;"); c:close()
    check(not D.store:statsWal(), "and one in rollback-journal mode isn't")
end

do -- the statistics export failing in the subprocess fails the sync, before any network
    local tasks, done_run = {}, nil
    local transport_made = false
    local e = Engine.new{
        store = {
            export = function() return nil, "database is locked" end,
            seenSegments = function() return {} end,
            badSegments = function() return {} end,
        },
        work_dir = TMP .. "/engine-export-fail", tmp_dir = TMP .. "/engine-export-fail/in",
        logger = { info = function() end, warn = function() end, dbg = function() end },
        schedule = function(_, fn) table.insert(tasks, fn) end,
        now = function() return 0 end,
        canRun = function() return true end,
        flush = function() end,
        getDeviceId = function() return "dev1" end,
        spawn = function(fn) return { fn = fn } end,
        isDone = function(h)
            if not h.ran then h.ran = true; h.fn(); collectgarbage("restart") end
            return true
        end,
        kill = function() end,
        makeTransport = function() transport_made = true; return memTransport() end,
        saveStatus = function() end,
        onDone = function(_, run) done_run = run end,
    }
    e:request("export-fail")
    while #tasks > 0 do table.remove(tasks, 1)() end
    check(done_run and done_run.error == "export: database is locked", "the sync fails with the export's error (" .. tostring(done_run and done_run.error) .. ")")
    check(not transport_made, "and the network step doesn't start")
    check(not e.running, "the engine is idle afterwards")
end

-- Engine: what goes wrong with highlights, book data and book identity ---------------------

local Problems = require("concordance/problems")
local Zstd = require("concordance/core/zstd")
local AnnFormat = require("concordance/ann/format")
local BookFormat = require("concordance/book/format")
local IdFormat = require("concordance/id/format")

-- The three streams synced with annotations, as the engine names them in
-- its messages and run fields.
local ENGINE_STREAMS = {
    { id = "ann", label = "annotations", collect = "engine:ann-collect", record = "engine:record-ann-upload",
      off = "annotation sync is off", upload = "annotation upload failed" },
    { id = "book", label = "book data", collect = "engine:book-collect", record = "engine:record-book-upload",
      off = "book data sync is off", upload = "book data upload failed" },
    { id = "id", label = "book identity", collect = "engine:id-matches", record = "engine:record-id-upload",
      off = "book identity sync is off", upload = "book identity upload failed" },
}

-- A stream's deps with a store that has `records` (a number, or nil for
-- nothing) to send; opts.collect_fails, opts.record_fails.
local function fakeStream(records, opts)
    opts = opts or {}
    local f = { imported = 0 }
    f.dep = {
        store = {
            export = function(_, o)
                if not records then return nil end
                S.writeFile(o.out_path, string.rep("x", 100) .. "\n")
                return { records = records, size = 101 }
            end,
            markExported = function()
                if opts.record_fails then error("state database is read-only") end
                return records
            end,
            importSegment = function()
                f.imported = f.imported + 1
                return { records = 1, applied = 1, affected = {} }
            end,
        },
        collect = function() if opts.collect_fails then error("sidecar unreadable") end end,
        files = function() return {} end,
    }
    return f
end

-- An engine whose statistics have nothing to send, and whose network step
-- runs at once against transport (by default an empty in-memory server).
-- Returns the engine, the run as onDone got it, and the warnings logged.
local function streamEngine(name, deps)
    local tasks, out = {}, { warnings = {}, debug = {} }
    local d = {
        store = {
            export = function() return nil end,
            seenSegments = function() return {} end,
            badSegments = function() return {} end,
            recordBad = function(_, ...) out.bad = { ... } end,
        },
        work_dir = TMP .. "/" .. name, tmp_dir = TMP .. "/" .. name .. "/in",
        logger = { info = function() end, dbg = function(...) out.debug[#out.debug + 1] = table.concat({ ... }, " ") end,
                   warn = function(...)
                       local parts = {}
                       for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
                       out.warnings[#out.warnings + 1] = table.concat(parts, " ")
                   end },
        schedule = function(_, fn) table.insert(tasks, fn) end,
        now = function() return 1700000000 end,
        canRun = function() return true end,
        flush = function() end,
        getDeviceId = function() return "dev1" end,
        spawn = function(fn) return { fn = fn } end,
        isDone = function(h)
            if not h.ran then h.ran = true; h.fn(); collectgarbage("restart") end
            return true
        end,
        kill = function() end,
        makeTransport = function() return memTransport() end,
        saveStatus = function(st) out.status = st end,
        onDone = function(_, run) out.run = run end,
        pack = false,
    }
    for k, v in pairs(deps) do d[k] = v end
    local e = Engine.new(d)
    function out.sync()
        Problems.reset()
        out.run, out.warnings, out.debug = nil, {}, {}
        e:request(name)
        while #tasks > 0 do table.remove(tasks, 1)() end
        return out.run
    end
    return e, out
end

local function logged(lines, text)
    for _, l in ipairs(lines) do
        if l:find(text, 1, true) then return true end
    end
    return false
end

do -- compressing a stream's changes fails: the sync fails before the network step
    for _, s in ipairs(ENGINE_STREAMS) do
        local deps = { zstd = { compressFile = function() return nil, "no space left" end } }
        for _, o in ipairs(ENGINE_STREAMS) do deps[o.id] = fakeStream(o == s and 3 or nil).dep end
        local made = false
        deps.makeTransport = function() made = true; return memTransport() end
        local _, out = streamEngine("engine-compress-" .. s.id, deps)
        local run = out.sync()
        check(run and run.error == "compressing " .. s.label .. ": no space left",
            s.id .. ": a compression failure fails the sync (" .. tostring(run and run.error) .. ")")
        check(not made, s.id .. ": and the network step doesn't start")
    end
end

do -- collecting a stream's changes fails: reported, and the sync carries on
    local deps = {}
    for _, s in ipairs(ENGINE_STREAMS) do deps[s.id] = fakeStream(1, { collect_fails = true }).dep end
    local transport = memTransport()
    deps.makeTransport = function() return transport end
    local _, out = streamEngine("engine-collect-fail", deps)
    local run = out.sync()
    check(run and not run.error, "a failed collect doesn't fail the sync (" .. tostring(run and run.error) .. ")")
    for _, s in ipairs(ENGINE_STREAMS) do
        check(Problems.has(s.collect), s.id .. ": the failed collect is reported (" .. s.collect .. ")")
        check(run and run[s.id .. "_uploaded"], s.id .. ": what was recorded before is still sent")
    end
end

do -- statistics that can't be recorded: the other streams still are
    for _, how in ipairs({ "markExported", "markClean" }) do
        local deps = {}
        for _, s in ipairs(ENGINE_STREAMS) do deps[s.id] = fakeStream(1).dep end
        local transport = memTransport()
        deps.makeTransport = function() return transport end
        deps.store = {
            export = function(_, o) S.writeFile(o.out_path, "x\n"); return { events = 1, books = 1, size = 2, fp = "f" } end,
            seenSegments = function() return {} end, badSegments = function() return {} end, recordBad = function() end,
            markExported = function() return 1 end, markClean = function() end,
        }
        deps.store[how] = function() error("state database is read-only") end
        local _, out = streamEngine("engine-stats-record", deps)
        local run = out.sync()
        check(run and not run.error and Problems.has("engine:record-upload"),
            how .. " raising is reported, and doesn't end the sync (" .. tostring(run and run.error) .. ")")
        for _, s in ipairs(ENGINE_STREAMS) do
            check(run and run[s.id .. "_uploaded"], s.id .. ": still recorded")
        end
    end
end

do -- the network step's time limit isn't fooled by the clock being set
    local now, up, killed = 1700000000, 0, 0
    local deps = { ann = fakeStream(1).dep, now = function() now = now + 86400; return now end,
                   uptime = function() return up end }
    local polls = 0
    deps.isDone = function(h)
        polls = polls + 1
        if polls < 3 then return false end
        if not h.ran then h.ran = true; h.fn(); collectgarbage("restart") end
        return true
    end
    deps.kill = function() killed = killed + 1 end
    local e, out = streamEngine("engine-clock", deps)
    local run = out.sync()
    check(run and not run.error and killed == 0, "the clock set a day on: not stopped (" .. tostring(run and run.error) .. ")")
    polls = 0
    deps.isDone = nil
    e.deps.isDone = function(h) up = up + 1000; return h.killed == true end
    e.deps.kill = function(h) h.killed = true; killed = killed + 1 end
    run = out.sync()
    check(killed == 1 and run and tostring(run.error):find("timed out", 1, true), "one that took too long is")
end

do -- after an unexpected error, the next sync waits for the old subprocess to end
    local ends, begun = nil, 0
    local e, out
    local deps = { ann = fakeStream(1).dep }
    deps.spawn = function() begun = begun + 1; return { n = begun } end
    deps.isDone = function(h)
        if h.n == 1 and not ends then
            if not e.stopping then error("unexpected") end
            return false
        end
        return true
    end
    deps.kill = function() end
    local tasks = {}
    deps.schedule = function(_, fn) table.insert(tasks, fn) end
    e, out = streamEngine("engine-stopping", deps)
    local function tick(n) for _ = 1, n do local t = table.remove(tasks, 1); if t then t() end end end
    e.deps.isDone = function(h) if not e.stopping and h.n == 1 and not ends then e.stopping = nil end; return h.n > 1 or ends or false end
    local step = e._poll
    e._poll = function() error("unexpected") end
    e:request("one")
    tick(40)
    check(begun == 1 and out.run and out.run.error and not e.running, "a sync that broke has ended")
    e._poll = step
    e:request("two")
    tick(40)
    check(begun == 1, "the next one waits")
    ends = true
    tick(40)
    check(begun == 2, "and starts once the subprocess is gone")
end

do -- once after an update, packs counted seen by mistake are imported again
    local transport = memTransport()
    transport.files["devices"], transport.files["devices/dev1"], transport.files["devices/dev2"] = true, true, true
    transport.files["devices/dev2/" .. AnnFormat.segmentName(9)] = Zstd.compress("anything\n") -- 1 to 8 are gone
    local ann = fakeStream(nil)
    local forgot, fails = {}, true
    local seen = { dev2 = { [AnnFormat.segmentName(9)] = {}, [AnnFormat.segmentName(3)] = {} } }
    local deps = { ann = ann.dep, makeTransport = function() return transport end }
    deps.store = {
        export = function() return nil end,
        seenSegments = function() return seen end,
        badSegments = function() return {} end,
        recordBad = function() end,
        markSeen = function() end,
        forgetSegments = function(_, by_device)
            if fails then error("state database is read-only") end
            forgot[#forgot + 1] = by_device
            for id, names in pairs(by_device) do for _, n in ipairs(names) do seen[id][n] = nil end end
        end,
    }
    local e, out = streamEngine("engine-recheck", deps)
    e.status.folders = { dev2 = { modified = "x", streams = { ann = true } } }
    out.sync()
    check(Problems.has("engine:recheck") and not e.status.packs_rechecked, "forgetting them fails: reported, and tried again")
    fails = false
    e.status.ann_last_full_list, e.status.last_full_list = nil, nil
    out.sync()
    check(#forgot == 1 and #forgot[1].dev2 == 1 and forgot[1].dev2[1] == AnnFormat.segmentName(9),
        "the pack above the gap is forgotten")
    check(ann.imported >= 1 and e.status.packs_rechecked, "and imported again")
    check(e.status.packs_again == nil, "nothing left to import again")
    check(not (e.status.folders and e.status.folders.dev2), "its folder isn't skipped by date meanwhile")
    e.status.ann_last_full_list, e.status.last_full_list = nil, nil
    out.sync()
    check(#forgot == 1, "once only")
end

do -- an upload that can't be recorded: reported, not counted, and not a failed sync
    local deps = {}
    for _, s in ipairs(ENGINE_STREAMS) do deps[s.id] = fakeStream(2, { record_fails = true }).dep end
    local transport = memTransport()
    deps.makeTransport = function() return transport end
    local _, out = streamEngine("engine-record-fail", deps)
    local run = out.sync()
    check(run and not run.error, "the sync itself succeeds (" .. tostring(run and run.error) .. ")")
    for _, s in ipairs(ENGINE_STREAMS) do
        check(Problems.has(s.record), s.id .. ": the upload not recorded is reported (" .. s.record .. ")")
        check(run and run[s.id .. "_uploaded"] == nil and run[s.id .. "_uploaded_records"] == 0,
            s.id .. ": and not counted as sent")
        check(logged(out.warnings, "state database is read-only"), s.id .. ": and the error is logged")
    end
    local sent = 0
    for p in pairs(transport.files) do
        if p:find("/dev1/", 1, true) and p:find("%.jsonl%.zst$") then sent = sent + 1 end
    end
    check(sent == 3, "the uploads themselves went to the server (" .. sent .. ")")
end

do -- an upload that fails: kept as the stream's error, and the status's
    local deps = {}
    for _, s in ipairs(ENGINE_STREAMS) do deps[s.id] = fakeStream(2).dep end
    deps.makeTransport = function()
        local t = memTransport()
        function t:put_new() return nil, "HTTP 507" end
        return t
    end
    local _, out = streamEngine("engine-upload-fail", deps)
    local run = out.sync()
    for _, s in ipairs(ENGINE_STREAMS) do
        local err = run and run[s.id .. "_upload_error"]
        check(type(err) == "string" and err ~= "", s.id .. ": the failed upload is kept (" .. tostring(err) .. ")")
        check(logged(out.warnings, s.upload),
            s.id .. ": and logged")
        check(run and run[s.id .. "_uploaded"] == nil, s.id .. ": nothing counted as sent")
    end
    check(out.status and out.status.last_error == run.ann_upload_error,
        "the status's last error is the first stream's (" .. tostring(out.status and out.status.last_error) .. ")")
end

do -- a stream's segment that comes in while that stream is off, or can't be unpacked
    for _, s in ipairs(ENGINE_STREAMS) do
        local f = fakeStream(nil)
        local e, out = streamEngine("engine-import-" .. s.id, { [s.id] = f.dep })
        local dir = TMP .. "/engine-import-" .. s.id
        S.mkdirp(dir)
        local function item(data)
            local path = dir .. "/" .. s.id .. "-0000000001.jsonl.zst"
            S.writeFile(path, data)
            return { stream = s.id, device = "dev2", name = s.id .. "-0000000001.jsonl.zst", size = #data, path = path }
        end
        local function newRun(on)
            local run = { qi = 1, timing = {}, segments_bad = 0, [s.id] = on }
            for _, k in ipairs({ "imported_records", "applied", "segments_imported" }) do run[s.id .. "_" .. k] = 0 end
            return run
        end

        local packed = assert(Zstd.compress('{"t":"h"}\n'))
        local off = newRun(false)
        local it = item(packed)
        check(e:_importOne(off, it) == nil, s.id .. ": a segment for a stream that's off doesn't fail the import")
        check(f.imported == 0 and off[s.id .. "_segments_imported"] == 0, s.id .. ": and isn't imported")
        check(logged(out.debug, s.off), s.id .. ": the skip is logged (" .. s.off .. ")")
        check(not out.bad, s.id .. ": nor recorded as bad, so a later sync with it on imports it")
        check(not S.readFile(it.path) and not S.readFile(it.path .. ".jsonl"), s.id .. ": its files are removed")

        local on = newRun(true)
        check(e:_importOne(on, item("not zstd")) == nil, s.id .. ": a segment that can't be unpacked doesn't fail the import")
        check(on.segments_bad == 1 and f.imported == 0, s.id .. ": it's counted as bad, not imported")
        local fmt = ({ ann = AnnFormat, book = BookFormat, id = IdFormat })[s.id]
        check(out.bad and out.bad[1] == "dev2" and out.bad[6] == fmt.BAD_VERSION,
            s.id .. ": and recorded as bad for this reader's version of the format")

        local good = newRun(true)
        e:_importOne(good, item(packed))
        check(f.imported == 1 and good[s.id .. "_segments_imported"] == 1 and good[s.id .. "_applied"] == 1,
            s.id .. ": a good one is imported and counted")
    end
end

-- Packs ------------------------------------------------------------------------------------
local Pack = require("concordance/sync/pack")
-- These cases were written around runs of 100: what they check is how runs
-- are found, not the threshold itself.
local PACK_MIN = Pack.MIN
Pack.MIN = 100
check(PACK_MIN <= 20, "a device's folder is packed once it holds 20 small segments")
local AnnFormat = require("concordance/ann/format")
local AnnStore = require("concordance/ann/store")
local BookFormat = require("concordance/book/format")
local BookStore = require("concordance/book/store")
local Zstd = require("concordance/core/zstd")


-- A pack leaves the database exactly as importing its segments does.
local function writeLines(path, lines) S.writeFile(path, table.concat(lines, "\n") .. "\n") end
local function buildPack(stream, paths, out)
    local b = Pack.builder(stream)
    for _, path in ipairs(paths) do b:add(assert(b:read(path))) end
    assert(b:write(out, "dev1", 1700000000))
    return b:count()
end
do
    math.randomseed(7)
    local md5s = { string.rep("a", 32), string.rep("b", 32), string.rep("c", 32) }
    local titles = { "One", "Two — Ünïcødé", "Three" }
    -- Statistics: the same readings again with other durations, book
    -- records with other last-opened times and titles.
    local paths = {}
    for i = 1, 12 do
        local books, events, used = {}, {}, {}
        for _ = 1, 6 do
            local m = math.random(#md5s)
            if not used[m] then
                used[m] = true
                books[#books + 1] = Codec.bookLine{ md5 = md5s[m], title = titles[m] .. (math.random(3) == 1 and " (ed.)" or ""),
                    authors = "A", series = "S" .. math.random(2), language = "en", pages = 100, last_open = 1000 + math.random(50) }
            end
            events[#events + 1] = Codec.eventLine(md5s[m], math.random(5), 2000 + math.random(10), math.random(60), 100 + math.random(2))
        end
        local lines = { Codec.headerLine("dev1", 1700000000 + i) }
        for _, l in ipairs(books) do lines[#lines + 1] = l end
        for _, l in ipairs(events) do lines[#lines + 1] = l end
        lines[#lines + 1] = Codec.trailerLine(#books, #events)
        paths[i] = TMP .. "/pk-seg-" .. i .. ".jsonl"
        writeLines(paths[i], lines)
    end
    local X, Y = device("PackSeq"), device("PackOne")
    for i, path in ipairs(paths) do assert(X.store:importSegment(path, "dev1", Codec.segmentName(i), nil, nil, 1)) end
    local pack = TMP .. "/pk-stats.jsonl"
    local n = buildPack("stats", paths, pack)
    check(n < 12 * 6, "the pack keeps one of each reading: " .. n)
    check(Codec.readSegment(pack), "the pack is a valid statistics file")
    assert(Y.store:importSegment(pack, "dev1", Codec.segmentName(13), nil, nil, 1))
    local function books(d)
        local out = {}
        local conn = S.SQ3.open(d.db)
        for r in conn:prepare("SELECT md5, title, authors, series, language, pages, last_open FROM book ORDER BY md5, title;"):rows() do
            out[#out + 1] = table.concat({ tostring(r[1]), tostring(r[2]), tostring(r[3]), tostring(r[4]),
                tostring(r[5]), tostring(r[6]), tostring(r[7]) }, "|")
        end
        conn:close()
        return table.concat(out, "\n")
    end
    check(X:dump() == Y:dump() and books(X) == books(Y) and X:totalsMatch() and Y:totalsMatch(),
        "statistics: the pack gives the same readings, books and totals as its segments")

    -- Book records: the newest of each book, not one per session; and with
    -- series and languages missing from some, still what the segments in
    -- turn leave: in a row only other devices use, and in a reader's own,
    -- last opened before, between or after them.
    local function bookCase(recs)
        local bpaths = {}
        for i, b in ipairs(recs) do
            bpaths[i] = TMP .. "/pk-book-" .. i .. ".jsonl"
            b.md5, b.authors, b.pages = md5s[1], "A", 100 + i
            writeLines(bpaths[i], { Codec.headerLine("dev1", 1700000000 + i), Codec.bookLine(b),
                Codec.eventLine(md5s[1], i, 3000 + i, 30, 100), Codec.trailerLine(1, 1) })
        end
        local bpack = TMP .. "/pk-books.jsonl"
        buildPack("stats", bpaths, bpack)
        local differ = 0
        for _, own_last in ipairs{ 0, 1000, 1015, 1035, 2000 } do -- 0: no row of its own
            local one, seq = device("BookOne"), device("BookSeq")
            if own_last > 0 then
                for _, d in ipairs{ one, seq } do
                    local conn = S.SQ3.open(d.db)
                    conn:exec("INSERT INTO book (title, authors, series, language, pages, last_open, md5) VALUES ('Own', 'Me', 'OwnS', 'ownl', 90, "
                        .. own_last .. ", '" .. md5s[1] .. "');")
                    conn:close()
                end
            end
            for i, path in ipairs(bpaths) do assert(seq.store:importSegment(path, "dev1", Codec.segmentName(i), nil, nil, 1)) end
            assert(one.store:importSegment(bpack, "dev1", Codec.segmentName(#recs + 1), nil, nil, 1))
            if books(one) ~= books(seq) or one:dump() ~= seq:dump() then differ = differ + 1 end
        end
        return Codec.readSegment(bpack).books, differ
    end
    local recs = {}
    for i = 1, 40 do recs[i] = { title = "T" .. i, series = "S" .. i, language = "en", last_open = 1000 + i } end
    local kept, differ = bookCase(recs)
    check(kept == 1 and differ == 0, "40 sessions with a book: one book record in the pack (got " .. kept .. ", " .. differ .. " differ)")
    recs = { { title = "T1", series = "S1", language = "de", last_open = 1010 }, { title = "T2", language = "en", last_open = 1020 },
             { title = "T3", series = "S3", last_open = 1030 }, { title = "T4", last_open = 1040 } }
    kept, differ = bookCase(recs)
    check(kept == 3 and differ == 0, "a series and a language only older ones have are kept (got " .. kept .. ", " .. differ .. " differ)")
    local most, differs = 0, 0
    for _ = 1, 25 do
        recs = {}
        for i = 1, 6 do
            recs[i] = { title = "T" .. math.random(2), series = math.random(2) == 1 and "S" .. math.random(3) or nil,
                        language = math.random(2) == 1 and "l" .. math.random(3) or nil, last_open = 1000 + i * 8 }
        end
        kept, differ = bookCase(recs)
        most, differs = math.max(most, kept), differs + differ
    end
    check(most <= 3 and differs == 0, "any mix: at most 3 a book, the same rows (most " .. most .. ", " .. differs .. " differ)")

    -- Annotations and book data: edits, deletions, ties.
    local function lwwCase(stream, fmt, Store, record, table_sql)
        local lpaths = {}
        for i = 1, 10 do
            local lines = { fmt.headerLine("dev1", 1700000000 + i) }
            local seen_books, recs = {}, {}
            for _ = 1, 5 do
                local m = math.random(#md5s)
                if not seen_books[m] then
                    seen_books[m] = true
                    lines[#lines + 1] = fmt.bookLine{ md5 = md5s[m], title = titles[m], authors = "A" }
                end
                recs[#recs + 1] = record(md5s[m])
            end
            local nb = #lines - 1
            for _, l in ipairs(recs) do lines[#lines + 1] = l end
            lines[#lines + 1] = fmt.trailerLine(nb, #recs)
            lpaths[i] = TMP .. "/pk-" .. stream .. "-" .. i .. ".jsonl"
            writeLines(lpaths[i], lines)
        end
        local s1 = Store.new{ sq3 = S.SQ3, state_path = TMP .. "/pk-" .. stream .. "-seq.sqlite3" }
        local s2 = Store.new{ sq3 = S.SQ3, state_path = TMP .. "/pk-" .. stream .. "-one.sqlite3" }
        for i, path in ipairs(lpaths) do assert(s1:importSegment(path, "dev1", "x" .. i, nil, nil, 1)) end
        local pack = TMP .. "/pk-" .. stream .. ".jsonl"
        local n = buildPack(stream, lpaths, pack)
        check(fmt.readSegment(pack), stream .. ": the pack is a valid file")
        assert(s2:importSegment(pack, "dev1", "pack", nil, nil, 1))
        local function dump(store)
            local conn = S.SQ3.open(store.state_path)
            local out = {}
            for r in conn:prepare(table_sql):rows() do
                local row = {}
                for i = 1, 8 do row[i] = tostring(r[i]) end
                out[#out + 1] = table.concat(row, "|")
            end
            conn:close()
            return table.concat(out, "\n")
        end
        check(n < 50 and dump(s1) == dump(s2), stream .. ": the pack (" .. n .. " records) gives the same merged state")
    end
    lwwCase("ann", AnnFormat, AnnStore, function(md5)
        local fields = math.random(3) > 1 and Codec.encode{ page = "/body/p[" .. math.random(9) .. "]", text = "t" .. math.random(3),
            datetime = "2026-01-01 00:00:00" } or nil
        return AnnFormat.recordLine{ md5 = md5, kind = "rolling", key = "k" .. math.random(4), updated = 10 + math.random(3),
            device = "d" .. math.random(2), fields_json = fields }
    end, "SELECT md5, kind, key, updated, device, deleted, hash, fields FROM ann_merged ORDER BY md5, kind, key;")
    lwwCase("book", BookFormat, BookStore, function(md5)
        local props = { "status", "rating", "note" }
        local values = { status = '"complete"', rating = tostring(math.random(5)), note = '"n' .. math.random(3) .. '"' }
        local prop = props[math.random(3)]
        return BookFormat.recordLine{ md5 = md5, prop = prop, updated = 10 + math.random(3), device = "d" .. math.random(2),
            value_json = math.random(4) > 1 and values[prop] or nil }
    end, "SELECT md5, prop, updated, device, deleted, hash, value, md5 FROM book_merged ORDER BY md5, prop;")
end

-- The network step: packing this device's segments.
do
    local tmp = TMP .. "/packjob"
    S.mkdirp(tmp)
    local meta = TMP .. "/pack-meta.json"
    S.writeFile(meta, "{}")
    local t = memTransport()
    t.files["devices"] = true
    t.files["devices/dev1"] = true
    t.files["devices/dev2"] = true
    local function seg(i)
        local lines = { Codec.headerLine("dev1", 1700000000 + i),
            Codec.bookLine{ md5 = string.rep("a", 32), title = "T", authors = "A", pages = 10, last_open = i },
            Codec.eventLine(string.rep("a", 32), i % 7, 3000 + i, 30, 10), Codec.trailerLine(1, 1) }
        return assert(Zstd.compress(table.concat(lines, "\n") .. "\n"))
    end
    for i = 1, 120 do t.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    local own_seen = {}
    for i = 1, 120 do own_seen[Codec.segmentName(i)] = { size = 1 } end
    local function run(pack, extra)
        local params = { device_id = "dev1", meta_path = meta, seen = { dev1 = own_seen }, tmp_dir = tmp, full_list = true,
                         pack = pack or {} }
        params.pack.caps = params.pack.caps or { stats = 20000 }
        for k, v in pairs(extra or {}) do params[k] = v end
        return NetJob.run(params, t)
    end
    local PNAME = Codec.segmentName(121)

    local r = run()
    check(r.ok and #r.packed == 1 and r.packed[1].name == PNAME and r.packed[1].first == 1 and r.packed[1].last == 120,
        "120 small segments packed into the next segment, " .. PNAME)
    check(t.files["devices/dev1/" .. Codec.segmentName(1)] and t.files["devices/dev1/" .. Codec.segmentName(120)],
        "the segments stay for now")
    local plain = tmp .. "/check.jsonl"
    S.writeFile(tmp .. "/check.zst", t.files["devices/dev1/" .. PNAME])
    assert(Zstd.decompressFile(tmp .. "/check.zst", plain))
    local h = Codec.readSegment(plain)
    check(h and h.events == 120 and h.device == "dev1", "the pack, an ordinary segment, holds every segment's readings")
    own_seen[PNAME] = { size = 1 }

    -- Readers: nothing special. A reader that had segments 1 to 120 gets
    -- the next one, the pack, as it would any segment.
    local all = {}
    for i = 1, 120 do all[Codec.segmentName(i)] = { size = 1 } end
    r = NetJob.run({ device_id = "dev2", meta_path = meta, seen = { dev1 = all }, tmp_dir = tmp }, t)
    check(#r.downloads == 1 and r.downloads[1].name == PNAME, "a reader that had them gets the pack by probing")

    -- Not packed again; nothing deleted before its time.
    r = run{ after = { stats = 120 } }
    check(#r.packed == 0 and not next(r.deleted), "the next day: nothing new to pack, nothing deleted yet")
    -- A week later: the segments go, if the pack (or a later one holding it) is there.
    local entry = { stream = "stats", name = PNAME, first = 1, last = 120, holders = { PNAME } }
    local missing = { stream = "stats", name = Codec.segmentName(999), first = 1, last = 120, holders = { Codec.segmentName(999) } }
    r = run{ after = { stats = 120 }, delete = { missing } }
    check(not next(r.deleted) and r.left[missing.name] == 120 and t.files["devices/dev1/" .. Codec.segmentName(1)],
        "a pack that isn't there: its segments are kept")
    r = run{ after = { stats = 120 }, delete = { entry } }
    check(r.deleted[PNAME] == 120 and r.left[PNAME] == 0 and not t.files["devices/dev1/" .. Codec.segmentName(1)]
        and not t.files["devices/dev1/" .. Codec.segmentName(120)] and t.files["devices/dev1/" .. PNAME],
        "then deleted, the pack kept")

    -- Numbers once used are never used again, though their segments are gone.
    local pending = TMP .. "/pack-pending.zst"
    S.writeFile(pending, "x")
    r = run({ after = { stats = 120 } }, { pending = { path = pending, size = 1 } })
    check(r.uploaded and r.uploaded.name == Codec.segmentName(122), "after a listing: the next upload is 122")
    r = NetJob.run({ device_id = "dev1", meta_path = meta, tmp_dir = tmp, pending = { path = pending, size = 1 },
                     seen = { dev1 = { [PNAME] = { size = 1 } } } }, t)
    check(r.uploaded and r.uploaded.name == Codec.segmentName(123),
        "without a listing, knowing only the pack: past it, not 1 (got " .. tostring(r.uploaded and r.uploaded.name) .. ")")
    -- A new reader, after the deletion: its first sync is a full listing.
    r = NetJob.run({ device_id = "dev2", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true }, t)
    local got = {}
    for _, d in ipairs(r.downloads) do got[d.name] = true end
    check(got[PNAME] and got[Codec.segmentName(122)] and got[Codec.segmentName(123)] and #r.downloads == 3,
        "a new reader gets the pack and what came after")

    -- Too few small segments: no pack. Big ones are left out.
    local u = memTransport()
    u.files["devices"] = true
    u.files["devices/dev1"] = true
    for i = 1, 99 do u.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 20000 } } }, u)
    check(#r.packed == 0, "99 small segments: not packed yet")
    u.files["devices/dev1/" .. Codec.segmentName(1)] = u.files["devices/dev1/" .. Codec.segmentName(1)] .. string.rep("x", Pack.SMALL)
    for i = 100, 101 do u.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 20000 } } }, u)
    check(#r.packed == 1 and r.packed[1].first == 2 and r.packed[1].last == 101 and r.packed[1].name == Codec.segmentName(102),
        "a big first segment is left as it is")
    -- The cap: a pack holds no more records than one import.
    local v = memTransport()
    v.files["devices"] = true
    v.files["devices/dev1"] = true
    for i = 1, 150 do v.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 110 } } }, v)
    check(#r.packed == 1 and r.packed[1].last == 110 and r.packed[1].name == Codec.segmentName(151),
        "packs stop at the cap: " .. tostring(r.packed[1] and r.packed[1].last))

    -- Above the numbers this device is known to have used (seen is empty
    -- here), a short run ended by a big segment is left, and packing goes on
    -- past it. (Known ones are packed: see "Short runs" below.)
    local w = memTransport()
    w.files["devices"] = true
    w.files["devices/dev1"] = true
    for i = 1, 160 do w.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    w.files["devices/dev1/" .. Codec.segmentName(50)] = seg(50) .. string.rep("x", Pack.SMALL)
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 20000 } } }, w)
    check(#r.packed == 1 and r.packed[1].first == 51 and r.packed[1].last == 160,
        "49 small, a big one, then 110 small: the 110 are packed (got "
        .. tostring(r.packed[1] and r.packed[1].first) .. "-" .. tostring(r.packed[1] and r.packed[1].last) .. ")")
    -- Numbers 1 to n, as this device has seen them of its own.
    local function ownSeen(n)
        local set = {}
        for i = 1, n do set[Codec.segmentName(i)] = { size = 1 } end
        return { dev1 = set }
    end
    -- Without knowing it used that number, a gap ends a run, as before.
    w.files["devices/dev1/" .. Codec.segmentName(50)] = nil
    w.files["devices/dev1/" .. Codec.segmentName(161)] = nil -- the pack just made
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 20000 } } }, w)
    check(#r.packed == 1 and r.packed[1].first == 51 and r.packed[1].last == 160,
        "a gap above the numbers this device has used ends a run")
    check(r.packed[1] and Codec.segmentSeq(r.packed[1].name) > 160,
        "the pack goes after its own range, not into the gap (got " .. tostring(r.packed[1] and r.packed[1].name) .. ")")
    if r.packed[1] then w.files["devices/dev1/" .. r.packed[1].name] = nil end
    -- A gap at a number it has used doesn't: the run carries on past it.
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = ownSeen(160), tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 20000 } } }, w)
    check(#r.packed == 1 and r.packed[1].first == 1 and r.packed[1].last == 160,
        "a run carries on past a gap (got " .. tostring(r.packed[1] and r.packed[1].first) .. "-"
        .. tostring(r.packed[1] and r.packed[1].last) .. ")")
    if r.packed[1] then
        S.writeFile(tmp .. "/gap.zst", w.files["devices/dev1/" .. r.packed[1].name])
        assert(Zstd.decompressFile(tmp .. "/gap.zst", tmp .. "/gap.jsonl"))
        local gh = Codec.readSegment(tmp .. "/gap.jsonl")
        check(gh and gh.events == 159, "the pack holds the 159 segments there (got " .. tostring(gh and gh.events) .. ")")
    end

    -- A short run, a gap, then more: one pack over the gap, nothing
    -- stranded before it. Its segments are deleted around the gap later.
    local g = memTransport()
    g.files["devices"] = true
    g.files["devices/dev1"] = true
    g.files["devices/dev1/" .. Codec.segmentName(1)] = seg(1) .. string.rep("x", Pack.SMALL)
    for i = 2, 110 do
        if i ~= 10 then g.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    end
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = ownSeen(110), tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 20000 } } }, g)
    check(#r.packed == 1 and r.packed[1].first == 2 and r.packed[1].last == 110 and r.packed[1].name == Codec.segmentName(111),
        "8 small, a gap, then 100: all 108 packed (got " .. tostring(r.packed[1] and r.packed[1].first) .. "-"
        .. tostring(r.packed[1] and r.packed[1].last) .. ")")
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = ownSeen(111), tmp_dir = tmp, full_list = true,
                     pack = { after = { stats = 110 }, caps = { stats = 20000 },
                              delete = { { stream = "stats", name = Codec.segmentName(111), first = 2, last = 110 } } } }, g)
    local kept = 0
    for i = 2, 110 do if g.files["devices/dev1/" .. Codec.segmentName(i)] then kept = kept + 1 end end
    check(r.deleted[Codec.segmentName(111)] == 108 and r.left[Codec.segmentName(111)] == 0 and kept == 0
        and g.files["devices/dev1/" .. Codec.segmentName(1)] and g.files["devices/dev1/" .. Codec.segmentName(111)],
        "a week later its 108 segments are deleted, the gap skipped; the big first one and the pack kept")

    -- Fewer than 100 segments, though their range spans 100 or more: not yet.
    local sparse = memTransport()
    sparse.files["devices"] = true
    sparse.files["devices/dev1"] = true
    for i = 1, 120 do
        if i % 5 ~= 0 then sparse.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    end
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = ownSeen(120), tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 20000 } } }, sparse)
    check(#r.packed == 0, "96 segments over 120 numbers: not packed yet")

    -- A stray segment far past the numbers used: the run stops at the gap
    -- before it, so the pack is the next number and takes in nothing
    -- this device will upload later.
    local stray = memTransport()
    stray.files["devices"] = true
    stray.files["devices/dev1"] = true
    for i = 1, 105 do stray.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    stray.files["devices/dev1/" .. Codec.segmentName(900)] = seg(900)
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = ownSeen(105), tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 20000 } } }, stray)
    check(#r.packed == 1 and r.packed[1].first == 1 and r.packed[1].last == 105 and r.packed[1].name == Codec.segmentName(106),
        "a stray far out: 1-105 packed as 106, the gap to it not crossed (got " .. tostring(r.packed[1] and r.packed[1].last)
        .. " as " .. tostring(r.packed[1] and r.packed[1].name) .. ")")

    -- The last run, still short, waits for more.
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     pack = { after = { stats = 160 }, caps = { stats = 20000 } } }, w)
    check(#r.packed == 0, "after the pack, the run is short and the newest: no pack yet")

    -- Busy segments: the cap is reached before 100 of them. The pack is
    -- made anyway, and the next one starts where it ends.
    local x = memTransport()
    x.files["devices"] = true
    x.files["devices/dev1"] = true
    for i = 1, 120 do x.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     pack = { caps = { stats = 40 } } }, x)
    check(#r.packed == 1 and r.packed[1].first == 1 and r.packed[1].last == 40,
        "a full pack of 40 is made, though fewer than 100 (got " .. tostring(r.packed[1] and r.packed[1].last) .. ")")
    -- 41 to 121 (the pack) is too short to look at yet; once 100 have built
    -- up, the next 40 are packed.
    local pack2 = { device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                    pack = { after = { stats = 40 }, caps = { stats = 40 } } }
    r = NetJob.run(pack2, x)
    check(#r.packed == 0, "the rest waits for 100 to build up")
    for i = 122, 140 do x.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    r = NetJob.run(pack2, x)
    check(#r.packed == 1 and r.packed[1].first == 41 and r.packed[1].last == 80,
        "then the next 40 (got " .. tostring(r.packed[1] and r.packed[1].first) .. "-"
        .. tostring(r.packed[1] and r.packed[1].last) .. ")")

    -- A segment uploaded in the same sync as a pack is made (after the
    -- listing) goes into it. Left out, it sat between the pack's range and
    -- the pack, and every later run stopped at the pack after it: never packed.
    local y = memTransport()
    y.files["devices"] = true
    y.files["devices/dev1"] = true
    for i = 1, 120 do y.files["devices/dev1/" .. Codec.segmentName(i)] = seg(i) end
    local up = TMP .. "/pack-upload.zst"
    local up_data = seg(121)
    S.writeFile(up, up_data)
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true,
                     pending = { path = up, size = #up_data }, pack = { caps = { stats = 20000 } } }, y)
    check(r.uploaded and r.uploaded.name == Codec.segmentName(121), "uploaded as 121")
    check(#r.packed == 1 and r.packed[1].first == 1 and r.packed[1].last == 121 and r.packed[1].name == Codec.segmentName(122),
        "the pack made in the same sync holds it (got " .. tostring(r.packed[1] and r.packed[1].first) .. "-"
        .. tostring(r.packed[1] and r.packed[1].last) .. ")")
    S.writeFile(tmp .. "/same.zst", y.files["devices/dev1/" .. Codec.segmentName(122)])
    assert(Zstd.decompressFile(tmp .. "/same.zst", tmp .. "/same.jsonl"))
    local sh = Codec.readSegment(tmp .. "/same.jsonl")
    check(sh and sh.events == 121, "with its reading (got " .. tostring(sh and sh.events) .. ")")
    os.remove(up)
end
-- Short runs: one that a big segment or a pack ends never grows, so it's
-- packed however short; the newest waits for Pack.MIN, unless a pack made in
-- the same step ends it. kinds: a letter a segment, "s" small, "B" big.
do
    Pack.MIN = 20
    local tmp = TMP .. "/shortruns"
    S.mkdirp(tmp)
    local function case(kinds)
        local c = { t = memTransport(), top = 0, status = {}, cap = 20000 }
        c.t.files["devices"] = true
        c.t.files["devices/dev1"] = true
        function c:add(more)
            for kind in more:gmatch(".") do
                self.top = self.top + 1
                local i = self.top
                self.t.files["devices/dev1/" .. Codec.segmentName(i)] = assert(Zstd.compress(table.concat({
                    Codec.headerLine("dev1", 1700000000 + i),
                    Codec.bookLine{ md5 = string.rep("a", 32), title = "T", authors = "A", pages = 900, last_open = i },
                    Codec.eventLine(string.rep("a", 32), i, 5000 + i, 30, 900), Codec.trailerLine(1, 1) }, "\n") .. "\n"))
                    .. (kind == "B" and string.rep("x", Pack.SMALL) or "")
            end
        end
        -- A full listing's packing: "first-last>number ..." of the packs made.
        function c:pack(used)
            local after, known = 0, {}
            for name, p in pairs(self.status) do
                after = math.max(after, p.last)
                known[#known + 1] = { name = name, first = p.first, last = p.last, tier = p.tier, n = p.n }
            end
            local result = { packed = {}, deleted = {}, left = {}, segment_errors = {} }
            NetJob.pack({ device_id = "dev1", tmp_dir = tmp, pack = { after = { stats = after }, packs = { stats = known },
                    caps = { stats = self.cap }, zstd = Zstd } }, self.t, result,
                { { id = "stats", def = NetJob.STREAMS.stats } }, self.t:list("devices/dev1"), function() end,
                function() return used or self.top end)
            local out = {}
            for _, p in ipairs(result.packed) do
                self.status[p.name] = { first = p.first, last = p.last, tier = p.tier, n = p.n }
                local seq = Codec.segmentSeq(p.name)
                self.top = math.max(self.top, seq)
                out[#out + 1] = p.first .. "-" .. p.last .. ">" .. seq
            end
            return table.concat(out, " ")
        end
        c:add(kinds)
        return c
    end
    local function is(got, want, msg) check(got == want, msg .. " (got '" .. got .. "')") end
    local s = string.rep

    is(case(s("s", 19)):pack(), "", "19 small segments wait for more")
    is(case(s("s", 19) .. "B"):pack(), "1-19>21", "19 small, then a big one: packed")
    is(case("sB"):pack(), "", "one small segment before a big one: nothing to gain")
    is(case("ssBsBss"):pack(), "1-2>8 6-7>9", "short runs between big ones, and the newest, in one step; a lone one left")
    is(case(s("s", 30) .. "B" .. s("s", 10)):pack(), "1-30>42 32-41>43",
        "a pack ends the newest run: packed with it, not stranded")
    is(case(s("s", 19) .. "B"):pack(5), "", "above the numbers this device has used: left")

    -- Packing the newest run mustn't start a tiny pack every day.
    local c = case(s("s", 19) .. "B" .. s("s", 10))
    is(c:pack(), "1-19>31 21-30>32", "19 small, a big one, 10 small: both runs packed")
    local days = {}
    for _ = 1, 7 do
        c:add("sss")
        days[#days + 1] = c:pack()
    end
    is(table.concat(days, "|"), "||||||33-53>54", "then 3 a day: no pack till 20 have built up")

    -- What a full pack leaves is packed too, though fewer than 20.
    c = case(s("s", 25))
    c.cap = 20
    is(c:pack(), "1-20>26 21-25>27", "the 5 a full pack leaves go into another")

    -- A download fails part way: what's left behind the pack is packed at
    -- the next listing, with what was uploaded since.
    c = case(s("s", 30))
    local get, fail = c.t.get, true
    c.t.get = function(self, path, ...)
        if fail and path:find(Codec.segmentName(25), 1, true) then return nil, "timeout" end
        return get(self, path, ...)
    end
    is(c:pack(), "1-24>31", "a failed download: what came before is packed")
    fail = false
    c:add("sss")
    is(c:pack(), "25-30>35 32-34>36", "the rest the next time")
    c:add("sss")
    is(c:pack(), "", "and then the newest run waits again")

    -- Tiers stop at packs too full to fit together. With MIN 3 and a cap
    -- of 5, two packs of 3 don't fit in one; with 6 they do.
    Pack.MIN = 3
    local function tiersMade(cap, forget)
        local d = case("")
        d.cap = cap
        local made = {}
        for _ = 1, 12 do
            d:add("sss")
            d:pack()
            if forget then for _, p in pairs(d.status) do if p.tier == 1 then p.n = nil end end end
        end
        for _, p in pairs(d.status) do made[p.tier] = (made[p.tier] or 0) + 1 end
        local out = {}
        for tier = 1, 9 do out[tier] = made[tier] or 0 end
        return table.concat(out, " ")
    end
    is(tiersMade(5), "12 0 0 0 0 0 0 0 0", "full packs aren't copied from tier to tier")
    is(tiersMade(1000), "12 4 1 0 0 0 0 0 0", "ones that fit still go into the next tiers")
    -- Packs made before the record count was kept are copied once: the
    -- copies' counts are known.
    is(tiersMade(5, true), "12 12 0 0 0 0 0 0 0", "packs of unknown size go up one tier at most")
    S.rmrf(tmp)
end

-- Tiers: packs aren't taken into the next pack; enough of a tier make one
-- of the next. With MIN 3: packs of 3 segments, 3 of those make one of
-- tier 2, 3 of those one of tier 3. Every reading stays somewhere, and
-- no file is in a range that doesn't hold it.
local function tiers(label, rounds, perRound)
    Pack.MIN = 3
    local tmp = TMP .. "/tiers"
    S.mkdirp(tmp)
    local t = memTransport()
    t.files["devices"] = true
    t.files["devices/dev1"] = true
    local status = {} -- name -> { stream, first, last, tier }, as the engine keeps it
    local next_seq, events = 1, {}
    local function upload()
        local i = next_seq
        while t.files["devices/dev1/" .. Codec.segmentName(i)] do i = i + 1 end
        local key = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa|" .. i .. "|" .. (5000 + i)
        events[key] = true
        t.files["devices/dev1/" .. Codec.segmentName(i)] = assert(Zstd.compress(table.concat({
            Codec.headerLine("dev1", 1700000000 + i),
            Codec.bookLine{ md5 = string.rep("a", 32), title = "T", authors = "A", pages = 900, last_open = i },
            Codec.eventLine(string.rep("a", 32), i, 5000 + i, 30, 900), Codec.trailerLine(1, 1) }, "\n") .. "\n"))
        next_seq = i + 1
        return i
    end
    local top = 0
    local function packRound()
        local after, known = 0, {}
        for name, p in pairs(status) do
            if p.last > after then after = p.last end
            known[#known + 1] = { name = name, first = p.first, last = p.last, tier = p.tier }
        end
        local result = { packed = {}, deleted = {}, left = {}, segment_errors = {} }
        NetJob.pack({ device_id = "dev1", tmp_dir = tmp, pack = { after = { stats = after }, packs = { stats = known },
                caps = { stats = 100000 }, zstd = Zstd } }, t, result,
            { { id = "stats", def = NetJob.STREAMS.stats } }, t:list("devices/dev1"), function() end,
            function()
                for p in pairs(t.files) do
                    local n = Codec.segmentSeq(p:match("[^/]+$"))
                    if n and n > top then top = n end
                end
                return top
            end)
        for _, p in ipairs(result.packed) do
            status[p.name] = { stream = "stats", first = p.first, last = p.last, tier = p.tier }
        end
        return result
    end
    local tiers_seen, errors = {}, 0
    for round = 1, rounds do
        for _ = 1, perRound(round) do upload() end
        local r = packRound()
        errors = errors + #r.segment_errors
        for _, p in ipairs(r.packed) do tiers_seen[p.tier] = (tiers_seen[p.tier] or 0) + 1 end
    end
    check(errors == 0, label .. ": packing in tiers without errors")

    -- A pack never takes in one of its own tier or higher.
    local seq_of = {}
    for name, p in pairs(status) do seq_of[name] = Codec.segmentSeq(name) end
    local by_seq = {}
    for name, p in pairs(status) do by_seq[seq_of[name]] = p end
    local mixed = 0
    for name, p in pairs(status) do
        for n = p.first, p.last do
            local inner = by_seq[n]
            if inner and inner.tier >= p.tier then mixed = mixed + 1 end
        end
    end
    check(mixed == 0, label .. ": no pack holds one of its own tier or higher: " .. mixed)

    -- Every reading is in a file that no other file's range holds: the
    -- tops, and what isn't packed yet.
    local held = {}
    for name, p in pairs(status) do
        for n = p.first, p.last do held[n] = true end
    end
    local found = {}
    for path, data in pairs(t.files) do
        local name = path:match("^devices/dev1/(.+)$")
        local n = name and Codec.segmentSeq(name)
        if n and not held[n] then
            local plain = tmp .. "/check.jsonl"
            S.writeFile(plain, assert(Zstd.decompress(data)))
            assert(Codec.readSegment(plain, { event = function(e) found[e.md5 .. "|" .. e.page .. "|" .. e.start] = true end }))
        end
    end
    local missing = 0
    for k in pairs(events) do if not found[k] then missing = missing + 1 end end
    check(missing == 0, label .. ": every reading in a file at the top: " .. missing .. " missing of " .. (function() local c = 0 for _ in pairs(events) do c = c + 1 end return c end)())

    S.rmrf(tmp)
    return tiers_seen
end
local seen = tiers("3 a round", 30, function() return 3 end)
check((seen[1] or 0) >= 27 and (seen[2] or 0) >= 9 and (seen[3] or 0) >= 3,
    string.format("3 a round: packs of tiers 1, 2 and 3: %d, %d, %d", seen[1] or 0, seen[2] or 0, seen[3] or 0))
math.randomseed(11)
seen = tiers("1 to 5 a round", 60, function() return math.random(1, 5) end)
check((seen[2] or 0) >= 3, string.format("1 to 5 a round: packs of tiers 1, 2 and 3: %d, %d, %d", seen[1] or 0, seen[2] or 0, seen[3] or 0))
Pack.MIN = PACK_MIN

-- Packs of packs hold what their ranges say, so a reader stopped part way
-- through a first sync misses nothing; and what earlier versions made is
-- read right.
do
    Pack.MIN = 3
    local tmp = TMP .. "/ranges"
    S.mkdirp(tmp)
    local A32 = string.rep("a", 32)
    local meta = tmp .. "/meta.json"
    S.writeFile(meta, "{}")
    local function path(i) return "devices/dev1/" .. Codec.segmentName(i) end
    --- A segment with these readings (numbers).
    local function segment(readings)
        local lines = { Codec.headerLine("dev1", 1700000000),
            Codec.bookLine{ md5 = A32, title = "T", authors = "A", pages = 9000, last_open = 1 } }
        for _, i in ipairs(readings) do lines[#lines + 1] = Codec.eventLine(A32, i, 5000 + i, 30, 9000) end
        lines[#lines + 1] = Codec.trailerLine(1, #readings)
        return assert(Zstd.compress(table.concat(lines, "\n") .. "\n"))
    end
    local function readings(data, into)
        S.writeFile(tmp .. "/r.jsonl", assert(Zstd.decompress(data)))
        assert(Codec.readSegment(tmp .. "/r.jsonl", { event = function(e) into[e.page] = true end }))
    end
    local function newServer()
        local t = memTransport()
        t.files["devices"], t.files["devices/dev1"] = true, true
        return t
    end
    --- A packing device: status and top as the engine keeps them.
    local function writer(t, cap)
        local w = { t = t, status = {}, top = 0, gets = 0 }
        function w:add(n)
            for _ = 1, n do
                self.top = self.top + 1
                t.files[path(self.top)] = segment({ self.top })
            end
        end
        function w:pack(forget)
            local after, known, delete = 0, {}, {}
            for name, p in pairs(self.status) do
                after = math.max(after, p.last)
                known[#known + 1] = { name = name, first = p.first, last = p.last, tier = p.tier, n = not forget and p.n or nil }
            end
            local r = { packed = {}, deleted = {}, left = {}, segment_errors = {} }
            local get = t.get
            t.get = function(...) self.gets = self.gets + 1; return get(...) end
            NetJob.pack({ device_id = "dev1", tmp_dir = tmp, pack = { after = { stats = after }, packs = { stats = known },
                    delete = delete, caps = { stats = cap }, zstd = Zstd } }, t, r,
                { { id = "stats", def = NetJob.STREAMS.stats } }, t:list("devices/dev1"), function() end,
                function() return self.top end)
            t.get = get
            for _, p in ipairs(r.packed) do
                self.status[p.name] = p
                self.top = math.max(self.top, Codec.segmentSeq(p.name))
            end
            for _, p in ipairs(r.pack_records) do self.status[p.name].n = p.n end
            return #r.packed
        end
        return w
    end
    --- What a new device has after a first sync stopped after `cut`
    -- downloads and a few more syncs; seen and extra as the engine keeps them.
    local function reader(t, cut, seen, have, recheck)
        seen, have = seen or { dev1 = {} }, have or {}
        local get = t.get
        for sync = 1, 3 do
            local n = 0
            t.get = function(self, p, lp)
                if p:find("seg%-") then
                    n = n + 1
                    if sync == 1 and n > cut then return nil, "timeout" end
                end
                return get(self, p, lp)
            end
            local r = NetJob.run({ device_id = "dev2", meta_path = meta, seen = seen, tmp_dir = tmp, full_list = true,
                                   recheck_packs = recheck }, t)
            t.get = get
            if recheck then
                check(r.packs_rechecked, "packs looked at again")
                for id, names in pairs(r.forget or {}) do
                    for _, name in ipairs(names) do seen[id][name] = nil end
                end
                recheck = nil
            end
            for _, d in ipairs(r.downloads) do
                readings(S.readFile(d.path), have)
                seen.dev1[d.name] = { size = d.size }
                for _, c in ipairs(d.covers or {}) do seen.dev1[c.name] = { size = c.size } end
            end
            for _, c in ipairs(r.covered_seen or {}) do seen.dev1[c.name] = { size = c.size } end
        end
        return have, seen
    end
    local function all(t)
        local want = {}
        for p, data in pairs(t.files) do
            if type(data) == "string" and Codec.segmentSeq(p:match("[^/]+$")) then readings(data, want) end
        end
        return want
    end
    local function missing(want, have)
        local n = 0
        for i in pairs(want) do if not have[i] then n = n + 1 end end
        return n
    end

    -- 60 at once with room for 20 in a pack: packs 61, 62 and 63.
    local t = newServer()
    local w = writer(t, 20)
    w:add(60)
    w:pack()
    for _ = 1, 6 do w:add(3); w:pack() end
    local bad = 0
    for cut = 1, 8 do bad = bad + missing(all(t), (reader(t, cut))) end
    check(bad == 0, "a first sync stopped after any download: nothing missed later (" .. bad .. ")")

    -- Every range holds what it says, whatever the sizes; deleting the
    -- packed segments leaves every reading.
    math.randomseed(1223)
    local wrong, lost, higher = 0, 0, 0
    for _ = 1, 25 do
        t = newServer()
        w = writer(t, math.random(4, 30))
        for _ = 1, 12 do
            w:add(math.random(1, 12))
            w:pack(math.random(4) == 1)
        end
        for name, p in pairs(w.status) do
            if p.tier > 1 then higher = higher + 1 end
            local holds = {}
            readings(t.files["devices/dev1/" .. name], holds)
            for i = p.first, p.last do
                if t.files[path(i)] then
                    local these = {}
                    readings(t.files[path(i)], these)
                    if missing(these, holds) > 0 then wrong = wrong + 1 end
                end
            end
        end
        lost = lost + missing(all(t), (reader(t, math.random(1, 6))))
    end
    check(wrong == 0, "packs hold everything in their ranges (" .. wrong .. " don't)")
    check(lost == 0, "and readers miss nothing (" .. lost .. ")")
    check(higher > 10, "with packs of packs among them (" .. higher .. ")")

    -- A group too big for one pack isn't downloaded every day to find out.
    t = newServer()
    w = writer(t, 20)
    w:add(60)
    w:pack(true)
    w.gets = 0
    for name in pairs(w.status) do w.status[name].n = nil end
    w:pack()
    local first_time = w.gets
    w.gets = 0
    check(w:pack() == 0 and first_time > 0 and w.gets == 0, "a group too big for one pack: its size is remembered ("
        .. first_time .. ", then " .. w.gets .. " downloads)")

    -- Made by an earlier version: 64 is said to hold 1-61, but holds 61
    -- (1-20) only; 21-60 are in 62 and 63, which are in 65 and 66.
    local function old(deleted)
        local o = newServer()
        local function span(a, b) local out = {} for i = a, b do out[#out + 1] = i end return out end
        if not deleted then
            for i = 1, 60 do o.files[path(i)] = segment({ i }) end
        end
        for k, range in pairs({ [61] = { 1, 20 }, [62] = { 21, 40 }, [63] = { 41, 60 } }) do
            local data = segment(span(range[1], range[2]))
            if not deleted then
                o.files[path(k)] = data
                o.files["devices/dev1/" .. NetJob.markerName(Codec.segmentName(k), range[1], range[2])] = ""
            end
            o.files[path(k + 3)] = data
        end
        if not deleted then
            o.files["devices/dev1/" .. NetJob.markerName(Codec.segmentName(64), 1, 61)] = ""
            o.files["devices/dev1/" .. NetJob.markerName(Codec.segmentName(65), 62, 62)] = ""
            o.files["devices/dev1/" .. NetJob.markerName(Codec.segmentName(66), 63, 63)] = ""
        end
        return o
    end
    t = old()
    bad = 0
    for cut = 1, 4 do bad = bad + missing(all(t), (reader(t, cut))) end
    check(bad == 0, "packs an earlier version made: nothing missed (" .. bad .. ")")

    -- A device that counted them seen by mistake: put right once.
    for _, deleted in ipairs({ false, true }) do
        t = old(deleted)
        local seen, have = { dev1 = {} }, {}
        for i = 1, 66 do seen.dev1[Codec.segmentName(i)] = { size = t.files[path(i)] and #t.files[path(i)] } end
        for i = 1, 20 do have[i] = true end
        local what = deleted and "their segments deleted since" or "their segments still there"
        reader(t, 99, seen, have)
        check(missing(all(t), have) == 40, "40 missed before, " .. what)
        reader(t, 99, seen, have, true)
        check(missing(all(t), have) == 0, "found again once the packs are looked at again, " .. what)
    end
    -- A first sync's segments, before any gap, aren't fetched again.
    t = newServer()
    for i = 1, 5 do t.files[path(i)] = segment({ i }) end
    local seen5 = { dev1 = {} }
    for i = 1, 5 do seen5.dev1[Codec.segmentName(i)] = { size = #t.files[path(i)] } end
    local r5 = NetJob.run({ device_id = "dev2", meta_path = meta, seen = seen5, tmp_dir = tmp, full_list = true, recheck_packs = true }, t)
    check(r5.packs_rechecked and not r5.forget and #r5.downloads == 0, "nothing packed: nothing fetched again")

    -- Reading this device's own meta.json before an upload -----------------------------
    -- Restored from a backup: it knows 1-6; 7-20 were packed into 21 and
    -- deleted, and 22 came after.
    local pend = tmp .. "/pending.zst"
    S.writeFile(pend, "x")
    local seen6 = { dev1 = {} }
    for i = 1, 6 do seen6.dev1[Codec.segmentName(i)] = { size = 1 } end
    local function upload(extra, change)
        local u = newServer()
        for _, i in ipairs({ 1, 2, 3, 4, 5, 6, 21, 22 }) do u.files[path(i)] = "x" end
        u.files["devices/dev1/meta.json"] = '{"deviceName":"O","packed":{"stats":21}}'
        if change then change(u) end
        local params = { device_id = "dev1", meta_path = meta, seen = seen6, tmp_dir = tmp, pending = { path = pend, size = 1 } }
        for k, v in pairs(extra or {}) do params[k] = v end
        return NetJob.run(params, u), u
    end
    local n23 = Codec.segmentName(23)
    local function fail(u, op, what, code)
        local real = u[op]
        u[op] = function(self, p, ...)
            if p == what then return nil, code and "HTTP " .. code or "timeout", code end
            return real(self, p, ...)
        end
    end
    local r = upload({ full_list = true })
    check(r.uploaded and r.uploaded.name == n23, "restored, full listing: uploaded above its packs")
    r = upload()
    check(r.uploaded and r.uploaded.name == n23, "restored, ordinary sync: the same (" .. tostring(r.uploaded and r.uploaded.name) .. ")")
    r = upload({ full_list = true }, function(sv) fail(sv, "list", "devices/dev1") end)
    check(not r.uploaded and r.upload_error, "its own folder can't be listed: 22 is taken, so nothing uploaded")
    r = upload({ full_list = true }, function(sv)
        local list, failed = sv.list, false
        sv.list = function(self, p)
            if p == "devices/dev1" and not failed then failed = true; return nil, "timeout" end
            return list(self, p)
        end
    end)
    check(r.uploaded and r.uploaded.name == n23, "it fails once: the same (" .. tostring(r.uploaded and r.uploaded.name) .. ")")
    for _, code in ipairs({ 0, 500, 503 }) do
        for _, full in ipairs({ false, true }) do
            local u
            r, u = upload({ full_list = full, rewrite_meta = true }, function(sv)
                fail(sv, "get", "devices/dev1/meta.json", code ~= 0 and code or nil)
            end)
            check(not r.uploaded and r.upload_error and r.upload_error:find("meta.json", 1, true),
                "meta.json can't be read: nothing uploaded (" .. code .. ", " .. tostring(full) .. ")")
            check(u.files["devices/dev1/meta.json"]:find("21", 1, true) and not r.meta_written, "nor meta.json written over")
        end
    end
    r = upload(nil, function(u)
        for _, i in ipairs({ 21, 22 }) do u.files[path(i)] = nil end
        u.files["devices/dev1/meta.json"] = nil
    end)
    check(r.uploaded and r.uploaded.name == Codec.segmentName(7), "no meta.json (404): the next number")
    local u
    r, u = upload({ pending = false })
    local asked = false
    for _, l in ipairs(u.log) do if l == "get devices/dev1/meta.json" then asked = true end end
    check(not asked, "nothing to upload: meta.json isn't asked for")
    -- The next number is taken: the packs may be newer too.
    r = upload(nil, function(sv)
        sv.files[path(7)] = "x"
        sv.files["devices/dev1/meta.json"] = '{"packed":{}}'
        local put_new = sv.put_new
        sv.put_new = function(self, ...)
            sv.files["devices/dev1/meta.json"] = '{"packed":{"stats":30}}'
            return put_new(self, ...)
        end
    end)
    check(r.uploaded and r.uploaded.name == Codec.segmentName(31), "a number taken: its packs looked up again ("
        .. tostring(r.uploaded and r.uploaded.name) .. ")")
    -- Its meta.json is damaged: numbered from what's in the folder.
    for _, bad in ipairs({ "", '{"packed":{"sta', "[" }) do
        for _, full in ipairs({ false, true }) do
            local what = " (" .. bad .. ", " .. tostring(full) .. ")"
            r, u = upload({ full_list = full }, function(sv) sv.files["devices/dev1/meta.json"] = bad end)
            check(r.uploaded and r.uploaded.name == n23, "meta.json damaged: above what the folder holds" .. what)
            local got = Codec.decode(u.files["devices/dev1/meta.json"])
            check(r.meta_written and type(got) == "table" and type(got.packed) == "table" and (got.packed.stats or 0) >= 22,
                "and written again, with a number that's safe" .. what)
        end
    end
    r, u = upload(nil, function(sv)
        sv.files["devices/dev1/meta.json"] = "{"
        fail(sv, "list", "devices/dev1")
    end)
    check(not r.uploaded and r.upload_error and not r.meta_written and u.files["devices/dev1/meta.json"] == "{",
        "damaged, and the folder can't be listed: nothing uploaded or written")
    S.rmrf(tmp)
    Pack.MIN = PACK_MIN
end

-- A full listing skips segments a listed pack holds, by the markers beside
-- packs, and packs holding only what was imported.
do
    local tmp = TMP .. "/covered"
    S.mkdirp(tmp)
    local meta = tmp .. "/meta.json"
    S.writeFile(meta, Codec.encode{ deviceId = "dev2", deviceName = "", schema = Codec.VERSION, createdAt = 1 })
    local function file(i) return "x" .. i end -- contents don't matter: nothing is imported here
    local function seg(i) return "devices/dev1/" .. Codec.segmentName(i) end
    local function marker(n, first, last) return "devices/dev1/" .. NetJob.markerName(Codec.segmentName(n), first, last) end
    -- 1 to 25, the pack of them (26) with its marker, and 27 after it.
    local function server(with_marker)
        local t = memTransport()
        t.files["devices"] = true
        t.files["devices/dev1"] = true
        for i = 1, 27 do t.files[seg(i)] = file(i) end
        if with_marker ~= false then t.files[marker(26, 1, 25)] = "" end
        return t
    end
    local function names(r)
        local got = {}
        for _, d in ipairs(r.downloads) do got[#got + 1] = d.name end
        table.sort(got)
        return got
    end
    local function firstSync(t, extra)
        local params = { device_id = "dev2", meta_path = meta, seen = {}, tmp_dir = tmp, full_list = true }
        for k, v in pairs(extra or {}) do params[k] = v end
        return NetJob.run(params, t)
    end
    local function seenAll(from, to, also)
        local s = also or {}
        for i = from, to do s[Codec.segmentName(i)] = { size = #file(i) } end
        return { dev1 = s }
    end

    check(NetJob.markerName("seg-000026.jsonl.zst", 1, 25) == "seg-000026.jsonl.zst.holds-1-25", "a marker's name")
    check(not Codec.segmentSeq(NetJob.markerName("seg-000026.jsonl.zst", 1, 25)), "which isn't a segment's")

    local r = firstSync(server())
    local got = names(r)
    check(#got == 2 and got[1] == Codec.segmentName(26) and got[2] == Codec.segmentName(27),
        "the pack and what came after it, not the 25 it holds: " .. table.concat(got, ", "))
    local pack_dl
    for _, d in ipairs(r.downloads) do if d.name == Codec.segmentName(26) then pack_dl = d end end
    check(pack_dl and pack_dl.covers and #pack_dl.covers == 25 and pack_dl.covers[1].name == Codec.segmentName(1),
        "the pack's download lists the segments it holds, to count them seen once it's imported")
    check(not r.covered_seen, "nothing counted seen before the pack is imported")

    -- No marker (packed by an older version): everything, as before.
    check(#names(firstSync(server(false))) == 27, "no marker: all 27 downloaded")
    -- Markers that make no sense are left out.
    local t = server(false)
    t.files[marker(20, 1, 25)] = ""
    t.files[marker(26, 0, 3)] = ""
    t.files[marker(26, 9, 2)] = ""
    t.files["devices/dev1/seg-26.holds-1-25"] = ""
    t.files["devices/dev1/" .. Codec.segmentName(26) .. ".holds-x-25"] = ""
    check(#names(firstSync(t)) == 27, "nonsense markers: all 27 downloaded")
    -- The pack isn't there: the segments are.
    t = server()
    t.files[seg(26)] = nil
    check(#names(firstSync(t)) == 26, "the pack missing: its segments downloaded")
    -- The pack is known bad: the segments are.
    r = firstSync(server(), { bad = { dev1 = { [Codec.segmentName(26)] = { size = #file(26) } } } })
    check(#names(r) == 26, "the pack known bad: its segments downloaded (" .. #names(r) .. ")")
    -- The pack was imported before: the segments are seen now, nothing downloaded for them.
    r = firstSync(server(), { seen = { dev1 = { [Codec.segmentName(26)] = { size = #file(26) } } } })
    got = names(r)
    check(#got == 1 and got[1] == Codec.segmentName(27) and r.covered_seen and #r.covered_seen == 25,
        "the pack imported before: its segments counted seen, not downloaded")
    -- The pack went into a later pack (and is gone): that one holds them.
    t = server()
    t.files[seg(26)] = nil
    for i = 28, 29 do t.files[seg(i)] = file(i) end
    t.files[seg(30)] = file(30)
    t.files[marker(30, 26, 29)] = ""
    got = names(firstSync(t))
    check(#got == 1 and got[1] == Codec.segmentName(30), "a pack in a later pack: the later one holds both: " .. table.concat(got, ", "))
    -- Every segment the pack holds imported already: not the pack either.
    r = firstSync(server(), { seen = seenAll(1, 25) })
    got = names(r)
    check(#got == 1 and got[1] == Codec.segmentName(27) and r.covered_seen and #r.covered_seen == 1
        and r.covered_seen[1].name == Codec.segmentName(26), "a pack holding nothing new: counted seen, not downloaded")
    -- A pack in a later pack, both there, and everything the first holds
    -- imported one by one: neither pack downloaded.
    t = server()
    t.files[seg(30)] = file(30)
    t.files[marker(30, 26, 29)] = ""
    for i = 28, 29 do t.files[seg(i)] = file(i) end
    r = firstSync(t, { seen = seenAll(1, 25, seenAll(27, 29).dev1) })
    got = names(r)
    check(#got == 0 and r.covered_seen and #r.covered_seen == 2,
        "nested packs holding nothing new: neither downloaded (" .. table.concat(got, ", ") .. ")")
    -- All but one: the pack, for that one.
    local partly = seenAll(1, 25)
    partly.dev1[Codec.segmentName(7)] = nil
    r = firstSync(server(), { seen = partly })
    got = names(r)
    check(#got == 2 and got[1] == Codec.segmentName(26) and not r.covered_seen, "one segment not imported: the pack, instead of it")
    -- A gap in the range (a segment lost before packing): the pack is downloaded.
    t = server()
    t.files[seg(7)] = nil
    partly = seenAll(1, 25)
    partly.dev1[Codec.segmentName(7)] = nil
    check(#names(firstSync(t, { seen = partly })) == 2, "a gap in what the pack holds: the pack downloaded")
    -- The download budget runs out before the pack: the held segments
    -- aren't downloaded, and not counted seen either (the next sync gets the pack).
    r = firstSync(server(), { max_download_bytes = 0 })
    check(#r.downloads == 0 and r.remote_more and not r.covered_seen, "budget spent: nothing skipped is counted seen")
    S.rmrf(tmp)
end

-- The packing device puts a marker beside a pack, one beside a pack made
-- before markers were, and deletes it once none of the segments are left.
do
    local tmp = TMP .. "/markers"
    S.mkdirp(tmp)
    local t = memTransport()
    t.files["devices"] = true
    t.files["devices/dev1"] = true
    for i = 1, 26 do t.files["devices/dev1/" .. Codec.segmentName(i)] = "x" .. i end
    local function run(pack)
        local result = { packed = {}, deleted = {}, left = {}, segment_errors = {} }
        local listing = t:list("devices/dev1")
        NetJob.pack({ device_id = "dev1", tmp_dir = tmp, pack = pack }, t, result,
            { { id = "stats", def = NetJob.STREAMS.stats } }, listing, function() end, function() return 26 end)
        return result
    end
    local m = "devices/dev1/" .. NetJob.markerName(Codec.segmentName(26), 1, 25)
    local open = { { stream = "stats", name = Codec.segmentName(26), first = 1, last = 25 } }
    local r = run({ after = { stats = 25 }, open = open })
    check(t.files[m] == "" and #r.segment_errors == 0, "a marker put beside an open pack that had none")
    check(not io.open(tmp .. "/marker.empty"), "the empty file made for it is gone")
    r = run({ after = { stats = 25 }, open = open })
    local puts = 0
    for _, l in ipairs(t.log) do if l == "put " .. m then puts = puts + 1 end end
    check(puts == 1, "and not put again when it's there")
    r = run({ after = { stats = 25 }, open = open,
        delete = { { stream = "stats", name = Codec.segmentName(26), first = 1, last = 25, holders = { Codec.segmentName(26) } } } })
    check(r.left[Codec.segmentName(26)] == 0 and t.files[m] == nil, "deleted with the segments it names")
    S.rmrf(tmp)
end

-- Folder dates: unchanged folders are skipped by ordinary syncs.
do
    check(NetJob.parseHttpDate("Thu, 05 Nov 2026 21:31:52 GMT") == 1793914312
        and NetJob.parseHttpDate("Thu, 01 Jan 1970 00:00:10 GMT") == 10
        and NetJob.parseHttpDate("Sun, 29 Feb 2032 12:00:00 GMT") == 1961668800
        and NetJob.parseHttpDate("nonsense") == nil, "HTTP dates (GMT, leap years), nonsense refused")

    local tmp = TMP .. "/dates"
    S.mkdirp(tmp)
    local meta = TMP .. "/dates-meta.json"
    S.writeFile(meta, "{}")
    local t = memTransport()
    local dates = {}
    local list = t.list
    t.server_date = "Fri, 06 Nov 2026 10:00:00 GMT"
    function t:list(path)
        local out, e, c = list(self, path)
        if out then
            for _, x in ipairs(out) do if x.is_dir then x.modified = dates[path .. "/" .. x.name] end end
            out.server_date = self.server_date
        end
        return out, e, c
    end
    t.files["devices"] = true
    for _, id in ipairs({ "dev1", "dev2", "dev3" }) do
        t.files["devices/" .. id] = true
        dates["devices/" .. id] = "Fri, 06 Nov 2026 09:00:00 GMT"
    end
    t.files["devices/dev2/seg-0000000001.jsonl.zst"] = "a"
    t.files["devices/dev3/seg-0000000001.jsonl.zst"] = "b"
    local seen = { dev1 = { [Codec.segmentName(1)] = { size = 1 } }, dev2 = { [Codec.segmentName(1)] = { size = 1 } },
                   dev3 = { [Codec.segmentName(1)] = { size = 1 } } }
    local r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = seen, tmp_dir = tmp }, t)
    check(r.folders.dev2 and r.folders.dev2.reliable and r.folders.dev2.complete.stats
        and r.folders.dev2.modified == dates["devices/dev2"], "folders gone through, with their dates")
    local folders = {}
    for id, f in pairs(r.folders) do folders[id] = { modified = f.modified, streams = f.complete } end
    t.log, t.requests = {}, 0
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = seen, tmp_dir = tmp, folders = folders }, t)
    check(t.requests == 1 and #r.downloads == 0, "nothing changed: one listing, no request per device (" .. t.requests .. ")")
    -- dev3 adds a segment: its folder's date changes.
    t.files["devices/dev3/seg-0000000002.jsonl.zst"] = "c"
    dates["devices/dev3"] = "Fri, 06 Nov 2026 09:30:00 GMT"
    t.log, t.requests = {}, 0
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = seen, tmp_dir = tmp, folders = folders }, t)
    check(#r.downloads == 1 and r.downloads[1].device == "dev3" and t.requests == 3,
        "a changed folder is gone through, the rest skipped (" .. t.requests .. " requests)")
    -- Annotations weren't gone through before: not skipped for them.
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = seen, tmp_dir = tmp, folders = folders, ann = {} }, t)
    local probed = false
    for _, line in ipairs(t.log) do if line:find("dev2/ann%-") then probed = true end end
    check(probed, "a stream not gone through before is checked")
    -- A date too close to the server's clock isn't relied on.
    dates["devices/dev2"] = "Fri, 06 Nov 2026 09:59:59 GMT"
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = seen, tmp_dir = tmp }, t)
    check(r.folders.dev2 and not r.folders.dev2.reliable and r.folders.dev3.reliable, "a date within a second or two isn't relied on")
    -- Without seen segments (a rebuild), nothing is skipped.
    t.log, t.requests = {}, 0
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = {}, tmp_dir = tmp, folders = folders }, t)
    check(#r.downloads >= 2, "nothing seen: every folder gone through")

    -- The dates can't be trusted: a full listing finds a segment in a
    -- folder whose date didn't change.
    t.files["devices/dev2/seg-0000000002.jsonl.zst"] = "d"
    dates["devices/dev2"] = "Fri, 06 Nov 2026 09:00:00 GMT"
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = seen, tmp_dir = tmp, folders = folders, full_list = true }, t)
    check(r.dates_unreliable and #r.downloads >= 1, "full listing: an unchanged date with something new: dates not trusted")
    -- Or this device's own folder kept its date across an upload.
    r = NetJob.run({ device_id = "dev1", meta_path = meta, seen = seen, tmp_dir = tmp, folders = folders,
                     own_check = dates["devices/dev1"] }, t)
    check(r.dates_unreliable and t.requests > 1, "own folder's date unchanged after an upload: dates not trusted, nothing skipped")
end

-- Other devices' names, from their meta.json -------------------------------------------------

do
    local tmp = TMP .. "/names"
    S.mkdirp(tmp)
    local t = memTransport{
        devices = true, ["devices/dev1"] = true, ["devices/dev2"] = true, ["devices/dev3"] = true,
        ["devices/dev2/meta.json"] = '{"deviceId":"dev2","deviceName":"Kobo Forma"}',
    }
    local r = NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = {} }, t)
    check(r.ok and r.device_names and r.device_names.dev2 == "Kobo Forma", "a device's name read")
    check(r.device_names.dev3 == nil and r.device_names.dev1 == nil, "no meta.json: no name, and not our own")
    t.log = {}
    r = NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = { dev2 = "Kobo Forma" } }, t)
    local asked = {}
    for _, l in ipairs(t.log) do if l:find("meta.json", 1, true) then asked[#asked + 1] = l end end
    check(#asked == 1 and asked[1]:find("dev3", 1, true), "named devices aren't asked again")
    check(r.device_meta_tags and r.device_meta_tags.dev3 == "-", "no meta.json: noted, so it isn't asked every sync")
    t.log = {}
    NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = { dev2 = "Kobo Forma" }, meta_tags = { dev3 = "-" } }, t)
    asked = {}
    for _, l in ipairs(t.log) do if l:find("meta.json", 1, true) then asked[#asked + 1] = l end end
    check(#asked == 0, "noted as missing: not asked again without a full listing")
    r = NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp }, t)
    check(r.device_names == nil, "names only read when asked for")

    -- Read again only when a full listing shows its meta.json changed.
    local function metaGets()
        local n = {}
        for _, l in ipairs(t.log) do
            local id = l:match("^get devices/([^/]+)/meta%.json$")
            if id then n[#n + 1] = id end
        end
        return n
    end
    t.log = {}
    r = NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = {}, full_list = true }, t)
    local tags = r.device_meta_tags or {}
    check(tags.dev2 and tags.dev3 == nil and #metaGets() == 1, "full listing: meta.json read, its tag kept; none for a device without one")
    local named = { dev2 = r.device_names.dev2 }
    tags.dev3 = "-"
    t.log = {}
    r = NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = named, meta_tags = tags, full_list = true }, t)
    check(#metaGets() == 0 and r.device_names == nil, "unchanged meta.json: not read again")
    t.files["devices/dev2/meta.json"] = '{"deviceId":"dev2","deviceName":"Bedside Kobo"}'
    t.log = {}
    r = NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = named, meta_tags = tags }, t)
    check(#metaGets() == 0, "renamed, no full listing: not read yet")
    t.log = {}
    r = NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = named, meta_tags = tags, full_list = true }, t)
    check(#metaGets() == 1 and r.device_names and r.device_names.dev2 == "Bedside Kobo"
        and r.device_meta_tags.dev2 ~= tags.dev2, "renamed: read again on the next full listing")
    -- Named before tags were kept (an older version): read once to get one.
    t.log = {}
    r = NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = { dev2 = "Kobo Forma" }, meta_tags = {}, full_list = true }, t)
    check(#metaGets() == 1 and r.device_names.dev2 == "Bedside Kobo", "named without a tag: read once on a full listing")
    -- A nameless meta.json: read once, not every sync.
    t.files["devices/dev3/meta.json"] = '{"deviceId":"dev3","deviceName":""}'
    t.log = {}
    r = NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = named, meta_tags = { dev2 = "x" } }, t)
    local nameless = r.device_meta_tags or {}
    check(nameless.dev3 and not (r.device_names or {}).dev3, "nameless device: tag kept, no name")
    t.log = {}
    NetJob.run({ device_id = "dev1", seen = {}, tmp_dir = tmp, named = named, meta_tags = { dev2 = "x", dev3 = nameless.dev3 } }, t)
    check(#metaGets() == 0, "nameless device: not read again until it changes")
    -- Tags: etag first, else size and date, else none.
    check(NetJob.metaTag{ etag = '"abc"', size = 3 } == 'e:"abc"' and NetJob.metaTag{ size = 3, modified = "x" } == "s:3@x"
        and NetJob.metaTag{} == nil, "metaTag")
end

-- Full disks and unreadable files ---------------------------------------------------------

do -- the helpers
    local Util = require("concordance/util")
    local path = TMP .. "/full.txt"
    S.writeFile(path, "old")
    check(Util.writeFile(path, { "a", "b", "c" }) == true and S.readFile(path) == "abc", "writeFile takes a list")
    for _, how in ipairs({ "open", "write", "close" }) do
        local ran, ok, err = S.withBadDisk("full.txt", how, function() return Util.writeFile(path, { "new", "er" }) end)
        check(ran and ok == nil and tostring(err):find("No space left", 1, true), "writeFile: a failed " .. how .. " gives its error")
        check(S.readFile(path) == "abc" and not S.readFile(path .. ".tmp"), "and the old file stays, with nothing left beside it")
    end
    local ok, err = Util.writeFile("/dev/full", "x", "") -- a real one
    check(ok == nil and err, "a device that's full: an error (" .. tostring(err) .. ")")
end

do
    local Util = require("concordance/util")
    local path = TMP .. "/sink.bin"
    local sink, finish = Util.fileSink(path)
    check(sink("ab") == 1 and sink("c") == 1 and sink(nil) == 1 and finish() == true and S.readFile(path) == "abc",
        "fileSink writes a download")
    for _, how in ipairs({ "write", "close" }) do
        local ran, stopped, ok, err = S.withBadDisk("sink.bin", how, function()
            local snk, fin = Util.fileSink(path)
            local got = snk("abc")
            return got == nil, fin()
        end)
        check(ran and stopped == (how == "write") and ok == nil and tostring(err):find("No space left", 1, true),
            "fileSink: a failed " .. how .. " is an error")
        check(not S.readFile(path), "and no partial file is left")
    end
    local s2, e2 = Util.fileSink(TMP .. "/no-such-folder/x")
    check(s2 == nil and type(e2) == "string", "fileSink: a file that can't be opened")
end

do -- WebDAV downloads
    local dst = TMP .. "/dav.bin"
    local t = WebDav.new{ address = "https://a.example", root = "r", http = { request = function(o)
        local ok, err = o.sink("hello")
        if not ok then return nil, err end
        o.sink(nil)
        return 1, 200, {}, "HTTP/1.1 200 OK"
    end } }
    check(t:get("f", dst) and S.readFile(dst) == "hello", "a WebDAV download")
    for _, how in ipairs({ "write", "close" }) do
        local ran, ok, err = S.withBadDisk("dav.bin", how, function() return t:get("f", dst) end)
        check(ran and ok == nil and tostring(err):find("No space left", 1, true) and not S.readFile(dst),
            "a WebDAV download whose " .. how .. " fails is an error, not half a file (" .. tostring(err) .. ")")
    end
end

do -- WebDAV: a login in the address, and a password holding an @
    local got
    local http = { request = function(o) got = o; return 1, 201, {}, "HTTP/1.1 201 Created" end }
    local t = WebDav.new{ address = "https://me%40x:p@ss%2Fword@a.example/dav/", username = "", root = "r", http = http }
    check(t:mkdir("d") and got.url == "https://a.example/dav/r/d/"
        and got.headers.Authorization == "Basic " .. WebDav._base64("me@x:p@ss/word"), "used, and not left in the URL: " .. tostring(got.url))
    S.writeFile(TMP .. "/dav-login.bin", "x")
    check(t:put_new("d/f", TMP .. "/dav-login.bin") and got.headers.Destination == "https://a.example/dav/r/d/f", "nor sent in Destination")
    t = WebDav.new{ address = "https://me:pw@a.example", username = "u", password = "p", http = http }
    t:mkdir("d")
    check(got.headers.Authorization == "Basic " .. WebDav._base64("u:p"), "the username field comes first")
    check(WebDav.redact("https://me:p@ss@a.example/x@y") == "https://a.example/x@y", "no part of a password in the log")
end

do -- WebDAV listings: other servers' ways of writing them
    local t = WebDav.new{ address = "https://a.example", root = "r", http = { request = function(o)
        o.sink([[<?xml version="1.0"?><lp-1:multistatus xmlns:lp-1="DAV:">
<lp-1:response><lp-1:href>/r/</lp-1:href><lp-1:propstat><lp-1:prop><lp-1:resourcetype><lp-1:collection/></lp-1:resourcetype></lp-1:prop><lp-1:status>HTTP/1.1 200 OK</lp-1:status></lp-1:propstat></lp-1:response>
<lp-1:response><lp-1:href>/r/a</lp-1:href><lp-1:propstat><lp-1:prop><lp-1:resourcetype/><lp-1:getetag/><lp-1:getcontentlength>5</lp-1:getcontentlength><lp-1:getlastmodified>Tue, 01 Dec 2026 00:00:00 GMT</lp-1:getlastmodified></lp-1:prop><lp-1:status>HTTP/1.1 200 OK</lp-1:status></lp-1:propstat></lp-1:response>
<lp-1:response><lp-1:href>/r/b</lp-1:href><lp-1:propstat><lp-1:prop><lp-1:getetag>none</lp-1:getetag></lp-1:prop><lp-1:status>HTTP/1.1 404 Not Found</lp-1:status></lp-1:propstat><lp-1:propstat><lp-1:prop><lp-1:getcontentlength>7</lp-1:getcontentlength></lp-1:prop><lp-1:status>HTTP/1.1 200 OK</lp-1:status></lp-1:propstat></lp-1:response>
</lp-1:multistatus>]])
        return 1, 207, {}, "HTTP/1.1 207 Multi-Status"
    end } }
    local l = t:list("")
    local a, b = l and l[1], l and l[2]
    check(l and #l == 2 and a.name == "a" and not a.is_dir and a.size == 5, "a prefix with a dash and a digit")
    check(a and a.etag == nil and a.modified == "Tue, 01 Dec 2026 00:00:00 GMT", "<getetag/> has no value: " .. tostring(a and a.etag))
    check(b and b.size == 7 and b.etag == nil, "a property with status 404 has none either")
end

do -- names and markers with huge numbers don't keep a sync counting
    check(Codec.segmentSeq("seg-1234567890123456.jsonl.zst") == nil and Codec.segmentSeq("seg-123456789012345.jsonl.zst") == 123456789012345,
        "a number of over 15 digits isn't a segment's")
    local huge = 900000000000000
    local big = Codec.segmentName(huge)
    local entries = { { name = big, size = 1 }, { name = NetJob.markerName(big, 1, huge - 1), size = 0 },
                      { name = Codec.segmentName(1), size = 1 }, { name = Codec.segmentName(2), size = 1 } }
    local seen = { [Codec.segmentName(2)] = {}, [big] = {} }
    local packed = NetJob.maybePacked(entries, seen)
    check(#packed == 2, "looking for packed segments ends: " .. #packed)
    local t = memTransport()
    t.files["devices"], t.files["devices/dev1"] = true, true
    for _, e in ipairs(entries) do t.files["devices/dev1/" .. e.name] = "x" end
    local result = { packed = {}, deleted = {}, left = {}, segment_errors = {} }
    NetJob.pack({ device_id = "dev1", tmp_dir = TMP, pack = {
            open = { { stream = "stats", name = big, first = 1, last = huge - 1 } },
            delete = { { stream = "stats", name = big, first = 5, last = huge - 1 } } } }, t, result,
        { { id = "stats", def = NetJob.STREAMS.stats } }, t:list("devices/dev1"), function() end, function() return huge end)
    check(#result.packed == 0 and result.left[big] == 0, "and so does packing")
end

do -- text a server or another tool may send
    local Json = require("concordance/core/json")
    local function text(s) local v = Json.decode('["' .. s .. '"]'); return v and v[1] end
    check(text("\\ud83d\\ude00") == "\240\159\152\128", "a surrogate pair")
    check(text("\\ud83dx") == "\239\191\189x" and text("\\ude00") == "\239\191\189"
        and text("\\ud83d\\u0041") == "\239\191\189A", "half a pair: a replacement character")
    check(Json.decode('["\\u12"]') == nil and select(2, Json.decode('["\\u12"]')), "a cut escape is an error")
    local v, err = Json.decode('{"a": 1e}')
    check(v == nil and err, "a bad number is an error, not a missing value")
    check(Codec.decode('{"a":"x\127y"}').a == "x\127y", "a raw 0x7F is allowed in JSON")
    check(Codec.decode('{"a":"x\1y"}') == nil and Codec.decode('{"a":"x\0y"}') == nil, "other control characters aren't")
end

do -- what's opened is closed when something raises
    local path = TMP .. "/raises.jsonl"
    S.writeFile(path, table.concat({ Codec.headerLine("dev", 1), Codec.bookLine{ md5 = string.rep("a", 32), title = "T", last_open = 1 } }, "\n") .. "\n")
    local Segment = require("concordance/core/segment")
    local spec = { format = Codec.FORMAT, versions = { [Codec.VERSION] = true }, records = {}, book = function() return true end }
    local real, file = io.open, nil
    io.open = function(p, ...) local f, e = real(p, ...); if p == path then file = f end; return f, e end -- luacheck: ignore
    local ok, err = pcall(Segment.read, path, spec, { book = function() error("disk full") end })
    io.open = real -- luacheck: ignore
    check(not ok and tostring(err):find("disk full", 1, true) and io.type(file) == "closed file", "a segment, when a handler raises")

    local SqlStore = require("concordance/core/sqlstore")
    local closed, ran = false, false
    ok, err = pcall(SqlStore.transaction, { exec = function() error("database is locked") end, close = function() closed = true end },
        function() ran = true end)
    check(not ok and tostring(err):find("locked", 1, true) and closed and not ran, "a database whose transaction can't begin")
end

do -- cutting text to a length
    local Util = require("concordance/util")
    check(Util.cutUtf8("abc", 3) == "abc" and Util.cutUtf8("abcd", 3) == "abc" and Util.cutUtf8("ab\195\169", 3) == "ab"
        and Util.cutUtf8("a\240\159\152\128b", 5) == "a\240\159\152\128" and Util.cutUtf8("a\240\159\152\128b", 4) == "a",
        "never in the middle of a character")
end

do -- unpacking says what was at fault
    local good, junk, out = TMP .. "/k.zst", TMP .. "/junk.zst", TMP .. "/k.out"
    S.writeFile(good, assert(Zstd.compress("hello\n")))
    S.writeFile(junk, "not zstd")
    local function kind(path, how, part)
        local ran, ok, _, k = S.withBadDisk(part or "k.out", how or "none", function() return Zstd.decompressFile(path, out) end)
        return ran and ok == nil and k
    end
    check(kind(junk) == "format", "a bad file: format")
    check(kind(TMP .. "/none.zst") == "read" and kind(good, "read", "k.zst") == "read", "one that can't be read: read")
    check(kind(good, "write") == "write" and kind(good, "close") == "write", "no room for it: write")
    local ran, ok = S.withBadDisk("k.zst", "close", function() return Zstd.compressFile(junk, good) end)
    check(ran and not ok, "compressing: a failed close is an error")
end

do -- reading a segment
    local path = segment{ HEADER, BOOK, EV, Codec.trailerLine(1, 1) }
    local ran, h, _, kind = S.withBadDisk(path, "read", function() return Codec.readSegment(path) end)
    check(ran and h == nil and kind == "io", "a read error isn't taken for the segment's end")
    h, _, kind = Codec.readSegment(TMP .. "/none.jsonl")
    check(h == nil and kind == "io", "nor a missing file for a bad one")
    local err
    h, err, kind = Codec.readSegment(segment{ HEADER, BOOK, (EV:gsub('"page":1', '"page":1e999')), Codec.trailerLine(1, 1) })
    check(h == nil and err and kind == nil, "an infinite number makes the segment bad (" .. tostring(err) .. ")")
    local Segment = require("concordance/core/segment")
    ran, h, err, kind = pcall(Segment.read, path, { major = 1, format = Codec.FORMAT,
        versions = { [Codec.VERSION] = true }, book = function() error("boom") end,
        records = { e = function() return true end }, handler = "event", count = "events", before_book = "x" })
    check(ran and h == nil and err and err:find("boom", 1, true) and kind == nil, "a check that raises makes the segment bad (" .. tostring(err) .. ")")

    local d = device("BadDisk")
    ran, h, err, kind = S.withBadDisk(path, "read", function() return import(d, path) end)
    check(ran and h == nil and kind == "db", "importing it: stopped, not a bad segment (" .. tostring(kind) .. ": " .. tostring(err) .. ")")
    check(import(d, path) ~= nil, "and it's imported once it can be read")
end

do -- exports
    local AnnStore = require("concordance/ann/store")
    local BookStore = require("concordance/book/store")
    local IdStore = require("concordance/id/store")
    local d = device("FullExport")
    local md5 = string.rep("a", 32)
    d:read(BOOK1, { { 1, 1700000000, 30 } })
    local o = { sq3 = S.SQ3, state_path = d.state, md5 = function(x) return x end }
    local ann, book, id = AnnStore.new(o), BookStore.new(o), IdStore.new(o)
    d.store:openState():close()
    for _, s in ipairs({ ann, book, id }) do s:open():close() end
    local c = S.SQ3.open(d.state)
    c:exec("INSERT INTO ann_merged VALUES ('" .. md5 .. "', 'rolling', 'k', -3600, 'dev1', 1, 'h', NULL);"
        .. "INSERT INTO ann_outbox VALUES ('" .. md5 .. "', 'rolling', 'k', -3600);"
        .. "INSERT INTO book_merged VALUES ('" .. md5 .. "', 'status', -3600, 'dev1', 1, 'h', NULL);"
        .. "INSERT INTO book_outbox VALUES ('" .. md5 .. "', 'status', -3600);"
        .. "INSERT INTO id_facts (md5, fact, src, uuids, device) VALUES ('" .. md5 .. "', 'f', 'file', '', 'dev1');"
        .. "INSERT INTO id_outbox VALUES ('" .. md5 .. "', 'f');")
    c:close()
    for name, store in pairs({ statistics = d.store, highlights = ann, ["book data"] = book, identity = id }) do
        local path = TMP .. "/full-export.jsonl"
        local opts = { device_id = "dev1", out_path = path, now = 1700000000, max_events = 100, max_records = 100 }
        for _, how in ipairs({ "write", "close" }) do
            local ran, res = S.withBadDisk("full-export", how, function() return store:export(opts) end)
            check(not (ran and res) and not S.readFile(path), name .. ": an export whose " .. how .. " fails gives no segment")
        end
        local res = store:export(opts)
        check(res and res.size == #S.readFile(path), name .. ": exported once there's room")
        os.remove(path)
    end
    -- A time before 1970, which older versions recorded.
    for name, s in pairs({ highlights = { ann, "ann_outbox", AnnFormat }, ["book data"] = { book, "book_outbox", BookFormat } }) do
        local path = TMP .. "/negative.jsonl"
        local res = s[1]:export{ device_id = "dev1", out_path = path, now = 1700000000, max_records = 100 }
        local h, err = s[3].readSegment(path, {})
        check(res and h, name .. ": a time before 1970 is sent as one readers take (" .. tostring(err) .. ")")
        s[1]:markExported(path, "dev1", "x-1", res.size, nil, 1700000000)
        local cc = S.SQ3.open(d.state)
        check(tonumber(cc:rowexec("SELECT count(*) FROM " .. s[2] .. ";")) == 0, name .. ": and isn't sent again")
        cc:close()
    end
end

do -- packing: a segment there was no room to unpack isn't left out of the pack
    local min = Pack.MIN
    Pack.MIN = 3
    local tmp = TMP .. "/packdisk"
    S.mkdirp(tmp)
    local t = memTransport()
    t.files["devices"], t.files["devices/dev1"] = true, true
    for i = 1, 6 do
        t.files["devices/dev1/" .. Codec.segmentName(i)] = assert(Zstd.compress(table.concat({
            Codec.headerLine("dev1", 1700000000 + i),
            Codec.bookLine{ md5 = string.rep("a", 32), title = "T", authors = "A", pages = 900, last_open = i },
            Codec.eventLine(string.rep("a", 32), i, 5000 + i, 30, 900), Codec.trailerLine(1, 1) }, "\n") .. "\n"))
    end
    local function pack()
        local result = { packed = {}, deleted = {}, left = {}, segment_errors = {} }
        NetJob.pack({ device_id = "dev1", tmp_dir = tmp, pack = { after = {}, packs = {}, caps = { stats = 20000 }, zstd = Zstd } },
            t, result, { { id = "stats", def = NetJob.STREAMS.stats } }, t:list("devices/dev1"), function() end,
            function() return 6 end)
        return result
    end
    local function errors(r) return table.concat(r.segment_errors, "; ") end
    for _, how in ipairs({ "write", "read" }) do
        local ran, r = S.withBadDisk(Codec.segmentName(5) .. ".jsonl", how, pack)
        check(ran and #r.packed <= 1 and (not r.packed[1] or r.packed[1].last < 5) and not errors(r):find("skipping bad", 1, true),
            "a failed " .. how .. " while unpacking 5: no pack takes its place (" .. errors(r) .. ")")
        if ran and r.packed[1] then t.files["devices/dev1/" .. r.packed[1].name] = nil end
    end
    for _, part in ipairs({ Codec.segmentName(7) .. ".jsonl", Codec.segmentName(7) }) do
        for _, how in ipairs({ "write", "close" }) do
            local ran, r = S.withBadDisk(part, how, pack)
            check(ran and #r.packed == 0 and not t.files["devices/dev1/" .. Codec.segmentName(7)]
                and errors(r):find("No space left", 1, true), "a pack that can't be written isn't uploaded (" .. errors(r) .. ")")
        end
    end
    local r = pack()
    check(#r.packed == 1 and r.packed[1].last == 6 and r.packed[1].n == 6, "with room, all 6 are packed (" .. errors(r) .. ")")
    Pack.MIN = min
end

do -- the engine: downloaded files that there's no room to unpack
    local transport = memTransport()
    transport.files["devices"], transport.files["devices/dev1"], transport.files["devices/dev2"] = true, true, true
    local md5 = string.rep("c", 32)
    for i = 1, 3 do
        transport.files["devices/dev2/" .. Codec.segmentName(i)] = assert(Zstd.compress(table.concat({
            Codec.headerLine("dev2", 1700000000), Codec.bookLine{ md5 = md5, title = "T", authors = "A", pages = 90, last_open = i },
            Codec.eventLine(md5, i, 5000 + i, 30, 90), Codec.trailerLine(1, 1) }, "\n") .. "\n"))
    end
    transport.files["devices/dev2/" .. AnnFormat.segmentName(1)] = assert(Zstd.compress("anything\n"))
    local d = device("NoRoom")
    local ann = fakeStream(nil)
    local fail_on
    local _, out = streamEngine("engine-no-room", { store = d.store, ann = ann.dep, makeTransport = function() return transport end,
        zstd = { compressFile = Zstd.compressFile, decompressFile = function(path, to, max)
            if fail_on and path:find(fail_on, 1, true) then return nil, "No space left on device", "write" end
            return Zstd.decompressFile(path, to, max)
        end } })
    local function bad()
        local n = 0
        for _, names in pairs(d.store:badSegments()) do for _ in pairs(names) do n = n + 1 end end
        for _, names in pairs(d.store:badSegments(AnnFormat.BAD_VERSION)) do for _ in pairs(names) do n = n + 1 end end
        return n
    end
    local function readings()
        local c = d:open()
        local n = tonumber(c:rowexec("SELECT count(*) FROM page_stat_data;"))
        c:close()
        return n
    end
    fail_on = Codec.segmentName(2)
    local run = out.sync()
    check(run and run.error and run.error:find("No space left", 1, true), "no room for readings: the sync fails (" .. tostring(run and run.error) .. ")")
    check(bad() == 0, "and nothing is recorded as bad")
    check(Problems.has("engine:unpack") and not Problems.has("engine:import"), "it's reported as what it is")
    check(readings() == 1, "what was unpacked before is in (" .. readings() .. ")")
    fail_on = AnnFormat.segmentName(1)
    run = out.sync()
    check(run and run.error and bad() == 0 and ann.imported == 0, "no room for highlights: the same (" .. tostring(run and run.error) .. ")")
    fail_on = nil
    run = out.sync()
    check(run and not run.error and readings() == 3 and ann.imported == 1, "with room, all of it is imported ("
        .. tostring(run and run.error) .. ", " .. readings() .. ", " .. ann.imported .. ")")
end

do -- segments older versions counted as bad for lack of space are tried again, once
    local d = device("RetryBad")
    d.store:recordBad("dev2", "seg-1", 10, "e", "can't decompress: No space left on device")
    d.store:retryBadOnce()
    check(next(d.store:badSegments()) == nil, "bad segments are forgotten once")
    d.store:recordBad("dev2", "seg-1", 10, "e", "truncated")
    d.store:retryBadOnce()
    check(next(d.store:badSegments()) ~= nil, "and only once")
end

-- The statistics plugin's schema version ------------------------------------------------

do
    local d = device("schema")
    check(d.store:statsSchemaProblem() == nil, "KOReader's current statistics schema is supported")
    local c = d:open()
    c:exec("PRAGMA user_version=20991231;")
    c:close()
    local warned = 0
    d.store.log = { warn = function() warned = warned + 1 end }
    local conn, why, kind = d.store:openStats()
    check(conn == nil and kind == "schema" and why:find("20991231"), "a newer schema is left alone")
    check(d.store:statsSchemaProblem() and warned == 1, "the problem reported, the warning logged once")
    local _, err = d.store:export{ device_id = "x", out_path = TMP .. "/schema.jsonl", now = 1, max_events = 10 }
    check(err and err:find("not supported"), "nothing exported from it")
end

S.finish("concordance unit tests")
