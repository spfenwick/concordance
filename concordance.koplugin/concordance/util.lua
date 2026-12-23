--[[--
Small helpers shared by Concordance's modules. Plain Lua: no KOReader
modules needed, so the tests and the web app's ingest can load it too.
--]]

local Util = {}

--- s cut to at most `max` bytes, never in the middle of a UTF-8 character.
function Util.cutUtf8(s, max)
    if #s <= max then return s end
    -- Back to a byte that starts a character (at most 3 before): the cut
    -- goes before it.
    for at = max, math.max(0, max - 3), -1 do
        local b = s:byte(at + 1)
        if b < 0x80 or b >= 0xC0 then return s:sub(1, at) end
    end
    return s:sub(1, max) -- not UTF-8
end

--- A file's whole contents, or nil and an error if it can't be read.
function Util.readFile(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local data, rerr = f:read("*a")
    f:close()
    if not data then return nil, rerr or "couldn't read it" end
    return data
end

--- Copies a file. Returns true, or nil and an error (with the partial copy
-- removed).
function Util.copyFile(from, to)
    local src = io.open(from, "rb")
    if not src then return nil, "can't read " .. from end
    local dst = io.open(to, "wb")
    if not dst then src:close() return nil, "can't write " .. to end
    local ok, err = true, nil
    while ok do
        local chunk = src:read(65536)
        if not chunk then break end
        ok, err = dst:write(chunk)
    end
    src:close()
    local closed, close_err = dst:close()
    if not ok or not closed then
        os.remove(to)
        return nil, "can't write " .. to .. ": " .. tostring(err or close_err)
    end
    return true
end

--- Writes a file whole: into path .. temp_suffix (".tmp" by default), then
-- renamed over path, so path is never left half-written. data: a string, or
-- a list of them, written one after the other. Returns true, or nil and an
-- error (with the temporary file removed).
function Util.writeFile(path, data, temp_suffix)
    local tmp = path .. (temp_suffix or ".tmp")
    local f, err = io.open(tmp, "wb")
    if not f then return nil, err end
    -- On a full disk write() may well say it's fine, and only close() fail.
    local wok, werr = true, nil
    for _, part in ipairs(type(data) == "table" and data or { data }) do
        wok, werr = f:write(part)
        if not wok then break end
    end
    local cok, cerr = f:close()
    if not wok or not cok then
        os.remove(tmp)
        return nil, werr or cerr
    end
    local rok, rerr = os.rename(tmp, path)
    if not rok then
        os.remove(tmp)
        return nil, rerr
    end
    return true
end

--- For a download into path: a sink (as LuaSocket's: given each chunk,
-- returns 1, or nil and an error, which stops the request), and a function
-- to call when it's over: true if all of it was written, or nil and an
-- error, with the file removed. Or nil and an error if it can't be opened.
function Util.fileSink(path)
    local f, err = io.open(path, "wb")
    if not f then return nil, err end
    local failed
    local function sink(chunk)
        if failed then return nil, failed end
        if chunk then
            local ok, werr = f:write(chunk)
            if not ok then
                failed = "can't write " .. path .. ": " .. tostring(werr)
                return nil, failed
            end
        end
        return 1
    end
    local function finish()
        local ok, cerr = f:close()
        if not ok and not failed then failed = "can't write " .. path .. ": " .. tostring(cerr) end
        if failed then
            os.remove(path)
            return nil, failed
        end
        return true
    end
    return sink, finish
end

--- A file's size in bytes, or nil if it can't be opened.
function Util.fileSize(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:close()
    return size
end

--- a/b, where either may be "" (no doubled or leading slash).
function Util.joinPath(a, b)
    if a == "" then return b end
    if b == "" then return a end
    return a .. "/" .. b
end

--- s without slashes at either end.
function Util.trimSlashes(s)
    return (s:gsub("^/+", ""):gsub("/+$", ""))
end

--- joinPath of the two with their outer slashes trimmed (nil is "").
function Util.joinRel(a, b)
    return Util.joinPath(Util.trimSlashes(a or ""), Util.trimSlashes(b or ""))
end

local MONTHS = { Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6, Jul = 7, Aug = 8, Sep = 9,
    Oct = 10, Nov = 11, Dec = 12 }

--- An HTTP date (RFC 1123, as servers give them) in seconds since the
-- epoch, or nil. Not with os.time, which would use the device's time zone.
function Util.httpDate(s)
    if type(s) ~= "string" then return nil end
    local d, mon, y, h, mi, sec = s:match("(%d+) (%a%a%a) (%d%d%d%d) (%d%d):(%d%d):(%d%d)")
    local m = MONTHS[mon or ""]
    if not m then return nil end
    y, d = tonumber(y), tonumber(d)
    -- Days from the civil date (no time zones: the dates are GMT).
    local yy = m <= 2 and y - 1 or y
    local era = math.floor(yy / 400)
    local yoe = yy - era * 400
    local doy = math.floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(sec)
end

--- KOReader's translation of s, or s itself outside KOReader.
function Util.gettext(s)
    local ok, gettext = pcall(require, "gettext")
    return ok and gettext(s) or s
end

--- ffi/util's template: "%1"-style placeholders replaced by the arguments.
function Util.template(s, ...)
    local args = { ... }
    return (s:gsub("%%(%d)", function(i) return tostring(args[tonumber(i)]) end))
end

return Util
