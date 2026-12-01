--[[--
Small helpers shared by Concordance's modules. Plain Lua: no KOReader
modules needed, so the tests and the web app's ingest can load it too.
--]]

local Util = {}

--- A file's whole contents, or nil if it can't be opened.
function Util.readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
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
