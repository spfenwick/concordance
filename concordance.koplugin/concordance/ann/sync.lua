--[[--
Annotation sync inside KOReader: reading the open book's annotations,
applying merged changes to it, scanning the reading history, and asking the
user about held deletions. The data side is concordance/ann/store.lua.

Changes reach the open book live, after a sync. Closed books that this
device has seen (opened, or read by the history scan) get them right after
a sync too: written into the sidecar's annotation list, with KOReader's
`annotations_externally_modified` set so it recomputes page numbers and
sorts the list when the book is next opened (as for KOHighlights). Only the
list KOReader loads first is written; the one kept aside for the other
engine (a PDF also opened as reflowable, say) waits until the book is
opened with that engine.
--]]

local AnnFormat = require("concordance/ann/format")
local Problems = require("concordance/problems")
local Util = require("concordance/util")

local AnnSync = {}
AnnSync.__index = AnnSync

--- First CREngine DOM version with normalised XPointers; books on an older
-- one are left out (their XPointers don't transfer).
AnnSync.MIN_DOM_VERSION = 20200223
AnnSync.SCAN_CHUNK = 20

--- deps: store (AnnStore), getDeviceId(), now(), logger, schedule(delay, fn),
-- ui_manager (UIManager), and optionally readerUI() (the open
-- ReaderUI or nil), event (ui/event), docsettings, readhistory, lfs,
-- confirm(opts) (shows the held-deletion question), saveScanned(time),
-- enabled() (see _enabled), incognito() (ZenOS's incognito mode is on: the open book isn't read or
-- written, nor closed books written)
function AnnSync.new(deps)
    local self = setmetatable({ deps = deps }, AnnSync)
    self.log = deps.logger
    return self
end

--- Whether this kind is on in "What to sync" (deps.enabled; on without it).
-- While it's off, changes made here are still recorded, and sent once it's
-- on again, but nothing is applied and nothing is asked.
function AnnSync:_enabled()
    return self.deps.enabled == nil or self.deps.enabled() == true
end
function AnnSync:_readerUI()
    if self.deps.readerUI then return self.deps.readerUI() end
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    return ok and ReaderUI.instance or nil
end

--- The open book's identity: { md5, kind, title, authors, path }, or nil and why.
--- Whether ZenOS's incognito mode is on (deps.incognito).
function AnnSync:_incognito()
    if not self.deps.incognito then return false end
    local ok, on = pcall(self.deps.incognito)
    return ok and on == true
end

function AnnSync:bookOf(ui)
    -- Read in incognito mode: not recorded, and nothing applied to it.
    if self:_incognito() then return nil, "incognito mode" end
    if not (ui and ui.document and ui.annotation and type(ui.annotation.annotations) == "table") then
        if ui and ui.document then
            local why = not ui.annotation and "ReaderUI.annotation is missing"
                or "ReaderAnnotation.annotations is missing"
            self.log.warn("Concordance: can't read the open book's highlights:", why)
            Problems.report(ui.annotation and "check:ReaderAnnotation.annotations" or "check:ReaderAnnotation",
                "Highlights aren't synced: KOReader's highlights have changed", why)
        end
        return nil, "no book with annotations open"
    end
    local ds = ui.doc_settings
    local md5 = ds and ds:readSetting("partial_md5_checksum")
    if type(md5) ~= "string" or md5 == "" then return nil, "book has no MD5" end
    local kind = ui.rolling and "rolling" or ui.paging and "paging"
    if not kind then return nil, "unknown document type" end
    if kind == "rolling" then
        local dom = ds:readSetting("cre_dom_version")
        if type(dom) == "number" and dom < AnnSync.MIN_DOM_VERSION then
            return nil, "book uses an old rendering (DOM version " .. dom .. ")"
        end
    end
    local props = ui.doc_props or {}
    return { md5 = md5, kind = kind, path = ui.document.file,
             title = props.display_title or props.title, authors = props.authors }
end

--- Records the open book's changes since last time. Returns the summary
-- (see AnnStore:observe) and the book, or nil and why.
function AnnSync:observe(ui)
    local book, why = self:bookOf(ui)
    if not book then return nil, why end
    local res = self.deps.store:observe{
        md5 = book.md5, kind = book.kind, items = ui.annotation.annotations, now = self.deps.now(),
        device = self.deps.getDeviceId(), title = book.title, authors = book.authors, path = book.path,
    }
    if res.skipped > 0 then
        self.log.warn("Concordance:", res.skipped, "annotations in", book.path, "can't be synced")
    end
    return res, book
end

--- Is the user in the middle of something with the reader (a dialog, a selection)?
function AnnSync:_busy(ui)
    local um = self.deps.ui_manager
    if um and um.getTopmostVisibleWidget and um:getTopmostVisibleWidget() ~= (ui.dialog or ui) then return true end
    local hl = ui.highlight
    return hl ~= nil and (hl.selected_text ~= nil or hl.hold_pos ~= nil)
end

local function counts(annotation)
    if annotation.getNumberOfHighlightsAndNotes then return annotation:getNumberOfHighlightsAndNotes() end
    return 0, 0
end

--- Brings the open book's list in line with the merged state. Call
-- observe() first. Unless `force`, does nothing while the user is busy.
-- Returns the number of changes made, or nil and why.
function AnnSync:apply(ui, force)
    local book, why = self:bookOf(ui)
    if not book then return nil, why end
    if not self:_enabled() then return nil, "off" end
    if not force and self:_busy(ui) then return nil, "busy" end
    local store = self.deps.store
    local list = ui.annotation.annotations
    local ops = store:plan(book.md5, book.kind, list)
    if #ops == 0 then
        store:applied(book.md5, book.kind, list)
        return 0
    end
    local hl0, notes0 = counts(ui.annotation)
    local touched = {}
    local removals = {}
    for _, op in ipairs(ops) do
        if op.op == "replace" then
            local item = list[op.index]
            local old = {}
            for k, v in pairs(item) do old[k] = v end
            touched[#touched + 1] = old
            -- In place, so anything holding the item sees the new version.
            for k in pairs(item) do
                if not AnnFormat.LOCAL_FIELDS[k] then item[k] = nil end
            end
            for k, v in pairs(op.item) do item[k] = v end
            touched[#touched + 1] = item
        elseif op.op == "remove" then
            removals[#removals + 1] = op.index
        end
    end
    table.sort(removals, function(a, b) return a > b end)
    for _, index in ipairs(removals) do
        touched[#touched + 1] = table.remove(list, index)
    end
    for _, op in ipairs(ops) do
        if op.op == "add" then
            table.insert(list, op.item)
            touched[#touched + 1] = op.item
        end
    end
    -- KOReader's own refresh after outside changes: page numbers, then sort.
    if ui.annotation.updateAnnotations then
        ui.annotation:updateAnnotations(true, true)
    else
        Problems.report("check:ReaderAnnotation.updateAnnotations", "Highlights received may be out of order until the book is reopened: KOReader has changed",
            "ReaderAnnotation:updateAnnotations is missing")
    end
    local hl1, notes1 = counts(ui.annotation)
    -- The view's cached highlight boxes hold list indexes, and any of them
    -- may have moved: drop them all (it redraws them as needed).
    if ui.view and ui.view.resetHighlightBoxesCache then
        ui.view:resetHighlightBoxesCache()
    elseif ui.view then
        Problems.report("check:ReaderView.resetHighlightBoxesCache", "Highlights received may be drawn in the wrong place until the book is reopened: KOReader has changed",
            "ReaderView:resetHighlightBoxesCache is missing")
    end
    -- index_modified: not an edit (KOReader would stamp datetime_updated),
    -- and the file browser's "has annotations" is refreshed. ReaderView
    -- shifts the indexes of boxes at or after it, so it must be a number:
    -- past the end, it shifts nothing.
    touched.index_modified = #list + 1
    touched.nb_highlights_added = hl1 - hl0
    touched.nb_notes_added = notes1 - notes0
    if ui.handleEvent then
        local Event = self.deps.event or require("ui/event")
        ui:handleEvent(Event:new("AnnotationsModified", touched))
    end
    local um = self.deps.ui_manager
    if um and um.setDirty then um:setDirty(ui.dialog or ui, "ui") end
    store:applied(book.md5, book.kind, list)
    self.log.info("Concordance: applied", #ops, "annotation changes to", book.path)
    return #ops
end

-- Hooks -------------------------------------------------------------------------------

--- A book was opened (after KOReader has loaded its annotations). Returns
-- the number of deletions newly held (e.g. its sidecar was reset).
function AnnSync:onReaderReady(ui)
    local ok, held = pcall(function()
        local res, why = self:observe(ui)
        if not res then
            self.log.dbg("Concordance: annotations not synced for this book:", why)
            return 0
        end
        self:apply(ui, true)
        return res.held
    end)
    if not ok then
        self.log.warn("Concordance: annotations on open failed:", held)
        Problems.report("ann:open", "Bringing an opened book's highlights up to date failed", held)
        return 0
    end
    return held
end

--- The book is closing (KOReader has saved its annotations). Returns the
-- number of deletions newly held for the user.
function AnnSync:onClose(ui)
    local ok, res = pcall(self.observe, self, ui)
    if not ok then
        self.log.warn("Concordance: recording annotation changes on close failed:", res)
        Problems.report("ann:close", "Recording a book's highlight changes on closing failed", res)
        return 0
    end
    return res and res.held or 0
end

--- Before a sync: the open book's changes.
function AnnSync:collect()
    local ui = self:_readerUI()
    if ui then self:observe(ui) end
end

--- After a sync: apply what came in to the open book, write it into closed
-- books, then ask about held deletions.
function AnnSync:afterSync(run)
    local ui = self:_readerUI()
    local book = ui and self:bookOf(ui)
    if book then
        local id = book.md5 .. "\0" .. book.kind
        if (run.ann_affected and run.ann_affected[id]) or self.deps.store:isPending(book.md5, book.kind) then
            self:observe(ui)
            local n, why = self:apply(ui)
            if not n and why == "busy" then self:_applyLater(0) end
        end
    end
    if not self:writeAll(function() self:askHeld() end) then self:askHeld() end
end

-- Closed books -------------------------------------------------------------------------------

--- The open book's file, or nil. Asked for again before each closed book is
-- read or written: that's done over many UI ticks, and one of them can be
-- opened in between. KOReader then has its list in memory and saves that
-- one, so what was written into the sidecar would look removed here.
function AnnSync:_openFile()
    local ui = self:_readerUI()
    return ui and ui.document and ui.document.file
end

--- Starts work that takes many UI ticks: sets self[flag], and clears it
-- again if fn fails (left set, the work would be refused until a restart).
-- Returns fn's result, or nil if it failed.
function AnnSync:_start(flag, fn, id, what)
    self[flag] = true
    local ok, res = pcall(fn)
    if ok then return res end
    self[flag] = false
    self.log.warn("Concordance:", what, "-", res)
    Problems.report(id, what, res)
end

function AnnSync:_bookList()
    if self.deps.booklist then return self.deps.booklist end
    local ok, BookList = pcall(require, "ui/widget/booklist")
    return ok and BookList or nil
end

--- Writes the merged state of (md5, kind) into a closed book's sidecar.
-- The sidecar's own changes are recorded first, so nothing made there is
-- overwritten. Returns the number of changes written and of deletions
-- newly held.
function AnnSync:writeClosed(path, md5, kind)
    local deps = self.deps
    local DocSettings = deps.docsettings or require("docsettings")
    local lfs = deps.lfs or require("libs/libkoreader-lfs")
    if lfs.attributes(path, "mode") ~= "file" or not DocSettings:hasSidecarFile(path) then return 0, 0 end
    local ds = DocSettings:open(path)
    if ds:readSetting("partial_md5_checksum") ~= md5 then return 0, 0 end -- another file there now
    local list = ds:readSetting("annotations")
    if type(list) ~= "table" then return 0, 0 end -- not opened since 2024: KOReader converts it first
    local list_kind = AnnFormat.listKind(list)
    if not list_kind then
        local kinds = deps.store:kindsAt(md5, path)
        if #kinds == 1 then list_kind = kinds[1] end
    end
    if list_kind ~= kind then return 0, 0 end -- the other engine's list: on open
    local dom = ds:readSetting("cre_dom_version")
    if kind == "rolling" and type(dom) == "number" and dom < AnnSync.MIN_DOM_VERSION then return 0, 0 end
    local props = ds:readSetting("doc_props") or {}
    local res = deps.store:observe{
        md5 = md5, kind = kind, items = list, now = deps.now(), device = deps.getDeviceId(),
        title = props.display_title or props.title, authors = props.authors, path = path,
    }
    local ops = deps.store:plan(md5, kind, list)
    if #ops == 0 then return 0, res.held end
    local removals = {}
    for _, op in ipairs(ops) do
        if op.op == "replace" then
            local item = list[op.index]
            for k in pairs(item) do item[k] = nil end
            for k, v in pairs(op.item) do item[k] = v end
            if kind == "paging" then item.pageno = item.page end
        elseif op.op == "remove" then
            removals[#removals + 1] = op.index
        end
    end
    table.sort(removals, function(a, b) return a > b end)
    for _, index in ipairs(removals) do table.remove(list, index) end
    for _, op in ipairs(ops) do
        if op.op == "add" then
            if kind == "paging" then op.item.pageno = op.item.page end
            table.insert(list, op.item)
        end
    end
    ds:saveSetting("annotations", list)
    -- KOReader recomputes page numbers and sorts the list on the next open.
    ds:saveSetting("annotations_externally_modified", true)
    ds:flush()
    deps.store:applied(md5, kind, list)
    local BookList = self:_bookList()
    if BookList and BookList.resetBookInfoCache then BookList.resetBookInfoCache(path) end
    self.log.info("Concordance: wrote", #ops, "annotation changes into", path)
    return #ops, res.held
end

--- Writes merged changes into every closed book that needs them, a few
-- per UI tick. done(written, held). Returns false if already running.
function AnnSync:writeAll(done)
    -- ZenOS's incognito mode drops sidecar writes: wait until it's off
    -- (the changes stay to do; the next sync writes them).
    if self:_incognito() or not self:_enabled() then return false end
    if self.writing then return false end
    local list = self:_start("writing", function() return self.deps.store:toWrite() end,
        "ann:write-start", "Writing highlights into books that aren't open couldn't start")
    if not list then return false end
    local i, written, held = 0, 0, 0
    local function step()
        for _ = 1, AnnSync.SCAN_CHUNK do
            i = i + 1
            local w = list[i]
            if not w then
                self.writing = false
                if written > 0 then self.log.info("Concordance: wrote", written, "annotation changes into closed books") end
                if done then done(written, held) end
                return
            end
            local ok, n, h = pcall(function()
                -- Left to do: opening the book applies it, else the next sync.
                if w.path == self:_openFile() or self:_incognito() or not self:_enabled() then return 0, 0 end
                return self:writeClosed(w.path, w.md5, w.kind)
            end)
            if ok then
                written, held = written + n, held + h
            else
                self.log.warn("Concordance: writing annotations into", w.path, "failed:", n)
                Problems.report("ann:write", "Writing highlights into a book that isn't open failed", n)
            end
        end
        self.deps.schedule(0, step)
    end
    self.deps.schedule(0, step)
    return true
end

AnnSync.RETRY_DELAY = 2   -- s between tries while the user is busy (a menu, a dialog)
AnnSync.RETRY_TRIES = 90  -- then leave it for the next sync, close or open

--- Applies to the open book once the user isn't busy any more.
function AnnSync:_applyLater(tries)
    if self.retrying and tries == 0 then return end
    self.retrying = true
    self.deps.schedule(AnnSync.RETRY_DELAY, function()
        local ui = self:_readerUI()
        local book = ui and self:bookOf(ui)
        if not book or not self.deps.store:isPending(book.md5, book.kind) then
            self.retrying = false
            return
        end
        local ok, n, why = pcall(function()
            self:observe(ui)
            return self:apply(ui)
        end)
        if ok and not n and why == "busy" and tries + 1 < AnnSync.RETRY_TRIES then
            return self:_applyLater(tries + 1)
        end
        if not ok then
            self.log.warn("Concordance: applying annotations failed:", n)
            Problems.report("ann:apply", "Applying highlights and bookmarks failed", n)
        end
        self.retrying = false
    end)
end

-- Held deletions ------------------------------------------------------------------------

local gettext = Util.gettext
local T = Util.template

function AnnSync:heldText(h)
    local _ = gettext
    return T(_("%1 of %2 highlights and bookmarks in \"%3\" were removed on this device. Remove them on your other devices too?"),
        h.count, h.total, h.title or h.md5)
end

--- Asks about each book with held deletions in turn. "Ask later" leaves the
-- rest for the next close or sync.
function AnnSync:askHeld()
    if self.asking or not self:_enabled() then return end
    local held = self.deps.store:held()
    if #held == 0 then return end
    local i = 0
    local function nextOne()
        i = i + 1
        local h = held[i]
        if not h then self.asking = false; return end
        self:_start("asking", function()
            self:_ask(h, function(answer)
                if not answer then self.asking = false; return end
                self:_start("asking", function() self:resolve(h, answer); return true end,
                    "ann:held", "Carrying out the answer about removed highlights failed")
                nextOne()
            end)
        end, "ann:ask", "Asking about removed highlights failed")
    end
    nextOne()
end

--- Shows the question for one held book; done(answer) with "restore",
-- "remove", or nil (ask later).
function AnnSync:_ask(h, done)
    if self.deps.confirm then return self.deps.confirm(h, self:heldText(h), done) end
    local _ = gettext
    local MultiConfirmBox = require("ui/widget/multiconfirmbox")
    self.deps.ui_manager:show(MultiConfirmBox:new{
        text = self:heldText(h),
        choice1_text = _("Restore them here"),
        choice1_callback = function() done("restore") end,
        choice2_text = _("Remove everywhere"),
        choice2_callback = function() done("remove") end,
        cancel_text = _("Ask later"),
        cancel_callback = function() done(nil) end,
    })
end

--- Carries out an answer. A restore of the open book is applied at once.
function AnnSync:resolve(h, answer)
    local n = self.deps.store:resolveHeld(h.md5, h.kind, answer, self.deps.now(), self.deps.getDeviceId())
    self.log.info("Concordance: held deletions in", h.title or h.md5, answer == "remove"
        and ("removed everywhere (" .. n .. ")") or "restored")
    if answer == "restore" then
        local ui = self:_readerUI()
        local book = ui and self:bookOf(ui)
        if book and book.md5 == h.md5 and book.kind == h.kind then
            self:observe(ui)
            self:apply(ui, true)
        else
            self:writeAll() -- a closed book: back into its sidecar
        end
    end
end

-- History scan -----------------------------------------------------------------------------

--- Reads the annotations of every book in the reading history (except the
-- open one), a few books per UI tick, and records them like changes seen on
-- close. done({ books, lists, held }) when finished.
function AnnSync:scan(done)
    if self.scanning then return false end
    local deps = self.deps
    local DocSettings, lfs
    local files = self:_start("scanning", function()
        DocSettings = deps.docsettings or require("docsettings")
        lfs = deps.lfs or require("libs/libkoreader-lfs")
        local list = {}
        for _, h in ipairs((deps.readhistory or require("readhistory")).hist or {}) do
            if type(h.file) == "string" then list[#list + 1] = h.file end
        end
        return list
    end, "ann:scan", "Reading the highlights of books in the history failed")
    if not files then return false end
    local stats = { books = 0, lists = 0, held = 0 }
    local i = 0

    local function scanFile(path)
        if path == self:_openFile() or lfs.attributes(path, "mode") ~= "file" then return end
        if not DocSettings:hasSidecarFile(path) then return end
        local ds = DocSettings:open(path)
        local md5 = ds:readSetting("partial_md5_checksum")
        if type(md5) ~= "string" or md5 == "" then return end
        local props = ds:readSetting("doc_props") or {}
        local dom = ds:readSetting("cre_dom_version")
        local seen_kind, counted = {}, false
        for _, setting in ipairs({ "annotations", "annotations_rolling", "annotations_paging" }) do
            local list = ds:readSetting(setting)
            local kind = AnnFormat.listKind(list)
            if kind and not seen_kind[kind]
                    and not (kind == "rolling" and type(dom) == "number" and dom < AnnSync.MIN_DOM_VERSION) then
                seen_kind[kind] = true
                local res = deps.store:observe{
                    md5 = md5, kind = kind, items = list, now = deps.now(), device = deps.getDeviceId(),
                    title = props.display_title or props.title, authors = props.authors, path = path,
                }
                stats.lists = stats.lists + 1
                stats.held = stats.held + res.held
                if not counted then stats.books = stats.books + 1; counted = true end
            end
        end
    end

    local function step()
        local ok, err = pcall(function()
            for _ = 1, AnnSync.SCAN_CHUNK do
                i = i + 1
                if not files[i] then return end
                local fok, ferr = pcall(scanFile, files[i])
                if not fok then
                    self.log.warn("Concordance: reading annotations of", files[i], "failed:", ferr)
                    Problems.report("ann:scan-file", "Reading a book's highlights failed", ferr)
                end
            end
        end)
        if not ok then
            self.log.warn("Concordance: annotation scan failed:", err)
            Problems.report("ann:scan", "Reading the highlights of books in the history failed", err)
        end
        if ok and files[i] then
            deps.schedule(0, step)
            return
        end
        self.scanning = false
        if ok and deps.saveScanned then deps.saveScanned(deps.now()) end
        self.log.info(string.format("Concordance: annotation scan: %d books, %d lists, %d deletions held",
            stats.books, stats.lists, stats.held))
        if done then done(stats, not ok and err or nil) end
    end
    deps.schedule(0, step)
    return true
end

return AnnSync
