-- Exercises concordance/sync/keepalive.lua, the sync's HTTP client that keeps
-- its connection open, with WebDav against a local WebDAV server (rclone):
-- requests share one connection, bodies and downloads arrive whole, and a
-- connection the server closed while idle is replaced and the request sent
-- again.
--
-- Uses KOReader's LuaSocket from an emulator build (KOREADER_EMULATOR, or
-- ../koreader/koreader-emulator-*/koreader); skipped without it or rclone.

package.path = "concordance.koplugin/?.lua;tests/?.lua;" .. package.path

local function sh(cmd)
    local p = io.popen(cmd)
    local out = p:read("*a")
    p:close()
    return (out:gsub("%s+$", ""))
end
local function emulator()
    local env = os.getenv("KOREADER_EMULATOR")
    if env and env ~= "" then return env end
    local found = sh("ls -d ../koreader/koreader-emulator-*/koreader 2>/dev/null | head -1")
    return found ~= "" and found or nil
end

local ko = emulator()
if not ko or sh("command -v rclone") == "" then
    print("concordance keep-alive test: skipped (needs a KOReader emulator build and rclone)")
    return
end
package.path = ko .. "/common/?.lua;" .. package.path
package.cpath = ko .. "/common/?.so;" .. ko .. "/libs/?.so;" .. package.cpath
if not pcall(require, "socket.http") then
    print("concordance keep-alive test: skipped (KOReader's LuaSocket didn't load)")
    return
end

local S = require("concordance/support")

local failures, count = 0, 0
local function check(cond, msg)
    count = count + 1
    if not cond then
        failures = failures + 1
        print("FAIL: " .. msg)
    end
end

local KeepAlive = require("concordance/sync/keepalive")
local WebDav = require("concordance/sync/webdav")
local tmp = assert(os.getenv("CONCORDANCE_TMP"), "CONCORDANCE_TMP not set") .. "/keepalive"
S.mkdirp(tmp)
local server = assert(S.startWebDav(tmp .. "/server", "u", "p"))

local http = KeepAlive.new()
local dav = WebDav.new{ http = http, address = server.url, username = "u", password = "p", root = "KOReader/Reading" }

-- Many requests, one connection.
check(dav:mkdir_root(), "folders made")
check(dav:mkdir("devices"), "a folder made")
local body = string.rep("0123456789abcdef", 20000) -- 320 KB: more than one read
local up = tmp .. "/up.bin"
S.writeFile(up, body)
for i = 1, 20 do
    check(dav:put("devices/f" .. i, up), "upload " .. i)
end
local listed = dav:list("devices")
check(listed and #listed == 20, "all 20 listed: " .. tostring(listed and #listed))
for i = 1, 20 do
    local down = tmp .. "/down" .. i
    check(dav:get("devices/f" .. i, down) and S.readFile(down) == body, "download " .. i .. " whole")
end
local missing, _err, code = dav:get("devices/nothing", tmp .. "/none")
check(not missing and code == 404, "a 404 reported, and the connection still used after it")
check(http.opened == 1 and http.reused >= 40, "one connection for all: opened " .. http.opened .. ", reused " .. http.reused)

-- The server closes the connection while it's idle: the next request is
-- sent again on a new one, its body made anew.
local function dropConnection()
    for _, h in pairs(http._conns) do h.c:close() end
end
dropConnection()
check(dav:put("devices/after-drop", up), "an upload after the connection dropped")
check(S.readFile(server.dir .. "/KOReader/Reading/devices/after-drop") == body, "and it arrived whole")
check(http.opened == 2, "on a new connection: " .. http.opened)
dropConnection()
check(dav:get("devices/f1", tmp .. "/again") and S.readFile(tmp .. "/again") == body, "a download after a drop")

-- A server that isn't there: an error, not a hang or a crash.
http.close()
server.stop()
S.sleep(0.3)
local gone, gerr = dav:get("devices/f1", tmp .. "/gone")
check(not gone and gerr ~= nil, "server gone: an error (" .. tostring(gerr) .. ")")

S.rmrf(tmp)
print(string.format("concordance keep-alive test: %d checks, %d failures", count, failures))
if failures > 0 then os.exit(1) end
