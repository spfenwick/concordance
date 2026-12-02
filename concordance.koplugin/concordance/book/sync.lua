--[[--
Book data sync inside KOReader: reading a book's status, rating, review,
custom metadata, handmade table of contents and hidden flows, from the open
book or from a closed book's sidecar, and putting merged changes back. The
data side is concordance/book/store.lua.

- The open book: its changes are recorded when it opens and closes, and
  before each sync; merged changes are applied when it opens and after a
  sync.
- Closed books: before each sync, sidecars that changed since they were
  last read (by size and time) are read again, so changes made in the file
  browser are sent. After a sync, merged changes to status, rating, review
  and custom metadata are written into them, the way KOReader's file
  browser does it. The handmade table of contents and hidden flows wait
  until the book is opened.
- A book whose settings were reset (KOReader's "Reset settings", or a
  missing sidecar) is looked at as if for the first time, so that doesn't
  clear anything on other devices; the merged values are put back instead.
- Reading progress (percent_finished, for display): read from closed
  books, and from the open book once its place has changed since it was
  opened (so opening a book where another device's progress was written
  doesn't send this device's older place). Written into closed books with a
  status, never into the open one. ZenOS's "mark unread" (status, progress
  and place all removed) sends a clear.
--]]

local BookFormat = require("concordance/book/format")
local Problems = require("concordance/problems")

local BookSync = {}
BookSync.__index = BookSync

BookSync.CHUNK = 25          -- books per UI tick when reading or writing sidecars
BookSync.RETRY_DELAY = 2     -- s between tries while the user is busy
BookSync.RETRY_TRIES = 90
--- Goes up when a version reads more from sidecars (0.4.2: the reading
-- progress): signatures recorded before then no longer match, so every
-- closed book is read once more, not only those that change afterwards.
BookSync.READ_VERSION = 2

--- deps: store (BookStore), getDeviceId(), now(), logger, schedule(delay, fn),
-- ui_manager, and optionally readerUI(), docsettings, readhistory,
-- lfs, booklist, event, global_settings (G_reader_settings), incognito()
-- (ZenOS's incognito mode is on: the open book isn't read or written, nor
-- closed books written), sync_position() ("Sync reading position" is on:
-- the merged position is written into closed books)
function BookSync.new(deps)
    local self = setmetatable({ deps = deps }, BookSync)
    self.log = deps.logger
    return self
end

function BookSync:_mod(dep, name)
    if self.deps[dep] then return self.deps[dep] end
    return require(name)
end
function BookSync:_DocSettings() return self:_mod("docsettings", "docsettings") end
function BookSync:_lfs() return self:_mod("lfs", "libs/libkoreader-lfs") end

function BookSync:_readerUI()
    if self.deps.readerUI then return self.deps.readerUI() end
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    return ok and ReaderUI.instance or nil
end

--- Sends an event to every widget. While it's being handled,
-- self.broadcasting is true: a BookMetadataChanged sent from here is
-- Concordance applying changes, not a change made on this device.
function BookSync:_broadcast(name, arg)
    local um = self.deps.ui_manager
    if not (um and um.broadcastEvent) then return end
    local Event = self:_mod("event", "ui/event")
    self.broadcasting = true
    local ok, err = pcall(um.broadcastEvent, um, Event:new(name, arg))
    self.broadcasting = false
    if not ok then error(err, 0) end
end

function BookSync:_bookList()
    if self.deps.booklist then return self.deps.booklist end
    local ok, BookList = pcall(require, "ui/widget/booklist")
    return ok and BookList or nil
end

-- Reading values ---------------------------------------------------------------------

local function copyItems(items, kind)
    local out = {}
    for i, item in ipairs(items) do
        local c = {}
        for k, v in pairs(item) do
            -- In a reflowable book the page depends on the layout: recomputed.
            if type(k) == "string" and not (kind == "rolling" and k == "page") then c[k] = v end
        end
        out[i] = c
    end
    return out
end

--- A handmade list's kind, from its items ("rolling" has XPointers).
local function listKind(items)
    local first = type(items) == "table" and items[1]
    if type(first) ~= "table" then return nil end
    return first.xpointer ~= nil and "rolling" or "paging"
end

