--[[--
JSON and segment-file encoding for Concordance's statistics sync.

A small strict JSON reader and writer of its own, rather than KOReader's
`json` module: segment files are an interchange format other devices
read, so the exact output (integers written as integers, fixed key order
for event lines, UTF-8 passed through, control characters escaped) is
pinned down here, and the tests run without KOReader.

A segment is JSON Lines:

    {"t":"h","format":"statsync","v":1,"minor":0,"device":"…","created":…}
    {"t":"b","md5":"…","title":"…","authors":"…","series":"…","language":"…","pages":…,"last_open":…}
    …
    {"t":"e","md5":"…","page":…,"start":…,"dur":…,"tp":…}
    …
    {"t":"end","books":<count>,"events":<count>}

Book records come before the events that use them. The trailer makes a
truncated file detectable. Readers reject an unknown major version `v`,
and skip record types they don't know within a known major version, so
new record types (such as the planned "del") can be added as a minor
version.
--]]

local Codec = {}

Codec.FORMAT = "statsync"
Codec.VERSION = 1 -- major: readers reject other values
Codec.MINOR = 0

-- JSON writing -------------------------------------------------------------

local escapes = {
    ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
    ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t",
}
local function escapeChar(c)
    return escapes[c] or string.format("\\u%04x", c:byte())
end

local function encodeString(s)
    return '"' .. s:gsub('[%c"\\]', escapeChar) .. '"'
end
Codec.encodeString = encodeString

local function encodeNumber(n)
    if n ~= n or n == math.huge or n == -math.huge then
        error("statsync codec: cannot encode " .. tostring(n))
    end
    if n == math.floor(n) and n > -2^53 and n < 2^53 then
        return string.format("%d", n)
    end
    return string.format("%.17g", n)
end

local encode
local function isArray(t)
    local n = #t
    if n == 0 then return getmetatable(t) == Codec.array_mt end
    for k in pairs(t) do
        if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then return false end
    end
    return true
end

