--[[--
Concordance: keeps settings, reading statistics, and highlights and bookmarks
the same on several devices, through a server set up in Cloud storage.

- Settings (with chosen plugins, patches, dictionaries, fonts and style
  tweaks): concordance/settings/engine.lua does the syncing, in a separate
  process; concordance/settings/remote.lua talks to the server (Dropbox or WebDAV).
  See docs/SETTINGS.md.
- Statistics and annotations: concordance/sync/engine.lua runs the sync,
  concordance/stats/store.lua the databases, concordance/sync/webdav.lua and
  concordance/sync/netjob.lua the network (in a subprocess), concordance/plugin.lua
  connects them to KOReader. Annotations: concordance/ann/store.lua (data),
  concordance/ann/sync.lua (in the reader). Book data (status, rating, review,
  custom metadata, handmade table of contents), synced with annotations:
  concordance/book/store.lua and concordance/book/sync.lua. See docs/DESIGN.md,
  docs/ANNOTATIONS.md and docs/BOOKDATA.md.
--]]

local ConfirmBox = require("ui/widget/confirmbox")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local datetime = require("datetime")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local Plugin = require("concordance/plugin")
-- Loaded now: Athenæum finds it here, to run these steps in its wizard.
local Quickstart = require("concordance/quickstart")
local SettingsEngine = require("concordance/settings/engine")
local Updater = require("concordance/updatecore").new{
    name = "concordance",
    title = _("Concordance"),
    settings_key = "concordance_updates",
    log_prefix = "Concordance:",
    repo = "spfenwick/concordance",
}

local STARTUP_DELAY = 20 -- s: let KOReader settle (and Wi-Fi come up) first
local QUICKSTART_DELAY = 5 -- s: after Athenæum has had the chance to run the wizard
local CLOSE_DELAY = 2    -- s: after the statistics plugin has written the closed book
local OPEN_DELAY = 2     -- s: after KOReader has put the opened book into its history

--- KOReader's data folder, made absolute ("." on e-readers).
local function dataDir()
    local dir = require("datastorage"):getDataDir()
    if dir:sub(1, 1) ~= "/" then
        local lfs = require("libs/libkoreader-lfs")
        dir = lfs.currentdir() .. (dir == "." and "" or "/" .. dir:gsub("^%./", ""))
    end
    return (dir:gsub("/+$", ""))
end

local function settingsPaths() return SettingsEngine.paths(dataDir()) end

--- A message that stays until the screen is tapped.
local function notify(text)
    UIManager:show(InfoMessage:new{ text = text })
end

-- Runs as KOReader loads its plugins, before any of them is started: put
-- settings pulled last time in place before their plugins read them.
local startup
do
    local ok, err = pcall(function()
        local p = settingsPaths()
        local applied = SettingsEngine.applyPending(p)
        if applied ~= nil then
            startup = { ok = applied, log = p.apply_log }
            logger.info("Concordance: put pulled settings in place:", applied)
        end
    end)
    if not ok then
        logger.warn("Concordance: putting pulled settings in place:", err)
        startup = { ok = false }
    end
end

local Concordance = WidgetContainer:extend{
    name = "concordance",
    is_doc_only = false,
}

local started -- once per KOReader process

function Concordance:onDispatcherRegisterActions()
    Dispatcher:registerAction("concordance_sync", {
        category = "none", event = "ConcordanceNow", general = true,
        title = _("Concordance: sync statistics and highlights"),
    })
    Dispatcher:registerAction("concordance_settings", {
        category = "none", event = "ConcordanceSettings", general = true,
        title = _("Concordance: sync settings"),
    })
    Dispatcher:registerAction("concordance_statistics", {
        category = "none", event = "ConcordanceStatistics", general = true,
        title = _("Concordance: sync statistics"),
    })
    Dispatcher:registerAction("concordance_annotations", {
        category = "none", event = "ConcordanceAnnotations", general = true,
        title = _("Concordance: sync highlights and bookmarks"),
    })
end