local function dateTime(s)
    if type(s) ~= "string" then return nil end
    local y, m, d = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
    if not y then return nil end
    -- KOReader keeps the day only. The start of it: a change another
    -- device timed to the second that day is the later one, as far as
    -- anyone can tell.
    return os.time{ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 0 }
end

local function summaryValues(values, times, summary)
    summary = type(summary) == "table" and summary or {}
    values.status = BookFormat.STATUSES[summary.status] and summary.status or false
    values.rating = type(summary.rating) == "number" and summary.rating >= 1 and summary.rating <= 5
        and summary.rating or false
    values.note = type(summary.note) == "string" and summary.note ~= "" and summary.note or false
    local t = dateTime(summary.modified)
    if t then
        for _, prop in ipairs(BookFormat.SUMMARY_PROPS) do times[prop] = t end
    end
end

--- The custom metadata file of a book and its custom props (or nil).
function BookSync:_customMeta(path)
    local DocSettings = self:_DocSettings()
    local file = DocSettings.findCustomMetadataFile and DocSettings:findCustomMetadataFile(path)
    if not file then return nil end
    local cds = DocSettings.openSettingsFile(file)
    return file, cds, cds:readSetting("custom_props")
end

function BookSync:_metaValues(values, times, path)
    local file, _, custom = self:_customMeta(path)
    custom = type(custom) == "table" and custom or {}
    local t = file and self:_lfs().attributes(file, "modification")
    for _, k in ipairs(BookFormat.META_KEYS) do
        local v = custom[k]
        values["meta." .. k] = (type(v) == "string" or type(v) == "number") and v or false
        if t then times["meta." .. k] = t end
    end
end

--- The position property and value for a sidecar's last_xpointer or
-- last_page (XPointer first: reflowable books keep it), or nil.
local function positionOf(xpointer, page)
    if type(xpointer) == "string" and xpointer ~= "" then
        return BookFormat.positionProp("rolling"), xpointer
    end
    if type(page) == "number" and page >= 1 and page % 1 == 0 then
        return BookFormat.positionProp("paging"), page
    end
end

local function handmadeValue(items, enabled, kind)
    if type(items) ~= "table" or #items == 0 then return false end
    return { enabled = enabled and true or false, items = copyItems(items, kind) }
end

--- The open book: { md5, path, kind, title, authors }, or nil and why.
--- Whether ZenOS's incognito mode is on (deps.incognito).
function BookSync:_incognito()
    if not self.deps.incognito then return false end
    local ok, on = pcall(self.deps.incognito)
    return ok and on == true
end

function BookSync:bookOf(ui)
    -- Read in incognito mode: not recorded, and nothing applied to it.
    if self:_incognito() then return nil, "incognito mode" end
    if not (ui and ui.document and ui.doc_settings) then return nil, "no book open" end
    local md5 = ui.doc_settings:readSetting("partial_md5_checksum")
    if type(md5) ~= "string" or md5 == "" then return nil, "book has no MD5" end
    local props = ui.doc_props or {}
    return { md5 = md5, path = ui.document.file, kind = ui.rolling and "rolling" or ui.paging and "paging" or nil,
             title = props.display_title or props.title, authors = props.authors }
end

--- The open book's current values and their old times.
function BookSync:readOpen(ui, book)
    local values, times = {}, {}
    summaryValues(values, times, ui.doc_settings:readSetting("summary"))
    self:_metaValues(values, times, book.path)
    local hm = ui.handmade
    if hm and book.kind then
        values["toc." .. book.kind] = handmadeValue(hm.toc, hm.toc_enabled, book.kind)
        values["flows." .. book.kind] = handmadeValue(hm.flow_points, hm.flows_enabled, book.kind)
    end
    return values, times
end

--- The file's partial MD5, as KOReader computes it when the book is first
-- opened, or nil.
function BookSync:_fileMd5(path)
    local ok, md5 = pcall(self.deps.partial_md5 or require("util").partialMD5, path)
    return ok and type(md5) == "string" and md5 ~= "" and md5 or nil
end

