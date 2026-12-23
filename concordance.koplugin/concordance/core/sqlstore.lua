--[[--
What the SQLite stores (stats/store.lua, ann/store.lua, book/store.lua, id/store.lua)
share: opening a connection, running a call in a transaction or a read,
cached prepared statements, and the last-writer-wins order of records.

Every store call opens its own connection and closes it when done.
SqlStore.methods(Class) gives a store class _tx(fn) and _read(fn), which
open the connection with self:open().
--]]

local SqlStore = {}

SqlStore.BUSY_TIMEOUT_MS = 5000

--- A column's value as a number (SQLite integers come back as int64 cdata).
function SqlStore.num(v) return v ~= nil and tonumber(v) or nil end

function SqlStore.packn(...) return { n = select("#", ...), ... } end
local packn = SqlStore.packn

--- Opens the database at path, waiting up to BUSY_TIMEOUT_MS for locks.
function SqlStore.connect(sq3, path)
    local conn = sq3.open(path)
    conn:set_busy_timeout(SqlStore.BUSY_TIMEOUT_MS)
    return conn
end

-- Prepared statements, kept for the rest of a connection's call (_tx or
-- _read) so a call over many books prepares each one once: on a Kobo a
-- prepare costs about as much as the lookup it's for. conn -> { sql -> stmt }.
local stmt_cache = setmetatable({}, { __mode = "k" })

--- The statement for sql on conn, ready to bind (kept: don't close it, and
-- read all its rows before using the same sql again).
function SqlStore.prep(conn, sql)
    local c = stmt_cache[conn]
    if not c then
        c = {}
        stmt_cache[conn] = c
    end
    local stmt = c[sql]
    if stmt then
        stmt:reset()
        stmt:clearbind()
    else
        stmt = conn:prepare(sql)
        c[sql] = stmt
    end
    return stmt
end

--- Closes conn, and with it its statements (cached ones too).
function SqlStore.close(conn)
    stmt_cache[conn] = nil
    conn:close()
end

--- Every row of a statement from prep() (left open, for the next use).
function SqlStore.cachedRows(stmt)
    local out = {}
    local r = stmt:step()
    while r do
        out[#out + 1] = r
        r = stmt:step()
    end
    return out
end

--- Every row of stmt; closes it.
function SqlStore.rows(stmt)
    local out = SqlStore.cachedRows(stmt)
    stmt:close()
    return out
end

--- Does record a win over record b (either may be nil)? The highest
-- (updated, device, hash) wins.
function SqlStore.wins(a, b)
    if not a then return false end
    if not b then return true end
    if a.updated ~= b.updated then return a.updated > b.updated end
    if a.device ~= b.device then return a.device > b.device end
    return a.hash > b.hash
end

--- Runs fn(conn), then closes conn. Returns what fn returns; raises what
-- it raises.
function SqlStore.withConn(conn, fn)
    local res = packn(pcall(fn, conn))
    SqlStore.close(conn)
    if not res[1] then error(res[2], 0) end
    return unpack(res, 2, res.n)
end

--- Runs fn(conn) in a write transaction (rolled back if fn raises or the
-- commit fails), then closes conn.
function SqlStore.transaction(conn, fn)
    -- Fails when another process holds the database for too long.
    local begun, why = pcall(conn.exec, conn, "BEGIN IMMEDIATE;")
    if not begun then
        SqlStore.close(conn)
        error(why, 0)
    end
    local res = packn(pcall(fn, conn))
    if res[1] then
        local ok, err = pcall(conn.exec, conn, "COMMIT;")
        if not ok then res = { false, err, n = 2 } end
    end
    if not res[1] then pcall(conn.exec, conn, "ROLLBACK;") end
    SqlStore.close(conn)
    if not res[1] then error(res[2], 0) end
    return unpack(res, 2, res.n)
end

-- Tables more than one store uses (see core/schema.lua) ---------------------

SqlStore.INSERT_SEEN = [[
    INSERT OR REPLACE INTO seen_segments (device_id, name, size, etag, imported_at, events)
    VALUES (?, ?, ?, ?, ?, ?);
]]

--- Records a segment as seen; events: how many records it holds.
function SqlStore.putSeen(conn, device_id, name, size, etag, now, events)
    local stmt = conn:prepare(SqlStore.INSERT_SEEN)
    stmt:bind(device_id, name, size, etag, now, events):step()
    stmt:close()
end

--- The other versions of the book whose positions match this one's, sorted.
function SqlStore.positionPeers(conn, md5)
    local stmt = SqlStore.prep(conn, [[
        SELECT g.md5 FROM id_pos me JOIN id_pos g ON g.grp = me.grp AND g.md5 <> me.md5
        WHERE me.md5 = ? ORDER BY g.md5;]])
    stmt:bind(md5)
    local out = {}
    for _, r in ipairs(SqlStore.cachedRows(stmt)) do out[#out + 1] = r[1] end
    return out
end

--- Gives Class _tx(fn) (a write transaction) and _read(fn), each on a
-- connection of its own from self:open(), and for a stream's segments
-- _importTx(fn) and _markSent(...).
function SqlStore.methods(Class)
    function Class:_tx(fn) return SqlStore.transaction(self:open(), fn) end
    function Class:_read(fn) return SqlStore.withConn(self:open(), fn) end

    --- _tx for importing a segment: what fn returns, or nil, an error and
    -- "format" (the file is bad: fn raised it with SqlStore.badSegment) or "db".
    function Class:_importTx(fn)
        local ok, res = pcall(self._tx, self, fn)
        if ok then return res end
        if type(res) == "table" and res.format then return nil, res.format, "format" end
        return nil, tostring(res), "db"
    end

    --- After a confirmed upload: takes the records of the segment at path
    -- (read with readSegment) out of the outbox, and records it as seen.
    -- seen: { device_id, name, size, etag, now }. del: the DELETE statement;
    -- values(record): what to bind to it. Returns the number of records.
    function Class:_markSent(readSegment, path, seen, del, values)
        return self:_tx(function(conn)
            local stmt = conn:prepare(del)
            local header, err = readSegment(path, { record = function(r)
                stmt:reset():bind(values(r)):step()
            end })
            stmt:close()
            if not header then error(err, 0) end
            SqlStore.putSeen(conn, seen.device_id, seen.name, seen.size, seen.etag, seen.now, header.records)
            return header.records
        end)
    end
end

--- Raises a readSegment error (its error and kind) for _importTx: "io" says
-- nothing about what's in the file.
function SqlStore.badSegment(err, kind)
    error(kind == "io" and err or { format = err }, 0)
end

return SqlStore
