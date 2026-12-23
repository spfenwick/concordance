--[[--
WebDAV transport for Concordance's statistics and annotation sync.

A transport is an object with:

    list(path)               -> { {name=, is_dir=, size=, etag=, modified=}, …,
                                  server_date = <the response's Date> } | nil, err, code
    stat(path)               -> { size=, etag= } | nil, err, code
    get(path, local_path)    -> true, { etag= } | nil, err, code
    put(path, local_path)    -> true | nil, err, code     (create or replace)
    put_new(path, local_path)-> true | false (name taken) | nil, err, code
    mkdir(path)              -> true (created or already there) | nil, err, code
    mkdir_root()             -> the same, for the root folder and every
                                missing folder above it (optional; without
                                it, mkdir("") is used)
    delete(path)             -> true | nil, err, code
    list_tree(path)          -> { entries = path's listing, children =
                                  { [folder name] = its listing } } | nil, err, code
                                (optional: a folder and the folders in it at
                                once; see sync/dropbox.lua. WebDAV hasn't it,
                                and skips unchanged folders by their dates)

Paths are relative to the transport's root folder, "/"-separated and not
URL-encoded. put_new never leaves a partial file under `path`: it uploads
to a temporary name in the same folder, then MOVEs it with "Overwrite: F".
A Dropbox transport could map put_new to an upload with mode "add" and
autorename off.

`http` is LuaSocket's socket.http (or anything with the same request()).
Credentials only go into the Authorization header; they are never logged.
--]]

local Codec = require("concordance/core/codec")
local Http = require("concordance/sync/http")
local Util = require("concordance/util")

local WebDav = {}
WebDav.__index = WebDav

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function base64(s)
    return ((s:gsub(".", function(c)
        local byte, bits = c:byte(), ""
        for i = 8, 1, -1 do bits = bits .. (math.floor(byte / 2 ^ (i - 1)) % 2) end
        return bits
    end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(bits)
        if #bits < 6 then return "" end
        local n = 0
        for i = 1, 6 do n = n * 2 + (bits:sub(i, i) == "1" and 1 or 0) end
        return B64:sub(n + 1, n + 1)
    end) .. ({ "", "==", "=" })[#s % 3 + 1])
end
WebDav._base64 = base64

--- A path as it goes into a URL, and back.
local function urlEncodePath(path)
    return (path:gsub("[^%w%-%._~/]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function urlDecode(s)
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

WebDav.encodePath = urlEncodePath

local ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }

-- What isn't an entity is left as it is.
local function xmlUnescape(text)
    return (text:gsub("&(#?)(%w+);", function(hash, name)
        if hash == "" then return ENTITIES[name] end
        local hex = name:match("^[xX](%x+)$")
        local n = hex and tonumber(hex, 16) or name:match("^%d+$") and tonumber(name)
        return n and n > 0 and n <= 0x10FFFF and Codec.utf8Char(n) or nil
    end))
end

local trimSlashes, joinRel = Util.trimSlashes, Util.joinRel

--- Strips user:password@ from a URL, for log messages. Up to the last @
-- before the path: a password typed as it is can hold one.
local function redact(url)
    return (url:gsub("^(%a[%w+.-]*://)[^/]*@", "%1"))
end
WebDav.redact = redact

--- A server address without the user:password@ it may hold, then that user
-- and password (nil without one), URL-decoded.
function WebDav.splitLogin(address)
    local login = address:match("^%a[%w+.-]*://([^/]*)@")
    if not login then return address end
    local user, password = login:match("^([^:]*):(.*)$")
    return redact(address), urlDecode(user or login), urlDecode(password or "")
end

--- opts: address (may hold a login, used when username is empty),
--  username, password, root (folder under address), http (socket.http), logger (optional), random (optional, () -> string)
function WebDav.new(opts)
    local self = setmetatable({}, WebDav)
    -- Without the login: the address is sent in Destination headers too.
    local address, user, password = WebDav.splitLogin(assert(opts.address, "address"))
    self.address = address:gsub("/+$", "")
    self.root = trimSlashes(opts.root or "")
    if opts.username and opts.username ~= "" then
        user, password = opts.username, opts.password or ""
    end
    if user and user ~= "" then self.auth = "Basic " .. base64(user .. ":" .. password) end
    self.log = opts.logger
    self.random = opts.random or function() return string.format("%08x", math.random(0, 0x7fffffff)) end
    self.send = Http.requester(assert(opts.http, "http module"), self) -- counts bytes_up, bytes_down, requests
    return self
end

function WebDav:url(path, is_dir)
    local rel = joinRel(self.root, path)
    local url = self.address .. "/" .. urlEncodePath(rel)
    if is_dir and url:sub(-1) ~= "/" then url = url .. "/" end
    return url
end

-- One HTTP request. opts: method, path|url, is_dir, and headers, body,
-- source_path and sink_path as in sync/http.lua.
-- Returns code, headers, body; or nil, err.
function WebDav:request(opts)
    opts.url = opts.url or self:url(opts.path or "", opts.is_dir)
    opts.headers = opts.headers or {}
    if self.auth then opts.headers["Authorization"] = self.auth end
    local code, headers, body = self.send(opts)
    if not code then
        if self.log then self.log.warn("Concordance: WebDAV", opts.method, redact(opts.url), "failed:", headers) end
        return nil, headers
    end
    if self.log and code >= 400 then
        self.log.dbg("Concordance: WebDAV", opts.method, redact(opts.url), "->", code)
    end
    return code, headers, body
end

local function fail(code, what)
    if not code then return nil, what end
    return nil, string.format("HTTP %s", tostring(code)), code
end

--- What to ask of a listing, for parseMultistatus.
WebDav.PROPFIND = '<?xml version="1.0" encoding="utf-8"?>'
    .. '<D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getcontentlength/><D:getetag/><D:getlastmodified/></D:prop></D:propfind>'

--- The path of a listing's href (or a URL): decoded, without the server,
-- nor slashes at either end.
local function hrefPath(href)
    href = xmlUnescape(href)
    href = href:gsub("^%a[%w+.-]*://[^/]*", "") -- absolute URL -> path
    return (trimSlashes(urlDecode(href)):gsub("/+", "/"))
end

WebDav.hrefPath = hrefPath

-- A propstat block whose status isn't 2xx lists properties the server
-- doesn't have for the file: their values mean nothing.
local function dropFailed(propstat)
    local code = propstat:match("<status[^>]*>%s*HTTP/%S+%s+(%d+)")
    if code and code:sub(1, 1) ~= "2" then return "" end
end

--- A listing's entries: { { path (see hrefPath), name, is_dir, size, etag,
-- modified }, … }, the folder itself among them.
local function parseMultistatus(body)
    local entries = {}
    -- Every server has its own namespace prefixes: none are needed here.
    body = body:gsub("<(/?)[%w_.-]+:", "<%1")
    for item in body:gmatch("<response[%s>].-</response>") do
        local href = item:match("<href[^>]*>%s*(.-)%s*</href>")
        if href then
            item = item:gsub("<propstat[%s>].-</propstat>", dropFailed)
            -- <getetag/>: no value; without this, the tags after it would be.
            item = item:gsub("<get%a+[^>]*/>", "")
            -- Not a property such as <iscollection>.
            local is_dir = item:find("<collection[%s/>]") ~= nil
            local size = item:match("<getcontentlength[^>]*>%s*(%d+)%s*<")
            local etag = item:match("<getetag[^>]*>%s*(.-)%s*</")
            local modified = item:match("<getlastmodified[^>]*>%s*(.-)%s*</")
            local p = hrefPath(href)
            entries[#entries + 1] = {
                path = p,
                name = p:match("([^/]+)$") or p,
                is_dir = is_dir,
                size = tonumber(size),
                etag = etag and etag ~= "" and xmlUnescape(etag) or nil,
                modified = modified ~= "" and modified or nil,
            }
        end
    end
    return entries
end
WebDav.parseMultistatus = parseMultistatus

function WebDav:propfind(path, is_dir, depth)
    local url = self:url(path, is_dir)
    local code, headers_or_err, body = self:request{
        method = "PROPFIND", url = url, body = WebDav.PROPFIND,
        headers = { ["Depth"] = depth, ["Content-Type"] = "application/xml; charset=utf-8" },
    }
    if code ~= 207 then return fail(code, headers_or_err) end
    local entries = parseMultistatus(body)
    -- The server's clock, to tell whether a folder's date can be relied on.
    entries.server_date = headers_or_err.date
    return entries, hrefPath(url)
end

function WebDav:list(path)
    local all, self_path, code = self:propfind(path, true, "1")
    if not all then return nil, self_path, code end
    local entries = { server_date = all.server_date }
    for _, e in ipairs(all) do
        if e.path ~= self_path then entries[#entries + 1] = e end
    end
    return entries
end

--- { size, etag } of one file.
function WebDav:stat(path)
    local all, err, code = self:propfind(path, false, "0")
    if not all then return nil, err, code end
    return all[1] or {}
end

function WebDav:get(path, local_path)
    local code, headers_or_err = self:request{ method = "GET", path = path, sink_path = local_path }
    if code ~= 200 then
        os.remove(local_path)
        return fail(code, headers_or_err)
    end
    return true, { etag = headers_or_err.etag }
end

function WebDav:put(path, local_path)
    local code, err = self:request{ method = "PUT", path = path, source_path = local_path }
    if not code or code < 200 or code > 299 then return fail(code, err) end
    return true
end

function WebDav:mkdir(path)
    local code, err = self:request{ method = "MKCOL", path = path, is_dir = true }
    -- 405: already exists. 301: some servers redirect to the slashed URL of an existing folder.
    if code and ((code >= 200 and code <= 299) or code == 405 or code == 301) then return true end
    return fail(code, err)
end

function WebDav:mkdir_root()
    local prefix = ""
    for part in self.root:gmatch("[^/]+") do
        prefix = prefix == "" and part or prefix .. "/" .. part
        local url = self.address .. "/" .. urlEncodePath(prefix) .. "/"
        local code, err = self:request{ method = "MKCOL", url = url }
        if not (code and ((code >= 200 and code <= 299) or code == 405 or code == 301)) then
            return fail(code, err)
        end
    end
    return true
end

function WebDav:delete(path)
    local code, err = self:request{ method = "DELETE", path = path }
    if code and ((code >= 200 and code <= 299) or code == 404) then return true end
    return fail(code, err)
end

function WebDav:put_new(path, local_path)
    local dir = path:match("^(.*)/[^/]+$") or ""
    local tmp = joinRel(dir, ".upload-" .. self.random() .. ".part")
    local ok, err, ecode = self:put(tmp, local_path)
    if not ok then
        self:delete(tmp)
        return nil, err, ecode
    end
    local code, merr = self:request{
        method = "MOVE", path = tmp,
        headers = { ["Destination"] = self:url(path), ["Overwrite"] = "F" },
    }
    if code and code >= 200 and code <= 299 then return true end
    self:delete(tmp)
    if code == 412 then return false end
    return fail(code, merr)
end

return WebDav