--- A closed book's sidecar: { md5, title, authors }, values, times, fresh;
-- or nil when it has none, or no MD5 and the file can't be read. A sidecar
-- made without opening the book (the file browser's status buttons make
-- one) has no MD5 yet: the file's is the one KOReader will give it.
function BookSync:readClosed(path, ds)
    local DocSettings = self:_DocSettings()
    ds = ds or DocSettings:open(path)
    local md5 = ds:readSetting("partial_md5_checksum")
    if type(md5) ~= "string" or md5 == "" then md5 = self:_fileMd5(path) end
    if not md5 then return nil end
    local props = ds:readSetting("doc_props") or {}
    local values, times = {}, {}
    local summary = ds:readSetting("summary")
    summaryValues(values, times, summary)
    self:_metaValues(values, times, path)
    local toc = ds:readSetting("handmade_toc")
    local kind = listKind(toc)
    if kind then values["toc." .. kind] = handmadeValue(toc, ds:readSetting("handmade_toc_enabled") == true, kind) end
    local flows = ds:readSetting("handmade_flow_points")
    kind = listKind(flows)
    if kind then
        local enabled = ds:readSetting("handmade_flows_enabled")
        if enabled == nil then
            local gs = self.deps.global_settings or rawget(_G, "G_reader_settings")
            enabled = gs and gs:readSetting("handmade_flows_enabled") == true
        end
        values["flows." .. kind] = handmadeValue(flows, enabled, kind)
    end
    values[BookFormat.PROGRESS] = BookFormat.progressValue(ds:readSetting("percent_finished")) or false
    local sidecar = DocSettings.findSidecarFile and DocSettings:findSidecarFile(path)
    local t = sidecar and self:_lfs().attributes(sidecar, "modification")
    if t then times[BookFormat.PROGRESS] = t end
    -- The position, when there is one (a missing one is never a clear).
    local pos_prop, pos = positionOf(ds:readSetting("last_xpointer"), ds:readSetting("last_page"))
    if pos_prop then
        values[pos_prop] = pos
        if t then times[pos_prop] = t end
    end
    -- No status: a new or reset sidecar.
    local reset_marker = ds:readSetting("docsettings_reset_done") == true
    local fresh = values.status == false or reset_marker
    local book = { md5 = md5, title = props.display_title or props.title, authors = props.authors }
    -- ZenOS's "mark unread" removes the status, the progress and the place
    -- (KOReader's "Reset settings" keeps the place and leaves its marker):
    -- the progress is then cleared everywhere.
    if values.status == false and values[BookFormat.PROGRESS] == false and not reset_marker
            and ds:readSetting("last_xpointer") == nil and ds:readSetting("last_page") == nil then
        book.clear_ok = { [BookFormat.PROGRESS] = true }
    end
    return book, values, times, fresh, ds
end

--- The sidecar's and custom metadata file's size and time (with
-- READ_VERSION), or nil without a sidecar.
function BookSync:signature(path)
    local DocSettings = self:_DocSettings()
    local lfs = self:_lfs()
    local sidecar = DocSettings.findSidecarFile and DocSettings:findSidecarFile(path)
    if not sidecar then return nil end
    local function attrs(f)
        local a = f and lfs.attributes(f)
        return a and (tostring(a.size) .. "@" .. tostring(a.modification)) or "-"
    end
    local meta = DocSettings.findCustomMetadataFile and DocSettings:findCustomMetadataFile(path)
    return "v" .. BookSync.READ_VERSION .. "|" .. attrs(sidecar) .. "|" .. attrs(meta)
end

-- The open book -----------------------------------------------------------------------

--- KOReader read the book's settings (before it sets a missing status to
-- "reading" and clears its reset marker): note whether they were new or reset.
function BookSync:onReadSettings(ui, config)
    local summary = config and config:readSetting("summary")
    local status = type(summary) == "table" and summary.status
    self.loaded = { ui = ui, fresh = not BookFormat.STATUSES[status]
        or config:readSetting("docsettings_reset_done") == true }
end

--- The open book's progress now (as KOReader will save it), rounded, or nil.
function BookSync:_liveProgress(ui)
    local footer = ui.view and ui.view.footer
    local v = footer and footer.percent_finished
    if v == nil and ui.doc_settings then v = ui.doc_settings:readSetting("percent_finished") end
    return BookFormat.progressValue(v)
end

