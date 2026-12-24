-- Unit tests for statistics across versions of a book (concordance/stats/store.lua:
-- Versions of a book). Statistics databases are written by KOReader's own
-- statistics code; the book identity's groups are set directly.
-- Run through scripts/test-concordance.sh.

local S = dofile("tests/concordance/support.lua")
local check = S.check

local Store = require("concordance/stats/store")
local IdStore = require("concordance/id/store")

local TMP = assert(os.getenv("CONCORDANCE_TMP"), "CONCORDANCE_TMP not set") .. "/versions"
S.rmrf(TMP)
S.mkdirp(TMP)

local X, Y = string.rep("1", 32), string.rep("2", 32) -- two versions of one book
local OTHER = string.rep("9", 32)
local BOOK = { title = "Pride and Prejudice", authors = "Jane Austen", pages = 300 }

local n = 0
local function device(name, opts)
    n = n + 1
    local d = S.newDevice(name, TMP .. "/" .. n .. "-" .. name)
    opts = opts or {}
    d.store = Store.new{ sq3 = S.SQ3, stats_path = d.db, state_path = d.state,
                         join_versions = opts.join_versions, open_md5 = opts.open_md5 }
    function d:readBook(md5, sessions, title)
        return self:read({ title = title or BOOK.title, authors = BOOK.authors, md5 = md5, pages = BOOK.pages }, sessions)
    end
    -- The two versions joined as one book (each with an identity record).
    function d:join(md5s)
        local id = IdStore.new{ sq3 = S.SQ3, state_path = self.state }
        id:open():close()
        local conn = S.SQ3.open(self.state)
        for _, m in ipairs(md5s) do
            conn:exec(string.format("INSERT OR REPLACE INTO id_groups (md5, grp) VALUES ('%s', '%s');", m, md5s[1]))
            conn:exec(string.format([[INSERT OR REPLACE INTO id_facts (md5, fact, src, uuids, device)
                VALUES ('%s', 'f', 'file', 'u', 'x');]], m))
            conn:exec(string.format("INSERT OR IGNORE INTO id_uuids (uuid, md5) VALUES ('u', '%s');", m))
        end
        conn:close()
    end
    return d
end

local seg = 0
-- Exports from d (marked exported, as after an upload); the segment's path.
local function export(d)
    seg = seg + 1
    local path = TMP .. "/seg-" .. seg .. ".jsonl"
    local res = d.store:export{ device_id = d.name, out_path = path, now = 1700000000, max_events = 100000,
                                force_diff = true }
    if not res then return nil end
    d.store:markExported(path, d.name, "seg-" .. seg, res.size, nil, 1700000000)
    return path, res
end

local function import(d, path)
    seg = seg + 1
    return assert(d.store:importSegment(path, "other", "seg-in-" .. seg, 1, nil, 1700000000))
end

local function rows(d, md5) return d:count("SELECT count(*) FROM book WHERE md5 = '" .. md5 .. "'") end
local function events(d, md5)
    return d:count("SELECT count(*) FROM page_stat_data p JOIN book b ON b.id = p.id_book WHERE b.md5 = '" .. md5 .. "'")
end
local function totalsOk(d, what)
    local ok, why = d:totalsMatch()
    check(ok, what .. ": totals as KOReader computes them (" .. tostring(why) .. ")")
end
-- Nothing of what came from elsewhere goes out as this device's.
local function sendsNothing(d, what)
    seg = seg + 1
    local res = d.store:export{ device_id = d.name, out_path = TMP .. "/check-" .. seg .. ".jsonl", now = 1,
                                max_events = 100000, force_diff = true }
    check(res == nil, what .. ": nothing sent back")
end

-- Another device's readings of another version: into this device's row -------------------------

do
    local A, B = device("A"), device("B")
    A:readBook(X, { { 1, 1000, 30 }, { 2, 1030, 40 } })
    B:readBook(Y, { { 5, 2000, 60 } })
    export(B)
    B:join{ X, Y }
    local pathA = export(A)
    local res = import(B, pathA)
    check(rows(B, X) == 0 and rows(B, Y) == 1, "no row made for the other version")
    check(events(B, Y) == 3, "its readings in this device's row")
    check(res.inserted == 2, "two readings new here")
    sendsNothing(B, "joined on import")
    totalsOk(B, "joined on import")
    -- The same segment again changes nothing.
    local again = import(B, pathA)
    check(events(B, Y) == 3 and again.inserted == 0, "importing again changes nothing")
end

-- The groups arrive after the readings: the row made for them is folded in --------------------

