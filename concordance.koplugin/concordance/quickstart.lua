--[[--
The setup wizard's Concordance steps (see quickstartcore.lua): choose the
Dropbox or WebDAV server from Cloud storage (and check it answers), confirm the
folder on it, and what to sync.

With Athenæum installed, Athenæum runs the wizard with these steps after
its own (it finds this module as package.loaded["concordance/quickstart"]);
without it, Concordance runs them itself (Quickstart.maybeRun). Also from
the menu: Server → Set up….

The first version only reads Cloud storage's servers: with none, it says
where to add one. this device's device.lua keeps quickstart_done once the
wizard was finished or "Don't ask again" chosen.
--]]

local UIManager = require("ui/uimanager")
local _ = require("gettext")
local T = require("ffi/util").template

local Plugin = require("concordance/plugin")
local QuickstartCore = require("concordance/quickstartcore")

local Quickstart = {
    -- Set by main.lua: start the first sync after Finish.
    afterSync = nil,
}

local function serverName(s) return Plugin.serverLabel(s) end

--- Where a server is, as shown: a WebDAV server's address (without any
-- user:password@); "Dropbox" for Dropbox, whose address is its app key and
-- secret.
local function where(s)
    if s.type == "dropbox" then return Plugin.TYPES.dropbox end
    return require("concordance/sync/webdav").redact(s.address or "")
end

--- The Dropbox and WebDAV servers in Cloud storage.
function Quickstart.servers()
    return Plugin.servers()
end

--- In a subprocess: whether the server answers, and what's in the folder.
-- A string: "ok:synced" (other devices have synced there), "ok:empty",
-- "ok:absent" (the folder isn't there yet), or what went wrong.
local function checkServer(s, root)
    return function()
        local http = require("socket.http")
        local sok, socketutil = pcall(require, "socketutil")
        if sok then socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT) end
        local transport
        if s.type == "dropbox" then
            transport = require("concordance/sync/dropbox").new{
                server = s, http = http, root = root,
                base64 = function(text) return require("ffi/sha2").bin_to_base64(text) end,
            }
        else
            transport = require("concordance/sync/webdav").new{ http = http, address = s.address or "",
                username = s.username, password = s.password, root = root }
        end
        local entries, err, code = transport:list("")
        if sok then socketutil:reset_timeout() end
        if entries then
            for _i, e in ipairs(entries) do
                if e.name == Plugin.STATS_DIR or e.name == Plugin.SETTINGS_DIR then return "ok:synced" end
            end
            return "ok:empty"
        end
        if code == 404 then return "ok:absent" end
        if s.type == "dropbox" and (code == 401 or code == 403 or tostring(err):find("login failed", 1, true)) then
            return _("Dropbox refused the login: sign in to it again in Cloud storage.") .. " (" .. tostring(code or err) .. ")"
        end
        if code == 401 or code == 403 then
            return _("The server refused the username or password.") .. " (HTTP " .. tostring(code) .. ")"
        end
        return tostring(err or "?")
    end
end

local function openCloudStorage()
    local Event = require("ui/event")
    UIManager:broadcastEvent(Event:new("ShowCloudStorageList"))
end

local function root(state) return state.root or Plugin.root() end

--- The server s as Cloud storage has it now (its address or login may have
-- been corrected there since s was read), or nil: gone, renamed, or one of
-- several with its name.
local function readAgain(s)
    local same
    for _i, now in ipairs(Quickstart.servers()) do
        if now.type == s.type and now.name == s.name then
            if Plugin.isChosen(now, Plugin.serverChoice(s)) then return now end
            if same then return nil end
            same = now
        end
    end
    return same
end

