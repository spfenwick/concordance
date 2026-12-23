--[[--
The annotation side of the statistics sync state database (concordance/state.sqlite3): the
merged state of every book's annotations, what this device's copy of each
book held when last looked at, what's waiting to be sent, and deletions
waiting for the user's decision. Main process only; every call is one short
transaction.

The merged state is a last-writer-wins map per (md5, kind): for each key the
record with the highest (updated, device, hash) wins, a deletion being a
record like any other (hash ""). That makes merging idempotent and order
independent. Deletions are kept, so a late old record can't bring an
annotation back.

Tables:

    ann_merged  (md5, kind, key) -> updated, device, deleted, hash, fields
    ann_local   (md5, kind, key) -> hash, upd: this device's copy, as last seen
    ann_books   (md5, kind) -> title, authors, path, observed, pending, held_at
    ann_held    (md5, kind, key): deletions waiting for the user
    ann_outbox  (md5, kind, key) -> updated: changes to send

Segments imported are recorded in the statistics' seen_segments and
bad_segments tables (their names, ann-…, can't clash with seg-…).

Versions of a book: id_pos (kept by id/store.lua) says which MD5s are the
same book with matching positions (the same body). A book's merged state is
then, key by key, the winner across all of them. Keys are creation times,
so an annotation made on one version is the same annotation on the others.
Changes are still recorded under the book's own MD5, so nothing on the
server changes and devices without the groups carry on as before.
--]]

local AnnFormat = require("concordance/ann/format")
local Keys = require("concordance/ann/keys")
local Schema = require("concordance/core/schema")
local SqlStore = require("concordance/core/sqlstore")
local Util = require("concordance/util")

local AnnStore = {}
AnnStore.__index = AnnStore

-- (No semicolons in SQL comments: ljsqlite3's exec splits on them.)
-- Databases this store's schema is known to be in (see core/schema.lua).
local schema_known = {}

local SCHEMA = [[
    CREATE TABLE IF NOT EXISTS ann_merged (
        md5     TEXT NOT NULL,
        kind    TEXT NOT NULL,
        key     TEXT NOT NULL,
        updated INTEGER NOT NULL,
        device  TEXT NOT NULL,
        deleted INTEGER NOT NULL,
        hash    TEXT NOT NULL,
        fields  TEXT,
        PRIMARY KEY (md5, kind, key)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS ann_local (
        md5  TEXT NOT NULL,
        kind TEXT NOT NULL,
        key  TEXT NOT NULL,
        hash TEXT NOT NULL,
        upd  INTEGER,
        PRIMARY KEY (md5, kind, key)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS ann_books (
        md5      TEXT NOT NULL,
        kind     TEXT NOT NULL,
        title    TEXT,
        authors  TEXT,
        path     TEXT,
        observed INTEGER NOT NULL DEFAULT 0,
        pending  INTEGER NOT NULL DEFAULT 0,
        held_at  INTEGER,
        PRIMARY KEY (md5, kind)
    );
    CREATE TABLE IF NOT EXISTS ann_held (
        md5  TEXT NOT NULL,
        kind TEXT NOT NULL,
        key  TEXT NOT NULL,
        PRIMARY KEY (md5, kind, key)
    ) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS ann_outbox (
        md5     TEXT NOT NULL,
        kind    TEXT NOT NULL,
        key     TEXT NOT NULL,
        updated INTEGER NOT NULL,
        PRIMARY KEY (md5, kind, key)
    ) WITHOUT ROWID;
]] .. Schema.ID_POS .. Schema.SEEN_SEGMENTS

--- Mass deletion: more than this many of a book's items gone at once waits
-- for the user.
AnnStore.MASS_MIN = 5

local num = SqlStore.num

--- opts: sq3, state_path, md5 (function: string -> hex digest; default ffi/sha2)
function AnnStore.new(opts)
    local self = setmetatable({}, AnnStore)
    self.SQ3 = assert(opts.sq3, "sq3 module")
    self.state_path = assert(opts.state_path)
    self.md5 = opts.md5 or require("ffi/sha2").md5
    return self
end

function AnnStore:open()
    local conn = SqlStore.connect(self.SQ3, self.state_path)
    Schema.ensure(conn, self.state_path, SCHEMA, schema_known)
    return conn
end

SqlStore.methods(AnnStore)

local prep, rows, cachedRows = SqlStore.prep, SqlStore.rows, SqlStore.cachedRows

-- Records ------------------------------------------------------------------------

--- Does record a win over record b (either may be nil)?
AnnStore.wins = SqlStore.wins

local function loadMerged(conn, md5, kind)
    local stmt = prep(conn, "SELECT key, updated, device, deleted, hash, fields FROM ann_merged WHERE md5 = ? AND kind = ?;")
    stmt:bind(md5, kind)
    local map, n = {}, 0
    for _, r in ipairs(cachedRows(stmt)) do
        map[r[1]] = { updated = num(r[2]), device = r[3], deleted = num(r[4]) == 1, hash = r[5], fields = r[6] }
        n = n + 1
    end
    return map, n
end

--- The other versions of the book whose positions match this one's.
local function peersOf(conn, md5)
    local stmt = prep(conn, [[
        SELECT g.md5 FROM id_pos me JOIN id_pos g ON g.grp = me.grp AND g.md5 <> me.md5
        WHERE me.md5 = ? ORDER BY g.md5;]])
    stmt:bind(md5)
    local out = {}
    for _, r in ipairs(cachedRows(stmt)) do out[#out + 1] = r[1] end
    return out
end

--- The merged state as it applies to this book: key by key, the winner
-- across it and its versions with matching positions. Also returns its
-- own records.
local function loadEffective(conn, md5, kind)
    local own = loadMerged(conn, md5, kind)
    local peers = peersOf(conn, md5)
    if #peers == 0 then return own, own end
    local eff = {}
    for key, m in pairs(own) do eff[key] = m end
    for _, peer in ipairs(peers) do
        for key, m in pairs(loadMerged(conn, peer, kind)) do
            if AnnStore.wins(m, eff[key]) then eff[key] = m end
        end
    end
    return eff, own
end

local function loadLocal(conn, md5, kind)
    local stmt = prep(conn, "SELECT key, hash, upd FROM ann_local WHERE md5 = ? AND kind = ?;")
    stmt:bind(md5, kind)
    local map, n = {}, 0
    for _, r in ipairs(cachedRows(stmt)) do
        map[r[1]] = { hash = r[2], upd = num(r[3]) }
        n = n + 1
    end
    return map, n
end

local function loadHeld(conn, md5, kind)
    local stmt = prep(conn, "SELECT key FROM ann_held WHERE md5 = ? AND kind = ?;")
    stmt:bind(md5, kind)
    local set, n = {}, 0
    for _, r in ipairs(cachedRows(stmt)) do set[r[1]] = true; n = n + 1 end
    return set, n
end

local function loadBook(conn, md5, kind)
    local stmt = prep(conn, "SELECT title, authors, path, observed, pending, held_at FROM ann_books WHERE md5 = ? AND kind = ?;")
    local r = stmt:bind(md5, kind):step()
    stmt:reset() -- no read left open at COMMIT
    if not r then return nil end
    return { title = r[1], authors = r[2], path = r[3], observed = num(r[4]) == 1, pending = num(r[5]) == 1,
             held_at = num(r[6]) }
end

local function ensureBook(conn, md5, kind, info)
    prep(conn, "INSERT OR IGNORE INTO ann_books (md5, kind, title, authors) VALUES (?, ?, ?, ?);")
        :bind(md5, kind, info and info.title, info and info.authors):step()
end

local function setBook(conn, md5, kind, col, value)
    prep(conn, "UPDATE ann_books SET " .. col .. " = ? WHERE md5 = ? AND kind = ?;"):bind(value, md5, kind):step()
end

local function putMerged(conn, md5, kind, key, rec)
    prep(conn, [[
        INSERT OR REPLACE INTO ann_merged (md5, kind, key, updated, device, deleted, hash, fields)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?);]])
        :bind(md5, kind, key, rec.updated, rec.device, rec.deleted and 1 or 0, rec.hash, rec.fields):step()
end

local function putOutbox(conn, md5, kind, key, updated)
    prep(conn, "INSERT OR REPLACE INTO ann_outbox (md5, kind, key, updated) VALUES (?, ?, ?, ?);")
        :bind(md5, kind, key, updated):step()
end

-- The records that apply to this book, as items (see ann/keys.lua). Also
-- returns the other keys of those items, the records themselves and the
-- book's own.
local function loadView(conn, md5, kind)
    local merged, own = loadEffective(conn, md5, kind)
    local view, alias = Keys.view(merged, kind, AnnStore.wins)
    return view, alias, merged, own
end

-- Does this item have a deletion waiting for the user (under any of its keys)?
local function isHeld(held, key, m)
    if held[key] then return true end
    for _, k in ipairs(m.keys or {}) do
        if held[k] then return true end
    end
    return false
end

-- Does the merged state (as items) differ from the snapshot (held keys aside)?
local function differs(view, snap, held)
    for key, m in pairs(view) do
        if not isHeld(held, key, m) then
            local s = snap[key]
            if m.deleted then
                if s then return true end
            elseif not s or s.hash ~= m.hash then
                return true
            end
        end
    end
    return false
end

local function writeLocal(conn, md5, kind, snap)
    local del = conn:prepare("DELETE FROM ann_local WHERE md5 = ? AND kind = ?;")
    del:bind(md5, kind):step()
    del:close()
    local ins = conn:prepare("INSERT INTO ann_local (md5, kind, key, hash, upd) VALUES (?, ?, ?, ?, ?);")
    for key, s in pairs(snap) do
        ins:reset():bind(md5, kind, key, s.hash, s.upd):step()
    end
    ins:close()
end

-- Local changes -------------------------------------------------------------------

--- Compares a book's current list with what this device saw last time, and
-- records the changes as this device's. opts: md5, kind, items, now, device,
-- title, authors, path.
--
-- The first time a book is seen here, nothing counts as deleted: items the
-- merged state lacks, or holds an older version of, are this device's;
-- anything else is left for applying. Afterwards, an item gone since last
-- time is a deletion, unless many went at once (see MASS_MIN), which is held
-- for the user (see resolveHeld).
--
-- Returns { added, changed, deleted, held (number newly held), pending
-- (merged state differs from the list), skipped }.
function AnnStore:observe(opts)
    local md5, kind, now, device = opts.md5, opts.kind, opts.now, opts.device
    local entries, skipped = Keys.encode(opts.items, kind, self.md5)
    return self:_tx(function(conn)
        ensureBook(conn, md5, kind, opts)
        local book = loadBook(conn, md5, kind)
        -- Recorded under this book's own MD5 (own); compared with what
        -- applies to it (its versions' records too) to tell what changed.
        local view, alias, merged, own = loadView(conn, md5, kind)
        local prev = loadLocal(conn, md5, kind)
        local held = loadHeld(conn, md5, kind)
        local snap, copies = Keys.assign(entries, view, alias, prev, book.observed, kind)
        local res = { added = 0, changed = 0, deleted = 0, held = 0, skipped = skipped }

        local recorded = false
        local function record(key, rec)
            if AnnStore.wins(rec, own[key]) then
                putMerged(conn, md5, kind, key, rec)
                putOutbox(conn, md5, kind, key, rec.updated)
                own[key] = rec
                if AnnStore.wins(rec, merged[key]) then merged[key] = rec end
                recorded = true
                return true
            end
        end
        -- Deletes an item: every record of it, or one of the others would
        -- bring it back. `keep`: except this one.
        local function remove(key, upd, keep)
            local m, done = view[key], false
            for _, k in ipairs(m and m.keys or { key }) do
                if k ~= keep and record(k, { updated = upd, device = device, deleted = true, hash = "" }) then
                    done = true
                end
            end
            return done
        end

        -- This device's copy as last seen, by the items' keys now.
        local before = {}
        for key, p in pairs(prev) do
            local to = alias[key] or key
            if not before[to] or key == to or (snap[to] and p.hash == snap[to].hash) then before[to] = p end
        end

        local here, new = {}, {} -- the items here by content, and how many new keys each time has
        for key, s in pairs(snap) do
            here[s.hash] = true
            local p = before[key]
            if not p then new[s.time] = (new[s.time] or 0) + 1 end
            local m = view[key]
            if not (book.observed and p and p.hash == s.hash) then
                local upd = s.upd or now
                -- Changed without its own timestamp moving on (an outside
                -- edit): it happened since we last looked, so now.
                if book.observed and p and (s.upd == nil or (p.upd and s.upd <= p.upd)) then upd = now end
                if not (m and m.hash == s.hash) then
                    -- Made from the merged record (this device had it): it's
                    -- later than it, whatever the clocks say. Otherwise a
                    -- record stamped by a clock running ahead would win, and
                    -- the edit be undone here.
                    if book.observed and p and m and p.hash == m.hash and upd <= m.updated then
                        upd = m.updated + 1
                    end
                    if record(key, { updated = upd, device = device, deleted = false, hash = s.hash, fields = s.fields }) then
                        if m and not m.deleted then res.changed = res.changed + 1 else res.added = res.added + 1 end
                        -- Its other records hold the old version, which
                        -- would now be another item.
                        if m and m.keys then remove(key, upd, key) end
                    end
                end
            end
            if next(held) and isHeld(held, key, m or {}) then
                -- Back again (undone, or restored by hand): no longer held.
                local stmt = conn:prepare("DELETE FROM ann_held WHERE md5 = ? AND kind = ? AND key = ?;")
                for _, k in ipairs(m and m.keys or { key }) do
                    stmt:reset():bind(md5, kind, k):step()
                    held[k] = nil
                end
                stmt:close()
            end
        end

        if book.observed then
            local gone = {}
            for key, p in pairs(before) do
                local m = view[key]
                -- Nothing to delete unless there's a record of it.
                if not snap[key] and m and not m.deleted and not isHeld(held, key, m) and not here[p.hash] then
                    -- The record was changed elsewhere, to another item
                    -- with the same time, and the one here has a new key:
                    -- it isn't gone, and the other one is still to come.
                    local time = key:match("^[^|]*")
                    if p.hash ~= m.hash and (new[time] or 0) > 0 then
                        new[time] = new[time] - 1
                    else
                        gone[#gone + 1] = key
                    end
                end
            end
            local mass = #gone > AnnStore.MASS_MIN
            if mass then
                local stmt = conn:prepare("INSERT OR IGNORE INTO ann_held (md5, kind, key) VALUES (?, ?, ?);")
                for _, key in ipairs(gone) do
                    stmt:reset():bind(md5, kind, key):step()
                    held[key] = true
                end
                stmt:close()
                setBook(conn, md5, kind, "held_at", now)
                res.held = #gone
            else
                for _, key in ipairs(gone) do
                    -- As for an edit: removing what the merged record
                    -- holds is later than it.
                    local m, upd = view[key], now
                    if before[key].hash == m.hash and upd <= m.updated then upd = m.updated + 1 end
                    if remove(key, upd) then res.deleted = res.deleted + 1 end
                end
            end
        end

        if recorded then
            -- The keys as they are with the new records.
            view, alias = Keys.view(merged, kind, AnnStore.wins)
            snap, copies = Keys.assign(entries, view, alias, snap, true, kind)
            -- The book's other versions here get them too.
            local peer_pending = prep(conn, "UPDATE ann_books SET pending = 1 WHERE md5 = ? AND kind = ? AND observed = 1;")
            for _, peer in ipairs(peersOf(conn, md5)) do peer_pending:reset():bind(peer, kind):step() end
        end
        writeLocal(conn, md5, kind, snap)
        local up = conn:prepare([[UPDATE ann_books SET observed = 1, pending = ?,
            title = coalesce(?, title), authors = coalesce(?, authors), path = coalesce(?, path)
            WHERE md5 = ? AND kind = ?;]])
        res.pending = #copies > 0 or differs(view, snap, held)
        up:bind(res.pending and 1 or 0, opts.title, opts.authors, opts.path, md5, kind):step()
        up:close()
        if not next(held) then setBook(conn, md5, kind, "held_at", nil) end
        return res
    end)
end

-- Applying the merged state ----------------------------------------------------------

--- What to change in a book's list to match the merged state (held
-- deletions aside). `items` is the current list. Returns a list of
-- { op = "add"|"replace"|"remove", key, index (replace/remove), item (add/replace) }.
function AnnStore:plan(md5, kind, items)
    local entries = Keys.encode(items, kind, self.md5)
    return self:_read(function(conn)
        local view, alias = loadView(conn, md5, kind)
        local held = loadHeld(conn, md5, kind)
        local snap, copies = Keys.assign(entries, view, alias, loadLocal(conn, md5, kind), true, kind)
        local ops = {}
        for key, m in pairs(view) do
            if not isHeld(held, key, m) then
                local s = snap[key]
                if m.deleted then
                    if s then ops[#ops + 1] = { op = "remove", key = key, index = s.index } end
                elseif not s then
                    local item = AnnFormat.itemFromJson(m.fields)
                    if item then ops[#ops + 1] = { op = "add", key = key, item = item } end
                elseif s.hash ~= m.hash then
                    local item = AnnFormat.itemFromJson(m.fields)
                    if item then ops[#ops + 1] = { op = "replace", key = key, index = s.index, item = item } end
                end
            end
        end
        table.sort(ops, function(a, b) return a.key < b.key end)
        for _, e in ipairs(copies) do ops[#ops + 1] = { op = "remove", key = e.time, index = e.index } end
        return ops
    end)
end

--- Records the list as this device's copy after applying (so the applied
-- changes aren't taken for local ones), and whether anything's left to apply.
function AnnStore:applied(md5, kind, items)
    local entries = Keys.encode(items, kind, self.md5)
    return self:_tx(function(conn)
        ensureBook(conn, md5, kind)
        local view, alias = loadView(conn, md5, kind)
        local snap, copies = Keys.assign(entries, view, alias, loadLocal(conn, md5, kind), true, kind)
        writeLocal(conn, md5, kind, snap)
        local pending = #copies > 0 or differs(view, snap, loadHeld(conn, md5, kind))
        local stmt = conn:prepare("UPDATE ann_books SET observed = 1, pending = ? WHERE md5 = ? AND kind = ?;")
        stmt:bind(pending and 1 or 0, md5, kind):step()
        stmt:close()
        return pending
    end)
end

--- Books with merged changes not in their list yet, where this device has
-- seen them: { { md5, kind, path }, … }.
function AnnStore:toWrite()
    return self:_read(function(conn)
        local out = {}
        for _, r in ipairs(rows(conn:prepare([[
            SELECT md5, kind, path FROM ann_books
            WHERE pending = 1 AND path IS NOT NULL ORDER BY path, kind;]]))) do
            out[#out + 1] = { md5 = r[1], kind = r[2], path = r[3] }
        end
        return out
    end)
end

--- The kinds of list seen at this path for this book (to tell an empty
-- list's kind).
function AnnStore:kindsAt(md5, path)
    return self:_read(function(conn)
        local stmt = conn:prepare("SELECT kind FROM ann_books WHERE md5 = ? AND path = ? AND observed = 1;")
        stmt:bind(md5, path)
        local out = {}
        for _, r in ipairs(rows(stmt)) do out[#out + 1] = r[1] end
        return out
    end)
end

function AnnStore:isPending(md5, kind)
    return self:_read(function(conn)
        local b = loadBook(conn, md5, kind)
        return b ~= nil and b.pending
    end)
end

--- After the groups changed (IdStore:refreshGroups): looks again at what's
-- to be applied to these books, seen on this device. md5s = { [md5] = true }.
-- Returns those now with changes to apply: { ["md5\0kind"] = { md5, kind } }.
function AnnStore:regroup(md5s)
    return self:_tx(function(conn)
        local out = {}
        local stmt = conn:prepare("SELECT kind FROM ann_books WHERE md5 = ? AND observed = 1;")
        for md5 in pairs(md5s) do
            stmt:reset():bind(md5)
            local kinds = {}
            local r = stmt:step()
            while r do kinds[#kinds + 1] = r[1]; r = stmt:step() end
            for _, kind in ipairs(kinds) do
                local view, alias = loadView(conn, md5, kind)
                local snap = {}
                for key, p in pairs(loadLocal(conn, md5, kind)) do snap[alias[key] or key] = p end
                local pending = differs(view, snap, loadHeld(conn, md5, kind))
                setBook(conn, md5, kind, "pending", pending and 1 or 0)
                if pending then out[md5 .. "\0" .. kind] = { md5 = md5, kind = kind } end
            end
        end
        stmt:close()
        return out
    end)
end

-- Held deletions -----------------------------------------------------------------------

--- Books with held deletions: { { md5, kind, title, authors, count, total, held_at }, … }
function AnnStore:held()
    return self:_read(function(conn)
        local out = {}
        for _, r in ipairs(rows(conn:prepare([[
            SELECT h.md5, h.kind, b.title, b.authors, count(*), b.held_at,
                   (SELECT count(*) FROM ann_local l WHERE l.md5 = h.md5 AND l.kind = h.kind)
            FROM ann_held h LEFT JOIN ann_books b ON b.md5 = h.md5 AND b.kind = h.kind
            GROUP BY h.md5, h.kind ORDER BY b.held_at, h.md5, h.kind;]]))) do
            local count = num(r[5])
            out[#out + 1] = { md5 = r[1], kind = r[2], title = r[3], authors = r[4], count = count,
                              held_at = num(r[6]), total = count + num(r[7]) }
        end
        return out
    end)
end

--- The user's answer for a book's held deletions: "remove" (delete them
-- everywhere) or "restore" (put them back here, from the merged state).
function AnnStore:resolveHeld(md5, kind, answer, now, device)
    return self:_tx(function(conn)
        local held = loadHeld(conn, md5, kind)
        -- What applies to the book, as in observe(): an annotation may have
        -- been recorded under another version of it.
        local view, alias, _, own = loadView(conn, md5, kind)
        local n = 0
        if answer == "remove" then
            local done = {}
            for held_key in pairs(held) do
                local key = alias[held_key] or held_key
                local m = view[key]
                if m and not m.deleted and not done[key] then
                    done[key] = true
                    -- Later than what it removes, whatever the clocks say:
                    -- the user has just said so.
                    local rec = { updated = math.max(now, m.updated + 1), device = device, deleted = true, hash = "" }
                    for _, k in ipairs(m.keys or { key }) do
                        if AnnStore.wins(rec, own[k]) then
                            putMerged(conn, md5, kind, k, rec)
                            putOutbox(conn, md5, kind, k, rec.updated)
                        end
                    end
                    n = n + 1
                end
            end
            -- The other versions of the book here lose them too.
            if n > 0 then
                local seen = conn:prepare("UPDATE ann_books SET pending = 1 WHERE md5 = ? AND kind = ? AND observed = 1;")
                for _, peer in ipairs(peersOf(conn, md5)) do seen:reset():bind(peer, kind):step() end
                seen:close()
            end
        end
        local del = conn:prepare("DELETE FROM ann_held WHERE md5 = ? AND kind = ?;")
        del:bind(md5, kind):step()
        del:close()
        setBook(conn, md5, kind, "held_at", nil)
        if answer == "restore" then setBook(conn, md5, kind, "pending", 1) end
        return n
    end)
end

-- Export --------------------------------------------------------------------------------

--- Writes a segment of the changes waiting to be sent. opts: device_id,
-- out_path, now, max_records. Returns nil when there's nothing to send, else
-- { records, books, more, size }. After a confirmed upload, call
-- markExported with the same file.
-- Older versions could record a time before 1970, when a device's clock
-- wasn't set: no reader takes one, so it's sent as 0.
function AnnStore:export(opts)
    return self:_read(function(conn)
        local stmt = conn:prepare([[
            SELECT o.md5, o.kind, o.key, max(m.updated, 0), m.device, m.deleted, m.fields
            FROM ann_outbox o JOIN ann_merged m ON m.md5 = o.md5 AND m.kind = o.kind AND m.key = o.key
            ORDER BY o.md5, o.kind, o.key LIMIT ?;]])
        stmt:bind(opts.max_records)
        local recs = rows(stmt)
        if #recs == 0 then return nil end
        local md5s, books = {}, {}
        local bstmt = conn:prepare("SELECT title, authors FROM ann_books WHERE md5 = ? AND (title IS NOT NULL OR authors IS NOT NULL) LIMIT 1;")
        local lines = {}
        for _, r in ipairs(recs) do
            local md5 = r[1]
            if not md5s[md5] then
                md5s[md5] = true
                local b = bstmt:reset():bind(md5):step()
                books[#books + 1] = AnnFormat.bookLine{ md5 = md5, title = b and b[1], authors = b and b[2] }
                lines[#lines + 1] = books[#books]
            end
            lines[#lines + 1] = AnnFormat.recordLine{
                md5 = md5, kind = r[2], key = r[3], updated = num(r[4]), device = r[5],
                fields_json = num(r[6]) ~= 1 and r[7] or nil,
            }
        end
        bstmt:close()
        assert(Util.writeFile(opts.out_path, {
            AnnFormat.headerLine(opts.device_id, opts.now), "\n",
            table.concat(lines, "\n"), "\n",
            AnnFormat.trailerLine(#books, #recs), "\n",
        }))
        local size = assert(Util.fileSize(opts.out_path))
        return { records = #recs, books = #books, more = #recs >= opts.max_records, size = size }
    end)
end

local INSERT_SEEN = [[
    INSERT OR REPLACE INTO seen_segments (device_id, name, size, etag, imported_at, events)
    VALUES (?, ?, ?, ?, ?, ?);
]]

--- After a confirmed upload: what the segment holds is sent (unless it
-- changed again since), and the segment is seen.
function AnnStore:markExported(path, device_id, name, size, etag, now)
    return self:_tx(function(conn)
        local del = conn:prepare("DELETE FROM ann_outbox WHERE md5 = ? AND kind = ? AND key = ? AND updated <= ?;")
        local header, err = AnnFormat.readSegment(path, { record = function(r)
            del:reset():bind(r.md5, r.kind, r.key, r.upd):step()
        end })
        del:close()
        if not header then error(err, 0) end
        local stmt = conn:prepare(INSERT_SEEN)
        stmt:bind(device_id, name, size, etag, now, header.records):step()
        stmt:close()
        return header.records
    end)
end

--- Everything in the merged state is to be sent again (a new server or
-- folder, or annotation sync turned on again).
function AnnStore:requeueAll()
    return self:_tx(function(conn)
        conn:exec("INSERT OR REPLACE INTO ann_outbox (md5, kind, key, updated) SELECT md5, kind, key, updated FROM ann_merged;")
    end)
end

-- Import --------------------------------------------------------------------------------

--- Merges a downloaded segment. Returns { records, applied, affected =
-- { ["md5\0kind"] = { md5, kind } } }, or nil, an error and "format" or "db".
-- The segment is recorded as seen in the same transaction.
function AnnStore:importSegment(path, device_id, name, size, etag, now)
    local summary = { records = 0, applied = 0, affected = {} }
    local ok, res, err = pcall(self._tx, self, function(conn)
        local q = conn:prepare("SELECT updated, device, hash FROM ann_merged WHERE md5 = ? AND kind = ? AND key = ?;")
        local put = conn:prepare([[
            INSERT OR REPLACE INTO ann_merged (md5, kind, key, updated, device, deleted, hash, fields)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);]])
        local unsend = conn:prepare("DELETE FROM ann_outbox WHERE md5 = ? AND kind = ? AND key = ? AND updated <= ?;")
        local book_info = {}
        local function onRecord(r)
            summary.records = summary.records + 1
            local rec = { updated = r.upd, device = r.dev, deleted = r.t == "x",
                          hash = r.t == "a" and self.md5(r.fields_json) or "", fields = r.fields_json }
            local cur = q:reset():bind(r.md5, r.kind, r.key):step()
            local m = cur and { updated = num(cur[1]), device = cur[2], hash = cur[3] }
            if AnnStore.wins(rec, m) then
                put:reset():bind(r.md5, r.kind, r.key, rec.updated, rec.device, rec.deleted and 1 or 0,
                    rec.hash, rec.fields):step()
                unsend:reset():bind(r.md5, r.kind, r.key, rec.updated):step()
                summary.applied = summary.applied + 1
                local id = r.md5 .. "\0" .. r.kind
                if not summary.affected[id] then
                    summary.affected[id] = { md5 = r.md5, kind = r.kind }
                    ensureBook(conn, r.md5, r.kind, book_info[r.md5])
                end
            end
        end
        local header, rerr, rkind = AnnFormat.readSegment(path, {
            book = function(b) book_info[b.md5] = b end,
            record = onRecord,
        })
        for _, s in ipairs({ q, put, unsend }) do s:close() end
        if not header then error(rkind == "io" and rerr or { format = rerr }, 0) end
        local pend = conn:prepare("UPDATE ann_books SET pending = 1 WHERE md5 = ? AND kind = ?;")
        local fill = conn:prepare([[UPDATE ann_books SET title = coalesce(title, ?), authors = coalesce(authors, ?)
                                    WHERE md5 = ? AND kind = ?;]])
        for _, a in pairs(summary.affected) do
            pend:reset():bind(a.md5, a.kind):step()
            local b = book_info[a.md5]
            if b then fill:reset():bind(b.title, b.authors, a.md5, a.kind):step() end
        end
        -- The versions of these books with matching positions, seen here,
        -- are affected too.
        local seen = conn:prepare("UPDATE ann_books SET pending = 1 WHERE md5 = ? AND kind = ? AND observed = 1;")
        local extra = {}
        for _, a in pairs(summary.affected) do
            for _, peer in ipairs(peersOf(conn, a.md5)) do
                local id = peer .. "\0" .. a.kind
                if not summary.affected[id] then
                    seen:reset():bind(peer, a.kind):step()
                    if num(conn:rowexec("SELECT changes();")) ~= 0 then extra[id] = { md5 = peer, kind = a.kind } end
                end
            end
        end
        seen:close()
        for id, a in pairs(extra) do summary.affected[id] = a end
        pend:close()
        fill:close()
        local stmt = conn:prepare(INSERT_SEEN)
        stmt:bind(device_id, name, size, etag, now, header.records):step()
        stmt:close()
        return summary
    end)
    if ok then return res end
    if type(res) == "table" and res.format then return nil, res.format, "format" end
    return nil, tostring(res or err), "db"
end

-- Status --------------------------------------------------------------------------------

function AnnStore:counts()
    return self:_read(function(conn)
        return {
            annotations = num(conn:rowexec("SELECT count(*) FROM ann_merged WHERE deleted = 0;")),
            deleted = num(conn:rowexec("SELECT count(*) FROM ann_merged WHERE deleted = 1;")),
            books = num(conn:rowexec("SELECT count(DISTINCT md5) FROM ann_merged WHERE deleted = 0;")),
            outbox = num(conn:rowexec("SELECT count(*) FROM ann_outbox;")),
            pending = num(conn:rowexec("SELECT count(*) FROM ann_books WHERE pending = 1;")),
            held = num(conn:rowexec("SELECT count(DISTINCT md5 || kind) FROM ann_held;")),
        }
    end)
end

return AnnStore