encode = function(v, out)
    local tv = type(v)
    if v == nil or v == Codec.null then
        out[#out + 1] = "null"
    elseif tv == "boolean" then
        out[#out + 1] = v and "true" or "false"
    elseif tv == "number" then
        out[#out + 1] = encodeNumber(v)
    elseif tv == "string" then
        out[#out + 1] = encodeString(v)
    elseif tv == "cdata" then -- int64 from SQLite
        out[#out + 1] = encodeNumber(tonumber(v))
    elseif tv == "table" then
        if isArray(v) then
            out[#out + 1] = "["
            for i = 1, #v do
                if i > 1 then out[#out + 1] = "," end
                encode(v[i], out)
            end
            out[#out + 1] = "]"
        else
            local keys = {}
            for k in pairs(v) do
                if type(k) ~= "string" then error("statsync codec: non-string key") end
                keys[#keys + 1] = k
            end
            table.sort(keys)
            out[#out + 1] = "{"
            for i, k in ipairs(keys) do
                if i > 1 then out[#out + 1] = "," end
                out[#out + 1] = encodeString(k)
                out[#out + 1] = ":"
                encode(v[k], out)
            end
            out[#out + 1] = "}"
        end
    else
        error("statsync codec: cannot encode a " .. tv)
    end
end

Codec.null = setmetatable({}, { __tostring = function() return "null" end })
Codec.array_mt = {}

--- Encodes a Lua value as JSON. Object keys are sorted.
function Codec.encode(v)
    local out = {}
    encode(v, out)
    return table.concat(out)
end

-- JSON reading -------------------------------------------------------------

local function decodeError(s, pos, msg)
    error({ concordance_json = true, msg = string.format("%s at character %d", msg, pos) }, 0)
end

--- The UTF-8 for a code point (below 0x110000).
local function utf8char(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
    return string.char(0xF0 + math.floor(cp / 0x40000),
        0x80 + math.floor(cp / 0x1000) % 0x40,
        0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

Codec.utf8Char = utf8char

local unescapes = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

local decodeValue

local function skip(s, pos)
    return s:find("[^ \t\r\n]", pos) or #s + 1
end

-- lenient: see Codec.decode.
local function decodeString(s, pos, lenient)
    -- pos is at the opening quote
    local parts = {}
    local i = pos + 1
    while true do
        -- JSON's control characters: %c would refuse a 0x7F too.
        local j = s:find('["\\%z\1-\31]', i)
        if not j then decodeError(s, pos, "unterminated string") end
        local c = s:sub(j, j)
        if c == '"' then
            parts[#parts + 1] = s:sub(i, j - 1)
            return table.concat(parts), j + 1
        elseif c == "\\" then
            parts[#parts + 1] = s:sub(i, j - 1)
            local e = s:sub(j + 1, j + 1)
            if e == "u" then
                local hex = s:match("^%x%x%x%x", j + 2)
                if not hex then decodeError(s, j, "bad \\u escape") end
                local cp = tonumber(hex, 16)
                local nexti = j + 6
                if cp >= 0xD800 and cp <= 0xDBFF then
                    local lo = s:match("^\\u(%x%x%x%x)", nexti)
                    lo = lo and tonumber(lo, 16)
                    if lo and lo >= 0xDC00 and lo <= 0xDFFF then
                        cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                        nexti = nexti + 6
                    end
                end
                if cp >= 0xD800 and cp <= 0xDFFF then -- half a pair is no character
                    if not lenient then decodeError(s, j, "unpaired surrogate") end
                    cp = 0xFFFD
                end
                parts[#parts + 1] = utf8char(cp)
                i = nexti
            elseif unescapes[e] then
                parts[#parts + 1] = unescapes[e]
                i = j + 2
            else
                decodeError(s, j, "bad escape")
            end
        else
            decodeError(s, j, "control character in string")
        end
    end
end

local function decodeNumber(s, pos)
    -- JSON's grammar: no leading zeros, digits after "." and "e".
    local last = select(2, s:find("^-?%d+", pos))
    if not last or s:find("^-?0%d", pos) then decodeError(s, pos, "bad number") end
    if s:find("^%.", last + 1) then
        last = select(2, s:find("^%.%d+", last + 1)) or decodeError(s, pos, "bad number")
    end
    if s:find("^[eE]", last + 1) then
        last = select(2, s:find("^[eE][-+]?%d+", last + 1)) or decodeError(s, pos, "bad number")
    end
    local n = tonumber(s:sub(pos, last))
    -- 1e999: infinite here, and couldn't be written again.
    if not n or n == math.huge or n == -math.huge then decodeError(s, pos, "bad number") end
    return n, last + 1
end

local literals = { ["true"] = true, ["false"] = false, ["null"] = Codec.null }

decodeValue = function(s, pos, depth, lenient)
    if depth > 32 then decodeError(s, pos, "too deeply nested") end
    pos = skip(s, pos)
    local c = s:sub(pos, pos)
    if c == "{" then
        local obj = {}
        pos = skip(s, pos + 1)
        if s:sub(pos, pos) == "}" then return obj, pos + 1 end
        while true do
            if s:sub(pos, pos) ~= '"' then decodeError(s, pos, "expected a key") end
            local key
            key, pos = decodeString(s, pos, lenient)
            pos = skip(s, pos)
            if s:sub(pos, pos) ~= ":" then decodeError(s, pos, "expected ':'") end
            local val
            val, pos = decodeValue(s, pos + 1, depth + 1, lenient)
            if obj[key] ~= nil then decodeError(s, pos, "duplicate key " .. key) end
            if val ~= Codec.null then obj[key] = val end
            pos = skip(s, pos)
            local d = s:sub(pos, pos)
            if d == "}" then return obj, pos + 1 end
            if d ~= "," then decodeError(s, pos, "expected ',' or '}'") end
            pos = skip(s, pos + 1)
        end
    elseif c == "[" then
        local arr = setmetatable({}, Codec.array_mt)
        pos = skip(s, pos + 1)
        if s:sub(pos, pos) == "]" then return arr, pos + 1 end
        while true do
            local val
            val, pos = decodeValue(s, pos, depth + 1, lenient)
            arr[#arr + 1] = val
            pos = skip(s, pos)
            local d = s:sub(pos, pos)
            if d == "]" then return arr, pos + 1 end
            if d ~= "," then decodeError(s, pos, "expected ',' or ']'") end
            pos = pos + 1
        end
    elseif c == '"' then
        return decodeString(s, pos, lenient)
    elseif c == "-" or c:match("%d") then
        return decodeNumber(s, pos)
    else
        for word, val in pairs(literals) do
            if s:sub(pos, pos + #word - 1) == word then return val, pos + #word end
        end
        decodeError(s, pos, "unexpected character")
    end
end

--- Decodes JSON text. Returns the value, or nil and an error message.
-- `null` inside objects drops the key; a top-level null gives Codec.null.
-- lenient: half a surrogate pair becomes U+FFFD rather than an error (a
-- server's answer: one odd file name mustn't make a listing unreadable).
function Codec.decode(s, lenient)
    if type(s) ~= "string" then return nil, "not a string" end
    local ok, val, pos = pcall(decodeValue, s, 1, 0, lenient)
    if not ok then
        if type(val) == "table" and val.concordance_json then return nil, val.msg end
        return nil, tostring(val)
    end
    if skip(s, pos) <= #s then return nil, "trailing characters at " .. pos end
    return val
end

-- Segment records -----------------------------------------------------------

local function isInt(v, min)
    return type(v) == "number" and v % 1 == 0 and v >= (min or -2^53) and v < 2^53
end

local function isMd5(v)
    -- KOReader's partial MD5 is 32 hex digits; allow any short token.
    return type(v) == "string" and #v > 0 and #v <= 64 and not v:find("[%c\"\\]")
end

--- The event line for (md5, page, start, dur, tp), in the fixed key order
-- the fast path of `parseLine` recognises.
function Codec.eventLine(md5, page, start, dur, tp)
    return string.format('{"t":"e","md5":%s,"page":%d,"start":%d,"dur":%d,"tp":%d}',
        encodeString(md5), page, start, dur, tp)
end

local BOOK_FIELDS = { "title", "authors", "series", "language", "pages", "last_open" }
Codec.BOOK_FIELDS = BOOK_FIELDS

function Codec.bookLine(b)
    local parts = { '{"t":"b","md5":', encodeString(b.md5) }
    for _, k in ipairs(BOOK_FIELDS) do
        local v = b[k]
        if v ~= nil then
            parts[#parts + 1] = ',"' .. k .. '":'
            parts[#parts + 1] = type(v) == "string" and encodeString(v) or encodeNumber(tonumber(v))
        end
    end
    parts[#parts + 1] = "}"
    return table.concat(parts)
end

local function str(v) return v == nil and "" or tostring(v) end

--- Tie-break between book records with the same last_open, so that rows
-- only other devices use converge whatever the order. "N/A" is what a
-- field that isn't there is stored as: the same as none, and any other
-- value wins over it.
function Codec.bookMetaKey(b)
    local function field(v) return v == "N/A" and "" or str(v) end
    return table.concat({ field(b.title), field(b.authors), field(b.series), field(b.language), str(b.pages) }, "\0")
end

function Codec.headerLine(device_id, created)
    return Codec.encode{
        t = "h", format = Codec.FORMAT, v = Codec.VERSION, minor = Codec.MINOR,
        device = device_id, created = created,
    }
end

function Codec.trailerLine(nbooks, nevents)
    return string.format('{"t":"end","books":%d,"events":%d}', nbooks, nevents)
end

local FAST_EVENT = '^{"t":"e","md5":"([%w_%-]+)","page":(%-?%d+),"start":(%-?%d+),"dur":(%-?%d+),"tp":(%-?%d+)}$'

--- Parses and validates one line. Returns a record table, or nil and an error.
-- Events come back as { t="e", md5, page, start, dur, tp }.
function Codec.parseLine(line)
    local md5, page, start, dur, tp = line:match(FAST_EVENT)
    local rec
    if md5 then
        rec = { t = "e", md5 = md5, page = tonumber(page), start = tonumber(start),
                dur = tonumber(dur), tp = tonumber(tp) }
    else
        local err
        rec, err = Codec.decode(line)
        if not rec then return nil, err end
        if type(rec) ~= "table" or type(rec.t) ~= "string" then return nil, "not a record" end
    end
    local t = rec.t
    if t == "e" then
        if not isMd5(rec.md5) then return nil, "bad md5" end
        if not (isInt(rec.page, 0) and isInt(rec.start, 0) and isInt(rec.dur, 0) and isInt(rec.tp, 0)) then
            return nil, "bad event fields"
        end
    elseif t == "b" then
        if not isMd5(rec.md5) then return nil, "bad md5" end
        for _, k in ipairs({ "title", "authors", "series", "language" }) do
            if rec[k] ~= nil and type(rec[k]) ~= "string" then return nil, "bad book " .. k end
        end
        for _, k in ipairs({ "pages", "last_open" }) do
            if rec[k] ~= nil and not isInt(rec[k]) then return nil, "bad book " .. k end
        end
    end
    return rec
end

--- Reads a segment file line by line.
-- `handlers.book(rec)` and `handlers.event(rec)` are called in file order
-- (either may be nil). Returns the header, or nil and an error; the
-- callbacks may already have been called for an invalid file, so callers
-- that write as they go must roll back on error.
function Codec.readSegment(path, handlers)
    -- Required here, not at the top: tools/concordance-dump.lua embeds this
    -- file on its own, and core/segment.lua requires this one.
    local Segment = require("concordance/core/segment")
    local function valid() return true end -- parseLine has checked it
    return Segment.read(path, {
        format = Codec.FORMAT, versions = { [Codec.VERSION] = true }, check_device = true,
        parse = Codec.parseLine,
        book = valid,
        records = { e = valid },
        count = "events", handler = "event",
        before_book = "event before its book record", count_error = "record counts don't match trailer",
    }, handlers)
end

--- Segment file names: seg-<10-digit sequence>.jsonl.zst (zstd-compressed;
-- uncompressed .jsonl segments were 0.2.2's, in another folder).
function Codec.segmentName(seq)
    return string.format("seg-%010d.jsonl.zst", seq)
end

function Codec.segmentSeq(name)
    local n = type(name) == "string" and name:match("^seg%-(%d+)%.jsonl%.zst$")
    -- As Segment.naming: at most what a number holds exactly.
    return n and #n <= 15 and tonumber(n) or nil
end

return Codec