function Concordance:init()
    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    Plugin.onDone = function(status, run) self.showResult(status, run) end
    require("concordance/problems").enable()
    Plugin.checkKOReader()
    Plugin.installProgressHook()
    Plugin.installMetadataHook()
    Plugin.setupIdentity()
    if not started then
        started = true
        local filled, fill_err = pcall(Plugin.completeServerChoice)
        if not filled then logger.warn("Concordance: filling in the chosen server failed:", fill_err) end
        UIManager:scheduleIn(STARTUP_DELAY, function()
            -- ZenOS starts after Concordance: its config is loaded by now.
            local ok, err = pcall(Plugin.checkZenOS)
            if not ok then logger.warn("Concordance: checking ZenOS failed:", err) end
            self.trigger("start")
        end)
    end
    -- In the file browser, not over a book: ask about a server that moved,
    -- and the setup wizard when nothing is set up (Athenæum runs it when
    -- it's installed).
    if self.ui and not self.ui.document then
        UIManager:scheduleIn(STARTUP_DELAY, function() self:askMovedServer() end)
        UIManager:scheduleIn(QUICKSTART_DELAY, function()
            local qok, qerr = pcall(Quickstart.maybeRun)
            if not qok then logger.warn("Concordance: the setup wizard failed:", qerr) end
        end)
    end
    Updater.scheduleCheck(self)
    -- Pulled settings put in place quietly; only a failure is reported.
    if startup and not startup.shown then
        startup.shown = true
        if not startup.ok then
            UIManager:nextTick(function()
                notify(T(_("Concordance couldn't put all the pulled settings in place. It will try again at the next start.\n\nLog: %1"),
                    startup.log or "?"))
            end)
        end
    end
end

-- Statistics and annotations ----------------------------------------------------

local function syncWhat(run)
    local reading = run.reading or run.ann
    if run.stats and reading then return _("Statistics and highlights") end
    return reading and _("Highlights and bookmarks") or _("Statistics")
end

--- Shown from when a sync asked for from the menu or a gesture starts until
--- its result replaces it (a tap dismisses it sooner).
local progress

local function showProgress(what)
    if progress then return end
    progress = InfoMessage:new{
        text = (what.stats and what.ann and _("Syncing statistics and highlights…"))
            or (what.ann and _("Syncing highlights and bookmarks…")) or _("Syncing statistics…"),
        dismiss_callback = function() progress = nil end,
    }
    UIManager:show(progress)
    UIManager:forceRePaint() -- before the sync's own work holds up the screen
end

local function hideProgress()
    if progress then
        local p = progress
        progress = nil
        UIManager:close(p)
    end
end

--- Asks for a sync of statistics and/or annotations.
-- what: { stats = bool, ann = bool }; nil for an automatic sync, of what's
-- set to sync automatically.
function Concordance.trigger(reason, what, interactive, scanned, refreshed)
    if not what then
        what = { stats = Plugin.syncStats(), ann = Plugin.syncReading() }
        if not what.stats and not what.ann then return end
    else
        -- What to sync applies to syncs asked for too.
        what = { stats = what.stats and Plugin.syncStats() or false, ann = what.ann and Plugin.syncReading() or false }
        if not what.stats and not what.ann then
            if interactive then notify(_("Nothing to sync: it's all turned off in Concordance → What to sync.")) end
            return
        end
    end
    if interactive and NetworkMgr:isConnected() then showProgress(what) end
    if what.ann and not scanned and Plugin.syncHighlights() and Plugin.annotationsNeedScan() then
        -- Before the first sync of highlights and bookmarks: read the
        -- reading history, so books not opened since get sent too.
        if Plugin.annSync():scan(function() Concordance.trigger(reason, what, interactive, true) end) then return end
    end
    if what.ann and not refreshed then
        -- Book data changed in the file browser (status, rating, metadata):
        -- read the sidecars that changed since last time.
        -- With book data off too: it's recorded for when it's on again, and
        -- highlights need the books' files, to match versions of a book.
        -- And find the books in collections and the history (their MD5s),
        -- the first time many.
        if Plugin.bookSync():refresh(function()
            if not Plugin.syncBooks() then return Concordance.trigger(reason, what, interactive, true, true) end
            Plugin.collSync():refresh(function()
                Plugin.histSync():refresh(function() Concordance.trigger(reason, what, interactive, true, true) end)
            end)
        end) then
            return
        end
    end
    local opts = { interactive = interactive, stats = what.stats or false, ann = what.ann or false }
    local engine = Plugin.engine()
    if interactive and not engine.running and not NetworkMgr:isConnected() then
        -- Asked for by the user: do what KOReader does for other network actions.
        -- Wi-Fi can have dropped since the message went up, and may not come back.
        hideProgress()
        NetworkMgr:runWhenConnected(function()
            showProgress(what)
            engine:request(reason, opts)
        end)
        return
    end
    if not interactive and not engine.running and not NetworkMgr:isConnected() and Plugin.settings().allow_wifi then
        NetworkMgr:runWhenConnected(function() engine:request(reason, opts) end)
        return
    end
    engine:request(reason, opts)
end


function Concordance.showResult(status, run)
    if not run.interactive then return end
    hideProgress()
    if run.missing_own then
        UIManager:show(ConfirmBox:new{
            text = T(_([[This device has synced statistics and highlights before, but its files aren't in the folder on the server:

%1

If you moved the folder, copy the old one's files there first (see Concordance's README).

Or send everything this device has to this folder?]]), Plugin.serverLocation() or "?"),
            ok_text = _("Send everything"),
            ok_callback = function()
                Plugin.sendEverythingAgain()
                Concordance.trigger("resend", { stats = true, ann = true }, true)
            end,
        })
        return
    end
    local text
    if run.skipped then
        text = T(_("%1 not synced: %2"), syncWhat(run), status.last_error or run.error or "")
    elseif run.error then
        text = T(_("%1 sync failed: %2"), syncWhat(run), run.error)
    else
        -- Only what changed: a part with nothing sent or received is left out.
        local lines = {}
        local function changed(label, sent, received, sent_text, received_text)
            local parts = {}
            if (sent or 0) > 0 then table.insert(parts, T(sent_text, sent)) end
            if (received or 0) > 0 then table.insert(parts, received_text) end
            if #parts > 0 then table.insert(lines, T("%1: %2.", label, table.concat(parts, ", "))) end
        end
        if run.stats then
            changed(_("Statistics"), run.uploaded_events, run.imported_events, _("sent %1 entries"),
                T(_("received %1 entries from %2 files"), run.imported_events or 0, run.segments_imported or 0))
        end
        if run.ann then
            changed(_("Highlights and bookmarks"), run.ann_uploaded_records, run.ann_imported_records,
                _("sent %1 changes"), T(_("received %1 changes"), run.ann_imported_records or 0))
        end
        if run.book then
            changed(_("Book status, details, collections and history"), run.book_uploaded_records,
                run.book_imported_records, _("sent %1 changes"), T(_("received %1 changes"), run.book_imported_records or 0))
        end
        if #lines == 0 then table.insert(lines, _("Nothing new to send or receive.")) end
        if run.upload_error then
            table.insert(lines, T(_("Upload of statistics failed: %1"), run.upload_error))
        end
        if run.ann_upload_error then
            table.insert(lines, T(_("Upload of highlights and bookmarks failed: %1"), run.ann_upload_error))
        end
        if run.book_upload_error then
            table.insert(lines, T(_("Upload of book status and details failed: %1"), run.book_upload_error))
        end
        text = T(_("%1 synced."), syncWhat(run)) .. "\n" .. table.concat(lines, "\n")
    end
    UIManager:show(InfoMessage:new{ text = text, timeout = run.error and nil or 4 })
end