do
    local A, B = device("A"), device("B")
    A:readBook(X, { { 1, 1000, 30 }, { 2, 1030, 40 }, { 5, 2000, 20 } })
    B:readBook(Y, { { 5, 2000, 60 } }) -- one reading both have: the longer wins
    export(B)
    import(B, (export(A)))
    check(rows(B, X) == 1 and rows(B, Y) == 1, "before the link: a row per version")
    B:join{ X, Y }
    local res = assert(B.store:joinVersions())
    check(res.removed == 1 and rows(B, X) == 0, "the other version's row removed")
    check(events(B, Y) == 3, "its readings moved, the shared one once")
    check(B:count("SELECT duration FROM page_stat_data WHERE page = 5 AND start_time = 2000") == 60, "the longer one kept")
    sendsNothing(B, "joined late")
    totalsOk(B, "joined late")
    check(assert(B.store:joinVersions()).removed == 0, "joining again: nothing to do")
    -- Later readings of that version go straight to this device's row.
    A:readBook(X, { { 7, 3000, 25 } })
    import(B, (export(A)))
    check(rows(B, X) == 0 and events(B, Y) == 4, "later readings: into this device's row")
    sendsNothing(B, "later readings")
end

-- A book this device doesn't have: one row for both versions ----------------------------------

do
    local A, B, C = device("A"), device("B"), device("C")
    A:readBook(X, { { 1, 1000, 30 } })
    B:readBook(Y, { { 2, 2000, 40 } })
    import(C, (export(A)))
    import(C, (export(B)))
    C:join{ X, Y }
    local res = assert(C.store:joinVersions())
    check(res.removed == 1 and rows(C, X) + rows(C, Y) == 1, "one row left")
    check(C:count("SELECT count(*) FROM page_stat_data") == 2, "both versions' readings in it")
    A:readBook(X, { { 3, 3000, 10 } })
    B:readBook(Y, { { 4, 4000, 10 } })
    import(C, (export(A)))
    import(C, (export(B)))
    check(C:count("SELECT count(*) FROM book") == 1 and C:count("SELECT count(*) FROM page_stat_data") == 4,
        "later readings of either version: same row")
    sendsNothing(C, "book not here")
    totalsOk(C, "book not here")
end

-- Both versions opened on this device: each keeps its row --------------------------------------

do
    local A, B = device("A"), device("B")
    A:readBook(X, { { 1, 1000, 30 } })
    B:readBook(X, { { 2, 1500, 20 } })
    B:readBook(Y, { { 3, 2000, 40 } }, "Pride & Prejudice")
    export(B)
    B:join{ X, Y }
    check(assert(B.store:joinVersions()).removed == 0, "rows KOReader uses stay")
    import(B, (export(A)))
    check(events(B, X) == 2 and events(B, Y) == 1, "readings of a version with a row here go to that row")
    sendsNothing(B, "two versions here")
end

-- A third version's reading that's already in a row here that isn't the
-- book's main one: updated there, and not sent back as that row's own.
do
    local Z = string.rep("3", 32)
    local A, B = device("A"), device("B")
    A:readBook(Z, { { 2, 1500, 99 } })
    B:readBook(X, { { 3, 2000, 40 } })
    B:readBook(Y, { { 2, 1500, 20 } }, "Pride & Prejudice")
    export(B)
    B:join{ X, Y, Z }
    B.store:joinVersions()
    import(B, (export(A)))
    check(B:count("SELECT duration FROM page_stat_data p JOIN book b ON b.id = p.id_book WHERE b.md5 = '" .. Y
        .. "' AND p.page = 2 AND p.start_time = 1500") == 99, "the longer reading replaces the one in the other row")
    sendsNothing(B, "a reading updated in another of the book's rows")
end

-- The open book's rows aren't touched -----------------------------------------------------------

do
    local A, B = device("A"), device("B", { open_md5 = function() return X end })
    A:readBook(X, { { 1, 1000, 30 } })
    B:readBook(Y, { { 2, 2000, 40 } })
    import(B, (export(A)))
    B:join{ X, Y }
    check(assert(B.store:joinVersions()).removed == 0 and rows(B, X) == 1, "the open book's row stays")
end

-- Unrelated books aren't joined; the web app keeps a row per file -------------------------------

do
    local A, B = device("A"), device("B")
    A:readBook(OTHER, { { 1, 1000, 30 } }, "Emma")
    B:readBook(Y, { { 2, 2000, 40 } })
    B:join{ X, Y }
    import(B, (export(A)))
    check(rows(B, OTHER) == 1 and events(B, Y) == 1, "a book outside the group: its own row")

    local W = device("W", { join_versions = false })
    A:readBook(X, { { 3, 3000, 30 } })
    B:readBook(Y, { { 4, 4000, 40 } })
    import(W, (export(A)))
    import(W, (export(B)))
    W:join{ X, Y }
    check(assert(W.store:joinVersions()).removed == 0 and rows(W, X) == 1 and rows(W, Y) == 1,
        "joining off: a row per file")