local function serverStep()
    local step = { id = "concordance_server" }

    -- Back from these screens is to the servers, not the step before.
    local function toServers(W, state)
        return {{ text = _("Back"), callback = function() step.show(W, state) end }}
    end

    local function use(W, state, s)
        local function checked(result)
            if result and result:find("^ok:") then
                state.server, state.server_unchecked, state.server_found = s, nil, result:sub(4)
                return W:next()
            end
            W:screen{
                heading = T(_("%1 didn't answer as expected"), serverName(s)),
                text = (result or _("The check was cancelled."))
                    .. "\n\n" .. _("A wrong address or login is corrected in Cloud storage."),
                choices = {
                    { text = _("Try again"), callback = function()
                        local now = readAgain(s)
                        if now then use(W, state, now) else step.show(W, state) end
                    end },
                    { text = _("Open Cloud storage"), keep_open = true, callback = openCloudStorage },
                    { text = _("Use it anyway"), callback = function()
                        state.server, state.server_unchecked = s, true
                        W:next()
                    end },
                },
                no_back = true, nav = toServers(W, state),
            }
        end
        local folder = require("concordance/sync/webdav").join(root(state), "")
        local NetworkMgr = require("ui/network/manager")
        if not NetworkMgr:isConnected() then
            return W:screen{
                heading = _("Not connected"),
                text = T(_("Checking %1 needs Wi-Fi."), serverName(s)),
                choices = {
                    { text = _("Connect and check"), keep_open = true, callback = function()
                        NetworkMgr:runWhenOnline(function()
                            W:closeDialog()
                            W:test(_("Checking the server…"), checkServer(s, folder), checked)
                        end)
                    end },
                    { text = _("Use it without checking"), callback = function()
                        state.server, state.server_unchecked = s, true
                        W:next()
                    end },
                },
                no_back = true, nav = toServers(W, state),
            }
        end
        W:test(_("Checking the server…"), checkServer(s, folder), checked)
    end

    function step.show(W, state)
        local list = Quickstart.servers()
        local heading = _("Sync server")
        local note = _("Use the same server on every device: a WebDAV server with the same address and username, a Dropbox server with the same name in Cloud storage.")
        if #list == 0 then
            return W:screen{
                heading = heading,
                text = _("Add your Dropbox or WebDAV server in Cloud storage first (file browser → Cloud storage), then come back here and tap Look again."),
                choices = {
                    { text = _("Open Cloud storage"), keep_open = true, callback = openCloudStorage },
                    { text = _("Look again"), callback = function() step.show(W, state) end },
                },
                nav = {{ text = _("Skip"), callback = function() state.server = nil W:skipStep() end }},
            }
        end
        if #list == 1 then
            local s = list[1]
            return W:screen{
                heading = heading,
                text = T(_("Use %1?\n%2"), serverName(s), where(s)) .. "\n\n" .. note,
                choices = {{ text = _("Use it"), callback = function() use(W, state, s) end }},
                nav = {{ text = _("Skip"), callback = function() state.server = nil W:skipStep() end }},
            }
        end
        local choices = {}
        local chosen = Plugin.settings().server
        for _i, s in ipairs(list) do
            table.insert(choices, {
                text = serverName(s) .. (Plugin.isChosen(s, chosen) and "  ✓" or ""),
                callback = function() use(W, state, s) end,
            })
        end
        W:screen{
            heading = heading,
            text = _("Choose the server that keeps your devices the same, from those in Cloud storage.") .. "\n\n" .. note,
            choices = choices,
            nav = {{ text = _("Skip"), callback = function() state.server = nil W:skipStep() end }},
        }
    end

    function step.summary(state)
        if not state.server then return nil end
        local extra = state.server_unchecked and _("(not checked)")
            or state.server_found == "synced" and _("(other devices have synced there)") or nil
        return T(_("Sync server: %1"), serverName(state.server)) .. (extra and (" " .. extra) or "")
    end

    function step.finish(state)
        if not state.server then return end
        Plugin.settings().server = Plugin.serverChoice(state.server)
        Plugin.saveSettings()
    end
    return step
end

local function folderStep()
    local step = { id = "concordance_folder" }
    -- No server chosen (its step skipped, none before): nothing to put a
    -- folder on.
    function step.skip(state) return state.server == nil and Plugin.settings().server == nil end
    function step.show(W, state)
        W:screen{
            heading = _("Folder on the server"),
            text = T(_("Concordance keeps its files in this folder on the server:\n%1\n\nUse the same folder on every device."), root(state)),
            choices = {
                { text = _("Use this folder"), callback = function()
                    state.root = root(state)
                    W:next()
                end },
                { text = _("Change…"), keep_open = true, callback = function()
                    local InputDialog = require("ui/widget/inputdialog")
                    local dialog
                    dialog = InputDialog:new{
                        title = _("Folder on the server"),
                        input = root(state),
                        buttons = {{
                            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
                            { text = _("Save"), is_enter_default = true, callback = function()
                                local r = dialog:getInputText():gsub("^%s+", ""):gsub("%s+$", "")
                                UIManager:close(dialog)
                                state.root = r ~= "" and r or Plugin.DEFAULT_ROOT
                                step.show(W, state)
                            end },
                        }},
                    }
                    UIManager:show(dialog)
                    dialog:onShowKeyboard()
                end },
            },
        }
    end
    function step.summary(state)
        return state.root and T(_("Folder on the server: %1"), state.root) or nil
    end
    function step.finish(state)
        if not state.root then return end
        Plugin.settings().root = state.root ~= Plugin.DEFAULT_ROOT and state.root or nil
        Plugin.saveSettings()
    end
    return step
end

