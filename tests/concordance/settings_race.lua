--[[
Two devices syncing settings at the same time: device B syncs at every point
of A's sync in turn (before its first request to the server, before its
second, and so on), and no edit may be lost. Run against a folder that
checks versions (test_concordance_settings.lua) and a WebDAV server that
doesn't, rclone (test_concordance_settings_dav.lua).

    Race.run{
        check = function(cond, msg), base = folder for the devices,
        remote = function(root) -> a new remote,
        read = function(root, path) -> a file on the server, or nil,
        start = optional, called before each history,
        afterStop = optional, called once B, stopped part way, is long gone }
    -> how many points there were
--]]

local Engine = require("concordance/settings/engine")

local Race = {}

local METHODS = { "get", "put", "delete", "list", "mkdirs", "startSending", "keepSending", "stopSending" }

local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

local function write(path, data)
    os.execute("mkdir -p " .. q(path:match("^(.*)/[^/]+$")))
    local f = assert(io.open(path, "w"))
    f:write(data)
    f:close()
end

local function read(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

-- remote, with before(n) called before its nth request.
local function counted(remote, before)
    local n = 0
    for _, name in ipairs(METHODS) do
        local real = remote[name]
        if real then
            remote[name] = function(self, ...)
                -- Not the requests it makes itself while making one.
                if self.inside then return real(self, ...) end
                n = n + 1
                before(n)
                self.inside = true
                local r = { pcall(real, self, ...) }
                self.inside = false
                if not r[1] then error(r[2], 0) end
                return r[2], r[3], r[4]
            end
        end
    end
    return remote, function() return n end
end

local T = "styletweaks/t.css"

-- What A and B do before syncing at once: their version of the file (false:
-- they delete it), and what it was (false: there was none).
local CASES = {
    { name = "both change a file", was = "0\n", a = "A's\n", b = "B's edit\n" },
    { name = "both make a file", was = false, a = "A's\n", b = "B's edit\n" },
    { name = "A deletes, B changes", was = "0\n", a = false, b = "B's edit\n" },
    { name = "A changes, B deletes", was = "0\n", a = "A's\n", b = false },
    { name = "both change it the same way", was = "0\n", a = "same\n", b = "same\n" },
}

-- Whether text is a device's file, the server's, or a saved version.
local function kept(o, root, devs, text)
    if o.read(root, "files/" .. T) == text then return true end
    for _, dev in ipairs(devs) do
        if read(dev.kodir .. "/" .. T) == text then return true end
        local pipe = io.popen("cat " .. q(dev.paths.conflicts) .. "/*/" .. T .. " 2>/dev/null")
        local all = pipe:read("*a")
        pipe:close()
        if all:find(text, 1, true) then return true end
    end
    return false
end

-- One history: B syncs before A's request number at (stopped before its own
-- request number b_stop, if given). Returns how many requests A made.
local function history(o, case, at, b_stop)
    Race.n = (Race.n or 0) + 1
    o.start()
    local root = "/race" .. Race.n
    local where = string.format("%s, at %d%s: ", case.name, at, b_stop and ", B stopped at " .. b_stop or "")
    local devs = {}
    for _, name in ipairs({ "A", "B" }) do
        local kodir = o.base .. "/race" .. Race.n .. "/" .. name
        local dev = { name = name, kodir = kodir, paths = Engine.paths(kodir) }
        write(dev.paths.list, "/styletweaks/**\n")
        devs[name], devs[#devs + 1] = dev, dev
    end
    local function sync(dev, opts, remote)
        return Engine.sync({ paths = dev.paths, remote = remote or o.remote(root), device = dev.name }, opts)
    end
    write(devs.A.kodir .. "/styletweaks/other.css", "other\n")
    if case.was then write(devs.A.kodir .. "/" .. T, case.was) end
    for _, dev in ipairs(devs) do
        local r = sync(dev)
        o.check(not r.fatal and #r.errors == 0, where .. "first syncs\n" .. r.log)
    end
    for _, dev in ipairs(devs) do
        local mine = case[dev.name:lower()]
        if mine then write(dev.kodir .. "/" .. T, mine) else os.remove(dev.kodir .. "/" .. T) end
    end

    local remote, requests = counted(o.remote(root), function(n)
        if n ~= at then return end
        if not b_stop then sync(devs.B) return end
        pcall(function()
            sync(devs.B, nil, (counted(o.remote(root), function(m)
                -- Gone, with nothing cleaned up: stopSending does nothing.
                if m >= b_stop then error("stopped") end
            end)))
        end)
    end)
    local r = sync(devs.A, nil, remote)
    o.check(not r.fatal or r.fatal:find("is sending its settings", 1, true), where .. "A's sync\n" .. r.log)

    local edits = {}
    for _, dev in ipairs(devs) do
        local mine = case[dev.name:lower()]
        if mine then edits[#edits + 1] = mine end
    end
    local function none_lost(when)
        for _, text in ipairs(edits) do
            o.check(kept(o, root, devs, text), where .. "lost " .. text:gsub("\n", "") .. " " .. when .. "\n" .. r.log)
        end
    end
    none_lost("after A's sync")
    -- Then they sync in turn, and the server's versions are chosen.
    if b_stop then o.afterStop() end
    for _ = 1, 2 do
        for _, dev in ipairs({ devs.B, devs.A }) do
            local r2 = sync(dev)
            o.check(not r2.fatal and #r2.errors == 0, where .. dev.name .. " syncs again\n" .. r2.log)
            local held = {}
            for _, c in ipairs(r2.held or {}) do held[#held + 1] = c.path end
            if #held > 0 then sync(dev, { resolve = "server", only = held }) end
            none_lost("after " .. dev.name .. " settles it")
        end
    end
    local final = o.read(root, "files/" .. T)
    o.check(read(devs.A.kodir .. "/" .. T) == final and read(devs.B.kodir .. "/" .. T) == final,
        where .. "both have the server's version in the end")
    o.check(final ~= nil, where .. "a change beats a deletion")
    -- (A stopped sync's may stay: the next one that sends takes it over.)
    o.check(b_stop or o.read(root, "sending.lock") == nil, where .. "no lock left")
    return requests()
end

function Race.run(o)
    o.start = o.start or function() end
    o.afterStop = o.afterStop or function() end
    local points = 0
    for _, case in ipairs(CASES) do
        local at = 1
        while true do
            local made = history(o, case, at)
            points = points + 1
            if at > made or at > 60 then break end
            at = at + 1
        end
    end
    -- B is stopped part way through sending, just before A starts.
    for stop = 2, o.stops or 10 do
        history(o, CASES[1], 1, stop)
        history(o, CASES[2], 1, stop)
        points = points + 2
    end
    return points
end

return Race
