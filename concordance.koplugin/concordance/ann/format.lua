--[[--
Annotation records and segment files for Concordance's annotation stream.

An annotation is one item of KOReader's `annotations` list (a page
bookmark, a highlight or a note). Here it's identified by
(md5, kind, key): the book's partial MD5, "rolling" (CREngine, positions are
XPointers) or "paging" (PDF/DjVu, page coordinates), and a key made from its
creation time (see AnnFormat.keys). Its content is every field except the
ones that depend on this device's layout (pageno, pageref).

A segment is JSON Lines, compressed like the statistics segments:

    {"t":"h","format":"statsync-ann","v":1,"minor":0,"device":"…","created":…}
    {"t":"b","md5":"…","title":"…","authors":"…"}
    {"t":"a","md5":"…","kind":"rolling","key":"…","upd":…,"dev":"…","f":{…}}
    {"t":"x","md5":"…","kind":"rolling","key":"…","upd":…,"dev":"…"}
    {"t":"end","books":n,"records":m}

"a" is an annotation as added or edited, "x" a deletion. `upd` is when the
change was made (epoch seconds), `dev` the device that made it (it can
differ from the segment's device when a device republishes, e.g. after a
change of server). Readers reject an unknown major version and skip record
types they don't know.
--]]

local Codec = require("concordance/core/codec")
local Segment = require("concordance/core/segment")

local AnnFormat = {}

AnnFormat.FORMAT = "statsync-ann"
AnnFormat.VERSION = 1
AnnFormat.MINOR = 0
--- Version number recorded with bad segments (apart from the statistics').
AnnFormat.BAD_VERSION = 100000 + AnnFormat.VERSION * 1000 + AnnFormat.MINOR

AnnFormat.KINDS = { rolling = true, paging = true }

--- Fields that depend on this device's layout: recomputed, never sent.
AnnFormat.LOCAL_FIELDS = { pageno = true, pageref = true }

-- Lua values <-> JSON values -------------------------------------------------
-- Annotation fields are plain Lua data, but not always JSON-shaped: a
-- multi-page PDF highlight's `ext` is keyed by page number. Tables with
-- keys other than 1..n or strings are written as {"~lua":[[k,v],…]}.

local LUA_TAG = "~lua"

local function keyOrder(a, b)
    local ta, tb = type(a), type(b)
    if ta ~= tb then return ta == "number" end
    return a < b
end

local toJson
toJson = function(v, depth)
    local tv = type(v)
    if tv == "string" or tv == "boolean" then return v end
    if tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then error("can't sync a number like " .. tostring(v)) end
        return v
    end
    if tv ~= "table" then error("can't sync a " .. tv) end
    if depth > 12 then error("annotation nested too deeply") end
    local n, all_strings, count = #v, true, 0
    for k in pairs(v) do
        count = count + 1
        if type(k) ~= "string" then all_strings = false end
    end
    if count == 0 then return {} end
    if n == count then
        local arr = setmetatable({}, Codec.array_mt)
        for i = 1, n do arr[i] = toJson(v[i], depth + 1) end
        return arr
    end
    if all_strings then
        local obj = {}
        for k, x in pairs(v) do obj[k] = toJson(x, depth + 1) end
        return obj
    end
    local keys = {}
    for k in pairs(v) do
        local tk = type(k)
        if tk ~= "string" and tk ~= "number" then error("can't sync a " .. tk .. " key") end
        keys[#keys + 1] = k
    end
    table.sort(keys, keyOrder)
    local pairs_out = setmetatable({}, Codec.array_mt)
    for i, k in ipairs(keys) do
        pairs_out[i] = setmetatable({ k, toJson(v[k], depth + 1) }, Codec.array_mt)
    end
    return { [LUA_TAG] = pairs_out }
end

local fromJson
fromJson = function(v)
    if type(v) ~= "table" then return v end
    local tagged = v[LUA_TAG]
    if type(tagged) == "table" and next(v, next(v)) == nil then
        local out = {}
        for _, kv in ipairs(tagged) do
            if type(kv) == "table" and kv[1] ~= nil then out[kv[1]] = fromJson(kv[2]) end
        end
        return out
    end
    local out = {}
    for k, x in pairs(v) do out[k] = fromJson(x) end
    return out
end
AnnFormat.fromJson = fromJson

--- Any Lua value as canonical JSON text (sorted keys, tables with
-- non-JSON keys tagged as above), or nil and an error.
function AnnFormat.encodeValue(v)
    local ok, res = pcall(function() return Codec.encode(toJson(v, 0)) end)
    if not ok then return nil, tostring(res) end
    return res
end

--- The Lua value back from encodeValue's JSON text (nil if it isn't JSON).
function AnnFormat.decodeValue(json)
    local v = Codec.decode(json)
    if v == nil or v == Codec.null then return nil end
    return fromJson(v)
end

--- The fields of a KOReader annotation that are synced, as canonical JSON
-- text (sorted keys), or nil and an error.
function AnnFormat.fieldsJson(item)
    local copy = {}
    for k, v in pairs(item) do
        if type(k) == "string" and not AnnFormat.LOCAL_FIELDS[k] then copy[k] = v end
    end
    local ok, res = pcall(function() return Codec.encode(toJson(copy, 0)) end)
    if not ok then return nil, tostring(res) end
    return res
end

--- Can this item be sent as an annotation of this kind? (What readers check.)
function AnnFormat.validItem(item, kind)
    if type(item) ~= "table" then return false end
    local page = item.page
    if kind == "rolling" then
        if type(page) ~= "string" or page == "" then return false end
    elseif type(page) ~= "number" or page % 1 ~= 0 or page < 0 or page >= 2^53 then
        return false
    end
    return item.datetime == nil or type(item.datetime) == "string"
end

--- A KOReader annotation (a new table) from fields JSON.
function AnnFormat.itemFromJson(json)
    local v = Codec.decode(json)
    if type(v) ~= "table" then return nil end
    local item = fromJson(v)
    for k in pairs(AnnFormat.LOCAL_FIELDS) do item[k] = nil end
    return item
end

-- Times -----------------------------------------------------------------------

--- KOReader's "%Y-%m-%d %H:%M:%S" (this device's local time) as epoch seconds.
function AnnFormat.parseTime(s)
    if type(s) ~= "string" then return nil end
    local y, mo, d, h, mi, sec = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d) (%d%d):(%d%d):(%d%d)$")
    if not y then return nil end
    return os.time{ year = tonumber(y), month = tonumber(mo), day = tonumber(d),
                    hour = tonumber(h), min = tonumber(mi), sec = tonumber(sec) }
