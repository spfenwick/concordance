--[[--
Connects the statistics, annotations and book data sync engine to KOReader: settings,
the server, subprocesses, the network state and the running statistics
plugin. Also the settings and the server choice settings sync shares.

One controller per KOReader process (plugins are instantiated again for
every FileManager and ReaderUI, but package.loaded keeps this module), so a
sync carries on when the reader closes and the file browser opens.
--]]

local DataStorage = require("datastorage")
local Device = require("device")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local ffiutil = require("ffi/util")
local logger = require("logger")
local Problems = require("concordance/problems")

local AnnStore = require("concordance/ann/store")
local AnnSync = require("concordance/ann/sync")
local BookStore = require("concordance/book/store")
local BookSync = require("concordance/book/sync")
local CollSync = require("concordance/book/coll")
local HistSync = require("concordance/book/hist")
local Engine = require("concordance/sync/engine")
local IdScan = require("concordance/id/scan")
local Identity = require("concordance/identity")
local IdStore = require("concordance/id/store")
local Store = require("concordance/stats/store")

local Plugin = {}

-- The gap between the steps of a sync. Not nextTick: UIManager runs every
-- task that comes due, including those the tasks themselves schedule with
-- no delay, before it looks at input again, so a chain of nextTick steps
-- holds the screen until the whole chain is done. A step scheduled a
-- little later lets the input in between: it isn't due yet when the loop
-- checks the tasks again after repainting, so the loop goes on to input.
-- (The gap counts from the end of the step, so it needs to outlast that
-- repaint, not the step.)
local STEP_GAP = 0.05

local function schedule(delay, fn)
    UIManager:scheduleIn(math.max(delay, STEP_GAP), fn)
end

-- Settings live in KOReader's settings folder, in settings/concordance/:
--
--   settings.lua    the same on every device (fine to sync between devices
--                   with Concordance's own settings sync): server (a Cloud
--                   storage server, no credentials: WebDAV as {type,
--                   address, username, name}, matched by address and
--                   username; Dropbox as {type, name}; see
--                   Plugin.serverChoice), root,
--                   auto_stats, auto_annotations and sync_books (what to
--                   sync: see Plugin.syncStats),
--                   allow_wifi, time_limit
--   device.lua      this device's own: device_id, status, ann_scanned
--   state.sqlite3   what was sent and received, merged annotations and book data
Plugin.DIR = "concordance"
Plugin.SHARED_FILE = Plugin.DIR .. "/settings.lua"
Plugin.DEVICE_FILE = Plugin.DIR .. "/device.lua"
Plugin.STATE_FILE = Plugin.DIR .. "/state.sqlite3"

--- Folder on the server when none is set. Settings sync uses its Files/
-- subfolder; statistics, highlights and book data its Reading/ subfolder.
Plugin.DEFAULT_ROOT = "/KOReader"
Plugin.SETTINGS_DIR = "Files"
Plugin.STATS_DIR = "Reading"

--- Makes settings/concordance/ if it isn't there; returns the settings folder.
function Plugin.ensureDir()
    local dir = DataStorage:getSettingsDir()
    local lfs = require("libs/libkoreader-lfs")
    if lfs.attributes(dir .. "/" .. Plugin.DIR, "mode") ~= "directory" then
        lfs.mkdir(dir .. "/" .. Plugin.DIR)
    end
    return dir
end

local files -- { shared = LuaSettings, device = LuaSettings }, opened on first use

local function openFiles()
    if files then return files end
    local LuaSettings = require("luasettings")
    local dir = Plugin.ensureDir()
    files = {
        shared = LuaSettings:open(dir .. "/" .. Plugin.SHARED_FILE),
        device = LuaSettings:open(dir .. "/" .. Plugin.DEVICE_FILE),
    }
    return files
end

--- Forgets the open settings files (in tests).
function Plugin.reload()
    files = nil
end

--- Settings shared by all devices (a live table; call saveSettings after changing it).
function Plugin.settings()
    return openFiles().shared.data
end

function Plugin.saveSettings()
    openFiles().shared:flush()
end

--- This device's own state (a live table; call saveDeviceState after changing it).
function Plugin.deviceState()
    return openFiles().device.data
end

function Plugin.saveDeviceState()
    openFiles().device:flush()
end

--- Automatic syncs of statistics, and of highlights and bookmarks: each on
-- unless turned off.
-- What to sync (Tools → Concordance → What to sync). Each is on unless
-- false, and applies to every sync, automatic or not. The keys keep their
-- old names (auto_stats, auto_annotations: from when they only covered
-- automatic syncs). sync_books unset follows auto_annotations, as book
-- data synced with highlights before it had a switch of its own.
function Plugin.syncStats() return Plugin.settings().auto_stats ~= false end
function Plugin.syncHighlights() return Plugin.settings().auto_annotations ~= false end
function Plugin.syncBooks()
    local v = Plugin.settings().sync_books
    if v == nil then return Plugin.syncHighlights() end
    return v == true
end

--- Highlights or book data: the reading data side of a sync (opts.ann).
function Plugin.syncReading() return Plugin.syncHighlights() or Plugin.syncBooks() end
-- Older names.
Plugin.autoStats, Plugin.autoAnnotations = Plugin.syncStats, Plugin.syncReading

--- With highlights synced, KOReader's "Export annotations on book closing"
-- on is a risk: the import that goes with it deletes highlights that aren't
-- in the exported file, such as ones just synced from another device.
-- Returns the warning, or nil.
function Plugin.exportOnClosingWarning()
    if not Plugin.syncHighlights() then return nil end
    if not (G_reader_settings and G_reader_settings:isTrue("annotations_export_on_closing")) then return nil end
    local _ = require("concordance/util").gettext
    return _([[KOReader's "Export annotations on book closing" is on (reader menu → Bookmarks → Bookmark settings). The import that goes with it deletes highlights that aren't in the exported file, which can include highlights Concordance synced from your other devices. Turn it off to keep them.]])
end