function Concordance:onReadSettings(config)
    -- Before KOReader fills in a missing status: was the book's sidecar new or reset?
    if self.ui and self.ui.document then Plugin.bookSync():onReadSettings(self.ui, config) end
end

local warned_export -- once per KOReader session

function Concordance:onReaderReady()
    local ui = self.ui
    pcall(Plugin.checkReader, ui)
    if not warned_export then
        local wok, warning = pcall(Plugin.exportOnClosingWarning)
        if wok and warning then
            warned_export = true
            UIManager:scheduleIn(2, function() notify(warning) end)
        end
    end
    local function ready()
        Plugin.bookSync():onReaderReady(ui)
        local md5 = ui.doc_settings and ui.doc_settings:readSetting("partial_md5_checksum")
        Plugin.collSync():onBookOpened(md5)
        if Plugin.annSync():onReaderReady(ui) > 0 then
            UIManager:scheduleIn(1, function() Plugin.annSync():askHeld() end)
        end
        self:scheduleOpenSync()
    end
    -- After KOReader's own post-load work on the annotations (sorting, page numbers).
    if ui.registerPostReaderReadyCallback and ui.postReaderReadyCallback then
        ui:registerPostReaderReadyCallback(ready)
    else
        UIManager:nextTick(ready)
    end
end

--- Opening a book syncs, so the other devices' next sync puts it at the
-- top of their history. Only while Wi-Fi is on already: never turns it on
-- for this.
function Concordance:scheduleOpenSync()
    self:unscheduleOpenSync()
    -- Read in ZenOS's incognito mode: not in the history, so nothing to tell.
    if Plugin.incognito() then return end
    self.open_tick = function()
        self.open_tick = nil
        if NetworkMgr:isConnected() then self.trigger("open") end
    end
    UIManager:scheduleIn(OPEN_DELAY, self.open_tick)
end

function Concordance:unscheduleOpenSync()
    if self.open_tick then UIManager:unschedule(self.open_tick) end
    self.open_tick = nil
end

function Concordance:onCloseDocument()
    self:unscheduleOpenSync() -- closed already: its own sync follows
    -- KOReader has saved the book's annotations: record its changes now,
    -- while they're still in memory.
    Plugin.bookSync():onClose(self.ui)
    local held = Plugin.annSync():onClose(self.ui)
    if held > 0 then
        UIManager:scheduleIn(1, function() Plugin.annSync():askHeld() end)
    end
    UIManager:scheduleIn(CLOSE_DELAY, function() self.trigger("close") end)
end

-- Syncs after a book's status, rating or metadata changes here -------------------------

--- Seconds to wait after a change, so changes made together (a status and a
-- rating) go in one sync.
local CHANGE_DELAY = 3
local change_tick

--- A book's status, rating, review or metadata changed on this device:
-- sync highlights and books soon, while Wi-Fi is on already (never turned
-- on for this). Nothing when their automatic syncs are off.
function Concordance.bookChanged()
    if not Plugin.syncBooks() then return end
    if change_tick then UIManager:unschedule(change_tick) end
    change_tick = function()
        change_tick = nil
        if NetworkMgr:isConnected() then Concordance.trigger("change", { stats = false, ann = true }) end
    end
    UIManager:scheduleIn(CHANGE_DELAY, change_tick)
end
Plugin.onBookChanged = Concordance.bookChanged
-- After the wizard's Finish: the first sync.
Quickstart.afterSync = function() Concordance.trigger("setup") end

--- Calls fn after orig, whatever it returns; an error in fn is logged, the
-- original's results stand.
local function after(orig, fn)
    return function(...)
        local function pack(...) return { n = select("#", ...), ... } end
        local r = pack(orig(...))
        local ok, err = pcall(fn, ...)
        if not ok then logger.warn("Concordance: noticing a book change failed:", err) end
        return unpack(r, 1, r.n)
    end
end

--- Where KOReader (and ZenOS) change a book's status, rating or review
-- without an event: the file browser's status buttons, the book information
-- dialog, ZenOS's menus (filemanagerutil.saveSummary), and the reader's book
-- status page (BookStatusWidget, on closing it if something changed).
-- Metadata edits send BookMetadataChanged (onBookMetadataChanged).
-- Installed once per KOReader run (the flag is in the plugin module, which
-- outlives a reload of this file); they call Plugin.onBookChanged, the
-- latest bookChanged.
local function installChangeHooks()
    if Plugin.change_hooks then return end
    Plugin.change_hooks = true
    local function changed() if Plugin.onBookChanged then Plugin.onBookChanged() end end
    local ok, fmu = pcall(require, "apps/filemanager/filemanagerutil")
    if ok and type(fmu) == "table" and type(fmu.saveSummary) == "function" then
        fmu.saveSummary = after(fmu.saveSummary, changed)
    else
        logger.warn("Concordance: filemanagerutil.saveSummary not found: status changes sync later")
    end
    local okw, BookStatusWidget = pcall(require, "ui/widget/bookstatuswidget")
    if okw and type(BookStatusWidget) == "table" and type(BookStatusWidget.onClose) == "function" then
        BookStatusWidget.onClose = after(BookStatusWidget.onClose, function(self)
            if self.updated then changed() end
        end)
    end
end

installChangeHooks()

function Concordance.onBookMetadataChanged()
    -- Not Concordance applying what came from other devices.
    if not Plugin.bookSync().broadcasting then Concordance.bookChanged() end
end

function Concordance:onResume()
    self.trigger("resume")
end

function Concordance:onNetworkConnected()
    self.trigger("network")
end

function Concordance:onConcordanceNow()
    self.trigger("manual", { stats = true, ann = true }, true)
    return true
end

function Concordance:onConcordanceStatistics()
    self.trigger("manual", { stats = true }, true)
    return true
end

function Concordance:onConcordanceAnnotations()
    self.trigger("manual", { ann = true }, true)
    return true
end

-- Settings ---------------------------------------------------------------------------

function Concordance:onConcordanceSettings()
    self:syncSettings()
    return true
