--[[--
Updates a plugin from its GitHub releases.

Started as the updater shared by the plugins in spfenwick/koreader-stuff;
each plugin now keeps its own copy, under its own module name (plugins
share package.loaded, so a common name would let one plugin's copy stand in
for another's).

Each plugin has a rolling release, named after the plugin (e.g. "concordance"),
holding plugin.json for its newest version:

    { "version": "X.Y.Z", "file": "concordance.koplugin.zip",
      "url": "https://…/vX.Y.Z/concordance.koplugin.zip", "sha256": "…" }

The update is unpacked next to the plugin (as <name>.koplugin.new, which
KOReader doesn't load), checked (checksum, complete, advertised version),
and swapped in by renaming, so a failed download or unpack leaves the
installed plugin as it was. It takes effect after a restart.

The requests run in a subprocess (subprocess.lua), so the UI isn't blocked;
settings, dialogs and the install itself stay in the UI process.

    local Updater = require("<plugin>/updatecore").new{
        name = "concordance",                  -- folder <name>.koplugin, rolling release <name>
        title = _("Concordance"),              -- shown to the user
        repo = "owner/repo",                   -- the GitHub repository with the releases
        settings_key = "concordance_updates",  -- in settings.reader.lua, or:
        settings = nil,                        -- optional: function() -> a LuaSettings
                                               -- to keep it in instead
        log_prefix = "Concordance:",
        after_check = nil,                     -- optional, see check()
    }
    Updater.check(plugin, interactive)         -- plugin.path, plugin.version (from _meta.lua)
    Updater.scheduleCheck(plugin)              -- once per session, automatic
    Updater.menuItems(plugin)                  -- "Check for updates", "Automatic updates"
]]

local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template
local Util = require("concordance/util")

local UpdateCore = {}

-- Versions ------------------------------------------------------------------

--- "1.2.3" or "v1.2.3" → { 1, 2, 3 }, or nil.
function UpdateCore.parseVersion(version)
    if type(version) ~= "string" then return nil end
    local major, minor, patch = version:match("^v?(%d+)%.(%d+)%.(%d+)$")
    if not major then return nil end
    return { tonumber(major), tonumber(minor), tonumber(patch) }
end

--- true if version a is newer than version b (false if either is invalid).
function UpdateCore.isNewer(a, b)
    local va, vb = UpdateCore.parseVersion(a), UpdateCore.parseVersion(b)
    if not va or not vb then return false end
    for i = 1, 3 do
        if va[i] ~= vb[i] then return va[i] > vb[i] end
    end
    return false
end

-- Network -------------------------------------------------------------------

-- Seconds on a clock that isn't set while something is timed by it (the
-- time of day jumps when a device sets its clock after connecting).
local function uptime()
    local ok, time = pcall(require, "ui/time")
    if ok and type(time) == "table" and time.monotonic then return time.to_s(time.monotonic()) end
    return os.time()
end

local REDIRECTS = { [301] = true, [302] = true, [303] = true, [307] = true, [308] = true }

--- GET url (following redirects, as GitHub's downloads do) into a string.
-- @return body, or nil and an error message
function UpdateCore.fetch(url, max_size, user_agent)
    local http = require("socket.http")
    local socket = require("socket")
    local socketutil = require("socketutil")
    local socket_url = require("socket.url")

    socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
    local body, err
    for _i = 1, 5 do
        local chunks, size, too_large, too_slow = {}, 0, false, false
        local started = uptime()
        local sink = function(chunk, sink_err)
            if chunk then
                -- The block timeout alone lets a server send a byte at a
                -- time for ever; socketutil's own sinks check the total.
                if uptime() - started > socketutil.FILE_TOTAL_TIMEOUT then
                    too_slow = true
                    return nil, "too slow"
                end
                size = size + #chunk
                if size > max_size then
                    too_large = true
                    return nil, "too large"
                end
                table.insert(chunks, chunk)
            end
            return 1, sink_err
        end
        local ok, code, headers, status = pcall(function()
            return socket.skip(1, http.request{
                url = url,
                method = "GET",
                sink = sink,
                redirect = false,
                headers = { ["User-Agent"] = user_agent or "KOReader plugin updater" },
            })
        end)
        if not ok then
            err = tostring(code)
            break
        end
        local location = headers and headers.location
        if REDIRECTS[code] and location then
            local next_url = socket_url.absolute(url, location)
            if url:match("^https:") and not next_url:match("^https:") then
                err = "refusing to follow a redirect away from https"
                break
            end
            url = next_url
        elseif code == 200 and not too_large and not too_slow then
            body = table.concat(chunks)
            break
        else
            err = too_large and _("download too large") or too_slow and _("the download took too long")
                or tostring(status or code)
            break
        end
    end
    socketutil:reset_timeout()
    if not body and not err then
        err = "too many redirects"
    end
    return body, err
end

--- Checks a decoded plugin.json. Returns it, or nil and an error message.
-- The zip must come from a release of repo ("owner/name"), so if the
-- repository is ever renamed, the releases made after that must still name
-- the old one, which GitHub redirects, for installed plugins to find them.
function UpdateCore.validManifest(manifest, repo)
    local from = ("https://github.com/" .. repo .. "/releases/download/"):lower()
    if type(manifest) ~= "table" or not UpdateCore.parseVersion(manifest.version)
            or type(manifest.url) ~= "string" or manifest.url:sub(1, #from):lower() ~= from
            or manifest.url:find("..", 1, true)
            or type(manifest.sha256) ~= "string" or not manifest.sha256:match("^%x+$")
            or #manifest.sha256 ~= 64 then
        return nil, _("invalid release information")
    end
    return manifest
end

-- Installing ----------------------------------------------------------------

local writeFile = Util.writeFile

--- Removes a file or folder. A link is only unlinked: a plugin folder can
-- be a link to a development checkout, and KOReader's purgeDir would empty
-- the folder it points to.
local removeTree
removeTree = function(path)
    local lfs = require("libs/libkoreader-lfs")
    if lfs.symlinkattributes(path, "mode") == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then removeTree(path .. "/" .. name) end
        end
    end
    os.remove(path)
end
UpdateCore._removeTree = removeTree

--- A zip entry's path inside the plugin folder `folder` (e.g.
-- "concordance.koplugin"), or nil if it's outside it or unsafe.
function UpdateCore.entryPath(path, folder)
    local top, rel = path:match("^([^/]+)/(.*)$")
    if not top or top ~= folder or rel == "" then return nil end
    for component in rel:gmatch("[^/]+") do
        if component == ".." or component == "." then return nil end
    end
    if rel:sub(1, 1) == "/" or rel:find("\\", 1, true) then return nil end
    return rel
end

--- The most a plugin's files may take unpacked, in bytes.
UpdateCore.MAX_UNPACKED = 32 * 1024 * 1024

--- Unpack zip_path (one top-level `folder`) into the folder dest.
local function unpack(zip_path, dest, folder)
    local Archiver = require("ffi/archiver")
    local util = require("util")
    local reader = Archiver.Reader:new()
    if not reader:open(zip_path) then
        return nil, reader.err or "cannot open the zip"
    end
    local files, total = {}, 0
    for entry in reader:iterate() do
        if entry.mode == "file" then
            local rel = UpdateCore.entryPath(entry.path, folder)
            if not rel then
                reader:close()
                return nil, T("unexpected file in the zip: %1", entry.path)
            end
            total = total + (entry.size or 0)
            if total > UpdateCore.MAX_UNPACKED then
                reader:close()
                return nil, _("download too large")
            end
            table.insert(files, { path = entry.path, rel = rel })
        end
    end
    -- The list ends the same way when the zip can't be read any further.
    if reader.err then
        local err = reader.err
        reader:close()
        return nil, err
    end
    for _i, file in ipairs(files) do
        local data = reader:extractToMemory(file.path)
        if not data then
            local err = reader.err
            reader:close()
            return nil, err or file.path
        end
        local target = dest .. "/" .. file.rel
        local dir = target:match("^(.*)/[^/]+$")
        util.makePath(dir)
        local ok, err = writeFile(target, data)
        if not ok then
            reader:close()
            return nil, err
        end
    end
    reader:close()
    return true
end

--- Install the zip data (checked against manifest.sha256) over the plugin
-- at plugin_path, whose folder name is `folder`.
-- @return true, or nil and an error message
function UpdateCore.install(plugin_path, folder, manifest, zip_data)
    local sha2 = require("ffi/sha2")
    if sha2.sha256(zip_data):lower() ~= manifest.sha256:lower() then
        return nil, _("the download is damaged (checksum mismatch)")
    end
    local staging = plugin_path .. ".new"
    local old = plugin_path .. ".old"
    local zip_path = staging .. ".zip"
    removeTree(staging)
    removeTree(old)
    local ok, err = writeFile(zip_path, zip_data)
    if ok then
        ok, err = unpack(zip_path, staging, folder)
    end
    os.remove(zip_path)
    if ok then
        -- Make sure it's a complete plugin of the advertised version.
        local meta_ok, meta = pcall(dofile, staging .. "/_meta.lua")
        local main = io.open(staging .. "/main.lua", "rb")
        if main then main:close() end
        if not main or not meta_ok or type(meta) ~= "table" or meta.version ~= manifest.version then
            ok, err = nil, _("the download is not a complete plugin")
        end
    end
    if ok then
        ok, err = os.rename(plugin_path, old)
        if ok then
            ok, err = os.rename(staging, plugin_path)
            if not ok then
                os.rename(old, plugin_path)
            end
        end
    end
    removeTree(staging)
    if ok then
        -- The running code is already loaded, so the old files can go.
        removeTree(old)
        return true
    end
    return nil, err or "unknown error"
end

-- UI ------------------------------------------------------------------------

local function showInfo(text, timeout)
    local InfoMessage = require("ui/widget/infomessage")
    local UIManager = require("ui/uimanager")
    local widget = InfoMessage:new{ text = text, timeout = timeout }
    UIManager:show(widget)
    UIManager:forceRePaint()
    return widget
end

local function closeWidget(widget)
    if widget then
        require("ui/uimanager"):close(widget)
    end
end

-- Runs fn (returns a small table) in a subprocess, then on_done(result) in
-- the UI process; result is { error = message } if it failed. Small: the
-- result goes through a pipe that is only read once the subprocess has
-- ended, so more than the pipe holds (64 KB) would never finish.
-- It's stopped after BACKGROUND_LIMIT seconds, and the device kept from
-- standby meanwhile.
UpdateCore.BACKGROUND_LIMIT = 300

local function inBackground(fn, on_done)
    local Problems = require("concordance/problems")
    local Subprocess = require("concordance/subprocess")
    local UIManager = require("ui/uimanager")
    local pid, fd = Subprocess.start(function()
        Problems.disable() -- no UI in the subprocess
        local ok, result = pcall(fn)
        return ok and result or { error = tostring(result) }
    end)
    if not pid then
        on_done({ error = tostring(fd) })
        return
    end
    UIManager:preventStandby()
    local job = { pid = pid, fd = fd }
    local started, stopped = uptime(), false
    local poll
    poll = function()
        local done, result = Subprocess.collect(job, "update result")
        if not done then
            if not stopped and uptime() - started > UpdateCore.BACKGROUND_LIMIT then
                stopped = true
                require("ffi/util").terminateSubProcess(pid) -- it's collected by a later poll
            end
            UIManager:scheduleIn(0.5, poll)
            return
        end
        UIManager:allowStandby()
        if stopped and not result then result = { error = _("it took too long") } end
        -- An error in a scheduled function would stop KOReader.
        local ok, err = pcall(on_done, result or { error = _("it stopped unexpectedly") })
        if not ok then
            logger.warn("Concordance: after an update request:", err)
            Problems.report("updater", _("Updating the plugin failed"), err)
        end
    end
    UIManager:scheduleIn(0.5, poll)
end

-- One plugin's updater ------------------------------------------------------

--- cfg: name, title, repo, settings_key, log_prefix, and optionally
-- release_tag (default: name), max_zip_size, after_check.
function UpdateCore.new(cfg)
    local U = {
        name = assert(cfg.name),
        folder = cfg.name .. ".koplugin",
        title = assert(cfg.title),
        repo = assert(cfg.repo),
        release_tag = cfg.release_tag or cfg.name, -- rolling release holding plugin.json
        settings_key = assert(cfg.settings_key),
        log_prefix = cfg.log_prefix or (cfg.name .. ":"),
        check_interval = 24 * 60 * 60, -- automatic checks, seconds
        max_manifest_size = 64 * 1024,
        max_zip_size = cfg.max_zip_size or 4 * 1024 * 1024,
        -- What automatic checks do with an update.
        modes = { "off", "notify", "install" },
        default_mode = "notify",
        parseVersion = UpdateCore.parseVersion,
        isNewer = UpdateCore.isNewer,
        scheduled = nil, -- an automatic check is scheduled for this session
        installed = nil, -- version installed this session, waiting for a restart
        busy = false, -- a check or download is running in the background
    }
    local user_agent = "KOReader " .. U.folder

    local function store() return cfg.settings and cfg.settings() or G_reader_settings end

    function U.getSettings()
        return store():readSetting(U.settings_key) or {}
    end

    function U.saveSettings(settings)
        local s = store()
        s:saveSetting(U.settings_key, settings)
        if s ~= G_reader_settings then s:flush() end
    end

    function U.getMode()
        local mode = U.getSettings().mode
        for _i, m in ipairs(U.modes) do
            if m == mode then return mode end
        end
        return U.default_mode
    end

    function U.setMode(mode)
        local settings = U.getSettings()
        settings.mode = mode
        U.saveSettings(settings)
    end

    function U.modeText(mode)
        if mode == "off" then
            return _("off")
        elseif mode == "install" then
            return _("install")
        end
        return _("notify")
    end

    function U.entryPath(path) return UpdateCore.entryPath(path, U.folder) end

    --- Blocking, as is fetchManifest: call them from a subprocess.
    function U.fetch(url, max_size) return UpdateCore.fetch(url, max_size, user_agent) end

    --- The newest release's plugin.json, or nil and an error message.
    function U.fetchManifest()
        local url = T("https://github.com/%1/releases/download/%2/plugin.json", U.repo, U.release_tag)
        local body, err = U.fetch(url, U.max_manifest_size)
        if not body then return nil, err end
        local json = require("json")
        local ok, manifest = pcall(json.decode, body)
        if not ok then return nil, _("invalid release information") end
        return UpdateCore.validManifest(manifest, U.repo)
    end

    function U.install(plugin_path, manifest, zip_data)
        return UpdateCore.install(plugin_path, U.folder, manifest, zip_data)
    end

    -- inBackground, with U.busy set until it's done.
    local function request(fn, on_done)
        U.busy = true
        inBackground(fn, function(result)
            U.busy = false
            on_done(result)
        end)
    end

    local function showBusy()
        showInfo(T(_("%1: an update check or download is already running."), U.title))
    end

    --- Download manifest's version in the background, then install it over
    -- plugin (needs plugin.path).
    function U.downloadAndInstall(plugin, manifest, quiet)
        if U.busy then
            if not quiet then showBusy() end
            return
        end
        local progress = not quiet and showInfo(T(_("Downloading %1 %2…"), U.title, manifest.version))
        -- Through a file: too large for the subprocess's result.
        local zip_path = plugin.path .. ".new.zip"
        request(function()
            local data, err = U.fetch(manifest.url, U.max_zip_size)
            if not data then return { error = err } end
            local ok, werr = writeFile(zip_path, data)
            return ok and {} or { error = tostring(werr) }
        end, function(result)
            local ok, err = nil, result.error
            if not err then
                local data
                local f, ferr = io.open(zip_path, "rb")
                if f then
                    data = f:read("*a")
                    f:close()
                end
                if data then
                    ok, err = U.install(plugin.path, manifest, data)
                else
                    err = ferr or "cannot read the download"
                end
            end
            os.remove(zip_path)
            os.remove(zip_path .. ".tmp") -- if the subprocess died while writing
            closeWidget(progress)
            if not ok then
                logger.warn(U.log_prefix, "update failed:", err)
                if not quiet then
                    showInfo(T(_("Could not update %1:\n%2"), U.title, err))
                end
                return
            end
            logger.info(U.log_prefix, "updated to", manifest.version)
            -- For the rest of this session (any plugin instance).
            U.installed = manifest.version
            require("ui/uimanager"):askForRestart(T(_("%1 has been updated to %2. It will be used after KOReader restarts."), U.title, manifest.version))
        end)
    end

    local function offerUpdate(plugin, manifest, interactive)
        local ConfirmBox = require("ui/widget/confirmbox")
        local UIManager = require("ui/uimanager")
        local dialog
        dialog = ConfirmBox:new{
            text = T(_("%1 %2 is available (installed: %3)."), U.title, manifest.version, plugin.version),
            ok_text = _("Install"),
            cancel_text = _("Later"),
            ok_callback = function()
                U.downloadAndInstall(plugin, manifest)
            end,
            other_buttons = not interactive and {{
                {
                    text = _("Skip this version"),
                    callback = function()
                        local settings = U.getSettings()
                        settings.skip = manifest.version
                        U.saveSettings(settings)
                        UIManager:close(dialog)
                    end,
                },
            }} or nil,
        }
        UIManager:show(dialog)
    end

    --- Check for an update. Interactive checks (from the menu) connect if
    -- needed and always report; automatic ones only run when connected
    -- and at most once per check_interval, and stay quiet unless there is an
    -- update to offer.
    --
    -- When the plugin is up to date, cfg.after_check(plugin, interactive,
    -- mode, fetch, report) runs, for anything else to check (Knuth–Plass:
    -- its engine). It may add lines to `report` and returns true if it
    -- showed something itself. It runs in the UI process, where `fetch`
    -- blocks.
    function U.check(plugin, interactive)
        if not plugin.path or not plugin.version then return end
        -- An update is already waiting for a restart.
        if U.installed then
            if interactive then
                showInfo(T(_("%1 %2 is installed and will be used after KOReader restarts."), U.title, U.installed))
            end
            return
        end
        if U.busy then
            if interactive then showBusy() end
            return
        end
        local mode = U.getMode()
        local settings = U.getSettings()
        if not interactive then
            if mode == "off" then return end
            if settings.last_check and os.time() - settings.last_check < U.check_interval
                    and os.time() >= settings.last_check then
                return
            end
        end

        local function finish(progress, manifest, err)
            local report = {}
            if not manifest then
                logger.warn(U.log_prefix, "update check failed:", err)
                table.insert(report, T(_("Plugin: could not check (%1)."), tostring(err)))
            else
                settings = U.getSettings()
                settings.last_check = os.time()
                U.saveSettings(settings)
                if UpdateCore.isNewer(manifest.version, plugin.version)
                        and (interactive or settings.skip ~= manifest.version) then
                    closeWidget(progress)
                    if not interactive and mode == "install" then
                        U.downloadAndInstall(plugin, manifest, true)
                    else
                        offerUpdate(plugin, manifest, interactive)
                    end
                    -- Anything else is checked once the new plugin runs.
                    return
                end
                table.insert(report, T(_("Plugin: up to date (%1)."), plugin.version))
            end
            local offered = cfg.after_check and cfg.after_check(plugin, interactive, mode, U.fetch, report)
            closeWidget(progress)
            if interactive and not offered then
                showInfo(table.concat(report, "\n"))
            end
        end

        local function run()
            -- Again: connecting can take a while.
            if U.busy then
                if interactive then showBusy() end
                return
            end
            local progress = interactive and showInfo(_("Checking for updates…"))
            request(function()
                local manifest, err = U.fetchManifest()
                if not manifest then return { error = tostring(err) } end
                return { manifest = { version = manifest.version, url = manifest.url, sha256 = manifest.sha256 } }
            end, function(result)
                finish(progress, result.manifest, result.error)
            end)
        end

        local NetworkMgr = require("ui/network/manager")
        if interactive then
            NetworkMgr:runWhenOnline(run)
        -- Not isOnline: it blocks on a DNS lookup. Offline, the request fails
        -- in the background.
        elseif NetworkMgr:isWifiOn() and NetworkMgr:isConnected() then
            run()
        end
    end

    --- Once per session, a little after the plugin starts. The check returns
    -- at once unless automatic updates are on, a day has passed and the
    -- device is connected. Nothing to do for a plugin not loaded by KOReader
    -- (no path).
    function U.scheduleCheck(plugin, delay)
        if U.scheduled or not plugin.path then return end
        U.scheduled = true
        require("ui/uimanager"):scheduleIn(delay or 10, function()
            U.check(plugin, false)
        end)
    end

    --- Menu items: "Check for updates (version)" and "Automatic updates: mode".
    function U.menuItems(plugin)
        local modes = {}
        for _i, mode in ipairs(U.modes) do
            table.insert(modes, {
                text = U.modeText(mode),
                checked_func = function() return U.getMode() == mode end,
                radio = true,
                callback = function() U.setMode(mode) end,
            })
        end
        return {
            {
                text = T(_("Check for updates (%1)"), plugin.version or "?"),
                enabled_func = function() return plugin.path ~= nil end,
                keep_menu_open = true,
                callback = function() U.check(plugin, true) end,
            },
            {
                text_func = function()
                    return T(_("Automatic updates: %1"), U.modeText(U.getMode()))
                end,
                help_text = _("When KOReader is online, the plugin checks for a new version once a day.\n\noff: never\nnotify: ask before installing\ninstall: install it, ready for the next restart"),
                sub_item_table = modes,
            },
        }
    end

    --- One menu row, "Updates (version)", holding menuItems.
    function U.menuEntry(plugin)
        return {
            text = T(_("Updates (%1)"), plugin.version or "?"),
            help_text = _("Check for a new version now, or choose what the daily check does."),
            sub_item_table = U.menuItems(plugin),
        }
    end

    return U
end

return UpdateCore
