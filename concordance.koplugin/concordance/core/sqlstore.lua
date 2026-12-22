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

--- Every row of stmt; closes it.
function SqlStore.rows(stmt)
    local out = {}
    local r = stmt:step()
    while r do
        out[#out + 1] = r
        r = stmt:step()
    end
    stmt:close()
    return out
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

--- Gives Class _tx(fn) (a write transaction) and _read(fn), each on a
-- connection of its own from self:open().
function SqlStore.methods(Class)
    function Class:_tx(fn) return SqlStore.transaction(self:open(), fn) end
    function Class:_read(fn) return SqlStore.withConn(self:open(), fn) end
end

return SqlStore