end

--- buttons: an optional row of buttons, shown instead of Close and Find.
--- Their callbacks get the viewer, to close it.
function Concordance:showLog(title, text, buttons)
    local TextViewer = require("ui/widget/textviewer")
    local viewer
    local row
    if buttons then
        row = {}
        for __, button in ipairs(buttons) do
            table.insert(row, {
                text = button.text,
                callback = function() button.callback(viewer) end,
            })
        end
    end
    viewer = TextViewer:new{
        title = title,
        text = text ~= "" and text or _("(nothing)"),
        monospace_font = true,
        justified = false,
        buttons_table = row and { row },
    }
    UIManager:show(viewer)
    return viewer
end

-- One settings sync at a time, also when the plugin is started again (from
-- the file browser to a book).
local settings_running = false

-- Offers the restart when pulled settings wait for it, however the sync
-- that pulled them ended.
local function offerRestart(restart)
    if SettingsEngine.isPending(settingsPaths()) then
        UIManager:askForRestart(_("Pulled settings are put in place when KOReader restarts."))
    elseif restart then
        UIManager:askForRestart(_("The new files are used after KOReader restarts."))
    end
end

--- opts (to settle conflicts): { resolve = "server", "here" or "newest",
--- only = the files, previous = the sync that found them, to report with }.
function Concordance:syncSettings(preview, opts)
    opts = opts or {}
    if settings_running then
        notify(_("Settings are syncing already."))
        return
    end
    local p = settingsPaths()
    -- Settling conflicts touches only those files, so it's allowed then.
    if not preview and not opts.only and SettingsEngine.isPending(p) then
        UIManager:askForRestart(_("Pulled settings are waiting to be put in place at the next start. Syncing now would send the old ones back.\n\nRestart KOReader first?"))
        return
    end
    local server, why = Plugin.server()
    if not server then
        notify(T(_("Settings sync uses a Dropbox or WebDAV server from Cloud storage (%1). Add one there first (file browser → Cloud storage), or choose it in Tools → Concordance → Server."), why))
        return
    end
    local root = Plugin.settingsRoot()
    local device = Plugin.deviceName() or "?"
    NetworkMgr:runWhenOnline(function()
        -- Started twice while Wi-Fi was coming up.
        if settings_running then return end
        settings_running = true
        local function run()
            if not preview then
                -- So what's synced is what's in use.
                UIManager:broadcastEvent(Event:new("FlushSettings"))
                G_reader_settings:flush()
            end
            -- A normal toast; tapping it cancels the sync.
            local toast = InfoMessage:new{
                text = preview and _("Checking what would change…") or _("Syncing settings…"),
            }
            UIManager:show(toast)
            UIManager:forceRePaint()
            local Trapper = require("ui/trapper")
            local completed, result = Trapper:dismissableRunInSubprocess(function()
                local ok, res = pcall(function()
                    local Remote = require("concordance/settings/remote")
                    local remote, err = Remote.new(server, root)
                    if not remote then return { fatal = err, log = err } end
                    return SettingsEngine.sync({ paths = p, remote = remote, device = device },
                        { preview = preview, resolve = opts.resolve, only = opts.only })
                end)
                if ok then return res end
                return { fatal = tostring(res), log = tostring(res) }
            end, toast)
            if completed then UIManager:close(toast) end
            return completed, result
        end
        require("ui/trapper"):wrap(function()
            local ok, completed, result = pcall(run)
            settings_running = false
            if not ok then
                logger.warn("Concordance: settings sync failed:", completed)
                completed, result = true, { fatal = tostring(completed) }
            end
            if not completed then
                notify(_("Sync cancelled. Run it again to finish."))
                offerRestart(opts.previous and opts.previous.restart)
                return
            end
            self:reportSettings(result or { fatal = _("The sync stopped unexpectedly.") }, preview,
                opts.previous)
        end)
    end)
end

local COUNTS = { "uploaded", "downloaded", "deleted_here", "deleted_server", "already_there" }

-- A sync settling conflicts is reported together with the one that found
-- them.
local function addPrevious(result, previous)
    for __, key in ipairs(COUNTS) do
        result[key] = (result[key] or 0) + (previous[key] or 0)
    end
    result.restart = result.restart or previous.restart
    result.pending = result.pending or previous.pending
    local errors = {}
    for __, e in ipairs(previous.errors or {}) do table.insert(errors, e) end
    for __, e in ipairs(result.errors or {}) do table.insert(errors, e) end
    result.errors = errors
    result.log = (previous.log or "") .. "\n" .. (result.log or "")
end

local function timeText(t)
    return t and os.date("%Y-%m-%d %H:%M", t) or "?"
end

--- Files changed both here and on another device: which to keep? Then
--- settles them (a sync of just those files), or leaves them for later.
function Concordance:askConflicts(result)
    local held = result.held
    local MAX = 8
    local lines, paths = {}, {}
    for i, c in ipairs(held) do
        table.insert(paths, c.path)
        if i <= MAX then
            local where = c.newer == "server" and (c.by or _("the server")) or _("this device")
            table.insert(lines, T(_("%1\n   newer on %2 (here %3, server %4)"), c.path, where,
                timeText(c.here_time), timeText(c.server_time)))
        end
    end
    if #held > MAX then table.insert(lines, T(_("…and %1 more"), #held - MAX)) end
    -- The rest of the report, with the conflicts left as they are.
    local previous = {}
    for k, v in pairs(result) do previous[k] = v end
    previous.held = nil
    local dialog
    local function choose(resolve)
        UIManager:close(dialog)
        self:syncSettings(false, { resolve = resolve, only = paths, previous = previous })
    end
    local function later()
        previous.held_later = #held
        self:reportSettings(previous)
    end
    local ButtonDialog = require("ui/widget/buttondialog")
    dialog = ButtonDialog:new{
        -- Tapping outside it, or Back.
        tap_close_callback = later,
        title = T(_("These files changed both on this device and on the server since the last sync:\n\n%1\n\nWhich versions should be kept? The others are saved in %2."),
            table.concat(lines, "\n"), settingsPaths().conflicts),
        title_align = "left",
        buttons = {
            { { text = _("Keep the server's versions"), callback = function() choose("server") end } },
            { { text = _("Keep this device's versions"), callback = function() choose("here") end } },
            { { text = _("Keep the newest versions"), callback = function() choose("newest") end } },
            { { text = _("Decide later"), callback = function()
                UIManager:close(dialog)
                later()
            end } },
        },
    }
    UIManager:show(dialog)
