--[[--
The network part of a sync. Runs in a subprocess; doesn't touch any database.

With a transport (see sync/webdav.lua and sync/dropbox.lua) rooted at
<configured folder>/Reading:

1. List devices/ (PROPFIND, Depth 1). Create the folders on first use, and
   this device's meta.json; write it again when it changed (params.rewrite_meta),
   on any sync.
2. On a full listing (first sync, "Sync now", rebuild, and once a day, or
   once a week on a device that has sent nothing: see sync/engine.lua): list
   every device folder too. This also deletes this device's leftover
   temporary uploads and finds segments out of sequence.
3. Upload the new segment (if any) as the next sequence number, and check
   it's there with the right size.
4. Download segments not imported yet. On a full listing, every one listed
   that isn't seen or known bad; otherwise, for each device, the segment
   numbers from the first one not imported, skipping imported ones, until
   one isn't there (a 404). A full listing skips segments a listed pack
   holds, by the marker beside it (see NetJob.markerName and
   docs/DESIGN.md, Packs). So an ordinary sync costs one small listing
   plus one request per device, however long the history; and on servers
   whose folder dates can be trusted, nothing for a device folder that
   hasn't changed since this device last went through it (see below).
5. On a full listing with params.pack: pack this device's own small
   segments into one (see sync/pack.lua), and delete the segments of packs made
   long enough ago (params.pack.delete).

A device writes the first number not in use above the highest one it has
used itself (seen here, or, for a device restored from a backup, the
highest packed one its meta.json gives, which is read before any upload; if
that fails, nothing is uploaded in that sync; if it's damaged, the highest
one in its folder counts instead): never a lower free one, as a
number once used may have been imported by others even if its segment has
since gone into a pack (and been deleted). So numbers stay contiguous, and
readers can ask for "the next one" by name; a reader that finds a gap (the
segments of a pack, deleted) carries on after the highest number it has.
A gap above that highest number looks like the end, unless the device's
meta.json says it has packed past it (params.packed): then its folder is
listed, once, and what it holds is downloaded as on a full listing.
Anything else out of sequence (a stray file) is picked up by the next full
listing.

A transport with list_tree (Dropbox) lists devices/ and every device
folder in step 1, on every sync: each folder is then gone through from its
listing (as on a full listing) and nothing is asked for by name. Packing
still waits for a full listing, and so does reading this device's own
meta.json, unless there's something to upload.

Folder dates: the listing of devices/ gives each device folder's last
modified date, which changes whenever a segment is moved in or deleted (on
most servers: rclone, for one, keeps reporting the date it first saw).
params.folders says, per device folder, the date it had when this device
last went through it completely (and for which streams). An ordinary sync
skips a folder whose date hasn't changed since; the caller passes folders
only once this device's own folder has been seen to change date after an
upload (params.own_check: its date before the last upload; a changed date
sets result.dates_confirmed, the same one result.dates_unreliable). Full
listings still list every folder, and check: a folder whose date didn't
change but that holds segments this device hasn't seen also means the
server's dates can't be trusted.
result.folders gives each folder's date (and whether it's old enough to
rely on: a few seconds older than the server's clock) and the streams gone
through completely, for the caller to record once the downloads are
imported.

params.named: { [device id] = name } of the devices already named, and
params.meta_tags: { [device id] = tag } of the meta.json each was read from
(NetJob.metaTag). Up to MAX_NAME_FETCHES others have their meta.json read: a
device not read yet, or on a full listing, one whose meta.json changed
(result.device_names, result.device_meta_tags).

Downloads go to tmp_dir, each to a .part file renamed when complete.
`report(result)` is called after each step that changes the result, so the
caller can save it: if the subprocess is killed for taking too long, what
was done so far (complete downloads, a verified upload) is still used.

There are four streams of segments in each device folder: statistics
(seg-N), annotations (ann-N), book data (book-N) and book identity (id-N).
Each has its own numbering; steps 3 to 5 run for each stream the sync is
for (params.stats unless false, params.ann, params.book and params.id when
given).

params.expect_own: this device has files in the folder already (it has
sent some). If its folder isn't there, the folder is a different one, for
example a new one the old files haven't been copied to yet: writing there
would start numbering from 1 again, and clash with the copies. So the step
stops with result.missing_own, before creating anything.

Result: { ok, error, stage, full_listed, uploaded = { name, size, etag,
          verified }, upload_error, ann_uploaded, ann_upload_error, book_uploaded,
          book_upload_error, id_uploaded, id_upload_error, missing_own,
          devices = { id, … }, downloads = { {stream, device, name, size,
          etag, path}, … }, remote_more, segment_errors,
          packed = { {stream, name, first, last, size, etag, tier, n (records)}, … },
          deleted = { [pack name] = segments deleted }, left = { [pack name]
          = its segments still there },
          folders = { [id] = { modified, reliable, complete = { [stream] = true } } },
          device_names = { [id] = name }, device_meta_tags = { [id] = tag }
          and device_packed = { [id] = { [stream] = highest pack number } }
          (the meta.json files read),
          pack_records = { { name, n }, … } (records in this device's packs,
          where they weren't known),
          forget = { [id] = { name, … } } (segments no longer to be counted
          seen: before downloads and covered_seen are recorded),
          packs_rechecked (recheck_packs was done),
          own_modified, own_reliable, dates_confirmed, dates_unreliable,
          bytes_up, bytes_down, requests }
(stream is "stats", "ann", "book" or "id").
--]]

local AnnFormat = require("concordance/ann/format")
local BookFormat = require("concordance/book/format")
local IdFormat = require("concordance/id/format")
local Codec = require("concordance/core/codec")
local Pack = require("concordance/sync/pack")
local Util = require("concordance/util")

local NetJob = {}

NetJob.DEVICES = "devices"
--- Other devices' meta.json read per sync for their names.
NetJob.MAX_NAME_FETCHES = 4

--- What tells one version of a listed (or fetched) file from another: its
-- etag, else its size and date; nil when the server gives none of them.
function NetJob.metaTag(e)
    if type(e) ~= "table" then return nil end
    if type(e.etag) == "string" and e.etag ~= "" then return "e:" .. e.etag end
    if e.size or e.modified then return "s:" .. tostring(e.size) .. "@" .. tostring(e.modified) end
    return nil
end

--- A folder date is relied on only when it's at least this many seconds
-- older than the server's clock: a segment moved in during the same second
-- wouldn't change it.
NetJob.DATE_MARGIN = 2

function NetJob.validDeviceId(id)
    return type(id) == "string" and #id >= 4 and #id <= 64 and not id:find("[^%w%-_]")
end

local fileSize = Util.fileSize

NetJob.STREAMS = {
    stats = { name = Codec.segmentName, seq = Codec.segmentSeq, result = "uploaded", err = "upload_error" },
    ann = { name = AnnFormat.segmentName, seq = AnnFormat.segmentSeq, result = "ann_uploaded",
            err = "ann_upload_error" },
    book = { name = BookFormat.segmentName, seq = BookFormat.segmentSeq, result = "book_uploaded",
             err = "book_upload_error" },
    id = { name = IdFormat.segmentName, seq = IdFormat.segmentSeq, result = "id_uploaded",
           err = "id_upload_error" },
}

--- The first segment number (from 1) for which used(name) is false.
local function firstFree(used, segmentName)
    local n = 1
    while used(segmentName(n)) do n = n + 1 end
    return n
end

--- The highest segment number among these names (0 if none).
local function highest(def, names)
    local top = 0
    for name in pairs(names) do
        local s = def.seq(name)
        if s and s > top then top = s end
    end
    return top
end

--- The numbers from first to last that have a segment in segs, in order.
-- Never by counting from first to last: a file named by hand, or a marker
-- saying it holds up to number 10^14, would keep that going for ever.
local function numbersIn(segs, first, last)
    local out = {}
    for n in pairs(segs) do
        if n >= first and n <= last then out[#out + 1] = n end
    end
    table.sort(out)
    return out
end

local function listedNames(entries)
    local set = {}
    for _, e in ipairs(entries) do
        if not e.is_dir then set[e.name] = true end
    end
    return set
end

--- A pack's marker: an empty file beside it whose name says which
-- segments it holds, e.g. "seg-000026.jsonl.zst.holds-1-25". Made with the
-- pack, deleted once none of those segments are left. A device listing the
-- folder skips segments a listed pack holds, and a pack holding only
-- segments it has imported (see fromListing); older versions don't know
-- the name and leave it alone.
function NetJob.markerName(pack_name, first, last)
    return string.format("%s.holds-%d-%d", pack_name, first, last)
end

--- A stream's markers in a listing: { { pack number, first, last, name =
-- the marker's, pack = the pack's }, … }. Only ones that make sense (the
-- pack numbered after what it holds); anything else is left out, and what
-- it would have said is downloaded as usual.
function NetJob.markers(entries, def)
    local out = {}
    for _, e in ipairs(entries) do
        local base, first, last
        if not e.is_dir then base, first, last = e.name:match("^(.+)%.holds%-(%d+)%-(%d+)$") end
        local n = base and def.seq(base)
        first, last = tonumber(first), tonumber(last)
        if n and first and last and first >= 1 and first <= last and last < n then
            out[#out + 1] = { n, first, last, name = e.name, pack = base }
        end
    end
    table.sort(out, function(a, b) return a[1] < b[1] end)
    return out
end

--- An HTTP date (RFC 1123, as WebDAV servers give them) in seconds since
-- the epoch, or nil.
function NetJob.parseHttpDate(s)
    if type(s) ~= "string" then return nil end
    local d, mon, y, h, mi, sec = s:match("(%d+) (%a%a%a) (%d%d%d%d) (%d%d):(%d%d):(%d%d)")
    local months = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12 }
    local m = months[mon or ""]
    if not m then return nil end
    y, d = tonumber(y), tonumber(d)
    -- Days from the civil date (no time zones: the dates are GMT).
    local yy = m <= 2 and y - 1 or y
    local era = math.floor(yy / 400)
    local yoe = yy - era * 400
    local doy = math.floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(sec)
