--[[--
The server side of Settings sync: small Dropbox and WebDAV clients with the
same methods (the tests add a plain folder: Remote.clients). Paths are
relative to the sync folder on the server and use "/".

    remote:get(path, local_path)        → true, version | nil, "not_found" or error
    remote:put(path, local_path, opts)  → true, version | nil, "conflict" or error
        opts.version: replace only if the server still has this version
        opts.create:  create only if there's no file there yet
    remote:delete(path, opts)           → true | nil, "conflict" or error (a missing file is fine)
        opts.version: delete only if the server still has this version
    remote:list(folder)                 → { [path] = { size, fp } } | nil, error
        every file under the folder, recursively; fp changes when the file does
    remote:mkdirs(folder)               → true | nil, error

Only where the server may not check opts.version and opts.create (WebDAV):

    remote:startSending(opts)           → true | nil, "busy" or error, device
        takes the lock if the server needs one (see WebDav:startSending)
        remote.maybe_locked after an error: it may have taken it all the same
    remote:keepSending(now)             → true | nil, error: still ours?
    remote:stopSending()                → whether it holds no lock any more
        gives the lock back

Logins come from KOReader's Cloud storage servers (settings/cloudstorage.lua).
This runs in a separate process during a sync, so it doesn't touch the UI.
--]]--

local DropboxApi = require("concordance/sync/dropboxapi")
local Http = require("concordance/sync/http")
local SyncDav = require("concordance/sync/webdav") -- reading listings, and logins in addresses
local Util = require("concordance/util")

local Remote = {}

-- HTTP ------------------------------------------------------------------

local fileSize = Util.fileSize

-- A URL's scheme and server (with its port), to tell whether two are the
-- same place; the login in the URL, if any, doesn't matter.
local function origin(url)
    local scheme, authority = url:match("^(%a[%w+.-]*)://([^/?#]*)")
    if not scheme then return nil end
    scheme = scheme:lower()
    local host = authority:gsub("^.*@", ""):lower()
    if not host:find(":%d+$") then host = host:gsub(":$", "") .. (scheme == "https" and ":443" or ":80") end
    return scheme .. "://" .. host, scheme
end

--- Where a redirect goes, and the headers to send there: the login only
-- goes to the same server. Returns the URL and headers, or nil when it
-- isn't to be followed (not HTTP, or from HTTPS to HTTP).
function Remote.redirect(url, location, headers)
    location = (location or ""):gsub("%s", "")
    if location == "" then return nil end
    local target
    if location:find("^%a[%w+.-]*:") then target = location
    elseif location:sub(1, 2) == "//" then target = url:match("^%a[%w+.-]*:") .. location
    elseif location:sub(1, 1) == "/" then target = url:match("^%a[%w+.-]*://[^/?#]*") .. location
    else target = url:gsub("[?#].*$", ""):match("^(.*/)") .. location end
    local from, from_scheme = origin(url)
    local to, to_scheme = origin(target)
    if not to or (to_scheme ~= "http" and to_scheme ~= "https") then return nil end
    if from_scheme == "https" and to_scheme ~= "https" then return nil end
    return target, from == to and headers or {}
end

--- The slowest a download may be, in bytes a second on average, once it has
-- taken socketutil's FILE_TOTAL_TIMEOUT. (Not that timeout alone: a big
-- dictionary may well take longer.)
Remote.MIN_SPEED = 8 * 1024
local MAX_REDIRECTS = 5

--- One HTTP request. opts: url, method, headers, body (string),
--- source_path (upload a file), sink_path (download into a file).
--- Returns code (a number), headers (lower-case keys), body; or nil, error.
--- Redirects are only followed for GET (see Remote.redirect).
--- (Replaced in the tests.)
function Remote.request(opts)
    local request = Http.requester(require("socket.http"))
    local socketutil = require("socketutil")

    local function once(url, headers)
        local received, started = 0, nil
        socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
        local code, resp_headers, body = request{
            url = url, method = opts.method, headers = headers,
            body = opts.body, source_path = opts.source_path, sink_path = opts.sink_path,
            -- LuaSocket would send the login along to any server.
            redirect = false,
            check = function(n)
                started = started or os.time()
                received = received + n
                local took = os.time() - started
                if took > socketutil.FILE_TOTAL_TIMEOUT and received / took < Remote.MIN_SPEED then
                    return nil, "too slow"
                end
                return true
            end,
        }
        socketutil:reset_timeout()
        return code, resp_headers, body
    end

    local url, headers = opts.url, opts.headers or {}
    for _ = 0, MAX_REDIRECTS do
        local code, resp_headers, body = once(url, headers)
        if not (opts.method == "GET" and (code == 301 or code == 302 or code == 303
                or code == 307 or code == 308)) then
            return code, resp_headers, body
        end
        local target, target_headers = Remote.redirect(url, resp_headers.location, headers)
        if not target then return code, resp_headers, body end
        url, headers = target, target_headers
    end
    return nil, "too many redirects"
