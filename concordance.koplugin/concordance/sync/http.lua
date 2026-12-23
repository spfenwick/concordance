--[[--
One HTTP request over LuaSocket, as every client here sends them: settings
sync (settings/remote.lua), and the statistics and annotation sync's WebDAV
and Dropbox (sync/webdav.lua, sync/dropbox.lua).

    local request = Http.requester(http, counter)
    request(opts)  -> code (a number), headers (lower-case keys), body | nil, err

http: socket.http, sync/keepalive.lua's, or anything with the same
request{}. counter (optional): a table whose bytes_up, bytes_down and
requests are counted up.

opts: url, method, headers, and optionally
    body         what to send (a string)
    source_path  or a file to send
    sink_path    a file to download into (body is then ""); removed again if
                 it couldn't be written whole
    redirect     LuaSocket's: false not to follow redirects
    check(n)     called for each n bytes received: true, or nil and an error
                 to stop there
--]]

local Util = require("concordance/util")

local Http = {}

function Http.requester(http, counter)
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
            if not out then return nil, "can't write " .. opts.sink_path .. ": " .. tostring(finish) end
        end
        local sink = function(chunk)
            if chunk then
                counter.bytes_down = counter.bytes_down + #chunk
                if opts.check then
                    local fine, cerr = opts.check(#chunk)
                    if not fine then return nil, cerr end
                end
                if out then return out(chunk) end
                parts[#parts + 1] = chunk
            end
            return 1
        end
        counter.requests = counter.requests + 1
        local ok, code, rheaders = http.request{
            url = opts.url, method = opts.method, headers = headers,
            source = makeSource and makeSource(), sink = sink, retry_source = makeSource,
            redirect = opts.redirect,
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

return Http