end

function Concordance:reportSettings(result, preview, previous)
    if previous then addPrevious(result, previous) end
    local log = result.log or ""
    if result.fatal then
        notify(result.fatal)
        if not preview then offerRestart(result.restart) end
        return
    end
    if not preview and #(result.held or {}) > 0 then
        self:askConflicts(result)
        return
    end
    local changes = (result.uploaded or 0) + (result.downloaded or 0)
        + (result.deleted_here or 0) + (result.deleted_server or 0)
    if preview then
        self:showLog(T(_("Sync would make %1 changes"), changes), log, {
            { text = _("Close"), callback = function(viewer) UIManager:close(viewer) end },
            {
                text = _("Sync now"),
                callback = function(viewer)
                    UIManager:close(viewer)
                    self:syncSettings()
                end,
            },
        })
        return
    end
    local summary = T(_("Uploaded %1, downloaded %2, deleted %3."), result.uploaded or 0,
        result.downloaded or 0, (result.deleted_here or 0) + (result.deleted_server or 0))
    if (result.already_there or 0) > 0 then
        summary = summary .. " " .. T(_("%1 files were already on the server."), result.already_there)
    end
    if (result.held_later or 0) > 0 then
        summary = summary .. "\n\n" .. T(_("%1 files changed both here and on the server were left as they are. Sync again to choose which to keep."),
            result.held_later)
    end
    if #(result.errors or {}) > 0 then
        self:showLog(T(_("Sync finished with %1 errors"), #result.errors), log)
        if result.restart then
            UIManager:askForRestart(result.pending and _("Pulled settings are put in place when KOReader restarts.")
                or _("The new files are used after KOReader restarts."))
        end
        return
    end
    if #(result.conflicts or {}) > 0 then
        local lines = {}
        for __, c in ipairs(result.conflicts) do
            table.insert(lines, T(_("%1: kept the version from %2"), c.path, c.kept))
        end
        notify(T(_("Some files had changed on more than one device:\n\n%1\n\nThe other versions are in %2."),
            table.concat(lines, "\n"), settingsPaths().conflicts))
    end
    if result.restart then
        UIManager:askForRestart(summary .. "\n\n"
            .. (result.pending and _("Pulled settings are put in place when KOReader restarts.")
                or _("The new files are used after KOReader restarts.")))
    elseif changes == 0 and (result.already_there or 0) == 0 and (result.held_later or 0) == 0 then
        notify(_("Settings already up to date."))
    else
        notify(summary)
    end
end

-- Menu -------------------------------------------------------------------------------

local function when(ts)
    return ts and datetime.secondsToDateTime(ts) or _("never")
end

function Concordance:serverText()
    local server = Plugin.server()
    if server then
        return T("%1 (%2)", Plugin.serverLabel(server), Plugin.TYPES[server.type] or server.type)
    end
    local chosen = Plugin.settings().server
    return chosen and T(_("%1 (not in Cloud storage)"), chosen.name or "?") or _("not set")
end

local asked_moved -- once per KOReader session

--- The chosen WebDAV server isn't in Cloud storage, but one there has its
-- name (Plugin.movedServer): asks whether to use it. The question names
-- both addresses, as either could be the newer one (the choice may have
-- come from another device by settings sync).
function Concordance:askMovedServer()
    if asked_moved then return end
    -- A book was opened meanwhile: asked back in the file browser.
    local ReaderUI = package.loaded["apps/reader/readerui"]
    if ReaderUI and ReaderUI.instance and ReaderUI.instance.document then return end
    local ok, server = pcall(Plugin.movedServer)
    if not ok or not server then return end
    asked_moved = true
    local WebDav = require("concordance/sync/webdav")
    local chosen = Plugin.settings().server
    UIManager:show(ConfirmBox:new{
        text = T(_("No WebDAV server in Cloud storage has the address %1.\n\nUse %2 (%3)?"),
            WebDav.redact(chosen.address), server.name or "?", WebDav.redact(server.address or "?")),
        ok_text = _("Use it"),
        ok_callback = function()
            Plugin.settings().server = Plugin.serverChoice(server)
            Plugin.saveSettings()
            self.trigger("server")
        end,
    })
end

function Concordance:showStatus()
    local d = Plugin.deviceState()
    local st = d.status or {}
    local ok, counts = pcall(function() return Plugin.makeStore():counts() end)
    counts = ok and counts or {}
    local aok, a = pcall(function() return Plugin.annStore():counts() end)
    a = aok and a or {}
    local bok, b = pcall(function() return Plugin.bookStore():counts() end)
    b = bok and b or {}
    local iok, id = pcall(function() return Plugin.idStore():counts() end)
    id = iok and id or {}
    local function onOff(v) return v and _("on") or _("off") end
    local function sentReceived(sent, received)
        return T(_("Last sync: sent %1, received %2"), sent or 0, received or 0)
    end
    local function files(seen, bad)
        return T(_("Server files read: %1, unreadable: %2"), seen or "?", bad or "?")
    end
    local lines = {}
    -- A heading, then its lines indented under it.
    local function section(heading, items)
        if #lines > 0 then table.insert(lines, "") end
        table.insert(lines, heading)
        for __, line in ipairs(items) do table.insert(lines, "   " .. line) end
    end

    local problems = require("concordance/problems").statusLines()
    local overview = {
        T(_("Last attempt: %1"), when(st.last_attempt)),
        T(_("Last error: %1"), st.last_error or _("none")),
        T(_("Statistics: last synced %1 (%2)"),
            when(st.stats_last_success or st.last_success), onOff(Plugin.syncStats())),
        T(_("Highlights: %1. Book status, collections and history: %2. Last synced %3"),
            onOff(Plugin.syncHighlights()), onOff(Plugin.syncBooks()), when(st.ann_last_success)),
    }
    local wok, warning = pcall(Plugin.exportOnClosingWarning)
    if wok and warning then table.insert(overview, warning) end
    if #problems == 0 then
        table.insert(overview, _("Problems since KOReader started: none"))
    end
    section(_("Overview"), overview)
    if #problems > 0 then
        local items = {}
        for __, p in ipairs(problems) do table.insert(items, "• " .. p) end
        section(_("Problems since KOReader started (often from a KOReader or ZenOS update)"), items)
    end
    section(_("Server"), {
        T(_("Server: %1"), self:serverText()),
        T(_("Settings folder: %1"), Plugin.settingsRoot()),
        T(_("Statistics and highlights folder: %1"), Plugin.serverLocation() or Plugin.serverProblem() or "?"),
        T(_("Devices seen: %1"), st.devices or "?"),
        T(_("This device's ID: %1"), d.device_id or _("not yet created")),
    })
    section(_("Statistics"), {
        sentReceived(st.uploaded_events, st.imported_events),
        T(_("Entries published or received in total: %1"), counts.exported or "?"),
        files(counts.seen, counts.bad),
    })
    section(_("Highlights and bookmarks"), {
        T(_("%1 in %2 books"), a.annotations or "?", a.books or "?"),
        sentReceived(st.ann_uploaded, st.ann_imported),
        T(_("Changes waiting to be sent: %1"), a.outbox or "?"),
        T(_("Books to update when opened: %1"), a.pending or "?"),
        T(_("Books with removals waiting for you: %1"), a.held or "?"),
        T(_("Reading history read: %1"), when(d.ann_scanned)),
        files(counts.ann_seen, counts.ann_bad),
    })
    section(_("Book status and details"), {
        T(_("Books: %1"), b.books or "?"),
        sentReceived(st.book_uploaded, st.book_imported),
        T(_("Changes waiting to be sent: %1"), b.outbox or "?"),
        T(_("Books to update on this device: %1"), b.write or "?"),
        files(counts.book_seen, counts.book_bad),
    })
    section(_("Book versions"), {
        T(_("Book files known: %1, read on this device: %2"), id.files or "?", id.scanned or "?"),
        T(_("Books known in more than one version: %1"), id.versions or "?"),
        T(_("Books with different editions under one ID: %1"), id.editions or "?"),
        T(_("Book IDs shared by unrelated books (not joined): %1"), id.held or "?"),
        sentReceived(st.id_uploaded, st.id_imported),
        T(_("Facts waiting to be sent: %1"), id.outbox or "?"),
        files(counts.id_seen, counts.id_bad),
    })
    local TextViewer = require("ui/widget/textviewer")
    local viewer
    viewer = TextViewer:new{
        title = _("Concordance status"),
        text = table.concat(lines, "\n"),
        justified = false,
        buttons_table = {{
            {
                text = _("Sync now"),
                enabled = Plugin.syncStats() or Plugin.syncReading(),
                callback = function()
                    UIManager:close(viewer)
                    self.trigger("manual", { stats = true, ann = true }, true)
                end,
            },
            { text = _("Close"), callback = function() UIManager:close(viewer) end },
        }},
    }
    UIManager:show(viewer)
end

local function ago(t)
    t = tonumber(t)
    if not t then return nil end
    local d = os.time() - t
    if d < 90 then return _("just now") end
    if d < 90 * 60 then return T(_("%1 min ago"), math.floor(d / 60)) end
    if d < 36 * 3600 then return T(_("%1 h ago"), math.floor(d / 3600)) end
    return T(_("%1 days ago"), math.floor(d / 86400))
end

--- The Status row's text: when it last synced, or what's wrong.
function Concordance:statusSummary()
    if not Plugin.server() then
        return Plugin.settings().server and _("Status: server not found") or _("Status: no server")
    end
    if not (Plugin.syncStats() or Plugin.syncReading()) then return _("Status: nothing to sync") end
    local ok, engine = pcall(Plugin.engine)
    if ok and engine and engine.running then return _("Status: syncing…") end
    local st = Plugin.deviceState().status or {}
    if st.last_error and (st.last_attempt or 0) > (st.last_success or 0) then return _("Status: sync failed") end
    local last = ago(st.last_success)
    return last and T(_("Status: synced %1"), last) or _("Status: not synced yet")
end

--- Set up… (the wizard's Concordance steps), then the Dropbox and WebDAV
-- servers from Cloud storage to choose one, then the folder.
function Concordance:serverMenu()
    local items = {{
        text = _("Set up…"),
        help_text = _("Choose the server, the folder on it and what to sync, step by step, checking the server answers."),
        callback = function(touchmenu_instance)
            if touchmenu_instance then touchmenu_instance:closeMenu() end
            Quickstart.run({ from_menu = true })
        end,
        separator = true,
    }}
    for _i, server in ipairs(Plugin.servers()) do
        table.insert(items, {
            text = T("%1 (%2)", Plugin.serverLabel(server), Plugin.TYPES[server.type] or server.type),
            -- Never a Dropbox server's address: its app key and secret.
            help_text = server.type == "webdav" and server.address
                and require("concordance/sync/webdav").redact(server.address) or nil,
            radio = true,
            checked_func = function()
                local current = Plugin.server()
                return current ~= nil and Plugin.isChosen(server, Plugin.serverChoice(current))
            end,
            callback = function()
                Plugin.settings().server = Plugin.serverChoice(server)
                Plugin.saveSettings()
            end,
        })
    end
    if #items == 1 then -- only Set up…
        table.insert(items, {
            text = _("No Dropbox or WebDAV servers in Cloud storage"),
            enabled = false,
            help_text = _("Add a server in Cloud storage (file browser → Cloud storage) first."),
        })
    end
    items[#items].separator = true
    table.insert(items, {
        text_func = function() return T(_("Folder on server: %1"), Plugin.root()) end,
        help_text = _([[Settings are synced in its Files folder, statistics, highlights and book data in its Reading folder. Use the same server and folder on every device.]]),
        keep_menu_open = true,
        callback = function(touchmenu_instance) self:editRoot(touchmenu_instance) end,
    })
    return items
end

function Concordance:editRoot(touchmenu_instance)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = _("Folder on the server"),
        input = Plugin.root(),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    local root = dialog:getInputText():gsub("^%s+", ""):gsub("%s+$", "")
                    Plugin.settings().root = root ~= "" and root or nil
                    Plugin.saveSettings()
                    UIManager:close(dialog)
                    if touchmenu_instance then touchmenu_instance:updateItems() end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local function heldCount()
    if not Plugin.syncHighlights() then return 0 end -- asked about once they're on again
    local ok, n = pcall(function() return #Plugin.annStore():held() end)
    return ok and n or 0
end

function Concordance:showSettingsLog(p)
    local file = io.open(p.log, "r")
    local log = file and file:read("*a")
    if file then file:close() end
    local apply = io.open(p.apply_log, "r")
    if apply then
        log = (log or "") .. "\n" .. apply:read("*a")
        apply:close()
    end
    self:showLog(_("Settings sync log"), log or _("No settings sync has run yet."))
end

--- What to sync: four switches, each for every sync, automatic or not.
function Concordance:whatToSyncMenu()
    local s = Plugin.settings()
    local function set(key, value)
        s[key] = value
        Plugin.saveSettings()
    end
    return {
        {
            text_func = function()
                if Plugin.statsPluginOff() then return _("Reading statistics (off in KOReader)") end
                return _("Reading statistics")
            end,
            help_text_func = function()
                local text = _([[Time read per page, from KOReader's Reading statistics plugin.]])
                if Plugin.statsPluginOff() then
                    text = text .. "\n\n" .. _([[Reading statistics is turned off in KOReader, so statistics won't be synced until it's on.]])
                end
                return text
            end,
            checked_func = Plugin.syncStats,
            callback = function()
                if Plugin.syncStats() then set("auto_stats", false) else set("auto_stats", nil) end
            end,
        },
        {
            text = _("Highlights, notes and bookmarks"),
            help_text = _([[Highlights, notes and page bookmarks, for books with the same text on each device. Changes from other devices are written into books right after a sync, including books that aren't open (if they've been opened on this device before). Notes are stored on the server as plain text.

Turn off KOReader's "Export annotations on book closing" (in the reader's Bookmarks settings): the import that goes with it deletes highlights that aren't in the exported file.]]),
            checked_func = Plugin.syncHighlights,
            callback = function()
                local books = Plugin.syncBooks()
                if Plugin.syncHighlights() then set("auto_annotations", false) else set("auto_annotations", nil) end
                -- Book data keeps its own state when this changes.
                if s.sync_books == nil and Plugin.syncBooks() ~= books then set("sync_books", books) end
            end,
        },
        {
            text = _("Book status, collections and history"),
            help_text_func = function()
                local text = _([[Book status (reading, on hold, finished), rating, review, custom metadata (title, authors, series…), the handmade table of contents and hidden flows, collections and favorites, the reading history (a book read on another device goes into this device's history at the time it was read; books removed from the history aren't removed elsewhere), and how far through each book you are (the percentage the file browser shows). The place in the book itself is left to KOReader's Progress sync.]])
                if package.loaded["athenaeum/library"] then
                    text = text .. "\n\n" .. _([[Athenæum uses it to show what you've read on cloud books.]])
                end
                return text
            end,
            checked_func = Plugin.syncBooks,
            callback = function() set("sync_books", not Plugin.syncBooks()) end,
        },
    }
end

--- The "What to sync" row's text: what's on.
function Concordance:whatToSyncText()
    local on = {}
    if Plugin.syncStats() then table.insert(on, _("statistics")) end
    if Plugin.syncHighlights() then table.insert(on, _("highlights")) end
    if Plugin.syncBooks() then table.insert(on, _("books")) end
    if #on == 0 then return _("What to sync: nothing") end
    if #on == 3 then
        return _("What to sync: all")
    end
    return T(_("What to sync: %1"), table.concat(on, ", "))
end

--- Tools → Concordance: the server, what's synced, how it's doing (Sync
-- now is on the Status page: syncs run on their own), what's waiting for
-- you, then settings sync and the rest.
function Concordance:menuItems()
    local p = settingsPaths()
    local items = {
        {
            text_func = function() return T(_("Server: %1"), self:serverText()) end,
            help_text = _([[A Dropbox or WebDAV server set up in Cloud storage, which has its address and login, and the folder on it. Everything Concordance syncs goes there. A WebDAV server is kept by its address and username (not the password), so use the same ones on every device; a Dropbox server is kept by its name in Cloud storage, so give it the same name on every device.]]),
            sub_item_table_func = function() return self:serverMenu() end,
            separator = true,
        },
        {
            text_func = function() return self:whatToSyncText() end,
            help_text = _([[What Concordance keeps the same on your devices. Each applies to every sync, automatic or not. Automatic syncs run when a book is opened or closed, on wake-up, when the network connects and when KOReader starts.]]),
            sub_item_table_func = function() return self:whatToSyncMenu() end,
            separator = true,
        },
        {
            text_func = function() return self:statusSummary() end,
            help_text = _([[Last syncs and errors, problems since KOReader started, the server and folders, devices seen, and what was sent and received. Sync now is there, for when you don't want to wait for the automatic syncs.]]),
            keep_menu_open = true,
            callback = function() self:showStatus() end,
        },
    }
    -- Only when there's something to decide.
    local held = heldCount()
    if held > 0 then
        table.insert(items, {
            text = T(_("Removed highlights waiting for you: %1"), held),
            help_text = _([[When many highlights and bookmarks of a book disappear at once (for example, its settings were reset), they're not removed on the other devices until you decide.]]),
            callback = function(touchmenu_instance)
                if touchmenu_instance then touchmenu_instance:closeMenu() end
                Plugin.annSync():askHeld()
            end,
        })
    end
    items[#items].separator = true

    local settings_sync = {
        {
            text = _("Sync now"),
            callback = function(touchmenu_instance)
                if touchmenu_instance then touchmenu_instance:closeMenu() end
                self:syncSettings()
            end,
        },
        {
            text = _("Preview changes"),
            help_text = _("Shows what a sync would change, without changing anything."),
            callback = function(touchmenu_instance)
                if touchmenu_instance then touchmenu_instance:closeMenu() end
                self:syncSettings(true)
            end,
        },
        {
            text = _("Log"),
            help_text = _("The last settings sync, and putting pulled settings in place."),
            keep_menu_open = true,
            callback = function() self:showSettingsLog(p) end,
        },
    }
    if SettingsEngine.listEmpty(p) then
        local start
        start = {
            text = _("Start a list of what to sync…"),
            help_text = _([[settings/concordance/sync.txt lists what settings sync keeps the same. This device has none yet: start one with KOReader's gestures and style tweaks, and ZenOS's and Athenæum's settings if they're here. Edit it later to add more (see Concordance's SETTINGS.md).

If your other devices already sync settings, use Sync now instead: it fetches their list.]]),
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                UIManager:show(ConfirmBox:new{
                    text = T(_("Start settings/concordance/sync.txt with this?\n\n%1\nIf your other devices already sync settings, cancel and use Sync now: it fetches their list."),
                        (SettingsEngine.starterList(p):gsub("#[^\n]*\n", ""))),
                    ok_text = _("Start it"),
                    ok_callback = function()
                        local ok, err = SettingsEngine.writeStarterList(p)
                        if ok then
                            notify(_("Started. Settings sync → Preview changes shows what a sync would do."))
                            -- There's a list now: the open menu shows this table.
                            for i, it in ipairs(settings_sync) do
                                if it == start then table.remove(settings_sync, i) break end
                            end
                        else
                            notify(T(_("Couldn't write sync.txt: %1"), tostring(err)))
                        end
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                })
            end,
        }
        table.insert(settings_sync, 1, start)
    end
    if SettingsEngine.isPending(p) then
        table.insert(settings_sync, {
            text = _("Discard pulled settings waiting for a restart"),
            help_text = _("Keeps this device's settings for now. Nothing changes on the server, and the next settings sync pulls the server's settings again."),
            callback = function(touchmenu_instance)
                if settings_running then
                    notify(_("Settings are syncing already."))
                    return
                end
                local ok, err = SettingsEngine.discardPending(p)
                if ok then
                    notify(_("Discarded. This device's settings stay as they are, and nothing changed on the server. The next settings sync pulls the server's settings again."))
                else
                    notify(T(_("Couldn't discard them: %1"), tostring(err)))
                end
                if touchmenu_instance then touchmenu_instance:closeMenu() end
            end,
        })
    end

    local more = {
        {
            text = _("Turn on Wi-Fi for automatic syncs"),
            help_text = _([[When off (the default), automatic syncs are skipped while offline. When on, they turn on Wi-Fi as set in KOReader's network settings. Syncs from the menu always offer to connect.]]),
            checked_func = function() return Plugin.settings().allow_wifi end,
            callback = function()
                local s = Plugin.settings()
                s.allow_wifi = not s.allow_wifi
                Plugin.saveSettings()
            end,
        },
        {
            text = _("Troubleshooting"),
            sub_item_table = {
                {
                    text = _("Rebuild from server"),
                    help_text = _("Downloads and merges every device's statistics and highlights again. Nothing is deleted."),
                    keep_menu_open = true,
                    callback = function()
                        UIManager:show(ConfirmBox:new{
                            text = _("Download and merge every device's statistics and highlights again?\n\nNothing is deleted. Use this if statistics are missing on this device."),
                            ok_text = _("Rebuild"),
                            ok_callback = function()
                                Plugin.rebuild()
                                self.trigger("rebuild", { stats = true, ann = true }, true)
                            end,
                        })
                    end,
                },
                {
                    text = _("Reset device ID"),
                    keep_menu_open = true,
                    callback = function()
                        UIManager:show(ConfirmBox:new{
                            text = _("Give this device a new ID?\n\nDo this on a device restored from a backup of another device, or copied from one, so the two don't share an ID."),
                            ok_text = _("Reset"),
                            ok_callback = function()
                                local id = Plugin.resetDeviceId()
                                notify(T(_("New device ID: %1"), id))
                            end,
                        })
                    end,
                },
            },
        },
    }

    table.insert(items, {
        text_func = function()
            return SettingsEngine.isPending(p) and _("Settings sync (restart to finish)") or _("Settings sync")
        end,
        help_text = _([[Settings, plugins, patches, dictionaries, fonts and anything else in KOReader's folder that settings/concordance/sync.txt lists. Only when you ask. Pulled settings are put in place at the next start.]]),
        sub_item_table = settings_sync,
    })
    table.insert(items, {
        text = _("More"),
        help_text = _("Wi-Fi for automatic syncs, and troubleshooting."),
        sub_item_table = more,
    })
    table.insert(items, Updater.menuEntry(self))
    return items
end

function Concordance:addToMainMenu(menu_items)
    menu_items.concordance = {
        text = _("Concordance"),
        sorting_hint = "tools",
        sub_item_table_func = function() return self:menuItems() end,
    }
end

return Concordance
