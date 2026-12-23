-- A plain folder as settings sync's server, with the methods of
-- settings/remote.lua's clients: { type = "folder", address = <folder>,
-- versioner = <optional: path -> version>, dropbox_like = <list files with
-- their content hash, like Dropbox> }.
local Remote = require("concordance/settings/remote")
local Util = require("concordance/util")

local Folder = {}
Folder.__index = Folder

local function lfs() return require("libs/libkoreader-lfs") end

local function mkdirs(path)
    local sofar = path:sub(1, 1) == "/" and "" or "."
    for part in path:gmatch("[^/]+") do
        sofar = sofar .. "/" .. part
        if not lfs().attributes(sofar) then lfs().mkdir(sofar) end
    end
end

function Folder:full(rel) return Util.joinPath(self.dir, rel) end

function Folder:version(rel)
    local attr = lfs().attributes(self:full(rel))
    if not attr then return nil end
    return self.versioner and self.versioner(self:full(rel)) or (attr.size .. ":" .. attr.modification)
end

function Folder:get(rel, local_path)
    if not lfs().attributes(self:full(rel), "mode") then return nil, "not_found" end
    local ok, err = Util.copyFile(self:full(rel), local_path)
    if not ok then return nil, err end
    return true, self:version(rel)
end

function Folder:put(rel, local_path, opts)
    opts = opts or {}
    local current = self:version(rel)
    if (opts.version and current ~= opts.version) or (opts.create and current) then
        return nil, "conflict"
    end
    mkdirs(self:full(rel):match("^(.*)/[^/]+$"))
    local ok, err = Util.copyFile(local_path, self:full(rel))
    if not ok then return nil, err end
    return true, self:version(rel)
end

function Folder:delete(rel, opts)
    local current = self:version(rel)
    if opts and opts.version and current and current ~= opts.version then return nil, "conflict" end
    os.remove(self:full(rel))
    return true
end

function Folder:list(rel)
    local files = {}
    local function walk(sub)
        local dir = self:full(Util.joinPath(rel, sub))
        if lfs().attributes(dir, "mode") ~= "directory" then return end
        for name in lfs().dir(dir) do
            if name ~= "." and name ~= ".." then
                local child = Util.joinPath(sub, name)
                local attr = lfs().attributes(dir .. "/" .. name)
                if attr.mode == "directory" then walk(child)
                else
                    files[child] = { size = attr.size, fp = self.dropbox_like
                        and Remote.dropboxContentHash(dir .. "/" .. name, dir .. "/.hash")
                        or attr.size .. ":" .. attr.modification }
                end
            end
        end
    end
    walk("")
    return files
end

function Folder:mkdirs() return true end

function Folder:contentHash(local_path, tmp_path)
    return Remote.dropboxContentHash(local_path, tmp_path)
end

function Remote.clients.folder(server, root)
    local folder = setmetatable({ dir = server.address .. root, versioner = server.versioner,
        dropbox_like = server.dropbox_like }, Folder)
    if not server.dropbox_like then folder.contentHash = false end
    return folder
end
