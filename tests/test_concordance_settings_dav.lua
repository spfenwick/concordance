-- Settings sync against a WebDAV server that ignores If-Match (rclone serve
-- webdav): two devices syncing at the same time take turns, with a lock on
-- the server. Skipped without rclone and LuaFileSystem.
--
-- Run through scripts/test-concordance.sh.

package.path = "tests/concordance/?.lua;concordance.koplugin/?.lua;" .. package.path

local have_lfs, lfs = pcall(require, "lfs")
if not have_lfs then
    dofile("tests/concordance/skip.lua")("concordance settings (rclone)", "needs LuaFileSystem")
    return
end
local S = require("support")
package.loaded["libs/libkoreader-lfs"] = lfs
local Race = require("settings_race")
local Remote = require("concordance/settings/remote")
local Engine = require("concordance/settings/engine")
local Util = require("concordance/util")

local failures, count = 0, 0
local function check(cond, msg)
    count = count + 1
    if not cond then
        failures = failures + 1
        print("FAIL: " .. msg)
    end
end

local base = S.sh("mktemp -d"):gsub("%s+$", "")
local dav, why = S.startWebDav(base .. "/server", "u", "p")
if not dav then
    dofile("tests/concordance/skip.lua")("concordance settings (rclone)", tostring(why))
    return
end

-- Remote.request over the tests' HTTP client.
local function base64(s)
    local pipe = io.popen("printf %s " .. S.q(s) .. " | base64 -w0")
    local out = pipe:read("*a")
    pipe:close()
    return out