--- The open book's progress, if it's to be recorded: once its place has
-- changed since it was opened (by reading, or by KOReader's progress sync
-- moving it). Until then, the sidecar's progress may be one written from
-- another device while the book shows this device's older place.
-- Returns the value, or nil and the unchanged value (or nil).
function BookSync:_openProgress(ui)
    local base = self.progress_base
    if not (base and base.ui == ui) then return nil end
    local live = self:_liveProgress(ui)
    if live == nil then return nil end
    if base.value == nil and not base.moved then
        base.value = live -- KOReader had no place yet when the book was ready
        return nil, live
    end
    if base.moved or live ~= base.value then
        base.moved = true
        return live
    end
    return nil, live
end

--- The open book's position now (as KOReader will save it): the property
-- and value, or nil.
function BookSync:_livePosition(ui)
    local ok, prop, v = pcall(function()
        if type(ui.paging) == "table" and type(ui.paging.getLastProgress) == "function" then
            return positionOf(nil, ui.paging:getLastProgress())
        elseif type(ui.rolling) == "table" and type(ui.rolling.getLastProgress) == "function" then
            return positionOf(ui.rolling:getLastProgress(), nil)
        end
    end)
    if ok then return prop, v end
end

--- Records the open book's changes. Returns the summary (see
-- BookStore:observe) and the book, or nil and why.
function BookSync:observe(ui)
    local book, why = self:bookOf(ui)
    if not book then return nil, why end
    local values, times = self:readOpen(ui, book)
    local progress, unchanged = self:_openProgress(ui)
    -- The position goes with the progress: recorded when it is, at the same time.
    local pos_prop, pos = self:_livePosition(ui)
    if progress then
        local t = self.deps.now() -- changed while open: now, even on a first look
        values[BookFormat.PROGRESS] = progress
        times[BookFormat.PROGRESS] = t
        if pos_prop then
            values[pos_prop] = pos
            times[pos_prop] = t
        end
    end
    local fresh = self.loaded and self.loaded.ui == ui and self.loaded.fresh
    if fresh and not (values.status == "reading" and self.deps.store:statusCleared(book.md5)) then
        -- KOReader filled in "reading": not the user's. Unless the book was
        -- marked unread: then opening it is reading it.
        values.status = false
    end
    local res = self.deps.store:observe{
        md5 = book.md5, values = values, times = times, fresh = fresh, now = self.deps.now(),
        device = self.deps.getDeviceId(), title = book.title, authors = book.authors, path = book.path,
    }
    if fresh then self.loaded.fresh = false end
    if unchanged then
        -- Not moved: what's in the sidecar now is this device's own place,
        -- not a change; the merged progress goes back in once it's closed.
        -- (The position needs no such note: the book opened at the one in
        -- its sidecar, which is what was last seen.)
        self.deps.store:applied(book.md5, { [BookFormat.PROGRESS] = unchanged })
    end
    if res.skipped > 0 then self.log.warn("Concordance:", res.skipped, "book properties of", book.path, "can't be synced") end
    return res, book
end

function BookSync:_busy(ui)
    local um = self.deps.ui_manager
    if um and um.getTopmostVisibleWidget and um:getTopmostVisibleWidget() ~= (ui.dialog or ui) then return true end
    local hl = ui.highlight
    return hl ~= nil and (hl.selected_text ~= nil or hl.hold_pos ~= nil)
end

local function deepcopy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, x in pairs(v) do out[k] = deepcopy(x) end
    return out
end

--- Puts summary ops (status, rating, note) into a summary table. Returns
-- whether it changed. A cleared status (the book marked unread elsewhere)
-- is removed, unless keep_status: the open book is being read.
local function applySummary(summary, ops, now, keep_status)
    local changed = false
    for _, op in ipairs(ops) do
        if op.prop == "status" then
            if op.value ~= nil then
                summary.status = op.value
                summary.modified = os.date("%Y-%m-%d", op.updated > 0 and op.updated or now)
                changed = true
            elseif not keep_status and summary.status ~= nil then
                summary.status = nil
                summary.modified = os.date("%Y-%m-%d", op.updated > 0 and op.updated or now)
                changed = true
            end
        elseif op.prop == "rating" or op.prop == "note" then
            summary[op.prop] = op.value
            changed = true
        end
    end
    return changed
end

