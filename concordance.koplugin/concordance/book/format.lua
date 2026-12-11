--[[--
Book data records and segment files for Concordance's third stream: things
about a book that the user sets by hand and that are the same on every
device. Each is a property of a book, identified by (md5, prop):

    status              "reading", "abandoned" (on hold) or "complete"
    rating              1 to 5
    note                the review text
    meta.<key>          custom metadata (title, authors, series,
                        series_index, keywords, language, description)
    toc.<kind>          handmade table of contents, { enabled, items }
    flows.<kind>        hidden flows, { enabled, items }
    coll.<id>           in collection <id> (favorites, or one of the user's): true
    hist                last opened (epoch seconds), from the reading history
    progress            how far through the book (0 to 1), KOReader's
                        percent_finished: for display
    pos.<kind>          the reading position: an XPointer (rolling) or a
                        page number (paging); sent by versions before
                        0.90.9, now neither sent nor written (the place is
                        KOReader's progress sync's)

Collections themselves are properties of a record that isn't a book, its
MD5 "collections" (BookFormat.COLLECTIONS): coll.<id> -> { name }. The ID
stays the same when a collection is renamed (see book/coll.lua).

<kind> is "rolling" (CREngine, positions are XPointers) or "paging"
(PDF/DjVu, page numbers), as for annotations.

A segment is JSON Lines, compressed like the others:

    {"t":"h","format":"statsync-book","v":1,"minor":0,"device":"…","created":…}
    {"t":"b","md5":"…","title":"…","authors":"…"}
    {"t":"p","md5":"…","prop":"status","upd":…,"dev":"…","v":"complete"}
    {"t":"x","md5":"…","prop":"rating","upd":…,"dev":"…"}
    {"t":"end","books":n,"records":m}

"p" sets a property, "x" clears it. `upd` is when the change was made
(epoch seconds), `dev` the device that made it. Readers reject an unknown
major version and skip record types they don't know; properties they don't
know are kept and passed on, but never applied.
--]]

local AnnFormat = require("concordance/ann/format")
local Codec = require("concordance/core/codec")
local Segment = require("concordance/core/segment")

local BookFormat = {}

BookFormat.FORMAT = "statsync-book"
BookFormat.VERSION = 1
BookFormat.MINOR = 4
--- Version number recorded with bad segments (apart from the other streams').
BookFormat.BAD_VERSION = 200000 + BookFormat.VERSION * 1000 + BookFormat.MINOR

BookFormat.STATUSES = { reading = true, abandoned = true, complete = true }

--- Custom metadata keys (KOReader's BookInfo props that can be customized).
BookFormat.META_KEYS = { "title", "authors", "series", "series_index", "keywords", "language", "description" }

--- Properties kept in the sidecar's `summary`.
BookFormat.SUMMARY_PROPS = { "status", "rating", "note" }

--- Properties written into books that aren't open (the rest wait for the
-- book to be opened).
BookFormat.CLOSED_PROPS = { status = true, rating = true, note = true }
for _, k in ipairs(BookFormat.META_KEYS) do BookFormat.CLOSED_PROPS["meta." .. k] = true end

--- Properties about the book rather than places in it: every version of a
-- book (files sharing a UUID, see docs/IDENTITY.md) shares them. The handmade
-- TOC and flows hold positions, so they're only shared by versions whose
-- positions match (see isPositionProp).
-- Collection memberships are shared too (see isGroupProp), and so is
-- when the book was last opened.
BookFormat.GROUP_PROPS = { hist = true }
for prop in pairs(BookFormat.CLOSED_PROPS) do BookFormat.GROUP_PROPS[prop] = true end

--- The reading history property (see book/hist.lua).
BookFormat.HISTORY = "hist"

--- Reading progress: the sidecar's percent_finished, rounded to
-- 1 / BookFormat.PROGRESS_SCALE. Shown in the file browser (and by Athenaeum for
-- cloud books); never used to move to a place in the book, which stays
-- KOReader's progress sync's. Written into closed books that have a status
-- (a percentage would make ZenOS show a book without one as being read),
-- not into the open book (see docs/BOOKDATA.md, Reading progress).
BookFormat.PROGRESS = "progress"
BookFormat.PROGRESS_SCALE = 10000 -- 0.01 %: the value survives KOReader saving it (14 digits)
BookFormat.CLOSED_PROPS[BookFormat.PROGRESS] = true

--- The reading position (KOReader's last_xpointer or last_page). Versions
-- before 0.90.9 sent it with the progress; it's still known, so their
-- records merge quietly, but it's no longer sent or written into books:
-- the place is left to KOReader's progress sync (see docs/BOOKDATA.md,
-- Reading position).
BookFormat.POSITION = "pos"

--- The position property for a kind ("rolling" or "paging").
function BookFormat.positionProp(kind)
    return BookFormat.POSITION .. "." .. kind
end

--- The kind of a position property, or nil.
function BookFormat.positionKind(prop)
    local kind = type(prop) == "string" and prop:match("^pos%.(%a+)$")
    return kind and AnnFormat.KINDS[kind] and kind or nil
end

--- A percent_finished value as recorded (rounded), or nil if it isn't one.
function BookFormat.progressValue(v)
    v = tonumber(v)
    if not v or v ~= v or v < 0 then return nil end
    if v > 1 then v = 1 end
    local scale = BookFormat.PROGRESS_SCALE
    return math.floor(v * scale + 0.5) / scale
end

--- The record holding the collections (not a book; not hex, so no MD5 clashes).
BookFormat.COLLECTIONS = "collections"

--- A catalog book this device has no file for (a cloud book, from Athenæum)
-- is recorded under its catalog ID: "uuid:" and the UUID, lowercase. Not
-- hex, so no MD5 clashes; older versions keep it as one more book. An
-- identity link names the UUID, so every device joins it to the book's
-- files like any version of the book (see docs/IDENTITY.md, "Cloud books").
BookFormat.UUID_PREFIX = "uuid:"

--- The key for the catalog book with this UUID (normalized, lowercase).
function BookFormat.uuidKey(uuid)
    return BookFormat.UUID_PREFIX .. uuid
end

--- The UUID of a catalog book's key, or nil for other keys.
function BookFormat.keyUuid(md5)
    return type(md5) == "string" and md5:sub(1, #BookFormat.UUID_PREFIX) == BookFormat.UUID_PREFIX
        and md5:sub(#BookFormat.UUID_PREFIX + 1) or nil
end

--- KOReader's own collection, which can't be renamed or removed.
BookFormat.FAVORITES = "favorites"

--- The collection ID of a property, or nil.
function BookFormat.collId(prop)
    local id = type(prop) == "string" and prop:match("^coll%.([%w_%-]+)$")
    if id and #id <= 40 then return id end
end

--- Is this property shared by every version of a book?
function BookFormat.isGroupProp(prop)
    return BookFormat.GROUP_PROPS[prop] or BookFormat.collId(prop) ~= nil
end

--- Is this property shared by versions of a book whose positions match
-- (the same body: level 2 in docs/IDENTITY.md)? The handmade TOC and flows,
-- and the reading progress and position.
function BookFormat.isPositionProp(prop)
    if prop == BookFormat.PROGRESS then return true end
    local what = type(prop) == "string" and prop:match("^(%a+)%.%a+$")
    return what == "toc" or what == "flows" or what == BookFormat.POSITION
end

local META = {}
for _, k in ipairs(BookFormat.META_KEYS) do META["meta." .. k] = k end

--- The custom metadata key of a property, or nil.
function BookFormat.metaKey(prop) return META[prop] end

local isInt, isToken = Segment.isInt, Segment.isToken

-- Handmade TOC and hidden flows items: the position is an XPointer
-- (rolling) or a page number (paging).
local function validItems(items, kind, what)
    if items == nil then return true end
    if type(items) ~= "table" then return nil, "bad " .. what .. " items" end
    for _, item in ipairs(items) do
        if type(item) ~= "table" then return nil, "bad " .. what .. " item" end
        if kind == "rolling" then
            if type(item.xpointer) ~= "string" or item.xpointer == "" then
                return nil, what .. " item without an XPointer"
            end
        elseif not isInt(item.page, 0) then
            return nil, what .. " item without a page number"
        end
    end
    return true
end

--- Checks a property's value (as Lua, after decoding). Unknown properties
-- are fine. Returns true or nil and an error.
function BookFormat.validValue(prop, v)
    if prop == "status" then
        if not BookFormat.STATUSES[v] then return nil, "bad status" end
    elseif prop == "rating" then
        if not isInt(v, 1, 6) then return nil, "bad rating" end
    elseif prop == "note" then
        if type(v) ~= "string" then return nil, "bad note" end
    elseif META[prop] then
        if type(v) ~= "string" and type(v) ~= "number" then return nil, "bad " .. prop end
    elseif prop == BookFormat.HISTORY then
        if not isInt(v, 0) then return nil, "bad hist" end
    elseif prop == BookFormat.PROGRESS then
        if type(v) ~= "number" or v ~= v or v < 0 or v > 1 then return nil, "bad progress" end
    elseif BookFormat.positionKind(prop) == "rolling" then
        if type(v) ~= "string" or v == "" then return nil, "bad " .. prop end
    elseif BookFormat.positionKind(prop) == "paging" then
        if not isInt(v, 1) then return nil, "bad " .. prop end
    elseif BookFormat.collId(prop) then
        -- A book's membership, or a collection (on the collections record).
        if v ~= true and not (type(v) == "table" and type(v.name) == "string" and v.name ~= "") then
            return nil, "bad " .. prop
        end
    else
        local what, kind = prop:match("^(%a+)%.(%a+)$")
        if (what == "toc" or what == "flows") and AnnFormat.KINDS[kind] then
            if type(v) ~= "table" then return nil, "bad " .. prop end
            if v.enabled ~= nil and type(v.enabled) ~= "boolean" then return nil, "bad " .. prop .. " enabled" end
            return validItems(v.items, kind, what)
        end
    end
    return true
end

--- Is this a property this version applies?
function BookFormat.known(prop)
    if prop == "status" or prop == "rating" or prop == "note" or META[prop] then return true end
    if prop == BookFormat.HISTORY or prop == BookFormat.PROGRESS or BookFormat.positionKind(prop) then return true end
    if BookFormat.collId(prop) then return true end
    local what, kind = prop:match("^(%a+)%.(%a+)$")
    return (what == "toc" or what == "flows") and AnnFormat.KINDS[kind] or false
end

-- Segment lines -------------------------------------------------------------------

local enc = Codec.encodeString

function BookFormat.headerLine(device_id, created)
    return Segment.headerLine(BookFormat.FORMAT, BookFormat.VERSION, BookFormat.MINOR, device_id, created)
end

BookFormat.bookLine = AnnFormat.bookLine

--- A set record (value_json from AnnFormat.encodeValue) or, with value_json
-- nil, a clear.
function BookFormat.recordLine(r)
    local head = string.format('{"t":"%s","md5":%s,"prop":%s,"upd":%d,"dev":%s',
        r.value_json and "p" or "x", enc(r.md5), enc(r.prop), r.updated, enc(r.device))
    if r.value_json then return head .. ',"v":' .. r.value_json .. "}" end
    return head .. "}"
end

function BookFormat.trailerLine(nbooks, nrecords)
    return string.format('{"t":"end","books":%d,"records":%d}', nbooks, nrecords)
end

local function validRecord(rec)
    if not isToken(rec.md5) then return nil, "bad md5" end
    if not isToken(rec.prop) then return nil, "bad prop" end
    if not isInt(rec.upd, 0) then return nil, "bad upd" end
    if rec.dev ~= nil and not isToken(rec.dev) then return nil, "bad dev" end
    if rec.t == "p" then
        if rec.v == nil then return nil, "set without a value" end
        local v = AnnFormat.fromJson(rec.v)
        if BookFormat.collId(rec.prop) and (rec.md5 == BookFormat.COLLECTIONS) ~= (type(v) == "table") then
            return nil, "bad " .. rec.prop
        end
        return BookFormat.validValue(rec.prop, v)
    end
    return true
end

local SPEC = {
    format = BookFormat.FORMAT, versions = { [BookFormat.VERSION] = true }, check_device = true,
    book = Segment.validBook,
    records = {},
    count = "records", handler = "record",
    before_book = "record before its book record", count_error = "record counts don't match trailer",
}
for _, t in ipairs({ "p", "x" }) do
    SPEC.records[t] = function(rec, header)
        local ok, err = validRecord(rec)
        if not ok then return nil, err end
        rec.dev = rec.dev or header.device
        if t == "p" then rec.value_json = Codec.encode(rec.v) end
        return true
    end
end

--- Reads a book data segment. handlers.book(rec), handlers.record(rec)
-- (rec.t "p" or "x"; for "p", rec.value_json is the canonical JSON of rec.v)
-- are called in file order. Returns the header (with counts), or nil and an
-- error; callers must roll back what the callbacks did on error.
function BookFormat.readSegment(path, handlers)
    return Segment.read(path, SPEC, handlers)
end

--- Segment file names: book-<10-digit sequence>.jsonl.zst
BookFormat.segmentName, BookFormat.segmentSeq = Segment.naming("book")

return BookFormat
