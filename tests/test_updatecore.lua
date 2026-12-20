-- Tests the plugin's updater (concordance.koplugin/concordance/updatecore.lua):
-- versions, zip paths, release information, and the check flow with the network faked. KOReader's modules are stubbed.

local failures, count = 0, 0
local function check(cond, msg)
    count = count + 1
    if not cond then
        failures = failures + 1
        print("FAIL: " .. msg)
    end
end

-- The plugin has a release version.
local function stub(name, value) package.loaded[name] = value end
stub("gettext", setmetatable({}, { __call = function(_, s) return s end }))
do
    local meta = dofile("concordance.koplugin/_meta.lua")
    check(type(meta.version) == "string" and meta.version:match("^%d+%.%d+%.%d+$"), "_meta.lua version")
end

-- Stubs -------------------------------------------------------------------------

local shown, scheduled, restarts, online = {}, {}, {}, false
stub("logger", { info = function() end, warn = function() end, dbg = function() end })
stub("ffi/util", {
    template = function(fmt, ...)
        local args = { ... }
        return (fmt:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
    end,
})
stub("ui/uimanager", {
    show = function(_, w) table.insert(shown, w) end,
    close = function() end,
    forceRePaint = function() end,
    scheduleIn = function(_, delay, fn) table.insert(scheduled, { delay = delay, fn = fn }) end,
    askForRestart = function(_, text) table.insert(restarts, text) end,
})
stub("ui/widget/infomessage", { new = function(_, o) o.kind = "info"; return o end })
stub("ui/widget/confirmbox", { new = function(_, o) o.kind = "confirm"; return o end })
stub("ui/network/manager", {
    runWhenOnline = function(_, fn) fn() end,
    isWifiOn = function() return online end,
    isConnected = function() return online end,
    isOnline = function() error("isOnline blocks on a DNS lookup") end,
})
-- Subprocesses: the job runs when it's collected (by the poll), so nothing
-- may depend on its result before that.
local jobs, in_child, fork_fails, child_dies = 0, false, false, false
stub("concordance/subprocess", {
    start = function(fn)
        if fork_fails then return false, "no fork" end
        jobs = jobs + 1
        return fn, 1
    end,
    collect = function(job)
        if child_dies then return true, nil end
        in_child = true
        local result = job.pid()
        in_child = false
        return true, result
    end,
})
-- Callbacks run protected: a failed check in one must still fail the test.
stub("concordance/problems", {
    disable = function() end,
    report = function(_, _, err) error(err, 0) end,
})
-- Runs what's scheduled, until nothing is.
local function settle()
    while #scheduled > 0 do table.remove(scheduled, 1).fn() end
end
local store = {}
G_reader_settings = {
    readSetting = function(_, k) return store[k] end,
    saveSetting = function(_, k, v) store[k] = v end,
}

-- The plugin folder is on package.path in KOReader (for concordance/util).
package.path = "concordance.koplugin/?.lua;" .. package.path
local UpdateCore = dofile("concordance.koplugin/concordance/updatecore.lua")

-- Versions, paths, release information ------------------------------------------

check(UpdateCore.parseVersion("v1.2.3")[3] == 3 and UpdateCore.parseVersion("1.2") == nil, "parseVersion")
check(UpdateCore.isNewer("0.10.0", "0.9.9") and not UpdateCore.isNewer("0.1.0", "0.1.0")
    and not UpdateCore.isNewer("junk", "0.1.0"), "isNewer")

local U = UpdateCore.new{ name = "concordance", title = "Concordance", repo = "o/r", settings_key = "concordance_updates" }
check(U.release_tag == "concordance" and U.folder == "concordance.koplugin", "release tag and folder from the name")
check(U.entryPath("concordance.koplugin/main.lua") == "main.lua", "entry in the plugin folder")
check(U.entryPath("concordance.koplugin/concordance/stats/store.lua") == "concordance/stats/store.lua", "entry in a subfolder")
check(U.entryPath("knuthplass.koplugin/main.lua") == nil, "another plugin's folder rejected")
check(U.entryPath("concordance.koplugin/") == nil and U.entryPath("main.lua") == nil, "no file / no folder rejected")
check(U.entryPath("concordance.koplugin/../evil.lua") == nil and U.entryPath("concordance.koplugin/a/../../x") == nil,
    "path traversal rejected")

local good = { version = "1.0.0", url = "https://example.com/x.zip", sha256 = string.rep("a", 64) }
check(UpdateCore.validManifest(good) == good, "valid release information")
check(not UpdateCore.validManifest({ version = "1.0", url = good.url, sha256 = good.sha256 }), "bad version rejected")
check(not UpdateCore.validManifest({ version = "1.0.0", url = "http://x/x.zip", sha256 = good.sha256 }), "http rejected")
check(not UpdateCore.validManifest({ version = "1.0.0", url = good.url, sha256 = "abc" }), "short checksum rejected")

-- Settings and menu -------------------------------------------------------------

check(U.getMode() == "notify", "notify by default")
U.setMode("bogus")
check(U.getMode() == "notify", "unknown mode ignored")
local tmp = os.tmpname() -- a file; the plugin's path is beside it
local plugin = { version = "0.1.0", path = tmp .. ".koplugin" }
local items = U.menuItems(plugin)
check(items[1].text == "Check for updates (0.1.0)" and items[1].enabled_func(), "check item")
check(items[2].text_func() == "Automatic updates: notify", "mode item")
items[2].sub_item_table[3].callback()
check(U.getMode() == "install" and store.concordance_updates.mode == "install", "mode saved under the plugin's key")
check(not U.menuItems({ version = "0.1.0" })[1].enabled_func(), "no path (not loaded by KOReader): can't update")

-- Each plugin's updater is separate.
local K = UpdateCore.new{ name = "knuthplass", title = "K", repo = "o/r", settings_key = "knuthplass_updates" }
check(K.getMode() == "notify", "another plugin's mode is its own")

-- Scheduled check ----------------------------------------------------------------

U.scheduleCheck({ version = "0.1.0" })
check(#scheduled == 0, "nothing scheduled without a path")
U.scheduleCheck(plugin)
U.scheduleCheck(plugin)
check(#scheduled == 1, "one automatic check per session")

-- Check flow (network faked) ------------------------------------------------------

local manifest_calls, downloads = 0, {}
local release = { version = "0.2.0", url = good.url, sha256 = good.sha256 }
U.fetchManifest = function()
    check(in_child, "release information fetched in the subprocess")
    manifest_calls = manifest_calls + 1
    return release
end
U.fetch = function(url)
    check(in_child, "update downloaded in the subprocess")
    table.insert(downloads, url)
    return "zip\0data"
end
U.install = function(path, m, data)
    check(not in_child, "installed in the UI process")
    return path == plugin.path and m.version == release.version and m.sha256 == release.sha256 and data == "zip\0data"
end
local function exists(path)
    local f = io.open(path, "rb")
    if f then f:close() end
    return f ~= nil
end

online = false
settle()
check(jobs == 0 and manifest_calls == 0, "automatic check while offline: no network")

online = true
U.setMode("off")
U.check(plugin, false)
settle()
check(manifest_calls == 0, "automatic updates off: no network")

U.setMode("notify")
U.check(plugin, false)
check(manifest_calls == 0 and U.busy and jobs == 1, "the check returns before the request is done")
U.check(plugin, false)
check(jobs == 1, "one request at a time")
U.check(plugin, true)
check(jobs == 1 and shown[#shown].text:find("already running"), "a manual check meanwhile says so")
settle()
check(not U.busy, "not busy once done")
check(manifest_calls == 1 and shown[#shown].kind == "confirm" and shown[#shown].text:find("0.2.0"),
    "notify: offers the new version")
U.check(plugin, false)
settle()
check(manifest_calls == 1, "automatic check at most once a day")

-- Failed downloads: reported, nothing installed, and it can be tried again.
local offer = shown[#shown]
local real_fetch = U.fetch
U.fetch = function() return nil, "timeout" end
offer.ok_callback()
settle()
check(shown[#shown].text:find("Could not update") and shown[#shown].text:find("timeout") and not U.installed
    and not U.busy, "failed download reported")
U.fetch = real_fetch
child_dies = true
offer.ok_callback()
settle()
check(shown[#shown].text:find("stopped unexpectedly") and not U.busy, "a subprocess that died is reported")
child_dies = false
fork_fails = true
U.check(plugin, true)
settle()
check(shown[#shown].text:find("could not check %(no fork%)") and not U.busy, "no subprocess: reported")
fork_fails = false

store.concordance_updates.last_check = nil
U.setMode("install")
U.check(plugin, false)
settle()
check(not exists(plugin.path .. ".new.zip"), "downloaded zip removed")
check(#downloads == 1 and U.installed == "0.2.0" and #restarts == 1, "install: downloaded, installed, restart asked")
local n = #shown
U.check(plugin, true)
check(#shown == n + 1 and shown[#shown].text:find("after KOReader restarts"), "installed update waits for a restart")

-- Up to date: the plugin's extra check runs and adds to the report.
local extra = {}
local E = UpdateCore.new{ name = "knuthplass", title = "K", repo = "o/r", settings_key = "k2",
    after_check = function(_, interactive, mode, fetch, report)
        table.insert(extra, { interactive, mode, type(fetch) })
        table.insert(report, "Engine: fine.")
    end }
E.fetchManifest = function() return { version = "0.1.0", url = good.url, sha256 = good.sha256 } end
E.check(plugin, true)
settle()
check(extra[1] and extra[1][1] == true and extra[1][2] == "notify" and extra[1][3] == "function", "after_check called")
check(shown[#shown].text:find("up to date") and shown[#shown].text:find("Engine: fine."), "report includes both")

-- Failed check is reported, not thrown
E.fetchManifest = function() return nil, "no route" end
E.check(plugin, true)
settle()
check(shown[#shown].text:find("could not check %(no route%)"), "failed check reported")

os.remove(tmp)
print(string.format("updatecore: %d checks, %d failures", count, failures))
os.exit(failures == 0 and 0 or 1)
