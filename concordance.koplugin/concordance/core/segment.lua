--[[--
What the four segment formats share (statistics: core/codec.lua, annotations:
ann/format.lua, book data: book/format.lua, book identity: id/format.lua).

A segment is JSON lines: a header ({"t":"h","format":…,"v":…,"minor":…,
"device":…,"created":…}), then records, then a trailer ({"t":"end",…})
counting them. Formats with book records ("b") put each book's before the
records about it. A reader rejects another major version (v) and skips
record types it doesn't know (a newer minor version).
--]]

local Codec = require("concordance/core/codec")

local Segment = {}

--- An integer in [min, max) (by default, any one a double holds exactly).
function Segment.isInt(v, min, max)
    return type(v) == "number" and v % 1 == 0 and v >= (min or -2^53) and v < (max or 2^53)
end

--- A non-empty string of at most max (64) bytes, with nothing a JSON
-- string would need escaped.
function Segment.isToken(v, max)
    return type(v) == "string" and #v > 0 and #v <= (max or 64) and not v:find("[%c\"\\]")
end

function Segment.headerLine(format, version, minor, device_id, created)
    return Codec.encode{
        t = "h", format = format, v = version, minor = minor,
        device = device_id, created = created,
    }
end

--- A format's segment file names, <prefix>-<10 digits>.jsonl.zst: returns
-- name(seq) and seq(name) (nil for any other name).
function Segment.naming(prefix)
    local pattern = "^" .. prefix:gsub("%-", "%%-") .. "%-(%d+)%.jsonl%.zst$"
    local function name(seq)
        return string.format("%s-%010d.jsonl.zst", prefix, seq)
    end
    local function seq(n)
        local digits = type(n) == "string" and n:match(pattern)
        -- More digits than a number holds exactly isn't one of ours.
        return digits and #digits <= 15 and tonumber(digits) or nil
    end
    return name, seq
end

--- Decodes a line into a record (a table with a string t), or nil and an error.
function Segment.decodeRecord(line)
    local rec, err = Codec.decode(line)
    if type(rec) ~= "table" or type(rec.t) ~= "string" then return nil, err or "not a record" end
    return rec
end

--- A book record of the annotation and book data formats.
function Segment.validBook(rec)
    if not Segment.isToken(rec.md5) then return nil, "bad md5" end
    if (rec.title ~= nil and type(rec.title) ~= "string") or (rec.authors ~= nil and type(rec.authors) ~= "string") then
        return nil, "bad book record"
    end
    return true
end

-- A format's check of a record. If it raises, the record is bad: what's in
-- a file can be anything, and one that stopped the import would stop it at
-- every sync.
local function checked(check, rec, header)
    local ran, ok, err = pcall(check, rec, header)
    if not ran then return nil, "bad record: " .. tostring(ok) end
    return ok, err
end

--- Reads a segment file line by line, checking it as it goes.
--
-- spec:
--   format, versions ({ [v] = true }: the major versions read)
--   parse(line) -> record or nil, error (default decodeRecord)
--   check_device: the header's device must be a token
--   book(rec) -> true or nil, error: validates a book record; nil for a
--     format without them
--   records: { [t] = function(rec, header) -> true or nil, error }: the
--     record types counted in the trailer, each validated (and filled in)
--     by its function
--   count: the trailer's field counting them ("records", "events")
--   handler: the handlers entry called with each ("record", "event")
--   before_book: the error for one before its book's record
--   count_error: the error for counts that don't match the trailer
--   on_header(header): called with the header once read
--
-- handlers.book(rec) and handlers[spec.handler](rec) are called in file
-- order (either may be nil); they may already have been called for an
-- invalid file, so callers that write as they go must roll back on error.
-- Returns the header, with the counts (books, and spec.count) added; or
-- nil and an error, and "io" when the file couldn't be read (which says
-- nothing about what's in it).
-- What Segment.read returns (as its error) when handlers.stop said to stop.
Segment.STOPPED = "stopped"

local readFrom

function Segment.read(path, spec, handlers)
    local f, ferr = io.open(path, "rb")
    if not f then return nil, ferr, "io" end
    local ok, res, err, kind = pcall(readFrom, f, spec, handlers or {})
    if not ok then -- a handler raised
        pcall(f.close, f)
        error(res, 0)
    end
    return res, err, kind
end

-- Reads the open file f, and closes it.
readFrom = function(f, spec, handlers)
    local parse = spec.parse or Segment.decodeRecord
    local on_record = handlers[spec.handler]
    local header, trailer, err
    local nbooks, nrecords, lineno = 0, 0, 0
    local books_seen = {}
    -- handlers.cursor: a table kept between calls. handlers.stop(), asked
    -- after each record: true stops the reading there, saving in the
    -- cursor where it got to, and the next call with that cursor carries
    -- on from there (the handlers aren't called again for what was read).
    local cursor, stop = handlers.cursor, handlers.stop
    if cursor and cursor.offset then
        f:seek("set", cursor.offset)
        header, nbooks, nrecords, lineno, books_seen = cursor.header, cursor.nbooks, cursor.nrecords, cursor.lineno, cursor.books_seen
    end
    while true do
        local line, read_err = f:read("*l")
        if not line then
            if read_err then
                f:close()
                return nil, read_err, "io"
            end
            break
        end
        lineno = lineno + 1
        if line:sub(-1) == "\r" then line = line:sub(1, -2) end
        if trailer then err = "data after trailer"; break end
        local rec, perr = parse(line)
        if not rec then err = perr; break end
        local t = rec.t
        if lineno == 1 then
            if t ~= "h" or rec.format ~= spec.format then err = "missing header"; break end
            if not spec.versions[rec.v] then err = "unsupported format version " .. tostring(rec.v); break end
            if spec.check_device and not Segment.isToken(rec.device) then err = "bad device in header"; break end
            header = rec
            if spec.on_header then spec.on_header(header) end
        elseif t == "h" then
            err = "second header"; break
        elseif t == "b" and spec.book then
            local ok, berr = checked(spec.book, rec)
            if not ok then err = berr; break end
            nbooks = nbooks + 1
            books_seen[rec.md5] = true
            if handlers.book then handlers.book(rec) end
        elseif spec.records[t] then
            local ok, verr = checked(spec.records[t], rec, header)
            if not ok then err = verr; break end
            if spec.book and not books_seen[rec.md5] then err = spec.before_book; break end
            nrecords = nrecords + 1
            if on_record then on_record(rec) end
            if stop and stop() then
                if cursor then
                    cursor.offset, cursor.header, cursor.nbooks, cursor.nrecords = f:seek(), header, nbooks, nrecords
                    cursor.lineno, cursor.books_seen = lineno, books_seen
                end
                f:close()
                return nil, Segment.STOPPED
            end
        elseif t == "end" then
            if (spec.book and rec.books ~= nbooks) or rec[spec.count] ~= nrecords then
                err = spec.count_error; break
            end
            trailer = rec
        end
        -- Other record types: a newer minor version, skipped.
    end
    f:close()
    if err then return nil, string.format("line %d: %s", lineno, err) end
    if not header then return nil, "empty file" end
    if not trailer then return nil, "truncated (no trailer)" end
    if spec.book then header.books = nbooks end
    header[spec.count] = nrecords
    return header
end

return Segment
