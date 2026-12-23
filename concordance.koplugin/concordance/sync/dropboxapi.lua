--[[--
Dropbox's HTTP API, as Concordance uses it: the login, RPC calls, uploads
and downloads, shared by settings sync (settings/remote.lua) and the
statistics and annotation sync's transport (sync/dropbox.lua).

    local api = DropboxApi.new{
        server = <Cloud storage's server>, -- address, password: see auth()
        request = function(opts) ... end,   -- see below
        base64 = function(s) ... end,
        sleep = function(seconds) ... end,  -- optional: waits before a retry
    }
    api:auth()                              -> true | nil, err
    api:rpc(endpoint, args)                 -> code, data, body | nil, err
    api:download(path, local_path)          -> code, result, body | nil, err
    api:listFolder(args, each)              -> code, data, body, page | nil, err
                                               (every page: see there)
    api:upload(local_path, args)            -> code, data, body | nil, err
                                               (args: Dropbox's, with path)

`request(opts)` sends one HTTP request. opts: url, method, headers, body
(a string), source_path (upload a file), sink_path (download into a file).
It returns code (a number), headers (lower-case keys), body; or nil, err.
Http.requester makes one (sync/http.lua).

`path` is Dropbox's: "/a/b", or "" for the root. data is the response's
JSON (an empty table if it had none). For download, result is the
Dropbox-API-Result header's JSON, and the file is written only on a 200
(on an error it's removed, and body holds what the server said).

A call is sent again when Dropbox asks to wait (429, or
too_many_write_operations: nothing was written), at most MAX_TRIES times,
and once with a new token after an expired one (401). Credentials only go
into the Authorization header and are never logged or put in errors.
--]]

local Codec = require("concordance/core/codec")
local Util = require("concordance/util")

local DropboxApi = {}
DropboxApi.__index = DropboxApi

DropboxApi.API = "https://api.dropboxapi.com/2/"
DropboxApi.CONTENT = "https://content.dropboxapi.com/2/"
DropboxApi.TOKEN = "https://api.dropbox.com/oauth2/token"
--- Tries of one call when Dropbox asks to wait.
DropboxApi.MAX_TRIES = 4
--- The longest wait before a retry, in seconds, whatever Retry-After says.
DropboxApi.MAX_WAIT = 30

--- JSON in ASCII, everything else as \u escapes: Dropbox-API-Arg is an
-- HTTP header.
function DropboxApi.encode(v)
    return (Codec.encode(v):gsub("[\127-\255]+", function(s)
        local out, i = {}, 1
        while i <= #s do
            local c = s:byte(i)
            local len = c < 0x80 and 1 or c < 0xE0 and 2 or c < 0xF0 and 3 or 4
            local cp = len == 1 and c or c % 2 ^ (7 - len)
            for k = 1, len - 1 do cp = cp * 64 + (s:byte(i + k) or 0x80) % 64 end
            if cp < 0x10000 then
                out[#out + 1] = string.format("\\u%04x", cp)
            else
                cp = cp - 0x10000
                out[#out + 1] = string.format("\\u%04x\\u%04x", 0xD800 + math.floor(cp / 0x400), 0xDC00 + cp % 0x400)
            end
            i = i + len
        end
        return table.concat(out)
    end))
end

--- JSON from Dropbox: the value, or nil and an error.
function DropboxApi.decode(s)
    return Codec.decode(s, true)
end
local decode = DropboxApi.decode

function DropboxApi.new(opts)
    local self = setmetatable({}, DropboxApi)
    self.server = assert(opts.server, "server")
    self.request = assert(opts.request, "request")
    self.base64 = assert(opts.base64, "base64")
    self.sleep = opts.sleep or function() end
    return self
end

--- What a Dropbox error says (its error_summary), or the text itself.
function DropboxApi.summary(data, text)
    return (type(data) == "table" and type(data.error_summary) == "string" and data.error_summary) or text or ""
end

--- Whether an error summary says the path isn't there.
function DropboxApi.isNotFound(summary)
    return summary:find("not_found", 1, true) ~= nil
end

--- Whether an error summary says the upload clashed with a file there.
function DropboxApi.isConflict(summary)
    return summary:find("conflict", 1, true) ~= nil
end

local function urlEncode(s)
    return (s:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

--- Logs in, once: with a refresh token in password and <app key>:<app
-- secret> in address (as Cloud storage keeps them), or a long-lived token
-- in password.
function DropboxApi:auth()
    if self.token then return true end
    local server = self.server
    if server.address and server.address ~= "" then
        local code, err, resp = self.request{
            url = DropboxApi.TOKEN,
            method = "POST",
            headers = {
                ["Authorization"] = "Basic " .. self.base64(server.address),
                ["Content-Type"] = "application/x-www-form-urlencoded",
            },
            body = "grant_type=refresh_token&refresh_token=" .. urlEncode(server.password or ""),
        }
        local data = code == 200 and decode(resp or "")
        if not (type(data) == "table" and type(data.access_token) == "string" and data.access_token ~= "") then
            return nil, "Dropbox login failed (" .. tostring(code or err) .. ")"
        end
        self.token = data.access_token
        self.refreshable = true
    else
        if type(server.password) ~= "string" or server.password == "" then
            return nil, "Dropbox login failed (no token in Cloud storage)"
        end
        self.token = server.password
    end
    return true
end

-- How long Dropbox asks to wait before trying again, or nil when it doesn't.
local function waitFor(code, headers, summary)
    local ask = code == 429 or (code == 409 and summary:find("too_many_write_operations", 1, true))
    if not ask then return nil end
    local after = tonumber(type(headers) == "table" and headers["retry-after"] or nil) or 1
    return math.max(0, math.min(after, DropboxApi.MAX_WAIT))
end

-- Sends a call made by make() (opts for self.request, given the token),
-- logging in first and trying again when Dropbox asks. read(code, headers,
-- body) gives the error's summary ("" for none), then the two values to
-- return after the code.
function DropboxApi:send(make, read)
    local renewed = false
    for try = 1, DropboxApi.MAX_TRIES do
        local ok, err = self:auth()
        if not ok then return nil, err end
        local code, headers, body = self.request(make(self.token))
        if not code then return nil, headers end
        local summary, a, b = read(code, headers, body)
        if code == 401 and self.refreshable and not renewed and summary:find("expired_access_token", 1, true) then
            renewed = true
            self.token = nil
        else
            local wait = try < DropboxApi.MAX_TRIES and waitFor(code, headers, summary)
            if not wait then return code, a, b end
            self.sleep(wait)
        end
    end
    return nil, "Dropbox: no answer after " .. DropboxApi.MAX_TRIES .. " tries"
end

--- An RPC call (api.dropboxapi.com): code, data (decoded JSON), body.
function DropboxApi:rpc(endpoint, args)
    return self:send(function(token)
        return {
            url = DropboxApi.API .. endpoint,
            method = "POST",
            headers = {
                ["Authorization"] = "Bearer " .. token,
                ["Content-Type"] = "application/json",
            },
            body = DropboxApi.encode(args),
        }
    end, function(code, _, body)
        local data = decode(body or "")
        data = type(data) == "table" and data or {}
        return DropboxApi.summary(data, body), data, body
    end)
end

--- Lists a folder (args: files/list_folder's), all its pages: each(entry)
-- is called with every file and folder. Returns the last call's code, data
-- and body: 200, or the error that ended it, and which page that was (a
-- folder not found on the first isn't there; later, it went away meanwhile).
function DropboxApi:listFolder(args, each)
    local page = 1
    local code, data, body = self:rpc("files/list_folder", args)
    while code == 200 do
        for _, e in ipairs(data.entries or {}) do
            if e[".tag"] == "file" or e[".tag"] == "folder" then each(e) end
        end
        if not data.has_more then break end
        page = page + 1
        code, data, body = self:rpc("files/list_folder/continue", { cursor = data.cursor })
    end
    return code, data, body, page
end

--- Downloads path into local_path: code, result (the file's metadata), body.
function DropboxApi:download(path, local_path)
    return self:send(function(token)
        return {
            url = DropboxApi.CONTENT .. "files/download",
            method = "GET",
            headers = {
                ["Authorization"] = "Bearer " .. token,
                ["Dropbox-API-Arg"] = DropboxApi.encode({ path = path }),
            },
            sink_path = local_path,
        }
    end, function(code, headers)
        if code == 200 then
            local result = decode(type(headers) == "table" and headers["dropbox-api-result"] or "")
            return "", type(result) == "table" and result or {}, nil
        end
        -- The error went into the file.
        local text = Util.readFile(local_path) or ""
        os.remove(local_path)
        return DropboxApi.summary(decode(text), text), {}, text
    end)
end

--- Uploads local_path to args.path (args: Dropbox's upload arguments):
-- code, data (the file's metadata), body.
function DropboxApi:upload(local_path, args)
    return self:send(function(token)
        return {
            url = DropboxApi.CONTENT .. "files/upload",
            method = "POST",
            headers = {
                ["Authorization"] = "Bearer " .. token,
                ["Content-Type"] = "application/octet-stream",
                ["Dropbox-API-Arg"] = DropboxApi.encode(args),
            },
            source_path = local_path,
        }
    end, function(code, _, body)
        local data = decode(body or "")
        data = type(data) == "table" and data or {}
        return DropboxApi.summary(data, body), data, body
    end)
end

return DropboxApi
