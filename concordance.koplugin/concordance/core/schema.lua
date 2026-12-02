--[[ Running a store's CREATE TABLE IF NOT EXISTS block only when it's needed.

Every store call opens its own connection, and on a Kobo running a store's
schema costs about 4 ms even when every table is there: ~0.2 s a sync, on
the UI thread. SQLite's schema_version (in the file's header, so cheap to
read) goes up on every CREATE, ALTER and DROP, and starts again in a new
file. So a store that has run its schema on a database at version v knows
its tables are still there while the version is v; a deleted, replaced or
altered database has another version and gets the schema again.
]]

local M = {}

-- Tables more than one store reads, declared once here so the copies can't
-- drift: CREATE TABLE IF NOT EXISTS keeps whichever shape ran first. Each
-- store appends the ones it uses to its own schema.
-- (No semicolons in SQL comments: ljsqlite3's exec splits on them.)

--- Segments imported, every stream's (their name prefixes don't clash).
M.SEEN_SEGMENTS = [[
    CREATE TABLE IF NOT EXISTS seen_segments (
        device_id   TEXT    NOT NULL,
        name        TEXT    NOT NULL,
        size        INTEGER,
        etag        TEXT,
        imported_at INTEGER,
        events      INTEGER,
        PRIMARY KEY (device_id, name)
    );
]]

--- Joined versions of a book (kept by id/store.lua).
M.ID_GROUPS = [[
    CREATE TABLE IF NOT EXISTS id_groups (
        md5 TEXT PRIMARY KEY,
        grp TEXT NOT NULL
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS id_groups_grp ON id_groups (grp);
]]

--- Versions whose positions match (kept by id/store.lua).
M.ID_POS = [[
    CREATE TABLE IF NOT EXISTS id_pos (
        md5 TEXT PRIMARY KEY,
        grp TEXT NOT NULL
    ) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS id_pos_grp ON id_pos (grp);
]]

local function version(conn)
    local v = conn:rowexec("PRAGMA schema_version;")
    return v ~= nil and tonumber(v) or nil
end

--- Runs schema on conn unless the caller ran it on this database (path) and
-- the database's schema hasn't changed since. known is the caller's own
-- table, path -> schema_version after its schema last ran.
function M.ensure(conn, path, schema, known)
    local v = version(conn)
    if v ~= nil and known[path] == v then return end
    conn:exec(schema)
    known[path] = version(conn)
end

return M