end

local function base64(s)
    return require("ffi/sha2").bin_to_base64(s)
end

local joinPath = Util.joinPath

--- "/KOReader/Settings/" → "/KOReader/Settings"; "" and "/" → "".
local function normalizeRoot(root)
    root = (root or ""):gsub("/+$", "")
    if root ~= "" and root:sub(1, 1) ~= "/" then root = "/" .. root end
    return root
end

-- Dropbox's content hash ---------------------------------------------------

local BLOCK = 4 * 1024 * 1024
local EMPTY_SHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

local function hexToBin(hex)
    return (hex:gsub("%x%x", function(h) return string.char(tonumber(h, 16)) end))
end

local function sha256sum(cmd)
    local pipe = io.popen(cmd .. " 2>/dev/null")
    if not pipe then return nil end
    local out = pipe:read("*a") or ""
    pipe:close()
    local hash = out:match("^(%x+)")
    return hash and #hash == 64 and hash or nil
end

local function shq(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

--- The hash Dropbox lists for a file: SHA-256 of the SHA-256 of each 4 MB
--- block. With sha256sum where there is one (fast), KOReader's own
--- otherwise. tmp_path is a scratch file. Returns hex, or nil.
function Remote.dropboxContentHash(path, tmp_path)
    local size = fileSize(path)
    if not size then return nil end
    local digests = {}
    local blocks = math.ceil(size / BLOCK)
    local fast = sha256sum("printf '' | sha256sum") ~= nil
    if fast then
        for i = 0, blocks - 1 do
            local hex = sha256sum("dd if=" .. shq(path) .. " bs=" .. BLOCK .. " skip=" .. i
                .. " count=1 2>/dev/null | sha256sum")
            -- Of nothing: dd couldn't read the block.
            if not hex or hex == EMPTY_SHA256 then fast = false break end
            table.insert(digests, hexToBin(hex))
        end
    end
    if fast then
        local file = io.open(tmp_path, "wb")
        if not file then return nil end
        local wrote = file:write(table.concat(digests))
        if not file:close() or not wrote then
            os.remove(tmp_path)
            return nil
        end
        local hex = sha256sum("sha256sum " .. shq(tmp_path))
        os.remove(tmp_path)
        return hex
    end
    local ok, sha2 = pcall(require, "ffi/sha2")
    if not ok or not sha2.sha256 then return nil end
    local file = io.open(path, "rb")
    if not file then return nil end
    digests = {}
    while true do
        local block = file:read(BLOCK)
        if not block then break end
        table.insert(digests, hexToBin(sha2.sha256(block)))
    end
    file:close()
    return sha2.sha256(table.concat(digests))
end

-- Dropbox (the API: sync/dropboxapi.lua) -----------------------------------

local Dropbox = {}
Dropbox.__index = Dropbox

local summary = DropboxApi.summary

function Dropbox:path(rel)
    return joinPath(self.root, rel)
end

function Dropbox:get(rel, local_path)
    local code, result, text = self.api:download(self:path(rel), local_path)
    if code == 200 then return true, result.rev end
    if code == 409 and DropboxApi.isNotFound(summary(DropboxApi.decode(text or ""), text)) then
        return nil, "not_found"
    end
    if not code then return nil, result end
    return nil, "download failed (" .. tostring(code) .. ") " .. (text or "")
end

function Dropbox:put(rel, local_path, opts)
    opts = opts or {}
    local mode = "overwrite"
    if opts.version then
        mode = { [".tag"] = "update", update = opts.version }
    elseif opts.create then
        mode = "add"
    end
    local code, data, body = self.api:upload(local_path, {
        path = self:path(rel), mode = mode, autorename = false,
        mute = true, strict_conflict = true,
    })
    if code == 200 then return true, data.rev end
    if not code then return nil, data end
    if code == 409 and DropboxApi.isConflict(summary(data, body)) then
        return nil, "conflict"
    end
    return nil, "upload failed (" .. tostring(code) .. ") " .. (body or "")
end

function Dropbox:delete(rel, opts)
    local code, data, body = self.api:rpc("files/delete_v2",
        { path = self:path(rel), parent_rev = opts and opts.version or nil })
    if code == 200 then return true end
    if not code then return nil, data end
    if code == 409 and DropboxApi.isNotFound(summary(data, body)) then return true end
    if code == 409 and DropboxApi.isConflict(summary(data, body)) then return nil, "conflict" end
    return nil, "delete failed (" .. tostring(code) .. ") " .. summary(data, body)
end

function Dropbox:list(rel)
    local prefix = self:path(rel)
    -- Below the folder: the part after as many folders as it has. Not by
    -- comparing names: Dropbox ignores case, so the folder may be spelled
    -- differently, and lower() leaves É as it is.
    local _, depth = prefix:gsub("/", "")
    local below = "^" .. ("/[^/]*"):rep(depth) .. "/(.+)$"
    local files = {}
    local code, data, body, page = self.api:listFolder({ path = prefix, recursive = true }, function(entry)
        local path = entry[".tag"] == "file" and (entry.path_display or ""):match(below)
        if path then
            files[path] = { size = tonumber(entry.size), fp = entry.content_hash or entry.rev }
        end
    end)
    if code == 200 then return files end
    if not code then return nil, data end
    -- Only from the first page: later, it went away while it was listed.
    if page == 1 and code == 409 and DropboxApi.isNotFound(summary(data, body)) then return {} end
    return nil, "listing failed (" .. tostring(code) .. ") " .. summary(data, body)
end

function Dropbox:mkdirs()
    return true -- uploads create folders
end

function Dropbox:contentHash(local_path, tmp_path)
    return Remote.dropboxContentHash(local_path, tmp_path)
end

-- WebDAV ----------------------------------------------------------------

local WebDav = {}
WebDav.__index = WebDav

local encodePath = SyncDav.encodePath

function WebDav:url(rel)
    return self.address .. encodePath(joinPath(self.root, rel))
end

function WebDav:authHeaders(headers)
    headers = headers or {}
    if self.username and self.username ~= "" then
        headers["Authorization"] = "Basic " .. base64(self.username .. ":" .. (self.password or ""))
    end
    return headers
end

function WebDav:send(method, rel, opts)
    opts = opts or {}
    opts.url = self:url(rel)
    opts.method = method
    opts.headers = self:authHeaders(opts.headers)
    return Remote.request(opts)
end

local function etag(headers)
    local tag = headers and headers.etag
    return tag and tag:gsub("^W/", "") or nil
end

function WebDav:get(rel, local_path)
    local code, headers = self:send("GET", rel, { sink_path = local_path })
    if code == 200 then return true, etag(headers) end
    os.remove(local_path)
    if code == 404 then return nil, "not_found" end
    return nil, "download failed (" .. tostring(code or headers) .. ")"
end

function WebDav:put(rel, local_path, opts)
    opts = opts or {}
    local headers = {}
    if opts.version then
        headers["If-Match"] = opts.version
    elseif opts.create then
        headers["If-None-Match"] = "*"
    end
    local code, resp = self:send("PUT", rel, { headers = headers, source_path = local_path })
    if code == 200 or code == 201 or code == 204 then return true, etag(resp) end
    if code == 412 then return nil, "conflict" end
    return nil, "upload failed (" .. tostring(code or resp) .. ")"
end

function WebDav:delete(rel, opts)
    local version = opts and opts.version
    local code, err = self:send("DELETE", rel, { headers = version and { ["If-Match"] = version } or nil })
    if code == 200 or code == 204 or code == 404 then return true end
    if code == 412 then return nil, "conflict" end
    return nil, "delete failed (" .. tostring(code or err) .. ")"
end

function WebDav:mkdirs(rel)
    local path = ""
    for part in joinPath(self.root:gsub("^/", ""), rel):gmatch("[^/]+") do
        path = path .. "/" .. part
        if not self.made[path] then
            local code, err = Remote.request{
                -- A folder's URL ends with a slash: some servers insist.
                url = self.address .. encodePath(path) .. "/",
                method = "MKCOL",
                headers = self:authHeaders(),
            }
            -- 405: it's there already.
            if code ~= 201 and code ~= 405 and code ~= 200 then
                return nil, "couldn't create folder " .. path .. " (" .. tostring(code or err) .. ")"
            end
            self.made[path] = true
        end
    end
    return true
end

-- Sending safely -----------------------------------------------------------
--
-- Two devices sending at the same time mustn't write over each other's
-- files. Most servers see to it: they refuse a write when the file isn't
-- the version named (If-Match). Some, rclone for one, ignore that and write
-- anyway. There, a file on the server is the lock: made with a MOVE that
-- doesn't overwrite, so only one device can have it.

local LOCK = "sending.lock"
--- A lock not renewed for this long, in seconds by the server's clock, was
-- left by a sync that was cut short.
Remote.LOCK_STALE = 15 * 60
local LOCK_RENEW = 60

local httpDate = Util.httpDate

-- The lock on the server: its token and the device's name, when it was made
-- or renewed (nil if the server doesn't say), and its age (nil without the
-- server's time too). Or nil and an error ("not_found").
function WebDav:readLock()
    local code, headers, body = self:send("GET", LOCK)
    if code == 404 then return nil, "not_found" end
    if code ~= 200 then return nil, "couldn't read the lock (" .. tostring(code or headers) .. ")" end
    local token, device = (body or ""):match("^([^\n]*)\n([^\n]*)")
    local now, made = httpDate(headers.date), httpDate(headers["last-modified"])
    return { token = token or "", device = device or "", made = made, age = now and made and now - made or nil }
end

--- Before sending: checks that the server refuses writes over another
-- version, and takes the lock if it doesn't. opts: token (new for each
-- sync), mine (a set: the tokens of syncs of this device that were cut
-- short), device (its name), versioned (false when the server gives files no
-- version). Returns true; or nil and "busy" with the other device's name
-- (and true if the server doesn't say how old its lock is), or an error.
function WebDav:startSending(opts)
    self.maybe_locked = false
    local mine = opts.mine or {}
    local ok, err = self:mkdirs("")
    if not ok then return nil, err end
    if opts.versioned then
        -- A file that isn't there can't be this version: 412 if the server
        -- checks, and nothing is written.
        local probe = "check-" .. opts.token .. ".tmp"
        local code = self:send("PUT", probe, { headers = { ["If-Match"] = '"none"' }, body = "x" })
        if code == 412 then return true end
        if code and code >= 200 and code <= 299 then self:delete(probe) end
    end
    local tmp = "sending-" .. opts.token .. ".tmp"
    local lock_url = SyncDav.redact(self:url(LOCK))
    local text = opts.token .. "\n" .. (opts.device or ""):gsub("%c", " ") .. "\n"
    for _ = 1, 3 do
        local code, resp = self:send("PUT", tmp, { body = text })
        if not (code and code >= 200 and code <= 299) then
            return nil, "couldn't lock the folder (" .. tostring(code or resp) .. ")"
        end
        self.maybe_locked = true -- even if the answer doesn't arrive
        code, resp = self:send("MOVE", tmp, { headers = { ["Destination"] = lock_url, ["Overwrite"] = "F" } })
        local moved = code and code >= 200 and code <= 299
        -- 423: another device's MOVE is under way.
        if not moved and code ~= 412 and code ~= 423 then
            self:delete(tmp)
            return nil, "couldn't lock the folder (" .. tostring(code or resp) .. ")"
        end
        local lock, lock_err = self:readLock()
        if lock and lock.made and not lock.age and not moved then
            -- The server doesn't tell the time, but it has just dated this.
            local tmp_code, headers = self:send("GET", tmp)
            local now = tmp_code == 200 and httpDate(headers["last-modified"])
            lock.age = now and now - lock.made or nil
        end
        if not moved then self:delete(tmp) end
        if not lock and lock_err ~= "not_found" then return nil, lock_err end
        if lock and lock.token == opts.token then
            self.lock = { token = opts.token, text = text, checked = os.time(), renewed = os.time() }
            return true
        elseif lock then
            -- Of unknown age: it may well be in use.
            if not mine[lock.token] and (not lock.age or lock.age <= Remote.LOCK_STALE) then
                return nil, "busy", lock.device, not lock.made
            end
            self:delete(LOCK)
        end
    end
    return nil, "busy"
end

--- While sending: whether the lock, if there is one, is still this sync's.
-- Renews it now and then. now: ask the server even if it was asked just
-- before.
function WebDav:keepSending(now)
    local lock = self.lock
    if not lock then return true end
    if not now and os.time() - lock.checked < LOCK_RENEW / 2 then return true end
    local found, err = self:readLock()
    if not found and err ~= "not_found" then return nil, err end
    if not found or found.token ~= lock.token then
        self.lock = nil
        return nil, "another device took over the lock"
    end
    lock.checked = os.time()
    if lock.checked - lock.renewed >= LOCK_RENEW then
        self:send("PUT", LOCK, { body = lock.text })
        lock.renewed = lock.checked
    end
    return true
end

--- After sending. False when the lock may still be on the server: its token
-- must then be kept, or this device would wait for its own lock.
function WebDav:stopSending()
    local gone = true
    if self.lock then
        if self:keepSending(true) then
            gone = self:delete(LOCK) == true
        else
            gone = self.lock == nil -- another device's now; or it couldn't be read
        end
    end
    self.lock = nil
    return gone
end

-- Listing ------------------------------------------------------------------

-- What the server said, briefly, for an error message.
local function serverSays(body)
    local text = (body or ""):gsub("<[^>]*>", " "):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
    return text ~= "" and ": " .. text:sub(1, 200) or ""
end

function WebDav:listInto(rel, files, base_len, depth)
    local code, err, body = Remote.request{
        -- A folder's URL ends with a slash: some servers insist.
        url = self:url(rel):gsub("/*$", "/"),
        method = "PROPFIND",
        headers = self:authHeaders{ ["Depth"] = "1", ["Content-Type"] = "application/xml" },
        body = SyncDav.PROPFIND,
    }
    if code == 404 then return true end
    if code ~= 207 then
        return nil, "listing " .. joinPath(self.root, rel) .. " failed (" .. tostring(code or err) .. ")"
            .. (code and serverSays(body) or "")
    end
    local folder = SyncDav.hrefPath(self:url(rel))
    local prefix = folder == "" and "" or folder .. "/"
    for _, e in ipairs(SyncDav.parseMultistatus(body)) do
        if e.path ~= folder and e.path:sub(1, #prefix) == prefix then
            local child_rel = joinPath(rel, e.path:sub(#prefix + 1))
            if e.is_dir then
                if depth < 32 then
                    local ok, list_err = self:listInto(child_rel, files, base_len, depth + 1)
                    if not ok then return nil, list_err end
                end
            else
                files[child_rel:sub(base_len + 1)] = { size = e.size,
                    fp = e.etag or tostring(e.size) .. ":" .. (e.modified or "") }
            end
        end
    end
    return true
end

function WebDav:list(rel)
    local files = {}
    local base_len = rel == "" and 0 or #rel + 1
    local ok, err = self:listInto(rel, files, base_len, 0)
    if not ok then return nil, err end
    return files
end

-- -------------------------------------------------------------------------

--- By server type: makes its client, given the server and the folder root
-- ("/a/b", or "").
Remote.clients = {}

function Remote.clients.dropbox(server, root)
    local api = DropboxApi.new{
        server = server,
        -- Looked up at each request: the tests replace Remote.request.
        request = function(opts) return Remote.request(opts) end,
        base64 = base64,
        sleep = function(seconds)
            local ok, socket = pcall(require, "socket")
            if ok and socket.sleep then socket.sleep(seconds) end
        end,
    }
    return setmetatable({ server = server, root = root, api = api }, Dropbox)
end

function Remote.clients.webdav(server, root)
    -- A login in the address (https://user:password@…) is used when the
    -- server has no username, as in sync/webdav.lua.
    local address, username, password = SyncDav.splitLogin(server.address or "")
    if server.username and server.username ~= "" then
        username, password = server.username, server.password
    end
    return setmetatable({
        server = server, root = root, made = {}, username = username, password = password,
        address = address:gsub("/+$", ""),
    }, WebDav)
end

--- A client for a Cloud storage server under the folder root.
function Remote.new(server, root)
    local client = Remote.clients[server.type]
    if client then return client(server, normalizeRoot(root)) end
    return nil, "Settings sync doesn't support " .. tostring(server.type) .. " servers"
end

return Remote