end
local login = base64("u:p")
local sha2 = package.loaded["ffi/sha2"]
package.loaded["ffi/sha2"] = setmetatable({ bin_to_base64 = function() return login end }, { __index = sha2 })
local http = S.Http.new()
Remote.request = function(opts)
    local headers = {}
    for k, v in pairs(opts.headers or {}) do headers[k] = v end
    local data = opts.body or (opts.source_path and Util.readFile(opts.source_path))
    if data then headers["Content-Length"] = tostring(#data) end
    local parts = {}
    local ok, code, resp = http.request{
        url = opts.url, method = opts.method, headers = headers,
        source = data and #data > 0 and function() local d = data data = nil return d end or nil,
        sink = function(chunk) if chunk then parts[#parts + 1] = chunk end return 1 end,
    }
    if not ok then return nil, code end
    local body = table.concat(parts)
    if opts.sink_path then
        local f = assert(io.open(opts.sink_path, "wb"))
        f:write(body)
        f:close()
        body = ""
    end
    return code, resp, body
end

local server = { type = "webdav", address = dav.url, username = "u", password = "p" }
local function remote(root) return assert(Remote.new(server, root)) end
local function onServer(root, path) return Util.readFile(dav.dir .. root .. "/" .. path) end

-- The server does ignore versions, or this doesn't test the lock.
do
    local file = base .. "/x"
    assert(Util.writeFile(file, "x"))
    local r = remote("/probe")
    r:mkdirs("")
    check(r:put("f", file, { version = '"none"' }) == true, "rclone writes whatever the version")
    check(r:startSending{ token = "aa", device = "A", versioned = true } and r.lock, "so there's a lock")
    local r2 = remote("/probe")
    local ok, busy, device = r2:startSending{ token = "bb", device = "B", versioned = true }
    check(not ok and busy == "busy" and device == "A", "which another device can't have too")
    r:stopSending()
    check(r2:startSending{ token = "bb", device = "B", versioned = true }, "until it's given back")
    r2:stopSending()
    local left = S.sh("ls -A " .. S.q(dav.dir .. "/probe")):gsub("%s+$", "")
    check(left == "f", "nothing left behind: " .. left)
end

local ok, points = pcall(Race.run, {
    check = check, base = base .. "/devices", remote = remote, read = onServer, stops = 14,
    start = function() Remote.LOCK_STALE = 15 * 60 end,
    -- A device that was stopped left its lock: as if it were long ago.
    afterStop = function() Remote.LOCK_STALE = -1 end,
})
Remote.LOCK_STALE = 15 * 60
check(ok, tostring(points))
check(ok and points > 40, "B syncs at every point of A's sync: " .. tostring(points))

-- A sync that was stopped: the same device goes on at once, another one is
-- told who has the lock.
do
    local devs = {}
    for _, name in ipairs({ "Kobo", "Kindle" }) do
        local kodir = base .. "/stopped/" .. name
        os.execute("mkdir -p " .. S.q(kodir .. "/settings/concordance") .. " " .. S.q(kodir .. "/styletweaks"))
        devs[name] = { name = name, kodir = kodir, paths = Engine.paths(kodir) }
        Util.writeFile(devs[name].paths.list, "/styletweaks/**\n")
        Util.writeFile(kodir .. "/styletweaks/" .. name .. ".css", name)
    end
    local function sync(dev, r)
        return Engine.sync({ paths = dev.paths, remote = r or remote("/stopped"), device = dev.name })
    end
    local dying = remote("/stopped")
    dying.put = function() error("stopped") end
    dying.stopSending = function() error("stopped") end
    pcall(sync, devs.Kobo, dying)
    check(onServer("/stopped", "sending.lock"), "a stopped sync leaves its lock")
    local r = sync(devs.Kindle)
    check(r.fatal and r.fatal:find("(Kobo) is sending its settings", 1, true), "another device waits: " .. tostring(r.fatal))
    r = sync(devs.Kobo)
    check(not r.fatal and r.uploaded == 2, "the same device goes on\n" .. r.log)
    r = sync(devs.Kindle)
    check(not r.fatal and r.uploaded == 1 and r.downloaded == 1, "then the other\n" .. r.log)
end

-- Requests that fail, or answers without dates, while the lock is taken and
-- given back. hook(opts, real): the answer instead.
do
    local real = Remote.request
    local function with(hook, fn)
        Remote.request = function(opts) return hook(opts, real) end
        local got = { pcall(fn) }
        Remote.request = real
        assert(got[1], got[2])
        return got[2], got[3], got[4], got[5]
    end
    local function failing(method)
        return function(opts)
            if opts.method == method and opts.url:find("sending.lock", 1, true) then return nil, "timeout" end
            return real(opts)
        end
    end
    for i, case in ipairs({ { "DELETE", "giving it back" }, { "GET", "reading it" }, { "MOVE", "taking it" } }) do
        local method, what = case[1], case[2]
        local root = "/failing" .. i
        local kodir = base .. root
        os.execute("mkdir -p " .. S.q(kodir .. "/settings/concordance") .. " " .. S.q(kodir .. "/styletweaks"))
        local paths = Engine.paths(kodir)
        Util.writeFile(paths.list, "/styletweaks/**\n")
        Util.writeFile(kodir .. "/styletweaks/a.css", "1")
        local function sync() return Engine.sync({ paths = paths, remote = remote(root), device = "Kobo" }) end
        local hook = failing(method)
        if method == "MOVE" then
            -- Done, but the answer is lost.
            hook = function(opts)
                if opts.method == "MOVE" then real(opts) return nil, "timeout" end
                return real(opts)
            end
        end
        with(hook, sync)
        check(onServer(root, "sending.lock"), what .. " failed: the lock is there")
        if method ~= "DELETE" then with(function() return nil, "offline" end, sync) end
        Util.writeFile(kodir .. "/styletweaks/a.css", "22")
        local r = sync()
        check(not r.fatal and r.uploaded > 0, what .. " failed: this device isn't kept waiting: " .. tostring(r.fatal))
        check(not onServer(root, "sending.lock") and not Util.readFile(paths.lock), what .. " failed: gone afterwards")
    end

    local function without(...)
        local names = { ... }
        return function(opts)
            local code, resp, body = real(opts)
            if type(resp) == "table" then for _, name in ipairs(names) do resp[name] = nil end end
            return code, resp, body
        end
    end
    local function take(root, token)
        local r = remote(root)
        return r:startSending{ token = token, device = token, versioned = true }
    end
    for i, names in ipairs({ { "date" }, { "date", "last-modified" } }) do
        local root = "/undated" .. i
        local what = "without " .. table.concat(names, " and ") .. ": "
        check(with(without(unpack(names)), function() return take(root, "aa") end), what .. "a lock")
        local ok, err, device, undated = with(without(unpack(names)), function() return take(root, "bb") end)
        check(not ok and err == "busy" and device == "aa", what .. "one in use isn't taken over")
        check((undated == true) == (i == 2), what .. "whether its age can be told")
        Remote.LOCK_STALE = -1
        ok = with(without(unpack(names)), function() return take(root, "cc") end)
        Remote.LOCK_STALE = 15 * 60
        check((ok == true) == (i == 1), what .. "an old one is taken over only if it's known to be old")
        local left = S.sh("ls -A " .. S.q(dav.dir .. root)):gsub("%s+$", "")
        check(left == "sending.lock", what .. "nothing else left: " .. left)
    end
end

dav.stop()
os.execute("rm -rf " .. S.q(base))
print(string.format("concordance settings (rclone): %d checks, %d failures", count, failures))
if failures > 0 then os.exit(1) end