--- Whether KOReader's Reading statistics plugin is off (then statistics
-- aren't synced, whatever "What to sync" says).
function Plugin.statsPluginOff()
    local disabled = G_reader_settings and G_reader_settings:readSetting("plugins_disabled")
    if type(disabled) == "table" and disabled.statistics then return true end
    local st = G_reader_settings and G_reader_settings:readSetting("statistics")
    return type(st) == "table" and st.is_enabled == false
end

local function randomId()
    local f = io.open("/dev/urandom", "rb")
    local bytes = f and f:read(8)
    if f then f:close() end
    if not bytes or #bytes < 8 then
        math.randomseed(os.time() + math.floor(os.clock() * 1e6))
        bytes = ""
        for _ = 1, 8 do bytes = bytes .. string.char(math.random(0, 255)) end
    end
    return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

function Plugin.deviceId()
    local d = Plugin.deviceState()
    if not d.device_id then
        d.device_id = randomId()
        Plugin.saveDeviceState()
        logger.info("Concordance: new device ID", d.device_id)
    end
    return d.device_id
end

--- This device's name: the "Device hostname" set in KOReader's progress sync
-- plugin, so it reads the same in both, else the device model. Read from
-- that plugin's settings file each time, so a change shows at the next sync.
function Plugin.deviceName()
    local ok, host = pcall(function()
        local s = require("luasettings"):open(DataStorage:getSettingsDir() .. "/kosync.lua"):readSetting("settings")
        return type(s) == "table" and s.kosync_hostname or nil
    end)
    if ok and type(host) == "string" then
        host = host:gsub("^%s+", ""):gsub("%s+$", "")
        if host ~= "" then return host:sub(1, 64) end
    end
    return Device.model
end

-- This plugin's folder (…/plugins/concordance.koplugin), from this file's path.
local function ownDir()
    local src = debug.getinfo(1, "S").source
    return type(src) == "string" and src:match("^@(.+)/concordance/plugin%.lua$") or nil
end

