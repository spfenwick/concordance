-- Exercises concordance/sync/keepalive.lua, the sync's HTTP client that keeps
-- its connection open, with WebDav against a local WebDAV server (rclone):
-- requests share one connection, bodies and downloads arrive whole, and a
-- connection the server closed while idle is replaced and the request sent
-- again.
--
-- Uses KOReader's LuaSocket from an emulator build (KOREADER_EMULATOR, or
-- ../koreader/koreader-emulator-*/koreader), or else the system's (Debian and
-- Ubuntu: lua-socket); skipped without either, or without rclone.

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

local skip = dofile("tests/concordance/skip.lua")
if sh("command -v rclone") == "" then
    skip("concordance keep-alive test", "needs rclone")
    return
end
local ko = emulator()
if ko then
    package.path = ko .. "/common/?.lua;" .. package.path
    package.cpath = ko .. "/common/?.so;" .. ko .. "/libs/?.so;" .. package.cpath
end
if not pcall(require, "socket.http") then
    skip("concordance keep-alive test", "needs LuaSocket: a KOReader emulator build, or lua-socket")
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

-- Interim responses before the real one (102 and 103 as well as 100), and
-- the Host header without a login the URL holds.
do
    local lib = require("socket.http")
    local real = lib.open
    local sent
    lib.open = function()
        local answers = { { 103, "HTTP/1.1 103 Early Hints" }, { 102, "HTTP/1.1 102 Processing" }, { 200, "HTTP/1.1 200 OK" } }
        return {
            sendrequestline = function() end,
            sendheaders = function(_, h) sent = h end,
            receivestatusline = function() local a = table.remove(answers, 1); return a[1], a[2] end,
            receiveheaders = function() return { ["content-length"] = "2" } end,
            receivebody = function(_, _, sink) sink("ok") end,
            close = function() end,
        }
    end
    local parts = {}
    local ok, code = KeepAlive.new().request{ url = "http://me:p@example.invalid:8080/x", method = "GET",
        sink = function(c) if c then parts[#parts + 1] = c end return 1 end }
    lib.open = real
    check(ok and code == 200 and table.concat(parts) == "ok", "interim responses are passed over: " .. tostring(code))
    check(sent and sent.host == "example.invalid:8080", "no login in the Host header: " .. tostring(sent and sent.host))
end

-- A server that isn't there: an error, not a hang or a crash.
http.close()
-- Settings sync's own requests (settings/remote.lua), over the same LuaSocket.
do
    package.loaded["socketutil"] = package.loaded["socketutil"] or { FILE_BLOCK_TIMEOUT = 15, FILE_TOTAL_TIMEOUT = 60,
        set_timeout = function() end, reset_timeout = function() end }
    local Remote = require("concordance/settings/remote")
    local mime = require("mime")
    local remote = Remote.new({ type = "webdav", address = server.url, username = "u", password = "p" }, "/KOReader/Files")
    if not pcall(remote.authHeaders, remote) then
        package.loaded["ffi/sha2"] = { bin_to_base64 = function(s) return (mime.b64(s)) end }
    end
    local empty = tmp .. "/empty"
    S.writeFile(empty, "")
    check(remote:startSending{ token = "aa", device = "Kobo", versioned = true } and remote.lock, "settings: locked")
    check(remote:mkdirs("files/a b") and remote:put("files/a b/f", up, { create = true })
        and remote:put("files/a b/empty", empty, {}), "settings: uploads")
    local down = tmp .. "/settings-down"
    local got, version = remote:get("files/a b/f", down)
    check(got and version and S.readFile(down) == body, "settings: a download, whole")
    check(remote:get("files/a b/empty", down) and S.readFile(down) == "", "settings: an empty file")
    local none, why = remote:get("files/none", down)
    check(not none and why == "not_found", "settings: a missing file: " .. tostring(why))
    local files = remote:list("files")
    check(files and files["a b/f"] and files["a b/f"].size == #body, "settings: listed")
    check(remote:delete("files/a b/f") and remote:keepSending(true), "settings: deleted")
    remote:stopSending()
    check(S.readFile(tmp .. "/server/KOReader/Files/sending.lock") == nil, "settings: the lock given back")
end

server.stop()
S.sleep(0.3)
local gone, gerr = dav:get("devices/f1", tmp .. "/gone")
check(not gone and gerr ~= nil, "server gone: an error (" .. tostring(gerr) .. ")")

S.rmrf(tmp)
print(string.format("concordance keep-alive test: %d checks, %d failures", count, failures))
if failures > 0 then os.exit(1) end