end

--- When an item was last changed, by its own timestamps (nil if it has none).
function AnnFormat.itemTime(item)
    return AnnFormat.parseTime(item.datetime_updated) or AnnFormat.parseTime(item.datetime)
end

-- Keys --------------------------------------------------------------------------

local function posText(p)
    if type(p) == "table" then
        return string.format("%.3f,%.3f", tonumber(p.x) or 0, tonumber(p.y) or 0)
    end
    return p == nil and "" or tostring(p)
end

local function positionKey(item, kind)
    if kind == "paging" then
        return tostring(item.page) .. "|" .. posText(item.pos0) .. "|" .. posText(item.pos1)
    end
    return posText(item.pos0 or item.page) .. "|" .. posText(item.pos1)
end

--- Keys for the items of one list (same order). An item's key is its
-- creation time; items sharing a creation time get their position added
-- (KOReader's own match rule), and exact duplicates a counter.
function AnnFormat.keys(items, kind)
    local per_time = {}
    for _, item in ipairs(items) do
        local dt = type(item.datetime) == "string" and item.datetime or ""
        per_time[dt] = (per_time[dt] or 0) + 1
    end
    local keys, used = {}, {}
    for i, item in ipairs(items) do
        local dt = type(item.datetime) == "string" and item.datetime or ""
        local key = dt
        if per_time[dt] > 1 or dt == "" then key = dt .. "|" .. positionKey(item, kind) end
        if used[key] then
            local n = 2
            while used[key .. "#" .. n] do n = n + 1 end
            key = key .. "#" .. n
        end
        used[key] = true
        keys[i] = key
    end
    return keys
end

--- "rolling" or "paging" for a non-empty list from a sidecar, by its items.
function AnnFormat.listKind(list)
    local first = type(list) == "table" and list[1]
    if type(first) ~= "table" then return nil end
    if type(first.page) == "string" then return "rolling" end
    if type(first.page) == "number" then return "paging" end
end

-- Segment lines -------------------------------------------------------------------

local enc = Codec.encodeString

function AnnFormat.headerLine(device_id, created)
    return Segment.headerLine(AnnFormat.FORMAT, AnnFormat.VERSION, AnnFormat.MINOR, device_id, created)
end

function AnnFormat.bookLine(b)
    local parts = { '{"t":"b","md5":', enc(b.md5) }
    if b.title then parts[#parts + 1] = ',"title":' .. enc(b.title) end
    if b.authors then parts[#parts + 1] = ',"authors":' .. enc(b.authors) end
    parts[#parts + 1] = "}"
    return table.concat(parts)
end

--- An add/edit record (fields_json from fieldsJson) or, with fields_json
-- nil, a deletion.
function AnnFormat.recordLine(r)
    local head = string.format('{"t":"%s","md5":%s,"kind":%s,"key":%s,"upd":%d,"dev":%s',
        r.fields_json and "a" or "x", enc(r.md5), enc(r.kind), enc(r.key), r.updated, enc(r.device))
    if r.fields_json then return head .. ',"f":' .. r.fields_json .. "}" end
    return head .. "}"
end

function AnnFormat.trailerLine(nbooks, nrecords)
    return string.format('{"t":"end","books":%d,"records":%d}', nbooks, nrecords)
end

local isInt, isToken = Segment.isInt, Segment.isToken

--- Checks one record (already decoded). Returns true or nil and an error.
local function validRecord(rec)
    if not isToken(rec.md5) then return nil, "bad md5" end
    if not AnnFormat.KINDS[rec.kind] then return nil, "bad kind" end
    if type(rec.key) ~= "string" or #rec.key == 0 or #rec.key > 4096 then return nil, "bad key" end
    if not isInt(rec.upd, 0) then return nil, "bad upd" end
    if rec.dev ~= nil and not isToken(rec.dev) then return nil, "bad dev" end
    if rec.t == "a" then
        local f = rec.f
        if type(f) ~= "table" or getmetatable(f) == Codec.array_mt then return nil, "bad fields" end
        local page = f.page
        if rec.kind == "rolling" and type(page) ~= "string" then return nil, "rolling annotation without an XPointer" end
        if rec.kind == "paging" and not isInt(page, 0) then return nil, "paging annotation without a page number" end
        if f.datetime ~= nil and type(f.datetime) ~= "string" then return nil, "bad datetime" end
    end
    return true
end

local SPEC = {
    format = AnnFormat.FORMAT, versions = { [AnnFormat.VERSION] = true }, check_device = true,
    book = Segment.validBook,
    records = {},
    count = "records", handler = "record",
    before_book = "record before its book record", count_error = "record counts don't match trailer",
}
for _, t in ipairs({ "a", "x" }) do
    SPEC.records[t] = function(rec, header)
        local ok, err = validRecord(rec)
        if not ok then return nil, err end
        rec.dev = rec.dev or header.device
        if t == "a" then rec.fields_json = Codec.encode(rec.f) end
        return true
    end
end

--- Reads an annotation segment. handlers.book(rec), handlers.record(rec)
-- (rec.t "a" or "x"; for "a", rec.fields_json is the canonical JSON of
-- rec.f) are called in file order. Returns the header (with counts), or nil
-- and an error; callers must roll back what the callbacks did on error.
function AnnFormat.readSegment(path, handlers)
    return Segment.read(path, SPEC, handlers)
end

--- Segment file names: ann-<10-digit sequence>.jsonl.zst
AnnFormat.segmentName, AnnFormat.segmentSeq = Segment.naming("ann")

return AnnFormat