end

-- Files without an identity record: joined by title and authors ----------------------------

check(Store.titleKey("How Mathematicians Think", "William Byers")
        == Store.titleKey("how mathematicians think ", "William  Byers"), "title key: case and spaces")
check(Store.titleKey("Pride and Prejudice", "Jane Austen") ~= Store.titleKey("Pride & Prejudice", "Jane Austen"),
    "title key: different words differ")
check(Store.titleKey("Book", "N/A") == nil and Store.titleKey("N/A", "Someone") == nil
        and Store.titleKey("", "Someone") == nil, "title key: none for placeholders")

-- Identity records for these MD5s (as IdStore keeps them).
local function record(d, md5s)
    local id = IdStore.new{ sq3 = S.SQ3, state_path = d.state }
    id:open():close()
    local conn = S.SQ3.open(d.state)
    for _, m in ipairs(md5s) do
        conn:exec(string.format([[INSERT OR REPLACE INTO id_facts (md5, fact, src, uuids, device)
            VALUES ('%s', 'f', 'file', 'u', 'x');]], m))
        conn:exec(string.format("INSERT OR IGNORE INTO id_uuids (uuid, md5) VALUES ('u', '%s');", m))
    end
    conn:close()
end

local Z, Z2, W = string.rep("3", 32), string.rep("4", 32), string.rep("5", 32)
do
    -- B reads Y (recorded, joined with X); A read Z, a copy no device has a record for.
    local A, B = device("A"), device("B")
    A:readBook(Z, { { 1, 1000, 30 }, { 2, 1030, 40 } })
    B:readBook(Y, { { 5, 2000, 60 } })
    export(B)
    B:join{ X, Y }
    local pathA = export(A)
    import(B, pathA)
    check(rows(B, Z) == 0 and events(B, Y) == 3, "a file without a record: into the book with its title")
    sendsNothing(B, "joined by title")
    totalsOk(B, "joined by title")

    -- Before book identity is in use, nothing is joined by title.
    local C = device("C")
    C:readBook(Y, { { 5, 2000, 60 } })
    export(C)
    import(C, pathA)
    check(rows(C, Z) == 1 and events(C, Y) == 1, "without book identity: a row per file")
    -- It arrives: the row made for Z is folded in.
    C:join{ X, Y }
    check(assert(C.store:joinVersions()).removed == 1 and rows(C, Z) == 0 and events(C, Y) == 3,
        "book identity arrives: folded in")
    sendsNothing(C, "folded by title")
end

do
    -- Two books with the title (different UUIDs, not joined): which one is unclear.
    local A, B = device("A"), device("B")
    A:readBook(Z, { { 1, 1000, 30 } })
    B:readBook(X, { { 2, 2000, 40 } })
    B:readBook(W, { { 3, 3000, 50 } })
    export(B)
    record(B, { X, W })
    import(B, (export(A)))
    check(assert(B.store:joinVersions()).removed == 0 and rows(B, Z) == 1 and rows(B, X) == 1 and rows(B, W) == 1,
        "two books with the title: nothing joined")

    -- Files without records alone: joined with each other.
    local C, D, E = device("C"), device("D"), device("E")
    C:readBook(Z, { { 1, 1000, 30 } })
    D:readBook(Z2, { { 2, 2000, 40 } })
    E:join{ X, Y }
    import(E, (export(C)))
    import(E, (export(D)))
    check(rows(E, Z) + rows(E, Z2) == 1 and E:count("SELECT count(*) FROM page_stat_data") == 2,
        "files without records, same title: one row")
    sendsNothing(E, "unrecorded together")
    totalsOk(E, "unrecorded together")

    -- Other authors, or none: apart.
    local F, G = device("F"), device("G")
    F:read({ title = BOOK.title, authors = "Someone Else", md5 = Z, pages = BOOK.pages }, { { 1, 1000, 30 } })
    F:read({ title = BOOK.title, authors = "N/A", md5 = Z2, pages = BOOK.pages }, { { 2, 1100, 30 } })
    G:readBook(Y, { { 5, 2000, 60 } })
    export(G)
    G:join{ X, Y }
    import(G, (export(F)))
    check(rows(G, Z) == 1 and rows(G, Z2) == 1 and events(G, Y) == 1, "other authors, or none: apart")
end

