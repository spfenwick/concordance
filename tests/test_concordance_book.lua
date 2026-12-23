-- Unit tests for Concordance's book data sync: the record format
-- (concordance/book/format.lua), the merge and change detection
-- (concordance/book/store.lua), and reading, applying and writing book data in
-- KOReader (concordance/book/sync.lua) with sidecars as real files and
-- KOReader's DocSettings stood in for.
-- Run through scripts/test-concordance.sh, which sets KOREADER_SRC.

local S = dofile("tests/concordance/support.lua")
local check = S.check

local AnnFormat = require("concordance/ann/format")
local BookFormat = require("concordance/book/format")
local BookStore = require("concordance/book/store")
local BookSync = require("concordance/book/sync")
local IdStore = require("concordance/id/store")

local TMP = assert(os.getenv("CONCORDANCE_TMP"), "CONCORDANCE_TMP not set") .. "/book"
S.rmrf(TMP)
S.mkdirp(TMP)

local quiet = { info = function() end, warn = function(...) if os.getenv("CONCORDANCE_VERBOSE") then print(...) end end,
                dbg = function() end, err = print }
local lfs = require("lfs")

-- Simple md5 stand-in: any stable digest will do for the tests.
local function digest(s)
    local h1, h2 = 5381, 52711
    for i = 1, #s do
        local c = s:byte(i)
        h1 = (h1 * 33 + c) % 4294967296
        h2 = (h2 * 31 + c * 7) % 4294967296
    end
    return string.format("%08x%08x", h1, h2)
end

local clock = 1800000000
local function tick(n) clock = clock + (n or 1) end