end

--- params: device_id, pending = { path, size } | nil, meta_path,
--  seen and bad ({ [device] = { [name] = { size, etag } } }), full_list (bool),
--  tmp_dir, max_download_bytes (optional), stats (false: annotations only),
--  expect_own, and for annotations
--  ann = { pending = { path, size } | nil, bad } (seen is shared: names differ),
--  and for book data and book identity, book and id (the same shape); rewrite_meta (this device's
--  meta.json on the server is out of date: written on this sync);
--  folders ({ [id] = { modified,
--  streams = { [stream] = true } } }, nil when the server's dates can't be
--  trusted) and own_check (see above); and pack = { after = { [stream] =
--  last segment number packed }, delete = { { stream, name, first, last,
--  holders = { name, … } }, … }, deadline (the time after which no more
--  segments are gathered for a pack) by clock (a function giving seconds;
--  os.time without it), caps = { stats, ann, book, id } (records
--  at most), packs = { [stream] = { { name, first, last, tier, n (records,
--  if known) }, … } }, zstd (optional) }; packed = { [device id] = { [stream] =
--  highest pack number } } of other devices, from their meta.json;
--  recheck_packs (once after an update: on a full listing, packs already
--  imported are imported again, see NetJob.maybePacked).
function NetJob.run(params, transport, report)
    report = report or function() end
    local result = { stage = "start", devices = {}, downloads = {}, segment_errors = {},
                     packed = {}, pack_records = {}, deleted = {}, left = {}, folders = {} }
    -- The result is saved after each step that changes it, but while
    -- downloading at most once a second: it holds every download so far,
    -- so saving it after each of hundreds took half a minute on a Kobo. A
    -- download not saved yet when the step is stopped is fetched again.
    local reported_at
    local function update(stage)
        result.stage = stage
        result.bytes_up, result.bytes_down, result.requests = transport.bytes_up, transport.bytes_down, transport.requests
        if stage == "downloading" and reported_at == os.time() then return end
        reported_at = os.time()
        report(result)
    end
    local function failed(msg)
        result.ok = false
        result.error = msg
        update("failed")
        return result
    end
    local function segErr(msg) table.insert(result.segment_errors, msg) end

    local own_id = params.device_id
    local own = NetJob.DEVICES .. "/" .. own_id
    local seen = params.seen or {}
    local streams = {}
    if params.stats ~= false then
        table.insert(streams, { id = "stats", def = NetJob.STREAMS.stats, pending = params.pending, bad = params.bad or {} })
    end
    if params.ann then
        table.insert(streams, { id = "ann", def = NetJob.STREAMS.ann, pending = params.ann.pending, bad = params.ann.bad or {} })
    end
    if params.book then
        table.insert(streams, { id = "book", def = NetJob.STREAMS.book, pending = params.book.pending,
                                bad = params.book.bad or {} })
    end
    if params.id then
        table.insert(streams, { id = "id", def = NetJob.STREAMS.id, pending = params.id.pending,
                                bad = params.id.bad or {} })
    end
    local function known(id, stream)
        local s, b = seen[id] or {}, stream.bad[id] or {}
        return function(name) return s[name] ~= nil or b[name] ~= nil end
    end

    -- 1. Devices
    local function missingOwn()
        result.missing_own = true
        return failed("this device's earlier files aren't in this folder on the server")
    end
    -- A transport that can list devices/ with every device folder in it at
    -- once (Dropbox: one request, where folders have no dates to skip by)
    -- does: every folder is then gone through from its listing, as on a
    -- full listing, without asking for segments by name.
    local tree, dev_entries, err, code
    if transport.list_tree then
        tree, err, code = transport:list_tree(NetJob.DEVICES)
        dev_entries = tree and tree.entries
    else
        dev_entries, err, code = transport:list(NetJob.DEVICES)
    end
    if not dev_entries then
        if code ~= 404 and code ~= 409 then return failed("listing devices: " .. tostring(err)) end
        if params.expect_own then return missingOwn() end
        for _, dir in ipairs({ "", NetJob.DEVICES }) do
            local ok, merr
            if dir == "" and transport.mkdir_root then ok, merr = transport:mkdir_root()
            else ok, merr = transport:mkdir(dir) end
            if not ok then return failed("creating " .. (dir == "" and "sync folder" or dir) .. ": " .. tostring(merr)) end
        end
        dev_entries = {}
    end
    local server_time = NetJob.parseHttpDate(dev_entries.server_date)
    local ids, own_exists = {}, false
    local dates = {} -- id -> { modified, reliable }
    for _, d in ipairs(dev_entries) do
        if d.is_dir and NetJob.validDeviceId(d.name) then
            ids[#ids + 1] = d.name
            if d.name == own_id then own_exists = true end
            local t = NetJob.parseHttpDate(d.modified)
            dates[d.name] = { modified = d.modified,
                              reliable = t and server_time and t <= server_time - NetJob.DATE_MARGIN or false }
        end
    end
    table.sort(ids)
    result.devices = ids

    -- This device's own folder kept its date across the upload last time:
    -- dates on this server don't follow changes.
    local own_date = dates[own_id]
    if params.own_check and own_date then
        if own_date.modified == params.own_check then
            result.dates_unreliable = true
        elseif own_date.modified then
            result.dates_confirmed = true
        end
    end
    result.own_modified = own_date and own_date.modified
    result.own_reliable = own_date and own_date.reliable or false

    -- Unchanged since this device last went through it, for this stream?
    local folders = (not result.dates_unreliable) and params.folders or nil
    local function unchanged(id, stream_id)
        local rec, now = folders and folders[id], dates[id]
        return rec ~= nil and now ~= nil and now.modified ~= nil and rec.modified == now.modified
            and rec.streams ~= nil and rec.streams[stream_id] == true and next(seen[id] or {}) ~= nil
    end

    local listings = {} -- device id -> entries, when listed
    if tree then
        for _, id in ipairs(ids) do listings[id] = tree.children[id] or {} end
    end
    if not own_exists then
        if params.expect_own then return missingOwn() end
        local ok, merr = transport:mkdir(own)
        if not ok then return failed("creating own folder: " .. tostring(merr)) end
        listings[own_id] = {}
        table.insert(result.devices, own_id)
        table.sort(result.devices)
    end

    -- 2. Full listing
    local full_ok = params.full_list
    if params.full_list and not tree then
        for _, id in ipairs(ids) do
            local entries, lerr = transport:list(NetJob.DEVICES .. "/" .. id)
            if entries then
                listings[id] = entries
            else
                full_ok = false
                segErr("listing " .. id .. ": " .. tostring(lerr))
            end
        end
    end
    -- Once after an update: which segments packs hold was misread before
    -- (see skipPacked), so some were counted seen that never were. Every
    -- pack, and what the markers say one holds, is taken as not seen.
    if params.recheck_packs and full_ok then
        local all, folders_left = {}, {}
        for id, names in pairs(seen) do all[id] = names end
        for id, f in pairs(folders or {}) do folders_left[id] = f end
        for _, id in ipairs(ids) do
            local forget = id ~= own_id and seen[id] and NetJob.maybePacked(listings[id], seen[id]) or {}
            if #forget > 0 then
                result.forget = result.forget or {}
                result.forget[id] = forget
                all[id] = {}
                for name, v in pairs(seen[id]) do all[id][name] = v end
                for _, name in ipairs(forget) do all[id][name] = nil end
                -- Not a sign that its date can't be trusted.
                folders_left[id] = nil
            end
        end
        seen = all
        folders = folders and folders_left
        result.packs_rechecked = true
    end
    -- Other devices' names, from their meta.json (a few per sync): to say
    -- where a book was last read. Each is read once, then again when a full
    -- listing shows its meta.json changed (a new name or plugin version).
    if params.named then
        local named, tags = params.named, params.meta_tags or {}
        local asked = 0
        for _, id in ipairs(ids) do
            if id ~= own_id and asked < NetJob.MAX_NAME_FETCHES then
                local listed, listed_tag = listings[id], nil
                if listed then
                    for _, e in ipairs(listed) do
                        if e.name == "meta.json" and not e.is_dir then listed_tag = NetJob.metaTag(e) or "?"; break end
                    end
                end
                local known = named[id] ~= nil or tags[id] ~= nil
                local want
                if listed then
                    -- No meta.json there: nothing to read. A server that gives
                    -- nothing to tell versions apart ("?"): read every full listing.
                    want = listed_tag ~= nil and (not known or listed_tag == "?" or listed_tag ~= tags[id])
                else
                    want = not known
                end
                if want then
                    asked = asked + 1
                    local path = params.tmp_dir .. "/name-meta.json.part"
                    local ok, info, code = transport:get(NetJob.DEVICES .. "/" .. id .. "/meta.json", path)
                    local f = ok and io.open(path, "rb")
                    local meta = f and Codec.decode(f:read("*a"))
                    if f then f:close() end
                    os.remove(path)
                    if ok or code == 404 then
                        -- "-": none there yet (read when a full listing shows one).
                        result.device_meta_tags = result.device_meta_tags or {}
                        result.device_meta_tags[id] = not ok and "-" or listed_tag
                            or (type(info) == "table" and NetJob.metaTag(info)) or "?"
                    end
                    if type(meta) == "table" then
                        local p = {}
                        if type(meta.packed) == "table" then
                            for k, v in pairs(meta.packed) do
                                if type(k) == "string" and type(v) == "number" then p[k] = v end
                            end
                        end
                        result.device_packed = result.device_packed or {}
                        result.device_packed[id] = p
                    end
                    if type(meta) == "table" and type(meta.deviceName) == "string" and meta.deviceName ~= "" then
                        result.device_names = result.device_names or {}
                        result.device_names[id] = Util.cutUtf8(meta.deviceName, 64)
                    end
                end
            end
        end
    end

    -- With a tree, this device's own folder is listed on every sync: its
    -- meta.json is still read only on a full listing (or a new folder).
    local own_listing = listings[own_id]
    if tree and own_exists and not params.full_list then own_listing = nil end
    local packed_floor = {} -- stream -> highest packed number, from meta.json on the server
    -- Is packed_floor what the server says? Without it nothing may be
    -- numbered: this device's record of its own numbers can be behind (it
    -- was restored from a backup), and a number whose segment went into a
    -- pack and was deleted looks free. Written again, it'd never be read by
    -- devices that have the pack.
    local own_meta_known = not own_exists
    if listings[own_id] and not own_meta_known then
        own_meta_known = true
        for _, e in ipairs(listings[own_id]) do
            if e.name == "meta.json" then own_meta_known = false end
        end
    end
    local own_meta_damaged = false
    -- True when it was read, or there's none; else nil and why.
    local function readOwnMeta()
        local path = params.tmp_dir .. "/own-meta.json.part"
        local ok, gerr, gcode = transport:get(own .. "/meta.json", path)
        local f = ok and io.open(path, "rb")
        local meta = f and Codec.decode(f:read("*a"))
        if f then f:close() end
        os.remove(path)
        if type(meta) == "table" and type(meta.packed) == "table" then
            for k, v in pairs(meta.packed) do
                if type(v) == "number" then packed_floor[k] = v end
            end
        end
        if ok and type(meta) ~= "table" then
            -- Damaged: what was packed is worked out from the folder instead.
            -- The newest pack is never deleted, so nothing was ever numbered
            -- above the highest file there. Written again below, so that
            -- readers look past the gap this can leave.
            local entries = listings[own_id]
            if not entries then
                local lerr
                entries, lerr = transport:list(own)
                if not entries then return nil, "meta.json is damaged; listing own folder: " .. tostring(lerr) end
            end
            local names = listedNames(entries)
            for id, def in pairs(NetJob.STREAMS) do
                local top = highest(def, names)
                if top > (packed_floor[id] or 0) then packed_floor[id] = top end
            end
            own_meta_damaged = true
        end
        if ok or gcode == 404 then
            own_meta_known = true
            return true
        end
        return nil, "reading meta.json: " .. tostring(gerr)
    end
    -- Writes this device's meta.json, keeping any higher packed number the
    -- server's copy gave (a device restored from an old backup knows fewer
    -- packs than it made).
    local function writeOwnMeta()
        local path, wrote, werr = params.meta_path, true, nil
        local f = io.open(path, "rb")
        local meta = f and Codec.decode(f:read("*a"))
        if f then f:close() end
        if type(meta) == "table" then
            local raised = false
            for k, v in pairs(packed_floor) do
                meta.packed = meta.packed or {}
                if v > (tonumber(meta.packed[k]) or 0) then meta.packed[k] = v; raised = true end
            end
            if raised then
                path = params.tmp_dir .. "/own-meta.json.new"
                wrote, werr = Util.writeFile(path, Codec.encode(meta))
            end
        end
        -- Not half of it, nor the one with the lower packed numbers.
        local ok, perr = nil, werr
        if wrote then ok, perr = transport:put(own .. "/meta.json", path) end
        if path ~= params.meta_path then os.remove(path) end
        if ok then result.meta_written = true else segErr("writing meta.json: " .. tostring(perr)) end
    end
    if own_listing then
        local has_meta = false
        for _, e in ipairs(own_listing) do
            if e.name == "meta.json" then has_meta = true end
            if e.name:match("^%.upload%-.*%.part$") then transport:delete(own .. "/" .. e.name) end
        end
        local ok, merr = true, nil
        if has_meta then ok, merr = readOwnMeta() end
        if not ok then
            segErr(merr) -- not written either: it could lower the packed numbers
        elseif (not has_meta or own_meta_damaged or params.rewrite_meta) and params.meta_path then
            writeOwnMeta()
        end
    elseif params.rewrite_meta and params.meta_path then
        -- An ordinary sync, and the name, plugin versions or packs changed:
        -- written now rather than at the next full listing (two requests).
        local ok, merr = readOwnMeta()
        if ok then writeOwnMeta() else segErr(merr) end
    end
    update("listed")

    -- The highest number this device has used in a stream: what it has seen
    -- of its own (its uploads and packs), or its meta.json's highest pack.
    local function floorOf(stream)
        return math.max(highest(stream.def, seen[own_id] or {}), packed_floor[stream.id] or 0)
    end

    -- 3. Upload, as the first free number above the highest used.
    local function freeAbove(floor, used, def)
        local n = floor + 1
        while used(def.name(n)) do n = n + 1 end
        return n
    end
    local function upload(stream)
        local def = stream.def
        if not own_meta_known then
            local ok, merr = readOwnMeta()
            if not ok then
                result[def.err] = merr
                return
            end
        end
        local used
        if listings[own_id] then
            local names = listedNames(listings[own_id])
            used = function(name) return names[name] end
        else
            used = known(own_id, stream)
        end
        local floor = floorOf(stream)
        local next_seq = freeAbove(floor, used, def)
        local up, up_err
        for _ = 1, 3 do
            local name = def.name(next_seq)
            local ok, uerr = transport:put_new(own .. "/" .. name, stream.pending.path)
            if ok then
                up = { name = name, size = stream.pending.size, verified = false }
                local st = transport:stat(own .. "/" .. name)
                if st and (st.size == nil or st.size == stream.pending.size) then
                    up.verified = true
                    up.etag = st.etag
                    -- The server gave no size: found, but not compared.
                    if st.size == nil then up.unchecked = true end
                else
                    up_err = "upload not found with the right size"
                end
                break
            elseif ok == false then
                -- Name taken: this device's record of its own segments is
                -- behind (restored from a backup, or an ID shared with another
                -- device). Find the real highest number.
                local entries, lerr = transport:list(own)
                if not entries then
                    up_err = "listing own folder: " .. tostring(lerr)
                    break
                end
                listings[own_id] = entries
                local names = listedNames(entries)
                -- And its highest packed number, which may be new too.
                local mok, merr = readOwnMeta()
                if not mok then up_err = merr; break end
                next_seq = freeAbove(math.max(floorOf(stream), next_seq), function(n) return names[n] end, def)
            else
                up_err = tostring(uerr)
                break
            end
        end
        if not up and not up_err then up_err = "no free segment name" end
        result[def.result] = up
        result[def.err] = up_err
        stream.uploaded_name = up and up.name
        stream.uploaded_seq = up and next_seq
    end
    for _, stream in ipairs(streams) do
        if stream.pending then
            upload(stream)
            update("uploaded")
        end
    end
    if own_meta_damaged and not result.meta_written and params.meta_path then writeOwnMeta() end

    -- 4. Downloads, oldest first per device
    local budget = params.max_download_bytes or math.huge
    local downloaded = 0
    local function download(stream, id, name, size, etag)
        local final = params.tmp_dir .. "/" .. id .. "__" .. name
        local part = final .. ".part"
        local ok, info, gcode = transport:get(NetJob.DEVICES .. "/" .. id .. "/" .. name, part)
        if not ok then
            os.remove(part)
            return nil, info, gcode
        end
        local got = fileSize(part)
        if (size and got ~= size) or not os.rename(part, final) then
            os.remove(part)
            return nil, "size mismatch"
        end
        downloaded = downloaded + got
        table.insert(result.downloads, { stream = stream.id, device = id, name = name, size = got,
                                         etag = etag or (type(info) == "table" and info.etag) or nil, path = final })
        update("downloading")
        return true
    end

    local complete = {} -- id -> { [stream] = true }: gone through, nothing left behind
    local function done(id, stream_id)
        complete[id] = complete[id] or {}
        complete[id][stream_id] = true
    end

    -- The highest number a device's packs took in a stream, as its
    -- meta.json last gave it (read this sync, or before).
    local function packedTop(id, stream_id)
        if id == own_id then return packed_floor[stream_id] or 0 end
        local got = (result.device_packed and result.device_packed[id]) or (params.packed and params.packed[id])
        return type(got) == "table" and tonumber(got[stream_id]) or 0
    end

    local function downloadStream(stream)
        local def = stream.def
        local up_name = stream.uploaded_name
        -- Downloads what a listing of a device's folder holds that isn't
        -- imported or known bad. False when something failed or was put off.
        local function fromListing(id, entries)
            local dev_seen, dev_bad = seen[id] or {}, stream.bad[id] or {}
            local whole = true
            local cands = {}
            for _, e in ipairs(entries) do
                local seq = not e.is_dir and def.seq(e.name)
                if seq and not (id == own_id and e.name == up_name) then
                    local s, b = dev_seen[e.name], dev_bad[e.name]
                    if s then
                        if s.size and e.size and s.size ~= e.size then
                            segErr(id .. "/" .. e.name .. " changed size since it was imported")
                        end
                    elseif not (b and b.size == e.size and (b.etag == nil or b.etag == e.etag)) then
                        cands[#cands + 1] = { name = e.name, seq = seq, size = e.size, etag = e.etag }
                    end
                end
            end
            -- The folder's date says nothing changed since this device
            -- went through it, yet there's something new: the dates
            -- can't be trusted.
            if #cands > 0 and unchanged(id, stream.id) then result.dates_unreliable = true end
            table.sort(cands, function(a, b) return a.seq < b.seq end)
            cands = NetJob.skipPacked(id, def, entries, cands, dev_seen, result)
            for _, c in ipairs(cands) do
                if downloaded >= budget then result.remote_more = true; whole = false; break end
                local ok, derr = download(stream, id, c.name, c.size, c.etag)
                if not ok then
                    whole = false
                    segErr(id .. "/" .. c.name .. ": " .. tostring(derr))
                elseif c.covers then
                    -- Counted seen once the pack is imported (see Engine).
                    result.downloads[#result.downloads].covers = c.covers
                end
            end
            return whole
        end

        for _, id in ipairs(result.devices) do
            if downloaded >= budget then result.remote_more = true; break end
            local dev_seen, dev_bad = seen[id] or {}, stream.bad[id] or {}
            local entries = listings[id]
            local whole = true -- nothing failed or was put off for this folder
            if entries then
                whole = fromListing(id, entries)
            elseif unchanged(id, stream.id) then
                -- Skipped: nothing changed in this folder.
                whole = true
            else
                local is_known = known(id, stream)
                local seq = firstFree(is_known, def.name)
                -- A gap below numbers already seen (a pack's segments,
                -- deleted): carry on once after the highest seen.
                local top = highest(def, dev_seen)
                if id == own_id and stream.uploaded_seq and stream.uploaded_seq > top then top = stream.uploaded_seq end
                while true do
                    if downloaded >= budget then result.remote_more = true; whole = false; break end
                    local name = def.name(seq)
                    if not (is_known(name) or (id == own_id and name == up_name)) then
                        local ok, derr, dcode = download(stream, id, name)
                        if not ok then
                            if dcode ~= 404 then
                                whole = false
                                segErr(id .. "/" .. name .. ": " .. tostring(derr))
                                break
                            end
                            if seq >= top then
                                -- Past everything seen. The end, unless the
                                -- device has packed beyond here: then these
                                -- are a pack's segments, deleted before this
                                -- device got them, and the pack (and what
                                -- came after) is further on. Its folder says
                                -- what's left; a pack already known (bad)
                                -- needs no listing, the walk carries on after it.
                                local ptop = packedTop(id, stream.id)
                                if seq > ptop then break end
                                if not is_known(def.name(ptop)) then
                                    local listed, lerr = transport:list(NetJob.DEVICES .. "/" .. id)
                                    if listed then
                                        whole = fromListing(id, listed)
                                    else
                                        whole = false
                                        segErr("listing " .. id .. " past a gap: " .. tostring(lerr))
                                    end
                                    break
                                end
                                top = ptop
                            end
                            seq = top
                        end
                    end
                    seq = seq + 1
                end
            end
            if whole then done(id, stream.id) end
        end
    end
    for _, stream in ipairs(streams) do downloadStream(stream) end

    for _, id in ipairs(result.devices) do
        local d = dates[id]
        -- This device's own folder changes with its own upload: its date
        -- from before it is no use for the next sync.
        local changed_own = id == own_id and (result.uploaded or result.ann_uploaded or result.book_uploaded
            or result.id_uploaded)
        if d and d.modified and not changed_own then
            result.folders[id] = { modified = d.modified, reliable = d.reliable, complete = complete[id] or {} }
        end
    end

    -- 5. Packing this device's own small segments
    if params.pack and full_ok and listings[own_id] then
        NetJob.pack(params, transport, result, streams, listings[own_id], update, floorOf)
    end

    result.full_listed = full_ok or nil
    result.ok = true
    update("done")
    return result
end

-- Packing ---------------------------------------------------------------------------

--- The segments seen in a folder that are or may be a pack, or that a pack
-- is said to hold: any with a marker or in a marker's range, and any listed
-- above a gap (a pack's segments, deleted; a pack is always numbered after
-- what it holds). A first sync's segments, which can be big, come before
-- any gap. Returns their names.
function NetJob.maybePacked(entries, dev_seen)
    local names, out = listedNames(entries), {}
    for _, def in pairs(NetJob.STREAMS) do
        local gap = firstFree(function(name) return names[name] end, def.name)
        local maybe, seen = {}, {} -- seen: number -> name
        for name in pairs(dev_seen) do
            local seq = def.seq(name)
            if seq then seen[seq] = name end
        end
        for name in pairs(names) do
            local seq = def.seq(name)
            if seq and seq > gap then maybe[name] = true end
        end
        for _, m in ipairs(NetJob.markers(entries, def)) do
            maybe[m.pack] = true
            for _, n in ipairs(numbersIn(seen, m[2], m[3])) do maybe[seen[n]] = true end
        end
        for name in pairs(maybe) do
            if dev_seen[name] then out[#out + 1] = name end
        end
    end
    table.sort(out)
    return out
end

--- What of a folder's candidates (to download, oldest first) the packs
-- its markers name make needless:
--  * a segment a pack holds, when that pack (or a later pack it went
--    into) is a candidate too: it goes on the pack's `covers`, counted seen
--    once the pack is imported; or already imported: counted seen now
--    (result.covered_seen). A pack known bad is neither: its segments are
--    downloaded.
--  * a pack holding only segments already imported: counted seen now.
-- Returns the candidates left.
function NetJob.skipPacked(id, def, entries, cands, dev_seen, result)
    local markers = NetJob.markers(entries, def)
    if #markers == 0 then return cands end
    local function covered(name, size, etag)
        result.covered_seen = result.covered_seen or {}
        table.insert(result.covered_seen, { device = id, name = name, size = size, etag = etag })
    end
    local is_cand = {}
    for _, c in ipairs(cands) do is_cand[c.name] = c end
    -- The pack holding seq that's a candidate or imported: its name, the
    -- latest if there are several. A pack holds what its range says, unless
    -- another pack there outside that range says so too: earlier versions
    -- could make a pack of packs whose range took in numbers held by the
    -- next one's. The first pack with seq in its range holds it (one is
    -- made of segments in no pack yet), then a pack holding that pack, and
    -- so on.
    local function holderOf(seq)
        local at, best = seq, nil
        for _, m in ipairs(markers) do -- by number: a pack comes after what it holds
            if m[2] <= at and at <= m[3] then
                at = m[1]
                if is_cand[m.pack] or dev_seen[m.pack] then best = m.pack end
            end
        end
        return best
    end
    -- Packs holding nothing new, oldest first: one skipped counts as held
    -- for a later pack it went into.
    local skip = {}
    for _, m in ipairs(markers) do
        local c = is_cand[m.pack]
        if c then
            local all = true
            for k = m[2], m[3] do
                local name = def.name(k)
                if not (dev_seen[name] or skip[name]) then all = false break end
            end
            if all then
                skip[c.name] = true
                covered(c.name, c.size, c.etag)
            end
        end
    end
    local kept = {}
    for _, c in ipairs(cands) do
        if not skip[c.name] then
            local holder = holderOf(c.seq)
            if not holder or skip[holder] then
                kept[#kept + 1] = c
            elseif dev_seen[holder] then
                covered(c.name, c.size, c.etag)
            else
                local h = is_cand[holder]
                h.covers = h.covers or {}
                table.insert(h.covers, { name = c.name, size = c.size, etag = c.etag })
            end
        end
    end
    return kept
end

--- Step 5 (on a full listing): for each stream, delete the segments of
-- packs made long enough ago (as long as the pack, or a later pack holding
-- it, is there), then pack the runs of small segments after the last packed
-- one, if there are enough.
function NetJob.pack(params, transport, result, streams, own_listing, update, floorOf)
    local P = params.pack
    result.pack_records = result.pack_records or {}
    local own = NetJob.DEVICES .. "/" .. params.device_id
    local zstd = P.zstd or require("concordance/core/zstd")
    local clock = P.clock or os.time
    local function late() return P.deadline ~= nil and clock() > P.deadline end
    local listed = listedNames(own_listing)
    -- An empty file to upload as a marker.
    local empty = params.tmp_dir .. "/marker.empty"
    local ef = io.open(empty, "wb")
    if ef then ef:close() end
    local function putMarker(pname, first, last)
        local mname = NetJob.markerName(pname, first, last)
        if listed[mname] then return end
        local ok, merr = transport:put(own .. "/" .. mname, empty)
        if ok then
            listed[mname] = true
        else
            result.segment_errors[#result.segment_errors + 1] = "marking " .. pname .. ": " .. tostring(merr)
        end
    end
    for _, stream in ipairs(streams) do
        local def = stream.def
        local segs = {}
        local top = (P.after and P.after[stream.id]) or 0
        for _, e in ipairs(own_listing) do
            local s = not e.is_dir and def.seq(e.name)
            if s then
                segs[s] = e
                if s > top then top = s end
            end
        end
        -- What this sync uploaded (step 3), which the listing (step 2)
        -- doesn't have. Left out, it would sit between the pack's range and
        -- the pack's own number, so every later run would start at it and
        -- stop at the pack after one segment: never packed.
        local up_seq = stream.uploaded_name and stream.uploaded_seq
        if up_seq and not segs[up_seq] then
            segs[up_seq] = { name = stream.uploaded_name, size = stream.pending and stream.pending.size }
            listed[stream.uploaded_name] = true
            if up_seq > top then top = up_seq end
        end

        -- Segments of packs made long enough ago.
        for _, p in ipairs(P.delete or {}) do
            if p.stream == stream.id then
                local held = false
                for _, h in ipairs(p.holders or { p.name }) do
                    if listed[h] then held = true end
                end
                local left = 0
                for _, n in ipairs(numbersIn(segs, p.first, p.last)) do
                    if held and transport:delete(own .. "/" .. segs[n].name) then
                        segs[n] = nil
                        result.deleted[p.name] = (result.deleted[p.name] or 0) + 1
                    else
                        left = left + 1
                    end
                end
                result.left[p.name] = left
            end
        end

        -- Markers: one for each pack whose segments may be there (made
        -- before markers were, or whose marker didn't upload), and none
        -- for a pack none of whose segments are left.
        for _, p in ipairs(P.open or {}) do
            if p.stream == stream.id and listed[p.name] then
                if #numbersIn(segs, p.first, p.last) > 0 then putMarker(p.name, p.first, p.last) end
            end
        end
        for _, m in ipairs(NetJob.markers(own_listing, def)) do
            if #numbersIn(segs, m[2], m[3]) == 0 and transport:delete(own .. "/" .. m.name) then listed[m.name] = nil end
        end

        -- The runs of small segments after the last packed one. A run
        -- carries on past a gap (a number with no segment: lost, or deleted
        -- by hand) at or below the highest number this device has used, as
        -- it never writes there again; a pack's range may hold numbers that
        -- aren't there. A gap above it is a number still to be used: it ends
        -- the run, or the pack's range would take in (and later delete)
        -- segments uploaded after it, and the pack would be numbered past
        -- the gap, where readers probing for the next number don't look.
        -- Big segments (a first sync's) are left as they are and end a
        -- run, as a pack does. A run either ends will never grow, so it's
        -- packed however short (from 2 segments: a pack of one saves
        -- nothing); only the last run waits for Pack.MIN. Unless this step
        -- has made a pack: that takes the next number, so it ends the last
        -- run too, which is then packed in the same step. (Left for the next
        -- day, its pack would end that day's run, and so on: a tiny pack
        -- every day.)
        local used_top = math.max(floorOf(stream), stream.uploaded_seq or 0)
        -- This device's packs in this stream (P.packs, from status.packs):
        -- never small, so never taken into the next pack of the same tier
        -- (see the tiers below).
        local known, is_pack = {}, {}
        for _, kp in ipairs((P.packs and P.packs[stream.id]) or {}) do
            local kseq = def.seq(kp.name)
            if kseq then
                known[#known + 1] = { seq = kseq, name = kp.name, first = kp.first, last = kp.last, tier = kp.tier or 1, n = kp.n }
                is_pack[kseq] = true
            end
        end
        local small = function(n) return segs[n] and not is_pack[n] and (segs[n].size or 0) <= Pack.SMALL end
        local cap = (P.caps and P.caps[stream.id]) or 5000
        -- Downloads and reads segment n of this device's: "read" and what's
        -- in it (nil for a bad one, holding nothing), or "failed".
        local function fetch(builder, n)
            local name = def.name(n)
            local part = params.tmp_dir .. "/pack__" .. name
            local plain = part .. ".jsonl"
            local ok, gerr = transport:get(own .. "/" .. name, part)
            local seg, rerr, kind
            if ok then
                local dok
                dok, rerr, kind = zstd.decompressFile(part, plain)
                if dok then seg, rerr, kind = builder:read(plain) end
                -- This device's trouble (a full disk), not a bad segment:
                -- a pack without it would have it deleted a week on.
                if not seg and kind and kind ~= "format" then ok, gerr = nil, rerr end
            end
            os.remove(part)
            os.remove(plain)
            if not ok then
                result.segment_errors[#result.segment_errors + 1] = "packing " .. name .. ": " .. tostring(gerr)
                return "failed"
            end
            if not seg then
                -- A bad segment: nothing in it can be imported, so the
                -- pack holds nothing of it.
                result.segment_errors[#result.segment_errors + 1] = "packing: skipping bad " .. name .. ": " .. tostring(rerr)
            end
            return "read", seg
        end
        -- Puts segment n into builder: "taken", "full" (it would go over the
        -- cap: not taken) or "failed".
        local function take(builder, n, any)
            local got, seg = fetch(builder, n)
            if got == "failed" then return got end
            if seg then
                if any and builder:count() + builder:size(seg) > cap then return "full" end
                builder:add(seg)
            end
            return "taken"
        end
        -- Writes and uploads a pack holding first..last, numbered after
        -- everything this device has (and `above`). True when it's there.
        local function upload(builder, first, last, tier, above)
            -- The pack is this device's next segment, and never in its
            -- own range (whose numbers are deleted a week on), even when
            -- this device's record of its own numbers is behind.
            local floor = math.max(floorOf(stream), stream.uploaded_seq or 0, (P.after and P.after[stream.id]) or 0, last, above or 0)
            local seq = floor + 1
            while segs[seq] or listed[def.name(seq)] do seq = seq + 1 end
            local pname = def.name(seq)
            local plain = params.tmp_dir .. "/" .. pname .. ".jsonl"
            local packed = params.tmp_dir .. "/" .. pname
            local wok, werr = builder:write(plain, params.device_id, os.time())
            local size, cerr
            if wok then size, cerr = zstd.compressFile(plain, packed) end
            os.remove(plain)
            local up_ok, up_err = nil, werr or cerr
            if size then up_ok, up_err = transport:put_new(own .. "/" .. pname, packed) end
            if up_ok then
                local st = transport:stat(own .. "/" .. pname)
                if st and (st.size == nil or st.size == size) then
                    table.insert(result.packed, { stream = stream.id, name = pname, first = first, last = last,
                                                  size = size, etag = st.etag, tier = tier, n = builder:count() })
                    listed[pname] = true
                    segs[seq] = { name = pname, size = size }
                    is_pack[seq] = true
                    known[#known + 1] = { seq = seq, name = pname, first = first, last = last, tier = tier, n = builder:count() }
                    putMarker(pname, first, last)
                else
                    up_err = "pack not found with the right size"
                    up_ok = false
                end
            elseif up_ok == false then
                up_err = "name taken"
            end
            if not up_ok then
                result.segment_errors[#result.segment_errors + 1] = "packing " .. pname .. ": " .. tostring(up_err)
            end
            os.remove(packed)
            update("packed")
            return up_ok
        end
        local first = ((P.after and P.after[stream.id]) or 0) + 1
        local made_any = false
        while true do
            -- `top` stays what it was before any pack made here.
            local numbers, at = numbersIn(segs, first, top), 1
            while numbers[at] and not small(numbers[at]) do at = at + 1 end
            first = numbers[at]
            if not first then break end
            -- n: the first number after the run.
            local run = {}
            local n = first
            while n <= top and #run < Pack.MAX do
                if small(n) then
                    table.insert(run, n)
                    n, at = n + 1, at + 1
                elseif not segs[n] and n <= used_top then
                    -- A gap: on to the next segment, or the end of the
                    -- numbers used.
                    n = math.min(numbers[at] or top + 1, used_top + 1)
                else
                    break
                end
            end
            -- Won't grow: ended by a big segment or a pack, or by the pack
            -- just made. Never past the numbers this device has used (a
            -- stray file far above): what's below such a file is still to
            -- be filled.
            local ended = (made_any or (n <= top and segs[n] and not small(n))) and run[#run] <= used_top
            local min = ended and math.min(2, Pack.MIN) or Pack.MIN
            if #run >= min then
                local builder = Pack.builder(stream.id)
                local last, full, stop
                local held = 0 -- segments the pack takes in (its range may have gaps)
                for _, seq in ipairs(run) do
                    if late() then stop = true; break end
                    local got = take(builder, seq, last ~= nil)
                    -- Couldn't download it: stop here, pack what came before.
                    if got == "failed" then stop = true; break end
                    if got == "full" then full = true; break end
                    last = seq
                    held = held + 1
                end
                -- A full pack is made however few segments it holds: the next
                -- one starts where it ends, so a run of busy segments is packed
                -- in parts rather than never. One cut short needs Pack.MIN:
                -- the next full listing tries again.
                if not last or not (full or held >= (stop and Pack.MIN or min)) then break end
                if not upload(builder, first, last, 1) then break end
                made_any = true
                if stop then break end
                first = last + 1
            else
                first = n
            end
        end

        -- Tiers: 20 or more packs of a tier, none of them in another pack,
        -- make one of the next tier (or several, if one would go over the
        -- cap), so a record is packed again only a few times in its life
        -- rather than with every pack. Only when no segment sits between
        -- the newest of them and the new pack's number: it would be left
        -- out of every run (runs start after the last range, and end at a
        -- pack).
        -- The new pack holds its span, from the oldest one's first number to
        -- the newest one's own: those packs, and anything else there that
        -- isn't in one of them (segments a full pack left behind). Cut into
        -- several, each holds everything in its own span (see the groups).
        for tier = 1, 8 do
            if late() then break end
            local children = {}
            for _, k in ipairs(known) do
                if k.tier == tier and listed[k.name] then
                    local inside = false
                    for _, q in ipairs(known) do
                        if q ~= k and q.first <= k.seq and k.seq <= q.last then inside = true break end
                    end
                    if not inside then children[#children + 1] = k end
                end
            end
            if #children < Pack.MIN then break end
            table.sort(children, function(a, b) return a.seq < b.seq end)
            local top_child = children[#children].seq
            -- Nothing between the newest of them and the number the new
            -- pack takes (a stray file far above doesn't count).
            local floor = math.max(floorOf(stream), stream.uploaded_seq or 0, (P.after and P.after[stream.id]) or 0, top_child)
            local would = floor + 1
            while segs[would] or listed[def.name(would)] do would = would + 1 end
            local between = (stream.uploaded_seq or 0) > top_child
            if #numbersIn(segs, top_child + 1, would - 1) > 0 then between = true end
            if between then break end
            -- What the span holds, by number: files in no pack's range.
            -- low: where what it holds begins (its own number for a segment
            -- in no pack). Packs of other tiers aren't taken in.
            local tops = {}
            for _, k in ipairs(known) do
                if listed[k.name] then
                    local inside = false
                    for _, q in ipairs(known) do
                        if q ~= k and q.first <= k.seq and k.seq <= q.last then inside = true break end
                    end
                    if not inside then tops[#tops + 1] = k end
                end
            end
            local units = {}
            for _, n in ipairs(numbersIn(segs, children[1].first, top_child)) do
                local unit = { seq = n, low = n, takes = true }
                for _, k in ipairs(tops) do
                    if k.seq == n then
                        unit.low, unit.n, unit.known, unit.takes = k.first, k.n, k, k.tier == tier
                    elseif k.first <= n and n <= k.last then
                        unit = nil
                        break
                    end
                end
                if unit then
                    -- Records known from making the pack; for anything
                    -- else, a file too big to be small counts as full,
                    -- others as nothing.
                    unit.n = unit.n or ((segs[n].size or 0) > Pack.SMALL and cap or 0)
                    units[#units + 1] = unit
                end
            end
            -- In groups that can't be parted. A pack made here is said to
            -- hold every number from its first to its last, so it can't end
            -- where a later file holds numbers before that: packs made in
            -- one go (1-20 as 61, 21-40 as 62) are all in one, or none is.
            table.sort(units, function(x, y)
                if x.low ~= y.low then return x.low < y.low end
                return x.seq < y.seq
            end)
            local groups = {}
            for _, unit in ipairs(units) do
                local g = groups[#groups]
                if not g or unit.low > g.last then
                    g = { last = 0, n = 0, takes = true }
                    groups[#groups + 1] = g
                end
                g[#g + 1] = unit
                g.last = math.max(g.last, unit.seq)
                g.n = g.n + unit.n
                g.takes = g.takes and unit.takes
            end
            -- A group too big for one pack stays as it is.
            local usable, usable_packs = 0, 0
            for _, g in ipairs(groups) do
                if #g > 1 and g.n > cap then g.takes = false end
                if g.takes then
                    usable = usable + #g
                    for _, unit in ipairs(g) do
                        if unit.known then usable_packs = usable_packs + 1 end
                    end
                end
            end
            if usable_packs < Pack.MIN then break end
            -- Only if it at least halves the files: packs near the cap don't
            -- fit together, so each would just be copied into one of the next
            -- tier, and those into the tier after, up to the last. They stay
            -- as they are.
            local would_make, sum = 0, nil
            for _, g in ipairs(groups) do
                if not g.takes then
                    sum = nil
                else
                    if not sum or sum + g.n > cap then
                        would_make, sum = would_make + 1, 0
                    end
                    sum = sum + g.n
                end
            end
            if would_make * 2 > usable then break end
            local from, last, made, stop = children[1].first, nil, false, false
            local builder = Pack.builder(stream.id)
            -- Makes a pack of what's been gathered, if anything.
            local function flush()
                if last then
                    if upload(builder, from, last, tier + 1, top_child) then made = true else stop = true end
                    from, last = last + 1, nil
                    builder = Pack.builder(stream.id)
                end
            end
            for _, g in ipairs(groups) do
                if stop then break end
                local contents, size, failed, too_big = {}, 0, false, not g.takes
                if g.takes then
                    for _, unit in ipairs(g) do
                        local got, seg = fetch(builder, unit.seq)
                        if got == "failed" then failed = true; break end
                        if seg then
                            contents[#contents + 1] = seg
                            size = size + builder:size(seg)
                            -- Known from now on, so a group that turns out
                            -- too big isn't downloaded again every day.
                            if unit.known and not unit.known.n then
                                unit.known.n = builder:size(seg)
                                table.insert(result.pack_records, { name = unit.known.name, n = unit.known.n })
                            end
                        end
                        if #g > 1 and size > cap then too_big = true end
                    end
                end
                if failed then
                    flush()
                    stop = true
                elseif too_big then
                    flush()
                    from = g.last + 1
                else
                    if last and builder:count() + size > cap then flush() end
                    if not stop then
                        for _, seg in ipairs(contents) do builder:add(seg) end
                        last = g.last
                    end
                end
            end
            if not stop then flush() end
            if not made then break end
        end
    end
    os.remove(empty)
end

return NetJob
