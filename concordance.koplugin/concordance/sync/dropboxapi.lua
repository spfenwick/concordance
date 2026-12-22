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
    api:upload(local_path, args)            -> code, data, body | nil, err
                                               (args: Dropbox's, with path)

`request(opts)` sends one HTTP request. opts: url, method, headers, body
(a string), source_path (upload a file), sink_path (download into a file).
It returns code (a number), headers (lower-case keys), body; or nil, err.
DropboxApi.httpRequest makes one from LuaSocket's http.request{}.

`path` is Dropbox's: "/a/b", or "" for the root. data is the response's
JSON (an empty table if it had none). For download, result is the
Dropbox-API-Result header's JSON, and the file is written only on a 200
(on an error it's removed, and body holds what the server said).

A call is sent again when Dropbox asks to wait (429, or
too_many_write_operations: nothing was written), at most MAX_TRIES times,
and once with a new token after an expired one (401). Credentials only go
into the Authorization header and are never logged or put in errors.
--]]

local Json = require("concordance/core/json")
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
        local data = code == 200 and Json.decode(resp or "")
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
            body = Json.encode(args),
        }
    end, function(code, _, body)
        local data = Json.decode(body or "")
        data = type(data) == "table" and data or {}
        return DropboxApi.summary(data, body), data, body
    end)
end

--- Downloads path into local_path: code, result (the file's metadata), body.
function DropboxApi:download(path, local_path)
    return self:send(function(token)
        return {
            url = DropboxApi.CONTENT .. "files/download",
            method = "GET",
            headers = {
                ["Authorization"] = "Bearer " .. token,
                ["Dropbox-API-Arg"] = Json.encode({ path = path }),
            },
            sink_path = local_path,
        }
    end, function(code, headers)
        if code == 200 then
            local result = Json.decode(type(headers) == "table" and headers["dropbox-api-result"] or "")
            return "", type(result) == "table" and result or {}, nil
        end
        -- The error went into the file.
        local text = Util.readFile(local_path) or ""
        os.remove(local_path)
        return DropboxApi.summary(Json.decode(text), text), {}, text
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
                ["Dropbox-API-Arg"] = Json.encode(args),
            },
            source_path = local_path,
        }
    end, function(code, _, body)
        local data = Json.decode(body or "")
        data = type(data) == "table" and data or {}
        return DropboxApi.summary(data, body), data, body
    end)
end

--- A request function (see above) over LuaSocket's http.request{} (or
-- sync/keepalive.lua's), counting into counter's bytes_up, bytes_down and
-- requests.
function DropboxApi.httpRequest(http, counter)
    counter = counter or {}
    counter.bytes_up, counter.bytes_down, counter.requests = counter.bytes_up or 0, counter.bytes_down or 0,
        counter.requests or 0
    return function(opts)
        local headers = {}
        for k, v in pairs(opts.headers or {}) do headers[k] = v end
        local src_file, makeSource
        if opts.body then
            headers["Content-Length"] = tostring(#opts.body)
            makeSource = function()
                local sent = false
                return function()
                    if sent then return nil end
                    sent = true
                    counter.bytes_up = counter.bytes_up + #opts.body
                    return opts.body
                end
            end
        elseif opts.source_path then
            local size = Util.fileSize(opts.source_path)
            if not size then return nil, "can't read " .. opts.source_path end
            headers["Content-Length"] = tostring(size)
            makeSource = function()
                if src_file then src_file:close() end
                src_file = io.open(opts.source_path, "rb")
                return function()
                    if not src_file then return nil end
                    local chunk = src_file:read(16384)
                    if chunk then
                        counter.bytes_up = counter.bytes_up + #chunk
                        return chunk
                    end
                    src_file:close()
                    src_file = nil
                    return nil
                end
            end
        elseif opts.method == "POST" then
            headers["Content-Length"] = "0"
        end
        local out, finish, parts = nil, nil, {}
        if opts.sink_path then
            out, finish = Util.fileSink(opts.sink_path)
            if not out then return nil, "can't write " .. opts.sink_path end
        end
        local sink = function(chunk)
            if chunk then
                counter.bytes_down = counter.bytes_down + #chunk
                if out then return out(chunk) end
                parts[#parts + 1] = chunk
            end
            return 1
        end
        counter.requests = counter.requests + 1
        local ok, code, rheaders = http.request{
            url = opts.url, method = opts.method, headers = headers,
            source = makeSource and makeSource(), sink = sink, retry_source = makeSource,
        }
        if src_file then src_file:close() end
        if out then
            local written, werr = finish()
            if not written then ok, code = nil, werr end
        end
        if not ok then return nil, tostring(code) end
        code = tonumber(code)
        if not code then return nil, "no response" end
        local lower = {}
        for k, v in pairs(rheaders or {}) do lower[tostring(k):lower()] = v end
        return code, lower, table.concat(parts)
    end
end

return DropboxApi
