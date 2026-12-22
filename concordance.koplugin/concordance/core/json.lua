--[[--
A small JSON encoder and decoder, for the Dropbox API (settings sync and
statistics sync). Plain Lua: no KOReader modules needed.

    Json.encode(v)  -> text: strings, numbers, booleans, lists (arrays) and tables with
                       string keys (objects, keys sorted); anything else is null.
                       Text is ASCII: everything else is written as \u escapes
                       (Dropbox-API-Arg is an HTTP header).
    Json.decode(s)  -> value | nil, error
--]]

local Json = {}

-- Dropbox-API-Arg is an HTTP header, so it must be ASCII: everything else
-- is written as \u escapes.
local function utf8Codepoints(s)
    local i, n, out = 1, #s, {}
    while i <= n do
        local c = s:byte(i)
        local len = c < 0x80 and 1 or c < 0xE0 and 2 or c < 0xF0 and 3 or 4
        local cp = len == 1 and c or c % (2 ^ (7 - len))
        for k = 1, len - 1 do
            cp = cp * 64 + ((s:byte(i + k) or 0x80) % 64)
        end
        table.insert(out, cp)
        i = i + len
    end
    return out
end

local function jsonString(s)
    local out = { '"' }
    for _, cp in ipairs(utf8Codepoints(s)) do
        if cp == 34 then table.insert(out, '\\"')
        elseif cp == 92 then table.insert(out, "\\\\")
        elseif cp >= 32 and cp < 127 then table.insert(out, string.char(cp))
        elseif cp < 0x10000 then table.insert(out, string.format("\\u%04x", cp))
        else
            cp = cp - 0x10000
            table.insert(out, string.format("\\u%04x\\u%04x",
                0xD800 + math.floor(cp / 0x400), 0xDC00 + cp % 0x400))
        end
    end
    table.insert(out, '"')
    return table.concat(out)
end

--- Encode strings, numbers, booleans, tables with string keys (objects)
--- and lists (tables with [1], as arrays).
function Json.encode(v)
    local t = type(v)
    if t == "string" then return jsonString(v)
    elseif t == "number" or t == "boolean" then return tostring(v)
    elseif t == "table" then
        if v[1] ~= nil then
            local items = {}
            for _, item in ipairs(v) do table.insert(items, Json.encode(item)) end
            return "[" .. table.concat(items, ",") .. "]"
        end
        local keys = {}
        for k in pairs(v) do table.insert(keys, k) end
        table.sort(keys)
        local parts = {}
        for _, k in ipairs(keys) do
            table.insert(parts, jsonString(k) .. ":" .. Json.encode(v[k]))
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    return "null"
end

local function utf8Char(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
    end
    if cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
    end
    return string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
        0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

--- Decode JSON. Returns the value, or nil and an error.
function Json.decode(s)
    local pos = 1
    local function ws() pos = s:find("[^ \t\r\n]", pos) or #s + 1 end
    local value
    local function str()
        local out = {}
        pos = pos + 1
        while true do
            local a = s:find('["\\]', pos)
            if not a then error("unterminated string") end
            table.insert(out, s:sub(pos, a - 1))
            if s:sub(a, a) == '"' then pos = a + 1 break end
            local e = s:sub(a + 1, a + 1)
            local simple = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
            if e == "u" then
                local cp = tonumber(s:match("^%x%x%x%x", a + 2) or error("bad \\u escape"), 16)
                pos = a + 6
                if cp >= 0xD800 and cp < 0xDC00 then
                    local lo = tonumber(s:match("^\\u([dD][c-fC-F]%x%x)", pos) or "0", 16)
                    if lo > 0 then
                        cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                        pos = pos + 6
                    end
                end
                -- Half a pair on its own is no character.
                if cp >= 0xD800 and cp < 0xE000 then cp = 0xFFFD end
                table.insert(out, utf8Char(cp))
            else
                table.insert(out, simple[e] or e)
                pos = a + 2
            end
        end
        return table.concat(out)
    end
    function value()
        ws()
        local c = s:sub(pos, pos)
        if c == "{" then
            local obj = {}
            pos = pos + 1
            ws()
            if s:sub(pos, pos) == "}" then pos = pos + 1 return obj end
            while true do
                ws()
                local k = str()
                ws()
                if s:sub(pos, pos) ~= ":" then error("expected :") end
                pos = pos + 1
                obj[k] = value()
                ws()
                local d = s:sub(pos, pos)
                pos = pos + 1
                if d == "}" then return obj end
                if d ~= "," then error("expected , or }") end
            end
        elseif c == "[" then
            local arr = {}
            pos = pos + 1
            ws()
            if s:sub(pos, pos) == "]" then pos = pos + 1 return arr end
            while true do
                table.insert(arr, value())
                ws()
                local d = s:sub(pos, pos)
                pos = pos + 1
                if d == "]" then return arr end
                if d ~= "," then error("expected , or ]") end
            end
        elseif c == '"' then return str()
        elseif s:sub(pos, pos + 3) == "true" then pos = pos + 4 return true
        elseif s:sub(pos, pos + 4) == "false" then pos = pos + 5 return false
        elseif s:sub(pos, pos + 3) == "null" then pos = pos + 4 return nil
        else
            local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
            if not num or num == "" then error("unexpected " .. c) end
            pos = pos + #num
            return tonumber(num) or error("bad number " .. num)
        end
    end
    local ok, result = pcall(value)
    if ok then return result end
    return nil, result
end

return Json
