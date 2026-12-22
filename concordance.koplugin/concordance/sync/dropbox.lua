--[[--
Dropbox transport for Concordance's statistics and annotation sync: the
same methods as sync/webdav.lua (see there), over Dropbox's API
(sync/dropboxapi.lua).

    local transport = Dropbox.new{
        server = <Cloud storage's Dropbox server>,
        http = socket.http (or sync/keepalive.lua's),
        root = "KOReader/Reading",   -- the folder, from the Dropbox root
        base64 = function(s) ... end,
        sleep = function(seconds) ... end, -- optional
        logger = logger,                   -- optional
    }

How it differs from WebDAV:

- Error codes are made to mean what NetJob expects: a missing path is 404
  (Dropbox says 409, path/not_found); any other Dropbox error is not passed
  on as 409, which NetJob takes for a missing folder.
- put_new is one upload with mode "add", autorename off and strict_conflict
  (a file already there is a conflict, even with the same contents):
  Dropbox writes a file whole or not at all, so there's no temporary name.
  If the response is lost and the upload is sent again, the second finds
  the first and says the name is taken: the segment goes up again under the
  next number, which imports to nothing new.
- Folders are made by the uploads into them: mkdir does nothing.
- Folders have no dates, so NetJob could never skip one as unchanged:
  list_tree gives devices/ and every device folder in one listing instead,
  so a sync costs one request (more if Dropbox pages it) rather than one per
  device and stream.
- etag is the file's rev, which changes with every upload.
- Names come from each entry's own name: Dropbox keeps the case of only a
  path's last part.
--]]

local DropboxApi = require("concordance/sync/dropboxapi")

local Dropbox = {}
Dropbox.__index = Dropbox

local function trimSlashes(s)
    return (s:gsub("^/+", ""):gsub("/+$", ""))
end

local function joinRel(a, b)
    a, b = trimSlashes(a or ""), trimSlashes(b or "")
    if a == "" then return b end
    if b == "" then return a end
    return a .. "/" .. b
end
Dropbox.join = joinRel

function Dropbox.new(opts)
    local self = setmetatable({}, Dropbox)
    self.root = trimSlashes(opts.root or "")
    self.log = opts.logger
    self.bytes_up, self.bytes_down, self.requests = 0, 0, 0
    self.api = DropboxApi.new{
        server = assert(opts.server, "server"),
        request = opts.request or DropboxApi.httpRequest(assert(opts.http, "http module"), self),
        base64 = assert(opts.base64, "base64"),
        sleep = opts.sleep,
    }
    return self
end

--- Dropbox's path for a path under the root: "/root/path", or "" for the
-- Dropbox root itself.
function Dropbox:path(path)
    local rel = joinRel(self.root, path)
    return rel == "" and "" or "/" .. rel
end

-- The result for an error: nil, a message, and the code NetJob is to see.
function Dropbox:fail(what, path, code, data, body)
    if not code then
        if self.log then self.log.warn("Concordance: Dropbox", what, path, "failed:", tostring(data)) end
        return nil, tostring(data)
    end
    local summary = DropboxApi.summary(data, body)
    if code == 409 and DropboxApi.isNotFound(summary) then return nil, "not found", 404 end
    if self.log then self.log.dbg("Concordance: Dropbox", what, path, "->", code, summary) end
    local msg = string.format("HTTP %d%s", code, summary ~= "" and (" " .. summary:sub(1, 200)) or "")
    -- Any other endpoint error isn't a missing folder.
    return nil, msg, code ~= 409 and code or nil
end

local function entry(e)
    local is_dir = e[".tag"] == "folder"
    return {
        name = e.name,
        is_dir = is_dir,
        size = not is_dir and tonumber(e.size) or nil,
        etag = not is_dir and e.rev or nil,
        modified = not is_dir and e.server_modified or nil,
    }
end

function Dropbox:list(path)
    local p = self:path(path)
    local code, data, body = self.api:rpc("files/list_folder", { path = p })
    local entries = {}
    while true do
        if code ~= 200 then return self:fail("list", p, code, data, body) end
        for _, e in ipairs(data.entries or {}) do
            if (e[".tag"] == "file" or e[".tag"] == "folder") and type(e.name) == "string" then
                entries[#entries + 1] = entry(e)
            end
        end
        if not data.has_more then break end
        code, data, body = self.api:rpc("files/list_folder/continue", { cursor = data.cursor })
    end
    return entries
end

--- The folder at path and every folder in it, in one listing (recursive,
-- paged): { entries = path's own, children = { [folder's name] = its
-- entries } }. Deeper folders aren't given. Errors as list().
function Dropbox:list_tree(path)
    local p = self:path(path)
    -- What's below p in a path_lower: the part after as many folders as p
    -- has. Not by comparing it with p:lower(), which leaves É as it is where
    -- Dropbox has é.
    local _, depth = p:gsub("/", "")
    local below_p = "^" .. ("/[^/]*"):rep(depth) .. "/(.+)$"
    local code, data, body = self.api:rpc("files/list_folder", { path = p, recursive = true })
    local top, below = {}, {} -- below: folder's lower-case name -> entries
    local names = {}          -- folder's lower-case name -> its name
    while true do
        if code ~= 200 then return self:fail("list", p, code, data, body) end
        for _, e in ipairs(data.entries or {}) do
            local lower = type(e.path_lower) == "string" and e.path_lower or ""
            local rel = lower:match(below_p)
            if rel and (e[".tag"] == "file" or e[".tag"] == "folder") and type(e.name) == "string" then
                -- path_lower for where it is; its own name for its case.
                local dir, leaf = rel:match("^([^/]+)/([^/]+)$")
                if not rel:find("/", 1, true) then
                    top[#top + 1] = entry(e)
                    if e[".tag"] == "folder" then names[rel] = e.name end
                elseif dir and leaf then
                    below[dir] = below[dir] or {}
                    table.insert(below[dir], entry(e))
                end
            end
        end
        if not data.has_more then break end
        code, data, body = self.api:rpc("files/list_folder/continue", { cursor = data.cursor })
    end
    local children = {}
    for dir, entries in pairs(below) do
        if names[dir] then children[names[dir]] = entries end
    end
    return { entries = top, children = children }
end

function Dropbox:stat(path)
    local p = self:path(path)
    local code, data, body = self.api:rpc("files/get_metadata", { path = p })
    if code ~= 200 then return self:fail("stat", p, code, data, body) end
    return { size = tonumber(data.size), etag = data.rev }
end

function Dropbox:get(path, local_path)
    local p = self:path(path)
    local code, result, body = self.api:download(p, local_path)
    if code ~= 200 then
        os.remove(local_path)
        return self:fail("download", p, code, result, body)
    end
    return true, { etag = result.rev }
end

function Dropbox:upload(path, local_path, mode)
    local p = self:path(path)
    local code, data, body = self.api:upload(local_path, {
        path = p, mode = mode, autorename = false, mute = true, strict_conflict = true,
    })
    if code == 200 then return true end
    if code == 409 and mode == "add" and DropboxApi.isConflict(DropboxApi.summary(data, body)) then
        return false
    end
    return self:fail("upload", p, code, data, body)
end

function Dropbox:put(path, local_path)
    return self:upload(path, local_path, "overwrite")
end

function Dropbox:put_new(path, local_path)
    return self:upload(path, local_path, "add")
end

function Dropbox:mkdir()
    return true -- uploads make folders
end

function Dropbox:delete(path)
    local p = self:path(path)
    local code, data, body = self.api:rpc("files/delete_v2", { path = p })
    if code == 200 then return true end
    if code == 409 and DropboxApi.isNotFound(DropboxApi.summary(data, body)) then return true end
    return self:fail("delete", p, code, data, body)
end

return Dropbox