-- What to sync: as in the menu (main.lua's whatToSyncMenu), on a screen of
-- its own.
local WHAT = {
    { key = "stats", text = _("Reading statistics") },
    { key = "highlights", text = _("Highlights, notes and bookmarks") },
    { key = "books", text = _("Book status, collections and history") },
}

local function whatStep()
    local step = { id = "concordance_what" }
    function step.skip(state) return state.server == nil and Plugin.settings().server == nil end
    local function current(state)
        if not state.what then
            state.what = {
                stats = Plugin.syncStats(), highlights = Plugin.syncHighlights(), books = Plugin.syncBooks(),
            }
        end
        return state.what
    end
    function step.show(W, state)
        local what = current(state)
        local choices = {}
        for _i, w in ipairs(WHAT) do
            local on = what[w.key]
            table.insert(choices, {
                text = (on and "☑ " or "☐ ") .. w.text,
                callback = function()
                    what[w.key] = not what[w.key]
                    step.show(W, state)
                end,
            })
        end
        table.insert(choices, { text = _("Next"), callback = function() W:next() end })
        local text = _("What Concordance keeps the same on your devices. Each can be changed later in Tools → Concordance → What to sync.")
        if Plugin.statsPluginOff() then
            text = text .. "\n\n" .. _("Reading statistics is turned off in KOReader, so statistics won't be synced until it's on.")
        end
        W:screen{ heading = _("What to sync"), text = text, choices = choices }
    end
    function step.summary(state)
        local what = current(state)
        local on = {}
        for _i, w in ipairs(WHAT) do
            if what[w.key] then table.insert(on, w.text) end
        end
        return T(_("Sync: %1"), #on > 0 and table.concat(on, ", ") or _("nothing"))
    end
    function step.finish(state)
        local what = current(state)
        local s = Plugin.settings()
        -- On unless false (Plugin.syncStats): nothing saved for on.
        if what.stats then s.auto_stats = nil else s.auto_stats = false end
        if what.highlights then s.auto_annotations = nil else s.auto_annotations = false end
        s.sync_books = what.books == true
        Plugin.saveSettings()
    end
    return step
end

function Quickstart.steps()
    return { serverStep(), folderStep(), whatStep() }
end

--- Whether Concordance needs setting up: no server chosen, and the wizard
-- neither finished nor declined on this device.
function Quickstart.needed()
    return Plugin.settings().server == nil and not Plugin.deviceState().quickstart_done
end

function Quickstart.markDone()
    Plugin.deviceState().quickstart_done = true
    Plugin.saveDeviceState()
end

--- After Finish (also when Athenæum ran the wizard): the first sync.
function Quickstart.afterFinish(state, skipped)
    if state.server and not (skipped or {}).concordance_server and Quickstart.afterSync then
        Quickstart.afterSync()
    end
end

--- Whether Athenæum is here and runs the wizard (with these steps).
function Quickstart.athenaeumHosts()
    local Library = package.loaded["athenaeum/library"]
    return type(Library) == "table" and type(Library.runQuickstart) == "function"
end

--- Runs the wizard with Concordance's steps. opts.from_menu: without the
-- welcome screen.
function Quickstart.run(opts)
    opts = opts or {}
    local W = QuickstartCore.new{
        title = _("Set up Concordance"),
        intro = _("This sets up:") .. "\n"
            .. _("• Concordance: the Dropbox or WebDAV server from Cloud storage that keeps your devices the same, and what to sync.")
            .. "\n\n" .. _("Nothing is saved until you tap Finish. Set up again later from Tools → Concordance → Server."),
        steps = Quickstart.steps(),
        onDontAsk = Quickstart.markDone,
        onDone = function(state, skipped)
            Quickstart.markDone()
            Quickstart.afterFinish(state, skipped)
        end,
    }
    Quickstart.current = W
    return W:start(opts.from_menu)
end

local asked -- once per KOReader session
local RETRY_DELAY, RETRIES = 5, 6 -- s, times: while a message or question is up

--- At the file browser's start, without Athenæum: the wizard, if Concordance
-- needs setting up. Not over a message or question: then a little later.
function Quickstart.maybeRun(tries)
    if asked or Quickstart.athenaeumHosts() or not Quickstart.needed() then return end
    local ok, FileManager = pcall(require, "apps/filemanager/filemanager")
    if not ok or not FileManager.instance then return end
    local top = UIManager.getTopmostVisibleWidget and UIManager:getTopmostVisibleWidget()
    if top and top ~= FileManager.instance and top.modal then
        tries = (tries or 0) + 1
        if tries <= RETRIES then
            UIManager:scheduleIn(RETRY_DELAY, function() Quickstart.maybeRun(tries) end)
        end
        return
    end
    asked = true
    Quickstart.run()
end

return Quickstart