--- Writes custom metadata ops into a book's custom metadata file, as
-- KOReader's book info does. ds: the book's settings (for the original
-- props, when there's no file yet). ui: the open book's, to update it too.
-- Returns whether anything was written.
function BookSync:_writeMeta(path, ds, ops, ui)
    local DocSettings = self:_DocSettings()
    local file, cds, custom = self:_customMeta(path)
    if not cds then
        local props = ds:readSetting("doc_props")
        if type(props) ~= "table" then props = ui and ui.doc_props end
        if type(props) ~= "table" then return false end -- no original props to keep
        local copy = deepcopy(props)
        copy.display_title = nil
        cds = DocSettings.openSettingsFile()
        cds:saveSetting("doc_props", copy)
    end
    custom = type(custom) == "table" and custom or {}
    for _, op in ipairs(ops) do custom[BookFormat.metaKey(op.prop)] = op.value end
    if next(custom) == nil then
        if file then
            os.remove(file)
            if DocSettings.removeSidecarDir then DocSettings.removeSidecarDir((file:gsub("/[^/]*$", ""))) end
        end
    else
        cds:saveSetting("custom_props", custom)
        cds:flushCustomMetadata(path)
    end
    if ui and ui.doc_props then
        local original = cds:readSetting("doc_props") or {}
        for _, op in ipairs(ops) do
            local key = BookFormat.metaKey(op.prop)
            ui.doc_props[key] = op.value or original[key]
            if key == "title" then
                ui.doc_props.display_title = ui.doc_props.title or (path:match("([^/]+)%.[^./]*$") or path)
            end
        end
        if ui.doc_settings.getCustomMetadataFile then
            ui.doc_settings:getCustomMetadataFile(true)
        else
            Problems.report("check:DocSettings.getCustomMetadataFile", "Book details received may not show until the book is reopened: KOReader has changed",
                "DocSettings:getCustomMetadataFile is missing")
        end
    end
    self:_broadcast("InvalidateMetadataCache", path)
    return true
end

--- Puts the handmade TOC or hidden flows ops into the open book.
function BookSync:_applyHandmade(ui, ops)
    local hm = ui.handmade
    if not hm then
        Problems.report("check:ReaderHandMade", "Handmade tables of contents aren't applied: KOReader has changed",
            "ReaderUI.handmade is missing")
        return false
    end
    local toc, flows = false, false
    for _, op in ipairs(ops) do
        local what = op.prop:match("^(%a+)%.")
        local v = op.value
        if what == "toc" then
            hm.toc = v and deepcopy(v.items or {}) or {}
            hm.toc_enabled = v and v.enabled or false
            toc = true
        elseif what == "flows" then
            hm.flow_points = v and deepcopy(v.items or {}) or {}
            if v then hm.flows_enabled = v.enabled end
            flows = true
        end
    end
    if not (toc or flows) then return false end
    -- What KOReader does once the book is ready.
    local ok, err = pcall(function()
        for _i, name in ipairs({ "updateHandmagePages", "setupFlows", "setupToc" }) do
            if type(hm[name]) ~= "function" then
                Problems.report("check:ReaderHandMade." .. name, "A handmade table of contents received may not show until the book is reopened: KOReader has changed",
                    "ReaderHandMade:" .. name .. " is missing")
            end
        end
        if hm.updateHandmagePages then hm:updateHandmagePages() end
        if hm.setupFlows then hm:setupFlows(true) end
        if hm.setupToc then hm:setupToc(true) end
        if ui.handleEvent then
            local Event = self:_mod("event", "ui/event")
            ui:handleEvent(Event:new("UpdateToc"))
            if flows then ui:handleEvent(Event:new("InitScrollPageStates")) end
        end
        if flows and ui.annotation then
            if ui.annotation.setNeedsUpdateFlag then
                ui.annotation:setNeedsUpdateFlag()
            else
                Problems.report("check:ReaderAnnotation.setNeedsUpdateFlag", "Hidden flows received may show wrong page numbers in highlights until the book is reopened: KOReader has changed",
                    "ReaderAnnotation:setNeedsUpdateFlag is missing")
            end
        end
        if ui.view and ui.view.footer then
            if ui.view.footer.maybeUpdateFooter then
                ui.view.footer:maybeUpdateFooter()
            else
                Problems.report("check:ReaderFooter.maybeUpdateFooter", "The status bar may not update after a handmade table of contents is received: KOReader has changed",
                    "ReaderFooter:maybeUpdateFooter is missing")
            end
        end
    end)
    if not ok then
        self.log.warn("Concordance: updating the handmade table of contents failed:", err)
        Problems.report("book:handmade", "Updating the open book's handmade table of contents failed", err)
    end
    return true
end

--- Brings the open book in line with the merged state. Call observe()
-- first. Unless `force`, does nothing while the user is busy. Returns the
-- number of changes made, or nil and why.
function BookSync:apply(ui, force)
    local book, why = self:bookOf(ui)
    if not book then return nil, why end
    if not force and self:_busy(ui) then return nil, "busy" end
    local store = self.deps.store
    local values = self:readOpen(ui, book)
    local ops = store:plan(book.md5, values)
    if #ops == 0 then return 0 end
    local summary_ops, meta_ops, hm_ops = {}, {}, {}
    for _, op in ipairs(ops) do
        if BookFormat.metaKey(op.prop) then table.insert(meta_ops, op)
        elseif op.prop:match("^toc%.") or op.prop:match("^flows%.") then table.insert(hm_ops, op)
        else table.insert(summary_ops, op) end
    end
    if #summary_ops > 0 then
        local summary = ui.doc_settings:readSetting("summary")
        if type(summary) ~= "table" then
            summary = {}
            ui.doc_settings:saveSetting("summary", summary)
        end
        applySummary(summary, summary_ops, self.deps.now(), true)
        local BookList = self:_bookList()
        if BookList and BookList.setBookInfoCacheProperty then
            BookList.setBookInfoCacheProperty(book.path, "status", summary.status)
            BookList.setBookInfoCacheProperty(book.path, "rating", summary.rating)
        end
    end
    if #meta_ops > 0 then self:_writeMeta(book.path, ui.doc_settings, meta_ops, ui) end
    if #hm_ops > 0 and self:_applyHandmade(ui, hm_ops) then
        local um = self.deps.ui_manager
        if um and um.setDirty then um:setDirty(ui.dialog or ui, "ui") end
    end
    if #meta_ops > 0 or #summary_ops > 0 then self:_broadcast("BookMetadataChanged") end
    store:applied(book.md5, (self:readOpen(ui, book)))
    self.log.info("Concordance: applied", #ops, "book data changes to", book.path)
    return #ops
end

-- Closed books --------------------------------------------------------------------------

--- Reads a closed book's sidecar and records its changes. Returns the
-- book, values, settings, or nil.
function BookSync:_observeClosed(path, sig)
    local book, values, times, fresh, ds = self:readClosed(path)
    if not book then return nil end
    self.deps.store:observe{
        md5 = book.md5, values = values, times = times, fresh = fresh, now = self.deps.now(),
        device = self.deps.getDeviceId(), title = book.title, authors = book.authors, path = path, sig = sig,
        clear_ok = book.clear_ok,
    }
    return book, values, ds
end

--- Writes the merged status, rating, review and custom metadata into a
-- closed book. Returns the number of changes written.
function BookSync:writeClosed(path)
    local store = self.deps.store
    local book, values, ds = self:_observeClosed(path, self:signature(path))
    if not book then return 0 end
    local closed = {}
    local sync_position = self:_syncPosition()
    for prop, v in pairs(values) do
        if BookFormat.CLOSED_PROPS[prop] or (sync_position and BookFormat.positionKind(prop)) then
            closed[prop] = v
        end
    end
    local ops = store:plan(book.md5, closed)
    local summary_ops, meta_ops, progress_op, position_op = {}, {}, nil, nil
    for _, op in ipairs(ops) do
        if op.prop == BookFormat.PROGRESS then progress_op = op
        elseif BookFormat.positionKind(op.prop) then position_op = op
        else table.insert(BookFormat.metaKey(op.prop) and meta_ops or summary_ops, op) end
    end
    local n = 0
    local summary = ds:readSetting("summary")
    summary = type(summary) == "table" and summary or {}
    local dirty = false
    if #summary_ops > 0 and applySummary(summary, summary_ops, self.deps.now()) then
        ds:saveSetting("summary", summary)
        dirty = true
        n = n + #summary_ops
    end
    if progress_op then
        if progress_op.value == nil then
            ds:delSetting("percent_finished")
            dirty = true
            n = n + 1
        elseif BookFormat.STATUSES[summary.status] then
            -- Not into a book without a status: ZenOS would show it as being read.
            ds:saveSetting("percent_finished", progress_op.value)
            dirty = true
            n = n + 1
        end
    end
    -- The position: never cleared (the book keeps its own place), and only
    -- when it's as new as the progress (see _positionCurrent).
    if position_op and position_op.value ~= nil and BookFormat.STATUSES[summary.status]
            and self:_positionCurrent(book.md5, position_op.prop) then
        local kind = BookFormat.positionKind(position_op.prop)
        ds:saveSetting(kind == "rolling" and "last_xpointer" or "last_page", position_op.value)
        dirty = true
        n = n + 1
    end
    if dirty then ds:flush() end
    if #meta_ops > 0 and self:_writeMeta(path, ds, meta_ops) then n = n + #meta_ops end
    if n > 0 then
        local BookList = self:_bookList()
        if BookList and BookList.resetBookInfoCache then BookList.resetBookInfoCache(path) end
        self.log.info("Concordance: wrote", n, "book data changes into", path)
    end
    -- What's there now (a value that couldn't be written stays to do).
    local book2, values2 = self:readClosed(path)
    if book2 then store:applied(book2.md5, values2, path, self:signature(path)) end
    return n
end

--- Whether "Sync reading position" is on (deps.sync_position).
function BookSync:_syncPosition()
    if not self.deps.sync_position then return false end
    local ok, on = pcall(self.deps.sync_position)
    return ok and on == true
end

--- Whether the merged position is the place the merged progress is from:
-- recorded together (same device), or later. A device before 0.4.5 sends
-- progress without a position, so the position from an earlier reading
-- would be behind it; the book then keeps its own place.
function BookSync:_positionCurrent(md5, pos_prop)
    local recs = self.deps.store:records(md5, { pos_prop, BookFormat.PROGRESS })
    local p, g = recs[pos_prop], recs[BookFormat.PROGRESS]
    if not p or p.deleted then return false end
    return g == nil or p.device == g.device or p.updated >= g.updated
end

--- Runs fn(path, known) for each book file, a chunk per UI tick, then done().
function BookSync:_eachFile(paths, fn, done)
    local i = 0
    local function step()
        for _ = 1, BookSync.CHUNK do
            i = i + 1
            local p = paths[i]
            if not p then
                if done then done() end
                return
            end
            local ok, err = pcall(fn, p)
            if not ok then
                self.log.warn("Concordance: book data of", p, "failed:", err)
                Problems.report("book:write", "Writing book status and details into a book that isn't open failed", err)
            end
        end
        self.deps.schedule(0, step)
    end
    self.deps.schedule(0, step)
end

--- Reads again the sidecars of books in the reading history, books seen
-- before and the library's files (deps.library_files(), from Athenaeum)
-- that changed since they were last read, and records their changes.
-- The library's files are there for books never opened here: a status or
-- rating set from the file browser makes a sidecar, but doesn't put the
-- book in the history. done(stats) when finished. Returns false if already
-- running.
function BookSync:refresh(done)
    if self.refreshing then return false end
    self.refreshing = true
    local store = self.deps.store
    local lfs = self:_lfs()
    local known = store:files()
    local hist = (self.deps.readhistory or require("readhistory")).hist or {}
    local paths, listed = {}, {}
    for _, h in ipairs(hist) do
        if type(h.file) == "string" and not listed[h.file] then
            listed[h.file] = true
            paths[#paths + 1] = h.file
        end
    end
    for p in pairs(known) do
        if not listed[p] then
            listed[p] = true
            paths[#paths + 1] = p
        end
    end
    if self.deps.library_files then
        local ok, files = pcall(self.deps.library_files)
        if not ok then self.log.warn("Concordance: asking for the library's files failed:", files) end
        for _, p in ipairs(ok and type(files) == "table" and files or {}) do
            if type(p) == "string" and not listed[p] then
                listed[p] = true
                paths[#paths + 1] = p
            end
        end
    end
    local ui = self:_readerUI()
    local open_file = ui and ui.document and ui.document.file
    local stats = { read = 0, gone = 0 }
    self:_eachFile(paths, function(path)
        if path == open_file then return end
        if lfs.attributes(path, "mode") ~= "file" then
            if known[path] then
                store:forgetFile(path)
                stats.gone = stats.gone + 1
            end
            return
        end
        local sig = self:signature(path)
        if not sig or (known[path] and known[path].sig == sig) then return end
        if self:_observeClosed(path, sig) then stats.read = stats.read + 1 end
    end, function()
        self.refreshing = false
        self.log.dbg("Concordance: book data: read", stats.read, "changed sidecars,", stats.gone, "books gone")
        if done then done(stats) end
    end)
    return true
end

--- Writes merged changes into every closed book that needs them. done(n).
function BookSync:writeAll(done)
    -- ZenOS's incognito mode drops sidecar writes: wait until it's off
    -- (the changes stay to do; the next sync writes them).
    if self:_incognito() then return false end
    if self.writing then return false end
    self.writing = true
    local ui = self:_readerUI()
    local open_file = ui and ui.document and ui.document.file
    local lfs = self:_lfs()
    local DocSettings = self:_DocSettings()
    local list = self.deps.store:toWrite()
    local paths = {}
    for _, w in ipairs(list) do
        if w.path ~= open_file then paths[#paths + 1] = w.path end
    end
    local total = 0
    self:_eachFile(paths, function(path)
        if lfs.attributes(path, "mode") ~= "file" then
            self.deps.store:forgetFile(path)
        elseif DocSettings:hasSidecarFile(path) then
            total = total + self:writeClosed(path)
        end
    end, function()
        self.writing = false
        if total > 0 then self:_broadcast("BookMetadataChanged") end
        if done then done(total) end
    end)
    return true
end

-- Hooks -------------------------------------------------------------------------------

--- A book was opened (after KOReader has finished loading it).
function BookSync:onReaderReady(ui)
    -- The place it opened at: progress is recorded once that changes.
    self.progress_base = { ui = ui, value = self:_liveProgress(ui) }
    local ok, err = pcall(function()
        local res, why = self:observe(ui)
        if not res then
            self.log.dbg("Concordance: book data not synced for this book:", why)
            return
        end
        self:apply(ui, true)
    end)
    if not ok then
        self.log.warn("Concordance: book data on open failed:", err)
        Problems.report("book:open", "Bringing an opened book's status and details up to date failed", err)
    end
end

--- The book is closing (KOReader has saved its settings).
function BookSync:onClose(ui)
    local ok, err = pcall(self.observe, self, ui)
    if not ok then
        self.log.warn("Concordance: recording book data on close failed:", err)
        Problems.report("book:close", "Recording a book's status and details on closing failed", err)
    end
    if self.loaded and self.loaded.ui == ui then self.loaded = nil end
    if self.progress_base and self.progress_base.ui == ui then self.progress_base = nil end
end

--- Before a sync: the open book's changes.
function BookSync:collect()
    local ui = self:_readerUI()
    if ui and ui.document then self:observe(ui) end
end

--- After a sync: apply what came in to the open book, then write closed books.
function BookSync:afterSync(run)
    local ui = self:_readerUI()
    local book = ui and self:bookOf(ui)
    if book and (not run or not run.book_affected or run.book_affected[book.md5]) then
        self:observe(ui)
        local n, why = self:apply(ui)
        if not n and why == "busy" then self:_applyLater(0) end
    end
    self:writeAll()
end

function BookSync:_applyLater(tries)
    if self.retrying and tries == 0 then return end
    self.retrying = true
    self.deps.schedule(BookSync.RETRY_DELAY, function()
        local ui = self:_readerUI()
        if not (ui and self:bookOf(ui)) then
            self.retrying = false
            return
        end
        local ok, n, why = pcall(function()
            self:observe(ui)
            return self:apply(ui)
        end)
        if ok and not n and why == "busy" and tries + 1 < BookSync.RETRY_TRIES then
            return self:_applyLater(tries + 1)
        end
        if not ok then
            self.log.warn("Concordance: applying book data failed:", n)
            Problems.report("book:apply", "Applying book status and details failed", n)
        end
        self.retrying = false
    end)
end

return BookSync