-- Lua tables to files, as KOReader's dump does --------------------------------------------
local function serialize(v, indent)
    indent = indent or ""
    if type(v) == "table" then
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys, function(x, y) return tostring(x) < tostring(y) end)
        local out = { "{\n" }
        for _, k in ipairs(keys) do
            local kk = type(k) == "number" and string.format("[%d]", k) or string.format("[%q]", k)
            out[#out + 1] = string.format("%s    %s = %s,\n", indent, kk, serialize(v[k], indent .. "    "))
        end
        return table.concat(out) .. indent .. "}"
    elseif type(v) == "string" then
        return string.format("%q", v)
    end
    return tostring(v)
end

-- KOReader's DocSettings, enough of it: sidecars in <book>.sdr/ ------------------------------
local function sdrDir(path) return (path:gsub("%.[^./]*$", "")) .. ".sdr" end
local function isFile(p) return lfs.attributes(p, "mode") == "file" end
local Settings = {}
Settings.__index = Settings
function Settings:readSetting(k) return self.data[k] end
function Settings:saveSetting(k, v) self.data[k] = v end
function Settings:delSetting(k) self.data[k] = nil end
function Settings:flush()
    S.mkdirp(sdrDir(self.doc_path))
    S.writeFile(sdrDir(self.doc_path) .. "/metadata.epub.lua", "return " .. serialize(self.data) .. "\n")
end
function Settings:flushCustomMetadata(doc_path)
    S.mkdirp(sdrDir(doc_path))
    S.writeFile(sdrDir(doc_path) .. "/custom_metadata.lua", "return " .. serialize(self.data) .. "\n")
    return true
end
function Settings:getCustomMetadataFile() end
local function load(file)
    local ok, data = pcall(dofile, file)
    return ok and type(data) == "table" and data or {}
end
local DocSettings = {}
function DocSettings:findSidecarFile(path)
    local f = sdrDir(path) .. "/metadata.epub.lua"
    return isFile(f) and f or nil
end
function DocSettings:hasSidecarFile(path) return self:findSidecarFile(path) ~= nil end
function DocSettings:findCustomMetadataFile(path)
    local f = sdrDir(path) .. "/custom_metadata.lua"
    return isFile(f) and f or nil
end
function DocSettings:open(path)
    local f = self:findSidecarFile(path)
    return setmetatable({ doc_path = path, data = f and load(f) or {} }, Settings)
end
function DocSettings.openSettingsFile(file)
    return setmetatable({ data = file and load(file) or {}, sidecar_file = file }, Settings)
end
function DocSettings.removeSidecarDir() end

local function readSidecar(path) return load(sdrDir(path) .. "/metadata.epub.lua") end
local function readCustom(path)
    local f = sdrDir(path) .. "/custom_metadata.lua"
    return isFile(f) and load(f) or nil
end
local function writeSidecar(path, data)
    local ds = setmetatable({ doc_path = path, data = data }, Settings)
    ds:flush()
end

-- A simulated device ---------------------------------------------------------------------
local Dev = {}
Dev.__index = Dev
local function newDev(name, opts)
    local dir = TMP .. "/" .. name
    S.mkdirp(dir .. "/books")
    local d = setmetatable({ name = name, dir = dir, hist = {}, scheduled = {}, events = {}, cache = {} }, Dev)
    d.store = BookStore.new{ sq3 = S.SQ3, state_path = dir .. "/state.sqlite3", md5 = digest }
    d.sync = BookSync.new{
        store = d.store, getDeviceId = function() return name end, now = function() return clock end,
        logger = quiet,
        schedule = function(_, fn) table.insert(d.scheduled, fn) end,
        readerUI = function() return d.ui end,
        docsettings = DocSettings, lfs = lfs,
        readhistory = { hist = d.hist },
        booklist = {
            setBookInfoCacheProperty = function(file, k, v) d.cache[file] = d.cache[file] or {}; d.cache[file][k] = v end,
            resetBookInfoCache = function(file) d.cache[file] = "reset" end,
        },
        event = { new = function(_, n, a) return { name = n, args = a } end },
        ui_manager = { broadcastEvent = function(_, ev) table.insert(d.events, ev) end, setDirty = function() end },
        global_settings = { readSetting = function() return nil end },
    }
    return d
end
function Dev:run()
    while #self.scheduled > 0 do table.remove(self.scheduled, 1)() end
end
function Dev:book(name, data)
    local path = self.dir .. "/books/" .. name .. ".epub"
    S.writeFile(path, "book")
    if data then writeSidecar(path, data) end
    table.insert(self.hist, { file = path })
    return path
end
-- Sends this device's changes to the others (export, then import elsewhere).
local seq = 0
function Dev:send(...)
    local out = self.dir .. "/out.jsonl"
    local exp = self.store:export{ device_id = self.name, out_path = out, now = clock, max_records = 1000 }
    if not exp then return 0 end
    seq = seq + 1
    local name = BookFormat.segmentName(seq)
    self.store:markExported(out, self.name, name, exp.size, nil, clock)
    for _, other in ipairs({ ... }) do
        local res, err = other.store:importSegment(out, self.name, name, exp.size, nil, clock)
        check(res, "import into " .. other.name .. ": " .. tostring(err))
    end
    return exp.records
end
function Dev:merged(md5, prop)
    local conn = self.store:open()
    local stmt = conn:prepare("SELECT value, deleted, updated FROM book_merged WHERE md5 = ? AND prop = ?;")
    local r = stmt:bind(md5, prop):step()
    stmt:close()
    conn:close()
    if not r then return nil end
    if tonumber(r[2]) == 1 then return "(cleared)" end
    return AnnFormat.decodeValue(r[1]), tonumber(r[3])
end

local MD5 = string.rep("a", 32)

-- Format ------------------------------------------------------------------------------------
do
    check(BookFormat.validValue("status", "complete") and not BookFormat.validValue("status", "done"), "status values")
    check(BookFormat.validValue("rating", 5) and not BookFormat.validValue("rating", 6)
        and not BookFormat.validValue("rating", 2.5), "rating values")
    check(BookFormat.validValue("toc.rolling", { enabled = true, items = { { title = "A", depth = 1, xpointer = "/x" } } }),
        "rolling TOC with XPointers")
    check(not BookFormat.validValue("toc.rolling", { items = { { title = "A", page = 3 } } }), "rolling TOC without XPointer rejected")
    check(not BookFormat.validValue("flows.paging", { items = { { hidden = true, xpointer = "/x" } } }), "paging flows need pages")
    check(BookFormat.validValue("future.thing", { anything = 1 }) and not BookFormat.known("future.thing"),
        "unknown properties accepted, not applied")
    check(BookFormat.segmentSeq(BookFormat.segmentName(42)) == 42 and not BookFormat.segmentSeq("ann-0000000001.jsonl.zst"),
        "segment names")

    local f = TMP .. "/seg.jsonl"
    local function write(lines) S.writeFile(f, table.concat(lines, "\n") .. "\n") end
    local hdr = BookFormat.headerLine("dev1", 1)
    local b = BookFormat.bookLine{ md5 = MD5, title = "T" }
    local p = BookFormat.recordLine{ md5 = MD5, prop = "status", updated = 5, device = "dev1", value_json = '"complete"' }
    local x = BookFormat.recordLine{ md5 = MD5, prop = "rating", updated = 6, device = "dev1" }
    write({ hdr, b, p, x, '{"t":"zz","later":1}', BookFormat.trailerLine(1, 2) })
    local got = {}
    local h = BookFormat.readSegment(f, { record = function(r) got[#got + 1] = r end })
    check(h and h.records == 2 and got[1].value_json == '"complete"' and got[2].t == "x",
        "segment read, unknown record type skipped")
    write({ hdr, b, BookFormat.recordLine{ md5 = MD5, prop = "status", updated = 5, device = "d", value_json = '"done"' },
        BookFormat.trailerLine(1, 1) })
    check(not BookFormat.readSegment(f), "bad status rejects the segment")
    write({ hdr, b, p })
    local _, err = BookFormat.readSegment(f)
    check(err and err:find("truncated"), "truncated segment rejected")
    write({ hdr, p, BookFormat.trailerLine(0, 1) })
    check(not BookFormat.readSegment(f), "record before its book rejected")
end

-- Merge and change detection ----------------------------------------------------------------
do
    local a, b, c = newDev("merge-a"), newDev("merge-b"), newDev("merge-c")
    local function obs(d, values, extra)
        local o = { md5 = MD5, values = values, now = clock, device = d.name }
        for k, v in pairs(extra or {}) do o[k] = v end
        return d.store:observe(o)
    end
    -- A finished the book on 2026-03-01; B opened it later and KOReader set "reading".
    local march = os.time{ year = 2026, month = 3, day = 1, hour = 12 }
    obs(a, { status = "complete", rating = 4, note = false }, { times = { status = march, rating = march } })
    obs(b, { status = "reading", rating = false, note = false }, { times = { status = march + 86400 * 30 } })
    check(a:merged(MD5, "status") == "complete", "first look: A's own status recorded")
    a:send(b, c)
    b:send(a, c)
    for _, d in ipairs({ a, b, c }) do
        check(d:merged(MD5, "status") == "complete", d.name .. ": a first-look 'reading' never beats a real status")
        check(d:merged(MD5, "rating") == 4, d.name .. ": rating from A")
    end
    -- B now applies the merged state, then the user rates the book 2 there.
    local ops = b.store:plan(MD5, { status = "reading", rating = false, note = false })
    check(#ops == 2 and ops[1].prop == "rating" and ops[1].value == 4 and ops[2].prop == "status"
        and ops[2].value == "complete", "plan: rating and status to apply on B")
    b.store:applied(MD5, { status = "complete", rating = 4, note = false })
    tick(10)
    obs(b, { status = "complete", rating = 2, note = "Fine." })
    check(b:send(a, c) == 2, "B sends its two changes")
    check(a:merged(MD5, "rating") == 2 and c:merged(MD5, "note") == "Fine.", "B's rating and review everywhere")
    -- A clears the rating; C, meanwhile, had no idea.
    a.store:applied(MD5, { status = "complete", rating = 2, note = "Fine." })
    tick(10)
    obs(a, { status = "complete", rating = false, note = "Fine." })
    a:send(b, c)
    check(b:merged(MD5, "rating") == "(cleared)" and c:merged(MD5, "rating") == "(cleared)", "a cleared rating is cleared everywhere")
    -- A late old segment can't bring it back
    local stale = TMP .. "/stale.jsonl"
    S.writeFile(stale, table.concat({ BookFormat.headerLine("old", 1), BookFormat.bookLine{ md5 = MD5 },
        BookFormat.recordLine{ md5 = MD5, prop = "rating", updated = clock - 100, device = "old", value_json = "5" },
        BookFormat.trailerLine(1, 1) }, "\n") .. "\n")
    c.store:importSegment(stale, "old", "book-0000000001.jsonl.zst", 1, nil, clock)
    check(c:merged(MD5, "rating") == "(cleared)", "late old rating doesn't come back")
    -- Importing the same segment twice changes nothing
    local before = c.store:counts().outbox
    c.store:importSegment(stale, "old", "book-0000000001.jsonl.zst", 1, nil, clock)
    check(c.store:counts().outbox == before, "importing twice changes nothing")

    -- A missing status isn't a clear; "reading" after none is the weakest.
    tick(10)
    obs(a, { status = false, rating = false, note = "Fine." })
    check(a.store:counts().outbox == 0, "status gone: nothing sent")
    tick(10)
    obs(a, { status = "reading", rating = false, note = "Fine." })
    check(a:merged(MD5, "status") == "complete", "'reading' where there was no status doesn't override")
    -- A deliberate change to reading does.
    tick(10)
    a.store:applied(MD5, { status = "complete" })
    obs(a, { status = "reading" })
    check(a:merged(MD5, "status") == "reading", "changing finished to reading is a change")

    -- Fresh (reset settings): nothing cleared, merged values come back.
    tick(10)
    a.store:applied(MD5, { status = "reading", rating = false, note = "Fine." })
    obs(a, { status = false, rating = false, note = false }, { fresh = true })
    check(a:merged(MD5, "note") == "Fine.", "reset sidecar: review not cleared")
    local ops2 = a.store:plan(MD5, { status = "reading", note = false })
    check(#ops2 == 1 and ops2[1].prop == "note", "reset sidecar: review to put back")

    -- Order independence: three devices' changes in every order give the same state.
    local recs = {}
    local function seg(dev, prop, upd, value)
        local p = TMP .. "/o-" .. dev .. "-" .. prop .. "-" .. upd .. ".jsonl"
        S.writeFile(p, table.concat({ BookFormat.headerLine(dev, 1), BookFormat.bookLine{ md5 = MD5 },
            BookFormat.recordLine{ md5 = MD5, prop = prop, updated = upd, device = dev,
                value_json = value and AnnFormat.encodeValue(value) or nil },
            BookFormat.trailerLine(1, 1) }, "\n") .. "\n")
        recs[#recs + 1] = { path = p, dev = dev, name = BookFormat.segmentName(#recs + 1) }
    end
    seg("x", "meta.title", 100, "One")
    seg("y", "meta.title", 200, "Two")
    seg("z", "meta.title", 200, nil)
    local perms = { { 1, 2, 3 }, { 1, 3, 2 }, { 2, 1, 3 }, { 2, 3, 1 }, { 3, 1, 2 }, { 3, 2, 1 } }
    local results = {}
    for i, perm in ipairs(perms) do
        local d = newDev("perm" .. i)
        for _, k in ipairs(perm) do d.store:importSegment(recs[k].path, recs[k].dev, recs[k].name, 1, nil, 1) end
        results[#results + 1] = tostring(d:merged(MD5, "meta.title"))
    end
    local same = true
    for _, r in ipairs(results) do same = same and r == results[1] end
    check(same and results[1] == "(cleared)", "every order gives the same state (" .. table.concat(results, ",") .. ")")
end

-- A book opened while closed books are read or written ---------------------------------------
do
    local a, b = newDev("midway-a"), newDev("midway-b")
    local pa, pb = {}, {}
    for i = 1, 2 do
        local function data()
            return { partial_md5_checksum = string.rep("e" .. i, 16), doc_props = { title = "T" .. i },
                     summary = { status = "reading", modified = "2026-01-01" } }
        end
        pa[i], pb[i] = a:book("o" .. i, data()), b:book("o" .. i, data())
    end
    a.sync:refresh(); a:run()
    b.sync:refresh(); b:run()
    tick(100)
    for i = 1, 2 do
        local d = readSidecar(pa[i])
        d.summary = { status = "complete", modified = os.date("%Y-%m-%d", clock) }
        writeSidecar(pa[i], d)
    end
    a.sync:refresh(); a:run()
    a:send(b)
    check(b.sync:writeAll(), "writing starts")
    b.ui = { document = { file = pb[2] } }
    b:run()
    check(readSidecar(pb[1]).summary.status == "complete", "the closed one is written")
    check(readSidecar(pb[2]).summary.status == "reading", "the one opened since isn't")
    check(#b.store:toWrite() == 1, "it's still to do")
    b.ui = nil
    -- Its sidecar changes and it's opened once the reading has started.
    local d = readSidecar(pb[2])
    d.summary.rating = 4
    writeSidecar(pb[2], d)
    b.sync:refresh()
    b.ui = { document = { file = pb[2] } }
    b:run()
    check(b:merged(string.rep("e2", 16), "rating") == nil, "nor read")
    b.ui = nil

    -- Something fails while starting: the next try isn't refused.
    local files, toWrite = b.store.files, b.store.toWrite
    b.store.files = function() error("disk I/O error") end
    b.store.toWrite = b.store.files
    check(b.sync:refresh() == false and b.sync:writeAll() == false, "a failed start is reported")
    b.store.files, b.store.toWrite = files, toWrite
    check(b.sync:refresh() and b.sync:writeAll(), "and both can start again")
    b:run()
end

-- Closed books: refresh and writes ---------------------------------------------------------
do
    local a, b = newDev("closed-a"), newDev("closed-b")
    local MD = string.rep("b", 32)
    local props = { title = "Original", authors = "Writer" }
    local pa = a:book("novel", { partial_md5_checksum = MD, doc_props = props,
                                 summary = { status = "reading", modified = "2026-01-01" } })
    local pb = b:book("novel", { partial_md5_checksum = MD, doc_props = props,
                                 summary = { status = "reading", modified = "2026-01-02" } })
    a.sync:refresh(); a:run()
    b.sync:refresh(); b:run()
    check(a.store:files()[pa] and a.store:files()[pa].sig, "refresh: the book file and its sidecar recorded")
    -- The user marks it finished and rates it in A's file browser, and renames it.
    tick(100)
    local data = readSidecar(pa)
    data.summary = { status = "complete", rating = 5, note = "Loved it", modified = "2026-02-02" }
    writeSidecar(pa, data)
    S.mkdirp(sdrDir(pa))
    S.writeFile(sdrDir(pa) .. "/custom_metadata.lua", "return " .. serialize{
        doc_props = props, custom_props = { title = "Better title", series = "Saga" } } .. "\n")
    lfs.touch(sdrDir(pa) .. "/metadata.epub.lua", clock + 5, clock + 5)
    a.sync:refresh(); a:run()
    check(a:merged(MD, "status") == "complete" and a:merged(MD, "meta.title") == "Better title",
        "changes made in the file browser recorded")
    check(a:send(b) == 5, "five changes sent")
    check(b.store:counts().write == 1, "B has a book to write")
    b.sync:afterSync(nil); b:run()
    local s = readSidecar(pb).summary
    check(s.status == "complete" and s.rating == 5 and s.note == "Loved it", "written into B's closed book: "
        .. tostring(s.status) .. ", " .. tostring(s.rating))
    check(s.modified == os.date("%Y-%m-%d", clock), "status date set to when it changed")
    local cm = readCustom(pb)
    check(cm and cm.custom_props.title == "Better title" and cm.custom_props.series == "Saga"
        and cm.doc_props.title == "Original" and cm.doc_props.display_title == nil,
        "custom metadata file created, with the original props kept")
    check(b.cache[pb] == "reset", "file browser cache refreshed")
    local changed_event = false
    for _, ev in ipairs(b.events) do changed_event = changed_event or ev.name == "BookMetadataChanged" end
    check(changed_event, "BookMetadataChanged sent")
    local function invalidated()
        local out = {}
        for _, ev in ipairs(b.events) do
            if ev.name == "InvalidateMetadataCache" then out[#out + 1] = ev.args end
        end
        return out
    end
    check(#invalidated() == 1 and invalidated()[1] == pb, "InvalidateMetadataCache sent for the book's new metadata")
    check(b.store:counts().write == 0 and b.store:counts().outbox == 0, "nothing left to write, nothing echoed back")
    -- Next refresh on B: our own write isn't a change.
    b.sync:refresh(); b:run()
    check(b.store:counts().outbox == 0, "B's refresh after writing finds no changes")

    -- A resets the custom title; B's file loses it, keeps the series.
    tick(100)
    S.writeFile(sdrDir(pa) .. "/custom_metadata.lua", "return " .. serialize{
        doc_props = props, custom_props = { series = "Saga" } } .. "\n")
    lfs.touch(sdrDir(pa) .. "/custom_metadata.lua", clock, clock)
    a.sync:refresh(); a:run()
    check(a:merged(MD, "meta.title") == "(cleared)", "custom title reset recorded as a clear")
    a:send(b)
    b.sync:afterSync(nil); b:run()
    cm = readCustom(pb)
    check(cm and cm.custom_props.title == nil and cm.custom_props.series == "Saga", "custom title removed on B")

    -- A book never opened on B (no sidecar) isn't written.
    local MD2 = string.rep("c", 32)
    local pa2 = a:book("other", { partial_md5_checksum = MD2, doc_props = { title = "Other" },
                                  summary = { status = "complete", modified = "2026-01-01" } })
    a.sync:refresh(); a:run()
    a:send(b)
    S.writeFile(b.dir .. "/books/other.epub", "book")
    b.sync:afterSync(nil); b:run()
    check(not isFile(sdrDir(b.dir .. "/books/other.epub") .. "/metadata.epub.lua"), "no sidecar created for a book not opened here")
    check(pa2, "other book")

    -- A sidecar reset in B's file browser (no summary, reset marker) clears nothing.
    tick(100)
    writeSidecar(pb, { partial_md5_checksum = MD, docsettings_reset_done = true })
    b.sync:refresh(); b:run()
    check(b.store:counts().outbox == 0, "reset sidecar: nothing sent")
    b.sync:afterSync(nil); b:run()
    s = readSidecar(pb).summary
    check(s and s.status == "complete" and s.rating == 5, "reset sidecar: status and rating put back")
    check(#invalidated() == 2, "status and rating only: no InvalidateMetadataCache")

    -- A book deleted from B is forgotten.
    os.remove(pb)
    b.sync:refresh(); b:run()
    check(not b.store:files()[pb], "deleted book forgotten")
end

-- Versions of a book (docs/IDENTITY.md, level 1) ---------------------------------------------------
do
    local a, b = newDev("ver-a"), newDev("ver-b")
    -- A has the file as first downloaded (X); B downloaded it after the
    -- server rewrote it (Y). Both carry the book's UUID.
    local X, Y = string.rep("1", 32), string.rep("2", 32)
    local UUID = "333d496c-0000-4000-8000-000000000001"
    local function ids(d) return IdStore.new{ sq3 = S.SQ3, state_path = d.dir .. "/state.sqlite3" } end
    local function facts(d, list)
        local st = ids(d)
        for _, f in ipairs(list) do
            st:recordScan({ path = "/f/" .. f.md5, md5 = f.md5, size = 1, mtime = 1 },
                { md5 = f.md5, uuids = f.uuids or { UUID }, sig = f.sig or "s1", title = f.title or "Saga",
                  authors = f.authors or "Ann Writer" }, d.name)
        end
        return st:refreshGroups()
    end
    local props = { title = "Saga", authors = "Ann Writer" }
    local pa = a:book("saga", { partial_md5_checksum = X, doc_props = props,
                                summary = { status = "reading", modified = "2026-01-01" } })
    local pb = b:book("saga", { partial_md5_checksum = Y, doc_props = props,
                                summary = { status = "reading", modified = "2026-01-02" } })
    a.sync:refresh(); a:run()
    b.sync:refresh(); b:run()

    -- A finishes and rates the book before either device knows the files are one book.
    tick(100)
    local data = readSidecar(pa)
    data.summary = { status = "complete", rating = 4, modified = "2026-03-01" }
    writeSidecar(pa, data)
    lfs.touch(sdrDir(pa) .. "/metadata.epub.lua", clock, clock)
    a.sync:refresh(); a:run()
    a:send(b)
    b:send(a)
    check(b.store:counts().write == 0, "not joined yet: nothing to write into B's version")
    check(#b.store:plan(Y, { status = "reading", rating = false }) == 0, "not joined yet: nothing to apply")

    -- The identity facts arrive: X and Y are one book.
    local changed = facts(b, { { md5 = X }, { md5 = Y } })
    check(changed[X] and changed[Y], "groups: both files joined")
    check(next(ids(b):refreshGroups()) == nil, "groups: refreshing again changes nothing")
    local all = b.store:regroup(changed)
    check(all[X] and all[Y], "regroup returns the versions")
    check(b.store:counts().write == 1, "joined: B's version has values to write")
    b.sync:afterSync(nil); b:run()
    local s = readSidecar(pb).summary
    check(s.status == "complete" and s.rating == 4, "A's status and rating written into B's version: "
        .. tostring(s.status) .. ", " .. tostring(s.rating))
    check(b.store:counts().outbox == 0, "nothing recorded under B's MD5 for values that came from A's")

    -- B puts it on hold and clears the rating: A gets both, through its own version.
    facts(a, { { md5 = X }, { md5 = Y } })
    tick(100)
    data = readSidecar(pb)
    data.summary = { status = "abandoned", modified = "2026-04-01" }
    writeSidecar(pb, data)
    lfs.touch(sdrDir(pb) .. "/metadata.epub.lua", clock, clock)
    b.sync:refresh(); b:run()
    check(b:merged(Y, "status") == "abandoned" and b:merged(Y, "rating") == "(cleared)",
        "B's changes recorded under its own MD5")
    check(b:merged(X, "status") == "complete", "A's records untouched on B")
    b:send(a)
    a.sync:afterSync(nil); a:run()
    s = readSidecar(pa).summary
    check(s.status == "abandoned" and s.rating == nil, "B's status and cleared rating reach A's version")
    check(a.store:counts().outbox == 0 and a.store:counts().write == 0, "nothing echoed back from A")

    -- Both versions on one device: a change in one is written into the other.
    do
        local px = b:book("saga-x", { partial_md5_checksum = X, doc_props = props,
                                      summary = { status = "abandoned", modified = "2026-04-01" } })
        b.sync:refresh(); b:run()
        b.sync:writeAll(); b:run()
        check(b.store:counts().write == 0, "both versions alike: nothing to write")
        tick(100)
        data = readSidecar(px)
        data.summary = { status = "complete", rating = 5, modified = "2026-05-01" }
        writeSidecar(px, data)
        lfs.touch(sdrDir(px) .. "/metadata.epub.lua", clock, clock)
        b.sync:refresh(); b:run()
        check(b.store:counts().write == 1, "changed in one version: the other to write (" .. b.store:counts().write .. ")")
        local on = false
        b.sync.deps.enabled = function() return on end
        check(b.sync:writeAll() == false, "not while book data is off")
        on = true
        b.sync:writeAll(); b:run()
        s = readSidecar(pb).summary
        check(s.status == "complete" and s.rating == 5 and b.store:counts().write == 0, "written: "
            .. tostring(s.status) .. ", " .. tostring(s.rating))
        b.sync.deps.enabled = nil
    end

    -- A clear isn't lost when the book's own MD5 already holds an older clear.
    tick(100)
    local MP, MQ = string.rep("3", 32), string.rep("4", 32)
    local d = newDev("ver-c")
    local function obs(md5, values) return d.store:observe{ md5 = md5, values = values, now = clock, device = "c" } end
    obs(MP, { rating = 3 })
    tick(1)
    obs(MP, { rating = false }) -- cleared under P
    tick(1)
    local seg = TMP .. "/ver-q.jsonl"
    S.writeFile(seg, table.concat({ BookFormat.headerLine("q", 1), BookFormat.bookLine{ md5 = MQ },
        BookFormat.recordLine{ md5 = MQ, prop = "rating", updated = clock, device = "q", value_json = "5" },
        BookFormat.trailerLine(1, 1) }, "\n") .. "\n")
    d.store:importSegment(seg, "q", BookFormat.segmentName(900), 1, nil, clock)
    d.store:regroup(facts(d, { { md5 = MP, uuids = { "0000aaaa-0000-4000-8000-000000000002" } }, { md5 = MQ, uuids = { "0000aaaa-0000-4000-8000-000000000002" } } }))
    local ops = d.store:plan(MP, { rating = false })
    check(#ops == 1 and ops[1].value == 5, "the other version's newer rating applies")
    d.store:applied(MP, { rating = 5 })
    tick(10)
    obs(MP, { rating = false })
    check(#d.store:plan(MP, { rating = false }) == 0, "clearing it again sticks")

    -- A change made after applying a record from a device whose clock runs
    -- ahead isn't undone: it's stamped after that record.
    do
        local MC = string.rep("5", 32)
        local c = newDev("clock")
        local function o(values) return c.store:observe{ md5 = MC, values = values, now = clock, device = "c" } end
        o({ rating = 3, note = "fine" })
        local ahead = clock + 100000
        local fseg = TMP .. "/clock-ahead.jsonl"
        S.writeFile(fseg, table.concat({ BookFormat.headerLine("z", 1), BookFormat.bookLine{ md5 = MC },
            BookFormat.recordLine{ md5 = MC, prop = "rating", updated = ahead, device = "z", value_json = "5" },
            BookFormat.recordLine{ md5 = MC, prop = "note", updated = ahead, device = "z", value_json = '"great"' },
            BookFormat.trailerLine(1, 2) }, "\n") .. "\n")
        c.store:importSegment(fseg, "z", BookFormat.segmentName(901), 1, nil, clock)
        check(#c.store:plan(MC, { rating = 3, note = "fine" }) == 2, "the other device's values apply")
        c.store:applied(MC, { rating = 5, note = "great" })
        tick(10)
        local r = o({ rating = 2, note = false })
        check(r.changed == 2, "changes recorded though the merged record is dated later")
        check(#c.store:plan(MC, { rating = 2, note = false }) == 0, "the changes aren't undone")
        local cc = S.SQ3.open(c.store.state_path)
        check(tonumber(cc:rowexec("SELECT updated FROM book_merged WHERE md5 = '" .. MC .. "' AND prop = 'rating'")) == ahead + 1,
            "stamped just after the record it was made from")
        cc:close()
        -- A value this device never applied still loses to the later record.
        local MD = string.rep("6", 32)
        c.store:observe{ md5 = MD, values = { rating = 1 }, now = clock, device = "c" }
        S.writeFile(fseg, table.concat({ BookFormat.headerLine("z", 2), BookFormat.bookLine{ md5 = MD },
            BookFormat.recordLine{ md5 = MD, prop = "rating", updated = ahead, device = "z", value_json = "5" },
            BookFormat.trailerLine(1, 1) }, "\n") .. "\n")
        c.store:importSegment(fseg, "z", BookFormat.segmentName(902), 1, nil, clock)
        tick(10)
        c.store:observe{ md5 = MD, values = { rating = 4 }, now = clock, device = "c" }
        local ops2 = c.store:plan(MD, { rating = 4 })
        check(#ops2 == 1 and ops2[1].value == 5, "a change not made from the later record still loses to it")
    end

    -- Positions cross only versions with the same body: a handmade TOC
    -- made on one applies to the other.
    local toc = { enabled = true, items = { { title = "One", depth = 1, xpointer = "/body/DocFragment[2]" } } }
    obs(MQ, { ["toc.rolling"] = toc })
    ops = d.store:plan(MP, { ["toc.rolling"] = false })
    check(#ops == 1 and ops[1].prop == "toc.rolling" and ops[1].value.items[1].title == "One",
        "handmade TOC shared by versions with the same body")
    -- Another edition (a different body) under the same ID: it stays with its file.
    local MV, MW = string.rep("a", 32), string.rep("b", 32)
    local ed = "0000aaaa-0000-4000-8000-000000000004"
    facts(d, { { md5 = MV, uuids = { ed }, sig = "s1" }, { md5 = MW, uuids = { ed }, sig = "s2" } })
    obs(MW, { ["toc.rolling"] = toc, ["flows.rolling"] = { enabled = true, items = {} } })
    obs(MW, { status = "complete" })
    ops = d.store:plan(MV, { ["toc.rolling"] = false, ["flows.rolling"] = false, status = "reading" })
    check(#ops == 1 and ops[1].prop == "status", "another edition: its status applies, not its TOC or flows")

    -- Guards: unrelated books sharing a UUID by mistake aren't joined.
    local MR, MS = string.rep("5", 32), string.rep("6", 32)
    obs(MR, { status = "complete" })
    local ch = facts(d, { { md5 = MR, uuids = { "0000aaaa-0000-4000-8000-000000000003" }, title = "One Book", authors = "Someone", sig = "g1" },
                          { md5 = MS, uuids = { "0000aaaa-0000-4000-8000-000000000003" }, title = "Another", authors = "Else", sig = "g2" } })
    check(not ch[MR] and not ch[MS], "guarded group not joined")
    check(#d.store:plan(MS, { status = "reading" }) == 0, "guarded group: nothing applied")

    -- A third file joins P and Q: all three are refreshed.
    local MT = string.rep("7", 32)
    ch = facts(d, { { md5 = MT, uuids = { "0000aaaa-0000-4000-8000-000000000002" } } })
    check(ch[MP] and ch[MQ] and ch[MT], "a new version refreshes the whole group")
end

-- The open book ------------------------------------------------------------------------------
do
    local a, b = newDev("open-a"), newDev("open-b")
    local MD = string.rep("e", 32)
    local XP1, XP2 = "/body/DocFragment[2]/body/h1/text().0", "/body/DocFragment[9]/body/h1/text().0"
    local pa = a:book("tome", { partial_md5_checksum = MD, doc_props = { title = "Tome" },
                                summary = { status = "complete", modified = "2026-01-01" } })
    a.sync:refresh(); a:run()
    -- A builds a handmade table of contents in the reader.
    local function reader(dev, path, summary, toc)
        local doc = { partial_md5_checksum = MD, summary = summary }
        local ui = {
            rolling = true, document = { file = path }, doc_props = { title = "Tome", display_title = "Tome" },
            doc_settings = { readSetting = function(_, k) return doc[k] end, saveSetting = function(_, k, v) doc[k] = v end,
                             getCustomMetadataFile = function() end },
            handmade = { toc = toc or {}, toc_enabled = toc ~= nil, flow_points = {}, flows_enabled = false,
                         calls = 0,
                         updateHandmagePages = function(h) for _, it in ipairs(h.toc) do it.page = 7 end end,
                         setupFlows = function(h) h.calls = h.calls + 1 end,
                         setupToc = function(h) h.calls = h.calls + 1 end },
            handleEvent = function(self, ev) self.events = self.events or {}; table.insert(self.events, ev.name) end,
        }
        ui.dialog = ui
        ui._doc = doc
        dev.ui = ui
        return ui
    end
    local ua = reader(a, pa, { status = "complete", modified = "2026-01-01" },
        { { title = "Part one", depth = 1, page = 3, xpointer = XP1 }, { title = "Part two", depth = 1, page = 90, xpointer = XP2 } })
    a.sync:onReadSettings(ua, { readSetting = function(_, k) return ua._doc[k] end })
    a.sync:onReaderReady(ua)
    tick(5)
    a.sync:onClose(ua)
    local v = a:merged(MD, "toc.rolling")
    check(type(v) == "table" and v.enabled == true and #v.items == 2 and v.items[1].page == nil
        and v.items[2].xpointer == XP2, "handmade TOC recorded without layout-dependent page numbers")
    a:send(b)

    -- B opens the book for the first time: KOReader sets "reading".
    local pb = b:book("tome", { partial_md5_checksum = MD, doc_props = { title = "Tome" } })
    local ub = reader(b, pb, nil, nil)
    b.sync:onReadSettings(ub, { readSetting = function(_, k) return ub._doc[k] end })
    ub._doc.summary = { status = "reading", modified = os.date("%Y-%m-%d", clock) } -- what ReaderUI does next
    b.sync:onReaderReady(ub)
    check(ub._doc.summary.status == "complete", "opened book: 'complete' from A applied, not KOReader's 'reading'")
    check(#ub.handmade.toc == 2 and ub.handmade.toc_enabled and ub.handmade.toc[1].page == 7,
        "opened book: handmade TOC applied, page numbers recomputed")
    check(ub.handmade.calls == 2 and ub.events and ub.events[1] == "UpdateToc", "TOC set up and UpdateToc sent")
    check(b.cache[pb] and b.cache[pb].status == "complete", "file browser cache updated for the open book")
    tick(5)
    b.sync:onClose(ub)
    check(b.store:counts().outbox == 0, "nothing echoed back on close")

    -- While B reads, A renames the book and edits the TOC; B applies live after a sync.
    tick(5)
    a.ui = nil
    S.mkdirp(sdrDir(pa))
    S.writeFile(sdrDir(pa) .. "/custom_metadata.lua", "return " .. serialize{
        doc_props = { title = "Tome" }, custom_props = { title = "The Tome" } } .. "\n")
    local da = readSidecar(pa)
    da.handmade_toc = { { title = "Part one", depth = 1, page = 3, xpointer = XP1 } }
    da.handmade_toc_enabled = true
    writeSidecar(pa, da)
    lfs.touch(sdrDir(pa) .. "/metadata.epub.lua", clock + 9, clock + 9)
    a.sync:refresh(); a:run()
    check(a:send(b) == 2, "A sends the new title and TOC")
    ub = reader(b, pb, { status = "complete", modified = "2026-01-01" },
        { { title = "Part one", depth = 1, page = 3, xpointer = XP1 }, { title = "Part two", depth = 1, page = 90, xpointer = XP2 } })
    b.sync.loaded = nil
    b.sync:afterSync({ book_affected = { [MD] = true } }); b:run()
    check(#ub.handmade.toc == 1, "open book: TOC change applied live")
    check(ub.doc_props.title == "The Tome" and ub.doc_props.display_title == "The Tome", "open book: title updated")
    local cm = readCustom(pb)
    check(cm and cm.custom_props.title == "The Tome", "open book: custom metadata file written")
end

-- Reading progress (percent_finished, for display only) ----------------------------------
do
    check(BookFormat.known("progress") and BookFormat.CLOSED_PROPS.progress and not BookFormat.isGroupProp("progress")
        and BookFormat.isPositionProp("progress"), "progress: known, written into closed books, shared by matching versions")
    check(BookFormat.validValue("progress", 0.5) and not BookFormat.validValue("progress", 1.5)
        and not BookFormat.validValue("progress", "half"), "progress: a number from 0 to 1")
    check(BookFormat.progressValue(0.123456) == BookFormat.progressValue(0.12351) and BookFormat.progressValue(2) == 1
        and BookFormat.progressValue(-1) == nil and BookFormat.progressValue(nil) == nil, "progress rounded and checked")

    local a, b = newDev("prog-a"), newDev("prog-b")
    local MD = string.rep("9", 32)
    local XA, XB = "/body/DocFragment[20]/body/p/text().0", "/body/DocFragment[3]/body/p/text().0"
    local pa = a:book("saga", { partial_md5_checksum = MD, summary = { status = "reading", modified = "2026-01-01" },
                                percent_finished = 0.1, last_xpointer = XB })
    local pb = b:book("saga", { partial_md5_checksum = MD, summary = { status = "reading", modified = "2026-01-01" },
                                percent_finished = 0.1, last_xpointer = XB })
    a.sync:refresh(); a:run()
    b.sync:refresh(); b:run()
    a:send(b); b:send(a)

    -- A reads on to 42% (KOReader saves the place and the progress on closing).
    tick(100)
    local da = readSidecar(pa)
    da.percent_finished, da.last_xpointer = 0.42, XA
    writeSidecar(pa, da)
    lfs.touch(sdrDir(pa) .. "/metadata.epub.lua", clock, clock)
    a.sync:refresh(); a:run()
    check(a:merged(MD, "progress") == BookFormat.progressValue(0.42), "progress from a closed book recorded")
    check(a:send(b) == 1, "progress sent, not the position")
    b.sync:afterSync(nil); b:run()
    local db = readSidecar(pb)
    check(db.percent_finished == BookFormat.progressValue(0.42), "written into B's closed book: " .. tostring(db.percent_finished))
    check(db.last_xpointer == XB, "B's place left alone (progress sync's)")
    check(b.store:counts().write == 0 and b.store:counts().outbox == 0, "nothing left to write, nothing echoed back")
    b.sync:refresh(); b:run()
    check(b.store:counts().outbox == 0, "B's refresh after writing finds no changes")

    -- B opens the book: its place is still its own (10%) until progress sync
    -- moves it. Closing without moving sends nothing, and A's progress goes back in.
    local function reader(dev, path, live)
        local doc = readSidecar(path)
        local ui = {
            rolling = true, document = { file = path }, doc_props = { title = "Saga" },
            doc_settings = { readSetting = function(_, k) return doc[k] end, saveSetting = function(_, k, v) doc[k] = v end,
                             getCustomMetadataFile = function() end },
            view = { footer = { percent_finished = live } },
        }
        ui.dialog = ui
        ui._doc = doc
        dev.ui = ui
        return ui
    end
    local function close(dev, ui)
        ui._doc.percent_finished = ui.view.footer.percent_finished -- KOReader saves it
        writeSidecar(ui.document.file, ui._doc)
        dev.sync:onClose(ui)
        dev.ui = nil
    end
    tick(100)
    local ub = reader(b, pb, 0.1)
    b.sync:onReadSettings(ub, { readSetting = function(_, k) return ub._doc[k] end })
    b.sync:onReaderReady(ub)
    b.sync:collect()
    check(b.store:counts().outbox == 0, "opened, not moved: B's older place isn't sent")
    tick(5)
    close(b, ub)
    check(b.store:counts().outbox == 0, "closed without moving: nothing sent")
    check(a:merged(MD, "progress") == b:merged(MD, "progress"), "B's merged progress is still A's")
    b.sync:refresh(); b:run()
    check(b.store:counts().outbox == 0, "closed without moving: the sidecar's own progress isn't a change")
    b.sync:afterSync(nil); b:run()
    check(readSidecar(pb).percent_finished == BookFormat.progressValue(0.42), "A's progress put back after closing")

    -- B opens it again; progress sync moves it on, and B reads to 60%.
    tick(100)
    ub = reader(b, pb, 0.42)
    b.sync:onReaderReady(ub)
    tick(5)
    ub.view.footer.percent_finished = 0.6
    close(b, ub)
    check(b:merged(MD, "progress") == BookFormat.progressValue(0.6), "moved while open: recorded")
    b:send(a)
    a.sync:afterSync(nil); a:run()
    check(readSidecar(pa).percent_finished == BookFormat.progressValue(0.6), "written into A's closed book")
    -- Moving back to where it opened still counts.
    tick(100)
    ub = reader(b, pb, 0.6)
    b.sync:onReaderReady(ub)
    ub.view.footer.percent_finished = 0.7
    b.sync:collect()
    ub.view.footer.percent_finished = 0.6
    tick(5)
    close(b, ub)
    check(b:merged(MD, "progress") == BookFormat.progressValue(0.6), "moved and back: the place it ended at")
    b:send(a)

    -- A cleared progress is taken out of a book without a status.
    do
        local c, d = newDev("prog-c"), newDev("prog-d")
        local MD4 = string.rep("7", 32)
        local pd = d:book("cleared", { partial_md5_checksum = MD4, percent_finished = 0.3, last_page = 3 })
        d.sync:refresh(); d:run(); d:send(c)
        check(d:merged(MD4, "progress") ~= nil, "progress without a status is known")
        c.store:observe{ md5 = MD4, values = { progress = 0.5 }, now = clock + 5, device = c.name }
        c.store:observe{ md5 = MD4, values = { progress = false }, now = clock + 6, device = c.name }
        c:send(d)
        d.sync:writeAll(); d:run()
        check(readSidecar(pd).percent_finished == nil, "a cleared progress is removed though there's no status")
        check(d.store:counts().write == 0, "and that's done")
    end

    -- Not into a book without a status (ZenOS would show it as being read).
    local MD3 = string.rep("8", 32)
    local p3a = a:book("fresh", { partial_md5_checksum = MD3, summary = { status = "reading", modified = "2026-01-01" },
                                  percent_finished = 0.3 })
    local p3b = b:book("fresh", { partial_md5_checksum = MD3 })
    a.sync:refresh(); a:run()
    b.sync:refresh(); b:run()
    -- Marked unread (Athenaeum's button): no device has a status for it.
    tick(5)
    a.store:setBook(MD3, { status = false }, { now = clock, device = "prog-a" })
    a:send(b)
    check(b.store:counts().write == 0, "a book without a status: nothing to write")
    b.sync:afterSync(nil); b:run()
    check(readSidecar(p3b).percent_finished == nil, "no progress written into a book without a status")
    check(p3a, "book")

    -- KOReader's "Reset settings" (place kept, reset marker) clears nothing.
    tick(100)
    writeSidecar(pb, { partial_md5_checksum = MD, docsettings_reset_done = true, last_xpointer = XA })
    b.sync:refresh(); b:run()
    check(b.store:counts().outbox == 0, "reset settings: nothing sent")

    -- ZenOS's "mark unread" (status, progress and place removed) clears it everywhere.
    tick(100)
    da = readSidecar(pa)
    da.summary.status, da.percent_finished, da.last_xpointer = nil, nil, nil
    writeSidecar(pa, da)
    lfs.touch(sdrDir(pa) .. "/metadata.epub.lua", clock, clock)
    a.sync:refresh(); a:run()
    check(a:merged(MD, "progress") == "(cleared)", "mark unread: progress cleared")
    check(a:merged(MD, "status") == "reading", "mark unread: the status isn't (as before)")
    writeSidecar(pb, { partial_md5_checksum = MD, summary = { status = "complete", modified = "2026-01-01" },
                       percent_finished = 0.6, last_xpointer = XA })
    b.sync:refresh(); b:run()
    a:send(b)
    b.sync:afterSync(nil); b:run()
    db = readSidecar(pb)
    check(db.percent_finished == nil and db.last_xpointer == XA and db.summary.status == "complete",
        "the clear removes B's progress, not its place or status")
end

-- Reading position: left to KOReader's progress sync -----------------------------------
do
    check(BookFormat.known("pos.rolling") and BookFormat.known("pos.paging") and not BookFormat.known("pos.other")
        and not BookFormat.CLOSED_PROPS["pos.rolling"], "position: still known (older versions send it), not written")
    check(BookFormat.validValue("pos.rolling", "/body/x") and not BookFormat.validValue("pos.rolling", "")
        and BookFormat.validValue("pos.paging", 3) and not BookFormat.validValue("pos.paging", 0)
        and not BookFormat.validValue("pos.paging", 2.5), "position: an XPointer or a page number")

    local a, b, old = newDev("pos-a"), newDev("pos-b"), newDev("pos-old")
    local MD = string.rep("6", 32)
    local X1, X2, X3 = "/body/DocFragment[2]/body/p/text().0", "/body/DocFragment[9]/body/p/text().0",
        "/body/DocFragment[15]/body/p/text().0"
    local function start(dev)
        local p = dev:book("pos", { partial_md5_checksum = MD, summary = { status = "reading", modified = "2026-01-01" },
                                    percent_finished = 0.1, last_xpointer = X1 })
        dev.sync:refresh(); dev:run()
        return p
    end
    local pa, pb = start(a), start(b)
    a:send(b); b:send(a)
    check(a:merged(MD, "pos.rolling") == nil, "closed book: no position recorded")

    -- A reads on in a closed book: only the progress goes to B.
    tick(100)
    local da = readSidecar(pa)
    da.percent_finished, da.last_xpointer = 0.4, X2
    writeSidecar(pa, da)
    lfs.touch(sdrDir(pa) .. "/metadata.epub.lua", clock, clock)
    a.sync:refresh(); a:run()
    check(a:merged(MD, "pos.rolling") == nil, "closed book read on: still no position recorded")
    check(a:send(b) == 1, "only the progress sent")
    b.sync:afterSync(nil); b:run()
    local db = readSidecar(pb)
    check(db.percent_finished == 0.4 and db.last_xpointer == X1, "progress written, B's place kept")

    -- A reads on in the open book: the progress is recorded, the place isn't.
    tick(100)
    local doc = readSidecar(pa)
    local ua = {
        document = { file = pa }, doc_props = { title = "Pos" },
        doc_settings = { readSetting = function(_, k) return doc[k] end, saveSetting = function(_, k, v) doc[k] = v end,
                         getCustomMetadataFile = function() end },
        view = { footer = { percent_finished = 0.4 } },
        rolling = { xpointer = X2, getLastProgress = function(r) return r.xpointer end },
    }
    ua.dialog = ua
    a.ui = ua
    a.sync:onReaderReady(ua)
    tick(5)
    ua.view.footer.percent_finished, ua.rolling.xpointer = 0.7, X3
    doc.percent_finished, doc.last_xpointer = 0.7, X3
    writeSidecar(pa, doc)
    a.sync:onClose(ua)
    a.ui = nil
    check(a:merged(MD, "progress") == 0.7 and a:merged(MD, "pos.rolling") == nil,
        "open book: progress recorded, no position")
    a:send(b)
    b.sync:afterSync(nil); b:run()
    db = readSidecar(pb)
    check(db.percent_finished == 0.7 and db.last_xpointer == X1, "B gets the progress, keeps its place")

    -- A device before 0.90.9 still sends positions: merged quietly, never written.
    tick(100)
    local po = start(old)
    old.store:observe{ md5 = MD, values = { ["pos.rolling"] = X3, progress = 0.8 },
                       times = { ["pos.rolling"] = clock, progress = clock }, now = clock, device = "pos-old" }
    old:send(b)
    check(b:merged(MD, "pos.rolling") == X3, "an older version's position merges")
    b.sync:afterSync(nil); b:run()
    db = readSidecar(pb)
    check(db.percent_finished == 0.8 and db.last_xpointer == X1, "its progress written, its position not")
    check(b.store:counts().write == 0, "nothing left to write")
    check(po, "book")

    -- Paging books: the page isn't written either.
    local MP = string.rep("5", 32)
    local qa = a:book("scan", { partial_md5_checksum = MP, summary = { status = "reading", modified = "2026-01-01" },
                                percent_finished = 0.2, last_page = 4 })
    local qb = b:book("scan", { partial_md5_checksum = MP, summary = { status = "reading", modified = "2026-01-01" },
                                percent_finished = 0.2, last_page = 4 })
    a.sync:refresh(); a:run()
    b.sync:refresh(); b:run()
    a:send(b); b:send(a)
    tick(100)
    local dq = readSidecar(qa)
    dq.percent_finished, dq.last_page = 0.5, 40
    writeSidecar(qa, dq)
    lfs.touch(sdrDir(qa) .. "/metadata.epub.lua", clock, clock)
    a.sync:refresh(); a:run()
    a:send(b)
    b.sync:afterSync(nil); b:run()
    local dqb = readSidecar(qb)
    check(dqb.percent_finished == 0.5 and dqb.last_page == 4, "paging: progress written, the page kept")
end

-- Upgrading from 0.4.1: books already read before progress was synced --------------------
do
    local a = newDev("prog-upgrade")
    local MD = string.rep("7", 32)
    local p = a:book("old", { partial_md5_checksum = MD, summary = { status = "reading", modified = "2026-01-01" },
                              percent_finished = 0.35 })
    lfs.touch(sdrDir(p) .. "/metadata.epub.lua", 1000, 1000)
    a.sync:refresh(); a:run()
    a:send()
    -- What 0.4.1 left: no progress recorded, and a signature without the version.
    local conn = a.store:open()
    conn:exec("DELETE FROM book_merged WHERE prop = 'progress'; DELETE FROM book_local WHERE prop = 'progress';"
        .. " DELETE FROM book_outbox;")
    local old_sig = a.sync:signature(p):gsub("^v%d+|", "")
    local up = conn:prepare("UPDATE book_files SET sig = ? WHERE path = ?;")
    up:bind(old_sig, p):step()
    up:close()
    conn:close()
    a.store:forgetListed()
    tick(100)
    a.sync:refresh(); a:run()
    local v, upd = a:merged(MD, "progress")
    check(v == BookFormat.progressValue(0.35), "upgrade: an unchanged book's progress is read once more: " .. tostring(v))
    check(upd == 1000, "upgrade: dated from the sidecar, not now (" .. tostring(upd) .. ")")
    check(a.store:counts().outbox == 1, "upgrade: only the progress is sent")
    a:send()
    a.sync:refresh(); a:run()
    check(a.store:counts().outbox == 0, "upgrade: read once, not every sync")
end

-- Unread: a cleared status (a cloud book marked unread in Athenaeum) ----------------------
do
    local a, b = newDev("unread-a"), newDev("unread-b")
    local MD = string.rep("e", 32)
    local pa = a:book("unread", { partial_md5_checksum = MD, doc_props = { title = "Unread" },
                                  summary = { status = "complete", rating = 4, modified = "2026-01-01" } })
    local pb = b:book("unread", { partial_md5_checksum = MD, doc_props = { title = "Unread" },
                                  percent_finished = 0.5, last_xpointer = "/body/x",
                                  summary = { status = "complete", rating = 4, modified = "2026-01-01" } })
    a.sync:refresh(); a:run()
    b.sync:refresh(); b:run()
    a:send(b)
    b:send(a)
    tick(100)
    local done = a.store:setBook(MD, { status = false }, { now = clock, device = "unread-a" })
    check(done.changed == 1 and a:merged(MD, "status") == "(cleared)", "status cleared: marked unread")
    check(a.store:statusCleared(MD), "marked unread")
    check(a:send(b) == 1, "the clear sent")
    b.sync:afterSync(nil); b:run()
    local sb = readSidecar(pb).summary
    check(sb.status == nil and sb.rating == 4, "B's closed book: status removed, rating kept")
    check(readSidecar(pb).percent_finished == nil and readSidecar(pb).last_xpointer == "/body/x",
        "and its progress, or ZenOS would show it as being read; the place kept")
    b.sync:refresh(); b:run()
    check(b.store:counts().outbox == 0 and b.store:counts().write == 0, "B: nothing echoed, nothing left to write")

    -- B opens it: KOReader sets "reading", which this time is the user's.
    tick(100)
    local doc = { partial_md5_checksum = MD, summary = sb }
    local ub = {
        rolling = true, document = { file = pb }, doc_props = { title = "Unread" },
        doc_settings = { readSetting = function(_, k) return doc[k] end, saveSetting = function(_, k, v) doc[k] = v end,
                         getCustomMetadataFile = function() end },
        handleEvent = function() end,
    }
    ub.dialog = ub
    b.ui = ub
    b.cache[pb] = nil -- the stand-in cache was reset by the write
    b.sync:onReadSettings(ub, { readSetting = function(_, k) return doc[k] end })
    doc.summary = { status = "reading", rating = 4, modified = os.date("%Y-%m-%d", clock) } -- what ReaderUI does next
    b.sync:onReaderReady(ub)
    check(doc.summary.status == "reading", "opened after being marked unread: reading")
    local v, upd = b:merged(MD, "status")
    check(v == "reading" and upd > clock - 100, "recorded as a change made now (" .. tostring(v) .. ")")
    check(not b.store:statusCleared(MD), "no longer unread")
    tick(5)
    b.sync:onClose(ub)
    b.ui = nil
    check(b:send(a) == 1, "the reading sent")
    a.sync:afterSync(nil); a:run()
    check(readSidecar(pa).summary.status == "reading", "A's closed book: reading")

    -- Marked unread while open elsewhere: the open book keeps its status.
    tick(100)
    a.store:setBook(MD, { status = false }, { now = clock, device = "unread-a" })
    a:send(b)
    doc.summary = { status = "reading", modified = os.date("%Y-%m-%d", clock) }
    b.ui = ub
    b.sync:afterSync({ book_affected = { [MD] = true } }); b:run()
    check(doc.summary.status == "reading", "the open book keeps its status while it's read")
    b.ui = nil
end

-- Books never opened here: the library's files (from Athenaeum) ---------------------------
do
    local a, b = newDev("unopened-a"), newDev("unopened-b")
    local MD = string.rep("d", 32)
    -- A has the book downloaded but never opened: not in the history.
    local pa = a.dir .. "/books/unopened.epub"
    S.writeFile(pa, "book")
    local spare = a.dir .. "/books/no-sidecar.epub"
    S.writeFile(spare, "book")
    -- B has read it.
    local pb = b:book("unopened", { partial_md5_checksum = MD, doc_props = { title = "Unopened" },
                                    summary = { status = "reading", modified = "2026-01-01" } })
    b.sync:refresh(); b:run()
    -- A marks it finished from the file browser: a sidecar with the summary
    -- only (no MD5, no doc_props), as KOReader's status buttons make it.
    tick(100)
    writeSidecar(pa, { summary = { status = "complete", rating = 4, modified = os.date("%Y-%m-%d", clock) } })
    local md5_asked = {}
    a.sync.deps.partial_md5 = function(path) md5_asked[#md5_asked + 1] = path return path == pa and MD or nil end
    a.sync:refresh(); a:run()
    check(a.store:counts().outbox == 0, "without the library's files: the unopened book isn't looked at")
    a.sync.deps.library_files = function() error("Athenaeum bug") end
    a.sync:refresh(); a:run()
    check(not a.sync.refreshing and a.store:counts().outbox == 0, "the library failing: refresh still finishes")
    a.sync.deps.library_files = function() return { pa, spare, pa } end
    a.sync:refresh(); a:run()
    check(a:merged(MD, "status") == "complete" and a:merged(MD, "rating") == 4,
        "status and rating set on an unopened library book recorded, under the file's MD5")
    check(a.store:files()[pa] and a.store:files()[pa].md5 == MD, "the book is known from now on")
    check(#md5_asked == 1 and md5_asked[1] == pa, "the file's MD5 read only for the sidecar without one")
    check(a:send(b) == 2, "status and rating sent")
    b.sync:afterSync(nil); b:run()
    local sb = readSidecar(pb).summary
    check(sb.status == "complete" and sb.rating == 4, "written into the other device's copy")
    -- Unchanged: not read again.
    md5_asked = {}
    a.sync:refresh(); a:run()
    check(#md5_asked == 0 and a.store:counts().outbox == 0, "unchanged sidecar: not read again")
    -- A sidecar without an MD5 whose file can't be read: skipped.
    local other = a.dir .. "/books/unreadable.epub"
    S.writeFile(other, "book")
    writeSidecar(other, { summary = { status = "abandoned", modified = "2026-02-02" } })
    a.sync.deps.library_files = function() return { other } end
    a.sync:refresh(); a:run()
    check(a.store:files()[other] == nil and a.store:counts().outbox == 0, "no MD5 to be had: skipped")
end

-- ZenOS's metadata editor (concordance/book/metadatahook.lua) -----------------------------------
do
    local MetadataHook = require("concordance/book/metadatahook")
    local isEpub = function(file) return file:sub(-5) == ".epub" end
    local Service = { editsEmbedded = isEpub }
    local active = true
    check(MetadataHook.install(Service, { active = function() return active end, logger = quiet }),
        "hook installed")
    check(not MetadataHook.install(Service, { active = function() return true end }), "installed once")
    check(not Service.editsEmbedded("/b/x.epub"), "book data syncs: an EPUB's edits kept in custom metadata")
    active = false
    check(Service.editsEmbedded("/b/x.epub"), "no server: ZenOS decides (in the file)")
    check(not Service.editsEmbedded("/b/x.pdf"), "no server: ZenOS decides (not a PDF)")
    MetadataHook.uninstall(Service)
    MetadataHook.install(Service, { active = function() error("boom") end, logger = quiet })
    check(Service.editsEmbedded("/b/x.epub"), "failing to decide: ZenOS decides")
    MetadataHook.uninstall(Service)
    check(Service.editsEmbedded == isEpub and Service._concordance_edits_embedded == nil, "uninstalled")
    check(not MetadataHook.install({}, { active = function() return true end, logger = quiet }),
        "ZenOS without editsEmbedded: not installed")

    -- An edit with the hook in place: ZenOS keeps it in custom metadata
    -- with the overrides already there (service.lua, prepare_custom), so
    -- the edit is sent and nothing is cleared. (Without the hook, ZenOS
    -- rewrote the EPUB and removed custom_metadata.lua: the title and series
    -- were sent as clears, the authors never.)
    local a, b = newDev("zen-a"), newDev("zen-b")
    local MD = string.rep("d", 32)
    local props = { title = "Original", authors = "Writer" }
    local pa = a:book("novel", { partial_md5_checksum = MD, doc_props = props,
                                 summary = { status = "reading", modified = "2026-01-01" } })
    local pb = b:book("novel", { partial_md5_checksum = MD, doc_props = props,
                                 summary = { status = "reading", modified = "2026-01-01" } })
    a.sync:refresh(); a:run(); b.sync:refresh(); b:run()
    tick(100)
    S.writeFile(sdrDir(pa) .. "/custom_metadata.lua", "return " .. serialize{
        doc_props = props, custom_props = { title = "Better title", series = "Saga" } } .. "\n")
    a.sync:refresh(); a:run()
    a:send(b); b.sync:afterSync(nil); b:run(); b.sync:refresh(); b:run()
    tick(100)
    S.writeFile(sdrDir(pa) .. "/custom_metadata.lua", "return " .. serialize{
        doc_props = props, custom_props = { title = "Better title", series = "Saga", authors = "Writer Two" } } .. "\n")
    a.sync:refresh(); a:run()
    check(a:send(b) == 1 and a:merged(MD, "meta.authors") == "Writer Two", "ZenOS edit: only the new authors sent")
    b.sync:afterSync(nil); b:run()
    local cm = readCustom(pb)
    check(cm and cm.custom_props.authors == "Writer Two" and cm.custom_props.title == "Better title"
        and cm.custom_props.series == "Saga", "ZenOS edit: B gets the authors and keeps the title and series")
end

-- ZenOS's incognito mode -------------------------------------------------------------------
do
    local a, b = newDev("incog-a"), newDev("incog-b")
    local MD = string.rep("c", 32)
    local props = { title = "Quiet", authors = "Writer" }
    local pa = a:book("quiet", { partial_md5_checksum = MD, doc_props = props,
                                 summary = { status = "reading", modified = "2026-01-01" } })
    local pb = b:book("quiet", { partial_md5_checksum = MD, doc_props = props,
                                 summary = { status = "reading", modified = "2026-01-02" } })
    a.sync:refresh(); a:run()
    b.sync:refresh(); b:run()
    local outbox = b.store:counts().outbox
    local incognito = false
    b.sync.deps.incognito = function() return incognito end

    -- B reads it in incognito mode and finishes it: nothing recorded.
    local doc = { partial_md5_checksum = MD, summary = { status = "reading" } }
    local ub = {
        rolling = true, document = { file = pb }, doc_props = { title = "Quiet" },
        doc_settings = { readSetting = function(_, k) return doc[k] end, saveSetting = function(_, k, v) doc[k] = v end,
                         getCustomMetadataFile = function() end },
    }
    ub.dialog = ub
    b.ui = ub
    incognito = true
    local book, why = b.sync:bookOf(ub)
    check(book == nil and why == "incognito mode", "incognito: the open book isn't read")
    b.sync:onReadSettings(ub, { readSetting = function(_, k) return doc[k] end })
    b.sync:onReaderReady(ub)
    tick(10)
    doc.summary = { status = "complete", rating = 5, modified = os.date("%Y-%m-%d", clock) }
    b.sync:collect()
    b.sync:onClose(ub)
    b.ui = nil
    check(b.store:counts().outbox == outbox, "incognito: the open book's changes not recorded")

    -- A finishes it meanwhile: B doesn't write it while incognito (ZenOS would drop the write).
    tick(10)
    local data = readSidecar(pa)
    data.summary = { status = "complete", rating = 3, modified = "2026-02-02" }
    writeSidecar(pa, data)
    lfs.touch(sdrDir(pa) .. "/metadata.epub.lua", clock + 5, clock + 5)
    a.sync:refresh(); a:run()
    a:send(b)
    b.sync:afterSync(nil); b:run()
    check(readSidecar(pb).summary.status == "reading", "incognito: closed books not written")
    check(b.store:counts().write == 1, "the write stays to do")

    -- Incognito off: the next sync writes it.
    incognito = false
    b.sync:afterSync(nil); b:run()
    local sb = readSidecar(pb).summary
    check(sb.status == "complete" and sb.rating == 3, "incognito off: written at the next sync")
    check(b:merged(MD, "rating") == 3, "B's incognito rating never recorded")
end

-- Schema run once, again when the database changes under it ----------------------------------
do
    local dir = TMP .. "/schema"
    S.mkdirp(dir)
    local path = dir .. "/state.sqlite3"
    local SQ3 = S.SQ3
    local execs = 0
    local counting = setmetatable({ open = function(p, ...)
        local conn = SQ3.open(p, ...)
        local exec = conn.exec
        return setmetatable({ exec = function(c, sql, ...)
            if sql:find("CREATE TABLE IF NOT EXISTS", 1, true) then execs = execs + 1 end
            return exec(conn, sql, ...)
        end }, { __index = function(_, k)
            local v = conn[k]
            if type(v) == "function" then return function(_, ...) return v(conn, ...) end end
            return v
        end })
    end }, { __index = SQ3 })
    local store = BookStore.new{ sq3 = counting, state_path = path, md5 = digest }

    check(store:counts().books == 0, "schema: a new database works")
    check(execs == 1, "schema: run on the first open")
    store:counts(); store:counts()
    check(execs == 1, "schema: not run again while the database is unchanged")

    -- Another store's schema in the same database (a CREATE) means looking again.
    IdStore.new{ sq3 = SQ3, state_path = path }:uuids({})
    store:counts()
    check(execs == 2, "schema: run again after another store changed the schema")
    store:counts()
    check(execs == 2, "schema: and then not again")

    -- A dropped table is made again.
    local conn = SQ3.open(path)
    conn:exec("DROP TABLE book_outbox;")
    conn:close()
    check(store:counts().outbox == 0, "schema: a dropped table is made again")

    -- A deleted database is made again.
    os.remove(path)
    check(store:counts().books == 0, "schema: a deleted database is made again")
    check(execs == 4, "schema: run for each of those")
end

-- The file lists are read once until something's written ----------------------------------
do
    local dir = TMP .. "/listed"
    S.mkdirp(dir)
    local store = BookStore.new{ sq3 = S.SQ3, state_path = dir .. "/state.sqlite3", md5 = digest }
    local reads = 0
    local read = store._read
    store._read = function(...) reads = reads + 1; return read(...) end

    check(next(store:files()) == nil and next(store:collFiles()) == nil, "listed: empty to start")
    reads = 0
    store:files(); store:collFiles(); store:files(); store:collFiles()
    check(reads == 0, "listed: not read again while nothing's written (" .. reads .. ")")

    store:setCollFiles{ { path = "/b/one.epub", md5 = "m1", sig = "1@1" } }
    check(store:collFiles()["/b/one.epub"].md5 == "m1", "listed: a write is seen")
    store:observe{ md5 = "m2", values = { status = "reading" }, times = {}, now = clock, device = "D",
                   path = "/b/two.epub", sig = "2@2" }
    check(store:files()["/b/two.epub"].md5 == "m2", "listed: a book recorded is seen")
    store:forgetFile("/b/two.epub")
    check(store:files()["/b/two.epub"] == nil, "listed: a book forgotten is gone")

    -- Written by something else: seen after forgetListed (each sync's start).
    store:collFiles()
    local conn = S.SQ3.open(store.state_path)
    conn:exec("DELETE FROM coll_files;")
    conn:close()
    check(store:collFiles()["/b/one.epub"] ~= nil, "listed: kept until the sync starts")
    store:forgetListed()
    check(store:collFiles()["/b/one.epub"] == nil, "listed: read again then")
end

S.finish("concordance book data tests")