local function metaVersion(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local text = f:read("*a")
    f:close()
    return text and text:match('version%s*=%s*"([%w%.%-%+]+)"')
end

--- Versions of Concordance and Athenaeum (when installed and not turned
-- off) on this device, read from their _meta.lua, for meta.json.
-- Also KOReader's own version (its short form, such as "2025.10-58") and
-- ZenOS's, when installed and not turned off. plugins_dir: where to look for
-- the other plugins (tests); by default the folder Concordance is in.
--
-- ZenOS's folders: zenos.koplugin from its releases, zen_ui.koplugin from
-- before it was renamed (its plugin name then is zen_ui), and its source
-- folder's name.
local ZENOS_DIRS = { { "zenos.koplugin", "zenos" }, { "zen_ui.koplugin", "zen_ui" }, { "zen-os.koplugin", "zenos" } }

function Plugin.pluginVersions(plugins_dir)
    local own = ownDir()
    if not own then return nil end
    local dir = plugins_dir or own:match("^(.*)/[^/]+$") or "."
    local out = {}
    out.concordance = metaVersion(own .. "/_meta.lua")
    local disabled = G_reader_settings and G_reader_settings:readSetting("plugins_disabled")
    disabled = type(disabled) == "table" and disabled or {}
    if not disabled.athenaeum then
        out.athenaeum = metaVersion(dir .. "/athenaeum.koplugin/_meta.lua")
    end
    for _, z in ipairs(ZENOS_DIRS) do
        local v = not disabled[z[2]] and metaVersion(dir .. "/" .. z[1] .. "/_meta.lua")
        if v then out.zenos = v break end
    end
    local ok, short = pcall(function() return require("version"):getShortVersion() end)
    if ok and type(short) == "string" and short ~= "" and short ~= "unknown" then out.koreader = short end
    return out
end

function Plugin.resetDeviceId()
    Plugin.deviceState().device_id = nil
    return Plugin.deviceId()
end

--- Server types Concordance can use (Dropbox and WebDAV), for everything it
-- syncs.
Plugin.TYPES = require("concordance/settings/remote").TYPES

--- The Dropbox and WebDAV servers set up in Cloud storage (with their credentials).
function Plugin.servers()
    local LuaSettings = require("luasettings")
    local ok, cs = pcall(LuaSettings.open, LuaSettings, DataStorage:getSettingsDir() .. "/cloudstorage.lua")
    local servers = {}
    local list = ok and cs and (cs.readSetting and cs:readSetting("cs_servers") or cs.data and cs.data.cs_servers)
    for _, server in ipairs(type(list) == "table" and list or {}) do
        if Plugin.TYPES[server.type] then table.insert(servers, server) end
    end
    return servers
end

--- An address as compared and saved: trimmed, without trailing slashes or
-- the login it may hold, its scheme and host in lower case. Nil for one
-- that isn't a string.
function Plugin.normalAddress(address)
    if type(address) ~= "string" then return nil end
    local a = address:gsub("^%s+", ""):gsub("%s+$", ""):gsub("/+$", "")
    a = require("concordance/sync/webdav").redact(a)
    local scheme, host, rest = a:match("^(%a[%w+.-]*://)([^/]*)(.*)$")
    if scheme then a = scheme:lower() .. host:lower() .. rest end
    return a
end

-- The username of a WebDAV server or a saved choice: its own, else the one
-- in its address (https://user:password@…), as the transport logs in.
local function usernameOf(server)
    if server.username and server.username ~= "" then return server.username end
    if type(server.address) ~= "string" then return nil end
    local address = server.address:gsub("^%s+", "")
    local _, user = require("concordance/sync/webdav").splitLogin(address)
    return user or server.username
end

--- What's saved for a chosen Cloud storage server (no credentials). A
-- WebDAV server is kept by its address and username, the same on every
-- device that uses it; its name is only for showing and for
-- Plugin.movedServer. A Dropbox server, whose address is the app's key and
-- not a place, is kept by its name.
function Plugin.serverChoice(server)
    if server.type == "webdav" then
        return { type = "webdav", name = server.name,
                 address = Plugin.normalAddress(server.address), username = usernameOf(server) }
    end
    return { type = server.type, name = server.name }
end

--- Whether a Cloud storage server is the chosen one (a saved choice). A
-- choice saved before addresses were kept ({ name, type }) is matched by
-- name, until Plugin.completeServerChoice fills it in.
function Plugin.isChosen(server, chosen)
    if type(chosen) ~= "table" then return false end
    if chosen.type ~= nil and server.type ~= chosen.type then return false end
    if chosen.address then
        -- Normalized again: earlier versions kept a login in the address.
        return Plugin.normalAddress(server.address) == Plugin.normalAddress(chosen.address)
            and (usernameOf(server) or "") == (usernameOf(chosen) or "")
    end
    return server.name == chosen.name
end

--- The Cloud storage server Concordance uses: the one chosen (see
-- Plugin.isChosen). With none chosen, none: nothing syncs until one is
-- (the setup wizard, or Tools → Concordance → Server). Returns server, or
-- nil and why.
function Plugin.server()
    local servers = Plugin.servers()
    local chosen = Plugin.settings().server
    if chosen then
        for _, server in ipairs(servers) do
            if Plugin.isChosen(server, chosen) then return server end
        end
        -- Not another server instead: it could be a different place
        -- (Plugin.movedServer offers one, to ask about).
        if chosen.address then
            local WebDav = require("concordance/sync/webdav")
            return nil, string.format("no server in Cloud storage has the address %s and username \"%s\"",
                WebDav.redact(chosen.address), tostring(chosen.username or ""))
        end
        return nil, string.format("server \"%s\" not found in Cloud storage", tostring(chosen.name))
    end
    if not servers[1] then return nil, "no Dropbox or WebDAV server in Cloud storage" end
    return nil, "no server chosen: Tools → Concordance → Server"
end

--- When the chosen WebDAV server's address (or username) isn't in Cloud
-- storage but exactly one WebDAV server there has its name: that server,
-- to ask whether it's the same one, moved. Never used without asking.
function Plugin.movedServer()
    local chosen = Plugin.settings().server
    if type(chosen) ~= "table" or not chosen.address or Plugin.server() then return nil end
    local found
    for _, server in ipairs(Plugin.servers()) do
        if server.type == chosen.type and server.name == chosen.name then
            if found then return nil end
            found = server
        end
    end
    return found
end

--- A WebDAV server chosen before addresses were kept ({ name, type }):
-- fills in the address and username of the server it names, so it's kept
-- by those from now on. Every device using the same server writes the same
-- values, so settings sync sees no conflict. A choice an earlier version
-- saved with a login in its address is saved again without it: settings
-- sync would send the password. Returns true if it changed anything. Only in KOReader's own process, not in a sync's subprocess.
function Plugin.completeServerChoice()
    local chosen = Plugin.settings().server
    if type(chosen) ~= "table" then return false end
    if chosen.address then
        local clean = Plugin.serverChoice(chosen)
        if chosen.type ~= "webdav" or clean.address == chosen.address then return false end
        Plugin.settings().server = clean
        Plugin.saveSettings()
        return true
    end
    local server = Plugin.server()
    if not server or server.type ~= "webdav" then return false end
    Plugin.settings().server = Plugin.serverChoice(server)
    Plugin.saveSettings()
    return true
end

--- The server for statistics and annotations: Dropbox or WebDAV (the
-- chosen one, as for settings sync).
function Plugin.statsServer()
    local server, why = Plugin.server()
    if not server then return nil, why end
    if server.type ~= "webdav" and server.type ~= "dropbox" then
        return nil, "statistics and highlights need a Dropbox or WebDAV server (not "
            .. tostring(Plugin.TYPES[server.type] or server.type) .. ")"
    end
    return server
end

--- A server as shown: its name in Cloud storage, else a WebDAV server's
-- address (without any user:password@), else its type. Never a Dropbox
-- server's address: that's its app key and secret.
function Plugin.serverLabel(server)
    if type(server) ~= "table" then return "?" end
    if type(server.name) == "string" and server.name ~= "" then return server.name end
    if server.type ~= "dropbox" and type(server.address) == "string" and server.address ~= "" then
        return require("concordance/sync/webdav").redact(server.address)
    end
    return Plugin.TYPES[server.type] or tostring(server.type or "?")
end

--- The folder on the server, as set ("/KOReader" by default).
function Plugin.root()
    local root = Plugin.settings().root
    return (root and root ~= "") and root or Plugin.DEFAULT_ROOT
end

local function join(a, b) return require("concordance/sync/webdav").join(a, b) end

--- Settings sync's folder: <root>/Files.
function Plugin.settingsRoot()
    return "/" .. join(Plugin.root(), Plugin.SETTINGS_DIR)
end

--- The folder for statistics and annotations, for the transport: relative
-- to a WebDAV server's address, or to the Dropbox root (or app folder).
-- <root>/Reading (or `dir`).
function Plugin.remoteRoot(dir)
    return join(Plugin.root(), dir or Plugin.STATS_DIR)
end

--- Where statistics and annotations sync to, for showing and for noticing
-- a change: a WebDAV server's address (without any user:password@) and the
-- folder; for Dropbox, dropbox://<its name in Cloud storage>/<folder>/
-- (never its address, which is its app key and secret). Nil without a
-- server.
function Plugin.serverLocation(server, dir)
    server = server or Plugin.statsServer()
    if not server then return nil end
    local root = Plugin.remoteRoot(dir)
    local folder = "/" .. (root ~= "" and root .. "/" or "")
    if server.type == "dropbox" then
        return "dropbox://" .. tostring(server.name or "") .. folder
    end
    if not server.address then return nil end
    local WebDav = require("concordance/sync/webdav")
    return WebDav.redact(server.address):gsub("/+$", "") .. folder
end

function Plugin.serverProblem()
    local server, why = Plugin.statsServer()
    if not server then return why end
    if server.type == "dropbox" then
        if not server.password or server.password == "" then return "the Dropbox server has no login: sign in again in Cloud storage" end
    elseif not server.address or server.address == "" then
        return "the WebDAV server has no address"
    end
end

--- The transport for statistics and annotations (sync/webdav.lua or
-- sync/dropbox.lua), for server, rooted at the folder. opts: http
-- (socket.http's request{}), logger, random (WebDAV's temporary names).
function Plugin.makeTransport(server, opts)
    if server.type == "dropbox" then
        return require("concordance/sync/dropbox").new{
            server = server, http = opts.http, logger = opts.logger,
            root = Plugin.remoteRoot(),
            base64 = function(s) return require("ffi/sha2").bin_to_base64(s) end,
            sleep = function(seconds)
                local ok, socket = pcall(require, "socket")
                if ok and socket.sleep then socket.sleep(seconds) end
            end,
        }
    end
    return require("concordance/sync/webdav").new{
        http = opts.http, logger = opts.logger,
        address = server.address, username = server.username, password = server.password,
        root = Plugin.remoteRoot(),
        random = opts.random,
    }
end

local function statsPlugin()
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    local ui = ok and ReaderUI.instance
    return ui and ui.statistics
end

local function paths()
    local work = DataStorage:getDataDir() .. "/cache/concordance"
    return {
        stats = DataStorage:getSettingsDir() .. "/statistics.sqlite3",
        state = Plugin.ensureDir() .. "/" .. Plugin.STATE_FILE,
        work = work,
        tmp = work .. "/incoming",
    }
end

local function makeStore()
    local p = paths()
    return Store.new{ sq3 = require("lua-ljsqlite3/init"), stats_path = p.stats, state_path = p.state, logger = logger,
        -- The open book's statistics rows are KOReader's: never removed.
        open_md5 = function()
            local ok, ReaderUI = pcall(require, "apps/reader/readerui")
            local ui = ok and ReaderUI.instance
            return ui and ui.doc_settings and ui.doc_settings:readSetting("partial_md5_checksum")
        end,
    }
end
Plugin.makeStore = makeStore

local ann_store, ann_sync

function Plugin.annStore()
    if not ann_store then
        ann_store = AnnStore.new{ sq3 = require("lua-ljsqlite3/init"), state_path = paths().state }
    end
    return ann_store
end

--- The reading history hasn't been read on this device yet (before the
-- first sync of annotations).
function Plugin.annotationsNeedScan()
    return not Plugin.deviceState().ann_scanned
end

-- ZenOS's incognito mode ----------------------------------------------------------------

-- Whether a ZenOS config table has incognito mode on.
local function incognitoIn(config)
    local features = type(config) == "table" and config.features
    return type(features) == "table" and features.incognito_mode == true
end

--- Whether ZenOS's incognito mode is on: books read then leave no trace
-- here (ZenOS doesn't save their settings, history or statistics), so
-- Concordance doesn't record the open book or write into closed ones
-- (ZenOS would drop the write) until it's off. ZenOS's plugin instances
-- share one config (its config/manager); the file browser's and the
-- reader's instances are asked too, in case that changes. On when any says so.
function Plugin.incognito()
    local Manager = package.loaded["config/manager"]
    if type(Manager) == "table" and type(Manager.get) == "function" then
        local ok, config = pcall(Manager.get)
        if ok and incognitoIn(config) then return true end
        if not ok then Plugin.reportIncognito("config/manager's get failed: " .. tostring(config)) end
    end
    for _, name in ipairs({ "apps/filemanager/filemanager", "apps/reader/readerui" }) do
        local mod = package.loaded[name]
        local inst = type(mod) == "table" and mod.instance
        local zen = type(inst) == "table" and (inst.zenos or inst.zen_ui)
        if type(zen) == "table" and incognitoIn(zen.config) then return true end
    end
    return false
end

--- Whether ZenOS is installed and turned on, from its plugin folder rather
-- than its modules (those are what may have moved). Read once.
local zenos_installed
function Plugin.zenosInstalled()
    if zenos_installed == nil then
        local ok, versions = pcall(Plugin.pluginVersions)
        zenos_installed = ok and type(versions) == "table" and versions.zenos ~= nil or false
    end
    return zenos_installed
end
--- Tests: say whether ZenOS is installed (nil: look again), and check again.
function Plugin._setZenosInstalled(v) zenos_installed = v end

--- ZenOS is installed but Concordance can't read its incognito setting:
-- incognito() would always say no, and books read in incognito mode would
-- be recorded and synced.
function Plugin.reportIncognito(why, from_check)
    logger.warn("Concordance: can't tell whether ZenOS's incognito mode is on:", why)
    Problems.report("zenos:incognito",
        "Concordance can't tell when ZenOS's incognito mode is on: books read in it may be synced: ZenOS has changed",
        why, from_check)
end

--- What's wrong with ZenOS's incognito setting as Concordance reads it, or
-- nil. ZenOS merges its defaults into its config, so incognito_mode is
-- always there (false when off).
function Plugin.incognitoProblem()
    local Manager = package.loaded["config/manager"]
    if type(Manager) ~= "table" or type(Manager.get) ~= "function" then
        return "config/manager isn't loaded"
    end
    local ok, config = pcall(Manager.get)
    if not ok then return "config/manager's get failed: " .. tostring(config) end
    if type(config) ~= "table" or type(config.features) ~= "table" then return "its config has no features" end
    if type(config.features.incognito_mode) ~= "boolean" then return "its config has no features.incognito_mode" end
    return nil
end

--- Checks, once per KOReader process and after ZenOS has started, what
-- Concordance relies on in ZenOS outside BookSources (BookSources is
-- feature-detected where it's used). Returns the number of problems.
local checked_zenos = false
function Plugin.checkZenOS()
    if checked_zenos then return 0 end
    checked_zenos = true
    if not Plugin.zenosInstalled() then return 0 end
    local why = Plugin.incognitoProblem()
    if not why then return 0 end
    Plugin.reportIncognito(why, true)
    return 1
end
function Plugin._resetZenOSCheck() checked_zenos = false end

--- The process-wide annotation sync (KOReader side).
function Plugin.annSync()
    if ann_sync then return ann_sync end
    ann_sync = AnnSync.new{
        store = Plugin.annStore(),
        getDeviceId = Plugin.deviceId,
        now = os.time,
        logger = logger,
        ui_manager = UIManager,
        incognito = Plugin.incognito,
        schedule = schedule,
        saveScanned = function(t)
            Plugin.deviceState().ann_scanned = t
            Plugin.saveDeviceState()
        end,
    }
    return ann_sync
end

local book_store, book_sync

function Plugin.bookStore()
    if not book_store then
        book_store = BookStore.new{ sq3 = require("lua-ljsqlite3/init"), state_path = paths().state }
    end
    return book_store
end

--- The process-wide book data sync (KOReader side): status, rating,
-- review, custom metadata, handmade table of contents. Synced with
-- highlights and bookmarks.
function Plugin.bookSync()
    if book_sync then return book_sync end
    book_sync = BookSync.new{
        store = Plugin.bookStore(),
        getDeviceId = Plugin.deviceId,
        now = os.time,
        logger = logger,
        ui_manager = UIManager,
        incognito = Plugin.incognito,
        schedule = schedule,
        -- Athenaeum's library files: books never opened here can have a
        -- sidecar too (see BookSync:refresh).
        library_files = function()
            local lib = Plugin.athenaeumLibrary()
            if not (lib and type(lib.localFiles) == "function") then return nil end
            if type(lib.isLoaded) == "function" and not lib.isLoaded() then return nil end
            return lib.localFiles()
        end,
    }
    return book_sync
end

local coll_sync

--- The process-wide collections and favorites sync (synced with book data).
--- ZenOS's book sources module, when ZenOS is installed.
local function zenSources()
    local BookSources = package.loaded["common/book_sources"]
    return type(BookSources) == "table" and BookSources or nil
end

--- No menu or dialog is open, so collections and the history can be
-- changed. ZenOS's Home is a page of its own over the file browser, not a
-- menu: it counts as idle too, or nothing would arrive while it's shown.
local function uiIdle()
    local BookSources = zenSources()
    if BookSources and type(BookSources.isHomeOnTop) == "function" then
        local ok, on_top = pcall(BookSources.isHomeOnTop)
        if ok and on_top == true then return true end
        if not ok then logger.warn("Concordance: asking ZenOS whether Home is shown failed:", on_top) end
    end
    return CollSync.uiIdle()
end
Plugin._uiIdle = uiIdle

function Plugin.collSync()
    if coll_sync then return coll_sync end
    coll_sync = CollSync.new{
        store = Plugin.bookStore(),
        getDeviceId = Plugin.deviceId,
        now = os.time,
        logger = logger,
        schedule = schedule,
        idle = uiIdle,
        saved_ids = function()
            local data = require("luasettings"):open(DataStorage:getSettingsDir() .. "/collection.lua").data
            local out = {}
            for name, c in pairs(data or {}) do
                out[name] = type(c) == "table" and type(c.settings) == "table" and c.settings.concordance_id or nil
            end
            return out
        end,
    }
    return coll_sync
end

local hist_sync

--- Athenaeum's library module, when it's running.
local function athenaeumLibrary()
    local lib = package.loaded["athenaeum/library"]
    return type(lib) == "table" and lib or nil
end
Plugin.athenaeumLibrary = athenaeumLibrary

--- Where Athenaeum has a book with one of these UUIDs (its file, or
-- its cloud entry), when Athenaeum is installed.
local function cloudPath(uuids)
    local Athenaeum = athenaeumLibrary()
    if type(Athenaeum) ~= "table" or type(Athenaeum.pathForUuids) ~= "function" then return nil end
    local ok, path = pcall(Athenaeum.pathForUuids, uuids)
    if not ok then logger.warn("Concordance: asking Athenaeum failed:", path) end
    return ok and path or nil
end

--- After books read elsewhere went into the history: the file browser, an
-- open History list and, under ZenOS, Home show the new order. Under ZenOS,
-- ZenOS is told first: that drops its "last read" index (which can't see a
-- book moved in the middle of the history), even with no file browser
-- open, and it redraws the file browser and Home itself (Home now if it's
-- shown, else when it's next shown).
local function refreshAfterHistory(paths)
    local BookSources = zenSources()
    local told_zenos = false
    if BookSources and type(BookSources.historyChanged) == "function" then
        local ok, err = pcall(BookSources.historyChanged, paths)
        if ok then told_zenos = true else logger.warn("Concordance: telling ZenOS about the history failed:", err) end
    end
    local FileManager = package.loaded["apps/filemanager/filemanager"]
    local fm = type(FileManager) == "table" and FileManager.instance
    if not fm then return end
    if fm.file_chooser and not told_zenos then
        if type(fm.file_chooser.refreshPath) == "function" then
            local ok, err = pcall(fm.file_chooser.refreshPath, fm.file_chooser)
            if not ok then
                logger.warn("Concordance: refreshing the file browser failed:", err)
                Problems.report("ui:refreshPath-failed", "Redrawing the file browser after a sync failed", err)
            end
        else
            Problems.report("check:FileChooser.refreshPath", "The file browser may not update after a sync: KOReader has changed",
                "FileChooser:refreshPath is missing")
        end
    end
    -- The History list builds its items once, when opened.
    local history = fm.history
    if type(history) == "table" and history.booklist_menu then
        if type(history.updateItemTable) == "function" then
            local ok, err = pcall(history.updateItemTable, history)
            if not ok then
                logger.warn("Concordance: refreshing the History list failed:", err)
                Problems.report("ui:history-failed", "Redrawing the open History list failed", err)
            end
        else
            Problems.report("check:FileManagerHistory.updateItemTable", "The open History list may not update after a sync: KOReader has changed",
                "FileManagerHistory:updateItemTable is missing")
        end
    end
end
Plugin._refreshAfterHistory = refreshAfterHistory -- for tests

--- The process-wide reading history sync (synced with book data).
function Plugin.histSync()
    if hist_sync then return hist_sync end
    hist_sync = HistSync.new{
        store = Plugin.bookStore(),
        finder = Plugin.collSync(),
        getDeviceId = Plugin.deviceId,
        now = os.time,
        logger = logger,
        schedule = schedule,
        uuids = function(md5s) return Plugin.idStore():uuids(md5s) end,
        resolve = cloudPath,
        refresh_ui = refreshAfterHistory,
        -- Athenaeum shows them in ZenOS until they're in the history.
        pending_changed = function() Identity.changed() end,
    }
    return hist_sync
end

local id_store

function Plugin.idStore()
    if not id_store then
        id_store = IdStore.new{ sq3 = require("lua-ljsqlite3/init"), state_path = paths().state }
    end
    return id_store
end

--- Lets KOReader's progress sync find a book's position under its other
-- versions (see concordance/id/progresshook.lua). Does nothing when the progress
-- sync plugin isn't enabled. Returns true if the hook is in place.
function Plugin.installProgressHook()
    local ok, Client = pcall(require, "KOSyncClient")
    if not ok or type(Client) ~= "table" then return false end -- progress sync not enabled
    if type(Client.get_progress) ~= "function" then
        logger.warn("Concordance: KOSyncClient.get_progress is missing, not finding other versions' positions")
        Problems.report("progress:signature", "Progress sync for other versions of a book is off: KOReader's progress sync has changed",
            "KOSyncClient.get_progress is missing")
        return false
    end
    return (require("concordance/id/progresshook").install(Client, {
        peers = function(md5) return Plugin.idStore():positionPeers(md5) end,
        schedule = function(fn) UIManager:nextTick(fn) end,
        logger = logger,
    }))
end

--- Keeps edits made in ZenOS's metadata editor in custom metadata, where
-- book data sync carries them, instead of in the EPUB (see
-- concordance/book/metadatahook.lua). Only while book data can sync (a Dropbox
-- or WebDAV server); does nothing without ZenOS. Returns true if the hook is in place.
function Plugin.installMetadataHook()
    local ok, Service = pcall(require, "modules/filebrowser/metadata/service")
    if not ok or type(Service) ~= "table" then
        -- No ZenOS, or (when it's installed) its metadata service moved:
        -- its edits would then go into the EPUB and sync as clears.
        if Plugin.zenosInstalled() then
            local why = ok and "modules/filebrowser/metadata/service isn't a module"
                or "modules/filebrowser/metadata/service can't be loaded"
            logger.warn("Concordance: ZenOS's metadata service not found:", Service)
            Problems.report("zenos:editsEmbedded",
                "Edits in ZenOS's metadata editor may not sync: ZenOS has changed", why)
        end
        return false
    end
    return (require("concordance/book/metadatahook").install(Service, {
        active = function() return Plugin.statsServer() ~= nil end,
        logger = logger,
    }))
end

--- Checks, once per KOReader process, what Concordance relies on in KOReader
-- outside a book (concordance/problems.lua reports what's missing).
-- Parameter counts include self.
local checked_koreader = false
function Plugin.checkKOReader()
    if checked_koreader then return end
    checked_koreader = true
    local function mod(name)
        local ok, m = pcall(require, name)
        return ok and m or ("can't be loaded: " .. tostring(m))
    end
    local n = 0
    n = n + Problems.requires("ReadHistory", mod("readhistory"),
        { addItem = 4, reload = 2, _flush = 1, _reduce = 1, getIndexByFile = 2, getIndexByTime = 3,
          updateDateTimeString = 1 },
        { hist = "table" })
    n = n + Problems.requires("ReadCollection", mod("readcollection"),
        { _read = 1, write = 1, addCollection = 2, renameCollection = 3, removeCollection = 2, addItem = 3 },
        { coll = "table", coll_settings = "table" })
    n = n + Problems.requires("FileChooser", mod("ui/widget/filechooser"), { refreshPath = 1 })
    n = n + Problems.requires("FileManagerHistory", mod("apps/filemanager/filemanagerhistory"), { updateItemTable = 1 })
    n = n + Problems.requires("UIManager", mod("ui/uimanager"), { getTopmostVisibleWidget = 1 })
    n = n + Problems.requires("DocSettings", mod("docsettings"),
        { readSetting = 2, saveSetting = 3, getCustomMetadataFile = 1 })
    if n > 0 then logger.warn("Concordance:", n, "things it relies on in KOReader are missing or changed") end
end

--- The same for the reader, once, on the first book opened.
local checked_reader = false
function Plugin.checkReader(ui)
    if checked_reader or not (ui and ui.document) then return end
    checked_reader = true
    local n = 0
    n = n + Problems.requires("ReaderAnnotation", ui.annotation,
        { updateAnnotations = 3, setNeedsUpdateFlag = 1 }, { annotations = "table" })
    n = n + Problems.requires("ReaderView", ui.view, { resetHighlightBoxesCache = 1 })
    n = n + Problems.requires("ReaderFooter", ui.view and ui.view.footer, { maybeUpdateFooter = 1 })
    n = n + Problems.requires("ReaderHandMade", ui.handmade,
        { updateHandmagePages = 1, setupFlows = 2, setupToc = 2 })
    local stats = ui.statistics
    if stats then
        n = n + Problems.requires("ReaderStatistics", stats, { insertDB = 1, getPageTimeTotalStats = 2 },
            { settings = "table" })
    end
    if n > 0 then logger.warn("Concordance:", n, "things it relies on in KOReader's reader are missing or changed") end
end

--- Book files in Athenaeum's folder that are catalog books, when
-- Athenaeum is installed: { path, … }, and whether that's all of them
-- (false while Athenaeum hasn't read its catalog, or couldn't say).
local function cloudFiles()
    local Athenaeum = athenaeumLibrary()
    if type(Athenaeum) ~= "table" or type(Athenaeum.localFiles) ~= "function" then return {}, true end
    if type(Athenaeum.isLoaded) == "function" then
        local ok_l, loaded = pcall(Athenaeum.isLoaded)
        if not (ok_l and loaded) then return {}, false end
    end
    local ok, list = pcall(Athenaeum.localFiles)
    if not ok then logger.warn("Concordance: asking Athenaeum failed:", list) end
    if ok and type(list) == "table" then return list, true end
    return {}, false
end

--- Files Athenaeum matched to a catalog book without the file naming
-- the book's UUID (see concordance/identity.lua).
local function cloudLinks()
    local Athenaeum = athenaeumLibrary()
    if type(Athenaeum) ~= "table" or type(Athenaeum.links) ~= "function" then return {} end
    local ok, list = pcall(Athenaeum.links)
    if not ok then logger.warn("Concordance: asking Athenaeum failed:", list) end
    return ok and type(list) == "table" and list or {}
end

--- Before a sync: Athenaeum's matches become links, and links this
-- device made that it no longer makes are withdrawn. Only once it has
-- read its catalog: before that it matches nothing, which says nothing.
local function collectLinks()
    local links = cloudLinks()
    Identity.recordLinks(links)
    local Athenaeum = athenaeumLibrary()
    if type(Athenaeum) ~= "table" or type(Athenaeum.isLoaded) ~= "function"
            or type(Athenaeum.folderFiles) ~= "function" or type(Athenaeum.inCatalog) ~= "function" then
        return
    end
    local ok, loaded = pcall(Athenaeum.isLoaded)
    if not (ok and loaded) then return end
    local ok_f, files = pcall(Athenaeum.folderFiles)
    if not ok_f or type(files) ~= "table" then
        logger.warn("Concordance: asking Athenaeum failed:", files)
        return
    end
    local n = Identity.retractLinks(links, files, Athenaeum.inCatalog)
    if n > 0 then logger.info("Concordance: withdrew", n, "matches Athenaeum no longer makes") end
end

--- Book files to read for book identity: the EPUBs book data knows about
-- (books opened on this device), with the sidecar's MD5, and those in
-- Athenaeum's folder (downloaded, maybe never opened: no MD5 yet).
-- Also returns whether the list is complete: false when Athenaeum's
-- files aren't known just now, so files left out aren't taken as gone.
function Plugin.identityFiles()
    local lfs = require("libs/libkoreader-lfs")
    local out, seen = {}, {}
    local function add(path, md5)
        if seen[path] or not IdScan.handles(path) then return end
        seen[path] = true
        local attr = lfs.attributes(path)
        if attr and attr.mode == "file" then
            out[#out + 1] = { path = path, md5 = md5, size = attr.size, mtime = attr.modification }
        end
    end
    for path, f in pairs(Plugin.bookStore():files()) do add(path, f.md5) end
    local cloud, complete = cloudFiles()
    for _, path in ipairs(cloud) do
        if type(path) == "string" then add(path, nil) end
    end
    table.sort(out, function(a, b) return a.path < b.path end)
    return out, complete
end

local controller

-- Milliseconds on a monotonic wall clock, for the sync's timings: os.clock
-- counts CPU time only, and misses waiting on the disk.
local function wallClockMs()
    local ok, time = pcall(require, "ui/time")
    if ok and time.monotonic then return time.to_us(time.monotonic()) / 1000 end
    return os.clock() * 1000
end

-- Seconds on the same clock, for the sync's time limits: the time of day
-- jumps when a device sets its clock after connecting. Nil without it.
local function uptime()
    return wallClockMs() / 1000
end

--- The process-wide engine.
function Plugin.engine()
    if controller then return controller end
    local p = paths()
    local s = Plugin.settings()
    local store = makeStore()
    controller = Engine.new{
        store = store,
        logger = logger,
        status = Plugin.deviceState().status,
        device_name = Plugin.deviceName,
        plugin_versions = Plugin.pluginVersions,
        work_dir = p.work,
        tmp_dir = p.tmp,
        time_limit = s.time_limit,
        getDeviceId = Plugin.deviceId,
        now = os.time,
        clock = wallClockMs,
        uptime = pcall(require, "ui/time") and uptime or nil,
        schedule = schedule,
        canRun = function(reason, opts)
            local problem = Plugin.serverProblem()
            if problem then return false, problem end
            -- Another server or folder: send and import everything there.
            local location = Plugin.serverLocation()
            local lok, changed = pcall(store.useLocation, store, location)
            if not lok then return false, "state database: " .. tostring(changed) end
            if changed then
                logger.info("Concordance: server or folder changed, syncing everything with", location)
                local aok, aerr = pcall(function()
                    Plugin.annStore():requeueAll()
                    Plugin.bookStore():requeueAll()
                    Plugin.idStore():requeueAll()
                end)
                if not aok then return false, "state database: " .. tostring(aerr) end
            end
            local stats_settings = G_reader_settings:readSetting("statistics")
            if opts.stats ~= false and stats_settings and stats_settings.is_enabled == false then
                if opts.ann == false then return false, "reading statistics are disabled" end
                opts.stats = false -- highlights and bookmarks only
            end
            local schema_problem = opts.stats ~= false and store:statsSchemaProblem()
            if schema_problem then
                if opts.ann == false then return false, schema_problem end
                opts.stats = false -- the statistics plugin changed its database: leave it alone
            end
            if not NetworkMgr:isConnected() then return false, "offline" end
            return true
        end,
        makeTransport = function()
            -- Runs in the subprocess: the server is read from settings as
            -- they were when it was forked.
            local server = Plugin.statsServer()
            -- One connection for all of the sync's requests (a first sync
            -- makes hundreds): see sync/keepalive.lua. It needs LuaSocket's
            -- http.open; without it, a connection per request.
            local http = require("socket.http")
            if type(http.open) == "function" then http = require("concordance/sync/keepalive").new() end
            local sok, socketutil = pcall(require, "socketutil")
            if sok then socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT) end
            return Plugin.makeTransport(server, { http = http, logger = logger, random = randomId })
        end,
        spawn = function(fn)
            local pid, err = ffiutil.runInSubProcess(function(...)
                Problems.disable() -- no UI in the subprocess
                -- Lowest priority: at the one KOReader gives its subprocesses, a sync
                -- still takes a quarter of the CPU from a book being opened.
                pcall(function()
                    local C = require("ffi").C
                    C.setpriority(C.PRIO_PROCESS, 0, 19)
                end)
                return fn(...)
            end)
            if not pid then return nil, err end
            UIManager:preventStandby()
            return { pid = pid }
        end,
        isDone = function(h)
            if h.done then return true end
            if ffiutil.isSubProcessDone(h.pid) then
                h.done = true
                UIManager:allowStandby()
                return true
            end
            return false
        end,
        kill = function(h) ffiutil.terminateSubProcess(h.pid) end,
        flush = function()
            -- Same call the statistics plugin makes on suspend and on its
            -- periodic save: writes the page times it holds in memory.
            local stats = statsPlugin()
            if not stats then return end
            if type(stats.insertDB) == "function" then
                stats:insertDB()
            else
                logger.warn("Concordance: the statistics plugin has no insertDB, the latest page times wait")
                Problems.report("check:ReaderStatistics.insertDB", "The latest reading times wait for the next sync: KOReader's statistics plugin has changed",
                    "ReaderStatistics:insertDB is missing")
            end
        end,
        afterImport = function(ids)
            -- Imported events for the open book: refresh the cached totals
            -- the statistics plugin uses for its estimates (as initData does).
            local stats = statsPlugin()
            if not stats then return end
            local enabled = type(stats.settings) == "table" and stats.settings.is_enabled
            local why
            if type(stats.getPageTimeTotalStats) ~= "function" then
                why = "ReaderStatistics:getPageTimeTotalStats is missing"
            elseif enabled and stats.is_doc and stats.id_curr_book == nil then
                why = "ReaderStatistics.id_curr_book is missing"
            end
            if why then
                logger.warn("Concordance: can't refresh the open book's statistics:", why)
                Problems.report(why:find("getPageTimeTotalStats", 1, true) and "check:ReaderStatistics.getPageTimeTotalStats"
                    or "stats:id_curr_book", "The open book's reading estimates miss time read elsewhere until it's reopened: KOReader's statistics plugin has changed",
                    why)
                return
            end
            local id = stats.id_curr_book
            if id and ids[id] then
                stats.book_read_pages, stats.book_read_time = stats:getPageTimeTotalStats(id)
                if stats.book_read_pages and stats.book_read_pages > 0 then
                    stats.avg_time = stats.book_read_time / stats.book_read_pages
                end
            end
        end,
        ann = {
            store = Plugin.annStore(),
            enabled = Plugin.syncHighlights,
            collect = function() Plugin.annSync():collect() end,
            afterSync = function(run) Plugin.annSync():afterSync(run) end,
        },
        book = {
            store = Plugin.bookStore(),
            enabled = Plugin.syncBooks,
            collect = function()
                Plugin.bookSync():collect()
                local ok, err = pcall(function() Plugin.collSync():observe() end)
                if not ok then logger.warn("Concordance: recording collection changes failed:", err) end
                ok, err = pcall(function() Plugin.histSync():collect() end)
                if not ok then logger.warn("Concordance: recording history changes failed:", err) end
            end,
            -- Each its own tick at the end of a sync (see Engine:_finish).
            afterSyncParts = {
                { name = "apply book data", fn = function(run) Plugin.bookSync():afterSync(run) end },
                { name = "apply collections", fn = function() Plugin.collSync():afterSync() end },
                { name = "apply history", fn = function() Plugin.histSync():afterSync() end },
            },
        },
        id = {
            store = Plugin.idStore(),
            files = Plugin.identityFiles,
            collect = collectLinks,
            scan = function(item)
                -- In the subprocess.
                return IdScan.scan(item.path, {
                    md5 = require("ffi/sha2").md5,
                    partialMD5 = require("util").partialMD5,
                    tmp_path = p.work .. "/scan.tmp",
                })
            end,
        },
        saveStatus = function(status)
            Plugin.deviceState().status = status
            Plugin.saveDeviceState()
        end,
        onDone = function(status, run)
            if run and ((run.book_segments_imported or 0) > 0 or next(run.book_affected or {})
                    or (run.id_segments_imported or 0) > 0 or (run.id_new_facts or 0) > 0
                    or run.id_regrouped) then
                Identity.changed()
            end
            if Plugin.onDone then Plugin.onDone(status, run) end
        end,
    }
    return controller
end

--- Sets up what other plugins (Athenaeum) are told about books, and
-- can tell Concordance (see concordance/identity.lua).
function Plugin.setupIdentity()
    Identity.setup{
        id_store = Plugin.idStore,
        book_store = Plugin.bookStore,
        device_id = Plugin.deviceId,
        device_names = function() return Plugin.engine().status.device_names end,
        files = function() return Plugin.bookStore():files() end,
        handles = IdScan.handles,
        scan = function(path)
            return IdScan.scan(path, { md5 = require("ffi/sha2").md5, partialMD5 = require("util").partialMD5,
                tmp_path = paths().work .. "/scan-new.tmp" }) -- may run during a sync's
        end,
        refresh = function()
            Plugin.engine():refreshIdentity()
            Identity.changed()
        end,
        changed_here = function() if Plugin.onBookChanged then Plugin.onBookChanged() end end,
        pending_history = function() return Plugin.histSync():pending() end,
        logger = logger,
    }
end

--- Clears the import record so the next sync imports every segment again.
function Plugin.rebuild()
    makeStore():forgetSeen()
end

--- The next sync sends everything this device has to the folder, and
-- imports everything there (as after choosing another folder).
function Plugin.sendEverythingAgain()
    makeStore():forgetLocation(true)
end

return Plugin
