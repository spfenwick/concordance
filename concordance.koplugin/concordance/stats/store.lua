--[[--
Database side of the statistics sync: what to export, merging imported segments into
statistics.sqlite3, and the plugin's own state (concordance/state.sqlite3).

Only the main KOReader process uses this module. Every write is a short
transaction, opened and closed in one call, so the statistics plugin (which
runs in the same process, between our calls) never finds the database
locked by us.

Event key: (md5, page, start_time). Merge rule: union by key; for a key on
both sides, the larger duration wins, with the total_pages of the row that
has it; on equal durations the larger total_pages wins (so the result
doesn't depend on order).
--]]

local Codec = require("concordance/core/codec")
local Segment = require("concordance/core/segment")
local Schema = require("concordance/core/schema")
local SqlStore = require("concordance/core/sqlstore")
local Util = require("concordance/util")

local Store = {}
Store.__index = Store

-- Same as STATISTICS_SQL_BOOK_TOTALS_QUERY in statistics.koplugin/main.lua,
-- which insertDB() stores in book.total_read_pages/total_read_time. The
-- tests compare this with the text in KOReader's source.
Store.BOOK_TOTALS_QUERY = [[
    SELECT count(DISTINCT page),
           sum(duration)
    FROM   page_stat
    WHERE  id_book = %d;
]]

-- foreign_books: book rows Concordance created, for books known only from other
-- devices. While KOReader hasn't touched one (last_open unchanged), its title
-- and authors follow the newest remote record, otherwise they're local.
-- (No semicolons in SQL comments: ljsqlite3's exec splits on them.)
-- Databases the state schema is known to be in (see core/schema.lua).
local schema_known = {}

local STATE_SCHEMA = [[
    CREATE TABLE IF NOT EXISTS exported (
        md5        TEXT    NOT NULL,
        page       INTEGER NOT NULL,
        start_time INTEGER NOT NULL,
        duration   INTEGER NOT NULL,
        PRIMARY KEY (md5, page, start_time)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS bad_segments (
        device_id TEXT    NOT NULL,
        name      TEXT    NOT NULL,
        size      INTEGER,
        etag      TEXT,
        version   INTEGER,
        reason    TEXT,
        PRIMARY KEY (device_id, name)
    );
    CREATE TABLE IF NOT EXISTS foreign_books (
        id_book   INTEGER PRIMARY KEY,
        md5       TEXT NOT NULL,
        last_open INTEGER
    );
    CREATE TABLE IF NOT EXISTS meta (
        key   TEXT PRIMARY KEY,
        value TEXT
    );
]] .. Schema.SEEN_SEGMENTS

local num = SqlStore.num

--- opts: sq3 (lua-ljsqlite3 module), stats_path, state_path, logger (optional),
-- join_versions (default true: readings of a book's other versions go into
-- the row this device keeps for it, see joinVersions; false keeps a row per
-- file), open_md5 (optional, function -> the open book's MD5: its rows are
-- never removed)
function Store.new(opts)
    local self = setmetatable({}, Store)
    self.SQ3 = assert(opts.sq3, "sq3 module")
    self.stats_path = assert(opts.stats_path)
    self.state_path = assert(opts.state_path)
    self.log = opts.logger
    self.join_versions = opts.join_versions ~= false
    self.open_md5 = opts.open_md5
    return self
end

function Store:_openMd5()
    if not self.open_md5 then return nil end
    local ok, md5 = pcall(self.open_md5)
    return ok and md5 or nil
end

function Store:_open(path)
    return SqlStore.connect(self.SQ3, path)
end

function Store:openState()
    local conn = self:_open(self.state_path)
    Schema.ensure(conn, self.state_path, STATE_SCHEMA, schema_known)
    return conn
end

--- The statistics plugin's schema versions (its DB_SCHEMA_VERSION, kept in
-- PRAGMA user_version) whose book and page_stat_data tables this module
-- reads and writes. A database at any other version is left alone: an
-- older one is the statistics plugin's to migrate first, a newer one may
-- have changed underneath us.
Store.STATS_SCHEMAS = { [20221111] = true }

function Store.knownSchemas()
    local list = {}
    for v in pairs(Store.STATS_SCHEMAS) do list[#list + 1] = tostring(v) end
    table.sort(list)
    return table.concat(list, ", ")
end

function Store:openStats()
    local conn = self:_open(self.stats_path)
    local ok, has_book = pcall(conn.rowexec, conn,
        "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name IN ('book', 'page_stat_data');")
    if not ok or num(has_book) ~= 2 then
        conn:close()
        return nil, "statistics database not initialised"
    end
    local vok, version = pcall(conn.rowexec, conn, "PRAGMA user_version;")
    version = vok and num(version) or nil
    if not Store.STATS_SCHEMAS[version] then
        conn:close()
        local why = "statistics database schema " .. tostring(version) .. " not supported"
        if self.log and self._warned_schema ~= version then
            self._warned_schema = version
            self.log.warn("Concordance:", why, "- statistics sync is off")
        end
        require("concordance/problems").report("stats-schema",
            "Reading statistics aren't synced: KOReader's statistics database has changed",
            "schema " .. tostring(version) .. ", known: " .. Store.knownSchemas())
        return nil, why, "schema"
    end
    return conn
end

--- Whether the statistics database is in WAL mode, where reading it from
-- another process never stands in the way of KOReader's writes (which
-- have no busy timeout). KOReader leaves WAL off on some devices (old
-- Kindles); then readers hold a lock writers must wait for.
function Store:statsWal()
    local ok, conn = pcall(self._open, self, self.stats_path)
    if not ok then return false end
    local mok, mode = pcall(conn.rowexec, conn, "PRAGMA journal_mode;")
    conn:close()
    return mok and type(mode) == "string" and mode:lower() == "wal"
end

--- Why the statistics database can't be synced although it's there (its
-- schema isn't one this module knows), or nil.
function Store:statsSchemaProblem()
    local ok, conn, why, kind = pcall(self.openStats, self)
    if ok and conn then conn:close() end
    if ok and kind == "schema" then return why end
end

local packn = SqlStore.packn
local withConn = SqlStore.withConn

local function rollback(conn)
    pcall(conn.exec, conn, "ROLLBACK;")
end

-- Export --------------------------------------------------------------------

-- A cheap summary of page_stat_data (one pass, no joins). Only used to
-- skip the export diff when nothing changed since everything was known to
-- be exported: any change at all (new rows, a VACUUM renumbering rowids)
-- gives another value, and then the full diff runs.
local FINGERPRINT_QUERY = "SELECT count(*), max(rowid), total(duration) FROM page_stat_data;"

local function fingerprint(conn)
    local n, maxid, total = conn:rowexec(FINGERPRINT_QUERY)
    return string.format("%s/%s/%s", tostring(num(n)), tostring(num(maxid)), tostring(num(total)))
end

function Store:_getMeta(key)
    local conn = self:openState()
    return withConn(conn, function()
        local row = conn:prepare("SELECT value FROM meta WHERE key = ?;"):bind(key):step()
        return row and row[1]
    end)
end

function Store:_setMeta(key, value)
    local conn = self:openState()
    return withConn(conn, function()
        conn:prepare("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?);"):bind(key, value):step()
    end)
end

--- Records that everything in page_stat_data as of fingerprint `fp` is exported.
function Store:markClean(fp)
    if fp then self:_setMeta("clean_fingerprint", fp) end
end

--- Writes a segment of events this device hasn't published yet.
-- opts: device_id, out_path, now, max_events, and force_diff (don't skip the
-- diff even if page_stat_data looks unchanged).
-- Returns nil when there's nothing new, else { events, books, more, size, fp }.
-- `more` means max_events was reached and another segment is due. After a
-- confirmed upload of a segment without `more`, call markClean(res.fp).
function Store:export(opts)
    -- (Also creates the schema on first use, for the ATTACH below.)
    local clean = self:_getMeta("clean_fingerprint")
    local conn, err = self:openStats()
    if not conn then return nil, err end
    local fp
    local res = packn(withConn(conn, function()
        fp = fingerprint(conn)
        if not opts.force_diff and fp == clean then return nil, nil, "unchanged" end
        conn:exec("ATTACH DATABASE '" .. self.state_path:gsub("'", "''") .. "' AS st;")
        local stmt = conn:prepare([[
            SELECT b.md5, p.page, p.start_time, p.duration, p.total_pages
            FROM   page_stat_data p
            JOIN   book b ON b.id = p.id_book
            LEFT JOIN st.exported e
                   ON e.md5 = b.md5 AND e.page = p.page AND e.start_time = p.start_time
            WHERE  b.md5 IS NOT NULL AND b.md5 <> ''
              AND  p.duration > coalesce(e.duration, -1)
            ORDER  BY p.start_time, b.md5, p.page
            LIMIT  ?;
        ]])
        stmt:bind(opts.max_events)
        local events, md5s, md5_list = {}, {}, {}
        local row = stmt:step()
        while row do
            local md5 = row[1]
            events[#events + 1] = Codec.eventLine(md5, num(row[2]), num(row[3]), num(row[4]), num(row[5]) or 0)
            if not md5s[md5] then
                md5s[md5] = true
                md5_list[#md5_list + 1] = md5
            end
            row = stmt:step()
        end
        stmt:close()
        conn:exec("DETACH DATABASE st;")
        if #events == 0 then return nil, nil, "nothing new" end

        -- Metadata of the books these events belong to: of several local
        -- rows for one md5, the most recently opened.
        local bstmt = conn:prepare([[
            SELECT title, authors, series, language, pages, last_open
            FROM   book WHERE md5 = ?
            ORDER  BY last_open DESC, id ASC LIMIT 1;
        ]])
        table.sort(md5_list)
        local book_lines = {}
        for _, md5 in ipairs(md5_list) do
            local b = bstmt:reset():bind(md5):step()
            book_lines[#book_lines + 1] = Codec.bookLine{
                md5 = md5, title = b[1], authors = b[2], series = b[3], language = b[4],
                pages = num(b[5]), last_open = num(b[6]),
            }
        end
        bstmt:close()

        assert(Util.writeFile(opts.out_path, {
            Codec.headerLine(opts.device_id, opts.now), "\n",
            table.concat(book_lines, "\n"), "\n",
            table.concat(events, "\n"), "\n",
            Codec.trailerLine(#book_lines, #events), "\n",
        }))
        local size = assert(Util.fileSize(opts.out_path))
        return { events = #events, books = #book_lines, more = #events >= opts.max_events, size = size, fp = fp }
    end))
    if res[3] == "nothing new" then self:markClean(fp) end
    return res[1], res[2], res[3]
end

-- Exported / seen bookkeeping ----------------------------------------------

local UPSERT_EXPORTED = [[
    INSERT INTO exported (md5, page, start_time, duration) VALUES (?, ?, ?, ?)
    ON CONFLICT (md5, page, start_time) DO UPDATE SET duration = max(duration, excluded.duration);
]]

--- After a confirmed upload: records the segment's events as exported, and
-- the segment as seen (it's this device's own data, nothing to import).
function Store:markExported(path, device_id, name, size, etag, now)
    local ok, res = pcall(SqlStore.transaction, self:openState(), function(conn)
        local up = conn:prepare(UPSERT_EXPORTED)
        local header, err = Codec.readSegment(path, { event = function(e)
            up:reset():bind(e.md5, e.page, e.start, e.dur):step()
        end })
        up:close()
        if not header then error({ unreadable = err }, 0) end
        SqlStore.putSeen(conn, device_id, name, size, etag, now, header.events)
        return header.events
    end)
    if ok then return res end
    if type(res) == "table" and res.unreadable then return nil, res.unreadable end
    error(res, 0)
end

--- Records segments as seen without importing them: a pack's (whose
-- records are already here, or were just imported) and the segments it
-- covers. items: { name, size, etag, exact }; with exact, the row is
-- replaced (size and ETag known), otherwise only added if missing.
function Store:markSeen(device_id, items, now)
    return SqlStore.transaction(self:openState(), function(conn)
        local put = conn:prepare(SqlStore.INSERT_SEEN)
        local add = conn:prepare([[
            INSERT OR IGNORE INTO seen_segments (device_id, name, size, etag, imported_at, events)
            VALUES (?, ?, NULL, NULL, ?, NULL);]])
        for _, it in ipairs(items) do
            if it.exact then
                put:reset():bind(device_id, it.name, it.size, it.etag, now, it.events or 0):step()
            else
                add:reset():bind(device_id, it.name, now):step()
            end
        end
        put:close()
        add:close()
        return true
    end)
end

--- Forgets that these segments were imported, so they are again.
-- by_device: { [device_id] = { name, … } }.
function Store:forgetSegments(by_device)
    return SqlStore.transaction(self:openState(), function(conn)
        local del = conn:prepare("DELETE FROM seen_segments WHERE device_id = ? AND name = ?;")
        for device_id, names in pairs(by_device) do
            for _, name in ipairs(names) do del:reset():bind(device_id, name):step() end
        end
        del:close()
    end)
end

--- { [device_id] = { [name] = { size=, etag= } } } of imported segments.
function Store:seenSegments()
    local conn = self:openState()
    return withConn(conn, function()
        local seen = {}
        for row in conn:prepare("SELECT device_id, name, size, etag FROM seen_segments;"):rows() do
            seen[row[1]] = seen[row[1]] or {}
            seen[row[1]][row[2]] = { size = num(row[3]), etag = row[4] }
        end
        return seen
    end)
end

--- Segments that failed to import with this format version, same shape.
-- `version`: another stream's (annotations'), default the statistics'.
function Store:badSegments(version)
    local conn = self:openState()
    return withConn(conn, function()
        local bad = {}
        local stmt = conn:prepare("SELECT device_id, name, size, etag, reason FROM bad_segments WHERE version = ?;")
        stmt:bind(version or (Codec.VERSION * 1000 + Codec.MINOR))
        for row in stmt:rows() do
            bad[row[1]] = bad[row[1]] or {}
            bad[row[1]][row[2]] = { size = num(row[3]), etag = row[4], reason = row[5] }
        end
        return bad
    end)
end

function Store:recordBad(device_id, name, size, etag, reason, version)
    local conn = self:openState()
    return withConn(conn, function()
        conn:prepare("INSERT OR REPLACE INTO bad_segments VALUES (?, ?, ?, ?, ?, ?);")
            :bind(device_id, name, size, etag, version or (Codec.VERSION * 1000 + Codec.MINOR), reason):step()
    end)
end

--- Once: forgets every bad segment, so each is tried again. Up to
-- 0.92.1, a good one that couldn't be unpacked for lack of space was counted
-- as bad too, and what's recorded doesn't tell which. The really bad ones are just found
-- bad again.
function Store:retryBadOnce()
    local conn = self:openState()
    return withConn(conn, function()
        if conn:rowexec("SELECT value FROM meta WHERE key = 'bad_retried';") then return end
        conn:exec("BEGIN IMMEDIATE; DELETE FROM bad_segments;"
            .. " INSERT OR REPLACE INTO meta (key, value) VALUES ('bad_retried', '1'); COMMIT;")
    end)
end

--- Forgets bad segments recorded by an older reader (`versions`: the
-- version numbers still in use, every stream's) and ones since imported.
function Store:pruneBad(versions)
    local conn = self:openState()
    return withConn(conn, function()
        local list = {}
        for _, v in ipairs(versions) do list[#list + 1] = string.format("%d", v) end
        conn:exec("DELETE FROM bad_segments WHERE version IS NULL OR version NOT IN (" .. table.concat(list, ",") .. ");"
            .. " DELETE FROM bad_segments WHERE EXISTS (SELECT 1 FROM seen_segments s"
            .. " WHERE s.device_id = bad_segments.device_id AND s.name = bad_segments.name);")
    end)
end

--- "Rebuild from server": forget which segments were imported (and which
-- were bad), so the next sync imports everything again.
function Store:forgetSeen()
    local conn = self:openState()
    return withConn(conn, function()
        conn:exec("DELETE FROM seen_segments; DELETE FROM bad_segments;")
    end)
end

--- Records where segments go (server and folder). When that changes, the
-- record of what was sent and imported is about the old place, so it's
-- cleared: everything is sent to, and imported from, the new one.
-- requeue(), if given, queues what the other streams have for the new place.
-- Returns true when it cleared something.
function Store:useLocation(location, requeue)
    local old = self:_getMeta("location")
    if old == location then return false end
    -- Before the location is saved: if it fails, the next sync does it all
    -- again. (After, the new server would never get what wasn't queued.)
    if old and requeue then requeue() end
    SqlStore.transaction(self:openState(), function(conn)
        if old then
            conn:exec("DELETE FROM exported; DELETE FROM seen_segments; DELETE FROM bad_segments;")
            conn:exec("DELETE FROM meta WHERE key = 'clean_fingerprint';")
        end
        local stmt = conn:prepare("INSERT OR REPLACE INTO meta (key, value) VALUES ('location', ?);")
        stmt:bind(location):step()
        stmt:close()
    end)
    return old ~= nil
end

--- Forgets where segments went. Without `resend`, the next location is
-- taken as the same place (the folder was moved, files and all), so nothing
-- is sent again. With `resend`, everything is sent to it and imported again.
function Store:forgetLocation(resend)
    local conn = self:openState()
    return withConn(conn, function()
        if resend then
            conn:exec("INSERT OR REPLACE INTO meta (key, value) VALUES ('location', '(send everything again)');")
        else
            conn:exec("DELETE FROM meta WHERE key = 'location';")
        end
    end)
end

function Store:counts()
    local conn = self:openState()
    return withConn(conn, function()
        return {
            exported = num(conn:rowexec("SELECT count(*) FROM exported;")),
            seen = num(conn:rowexec("SELECT count(*) FROM seen_segments WHERE name LIKE 'seg-%';")),
            bad = num(conn:rowexec("SELECT count(*) FROM bad_segments WHERE name LIKE 'seg-%';")),
            ann_seen = num(conn:rowexec("SELECT count(*) FROM seen_segments WHERE name LIKE 'ann-%';")),
            ann_bad = num(conn:rowexec("SELECT count(*) FROM bad_segments WHERE name LIKE 'ann-%';")),
            book_seen = num(conn:rowexec("SELECT count(*) FROM seen_segments WHERE name LIKE 'book-%';")),
            book_bad = num(conn:rowexec("SELECT count(*) FROM bad_segments WHERE name LIKE 'book-%';")),
            id_seen = num(conn:rowexec("SELECT count(*) FROM seen_segments WHERE name LIKE 'id-%';")),
            id_bad = num(conn:rowexec("SELECT count(*) FROM bad_segments WHERE name LIKE 'id-%';")),
        }
    end)
end

-- Import ---------------------------------------------------------------------

--- Moves book row `from`'s events into row `to`. A key on both sides
-- follows the merge rule. Returns the events that were in `from`
-- ({ { page, start, dur }, … }), empty if none.
local function mergeRow(conn, from, to)
    if from == to then return {} end -- its events would all be found "there already", and deleted
    local q_events = conn:prepare("SELECT page, start_time, duration, total_pages FROM page_stat_data WHERE id_book = ?;")
    local events = {}
    q_events:bind(from)
    local e = q_events:step()
    while e do
        events[#events + 1] = { num(e[1]), num(e[2]), num(e[3]), num(e[4]) or 0 }
        e = q_events:step()
    end
    q_events:close()
    if #events == 0 then return events end
    local q_event = conn:prepare("SELECT duration, total_pages FROM page_stat_data WHERE id_book = ? AND page = ? AND start_time = ?;")
    local upd_event = conn:prepare("UPDATE page_stat_data SET duration = ?, total_pages = ? WHERE id_book = ? AND page = ? AND start_time = ?;")
    local del_event = conn:prepare("DELETE FROM page_stat_data WHERE id_book = ? AND page = ? AND start_time = ?;")
    for _, ev in ipairs(events) do
        -- Keys the target already has: keep the winner there, drop this copy.
        local page, start, dur, tp = ev[1], ev[2], ev[3], ev[4]
        local t = q_event:reset():bind(to, page, start):step()
        if t then
            local t_dur, t_tp = num(t[1]), num(t[2]) or 0
            if dur > t_dur or (dur == t_dur and tp > t_tp) then
                upd_event:reset():bind(dur, tp, to, page, start):step()
            end
            del_event:reset():bind(from, page, start):step()
        end
    end
    local move = conn:prepare("UPDATE page_stat_data SET id_book = ? WHERE id_book = ?;")
    move:bind(to, from):step()
    for _, st in ipairs({ q_event, upd_event, del_event, move }) do st:close() end
    return events
end

--- Gathers each book's events into one row. KOReader makes a new book row
-- when a file's title or authors change, so one md5 can have several rows,
-- and how the events are split between them differs from device to device.
-- Each md5's events go to its most recently opened row (the one KOReader
-- uses now, and where imports put new events); the other rows are left
-- empty. A key on both sides follows the merge rule. Adds the ids it
-- changed to `affected`.
function Store.consolidate(conn, affected)
    local md5s = {}
    local q_md5s = conn:prepare([[
        SELECT md5 FROM book WHERE md5 IS NOT NULL AND md5 <> ''
        GROUP BY md5 HAVING count(*) > 1;]])
    local m = q_md5s:step()
    while m do
        md5s[#md5s + 1] = m[1]
        m = q_md5s:step()
    end
    q_md5s:close()
    if #md5s == 0 then return end
    local q_rows = conn:prepare("SELECT id FROM book WHERE md5 = ? ORDER BY last_open DESC, id ASC;")
    for _, md5 in ipairs(md5s) do
        local ids = {}
        q_rows:reset():bind(md5)
        local r = q_rows:step()
        while r do
            ids[#ids + 1] = num(r[1])
            r = q_rows:step()
        end
        local target = ids[1]
        for i = 2, #ids do
            if #mergeRow(conn, ids[i], target) > 0 then
                affected[ids[i]] = true
                affected[target] = true
            end
        end
    end
    q_rows:close()
end

-- Versions of a book ---------------------------------------------------------
--
-- The book identity's joined groups (id_groups in the state database, kept
-- by id/store.lua) say which MD5s are one book. Readings stay under the MD5
-- they were made with on the server; on this device, the readings of a
-- book's versions gather in one row (see docs/IDENTITY.md, Statistics):
--
-- - the row they go to: the most recently opened row this device uses for
--   any of the versions, else (a book only known from other devices) the
--   most recently opened of the rows made for them;
-- - rows made only for other devices' readings (foreign_books, untouched
--   by KOReader since) are emptied into it and removed. Rows KOReader uses
--   here stay: with two versions opened on this device, each keeps its own
--   (the reader shows the open file's row), and imports for a version
--   with a row of its own go there;
-- - readings that join a row of another MD5 are marked exported under that
--   MD5 too, so they're never sent as this device's own.
--
-- Files no device has an identity record for (gone before book identity
-- read them, or without a UUID, such as PDFs) are joined by title and
-- author instead, for statistics only: a file without a record joins the
-- book whose statistics carry exactly the same title and authors (see
-- Store.titleKey), when only one book does; files without a record that
-- share a title and authors, with no such book, join each other. Files
-- with records are only ever joined by identity. The web app follows the
-- same rule (concordance-web/app/library.py).

--- Changes when the rules below change, so every device joins again once
-- (1: by identity, 2: and by title for files without a record, 3: a file
-- whose only record is a withdrawn link has none).
Store.JOIN_RULES = 3

local function hasTable(conn, name)
    local n = conn:rowexec("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '" .. name .. "';")
    return num(n) ~= 0
end

--- What two books must share to be joined by title: lowercased (ASCII),
-- punctuation and control characters as spaces, spaces collapsed, title
-- and authors joined. Nil when either is missing or a placeholder.
function Store.titleKey(title, authors)
    local function norm(v)
        if type(v) ~= "string" then return "" end
        return (v:lower():gsub("[%p%c]", " "):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
    end
    local t, a = norm(title), norm(authors)
    if t == "" or t == "n a" or t == "untitled" then return nil end
    if a == "" or a == "n a" or a == "unknown" or a == "unknown author" then return nil end
    return t .. "\0" .. a
end

--- md5 -> { md5, … } (its group, sorted), for MD5s in joined groups: the
-- book identity's, widened by title for files without a record (above).
-- Only once book identity is in use (its tables exist).
local function loadGroups(stats, state)
    if not hasTable(state, "id_groups") then return {} end
    local of, by = {}, {}
    local stmt = state:prepare("SELECT md5, grp FROM id_groups ORDER BY grp, md5;")
    local r = stmt:step()
    while r do
        local md5, grp = r[1], r[2]
        by[grp] = by[grp] or {}
        table.insert(by[grp], md5)
        of[md5] = by[grp]
        r = stmt:step()
    end
    stmt:close()
    if not hasTable(state, "id_uuids") then return of end

    -- Every fact that counts names a UUID (withdrawn links don't count).
    local recorded = {}
    stmt = state:prepare("SELECT DISTINCT md5 FROM id_uuids;")
    r = stmt:step()
    while r do recorded[r[1]] = true; r = stmt:step() end
    stmt:close()
    local by_key, keys = {}, {}
    stmt = stats:prepare("SELECT DISTINCT md5, title, authors FROM book WHERE md5 IS NOT NULL ORDER BY md5;")
    r = stmt:step()
    while r do
        local key = Store.titleKey(r[2], r[3])
        if key then
            if not by_key[key] then by_key[key] = {}; keys[#keys + 1] = key end
            table.insert(by_key[key], r[1])
        end
        r = stmt:step()
    end
    stmt:close()
    table.sort(keys)
    local placed = {}
    for _, key in ipairs(keys) do
        local loose, book, books, seen, taken = {}, nil, 0, {}, {}
        for _, md5 in ipairs(by_key[key]) do
            if recorded[md5] then
                local id = of[md5] and of[md5][1] or md5 -- the book: its group, or the file alone
                if not seen[id] then seen[id], book, books = true, id, books + 1 end
            elseif not placed[md5] and not taken[md5] then
                taken[md5] = true -- once, though it has rows with other spellings
                loose[#loose + 1] = md5
            end
        end
        if #loose > 0 and books <= 1 then
            local members = {}
            if book then
                for _, m in ipairs(of[book] or { book }) do members[#members + 1] = m end
            end
            for _, m in ipairs(loose) do
                members[#members + 1] = m
                placed[m] = true
            end
            if #members >= 2 then
                table.sort(members)
                for _, m in ipairs(members) do of[m] = members end
            end
        end
    end
    return of
end

--- The rows of these MD5s, the one their readings go to first:
-- { { id, md5, last_open, foreign }, … }. now_foreign: rows made in this
-- import, not yet in foreign_books.
local function versionRows(stats, state, md5s, now_foreign)
    local q_rows = stats:prepare("SELECT id, last_open FROM book WHERE md5 = ?;")
    local q_foreign = state:prepare("SELECT md5, last_open FROM foreign_books WHERE id_book = ?;")
    local out = {}
    for _, md5 in ipairs(md5s) do
        q_rows:reset():bind(md5)
        local r = q_rows:step()
        while r do
            local row = { id = num(r[1]), md5 = md5, last_open = num(r[2]) }
            local f = q_foreign:reset():bind(row.id):step()
            row.foreign = (now_foreign and now_foreign[row.id] ~= nil)
                or (f ~= nil and f[1] == md5 and num(f[2]) == row.last_open)
            out[#out + 1] = row
            r = q_rows:step()
        end
    end
    q_rows:close()
    q_foreign:close()
    table.sort(out, function(a, b)
        if a.foreign ~= b.foreign then return not a.foreign end
        if (a.last_open or 0) ~= (b.last_open or 0) then return (a.last_open or 0) > (b.last_open or 0) end
        return a.id < b.id
    end)
    return out
end

--- Empties the rows made for other devices' readings of a book's versions
-- into the row its readings go to (see above). Adds the ids it changed to
-- `affected`; returns the number of rows removed, and where they went
-- ({ [id removed] = { id, md5 } of the row }). keep_md5: the open book's
-- MD5 (its rows stay).
function Store.joinVersionsIn(stats, state, affected, keep_md5)
    local groups = loadGroups(stats, state)
    local done, removed, moved = {}, 0, {}
    local up = state:prepare(UPSERT_EXPORTED)
    local del_book = stats:prepare("DELETE FROM book WHERE id = ?;")
    local del_foreign = state:prepare("DELETE FROM foreign_books WHERE id_book = ?;")
    for _, group in pairs(groups) do
        if not done[group] then
            done[group] = true
            local rows = versionRows(stats, state, group)
            local target = rows[1]
            for i = 2, #rows do
                local r = rows[i]
                if r.foreign and r.md5 ~= keep_md5 and r.id ~= target.id then
                    for _, ev in ipairs(mergeRow(stats, r.id, target.id)) do
                        up:reset():bind(target.md5, ev[1], ev[2], ev[3]):step()
                    end
                    del_book:reset():bind(r.id):step()
                    del_foreign:reset():bind(r.id):step()
                    affected[target.id] = true
                    moved[r.id] = target
                    removed = removed + 1
                end
            end
        end
    end
    for _, st in ipairs({ up, del_book, del_foreign }) do st:close() end
    return removed, moved
end

--- Follows rows joined into others (moved: see joinVersionsIn) in the book
-- rows of a segment being merged in parts (see mergeSegment), so its next
-- part carries on with the rows their readings went to. Finding the rows
-- again instead would make the row of a book joined by title anew, to be
-- joined again after every part.
local function followMoved(books, moved)
    for md5, b in pairs(books) do
        local ids, seen, any = {}, {}, false
        for _, id in ipairs(b.ids) do
            local to = moved[id]
            if to then
                any = true
                b.md5s = b.md5s or {}
                b.md5s[id], b.md5s[to.id] = nil, to.md5
                id = to.id
            end
            if not seen[id] then
                seen[id] = true
                ids[#ids + 1] = id
            end
        end
        if any then b.ids = ids end
        local to = moved[b.target]
        if to then
            b.target = to.id
            b.target_md5 = to.md5 ~= md5 and to.md5 or nil
        end
    end
end

--- Recomputes book.total_read_pages/total_read_time the way insertDB() does.
function Store.recomputeTotals(conn, ids)
    local up = conn:prepare("UPDATE book SET total_read_time = ?, total_read_pages = ? WHERE id = ?;")
    for id in pairs(ids) do
        local pages, time = conn:rowexec(string.format(Store.BOOK_TOTALS_QUERY, id))
        up:reset():bind(time, pages, id):step()
    end
    up:close()
end

--- Recomputes the totals of every book: once after an update, as an import
-- stopped part way used to leave some behind. Returns { [id] = true } of
-- those that were wrong, or nil and an error.
function Store:recomputeAllTotals()
    local stats = self:openStats()
    if not stats then return {} end -- statistics not in use
    local wrong = {}
    local ok, err = pcall(function()
        stats:exec("BEGIN IMMEDIATE;")
        local before = {}
        local q = stats:prepare("SELECT id, total_read_time, total_read_pages FROM book;")
        local r = q:step()
        while r do
            before[num(r[1])] = { num(r[2]) or 0, num(r[3]) or 0 }
            r = q:step()
        end
        q:close()
        for id, b in pairs(before) do
            local pages, time = stats:rowexec(string.format(Store.BOOK_TOTALS_QUERY, id))
            if (num(time) or 0) ~= b[1] or (num(pages) or 0) ~= b[2] then wrong[id] = true end
        end
        Store.recomputeTotals(stats, wrong)
        stats:exec("COMMIT;")
    end)
    if not ok then rollback(stats) end
    stats:close()
    if not ok then return nil, tostring(err) end
    return wrong
end

-- Merges one parsed segment into the open stats and state connections,
-- inside transactions the caller opened. Returns the summary, or raises.
-- opts.cursor (a table kept between calls) and opts.stop() (asked as it
-- goes): merging in parts, so one big segment doesn't hold the screen
-- (see importSegments). Returns the summary, and "partial" when it stopped
-- before the end: the next call with that cursor carries on, and the last
-- one's summary covers the whole segment.
-- opts.keep_deleted: a segment that may have been imported before. Readings
-- that were here (they're in `exported`) and aren't any more were deleted
-- by the user, and stay deleted.
local function mergeSegment(stats, state, path, opts)
    opts = opts or {}
    local cursor = opts.cursor
    local summary = cursor and cursor.summary
        or { events = 0, inserted = 0, updated = 0, books_new = 0, books_updated = 0, affected = {} }
    if cursor then cursor.summary = summary end
    local now_foreign = {}
    -- The identity groups: the batch's (see importSegments), or read now.
    local groups = opts.groups or (opts.join and loadGroups(stats, state)) or {}

    local q_ids = stats:prepare("SELECT id, title, authors, series, language, pages, last_open FROM book WHERE md5 = ? ORDER BY last_open DESC, id ASC;")
    local q_foreign = state:prepare("SELECT md5, last_open FROM foreign_books WHERE id_book = ?;")
    local q_exists = stats:prepare("SELECT id FROM book WHERE title IS ? AND authors IS ? AND md5 = ? AND id <> ?;")
    local ins_book = stats:prepare([[
        INSERT INTO book (title, authors, notes, last_open, highlights, pages, series, language, md5, total_read_time, total_read_pages)
        VALUES (?, ?, 0, ?, 0, ?, ?, ?, ?, 0, 0);
    ]])
    local upd_full = stats:prepare("UPDATE book SET title = ?, authors = ?, series = ?, language = ?, pages = ?, last_open = ? WHERE id = ?;")
    local upd_meta = stats:prepare("UPDATE book SET series = ?, language = ?, last_open = ? WHERE id = ?;")
    local upd_last = stats:prepare("UPDATE book SET last_open = ? WHERE id = ?;")
    local set_foreign = state:prepare("INSERT OR REPLACE INTO foreign_books (id_book, md5, last_open) VALUES (?, ?, ?);")
    local q_event = stats:prepare("SELECT duration, total_pages FROM page_stat_data WHERE id_book = ? AND page = ? AND start_time = ?;")
    local ins_event = stats:prepare("INSERT INTO page_stat_data (id_book, page, start_time, duration, total_pages) VALUES (?, ?, ?, ?, ?);")
    local upd_event = stats:prepare("UPDATE page_stat_data SET duration = ?, total_pages = ? WHERE id_book = ? AND page = ? AND start_time = ?;")
    local up_exported = state:prepare(UPSERT_EXPORTED)
    local q_exported = opts.keep_deleted
        and state:prepare("SELECT 1 FROM exported WHERE md5 = ? AND page = ? AND start_time = ?;")

    -- md5 -> { target = id, ids = { id, … } }
    local books = {}

    local function localRows(md5)
        local rows = {}
        q_ids:reset():bind(md5)
        local r = q_ids:step()
        while r do
            rows[#rows + 1] = { id = num(r[1]), title = r[2], authors = r[3], series = r[4],
                                language = r[5], pages = num(r[6]), last_open = num(r[7]) }
            r = q_ids:step()
        end
        return rows
    end

    local function isUntouchedForeign(row, md5)
        local f = q_foreign:reset():bind(row.id):step()
        if not f then return false end
        return f[1] == md5 and num(f[2]) == row.last_open
    end

    local replaying = false
    local function onBook(rec)
        local md5 = rec.md5
        -- Kept, to find the book rows again when carrying on (they may
        -- have changed in between: versions joined, a row added).
        if cursor and not replaying then
            cursor.books = cursor.books or {}
            table.insert(cursor.books, rec)
        end
        local rows = localRows(md5)
        -- A version of a book with no row of its own that KOReader uses:
        -- its readings go to the book's row (another version's).
        local group = groups[md5]
        if group then
            local own = false
            for _, r in ipairs(rows) do
                if not (now_foreign[r.id] or isUntouchedForeign(r, md5)) then own = true break end
            end
            if not own then
                local vrows = versionRows(stats, state, group, now_foreign)
                local target = vrows[1]
                if target and target.md5 ~= md5 then
                    local ids, md5s = {}, {}
                    for i, r in ipairs(vrows) do
                        ids[i] = r.id
                        md5s[r.id] = r.md5
                    end
                    books[md5] = { target = target.id, ids = ids, target_md5 = target.md5, md5s = md5s }
                    return
                end
            end
        end
        if #rows == 0 then
            ins_book:reset():bind(rec.title or "N/A", rec.authors or "N/A", rec.last_open, rec.pages,
                rec.series or "N/A", rec.language or "N/A", md5):step()
            local id = num(stats:rowexec("SELECT last_insert_rowid();"))
            books[md5] = { target = id, ids = { id } }
            now_foreign[id] = { md5 = md5, last_open = rec.last_open }
            if not replaying then summary.books_new = summary.books_new + 1 end
            if q_exported then
                summary.rows_made = summary.rows_made or {}
                summary.rows_made[id] = false -- true: readings left out
            end
            summary.affected[id] = true
            return
        end
        local ids = {}
        for i, r in ipairs(rows) do ids[i] = r.id end
        local target = rows[1] -- most recently opened local row
        books[md5] = books[md5] or { target = target.id, ids = ids }
        local in_last, t_last = rec.last_open or 0, target.last_open or 0
        if isUntouchedForeign(target, md5) or now_foreign[target.id] then
            -- Only known from other devices: newest record wins entirely.
            if in_last > t_last or (in_last == t_last and Codec.bookMetaKey(rec) > Codec.bookMetaKey(target)) then
                local title, authors = rec.title or "N/A", rec.authors or "N/A"
                if q_exists:reset():bind(title, authors, md5, target.id):step() then
                    title, authors = target.title, target.authors -- would clash with another row
                end
                upd_full:reset():bind(title, authors, rec.series or "N/A", rec.language or "N/A",
                    rec.pages, rec.last_open, target.id):step()
                now_foreign[target.id] = { md5 = md5, last_open = rec.last_open }
                if not replaying then summary.books_updated = summary.books_updated + 1 end
            end
        elseif in_last > t_last then
            -- KOReader finds this row by its own title and authors: keep
            -- those (and the local page count, which the page_stat view
            -- scales by), take the rest from the newer record.
            if rec.series or rec.language then
                upd_meta:reset():bind(rec.series or target.series, rec.language or target.language,
                    rec.last_open, target.id):step()
            else
                upd_last:reset():bind(rec.last_open, target.id):step()
            end
            if not replaying then summary.books_updated = summary.books_updated + 1 end
        end
    end

    local function onEvent(e)
        local b = books[e.md5]
        summary.events = summary.events + 1
        local found_id, found_dur, found_tp
        for _, id in ipairs(b.ids) do
            local r = q_event:reset():bind(id, e.page, e.start):step()
            local dur, tp = r and num(r[1]), r and num(r[2]) or 0
            -- The longest, then the most pages: as copies are merged.
            if r and (not found_id or dur > found_dur or (dur == found_dur and tp > found_tp)) then
                found_id, found_dur, found_tp = id, dur, tp
            end
        end
        if not found_id and q_exported and q_exported:reset():bind(e.md5, e.page, e.start):step() then
            if summary.rows_made and summary.rows_made[b.target] ~= nil then summary.rows_made[b.target] = true end
            return
        end
        if not found_id then
            ins_event:reset():bind(b.target, e.page, e.start, e.dur, e.tp):step()
            summary.inserted = summary.inserted + 1
            summary.affected[b.target] = true
        elseif e.dur > found_dur or (e.dur == found_dur and e.tp > (found_tp or 0)) then
            upd_event:reset():bind(e.dur, e.tp, found_id, e.page, e.start):step()
            summary.updated = summary.updated + 1
            summary.affected[found_id] = true
        end
        up_exported:reset():bind(e.md5, e.page, e.start, e.dur):step()
        if b.target_md5 then
            -- Under the row's MD5 too, or it would go out as this device's.
            up_exported:reset():bind(b.target_md5, e.page, e.start, e.dur):step()
            -- And under the MD5 of the row it was found in, when that's
            -- another of the book's rows.
            local found_md5 = found_id and b.md5s and b.md5s[found_id]
            if found_md5 and found_md5 ~= b.target_md5 and found_md5 ~= e.md5 then
                up_exported:reset():bind(found_md5, e.page, e.start, e.dur):step()
            end
        end
    end

    -- Carrying on: the book rows found before, if they're all still
    -- there (rows joined since are followed: see importSegments);
    -- otherwise found again from the book records read before.
    if cursor and cursor.map then
        local ids, n = {}, 0
        for _, b in pairs(cursor.map) do
            for _, id in ipairs(b.ids) do
                if not ids[id] then ids[id] = true; n = n + 1 end
            end
        end
        local list = {}
        for id in pairs(ids) do list[#list + 1] = tostring(math.floor(id)) end
        local found = n == 0 and 0
            or num(stats:rowexec("SELECT count(*) FROM book WHERE id IN (" .. table.concat(list, ",") .. ");"))
        if found == n then books = cursor.map else cursor.map = nil end
    end
    if cursor and cursor.books and not cursor.map then
        replaying = true
        for _, rec in ipairs(cursor.books) do onBook(rec) end
        replaying = false
    end
    if cursor then cursor.map = books end
    -- Stopping when asked, but not before some progress.
    local stop, done = nil, 0
    if cursor and opts.stop then
        stop = function()
            done = done + 1
            return done >= 64 and done % 16 == 0 and opts.stop()
        end
    end
    local header, err, kind = Codec.readSegment(path, { book = onBook, event = onEvent, cursor = cursor, stop = stop })
    local stopped = not header and err == Segment.STOPPED
    for _, s in ipairs({ q_ids, q_foreign, q_exists, ins_book, upd_full, upd_meta, upd_last,
                         q_event, ins_event, upd_event, up_exported }) do
        s:close()
    end
    if q_exported then q_exported:close() end
    -- Nor does the row of a book come back when all of it was deleted.
    if header and summary.rows_made then
        for id, left_out in pairs(summary.rows_made) do
            if left_out and not stats:rowexec("SELECT 1 FROM page_stat_data WHERE id_book = " .. id .. " LIMIT 1;") then
                stats:exec("DELETE FROM book WHERE id = " .. id .. ";")
                state:exec("DELETE FROM foreign_books WHERE id_book = " .. id .. ";")
                now_foreign[id], summary.affected[id] = nil, nil
                summary.books_new = summary.books_new - 1
            end
        end
    end
    if header or stopped then
        for id, f in pairs(now_foreign) do
            set_foreign:reset():bind(id, f.md5, f.last_open):step()
        end
    end
    set_foreign:close()
    -- Consolidating and totals once, at the end: they take a while.
    if stopped then return summary, "partial" end
    if not header and kind == "io" then error(err, 0) end -- not the segment's fault
    if not header then return nil, err end
    -- Joining versions is the caller's, once per batch (importSegments).
    Store.consolidate(stats, summary.affected)
    Store.recomputeTotals(stats, summary.affected)
    return summary
end

--- Gathers the readings of each book's versions (see Versions of a book),
-- after the groups changed. Returns { removed (rows), affected (ids) }, or
-- nil and an error.
function Store:joinVersions()
    if not self.join_versions then return { removed = 0, affected = {} } end
    local stats = self:openStats()
    if not stats then return { removed = 0, affected = {} } end -- statistics not in use
    local state = self:openState()
    local affected = {}
    local keep = self:_openMd5()
    local ok, removed = pcall(function()
        stats:exec("BEGIN IMMEDIATE;")
        state:exec("BEGIN IMMEDIATE;")
        local n = Store.joinVersionsIn(stats, state, affected, keep)
        Store.consolidate(stats, affected)
        Store.recomputeTotals(stats, affected)
        return n
    end)
    if ok then
        local cok, cerr = pcall(stats.exec, stats, "COMMIT;")
        if cok then cok, cerr = pcall(state.exec, state, "COMMIT;") end
        if not cok then ok, removed = false, cerr end
    end
    if not ok then rollback(stats); rollback(state) end
    stats:close()
    state:close()
    if not ok then return nil, tostring(removed) end
    return { removed = removed, affected = affected }
end

--- Imports downloaded segments, one after another, in one transaction
-- per database: statistics committed first, so a crash in between at
-- worst repeats the (idempotent) import next time, and never marks
-- unimported data seen. Each segment has its own savepoint, so a bad file
-- leaves the others in.
--
-- The fingerprint check that keeps an all-exported database marked so
-- (see markClean) reads all of page_stat_data, which on an e-reader takes
-- far longer than merging a small segment: in a batch it's done once
-- before and once after, not for every segment.
--
-- nextItem() gives the segments, { path, device, name, size, etag,
-- cursor, keep_deleted (see mergeSegment) }, and nil when there are no
-- more for this batch. Returns a list
-- with each item's result, in order: { item, summary } or { item, err,
-- kind = "format" } (the file is bad, and left unseen). Or nil, an error
-- and "db" (database trouble): then nothing of the batch is in, and the
-- error is the first item's (others may not have been asked for).
--
-- With opts.stop() and an item's cursor (a table the caller keeps), a
-- big segment is merged in parts: when stop() says so, what's merged so
-- far is committed, the batch ends, and the last result is { item,
-- partial = true }. The same item given again, with its cursor, carries
-- on; it's seen once its last part is in. Merging is idempotent, so an
-- import stopped between parts and done again later gives the same
-- result; but a segment found bad in a later part keeps its earlier
-- parts (each record in them was valid).
function Store:importSegments(nextItem, now, opts)
    opts = opts or {}
    local stats, err = self:openStats()
    if not stats then return nil, err, "db" end
    local state = self:openState()
    local results = {}
    local ok, perr = pcall(function()
        stats:exec("BEGIN IMMEDIATE;")
        state:exec("BEGIN IMMEDIATE;")
        -- If everything was exported before this import, it still is after
        -- (imported events go into `exported`), so carry the fingerprint
        -- forward. Nothing else can write while we hold the write lock.
        -- (Statements that returned a row must be closed before COMMIT.)
        -- opts.drop_clean: a big import, in many batches, where reading all
        -- of page_stat_data twice a batch would cost more than the next
        -- export's full look (in the background): the mark goes instead.
        local was_clean = false
        if opts.drop_clean then
            state:exec("DELETE FROM meta WHERE key = 'clean_fingerprint';")
        else
            local q_clean = state:prepare("SELECT value FROM meta WHERE key = 'clean_fingerprint';")
            local clean_row = q_clean:step()
            q_clean:close()
            was_clean = clean_row and clean_row[1] == fingerprint(stats)
        end
        local join = self.join_versions
        local merge_opts = { join = join, keep_md5 = join and self:_openMd5() or nil }
        -- The identity groups, read once for the batch: they only change
        -- with a segment that adds a book row or changes one's title. With
        -- opts.cache (kept by the caller between batches), read again only
        -- when the book rows or the identity tables changed since.
        local cache = opts.cache
        local function groupsNow()
            local sig
            if cache then
                local n, maxid = stats:rowexec("SELECT count(*), max(id) FROM book;")
                local g = hasTable(state, "id_groups") and state:rowexec("SELECT count(*) FROM id_groups;") or 0
                local f = hasTable(state, "id_facts") and state:rowexec("SELECT count(*) FROM id_facts;") or 0
                sig = table.concat({ tostring(num(n)), tostring(num(maxid)), tostring(num(g)), tostring(num(f)) }, "/")
                if cache.groups_sig == sig and cache.groups then return cache.groups end
            end
            local groups = loadGroups(stats, state)
            if cache then cache.groups, cache.groups_sig = groups, sig end
            return groups
        end
        merge_opts.groups = join and groupsNow() or nil
        local changed, last_ok = {}, nil -- book rows changed in the batch; its last imported result
        local partial -- the summary so far of a segment stopped partway
        local imported = 0
        local item = nextItem()
        while item do
            stats:exec("SAVEPOINT segment;")
            state:exec("SAVEPOINT segment;")
            merge_opts.cursor, merge_opts.stop = item.cursor, item.cursor and opts.stop or nil
            merge_opts.keep_deleted = item.keep_deleted
            -- The book rows changed by the parts before this one.
            local so_far = item.cursor and item.cursor.summary
            local earlier = so_far and so_far.affected or {}
            if so_far then so_far.affected = {} end
            local s, e = mergeSegment(stats, state, item.path, merge_opts)
            if s and e == "partial" then
                -- This part is committed, and may be the last for now: done
                -- again from the start later, its readings are there and
                -- change nothing, so their books' totals wouldn't be looked
                -- at again.
                Store.recomputeTotals(stats, s.affected)
            end
            if s then
                for id in pairs(earlier) do s.affected[id] = true end
            end
            if s and e == "partial" then
                stats:exec("RELEASE segment;")
                state:exec("RELEASE segment;")
                imported = imported + 1
                results[#results + 1] = { item = item, partial = true }
                partial = s
                for id in pairs(s.affected) do changed[id] = true end
                -- Book rows added or changed in this part: the groups may differ.
                local books_changed = s.books_new + s.books_updated
                if cache and books_changed > (item.cursor.books_changed or 0) then cache.groups = nil end
                item.cursor.books_changed = books_changed
                break
            elseif s then
                SqlStore.putSeen(state, item.device, item.name, item.size, item.etag, now, s.events)
                stats:exec("RELEASE segment;")
                state:exec("RELEASE segment;")
                imported = imported + 1
                results[#results + 1] = { item = item, summary = s }
                last_ok = s
                for id in pairs(s.affected) do changed[id] = true end
                if join and (s.books_new > 0 or s.books_updated > 0) then
                    merge_opts.groups = loadGroups(stats, state)
                    if cache then cache.groups = nil end
                end
            else
                for _, conn in ipairs({ stats, state }) do
                    conn:exec("ROLLBACK TO segment;")
                    conn:exec("RELEASE segment;")
                end
                results[#results + 1] = { item = item, err = e, kind = "format" }
            end
            item = nextItem()
        end
        -- Versions of a book joined once for the batch, and only if it
        -- changed something (reading every group is slow on an e-reader:
        -- a quarter of a second, per segment, as it was).
        if join and next(changed) then
            local joined = {}
            local _, moved = Store.joinVersionsIn(stats, state, joined, merge_opts.keep_md5)
            if next(joined) then
                Store.consolidate(stats, joined)
                Store.recomputeTotals(stats, joined)
                -- Reported with the last segment imported, or the one
                -- still being imported when it's done.
                local into = last_ok or partial
                for id in pairs(joined) do into.affected[id] = true end
                -- Rows joined: the one still being imported carries on
                -- with the rows they went to.
                if partial and merge_opts.cursor and merge_opts.cursor.map then
                    followMoved(merge_opts.cursor.map, moved)
                end
            end
        end
        if was_clean and imported > 0 then
            state:prepare("INSERT OR REPLACE INTO meta (key, value) VALUES ('clean_fingerprint', ?);")
                :bind(fingerprint(stats)):step()
        end
    end)
    if ok then
        local cok, cerr = pcall(stats.exec, stats, "COMMIT;")
        if cok then
            cok, cerr = pcall(state.exec, state, "COMMIT;")
        end
        if not cok then ok, perr = false, cerr end
    end
    if not ok then
        rollback(stats)
        rollback(state)
    end
    stats:close()
    state:close()
    if not ok then return nil, tostring(perr), "db" end
    return results
end

--- Imports one downloaded segment (see importSegments). Returns the
-- summary, or nil, an error, and "format" (the file is bad) or "db"
-- (database trouble). Either way the segment is left unseen.
function Store:importSegment(path, device_id, name, size, etag, now)
    local given = false
    local results, err, kind = self:importSegments(function()
        if given then return nil end
        given = true
        return { path = path, device = device_id, name = name, size = size, etag = etag }
    end, now)
    if not results then return nil, err, kind end
    local r = results[1]
    if r.summary then return r.summary end
    return nil, r.err, r.kind
end

return Store
