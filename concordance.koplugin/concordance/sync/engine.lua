--[[--
The sync cycle, and making sure only one runs at a time.

    flush -> export -> network (subprocess) -> mark exported -> import -> refresh

At most one cycle runs at a time. A request while one runs is remembered,
and exactly one more cycle runs after it (however many requests came), for
everything they asked for.

A request is for statistics, reading data or both (opts.stats, opts.ann:
each on unless false). Reading data is the highlights (deps.ann), book data
(deps.book) and book identity (deps.id) streams, each synced when its deps
are given and its enabled() (if any) says so; identity goes with the
others. A run has run.reading for the reading data side, and run.ann,
run.book and run.id for the streams that ran.

Everything KOReader-specific is passed in (`deps`), so tests can drive it:

    store                 concordance/stats/store instance (joinVersions after the
                          book identity's groups change)
    makeTransport()       -> transport (called in the subprocess)
    spawn(fn)             -> handle | nil, err     run fn in a subprocess
    isDone(handle)        -> bool                  (reaps it when done)
    kill(handle)
    schedule(delay, fn)   run fn later on the UI loop
    now()                 -> seconds
    uptime()              -> seconds by a clock that isn't set, for time
                             limits; the same in the subprocess (now
                             without it)
    canRun(reason, opts)  -> bool, why             e.g. network is up (may
                                                   set opts.stats = false)
    flush()               make the statistics plugin write its pending data
    afterImport(ids)      refresh what's shown for these book ids
    getDeviceId()         -> id
    device_name           a string, or a function giving it (read each sync)
    plugin_versions       optional, { [plugin] = version }, or a function giving it
    work_dir, tmp_dir
    saveStatus(status)    persist the status table
    onDone(status, run)   optional, after every cycle (e.g. tell the user)
    logger, time_limit, poll_interval, max_events, max_download_bytes
    clock()               optional, -> milliseconds, for the timings (a
                          monotonic wall clock on a device; os.clock by default)
    zstd                  optional, concordance/core/zstd by default
    ann                   optional, annotation sync: { store (concordance/ann/store),
                          enabled() -> bool (optional), collect() (record the open book's
                          changes), afterSync(run), max_records }
    book                  optional, book data sync, synced with annotations:
                          { store (concordance/book/store), collect(), afterSync(run),
                          max_records }
    id                    optional, book identity, synced with annotations:
                          { store (concordance/id/store), files() -> { { path, md5,
                          size, mtime }, … } (book files to read, main process),
                          scan(item) -> info | nil, why (reads one, in the
                          subprocess), collect() (optional: record facts from
                          elsewhere before sending), max_records }
    id_scan_seconds       seconds the subprocess may spend reading book files
                          after the network step (id_scan_seconds_interactive
                          when a user asked)

Segments are written and read as plain .jsonl here; they're compressed
just before upload and decompressed just before import.
--]]

local AnnFormat = require("concordance/ann/format")
local BookFormat = require("concordance/book/format")
local IdFormat = require("concordance/id/format")
local Codec = require("concordance/core/codec")
local NetJob = require("concordance/sync/netjob")
local Pack = require("concordance/sync/pack")
local Problems = require("concordance/problems")
local Util = require("concordance/util")

local Engine = {}
Engine.__index = Engine

-- The streams synced with annotations (each when its deps are given), in
-- the order they're handled; statistics are handled on their own. A run
-- keeps each one's state in fields named after it: run.ann (on this run),
-- run.ann_export, run.ann_uploaded, run.ann_segments_imported, and so on.
local STREAMS = {
    {
        id = "ann", format = AnnFormat, max = "max_ann_records", affected = true,
        lap = "annotations", collect_lap = "annotations record",
        collect_problem = { "engine:ann-collect", "Recording highlight changes failed",
                            "Concordance: recording annotation changes failed:" },
        compress = "compressing annotations",
        record_problem = { "engine:record-ann-upload", "Recording a highlights upload failed",
                           "Concordance: recording the annotation upload failed:" },
        upload_failed = "Concordance: annotation upload failed:",
        off = "annotation sync is off",
    },
    {
        id = "book", format = BookFormat, max = "max_book_records", affected = true,
        lap = "book data", collect_lap = "book data record",
        collect_problem = { "engine:book-collect", "Recording book status and details failed",
                            "Concordance: recording book data changes failed:" },
        compress = "compressing book data",
        record_problem = { "engine:record-book-upload", "Recording a book data upload failed",
                           "Concordance: recording the book data upload failed:" },
        upload_failed = "Concordance: book data upload failed:",
        off = "book data sync is off",
    },
    {
        id = "id", format = IdFormat, max = "max_id_records",
        lap = "identity", collect_lap = "identity matches",
        -- Facts other plugins have for us (Athenaeum's matches).
        collect_problem = { "engine:id-matches", "Book identity: collecting matches failed",
                            "Concordance: book identity: collecting matches failed:" },
        compress = "compressing book identity",
        record_problem = { "engine:record-id-upload", "Recording a book identity upload failed",
                           "Concordance: recording the book identity upload failed:" },
        upload_failed = "Concordance: book identity upload failed:",
        off = "book identity sync is off",
    },
}
local STREAM = {}
for _, s in ipairs(STREAMS) do STREAM[s.id] = s end

-- The network step's result fields for each stream's upload, statistics first.
local UPLOADS = { NetJob.STREAMS.stats.result }
for _, s in ipairs(STREAMS) do UPLOADS[#UPLOADS + 1] = NetJob.STREAMS[s.id].result end

-- Times the subprocess may die reading a book file before it's left alone.
local MAX_SCAN_TRIES = 3

local DEFAULTS = {
    time_limit = 180,          -- seconds for the whole network step
    poll_interval = 1,         -- seconds between subprocess checks
    max_events = 20000,        -- events per uploaded segment (~2 MB)
    max_ann_records = 5000,    -- annotation records per uploaded segment
    max_book_records = 5000,   -- book data records per uploaded segment
    max_download_bytes = 32 * 1024 * 1024, -- per cycle
    full_list_interval = 24 * 3600, -- seconds between full listings of every device folder
    full_list_max_interval = 7 * 24 * 3600, -- a full listing at least this often, even with nothing sent
    pack_grace = Pack.GRACE,   -- seconds between a pack appearing and its segments being deleted
    pack = true,               -- pack this device's small segments (see sync/pack.lua)
    max_id_records = 5000,     -- identity records per uploaded segment
    id_scan_seconds = 60,      -- reading book files after the network step
    id_scan_seconds_interactive = 5,
    clock = function() return os.clock() * 1000 end,
}

function Engine.new(deps)
    local self = setmetatable({ deps = deps }, Engine)
    for k, v in pairs(DEFAULTS) do
        if deps[k] == nil then deps[k] = v end
    end
    if deps.uptime == nil then deps.uptime = function() return deps.now() end end
    self.log = deps.logger or { info = print, warn = print, dbg = function() end, err = print }
    self.running = false
    self.rerun = nil
    self.status = deps.status or {}
    return self
end

--- Which streams opts asks for: stats, ann (booleans).

--- Versions of a book joined or parted (new identity facts): brings the
-- groups up to date, and book data and annotations apply anew. For a sync,
-- and for a file read outside one (a fresh download). which = { book, ann }
-- (false to leave that stream out). Returns the MD5s whose group changed,
-- the book data MD5s affected and the annotations made pending (as
-- AnnStore:regroup), or nil when the groups couldn't be updated.
function Engine:refreshIdentity(which)
    local d = self.deps
    which = which or {}
    local ok, changed = pcall(d.id.store.refreshGroups, d.id.store)
    if not ok then
        self:_problem("engine:versions", "Updating book versions failed", "Concordance: updating book versions failed:", changed)
        return nil
    end
    local book_affected, ann_pending = {}, {}
    if not next(changed) then return changed, book_affected, ann_pending end
    if which.book ~= false and d.book and d.book.store.regroup then
        local rok, all = pcall(d.book.store.regroup, d.book.store, changed)
        if rok then book_affected = all
        else self:_problem("engine:book-versions", "Applying book data to new versions of books failed", "Concordance: applying book data to new versions failed:", all) end
    end
    if which.ann ~= false and d.ann and d.ann.store.regroup then
        local aok, pending = pcall(d.ann.store.regroup, d.ann.store, changed)
        if aok then ann_pending = pending
        else self:_problem("engine:ann-versions", "Applying highlights to new versions of books failed", "Concordance: applying annotations to new versions failed:", pending) end
    end
    return changed, book_affected, ann_pending
end
-- Whether a stream's deps are given and it's on.
local function streamOn(dep)
    return dep ~= nil and (dep.enabled == nil or dep.enabled() == true)
end

function Engine:_wants(opts)
    local d = self.deps
    return opts.stats ~= false,
        opts.ann ~= false and (streamOn(d.ann) or streamOn(d.book)) or false
end

--- Asks for a sync. opts.interactive: a user asked (shown in onDone);
-- opts.stats, opts.ann: what to sync (both unless false).
-- Returns "started", "queued" or "skipped".
function Engine:request(reason, opts)
    opts = opts or {}
    if self.running then
        local r = self.rerun or { reasons = {} }
        table.insert(r.reasons, reason)
        r.interactive = r.interactive or opts.interactive
        local stats, ann = self:_wants(opts)
        r.stats, r.ann = r.stats or stats, r.ann or ann
        self.rerun = r
        self.log.dbg("Concordance: sync running, queued one more for", reason)
        return "queued"
    end
    local ok, why = self.deps.canRun(reason, opts)
    local stats, ann = self:_wants(opts)
    if ok and not stats and not ann then ok, why = false, "nothing to sync" end
    if not ok then
        self.log.info("Concordance: not syncing (" .. reason .. "):", why)
        if opts.interactive and self.deps.onDone then
            self.deps.onDone({ last_error = why },
                { interactive = true, skipped = true, stats = stats, reading = ann, ann = ann, error = why })
        end
        return "skipped"
    end
    self.running = true
    local run = { reason = reason, interactive = opts.interactive, started = self.deps.now(),
                  stats = stats, reading = ann,
                  imported_events = 0, inserted = 0, updated = 0, uploaded_events = 0,
                  segments_imported = 0, segments_bad = 0, affected = {},
                  id_scanned = 0, id_new_facts = 0,
                  timing = {} }
    for _, s in ipairs(STREAMS) do
        for _, k in ipairs({ "uploaded_records", "imported_records", "applied", "segments_imported" }) do
            run[s.id .. "_" .. k] = 0
        end
        if s.affected then run[s.id .. "_affected"] = {} end
    end
    self.current = run
    -- Each sync reads the book store's file lists afresh (see BookStore:files).
    local bs = self.deps.book and self.deps.book.store
    if bs and type(bs.forgetListed) == "function" then bs:forgetListed() end
    local function begin()
        -- A subprocess stopped after an unexpected error may still be
        -- ending, and it writes to the same files.
        if self.stopping then return self.deps.schedule(self.deps.poll_interval, begin) end
        self:_step(run, "export")
    end
    self.deps.schedule(0, begin)
    return "started"
end

local readFile = Util.readFile

--- Writes a file whole (see Util.writeFile); raises if it can't.
local function writeFileAtomic(path, data)
    assert(Util.writeFile(path, data))
end

-- LuaFileSystem, or nil.
local function getLfs()
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok then ok, lfs = pcall(require, "lfs") end
    return ok and lfs or nil
end

local function listDir(dir)
    local names, lfs = {}, getLfs()
    if lfs and lfs.attributes(dir, "mode") == "directory" then
        for name in lfs.dir(dir) do
            if name ~= "." and name ~= ".." then names[#names + 1] = name end
        end
    end
    return names
end

local function ensureDir(dir)
    local lfs = getLfs()
    if lfs and lfs.attributes(dir, "mode") ~= "directory" then
        local path = ""
        for part in dir:gmatch("[^/]+") do
            path = (path == "" and dir:sub(1, 1) ~= "/") and part or path .. "/" .. part
            if lfs.attributes(path, "mode") ~= "directory" then lfs.mkdir(path) end
        end
    end
end

--- Logs a failure (as before: "Concordance: <what failed:>", err) and reports
-- it to the user (concordance/problems.lua).
function Engine:_problem(key, text, logtext, err)
    self.log.warn(logtext, err)
    Problems.report(key, text, err)
end

function Engine:_fail(run, msg)
    run.error = msg
    self.log.warn("Concordance: sync failed:", msg)
    self:_finish(run)
end

-- Timings: how long each stage holds the UI loop (the network step runs in
-- a subprocess and doesn't), split into parts. Logged when a sync ends
-- ("Concordance timing: …" in crash.log), to find what keeps the screen from
-- answering. run.timing[stage] = { ms, blocks, max, parts, order }.
local function stageTiming(run, stage)
    local s = run.timing[stage]
    if not s then
        s = { ms = 0, blocks = 0, max = 0, parts = {}, order = {} }
        run.timing[stage] = s
    end
    return s
end

--- Adds the time since t0 to a part of a stage; returns the time now, for the next part.
function Engine:_lap(run, stage, part, t0)
    local now = self.deps.clock()
    local s = stageTiming(run, stage)
    if not s.parts[part] then
        s.parts[part] = 0
        s.order[#s.order + 1] = part
    end
    s.parts[part] = s.parts[part] + (now - t0)
    return now
end

--- One stretch of a stage on the UI loop, ms long.
function Engine:_block(run, stage, ms)
    local s = stageTiming(run, stage)
    s.ms, s.blocks = s.ms + ms, s.blocks + 1
    if ms > s.max then s.max = ms end
end

local TIMED_STAGES = { "export", "collect", "import", "finish" }

function Engine:_logTiming(run)
    for _, stage in ipairs(TIMED_STAGES) do
        local s = run.timing[stage]
        if s then
            local parts = {}
            for _, part in ipairs(s.order) do
                parts[#parts + 1] = string.format("%s %.0f", part, s.parts[part])
            end
            local steps = s.blocks > 1
                and string.format(" in %d steps, longest %.0f ms", s.blocks, s.max) or ""
            self.log.info(string.format("Concordance timing: %s %.0f ms%s%s", stage, s.ms, steps,
                #parts > 0 and (" (" .. table.concat(parts, ", ") .. ")") or ""))
        end
    end
    if run.export_ms then
        self.log.info(string.format("Concordance timing: statistics export %.0f ms (in the background)", run.export_ms))
    end
    if run.net_time then
        self.log.info(string.format("Concordance timing: network %d s (in the background)", run.net_time))
    end
end

function Engine:_step(run, stage)
    local d = self.deps
    local t0 = d.clock()
    -- A stage run from inside another (poll -> collect) counts as its own.
    local outer = run.nested_ms
    run.nested_ms = 0
    local ok, err = pcall(self["_" .. stage], self, run)
    local ms = d.clock() - t0
    local own = ms - run.nested_ms
    run.nested_ms = outer and (outer + ms) or nil
    self:_block(run, stage, own)
    if not ok then
        self:_fail(run, stage .. ": " .. tostring(err))
    end
end

function Engine:_zstd()
    if not self.deps.zstd then self.deps.zstd = require("concordance/core/zstd") end
    return self.deps.zstd
end

function Engine:_export(run)
    local d = self.deps
    local tl = d.clock()
    if run.stats then
        local fok, ferr = pcall(d.flush)
        if not fok then self:_problem("engine:stats-flush", "Saving reading statistics before a sync failed", "Concordance: flushing statistics failed:", ferr) end
        tl = self:_lap(run, "export", "flush", tl)
    end

    ensureDir(d.work_dir)
    ensureDir(d.tmp_dir)
    for _, name in ipairs((listDir(d.tmp_dir))) do os.remove(d.tmp_dir .. "/" .. name) end
    run.device_id = d.getDeviceId()
    run.pending_path = d.work_dir .. "/pending.jsonl"
    run.packed_path = run.pending_path .. ".zst"
    run.result_path = d.work_dir .. "/result.json"
    os.remove(run.pending_path)
    os.remove(run.packed_path)
    os.remove(run.result_path)

    -- Listing every device folder costs more as segments accumulate, so
    -- ordinary syncs ask for each device's next segments by name instead.
    -- Each stream keeps its own time of its last full listing.
    local function due(key)
        local last = self.status[key]
        return not last or d.now() - last >= d.full_list_interval
    end
    -- A device that has sent nothing since its last full listing has nothing
    -- of its own to pack, so an automatic sync then only does one when a
    -- pack's segments are due for deletion, or none has been done for
    -- full_list_max_interval (strays and unreliable folder dates are still
    -- caught, and changed names read). Otherwise the day starts again.
    local function needed(key)
        local st, last = self.status, self.status[key]
        if not last or not st.full_listed_at or d.now() - st.full_listed_at >= d.full_list_max_interval then
            return true
        end
        if st.last_upload and st.last_upload > last then return true end
        for _, p in pairs(st.packs or {}) do
            if not p.done and d.now() - p.t >= d.pack_grace then return true end
        end
        return false
    end
    run.due_keys = {}
    if run.stats and due("last_full_list") then table.insert(run.due_keys, "last_full_list") end
    if run.reading and due("ann_last_full_list") then table.insert(run.due_keys, "ann_last_full_list") end
    run.full_list = run.interactive or nil
    for _, key in ipairs(run.due_keys) do
        if needed(key) then run.full_list = true end
    end
    run.full_list_skipped = not run.full_list and #run.due_keys > 0 or nil
    tl = self:_lap(run, "export", "prepare", tl)
    -- The statistics to send are found in the subprocess, before the
    -- network step (see _statsExport): it reads all of page_stat_data,
    -- which on an e-reader holds the screen for half a second or more.
    -- Only reading: KOReader can write meanwhile (WAL).
    local stats_export = run.stats and {
        device_id = run.device_id, out_path = run.pending_path, packed_path = run.packed_path,
        now = d.now(), max_events = d.max_events,
        force_diff = run.full_list or run.full_list_skipped, -- still once a day
    } or nil

    if not self.status.bad_retried and d.store.retryBadOnce then
        local rok, rerr = pcall(d.store.retryBadOnce, d.store)
        if rok then self.status.bad_retried = true
        else self.log.warn("Concordance: trying bad segments again failed:", rerr) end
    end

    -- Highlights, book data and book identity: collected, written out and
    -- compressed, ready to send.
    local stream_params = {}
    for _, s in ipairs(STREAMS) do
        local dep = d[s.id]
        if run.reading and streamOn(dep) then
            run[s.id] = true
            if dep.collect then
                local cok, cerr = pcall(dep.collect)
                if not cok then
                    local pr = s.collect_problem
                    self:_problem(pr[1], pr[2], pr[3], cerr)
                end
                tl = self:_lap(run, "export", s.collect_lap, tl)
            end
            local pending = d.work_dir .. "/" .. s.id .. "-pending.jsonl"
            local packed = pending .. ".zst"
            run[s.id .. "_pending_path"], run[s.id .. "_packed_path"] = pending, packed
            os.remove(pending)
            os.remove(packed)
            local exp = dep.store:export{ device_id = run.device_id, out_path = pending, now = d.now(),
                                          max_records = dep.max_records or d[s.max] }
            run[s.id .. "_export"] = exp
            if exp then
                local size, perr = self:_zstd().compressFile(pending, packed)
                if not size then return self:_fail(run, s.compress .. ": " .. tostring(perr)) end
                exp.plain_size, exp.size = exp.size, size
            end
            stream_params[s.id] = {
                pending = exp and { path = packed, size = exp.size } or nil,
                bad = d.store:badSegments(s.format.BAD_VERSION),
            }
            tl = self:_lap(run, "export", s.lap, tl)
        end
    end

    local scan_items, scan_seconds
    if run.id then
        -- Book files to read in the subprocess, after the network step.
        local fok, files, complete = pcall(d.id.files)
        if fok and files then
            -- An incomplete list (Athenaeum's catalog not read yet)
            -- doesn't say which files are gone: forgetting them would
            -- have them all read again.
            if complete ~= false then
                local present = {}
                for _, f in ipairs(files) do present[f.path] = true end
                pcall(d.id.store.keepScanned, d.id.store, present)
            end
            local tok, todo = pcall(d.id.store.toScan, d.id.store, files)
            if tok and #todo > 0 then
                scan_items = self:_scanOrder(todo, complete ~= false)
                scan_seconds = run.interactive and d.id_scan_seconds_interactive or d.id_scan_seconds
            elseif not tok then
                self:_problem("engine:id-choose", "Book identity: choosing files to read failed", "Concordance: book identity: choosing files to read failed:", todo)
            end
        elseif not fok then
            self:_problem("engine:id-list", "Book identity: listing book files failed", "Concordance: book identity: listing book files failed:", files)
        end
        run.scan_items = scan_items
        tl = self:_lap(run, "export", "identity files to read", tl)
    end

    local meta_path = d.work_dir .. "/meta.json"
    -- meta.json says the highest number each stream's packs took, so a copy
    -- of this device restored from an old backup doesn't use numbers whose
    -- segments are packed and gone.
    local packed = {}
    for name, p in pairs(self.status.packs or {}) do
        local seq = NetJob.STREAMS[p.stream].seq(name)
        if seq and seq > (packed[p.stream] or 0) then packed[p.stream] = seq end
    end
    -- The device's name and plugin versions too, for other devices and the
    -- web app; any change to them, or to packed, writes meta.json again.
    local name = d.device_name
    if type(name) == "function" then
        local ok, got = pcall(name)
        name = ok and got or nil
    end
    name = type(name) == "string" and name or ""
    local versions = d.plugin_versions
    if type(versions) == "function" then
        local ok, got = pcall(versions)
        versions = ok and got or nil
    end
    versions = type(versions) == "table" and next(versions) and versions or nil
    writeFileAtomic(meta_path, Codec.encode{
        deviceId = run.device_id, deviceName = name, schema = Codec.VERSION,
        createdAt = d.now(), packed = next(packed) and packed or nil, versions = versions,
    })
    run.meta_key = Codec.encode{ name = name, packed = packed, versions = versions or {} }
    tl = self:_lap(run, "export", "metadata", tl)
    -- Packing, on full listings (see sync/netjob.lua and sync/pack.lua).
    local pack_params
    if run.full_list and d.pack then
        pack_params = self:_packParams()
        pack_params.clock = d.uptime
        pack_params.deadline = d.uptime() + math.floor(d.time_limit / 2)
        pack_params.caps = { stats = d.max_events }
        for _, s in ipairs(STREAMS) do
            pack_params.caps[s.id] = d[s.id] and d[s.id].max_records or d[s.max]
        end
    end
    -- Folders are skipped only once this server's folder dates are known
    -- to follow changes (see sync/netjob.lua).
    local dates_known = self.status.folder_dates == "reliable"
    local dates_ok = self.status.folder_dates ~= "unreliable"
    -- This device has sent files to the folder before: they must be there.
    local seen = d.store:seenSegments()
    -- About to upload with no record of its own segments (a new device, or
    -- its state database deleted): list everything first, so it doesn't
    -- reuse a number.
    if not next(seen[run.device_id] or {}) then
        local any_pending = false
        for _, sp in pairs(stream_params) do
            if sp.pending then any_pending = true end
        end
        if any_pending then
            run.full_list = true
        elseif stats_export then
            stats_export.full_list_if_any = true -- known once the subprocess has looked
        end
    end
    local params = {
        stats = run.stats,
        expect_own = next(seen[run.device_id] or {}) ~= nil,
        device_id = run.device_id,
        pending = nil, -- the statistics export's, set in the subprocess
        meta_path = meta_path,
        seen = seen,
        bad = d.store:badSegments(),
        full_list = run.full_list,
        tmp_dir = d.tmp_dir,
        max_download_bytes = d.max_download_bytes,
        ann = stream_params.ann,
        book = stream_params.book,
        id = stream_params.id,
        pack = pack_params,
        rewrite_meta = run.meta_key ~= nil and self.status.meta_key ~= run.meta_key,
        folders = dates_known and self.status.folders or nil,
        own_check = dates_ok and self.status.own_check or nil,
        named = self.status.device_names or {},
        meta_tags = self.status.device_meta_tags or {},
        packed = self.status.device_packed,
        recheck_packs = not self.status.packs_rechecked or nil,
    }
    if stats_export and d.store.statsWal and not d.store:statsWal() then
        -- Not in WAL mode: reading in the subprocess could make KOReader's
        -- writes meanwhile fail, so it's read here, holding the screen.
        local se, eerr = self:_statsExport(stats_export, params)
        tl = self:_lap(run, "export", "statistics", tl)
        if not se then
            Problems.report("engine:export", "Reading the statistics database failed", eerr)
            return self:_fail(run, eerr)
        end
        self:_takeStatsExport(run, se)
        run.export_ms = nil -- on the UI loop, in the export's timing
        stats_export = nil
    end
    local result_path = run.result_path
    local makeTransport = d.makeTransport
    local scan = d.id and d.id.scan
    -- Reading book files stops in time for the network step's time limit.
    local scan_limit = math.floor(d.time_limit * 0.75)
    local handle, serr = d.spawn(function()
        -- In the subprocess. Our database connections are all closed by
        -- now, so nothing of ours is left for the garbage collector to close.
        local started = d.uptime()
        local last, exported
        local function save(r)
            r.stats_export = exported
            last = r
            writeFileAtomic(result_path, Codec.encode(r))
        end
        if stats_export then
            local eerr
            exported, eerr = self:_statsExport(stats_export, params)
            if not exported then
                save({ ok = false, error = eerr, export_failed = true, downloads = {} })
                return
            end
        end
        local tok, transport = pcall(makeTransport)
        if not tok or not transport then
            save({ ok = false, error = "no transport: " .. tostring(transport), downloads = {} })
        else
            local rok, rerr = pcall(NetJob.run, params, transport, save)
            if not rok then
                local r = Codec.decode(readFile(result_path) or "") or { downloads = {} }
                r.ok, r.error = false, "network step crashed: " .. tostring(rerr)
                save(r)
            end
        end
        if scan_items and scan then
            local r = last or Codec.decode(readFile(result_path) or "") or { ok = false, downloads = {} }
            r.scans = {}
            local deadline = math.min(d.uptime() + scan_seconds, started + scan_limit)
            -- Which file is being read is saved before reading it (with
            -- what the ones before gave): if that kills this process (out
            -- of memory), the main one knows.
            for i, item in ipairs(scan_items) do
                if d.uptime() >= deadline then break end
                r.scanning = i
                save(r)
                local ok, info, why = pcall(scan, item)
                if not ok then info, why = nil, tostring(info) end
                table.insert(r.scans, { i = i, info = info or nil, why = why })
            end
            r.scanning = nil
            save(r)
        end
    end)
    self:_lap(run, "export", "network parameters and start", tl)
    if not handle then return self:_fail(run, "starting subprocess: " .. tostring(serr)) end
    run.handle = handle
    run.net_started = d.uptime()
    d.schedule(d.poll_interval, function() self:_step(run, "poll") end)
end

--- In the subprocess: finds the statistics to send (Store:export) and
-- compresses them, and sets the network step's params to send them.
-- Returns what the main process needs to know (sent back in the result
-- file, see _collect), or nil and an error.
function Engine:_statsExport(opts, params)
    local d = self.deps
    local t0, c0 = d.clock(), os.clock()
    local ok, exp, eerr, why = pcall(d.store.export, d.store, {
        device_id = opts.device_id, out_path = opts.out_path, now = opts.now,
        max_events = opts.max_events, force_diff = opts.force_diff,
    })
    if not ok then exp, eerr = nil, exp end
    if eerr then return nil, "export: " .. tostring(eerr) end
    if exp then
        local packed, perr = self:_zstd().compressFile(opts.out_path, opts.packed_path)
        if not packed then return nil, "compressing: " .. tostring(perr) end
        exp.plain_size, exp.size = exp.size, packed
        params.pending = { path = opts.packed_path, size = exp.size }
        -- See _export: a device with no segments of its own lists everything first.
        if opts.full_list_if_any then params.full_list = true end
    end
    return { export = exp, skipped = why, full_list = exp and opts.full_list_if_any or nil,
             ms = d.clock() - t0, cpu = os.clock() - c0 }
end

--- What _statsExport found, into the run.
function Engine:_takeStatsExport(run, se)
    run.export = se.export
    run.export_skipped = se.skipped
    run.export_ms = se.ms
    run.export_cpu = se.cpu
    if se.full_list then run.full_list = true end
end

function Engine:_poll(run)
    local d = self.deps
    if d.isDone(run.handle) then
        return self:_step(run, "collect")
    end
    if not run.killed and d.uptime() - run.net_started > d.time_limit then
        self.log.warn("Concordance: network step took longer than", d.time_limit, "s, stopping it")
        d.kill(run.handle)
        run.killed = true
    end
    d.schedule(d.poll_interval, function() self:_step(run, "poll") end)
end

function Engine:_collect(run)
    local d = self.deps
    local tl = d.clock()
    local result = Codec.decode(readFile(run.result_path) or "")
    if type(result) ~= "table" then
        result = { ok = false, error = run.killed and "timed out before any result" or "no result from network step", downloads = {} }
    end
    run.result = result
    run.net_time = d.uptime() - run.net_started
    local se = type(result.stats_export) == "table" and result.stats_export or nil
    if se then self:_takeStatsExport(run, se) end
    if result.export_failed then
        Problems.report("engine:export", "Reading the statistics database failed", result.error)
    end
    if run.killed then
        run.error = "network step timed out (stage: " .. tostring(result.stage) .. ")"
    elseif not result.ok then
        run.error = result.error or "network step failed"
    end
    run.devices = result.devices and #result.devices or nil
    if type(result.device_names) == "table" and next(result.device_names) then
        local names = self.status.device_names or {}
        for id, name in pairs(result.device_names) do
            if type(id) == "string" and type(name) == "string" then names[id] = name end
        end
        self.status.device_names = names
    end
    if type(result.device_meta_tags) == "table" and next(result.device_meta_tags) then
        local tags = self.status.device_meta_tags or {}
        for id, tag in pairs(result.device_meta_tags) do
            if type(id) == "string" and type(tag) == "string" then tags[id] = tag end
        end
        self.status.device_meta_tags = tags
    end
    -- Other devices' highest pack numbers: an ordinary sync that finds a gap
    -- below one lists that folder rather than stopping there.
    if type(result.device_packed) == "table" and next(result.device_packed) then
        local packed = self.status.device_packed or {}
        for id, p in pairs(result.device_packed) do
            if type(id) == "string" and type(p) == "table" then packed[id] = next(p) and p or nil end
        end
        self.status.device_packed = next(packed) and packed or nil
    end
    -- Once after an update (see NetJob.maybePacked): packs to import again.
    -- Before anything is recorded as seen. If it fails, the next full
    -- listing tries again.
    if result.packs_rechecked then
        local ok, err = true, nil
        if type(result.forget) == "table" and next(result.forget) then
            ok, err = pcall(d.store.forgetSegments, d.store, result.forget)
        end
        if ok then
            self.status.packs_rechecked = true
            -- Until they're imported again: not to bring back statistics
            -- the user has deleted here (see mergeSegment in stats/store.lua).
            local again = {}
            for id, names in pairs(result.forget or {}) do
                again[id] = {}
                for _, name in ipairs(names) do again[id][name] = true end
            end
            self.status.packs_again = next(again) and again or nil
            -- Not gone through any more.
            for id in pairs(result.forget or {}) do
                if self.status.folders then self.status.folders[id] = nil end
            end
        else
            self:_problem("engine:recheck", "Checking for readings missed in packs failed",
                "Concordance: forgetting packs to import again failed:", err)
        end
    end
    -- Segments skipped for a pack imported before, and packs holding
    -- nothing new: seen now.
    if result.covered_seen and #result.covered_seen > 0 then
        self:_markCovered(result.covered_seen)
        run.covered = (run.covered or 0) + #result.covered_seen
    end
    run.missing_own = result.missing_own
    if result.full_listed and not run.killed then run.full_listed = d.now() end
    for _, e in ipairs(result.segment_errors or {}) do self.log.warn("Concordance:", e) end
    for _, key in ipairs(UPLOADS) do
        local u = result[key]
        if u and u.unchecked then
            self.log.warn("Concordance: the server gave no size for", u.name, "- the upload was found but its size not checked")
        end
    end

    local up = result.uploaded
    if up and up.verified then
        -- In pcall, as the other streams below: raising here would end the
        -- sync before they are recorded, and they'd all be sent again.
        local ok, n, merr = pcall(d.store.markExported, d.store, run.pending_path, run.device_id,
            up.name, up.size, up.etag, d.now())
        if ok and n then
            run.uploaded_events = n
            run.uploaded = up.name
            if not run.export.more then ok, merr = pcall(d.store.markClean, d.store, run.export.fp) end
        elseif not ok then
            merr = n
        end
        if not (ok and n) then
            self:_problem("engine:record-upload", "Recording a statistics upload failed", "Concordance: recording the upload failed:", merr)
        end
    elseif run.export and not run.error then
        run.upload_error = result.upload_error or "upload didn't finish"
        self.log.warn("Concordance: upload failed:", run.upload_error)
    end
    os.remove(run.pending_path)
    os.remove(run.packed_path)
    tl = self:_lap(run, "collect", "statistics", tl)

    for _, s in ipairs(STREAMS) do
        if run[s.id] then
            local store = d[s.id].store
            local net = NetJob.STREAMS[s.id]
            local sup = result[net.result]
            if sup and sup.verified then
                local ok, n = pcall(store.markExported, store, run[s.id .. "_pending_path"], run.device_id,
                    sup.name, sup.size, sup.etag, d.now())
                if ok then
                    run[s.id .. "_uploaded_records"] = n
                    run[s.id .. "_uploaded"] = sup.name
                else
                    local pr = s.record_problem
                    self:_problem(pr[1], pr[2], pr[3], n)
                end
            elseif run[s.id .. "_export"] and not run.error then
                local uerr = result[net.err] or "upload didn't finish"
                run[s.id .. "_upload_error"] = uerr
                self.log.warn(s.upload_failed, uerr)
            end
            os.remove(run[s.id .. "_pending_path"])
            os.remove(run[s.id .. "_packed_path"])
            if s.id == "id" then self:_recordScans(run, result) end
            tl = self:_lap(run, "collect", s.lap, tl)
        end
    end

    self:_packs(run, result)
    self:_lap(run, "collect", "packs", tl)

    run.queue = result.downloads or {}
    run.qi = 1
    d.schedule(0, function() self:_step(run, "import") end)
end

--- Book files to read, with those the subprocess died reading last, so
-- they don't keep the others from being read. Forgets the failures of files
-- that changed, or (with the full list) no longer need reading.
function Engine:_scanOrder(todo, complete)
    local tries = self.status.scan_tries
    if not tries then return todo end
    local first, last, listed = {}, {}, {}
    for _, item in ipairs(todo) do
        local t = tries[item.path]
        listed[item.path] = true
        if t and (t.size ~= item.size or t.mtime ~= item.mtime) then
            tries[item.path] = nil
            t = nil
        end
        table.insert(t and last or first, item)
    end
    if complete then
        for path in pairs(tries) do
            if not listed[path] then tries[path] = nil end
        end
    end
    if not next(tries) then self.status.scan_tries = nil end
    for _, item in ipairs(last) do first[#first + 1] = item end
    return first
end

--- The subprocess ended while reading this file: killed for the memory it
-- took, or by the time limit. Tried again by the next syncs, but not for
-- ever: each try slows the device down, and may have it kill KOReader.
function Engine:_scanDied(run, item)
    local d = self.deps
    local tries = self.status.scan_tries or {}
    local t = tries[item.path] or { n = 0 }
    t.n, t.size, t.mtime = t.n + 1, item.size, item.mtime
    self.log.warn(string.format("Concordance: book identity: reading %s didn't finish (%d of %d tries)",
        tostring(item.path), t.n, MAX_SCAN_TRIES))
    tries[item.path] = t
    if t.n >= MAX_SCAN_TRIES then
        -- As a file that can't be read: not read again until it changes.
        local ok, err = pcall(d.id.store.recordScan, d.id.store, item, nil, run.device_id)
        if ok then
            run.id_given_up = (run.id_given_up or 0) + 1
            tries[item.path] = nil
        else
            self:_problem("engine:id-record", "Book identity: recording a book failed", "Concordance: book identity of " .. tostring(item.path) .. " not recorded:", err)
        end
    end
    self.status.scan_tries = next(tries) and tries or nil
end

--- What reading book files found (sent with the next sync).
function Engine:_recordScans(run, result)
    local d = self.deps
    local tries = self.status.scan_tries
    for _, sc in ipairs(type(result.scans) == "table" and result.scans or {}) do
        local item = run.scan_items and run.scan_items[sc.i]
        if item then
            local ok, n = pcall(d.id.store.recordScan, d.id.store, item, sc.info, run.device_id)
            if ok then
                run.id_scanned = run.id_scanned + 1
                run.id_new_facts = run.id_new_facts + n
                if tries then tries[item.path] = nil end
            else
                self:_problem("engine:id-record", "Book identity: recording a book failed", "Concordance: book identity of " .. tostring(item.path) .. " not recorded:", n)
            end
            if sc.why then self.log.dbg("Concordance: book identity of", item.path, "not read:", sc.why) end
        end
    end
    if tries and not next(tries) then self.status.scan_tries = nil end
    local died = run.scan_items and result.scanning and run.scan_items[result.scanning]
    if died then self:_scanDied(run, died) end
    run.id_scan_left = run.scan_items and (#run.scan_items - run.id_scanned - (run.id_given_up or 0)) or 0
end

--- This device's packs (status.packs: name -> { stream, first, last, t, tier,
-- n (records; not in ones made before 0.91.0), done }) as the network step wants them: where the next pack starts, and
-- which packs' segments may go. A pack is "held" while its own file, or a
-- later pack it went into, is on the server.
function Engine:_packParams()
    local d = self.deps
    local packs = self.status.packs or {}
    local after, delete, open, known = {}, {}, {}, {}
    for name, p in pairs(packs) do
        if p.last > (after[p.stream] or 0) then after[p.stream] = p.last end
        -- All of them, with their tiers: packs aren't packed again till
        -- there are enough of a tier (see NetJob.pack).
        known[p.stream] = known[p.stream] or {}
        table.insert(known[p.stream], { name = name, first = p.first, last = p.last, tier = p.tier or 1, n = p.n })
        -- Its segments may still be there: it wants a marker.
        if not p.done then open[#open + 1] = { stream = p.stream, name = name, first = p.first, last = p.last } end
    end
    for name, p in pairs(packs) do
        if not p.done and d.now() - p.t >= d.pack_grace then
            local holders, current = { name }, name
            for _ = 1, 64 do
                local seq = NetJob.STREAMS[p.stream].seq(current)
                local next_holder
                for other, q in pairs(packs) do
                    if q.stream == p.stream and seq and q.first <= seq and seq <= q.last then next_holder = other end
                end
                if not next_holder then break end
                holders[#holders + 1] = next_holder
                current = next_holder
            end
            delete[#delete + 1] = { stream = p.stream, name = name, first = p.first, last = p.last, holders = holders }
        end
    end
    return { after = after, delete = delete, open = open, packs = known }
end

--- What the network step did with packs and folder dates (folder dates are
-- recorded in _finish, once the downloads are imported).
function Engine:_packs(run, result)
    local d = self.deps
    local packs = self.status.packs or {}
    for _, p in ipairs(result.packed or {}) do
        packs[p.name] = { stream = p.stream, first = p.first, last = p.last, t = d.now(), tier = p.tier or 1, n = p.n }
        -- Its records are this device's own: nothing to import.
        local ok, err = pcall(d.store.markSeen, d.store, run.device_id,
            { { name = p.name, size = p.size, etag = p.etag, exact = true } }, d.now())
        if not ok then self:_problem("engine:record-pack", "Recording a downloaded pack failed", "Concordance: recording pack " .. tostring(p.name) .. " failed:", err) end
        self.log.info("Concordance: packed segments", p.first, "to", p.last, "into", p.name)
    end
    for _, r in ipairs(result.pack_records or {}) do
        if packs[r.name] then packs[r.name].n = r.n end
    end
    local deleted = 0
    for name, n in pairs(result.deleted or {}) do deleted = deleted + n end
    for name, left in pairs(result.left or {}) do
        if packs[name] and left == 0 then packs[name].done = true end
    end
    -- Done ones can go after a while, but not the last of each stream:
    -- it says where the next pack starts.
    local last = {}
    for name, p in pairs(packs) do
        if not last[p.stream] or p.last > packs[last[p.stream]].last then last[p.stream] = name end
    end
    -- And only once it's in a pack of a higher tier: till then it's
    -- one of its tier's, to be packed with the others.
    local function inAnother(name, p)
        local seq = NetJob.STREAMS[p.stream].seq(name)
        for other, q in pairs(packs) do
            if other ~= name and q.stream == p.stream and seq and q.first <= seq and seq <= q.last then return true end
        end
        return false
    end
    for name, p in pairs(packs) do
        if p.done and d.now() - p.t > 4 * d.pack_grace and last[p.stream] ~= name and inAnother(name, p) then packs[name] = nil end
    end
    self.status.packs = next(packs) and packs or nil
    run.packed = #(result.packed or {})
    run.deleted_originals = deleted
    if deleted > 0 then self.log.info("Concordance: deleted", deleted, "segments now in packs") end

    local uploaded = false
    for _, key in ipairs(UPLOADS) do
        if result[key] and result[key].verified then uploaded = true end
    end
    -- Something to pack at the next full listing (see _export); a full
    -- listing packs what it uploaded itself.
    if uploaded and not run.full_listed then self.status.last_upload = d.now() end
    -- This device's own folder must change date with its upload.
    if result.ok then
        self.status.own_check = uploaded and result.own_reliable and result.own_modified or nil
    end
    run.folders = result.folders
    run.dates_unreliable = result.dates_unreliable
    if result.dates_confirmed and not result.dates_unreliable and self.status.folder_dates == nil then
        self.status.folder_dates = "reliable"
        self.log.info("Concordance: this server's folder dates follow changes: unchanged folders are skipped")
    end
    if result.meta_written then self.status.meta_key = run.meta_key end
end

-- How long one import step may go on taking statistics segments (they go
-- into one transaction, see Store:importSegments). The first always goes
-- in. A step also takes two reads of the whole statistics table, which on
-- an e-reader can take as long again.
local IMPORT_BUDGET_MS = 150
-- More statistics segments than this to import in a sync: a big import
-- (see _importStats).
Engine.BIG_IMPORT = 20

local function isStats(item) return STREAM[item.stream] == nil end

-- One import step per UI tick, so a big first import doesn't freeze the
-- screen: a segment of highlights, book data or book identity, or as many
-- statistics segments in a row as fit in IMPORT_BUDGET_MS.
function Engine:_import(run)
    local d = self.deps
    local item = run.queue[run.qi]
    if not item then return self:_finish(run) end
    local failed
    if isStats(item) then
        failed = self:_importStats(run)
    else
        failed = self:_importOne(run, item)
    end
    if failed then return end
    d.schedule(0, function() self:_step(run, "import") end)
end

--- Records segments as seen without importing them (a pack holding them
-- was imported, or they're a pack holding only what was).
-- items: { { device, name, size, etag }, … }.
function Engine:_markCovered(items)
    local d = self.deps
    local by_device = {}
    for _, it in ipairs(items) do
        by_device[it.device] = by_device[it.device] or {}
        table.insert(by_device[it.device], { name = it.name, size = it.size, etag = it.etag, exact = true })
    end
    for device, list in pairs(by_device) do
        local ok, err = pcall(d.store.markSeen, d.store, device, list, d.now())
        if not ok then
            self:_problem("engine:record-covered", "Recording segments a pack holds failed",
                "Concordance: recording segments packed in another failed:", err)
        end
    end
end

--- Counts a segment's import in the run; true when the run failed (database trouble).
function Engine:_recordImport(run, item, summary, err, kind)
    local d = self.deps
    -- A pack imported: the segments it holds that weren't downloaded are
    -- seen now too.
    if summary and item.covers then
        local list = {}
        for _, c in ipairs(item.covers) do
            list[#list + 1] = { device = item.device, name = c.name, size = c.size, etag = c.etag }
        end
        self:_markCovered(list)
        run.covered = (run.covered or 0) + #list
    end
    local again = summary and self.status.packs_again
    if again and again[item.device] then
        again[item.device][item.name] = nil
        for _, c in ipairs(item.covers or {}) do again[item.device][c.name] = nil end
        if not next(again[item.device]) then again[item.device] = nil end
        if not next(again) then self.status.packs_again = nil end
    end
    local s = STREAM[item.stream]
    if summary and s then
        local p = s.id .. "_"
        run[p .. "segments_imported"] = run[p .. "segments_imported"] + 1
        run[p .. "imported_records"] = run[p .. "imported_records"] + summary.records
        run[p .. "applied"] = run[p .. "applied"] + summary.applied
        local affected = run[p .. "affected"]
        if affected then
            for k, v in pairs(summary.affected) do affected[k] = v end
        end
    elseif kind == "skip" then
        self.log.dbg("Concordance: skipping", item.name, err)
    elseif summary then
        run.segments_imported = run.segments_imported + 1
        run.imported_events = run.imported_events + summary.events
        run.inserted = run.inserted + summary.inserted
        run.updated = run.updated + summary.updated
        for id in pairs(summary.affected) do run.affected[id] = true end
    elseif kind == "format" then
        run.segments_bad = run.segments_bad + 1
        self.log.warn("Concordance: skipping bad segment", item.device .. "/" .. item.name .. ":", err)
        pcall(d.store.recordBad, d.store, item.device, item.name, item.size, item.etag, err,
            s and s.format.BAD_VERSION or nil)
    else
        -- Trouble on this device, with the database ("db") or in unpacking
        -- the file (a full disk): stop; nothing is marked, the next sync
        -- retries.
        for i = run.qi, #run.queue do
            os.remove(run.queue[i].path)
            os.remove(run.queue[i].path .. ".jsonl") -- one merged in parts
        end
        if kind == "db" then
            Problems.report("engine:import", "Writing into a database failed", err)
        else
            Problems.report("engine:unpack", "Unpacking a downloaded file failed", err)
        end
        self:_fail(run, "import: " .. tostring(err))
        return true
    end
end

--- One highlights, book data or book identity segment.
function Engine:_importOne(run, item)
    local d = self.deps
    run.qi = run.qi + 1
    -- Book identity changes the versions of books: read them again.
    run.stats_cache = nil
    local t0 = os.clock()
    local plain = item.path .. ".jsonl"
    local summary, err, kind
    local s = STREAM[item.stream]
    local tl = d.clock()
    local uok, uerr, ukind = self:_zstd().decompressFile(item.path, plain)
    tl = self:_lap(run, "import", "decompress", tl)
    if not uok then
        err, kind = "can't decompress: " .. tostring(uerr), ukind or "format"
    elseif run[s.id] then
        summary, err, kind = d[s.id].store:importSegment(plain, item.device, item.name, item.size, item.etag, d.now())
    else
        err, kind = s.off, "skip"
    end
    run.import_cpu = (run.import_cpu or 0) + (os.clock() - t0)
    self:_lap(run, "import", s.lap, tl)
    os.remove(item.path)
    os.remove(plain)
    return self:_recordImport(run, item, summary, err, kind)
end

--- Statistics segments, as many in a row as fit in IMPORT_BUDGET_MS, in
-- one transaction. A big one (a first sync's, 20,000 events) is merged in
-- parts, one per step, so it doesn't freeze the screen for seconds: its
-- decompressed file and where it got to (item.cursor) are kept till its
-- last part.
function Engine:_importStats(run)
    local d = self.deps
    local t0 = os.clock()
    local start = d.clock()
    local unzip_ms = 0
    local handed, bad = {}, {}
    -- The budget is for the segments: it starts after the store's first
    -- look at the table (which takes as long however many there are).
    local budget_start
    local function importedBefore(item)
        local again = self.status.packs_again
        return again and again[item.device] and again[item.device][item.name] or nil
    end
    local function nextItem()
        budget_start = budget_start or d.clock()
        while true do
            local item = run.queue[run.qi]
            if not item or not isStats(item) then return nil end
            if #handed > 0 and d.clock() - budget_start >= IMPORT_BUDGET_MS then return nil end
            run.qi = run.qi + 1
            local plain = item.path .. ".jsonl"
            if item.cursor then
                -- Carrying on with one merged in parts.
                handed[#handed + 1] = plain
                return { path = plain, device = item.device, name = item.name, size = item.size,
                         etag = item.etag, queued = item, cursor = item.cursor, keep_deleted = importedBefore(item) }
            end
            item.cursor = {}
            local tl = d.clock()
            local uok, uerr, ukind = self:_zstd().decompressFile(item.path, plain)
            unzip_ms = unzip_ms + (d.clock() - tl)
            os.remove(item.path)
            if uok then
                handed[#handed + 1] = plain
                return { path = plain, device = item.device, name = item.name, size = item.size,
                         etag = item.etag, queued = item, cursor = item.cursor, keep_deleted = importedBefore(item) }
            end
            os.remove(plain)
            -- Recorded after the batch: the state database is ours till then.
            bad[#bad + 1] = { item = item, err = "can't decompress: " .. tostring(uerr), kind = ukind or "format" }
            -- This device's trouble: the others would fail too. Stop here,
            -- with what's in so far.
            if bad[#bad].kind ~= "format" then return nil end
        end
    end
    -- A big import (a first sync's) gives up the "all exported" mark at
    -- once rather than checking it twice a batch (see importSegments).
    if run.drop_clean == nil then
        local n = 0
        for i = run.qi, #run.queue do
            if isStats(run.queue[i]) then n = n + 1 end
        end
        run.drop_clean = n > Engine.BIG_IMPORT
    end
    run.stats_cache = run.stats_cache or {}
    local results, err = d.store:importSegments(nextItem, d.now(), {
        stop = function() return budget_start ~= nil and d.clock() - budget_start >= IMPORT_BUDGET_MS end,
        drop_clean = run.drop_clean,
        cache = run.stats_cache,
    })
    -- Stopped partway: the same segment next step, its file kept.
    local last = results and results[#results]
    local keep = last and last.partial and last.item.path
    if keep then
        run.qi = run.qi - 1
        run.import_parts = (run.import_parts or 0) + 1
        run.drop_clean = true -- more batches to come for it
    end
    for _, plain in ipairs(handed) do
        if plain ~= keep then os.remove(plain) end
    end
    run.import_cpu = (run.import_cpu or 0) + (os.clock() - t0)
    local now = d.clock()
    self:_lap(run, "import", "decompress", now - unzip_ms)
    self:_lap(run, "import", "statistics", start + unzip_ms)
    local trouble
    for _, b in ipairs(bad) do
        if b.kind == "format" then self:_recordImport(run, b.item, nil, b.err, b.kind) else trouble = b end
    end
    if not results then
        return self:_recordImport(run, run.queue[run.qi - 1] or {}, nil, err, "db")
    end
    for _, r in ipairs(results) do
        if not r.partial and self:_recordImport(run, r.item.queued, r.summary, r.err, r.kind) then return true end
    end
    if trouble then return self:_recordImport(run, trouble.item, nil, trouble.err, trouble.kind) end
end

-- The end of a sync, in parts, one per UI tick: applying what came in
-- to the open book, the history and so on can each take a while.
function Engine:_finish(run)
    if run.finished then return end
    run.finished = true
    local d = self.deps
    if run.handle and not d.isDone(run.handle) then
        -- Only after an unexpected error: don't leave the subprocess behind.
        d.kill(run.handle)
        self.stopping = true
        local function reap()
            if d.isDone(run.handle) then
                self.stopping = nil
            else
                d.schedule(d.poll_interval, reap)
            end
        end
        d.schedule(d.poll_interval, reap)
    end
    local parts = {}
    local function add(name, fn) parts[#parts + 1] = { name = name, fn = fn } end
    add("statistics refresh", function()
        if next(run.affected) and d.afterImport then
            local ok, err = pcall(d.afterImport, run.affected)
            if not ok then self:_problem("engine:stats-refresh", "Refreshing the open book's statistics failed", "Concordance: refreshing statistics failed:", err) end
            return true
        end
    end)
    add("identity groups", function()
        if not (run.id and d.id.store.refreshGroups) then return end
        local changed, book_affected, ann_pending = self:refreshIdentity{
            book = run.book and true or false, ann = run.ann and true or false }
        if changed and next(changed) then
            run.id_regrouped = 0
            for _ in pairs(changed) do run.id_regrouped = run.id_regrouped + 1 end
            for md5 in pairs(book_affected) do run.book_affected[md5] = true end
            for id, a in pairs(ann_pending) do run.ann_affected[id] = a end
        end
        return true
    end)
    add("join versions", function()
        local join_rules = d.store.JOIN_RULES or 1
        if not (run.id and d.store.joinVersions and (run.id_regrouped or self.status.versions_joined ~= join_rules)) then return end
        -- Readings of a book's versions into one row: after the groups
        -- changed, and once when the rules for joining change (versions
        -- before them joined by other rules, or not at all).
        local ok, res, err = pcall(d.store.joinVersions, d.store)
        if ok and res then
            self.status.versions_joined = join_rules
            run.stats_joined = res.removed
            if next(res.affected) and d.afterImport then
                local aok, aerr = pcall(d.afterImport, res.affected)
                if not aok then self:_problem("engine:stats-refresh", "Refreshing the open book's statistics failed", "Concordance: refreshing statistics failed:", aerr) end
            end
        else
            self:_problem("engine:stats-join", "Joining the statistics of book versions failed", "Concordance: joining the statistics of book versions failed:", ok and err or res)
        end
        return true
    end)
    add("book totals", function()
        -- Once after an update (see Store:recomputeAllTotals).
        if not run.stats or self.status.totals_checked or not d.store.recomputeAllTotals then return end
        local ok, wrong, err = pcall(d.store.recomputeAllTotals, d.store)
        if not (ok and wrong) then
            self:_problem("engine:stats-totals", "Checking the statistics totals of books failed",
                "Concordance: checking the statistics totals failed:", ok and err or wrong)
            return true
        end
        self.status.totals_checked = true
        if next(wrong) and d.afterImport then
            local aok, aerr = pcall(d.afterImport, wrong)
            if not aok then self:_problem("engine:stats-refresh", "Refreshing the open book's statistics failed", "Concordance: refreshing statistics failed:", aerr) end
        end
        return true
    end)
    add("apply annotations", function()
        if not (run.ann and d.ann.afterSync) then return end
        local ok, err = pcall(d.ann.afterSync, run)
        if not ok then self:_problem("engine:ann-apply", "Applying highlights and bookmarks failed", "Concordance: applying annotations failed:", err) end
        return true
    end)
    -- Book data, and what goes with it (collections, history): parts of
    -- their own when the deps give them, so each is a tick and a timing.
    local book_parts = run.book and (d.book.afterSyncParts
        or (d.book.afterSync and { { name = "apply book data", fn = d.book.afterSync } })) or {}
    for _, bp in ipairs(book_parts) do
        add(bp.name, function()
            local ok, err = pcall(bp.fn, run)
            if not ok then self:_problem("engine:book-apply", "Applying book status and details failed", "Concordance: " .. bp.name .. " failed:", err) end
            return true
        end)
    end
    add(nil, function() self:_finishStatus(run) end)
    run.finish_parts, run.finish_i = parts, 0
    d.schedule(0, function() self:_finishPart(run) end)
end

function Engine:_finishPart(run)
    local d = self.deps
    run.finish_i = run.finish_i + 1
    local part = run.finish_parts[run.finish_i]
    local t0 = d.clock()
    local ok, did = pcall(part.fn)
    if not ok then
        self:_problem("engine:finish", "Finishing a sync failed", "Concordance: finishing (" .. tostring(part.name) .. ") failed:", did)
    end
    -- A part with nothing to do isn't a step of its own in the timings.
    if not part.name or did or not ok then
        if part.name then self:_lap(run, "finish", part.name, t0) end
        self:_block(run, "finish", d.clock() - t0)
    end
    if run.finish_i < #run.finish_parts then
        return d.schedule(0, function() self:_finishPart(run) end)
    end
    self:_finishEnd(run)
end

--- The last part of the finish: the status, saved, and the summary logged.
function Engine:_finishStatus(run)
    local d = self.deps
    local tl = d.clock()
    if run.missing_own then
        -- Not this device's folder after all (see sync/netjob.lua): don't take it
        -- as where segments go, so the right one, once set, isn't new.
        local ok, err = pcall(d.store.forgetLocation, d.store)
        if not ok then self:_problem("engine:forget", "Forgetting the old server folder failed", "Concordance: forgetting the folder failed:", err) end
    end
    local st = self.status
    if run.dates_unreliable then
        if st.folder_dates ~= "unreliable" then
            self.log.warn("Concordance: this server's folder dates don't follow changes: every folder is checked from now on")
        end
        st.folder_dates, st.folders, st.own_check = "unreliable", nil, nil
    elseif run.folders and not run.error and st.folder_dates ~= "unreliable" then
        -- Folders gone through completely, now that their segments are
        -- imported: skipped while their date stays the same.
        local folders = {}
        for _, id in ipairs(run.result and run.result.devices or {}) do
            local now, rec = run.folders[id], (st.folders or {})[id]
            if now and now.reliable then
                local streams = {}
                if rec and rec.modified == now.modified then
                    for k, v in pairs(rec.streams or {}) do streams[k] = v end
                end
                for k in pairs(now.complete or {}) do streams[k] = true end
                if next(streams) then folders[id] = { modified = now.modified, streams = streams } end
            elseif rec and now and rec.modified == now.modified then
                folders[id] = rec
            end
        end
        st.folders = next(folders) and folders or nil
    end
    st.last_attempt = run.started
    st.last_error = run.error or run.upload_error
    for _, s in ipairs(STREAMS) do st.last_error = st.last_error or run[s.id .. "_upload_error"] end
    if run.full_listed then
        if run.stats then st.last_full_list = run.full_listed end
        if run.reading then st.ann_last_full_list = run.full_listed end
        st.full_listed_at = run.full_listed
    elseif run.full_list_skipped and not run.full_list and not run.error then
        -- Not needed (see _export): due again in a day.
        for _, key in ipairs(run.due_keys or {}) do st[key] = d.now() end
    end
    if not run.error then
        st.last_success = d.now()
        st.devices = run.devices
        if run.stats then
            st.stats_last_success = st.last_success
            st.imported_events = run.imported_events
            st.uploaded_events = run.uploaded_events
        end
        if run.reading then st.ann_last_success = st.last_success end
        for _, s in ipairs(STREAMS) do
            if run[s.id] then
                st[s.id .. "_uploaded"] = run[s.id .. "_uploaded_records"]
                st[s.id .. "_imported"] = run[s.id .. "_imported_records"]
            end
        end
    end
    st.bytes_up = run.result and run.result.bytes_up
    st.bytes_down = run.result and run.result.bytes_down
    tl = self:_lap(run, "finish", "status", tl)
    pcall(d.saveStatus, st)
    tl = self:_lap(run, "finish", "save status", tl)
    self.log.info(string.format("Concordance: sync (%s%s) %s: uploaded %d events, imported %d segments (%d events: %d new, %d longer), %d bad",
        run.reason, run.stats and "" or ", annotations only", run.error and ("failed: " .. run.error) or "done",
        run.uploaded_events, run.segments_imported, run.imported_events, run.inserted, run.updated, run.segments_bad))
    if (run.covered or 0) > 0 then
        self.log.info(string.format("Concordance: skipped %d segments packed in others (or packs holding nothing new)", run.covered))
    end
    if run.ann then
        self.log.info(string.format("Concordance: annotations: sent %d changes, imported %d segments (%d changes, %d new here)",
            run.ann_uploaded_records, run.ann_segments_imported, run.ann_imported_records, run.ann_applied))
    end
    if run.book then
        self.log.info(string.format("Concordance: book data: sent %d changes, imported %d segments (%d changes, %d new here)",
            run.book_uploaded_records, run.book_segments_imported, run.book_imported_records, run.book_applied))
    end
    if run.id then
        self.log.info(string.format("Concordance: book identity: sent %d facts, imported %d segments (%d facts, %d new here), read %d book files (%d new facts, %d still to read), %d files joined or parted, %d statistics rows joined",
            run.id_uploaded_records, run.id_segments_imported, run.id_imported_records, run.id_applied,
            run.id_scanned, run.id_new_facts, run.id_scan_left or 0, run.id_regrouped or 0, run.stats_joined or 0))
    end
    self.running = false
    self.current = nil
    if d.onDone then
        pcall(d.onDone, st, run)
        self:_lap(run, "finish", "after sync", tl)
    end
end

--- After the finish: timings logged, and another run if one is due.
function Engine:_finishEnd(run)
    local d = self.deps
    self:_logTiming(run)

    -- Exactly one more run if anything asked meanwhile, or if this run
    -- stopped early (segment cap, download budget, time limit) having made
    -- progress, so a big first sync carries on by itself.
    local again = self.rerun
    self.rerun = nil
    local progressed = run.uploaded or run.segments_imported > 0 or run.id_scanned > 0
    -- Book files left to read are read by the next automatic sync, not
    -- straight away: reading them keeps the device busy.
    local unfinished = (run.export and run.export.more) or (run.result and run.result.remote_more) or run.killed
    for _, s in ipairs(STREAMS) do
        local p = s.id .. "_"
        progressed = progressed or run[p .. "uploaded"] or run[p .. "segments_imported"] > 0
        local exp = run[p .. "export"]
        unfinished = unfinished or (exp and exp.more)
    end
    if again or (progressed and unfinished) then
        local reason = again and table.concat(again.reasons, ",") or "continue"
        local opts = { interactive = again and again.interactive,
                       stats = run.stats or (again and again.stats) or false,
                       ann = run.reading or (again and again.ann) or false }
        if again and not (progressed and unfinished) then
            opts.stats, opts.ann = again.stats or false, again.ann or false
        end
        d.schedule(0, function() self:request(reason, opts) end)
    end
end

return Engine
