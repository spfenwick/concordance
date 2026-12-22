--[[--
An HTTP client that keeps its connection open between requests, for the
sync's subprocess: a drop-in for socket.http's request{} in WebDav (see
sync/webdav.lua), which LuaSocket's own closes after every request.

Over HTTPS that saves a TCP and TLS handshake per request: on a Kobo,
160–260 ms each against a reused connection's 0–60 ms. A first sync makes
hundreds of requests (one per segment).

    local KeepAlive = require("concordance/sync/keepalive")
    local http = KeepAlive.new()      -- one connection per scheme, host and port
    local ok, code, headers, status = http.request{ url, method, headers, source, sink }
    http.close()

The connection is LuaSocket's own (socket.http's open, sendrequestline and
the rest), with LuaSec's TLS for https (ssl.https's tcp: the same
certificate checks as socket.http's https). A request on a reused
connection that fails before any of the response arrived (the server
closed it while idle) is sent again once on a new connection, if its body
can be sent again: request{} gives `retry_source`, a function making the
source anew, for that. A response that says "Connection: close", or whose
end only the connection's end marks, closes it.
--]]

local socket = require("socket")
local url = require("socket.url")
local http = require("socket.http")
local ltn12 = require("ltn12")

local KeepAlive = {}

local function hostPort(u)
    local parsed = url.parse(u)
    local scheme = (parsed.scheme or "http"):lower()
    local port = tonumber(parsed.port) or (scheme == "https" and 443 or 80)
    local path = url.build{ path = parsed.path or "/", params = parsed.params, query = parsed.query }
    if path == "" then path = "/" end
    -- For the Host header: never with a login the URL holds.
    return scheme, parsed.host, port, path, ((parsed.authority or ""):gsub("^.*@", ""))
end

-- LuaSocket's try() throws its errors wrapped in a table.
local function message(err)
    if type(err) == "table" then err = err[1] end
    return tostring(err)
end

local function hasBody(method, code)
    if method == "HEAD" then return false end
    if code == 204 or code == 304 or (code >= 100 and code < 200) then return false end
    return true
end

function KeepAlive.new()
    local conns = {} -- "scheme://host:port" -> LuaSocket connection
    -- opened, reused: connections made, and requests on one already open.
    local self = { reused = 0, opened = 0, _conns = conns }

    local function open(scheme, host, port)
        local create
        if scheme == "https" then
            create = require("ssl.https").tcp({})
        else
            create = socket.tcp
        end
        self.opened = self.opened + 1
        return http.open(host, port, create)
    end

    local function closeConn(key)
        local h = conns[key]
        conns[key] = nil
        if h then pcall(h.close, h) end
    end

    -- One exchange on connection h. Returns code, headers, status, and
    -- whether h can be used again; errors if the connection fails (with
    -- got_response set once any of the response was read).
    local function exchange(h, reqt, path, authority, state)
        local headers = { ["host"] = authority, ["connection"] = "keep-alive",
                          ["user-agent"] = http.USERAGENT }
        for k, v in pairs(reqt.headers or {}) do headers[k:lower()] = v end
        local source = reqt.source
        if source and not headers["content-length"] then
            error("keepalive: a body needs a Content-Length")
        end
        h:sendrequestline(reqt.method or "GET", path)
        h:sendheaders(headers)
        if source then h:sendbody(headers, source) end
        local code, status, rheaders
        repeat
            code, status = h:receivestatusline()
            state.got_response = true
            if not code then error("bad status line: " .. tostring(status)) end
            rheaders = h:receiveheaders()
            -- 100 Continue, 102 Processing, 103 Early Hints: the response is
            -- still to come. 101 would be a switch to another protocol.
        until code < 100 or code > 199 or code == 101
        local close = (rheaders["connection"] or ""):lower():find("close", 1, true) ~= nil
        if hasBody(reqt.method, code) then
            local te = rheaders["transfer-encoding"]
            local chunked = te and te ~= "identity"
            if not chunked and not tonumber(rheaders["content-length"]) then close = true end
            h:receivebody(rheaders, reqt.sink or ltn12.sink.null())
        end
        return code, rheaders, status, not close
    end

    --- socket.http's request{} (a table only): returns 1, code, headers,
    -- status; or nil and an error.
    function self.request(reqt)
        local scheme, host, port, path, authority = hostPort(reqt.url)
        local key = scheme .. "://" .. tostring(host) .. ":" .. port
        for attempt = 1, 2 do
            local h = conns[key]
            local reused = h ~= nil
            if not h then
                local ok, opened = pcall(open, scheme, host, port)
                if not ok or not opened then return nil, message(opened) end
                h = opened
                conns[key] = h
            else
                self.reused = self.reused + 1
            end
            local state = {}
            local ok, code, rheaders, status, keep = pcall(exchange, h, reqt, path, authority, state)
            if ok then
                if not keep then closeConn(key) end
                return 1, code, rheaders, status
            end
            closeConn(key)
            -- Closed by the server while idle: once more, on a new connection.
            local again = attempt == 1 and reused and not state.got_response
                and (reqt.source == nil or reqt.retry_source ~= nil)
            if not again then return nil, message(code) end
            if reqt.retry_source then reqt.source = reqt.retry_source() end
        end
    end

    function self.close()
        for key in pairs(conns) do closeConn(key) end
    end

    return self
end

return KeepAlive