do
    -- A file whose only link was withdrawn: no record, so joined by title.
    local A, B = device("A"), device("B")
    A:readBook(Z, { { 1, 1000, 30 }, { 2, 1030, 40 } })
    B:readBook(Y, { { 5, 2000, 60 } })
    export(B)
    B:join{ X, Y }
    local id = IdStore.new{ sq3 = S.SQ3, state_path = B.state }
    local uuid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    check(id:link({ { md5 = Z, uuids = { uuid } } }, "B") == 1, "linked")
    local pathA = export(A)
    import(B, pathA)
    check(rows(B, Z) == 1, "a linked file is a book of its own")
    check(id:retract{ device = "B", present = { [Z] = true }, current = {}, known = function() return true end } == 1, "withdrawn")
    check(assert(B.store:joinVersions()).removed == 1 and rows(B, Z) == 0 and events(B, Y) == 3,
        "its link withdrawn: into the book with its title")
end

do
    -- Two rows of one MD5 whose titles differ only in spelling, both made
    -- for other devices: neither's readings are lost (H8 in CODE_REVIEW.md).
    local B = device("B")
    B:join{ X, Y }
    B:readBook(Z, { { 1, 1000, 30 } })
    B:readBook(Z, { { 2, 2000, 40 } }, "Pride and prejudice")
    B.store:openState():close()
    local conn = S.SQ3.open(B.state)
    conn:exec("ATTACH DATABASE '" .. B.db .. "' AS s;")
    conn:exec("INSERT INTO foreign_books (id_book, md5, last_open) SELECT id, md5, last_open FROM s.book;")
    conn:close()
    check(rows(B, Z) == 2, "two rows")
    assert(B.store:joinVersions())
    check(events(B, Z) == 2, "every reading still there (" .. events(B, Z) .. ")")
    totalsOk(B, "two rows of one file")
end

do
    -- The same book record from two devices, one without authors: the same
    -- result whichever comes first (H10).
    local Codec = require("concordance/core/codec")
    local function segment(authors)
        seg = seg + 1
        local path = TMP .. "/tie-" .. seg .. ".jsonl"
        S.writeFile(path, table.concat({ Codec.headerLine("dev", 1700000000),
            Codec.bookLine{ md5 = Z, title = "Dune", authors = authors, pages = 900, last_open = 5 },
            Codec.eventLine(Z, 1, 5000, 30, 900), Codec.trailerLine(1, 1) }, "\n") .. "\n")
        return path
    end
    local with, without = segment("Frank Herbert"), segment(nil)
    for _, order in ipairs({ { with, without }, { without, with } }) do
        local B = device("B")
        for _, p in ipairs(order) do import(B, p) end
        check(B:count("SELECT count(*) FROM book WHERE authors = 'Frank Herbert'") == 1, "an author wins over none, in either order")
    end
end

-- A segment merged in parts, with a book joined by title -------------------------------------

do
    -- The file without a record has no row here, so its readings make one,
    -- joined into the book's row after the part: the next parts go on in
    -- that row, and don't make (and join) it again each time.
    local A = device("PartsA")
    local many = {}
    for i = 1, 500 do many[i] = { i % 300 + 1, 10000 + i * 60, 30 } end
    A:readBook(Z, many)
    local path = export(A)
    local function target(name)
        local d = device(name)
        d:readBook(Y, { { 1, 1000, 30 }, { 2, 10060, 90 } }) -- the second is in the segment too, shorter
        export(d)
        d:join{ Y }
        return d
    end
    local whole, B = target("PartsWhole"), target("PartsB")
    import(whole, path)
    local c = B:open()
    c:exec("CREATE TABLE made (md5 TEXT);")
    -- prepare: exec would split it at the semicolon inside.
    local trigger = c:prepare("CREATE TRIGGER made_row AFTER INSERT ON book BEGIN INSERT INTO made VALUES (new.md5); END;")
    trigger:step()
    trigger:close()
    c:close()
    local cursor, cache, parts, last = {}, {}, 0, nil
    repeat
        local given = false
        last = assert(B.store:importSegments(function()
            if given then return nil end
            given = true
            return { path = path, device = "other", name = "parts", size = 1, cursor = cursor }
        end, 1, { stop = function() return true end, cache = cache }))[1]
        parts = parts + 1
        check(rows(B, Z) == 0 and rows(B, Y) == 1, "part " .. parts .. ": in the book's row")
    until not last.partial or parts > 100
    check(last.summary and last.summary.events == 500 and parts > 3, "merged in parts: " .. parts)
    check(B:count("SELECT count(*) FROM made") == 1,
        "its row is made once, not in every part: " .. tostring(B:count("SELECT count(*) FROM made")))
    check(events(B, Y) == events(whole, Y) and B:dump() == whole:dump(), "the same as merged whole")
    totalsOk(B, "joined by title, in parts")
    sendsNothing(B, "joined by title, in parts")
end

S.finish("concordance version statistics tests")
