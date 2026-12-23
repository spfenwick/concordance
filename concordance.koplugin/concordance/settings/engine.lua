--[[--
The sync itself: which files, what changed, and making both sides agree.

What's synced is what one list names, settings/concordance/sync.txt: a
pattern per line, from KOReader's folder (see Engine.compile). The list
itself is always synced, first, so the rest uses the newest one.

On the server, under the sync folder (<folder>/Files):

    manifest.tsv     every synced file with its hash, size, time and device
                     (and for files only ever pulled, the server's ID for it)
    files/           the files, laid out as in KOReader's folder

On the device, in settings/concordance/settings-sync/: state.tsv (what each
file was when this device last synced), pending.tsv and staging/ (pulled
settings waiting for the next start), conflicts/, last.log and apply.log.
cache/concordance/settings-cache.tsv keeps hashes, so unchanged files aren't
read again.

Comparing a file with its state at the last sync tells which side changed
it, so a file a device never had isn't taken as deleted there. When both
sides changed a file, it's left as it is on both (result.held) until the
user chooses which to keep: a sync with opts.resolve ("server", "here" or
"newest") and opts.only (those files) then keeps that one and saves the
other in conflicts/.

Files are sent (and deleted on the server) at the end, all together (see
send): each one that would be replaced is looked at first, and replaced only
if it's what the file list says. So two devices syncing at the same time
don't lose each other's changes: the later one starts again, and sees them.

Settings files that KOReader keeps in memory (gestures.lua and the like)
would be written over with the old values when KOReader next saves them.
So they're downloaded into staging/ and put in place the next time
KOReader starts, before any plugin has read them. Plugins, patches, fonts,
dictionaries and style tweaks are only read at the start, so they're
written straight away (see Engine.behaviour).

This runs in a separate process during a sync: no UI here.
--]]--

local Remote = require("concordance/settings/remote")
local Util = require("concordance/util")

local Engine = {}

local TEMP_SUFFIX = ".concordance-part"
local MANIFEST = "manifest.tsv"
local MANIFEST_HEADER = "#\tConcordance manifest\t3"
-- On the server, the files are in files/, by their path in KOReader's folder.
local FILES = "files"

--- The list, by its path in KOReader's folder.
Engine.LIST = "settings/concordance/sync.txt"

-- Never synced, whatever the list says ------------------------------------

-- Concordance's own folder: only its shared settings and the list are synced
-- (device.lua and state.sqlite3 are this device's own: devices sharing them
-- would share an ID).
local OWN = "settings/concordance/"
local OWN_SYNCED = { ["settings/concordance/settings.lua"] = true, [Engine.LIST] = true }
-- Not even looked through.
local SKIPPED_DIRS = { ["cache"] = true, ["settings/concordance/settings-sync"] = true }
--- Plugins that update themselves from GitHub: a sync would fight the
-- updater over their folders.
Engine.SELF_UPDATING = { "concordance.koplugin", "knuthplass.koplugin" }

--- KOReader's main settings: read when it starts, before any plugin, and
-- written back from memory when it exits. A pulled copy can't be put in
-- place early enough: KOReader would write the old values over it, and the
-- next sync send them back as newer. (defaults.custom.lua is read as early,
-- but only written when a default is changed: it syncs, a restart late.)
Engine.CORE_OWNED = { ["settings.reader.lua"] = true }

--- Why a file is never synced, or nil if it can be. Also a key to report it
-- under, once for a whole folder.
function Engine.excluded(path)
    if Engine.CORE_OWNED[path] then
        return "KOReader writes it back from memory, never synced", path
    end
    if path:sub(1, #OWN) == OWN and not OWN_SYNCED[path] then
        return "Concordance's own, never synced", path
    end
    for dir in pairs(SKIPPED_DIRS) do
        if path:sub(1, #dir + 1) == dir .. "/" then return "never synced", dir .. "/" end
    end
    for _, name in ipairs(Engine.SELF_UPDATING) do
        local dir = "plugins/" .. name .. "/"
        if path:sub(1, #dir) == dir then return "updates itself, never synced", dir end
    end
    return nil
end

-- How a pulled file is put in place ----------------------------------------

-- Written straight into place, and whether KOReader needs a restart to use
-- it. Anything else is put in place at the next start.
local DIRECT = {
    { prefix = "plugins/", restart = true },
    { prefix = "patches/", restart = true },
    { prefix = "fonts/", restart = true },
    { prefix = "data/dict/", restart = true },
    { prefix = "styletweaks/", restart = false },
}

--- staged (put in place at the next start), restart (KOReader uses the new
-- file only after a restart) for a file pulled from the server.
function Engine.behaviour(path)
    if path == Engine.LIST then return false, false end
    for _, d in ipairs(DIRECT) do
        if path:sub(1, #d.prefix) == d.prefix then return false, d.restart end
    end
    return true, true
end

local function lfs() return require("libs/libkoreader-lfs") end

local joinPath = Util.joinPath

local function dirname(path) return path:match("^(.*)/[^/]+$") or "" end

local readFile = Util.readFile

--- Writes a file whole (see Util.writeFile), through a temporary file the
-- settings sync knows to leave out.
local function writeFile(path, data)
    return Util.writeFile(path, data, TEMP_SUFFIX)
end

function Engine.mkdirs(path)
    local sofar = path:sub(1, 1) == "/" and "" or "."
    for part in path:gmatch("[^/]+") do
        sofar = sofar .. "/" .. part
        if not lfs().attributes(sofar) then
            local ok, err = lfs().mkdir(sofar)
            if not ok and not lfs().attributes(sofar) then return nil, err end
        end
    end
    return true
end

local function quote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end

local function sortedKeys(t)
    local keys = {}
    for k in pairs(t) do table.insert(keys, k) end
    table.sort(keys)
    return keys
end

-- Patterns ----------------------------------------------------------------

-- {a,b} → a, b (innermost first, so they can nest).
local function expandBraces(p)
    local s, e = p:find("{[^{}]*}")
    if not s then return { p } end
    local out = {}
    for alt in (p:sub(s + 1, e - 1) .. ","):gmatch("([^,]*),") do
        for _, x in ipairs(expandBraces(p:sub(1, s - 1) .. alt .. p:sub(e + 1))) do
            table.insert(out, x)
        end
    end
    return out
end

-- rclone's globs as a Lua pattern: ** anything, * and ? within a folder name.
local function globToLua(g)
    local out, i = {}, 1
    while i <= #g do
        local c = g:sub(i, i)
        if c == "*" then
            if g:sub(i + 1, i + 1) == "*" then
                table.insert(out, ".*")
                i = i + 2
            else
                table.insert(out, "[^/]*")
                i = i + 1
            end
        elseif c == "?" then
            table.insert(out, "[^/]")
            i = i + 1
        elseif c == "[" and g:find("]", i + 2, true) then
            local close = g:find("]", i + 2, true)
            local class = g:sub(i + 1, close - 1):gsub("^!", "^"):gsub("%%", "%%%%")
            table.insert(out, "[" .. class .. "]")
            i = close + 1
        elseif c == "\\" and i < #g then
            local n = g:sub(i + 1, i + 1)
            table.insert(out, n:match("%w") and n or "%" .. n)
            i = i + 2
        elseif c:match("[%^%$%(%)%%%.%[%]%+%-]") then
            table.insert(out, "%" .. c)
            i = i + 1
        else
            table.insert(out, c)
            i = i + 1
        end
    end
    return table.concat(out)
end

-- The folders at the start of a pattern without wildcards: only they need
-- looking through. Returns the folder, or the whole path (and true) when
-- the pattern names one file.
local function literalBase(alt)
    local base = {}
    for part in alt:gmatch("[^/]+") do
        if part:find("[%*%?%[\\]") then return table.concat(base, "/"), false end
        table.insert(base, part)
    end
    return alt, true
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- Why a pattern (after the leading /, braces expanded) can't be used, or nil.
local function badPattern(alt)
    if alt == "" then return "no file named" end
    if alt:sub(-1) == "/" then return "ends with /: use /** for the files in a folder" end
    if alt:find("[\t\r\n]") then return "tabs and line breaks can't be synced" end
    for part in (alt .. "/"):gmatch("([^/]*)/") do
        if part == "" or part == "." or part == ".." then return "not a plain path" end
    end
    return nil
end

--- Rules from the lines of the list: one rclone-style pattern per line,
--- from KOReader's folder, starting with /. # or ; start a comment. A line
--- starting with < names files that are only ever pulled from the server
--- (never uploaded, never deleted here). Lines that can't be used go in
--- rules.bad, with why.
function Engine.compile(lines)
    local rules = { sync = {}, pull = {}, bad = {} }
    for _, raw in ipairs(lines) do
        local line = trim(raw)
        if line ~= "" and not line:match("^[#;]") then
            local pull = false
            if line:sub(1, 1) == "<" then
                pull = true
                line = trim(line:sub(2))
            end
            local why
            if line:sub(1, 2) == "//" then
                why = "starts with //: list files from KOReader's folder with a single /"
            elseif line:sub(1, 1) ~= "/" then
                why = "doesn't start with /: list files from KOReader's folder, such as /settings/gestures.lua"
            end
            local found = {}
            if not why then
                for _, alt in ipairs(expandBraces(line:sub(2))) do
                    why = badPattern(alt)
                    if why then break end
                    local base, exact = literalBase(alt)
                    table.insert(found, { pattern = "^" .. globToLua(alt) .. "$", base = base, exact = exact })
                end
            end
            if why then
                table.insert(rules.bad, trim(raw) .. ": " .. why)
            else
                for _, rule in ipairs(found) do table.insert(pull and rules.pull or rules.sync, rule) end
            end
        end
    end
    return rules
end

local function matchAny(list, path)
    for _, rule in ipairs(list) do
        if path:find(rule.pattern) then return true end
    end
    return false
end

--- "pull" (a line starting with < names it: that wins) or "sync" if the
--- rules name the path, otherwise nil.
function Engine.kind(rules, path)
    if matchAny(rules.pull, path) then return "pull" end
    if matchAny(rules.sync, path) then return "sync" end
    return nil
end

function Engine.matches(rules, path)
    return Engine.kind(rules, path) ~= nil
end

local function readLines(path)
    local data = readFile(path)
    if not data then return nil end
    local lines = {}
    for line in data:gmatch("[^\r\n]+") do table.insert(lines, line) end
    return lines
end

-- Hashing -----------------------------------------------------------------

local function md5Lua(path)
    local ok, sha2 = pcall(require, "ffi/sha2")
    if not ok then return nil end
    local file = io.open(path, "rb")
    if not file then return nil end
    local append = sha2.md5()
    while true do
        local chunk = file:read(65536)
        if not chunk then break end
        append(chunk)
    end
    file:close()
    return append()
end

--- MD5 of each file (the same on every device): md5sum where there is one
--- (fast), KOReader's own otherwise. Returns { [path] = hash }.
function Engine.md5Files(paths)
    local hashes = {}
    for i = 1, #paths, 40 do
        local args = {}
        for j = i, math.min(i + 39, #paths) do table.insert(args, quote(paths[j])) end
        local pipe = io.popen("md5sum -- " .. table.concat(args, " ") .. " 2>/dev/null")
        if pipe then
            for line in pipe:lines() do
                local hash, path = line:match("^(%x+)  (.*)$")
                if hash and #hash == 32 then hashes[path] = hash end
            end
            pipe:close()
        end
    end
    for _, path in ipairs(paths) do
        if not hashes[path] then hashes[path] = md5Lua(path) end
    end
    return hashes
end

-- Tables on disk ----------------------------------------------------------

local function splitTabs(line)
    local row = {}
    for value in (line .. "\t"):gmatch("([^\t]*)\t") do table.insert(row, value) end
    return row
end

-- Tab-separated lines; paths can't hold tabs or newlines.
local function loadTsv(path, fields)
    local rows = {}
    local data = readFile(path)
    if not data then return rows end
    for line in data:gmatch("[^\n]+") do
        local row = {}
        for i, value in ipairs(splitTabs(line)) do row[fields[i] or i] = value end
        table.insert(rows, row)
    end
    return rows
end

local function saveTsv(path, rows, fields)
    local lines = {}
    for _, row in ipairs(rows) do
        local values = {}
        for _, f in ipairs(fields) do table.insert(values, tostring(row[f] or "")) end
        table.insert(lines, table.concat(values, "\t"))
    end
    return writeFile(path, table.concat(lines, "\n") .. (#lines > 0 and "\n" or ""))
end

--- Whether a path is a plain one inside KOReader's folder: no empty, "."
-- or ".." part (so no leading / either), no control characters. Paths from
-- the server (its file list, its folders) and from pending.tsv are only
-- used if they are: one with ".." could reach outside KOReader's folder,
-- or the files that are never synced.
local function safePath(path)
    if type(path) ~= "string" or path == "" or path:find("%c") then return false end
    for part in (path .. "/"):gmatch("([^/]*)/") do
        if part == "" or part == "." or part == ".." then return false end
    end
    return true
end
Engine.safePath = safePath

-- kind is "sync" or "pull" (see Engine.kind).
local STATE_FIELDS = { "kind", "path", "h" }
-- For discarding: what the state said before the pull (was; "" for nothing),
-- of the kind it's in. Entries of older versions don't have these.
local PENDING_FIELDS = { "op", "path", "kind", "was" }
local CACHE_FIELDS = { "path", "size", "mtime", "h" }

--- { [path] = { h, s, t, by, fp } }, or nil and why if it's a file list
--- from another version.
function Engine.parseManifest(text)
    local manifest = {}
    for line in (text or ""):gmatch("[^\n]+") do
        local row = splitTabs(line)
        if row[1] == "#" then
            if row[3] and row[3] ~= "3" then
                return nil, "The file list on the server is in another format (" .. tostring(row[3])
                    .. "): it's from an older version of Concordance."
            end
        elseif safePath(row[1]) and row[2] and row[2] ~= "" then
            manifest[row[1]] = { h = row[2], s = tonumber(row[3]), t = tonumber(row[4]), by = row[5],
                fp = row[6] ~= "" and row[6] or nil }
        end
    end
    return manifest
end

function Engine.formatManifest(manifest)
    local lines = { MANIFEST_HEADER }
    for _, path in ipairs(sortedKeys(manifest)) do
        local e = manifest[path]
        table.insert(lines, table.concat({ path, e.h, tostring(e.s or ""),
            tostring(e.t or ""), e.by or "", e.fp or "" }, "\t"))
    end
    return table.concat(lines, "\n") .. "\n"
end

-- Paths -------------------------------------------------------------------

function Engine.paths(kodir)
    local state = kodir .. "/settings/concordance/settings-sync"
    return {
        kodir = kodir,
        list = kodir .. "/" .. Engine.LIST,
        state = state,
        staging = state .. "/staging",
        pending = state .. "/pending.tsv",
        conflicts = state .. "/conflicts",
        log = state .. "/last.log",
        apply_log = state .. "/apply.log",
        cache = kodir .. "/cache/concordance/settings-cache.tsv",
        lock = state .. "/lock", -- the tokens of locks this device may have on the server
    }
end

--- Whether this device's list (sync.txt) is missing or names nothing (only
-- comments and blank lines).
function Engine.listEmpty(paths)
    for _, line in ipairs(readLines(paths.list) or {}) do
        if not line:match("^%s*$") and not line:match("^%s*[#;]") then return false end
    end
    return true
end

--- A first list for a device that has none: KOReader's gestures and style
-- tweaks, and ZenOS's and Athenæum's settings when they're there. Returns
-- its text.
function Engine.starterList(paths)
    local L = lfs()
    local lines = {
        "# What Concordance's settings sync keeps the same on your devices.",
        "# One pattern per line, from KOReader's folder: see Concordance's SETTINGS.md.",
        "/settings/gestures.lua",
        "/styletweaks/**",
    }
    if L.attributes(paths.kodir .. "/settings/ZenOS", "mode") == "directory" then
        table.insert(lines, "/settings/ZenOS/**")
    end
    if L.attributes(paths.kodir .. "/settings/athenaeum/shared.lua", "mode") == "file" then
        table.insert(lines, "/settings/athenaeum/shared.lua")
    end
    return table.concat(lines, "\n") .. "\n"
end

--- Writes the starter list (Engine.starterList) as this device's sync.txt.
-- Returns true, or nil and an error.
function Engine.writeStarterList(paths)
    local dir = paths.list:match("^(.*)/[^/]+$")
    if dir and lfs().attributes(dir, "mode") ~= "directory" then lfs().mkdir(dir) end
    return require("concordance/util").writeFile(paths.list, Engine.starterList(paths))
end

function Engine.isPending(paths)
    return lfs().attributes(paths.pending) ~= nil
end

local function remotePath(path) return FILES .. "/" .. path end

-- Scanning ----------------------------------------------------------------

local LINK = "a link, not synced"

-- Returns a function telling whether a path in KOReader's folder is a link
-- or in a linked folder (its first linked part, or false). Those may lead
-- anywhere, also to files never synced, so they're not synced: neither sent
-- nor written nor, as they're not found by a scan, taken as deleted here.
-- The list (sync.txt) may be one.
local function linkedCheck(kodir)
    local known = { [""] = false }
    local function linked(path)
        if known[path] == nil then
            known[path] = linked(dirname(path))
                or (lfs().symlinkattributes(kodir .. "/" .. path, "mode") == "link" and path)
        end
        return known[path]
    end
    return function(path) return path ~= Engine.LIST and linked(path) end
end

-- The files in KOReader's folder the rules name: { [path] = { size, mtime,
-- kind } }. Files named but never synced go in kept_out (why, by key). The
-- list itself is left out: it's synced on its own. Links aren't followed
-- (see linkedCheck).
local function scan(kodir, rules, kept_out)
    local files = {}
    local function consider(rel, attr)
        if rel == Engine.LIST or not safePath(rel) then return end
        local kind = Engine.kind(rules, rel)
        if not kind then return end
        local why, key = Engine.excluded(rel)
        if why then
            kept_out[key] = why
            return
        end
        files[rel] = { size = attr.size, mtime = attr.modification, kind = kind }
    end
    local walked = {}
    local function walk(rel, depth)
        if SKIPPED_DIRS[rel] or walked[rel] then return end
        walked[rel] = true
        local dir = rel == "" and kodir or kodir .. "/" .. rel
        local ok, iter, state = pcall(lfs().dir, dir)
        if not ok then return end
        for name in iter, state do
            if name ~= "." and name ~= ".." and not name:find(TEMP_SUFFIX, 1, true) then
                local child = joinPath(rel, name)
                local attr = lfs().symlinkattributes(dir .. "/" .. name)
                if attr and attr.mode == "directory" then
                    if depth < 32 then walk(child, depth + 1) end
                elseif attr and attr.mode == "link" and not SKIPPED_DIRS[child]
                        and (Engine.kind(rules, child) or Engine.kind(rules, child .. "/x")) then
                    kept_out[child] = LINK
                elseif attr and attr.mode == "file" then
                    consider(child, attr)
                end
            end
        end
    end
    local bases = {}
    for _, list in ipairs({ rules.sync, rules.pull }) do
        for _, rule in ipairs(list) do bases[rule.base] = true end
    end
    -- Sorted, a folder comes before those in it, which it covers.
    local linked = linkedCheck(kodir)
    for _, base in ipairs(sortedKeys(bases)) do
        if linked(base) then kept_out[linked(base)] = LINK end
        local attr = not linked(base) and lfs().attributes(base == "" and kodir or kodir .. "/" .. base)
        if attr and attr.mode == "directory" then
            local depth = base == "" and 0 or select(2, base:gsub("/", "")) + 1
            walk(base, depth)
        elseif attr and attr.mode == "file" then
            consider(base, attr)
        end
    end
    return files
end

-- Hashes for scanned files, from the cache where size and time match.
-- fullOf gives a file's path on the device.
local function hashScan(fullOf, files, cache, new_cache)
    local todo = {}
    for path, f in pairs(files) do
        local full = fullOf(path)
        local c = cache[full]
        if c and tonumber(c.size) == f.size and tonumber(c.mtime) == f.mtime then
            f.h = c.h
        else
            table.insert(todo, full)
        end
    end
    local hashes = Engine.md5Files(todo)
    for path, f in pairs(files) do
        local full = fullOf(path)
        f.h = f.h or hashes[full]
        if f.h then new_cache[full] = { path = full, size = f.size, mtime = f.mtime, h = f.h } end
    end
end

-- The sync ----------------------------------------------------------------

local function newResult()
    return {
        uploaded = 0, downloaded = 0, deleted_here = 0, deleted_server = 0, already_there = 0,
        conflicts = {}, held = {}, errors = {}, skipped = {}, lines = {},
        restart = false, pending = false,
    }
end

local function say(result, line) table.insert(result.lines, line) end

local function fail(result, path, err)
    table.insert(result.errors, path .. ": " .. tostring(err))
    say(result, "  ! " .. path .. ": " .. tostring(err))
end

-- Download a file into place whole (fonts may be in use, mapped in memory:
-- a file replaced, rather than rewritten, is safe).
local function download(ctx, path, dest)
    Engine.mkdirs(dirname(dest))
    local tmp = dest .. TEMP_SUFFIX
    os.remove(tmp)
    local ok, err = ctx.remote:get(remotePath(path), tmp)
    if not ok then
        os.remove(tmp)
        return nil, err == "not_found" and "missing on the server" or err
    end
    local hash = Engine.md5Files({ tmp })[tmp]
    local renamed, rename_err = os.rename(tmp, dest)
    if not renamed then
        os.remove(tmp)
        return nil, rename_err
    end
    return true, hash
end

local function conflictCopy(ctx, path)
    local dest = ctx.paths.conflicts .. "/" .. ctx.stamp .. "/" .. path
    Engine.mkdirs(dirname(dest))
    return dest
end

-- Files the sync leaves as they are, as they're links: said once each.
local function skipLinked(ctx, result, path)
    local link = ctx.linked(path)
    if not link then return false end
    if not ctx.linked_said[link] then
        ctx.linked_said[link] = true
        say(result, "  - " .. link .. ": " .. LINK)
    end
    return true
end

local function fullOf(ctx, path) return ctx.paths.kodir .. "/" .. path end

-- Pull a file from the server: into staging/ for the next start, or into
-- place. kind: whose state it's in. Returns ok, err and the downloaded
-- file's hash.
local function fetch(ctx, path, kind)
    if ctx.preview then return true end
    local staged = Engine.behaviour(path)
    local dest = staged and ctx.paths.staging .. "/" .. path or fullOf(ctx, path)
    local ok, hash = download(ctx, path, dest)
    if not ok then return nil, hash end
    if staged then
        table.insert(ctx.pending, { op = "copy", path = path, kind = kind, was = ctx.state[kind][path] })
    else
        ctx.placed[path] = { kind = kind, h = hash }
    end
    return true, nil, hash
end

-- Notes a change already made here (not one waiting for a restart), counted
-- in result[count]. If the sync starts again, the next try finds nothing to
-- do for it, and the result still has to tell of it.
local function doneHere(ctx, path, count, line, conflict)
    local staged, restart = Engine.behaviour(path)
    if staged or ctx.preview then return end
    local done = ctx.done
    done[count] = done[count] + 1
    if restart then done.restart = true end
    if conflict then table.insert(done.conflicts, conflict) end
    table.insert(done.lines, line)
end

-- Notes that a file deleted on another device is now deleted here too, in
-- the saved state at once: if the sync starts again, or is stopped or ends
-- with an error, the file may be put back on the server meanwhile. It must
-- then look new, not like one deleted here, which would delete it there.
local function forgetDeleted(ctx, result, path)
    ctx.placed[path] = { kind = "sync" }
    ctx.state.sync[path] = nil
    local ok, err = Engine.saveState(ctx.paths, ctx.state)
    if not ok then fail(result, path, "couldn't note that it's deleted: " .. tostring(err)) end
end

local function pulledSay(path)
    local staged = Engine.behaviour(path)
    return "  ↓ " .. path .. (staged and " (at the next start)" or "")
end

--- Both ways: L, the files here; R, the manifest's. State in ctx.state.sync.
local function syncTwoWay(ctx, result, L, R)
    local paths, preview = ctx.paths, ctx.preview
    local B = ctx.state.sync
    local newB = ctx.new_state.sync

    local all = {}
    for path in pairs(L) do all[path] = true end
    for path in pairs(R) do all[path] = true end

    -- A file the server's list doesn't know yet (the first sync, or a file
    -- put there some other way) needn't be uploaded if the same file is
    -- there already. The server's own listing tells (Dropbox's does).
    local listings = {}
    local function alreadyThere(path, l)
        if not ctx.remote.contentHash then return false end
        local dir = dirname(path)
        if listings[dir] == nil then listings[dir] = ctx.remote:list(joinPath(FILES, dir)) or false end
        local f = listings[dir] and listings[dir][dir == "" and path or path:sub(#dir + 2)]
        if not (f and f.size == l.size and f.fp) then return false end
        return ctx.remote:contentHash(fullOf(ctx, path), paths.state .. "/hash" .. TEMP_SUFFIX) == f.fp
    end

    local function pull(path, r)
        local ok, err, hash = fetch(ctx, path, "sync")
        if not ok then return nil, err end
        if hash and hash ~= r.h then
            -- Changed on the server without the manifest: take what's there.
            r.h = hash
            ctx.manifest_changed = true
        end
        local _, restart = Engine.behaviour(path)
        if restart then result.restart = true end
        return true
    end
    -- copy: where to keep the version it replaces (a conflict).
    local function push(path, l, b, copy)
        say(result, "  ↑ " .. path)
        if preview then
            result.uploaded = result.uploaded + 1
        else
            table.insert(ctx.sends, { path = path, l = l, b = b, copy = copy })
        end
        newB[path] = l.h
    end

    local function syncPath(path)
        local l, r, b = L[path], R[path], B[path]
        local lh, rh = l and l.h, r and r.h
        local full = fullOf(ctx, path)
        if skipLinked(ctx, result, path) then
            newB[path] = b
        elseif l and not lh then
            fail(result, path, "couldn't read it")
            newB[path] = b
        elseif lh == rh then
            newB[path] = lh
        elseif lh == b or (not lh and not b) then
            -- Changed on the server only.
            if rh then
                say(result, pulledSay(path))
                local ok, err = pull(path, r)
                if ok then
                    result.downloaded = result.downloaded + 1
                    doneHere(ctx, path, "downloaded", pulledSay(path))
                    newB[path] = r.h
                else
                    fail(result, path, err)
                    newB[path] = b
                end
            else
                say(result, "  ✕ " .. path .. " (deleted on another device)")
                local staged, restart = Engine.behaviour(path)
                if not preview then
                    if staged then
                        table.insert(ctx.pending, { op = "delete", path = path, kind = "sync", was = b })
                    else
                        local ok, err = os.remove(full)
                        if not ok and lfs().symlinkattributes(full) then
                            -- Still synced, or the next sync would send it
                            -- back as a new file.
                            fail(result, path, err)
                            newB[path] = b
                            return
                        end
                        forgetDeleted(ctx, result, path)
                    end
                end
                if restart then result.restart = true end
                result.deleted_here = result.deleted_here + 1
                doneHere(ctx, path, "deleted_here", "  ✕ " .. path .. " (deleted on another device)")
            end
        elseif rh == b then
            -- Changed here only.
            if lh and not rh and not b and alreadyThere(path, l) then
                ctx.foundThere(result, path, lh)
                if not preview then ctx.setRemote(path, l) end
                newB[path] = lh
            elseif lh then
                push(path, l, b)
            else
                say(result, "  ✕ " .. path .. " (deleted on the server)")
                if preview then
                    result.deleted_server = result.deleted_server + 1
                else
                    table.insert(ctx.sends, { path = path, b = b, delete = true })
                end
            end
        else
            -- Changed on both sides. A change beats a deletion. Otherwise
            -- the user chooses (ctx.resolve): until then both are left as
            -- they are, and the file stays a conflict for the next sync.
            local newer_server = rh and lh and (r.t or 0) > (l.mtime or 0)
            if lh and rh and not ctx.resolve then
                table.insert(result.held, {
                    path = path,
                    by = r.by ~= "" and r.by or nil,
                    server_time = r.t,
                    here_time = l.mtime,
                    newer = newer_server and "server" or "here",
                })
                say(result, "  ? " .. path .. ": changed here and on " .. (r.by ~= "" and r.by or "the server")
                    .. " (newer " .. (newer_server and "there" or "here") .. "), waiting for your choice")
                newB[path] = b
                return
            end
            local keep_server
            if not lh then keep_server = true
            elseif not rh then keep_server = false
            elseif ctx.resolve == "server" then keep_server = true
            elseif ctx.resolve == "here" then keep_server = false
            else keep_server = newer_server end
            local conflict = {
                path = path,
                kept = keep_server and (r.by ~= "" and r.by or "the server") or "this device",
            }
            local copy
            if lh and rh then
                if not preview then
                    copy = conflictCopy(ctx, path)
                    if keep_server then
                        local ok, err = Remote.copyFile(full, copy)
                        if not ok then
                            fail(result, path, err)
                            newB[path] = b
                            return
                        end
                    end
                    conflict.copy = copy
                end
                table.insert(result.conflicts, conflict)
                say(result, "  ! " .. path .. ": changed on both sides, kept the version from "
                    .. conflict.kept)
            end
            if keep_server then
                say(result, pulledSay(path))
                local ok, err = pull(path, r)
                if ok then
                    result.downloaded = result.downloaded + 1
                    doneHere(ctx, path, "downloaded", pulledSay(path), lh and conflict)
                    newB[path] = r.h
                else
                    fail(result, path, err)
                    newB[path] = b
                end
            else
                push(path, l, b, copy)
            end
        end
    end

    for _, path in ipairs(sortedKeys(all)) do
        if ctx.only and not ctx.only[path] then
            -- Not this sync's business: as it was.
            newB[path] = B[path]
        else
            syncPath(path)
        end
    end
end

-- Files only ever pulled (lines starting with <, such as fonts): whatever
-- is in their folders on the server. They're put there by hand, not by a
-- sync, so a file changed on the server shows only in the server's
-- listing: its size, or the server's ID for the file. The manifest has each
-- file's hash, size and ID; the first device to have a file adds it. A file
-- is downloaded when this device doesn't have the server's version and
-- didn't have it at its last sync, so files deleted or changed here stay as
-- they are. State in ctx.state.pull.
local function syncPullOnly(ctx, result, rules, L)
    -- The server's files, from the folders the < lines start with.
    local dirs = {}
    for _, rule in ipairs(rules.pull) do dirs[rule.exact and dirname(rule.base) or rule.base] = true end
    local R, listed = {}, {}
    for _, dir in ipairs(sortedKeys(dirs)) do
        local covered = false
        for done in pairs(listed) do
            if done == "" or dir:sub(1, #done + 1) == done .. "/" then covered = true end
        end
        if not covered then
            local files, err = ctx.remote:list(joinPath(FILES, dir))
            if not files then
                table.insert(result.errors, dir .. ": " .. tostring(err))
                say(result, "  ! " .. tostring(err))
                for path, h in pairs(ctx.state.pull) do ctx.new_state.pull[path] = h end
                return
            end
            listed[dir] = true
            for rel, f in pairs(files) do
                local path = joinPath(dir, rel)
                if safePath(path) and not path:find(TEMP_SUFFIX, 1, true) and path ~= Engine.LIST
                        and Engine.kind(rules, path) == "pull" and not Engine.excluded(path) then
                    R[path] = f
                end
            end
        end
    end
    local function inListed(path)
        for dir in pairs(listed) do
            if dir == "" or path:sub(1, #dir + 1) == dir .. "/" then return true end
        end
        return false
    end

    local M = ctx.manifest
    local B = ctx.state.pull
    local newB = ctx.new_state.pull
    local function changed() ctx.manifest_changed = true end

    -- Another server (the files copied from the old one) has its own IDs for
    -- them all: then files the same size as in the manifest are taken as the
    -- same files.
    local known, same = false, false
    for path, r in pairs(R) do
        local m = M[path]
        if m and m.fp and r.fp then
            known = true
            if m.fp == r.fp then same = true end
        end
    end
    local moved = known and not same
    if moved then say(result, "  (on a different server: files the same size taken as the same)") end

    -- Hashes of this device's files, where they're needed.
    local need = {}
    for path in pairs(R) do
        if skipLinked(ctx, result, path) then
            newB[path] = B[path]
            R[path] = nil
        end
    end
    for path in pairs(R) do
        local l, m = L[path], M[path]
        if l and not (m and B[path] == m.h) then need[path] = l end
    end
    hashScan(function(path) return fullOf(ctx, path) end, need, ctx.cache, ctx.new_cache)

    -- Whether a file here the same size as the server's is the same file:
    -- Dropbox's listing tells. Otherwise only for a file this device hasn't
    -- had from the server (one put here by hand before the first sync).
    local function sameAsServer(path, r, b)
        if ctx.remote.contentHash and r.fp then
            return ctx.remote:contentHash(fullOf(ctx, path), ctx.paths.state .. "/hash" .. TEMP_SUFFIX) == r.fp
        end
        return b == nil
    end
    local function add(path, l, r)
        M[path] = { h = l.h, s = r.size, t = l.mtime, by = ctx.device, fp = r.fp }
        changed()
        return l.h
    end

    for _, path in ipairs(sortedKeys(R)) do
        local r, m, l, b = R[path], M[path], L[path], B[path]
        -- The manifest's entry, if it's still the file on the server.
        if m and m.s == r.size and r.fp and m.fp ~= r.fp and (moved or not m.fp) then
            m.fp = r.fp
            changed()
        end
        if m and not (m.s == r.size and (m.fp == r.fp or not r.fp)) then
            m = nil -- changed on the server
        end
        if m and (b == m.h or (b and b == r.fp)) then
            newB[path] = m.h -- had it at the last sync
        elseif m and l and l.h == m.h then
            newB[path] = m.h -- already here
        elseif not m and b and b == r.fp then
            -- Had it at the last sync, before it was in the manifest.
            newB[path] = (l and l.h and l.size == r.size) and add(path, l, r) or b
        elseif not m and l and l.h and l.size == r.size and sameAsServer(path, r, b) then
            newB[path] = add(path, l, r) -- already here, new to the manifest
        else
            say(result, pulledSay(path))
            local ok, err, hash = fetch(ctx, path, "pull")
            if ok then
                result.downloaded = result.downloaded + 1
                doneHere(ctx, path, "downloaded", pulledSay(path))
                local _, restart = Engine.behaviour(path)
                if restart then result.restart = true end
                if hash then
                    M[path] = { h = hash, s = r.size, t = os.time(), by = ctx.device, fp = r.fp }
                    changed()
                end
                newB[path] = hash or b
            else
                fail(result, path, err)
                newB[path] = b
            end
        end
    end
    -- Files taken off the server leave the manifest (not this device).
    for path in pairs(M) do
        if not R[path] and not ctx.linked(path) and inListed(path) and Engine.kind(rules, path) == "pull" then
            M[path] = nil
            changed()
        end
    end
end

local function loadState(paths)
    local state = { sync = {}, pull = {} }
    for _, row in ipairs(loadTsv(paths.state .. "/state.tsv", STATE_FIELDS)) do
        if state[row.kind] and row.path and row.h then state[row.kind][row.path] = row.h end
    end
    return state
end

local function saveState(paths, state)
    local rows = {}
    for _, kind in ipairs({ "pull", "sync" }) do
        for _, path in ipairs(sortedKeys(state[kind])) do
            table.insert(rows, { kind = kind, path = path, h = state[kind][path] })
        end
    end
    return saveTsv(paths.state .. "/state.tsv", rows, STATE_FIELDS)
end
Engine.loadState = loadState
Engine.saveState = saveState

local function loadCache(paths)
    local cache = {}
    for _, row in ipairs(loadTsv(paths.cache, CACHE_FIELDS)) do
        if row.path then cache[row.path] = row end
    end
    return cache
end

local function saveCache(paths, cache)
    local rows = {}
    for _, path in ipairs(sortedKeys(cache)) do table.insert(rows, cache[path]) end
    return saveTsv(paths.cache, rows, CACHE_FIELDS)
end

local function writePending(paths, entries)
    local existing = loadTsv(paths.pending, PENDING_FIELDS)
    local seen = {}
    for _, e in ipairs(existing) do seen[e.path] = e end
    for _, e in ipairs(entries) do
        -- One waiting already keeps what the state said before it.
        if seen[e.path] then seen[e.path].op = e.op
        else
            table.insert(existing, e)
            seen[e.path] = e
        end
    end
    return saveTsv(paths.pending, existing, PENDING_FIELDS)
end

-- Sending -------------------------------------------------------------------

-- What's at path on the server now: { h, version, size }, left in tmp;
-- {} if there's nothing. Or nil and an error.
local function lookAt(ctx, path, tmp)
    os.remove(tmp)
    local ok, version = ctx.remote:get(remotePath(path), tmp)
    if not ok then
        os.remove(tmp)
        if version == "not_found" then return {} end
        return nil, version
    end
    local h = Engine.md5Files({ tmp })[tmp]
    if not h then return nil, "couldn't read it" end
    return { h = h, version = version, size = Util.fileSize(tmp) }
end

-- Sends ctx.sends and the file list. Returns "retry" when another device
-- synced meanwhile (nothing of its was replaced), or nil; a problem that
-- stops the sync goes in result.fatal.
local function sendAll(ctx, result)
    local remote, manifest = ctx.remote, ctx.manifest
    local newB = ctx.new_state.sync
    local tmp = ctx.paths.state .. "/server" .. TEMP_SUFFIX

    -- 1. Look at what would be replaced or deleted. It has to be a version
    -- this sync knows: the file list's, or the last synced one. Anything
    -- else came from a device that's syncing now, or one that was stopped
    -- before it saved the file list. The sync then starts again with that as
    -- the server's version, so it's asked about like any other conflict.
    local ready, unknown = {}, false
    for _, send in ipairs(ctx.sends) do
        local path, l, r = send.path, send.l, manifest[send.path]
        -- A new file needs no look where the server only makes it if it
        -- isn't there: one request less for each.
        local new = l and not r and not send.b and not remote.lock and not ctx.look_at_all
        local found, err
        if new then found = {} else found, err = lookAt(ctx, path, tmp) end
        if not found then
            fail(result, path, err)
            newB[path] = send.b
        else
            local keep = true
            send.found = found
            if not found.h then
                send.copy = nil
            elseif l and found.h == l.h then
                send.there = true
            elseif (r and found.h == r.h) or (send.b and found.h == send.b) or (l and not ctx.had_manifest) then
                if not ctx.had_manifest and not send.copy then
                    -- A folder without a file list: this device's files go
                    -- there, but what they replace is kept here.
                    send.copy = conflictCopy(ctx, path)
                    table.insert(result.conflicts, { path = path, kept = "this device", copy = send.copy })
                    say(result, "  ! " .. path .. ": another version was on the server, saved in conflicts/")
                end
                if send.copy then
                    local copied, copy_err = Remote.copyFile(tmp, send.copy)
                    if not copied then
                        fail(result, path, copy_err)
                        newB[path] = send.b
                        keep = false
                    end
                end
            else
                unknown = true
                ctx.corrected[path] = { was = r and r.h or false,
                    entry = { h = found.h, s = found.size, t = os.time(), by = "" } }
            end
            if keep then table.insert(ready, send) end
        end
        os.remove(tmp)
    end
    if unknown then return "retry" end

    -- 2. The file list has to be the one this sync started from.
    local ok, version = remote:get(MANIFEST, tmp)
    local text = ok and readFile(tmp) or nil
    os.remove(tmp)
    if not ok and version ~= "not_found" then
        result.fatal = "Couldn't reach the server: " .. tostring(version)
        return nil
    end
    if text ~= ctx.manifest_text then return "retry" end
    if not ok then version = nil end

    -- 3. The files, each only if it's still the version looked at.
    for _, send in ipairs(ready) do
        local path, l = send.path, send.l
        if send.delete then
            manifest[path] = nil
            ctx.manifest_changed = true
        elseif send.there then
            ctx.setRemote(path, l)
            ctx.foundThere(result, path, l.h)
        else
            local put_ok, err = true, nil
            if remote.keepSending then put_ok, err = remote:keepSending() end
            if not put_ok then
                result.fatal = "Couldn't send the files: " .. tostring(err)
                return nil
            end
            put_ok, err = remote:mkdirs(dirname(remotePath(path)))
            if put_ok then
                put_ok, err = remote:put(remotePath(path), fullOf(ctx, path),
                    { version = send.found.version, create = not send.found.h })
            end
            if put_ok then
                ctx.sent[path] = l.h
                ctx.setRemote(path, l)
                result.uploaded = result.uploaded + 1
            elseif err == "conflict" then
                ctx.look_at_all = true
                return "retry"
            else
                fail(result, path, err)
                newB[path] = send.b
            end
        end
    end

    -- 4. The file list.
    if ctx.manifest_changed then
        if remote.keepSending then
            local still, err = remote:keepSending(true)
            if not still then
                result.fatal = "Couldn't save the file list on the server: " .. tostring(err)
                return nil
            end
        end
        local out = ctx.paths.state .. "/manifest.out" .. TEMP_SUFFIX
        local put_ok, err = writeFile(out, Engine.formatManifest(manifest))
        if put_ok then put_ok, err = remote:put(MANIFEST, out, { version = version, create = not ok }) end
        os.remove(out)
        if not put_ok then
            if err == "conflict" then return "retry" end
            result.fatal = "Couldn't save the file list on the server: " .. tostring(err)
            return nil
        end
    end

    -- 5. Deleted files go last: only now does no device's file list have
    -- them. One put back meanwhile (another version) stays.
    for _, send in ipairs(ready) do
        if send.delete then
            local del_ok, err = true, nil
            if send.found.h then
                if remote.keepSending then del_ok, err = remote:keepSending() end
                if del_ok then
                    del_ok, err = remote:delete(remotePath(send.path), { version = send.found.version })
                end
            end
            if del_ok or err == "conflict" then
                result.deleted_server = result.deleted_server + 1
            else
                fail(result, send.path, "left on the server, but no longer synced: " .. tostring(err))
            end
        end
    end
    return nil
end

-- A new token for the lock on the server.
local function newToken()
    local f = io.open("/dev/urandom", "rb")
    local bytes = f and f:read(8)
    if f then f:close() end
    if not bytes or #bytes < 8 then return os.time() .. "-" .. math.random(0, 0x7fffffff) end
    return (bytes:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

-- sendAll, holding the lock where the server needs one.
local function send(ctx, result)
    local remote, lock_path = ctx.remote, ctx.paths.lock
    if remote.startSending then
        local before, mine = readFile(lock_path) or "", {}
        for t in before:gmatch("%x[%w-]*") do mine[t] = true end
        local token = newToken()
        -- Known here first: a sync that's stopped leaves its lock on the
        -- server, and the next one may then take it over at once.
        local wrote, werr = writeFile(lock_path, token .. "\n" .. before)
        if not wrote then
            result.fatal = "Couldn't write in Concordance's folder: " .. tostring(werr)
            return nil
        end
        local ok, err, device, undated = remote:startSending{
            token = token, mine = mine, device = ctx.device,
            versioned = not ctx.had_manifest or ctx.manifest_version ~= nil,
        }
        if not ok then
            -- After an error the lock may be on the server all the same.
            if err == "busy" or not remote.maybe_locked then
                if next(mine) then writeFile(lock_path, before) else os.remove(lock_path) end
            end
            if err == "busy" then
                result.fatal = "Another device" .. (device and device ~= "" and " (" .. device .. ")" or "")
                    .. " is sending its settings. Try again in a moment. (If its sync was stopped part way, "
                    .. (undated and "delete the file sending.lock from the settings folder on the server.)"
                        or "this can take " .. math.floor(Remote.LOCK_STALE / 60) .. " minutes.)")
            else
                result.fatal = "Couldn't send the files: " .. tostring(err)
            end
            return nil
        end
    end
    local ok, again = pcall(sendAll, ctx, result)
    if remote.stopSending then
        if remote:stopSending() then os.remove(lock_path) end
    end
    if not ok then error(again, 0) end
    return again
end

local function runOnce(ctx)
    local result = newResult()
    local paths = ctx.paths
    ctx.state = loadState(paths)
    ctx.cache = loadCache(paths)
    ctx.new_state, ctx.new_cache, ctx.pending = { sync = {}, pull = {} }, {}, {}
    ctx.sends = {}
    ctx.manifest_changed = false
    ctx.linked, ctx.linked_said = linkedCheck(paths.kodir), {}
    function ctx.setRemote(path, l)
        ctx.manifest[path] = { h = l.h, s = l.size, t = l.mtime, by = ctx.device }
        ctx.manifest_changed = true
    end

    local incoming = paths.state .. "/manifest.in" .. TEMP_SUFFIX
    os.remove(incoming)
    local ok, version = ctx.remote:get(MANIFEST, incoming)
    ctx.had_manifest, ctx.manifest_version, ctx.manifest_text = ok, ok and version or nil, nil
    if ok then
        ctx.manifest_text = readFile(incoming)
        local manifest, why = Engine.parseManifest(ctx.manifest_text)
        os.remove(incoming)
        if not manifest then
            result.fatal = why
            return result
        end
        ctx.manifest = manifest
    elseif version == "not_found" and ctx.only then
        result.fatal = "The file list is gone from the server. Sync again."
        return result
    elseif version == "not_found" then
        ctx.manifest = {}
        -- A folder without a manifest is new (or not copied over yet, after
        -- moving): what this device remembers is about another folder, and
        -- would make every file look deleted on the server. Sync as if for
        -- the first time: upload, never delete. (Pulled files are never
        -- deleted here, and their state says which were deleted on this
        -- device.)
        if next(ctx.state.sync) then
            ctx.state.sync = {}
            say(result, "No " .. MANIFEST .. " on the server: syncing as for the first time (nothing is deleted).")
        end
    else
        result.fatal = "Couldn't reach the server: " .. tostring(version)
        return result
    end
    os.remove(incoming)

    function ctx.foundThere(res, path, h)
        if ctx.sent[path] == h then
            res.uploaded = res.uploaded + 1 -- by this sync, before it started again
        else
            say(res, "  = " .. path .. " (already on the server)")
            res.already_there = res.already_there + 1
        end
    end
    -- From an earlier try of this sync: the files it has put in place here
    -- (or deleted, without a hash),
    -- and those that weren't what the file list says (see sendAll).
    for path, p in pairs(ctx.placed) do ctx.state[p.kind][path] = p.h end
    for path, c in pairs(ctx.corrected) do
        local entry = ctx.manifest[path]
        if (entry and entry.h or false) == c.was then
            ctx.manifest[path] = c.entry
            ctx.manifest_changed = true
        end
    end

    -- The list first, so the rest uses the newest one. (A preview doesn't
    -- download it: it shows what this device's list would do.)
    say(result, "list:")
    local L = {}
    local attr = lfs().attributes(paths.list)
    if attr and attr.mode == "file" then L[Engine.LIST] = { size = attr.size, mtime = attr.modification } end
    hashScan(function(path) return fullOf(ctx, path) end, L, ctx.cache, ctx.new_cache)
    syncTwoWay(ctx, result, L, { [Engine.LIST] = ctx.manifest[Engine.LIST] })

    local lines = readLines(paths.list)
    if not lines then
        table.insert(result.skipped, Engine.LIST)
        say(result, "No " .. Engine.LIST .. ": nothing else to sync.")
        for path, h in pairs(ctx.state.sync) do
            if ctx.new_state.sync[path] == nil and path ~= Engine.LIST then ctx.new_state.sync[path] = h end
        end
        ctx.new_state.pull = ctx.state.pull
    else
        local rules = Engine.compile(lines)
        for _, bad in ipairs(rules.bad) do
            table.insert(result.errors, "sync.txt: " .. bad)
            say(result, "  ! " .. bad)
        end
        say(result, "files:")
        local kept_out = {}
        local found = scan(paths.kodir, rules, kept_out)
        local Ls, Lp = {}, {}
        for path, f in pairs(found) do
            if f.kind == "pull" then Lp[path] = f else Ls[path] = f end
        end
        hashScan(function(path) return fullOf(ctx, path) end, Ls, ctx.cache, ctx.new_cache)
        local Rs = {}
        for path, e in pairs(ctx.manifest) do
            if path ~= Engine.LIST and Engine.kind(rules, path) == "sync" then
                local why, key = Engine.excluded(path)
                if why then kept_out[key] = why else Rs[path] = e end
            end
        end
        for _, key in ipairs(sortedKeys(kept_out)) do
            say(result, "  - " .. key .. ": " .. kept_out[key])
            ctx.linked_said[key] = true
        end
        syncTwoWay(ctx, result, Ls, Rs)
        if #rules.pull > 0 and not ctx.only then
            say(result, "pulled only:")
            syncPullOnly(ctx, result, rules, Lp)
        else
            ctx.new_state.pull = ctx.state.pull
        end
    end

    if ctx.preview then return result end

    if ctx.manifest_changed or #ctx.sends > 0 then
        local again = send(ctx, result)
        if again then return again end
        if result.fatal then return result end
    end

    -- What's waiting before the state: the other way round, a sync stopped
    -- in between would take the files not put in place for this device's
    -- own edits, and send them.
    if #ctx.pending > 0 then
        local wrote, err = writePending(paths, ctx.pending)
        if not wrote then
            result.fatal = "Couldn't write in Concordance's folder: " .. tostring(err)
            return result
        end
        result.pending = true
        result.restart = true
    end
    local wrote, err = saveState(paths, ctx.new_state)
    if not wrote then
        result.fatal = "Couldn't write in Concordance's folder: " .. tostring(err)
        return result
    end
    for path, row in pairs(ctx.cache) do
        if not ctx.new_cache[path] and lfs().attributes(path) then ctx.new_cache[path] = row end
    end
    saveCache(paths, ctx.new_cache)
    return result
end

local TRIES = 5

-- What a try has already done here (see doneHere).
local function newDone()
    return { downloaded = 0, deleted_here = 0, restart = false, conflicts = {}, lines = {} }
end

-- Adds what was done in an earlier try, before to's own.
local function addDone(to, done)
    to.downloaded = to.downloaded + done.downloaded
    to.deleted_here = to.deleted_here + done.deleted_here
    to.restart = to.restart or done.restart
    for i, c in ipairs(done.conflicts) do table.insert(to.conflicts, i, c) end
    for i, line in ipairs(done.lines) do table.insert(to.lines, i, line) end
end

--- How a conflict can be settled (opts.resolve).
Engine.RESOLVE = { server = true, here = true, newest = true }

--- Sync with the server.
---   ctx:  { paths = Engine.paths(kodir), remote, device }
---   opts: { preview, resolve, only }
---     resolve: for files changed on both sides, keep the "server"'s
---              version, this device's ("here") or the "newest". Without
---              it they're left as they are, listed in result.held.
---     only:    a list of paths: sync just those (to settle conflicts).
---              Nothing else is touched, so it's allowed while pulled
---              settings wait for a restart.
--- Returns a result: counts, conflicts (settled), held, errors, restart,
--- pending, fatal, log.
function Engine.sync(ctx, opts)
    opts = opts or {}
    ctx.preview = opts.preview
    ctx.resolve = Engine.RESOLVE[opts.resolve] and opts.resolve or nil
    ctx.only = nil
    if type(opts.only) == "table" then
        ctx.only = {}
        for _, path in ipairs(opts.only) do ctx.only[path] = true end
    end
    ctx.stamp = os.date("%Y-%m-%d_%H%M%S")
    Engine.mkdirs(ctx.paths.state)
    Engine.mkdirs(dirname(ctx.paths.cache))
    local result
    if not opts.preview and not ctx.only and Engine.isPending(ctx.paths) then
        result = newResult()
        result.fatal = "Pulled settings are waiting for a restart."
    else
        ctx.placed, ctx.corrected, ctx.sent, ctx.look_at_all = {}, {}, {}, false
        local earlier = newDone() -- by the tries before the last
        for _ = 1, TRIES do
            ctx.done = newDone()
            result = runOnce(ctx)
            if result ~= "retry" then break end
            addDone(ctx.done, earlier)
            earlier = ctx.done
        end
        if result == "retry" then
            result = newResult()
            result.fatal = "Another device kept syncing at the same time. Try again in a moment."
        elseif result.fatal then
            -- Only for what's in place: the rest is pulled again.
            result.restart = ctx.done.restart or result.pending
        end
        addDone(result, earlier)
    end
    local header = os.date("%Y-%m-%d %H:%M:%S") .. (opts.preview and " preview" or " sync")
    result.log = header .. "\n" .. table.concat(result.lines, "\n")
        .. (result.fatal and "\n\n" .. result.fatal or "") .. "\n"
    if not opts.preview then writeFile(ctx.paths.log, result.log) end
    result.lines = nil
    return result
end

--- Put pulled settings in place. Run as KOReader starts, before plugins
--- read their settings. Returns nil if there was nothing to do, otherwise
--- ok and the log.
function Engine.applyPending(paths)
    if not Engine.isPending(paths) then return nil end
    local entries = loadTsv(paths.pending, PENDING_FIELDS)
    local failed, lines, refused = {}, {}, false
    for _, e in ipairs(entries) do
        local dest = paths.kodir .. "/" .. (e.path or "")
        local ok, err
        if not safePath(e.path) or Engine.excluded(e.path) then
            -- Never written by a sync: refused, and not tried again.
            lines[#lines + 1] = "  ! " .. tostring(e.op) .. " " .. tostring(e.path) .. ": not a path to change"
            ok, refused = true, true
        elseif e.op == "copy" then
            local src = paths.staging .. "/" .. e.path
            if not lfs().attributes(src) and lfs().attributes(dest) then
                -- Put in place at an earlier start, which couldn't write
                -- pending.tsv (on a full disk). Otherwise it would fail at
                -- every start, and settings couldn't sync any more.
                ok = true
            else
                Engine.mkdirs(dirname(dest))
                ok, err = Remote.copyFile(src, dest .. TEMP_SUFFIX)
                if ok then
                    ok, err = os.rename(dest .. TEMP_SUFFIX, dest)
                    if not ok then os.remove(dest .. TEMP_SUFFIX) end
                end
                if ok then os.remove(src) end
            end
        elseif e.op == "delete" then
            os.remove(dest)
            ok = lfs().attributes(dest) == nil
            err = "couldn't delete"
        end
        if refused then
            refused = false
        else
            table.insert(lines, (ok and "  " or "  ! ") .. tostring(e.op) .. " " .. tostring(e.path)
                .. (ok and "" or ": " .. tostring(err)))
        end
        if not ok then table.insert(failed, e) end
    end
    local saved, save_err
    if #failed > 0 then
        saved, save_err = saveTsv(paths.pending, failed, PENDING_FIELDS)
    else
        saved, save_err = os.remove(paths.pending)
    end
    if not saved then
        table.insert(lines, "  ! couldn't note what's in place (looked at again at the next start): " .. tostring(save_err))
    end
    local log = os.date("%Y-%m-%d %H:%M:%S") .. " put pulled settings in place\n"
        .. table.concat(lines, "\n") .. "\n"
    writeFile(paths.apply_log, log)
    return #failed == 0, log
end

-- Deletes a folder and what's in it, but not what links in it lead to.
local function removeTree(path)
    if lfs().symlinkattributes(path, "mode") == "directory" then
        for name in lfs().dir(path) do
            if name ~= "." and name ~= ".." then removeTree(path .. "/" .. name) end
        end
        lfs().rmdir(path)
    else
        os.remove(path)
    end
end

--- Forget pulled settings waiting for a restart: this device's files stay as
-- they are, and its state goes back to what it was before the pull. So the
-- next sync finds the server's versions new again, rather than this
-- device's older ones (or files it never had, as deletions). Returns true,
-- or nil and an error (they're still waiting then).
function Engine.discardPending(paths)
    local state = loadState(paths)
    for _, e in ipairs(loadTsv(paths.pending, PENDING_FIELDS)) do
        local was = e.was ~= "" and e.was or nil
        local kind = state[e.kind] and e.kind
        if kind then
            state[kind][e.path] = was
        elseif e.op == "delete" and safePath(e.path) then
            -- From an older version, which didn't note it: the file here is
            -- taken to be the synced one, so it's a deletion again.
            state.sync[e.path] = Engine.md5Files({ paths.kodir .. "/" .. e.path })[paths.kodir .. "/" .. e.path]
        elseif e.path then
            -- As if never synced: pulled again, or asked about.
            state.sync[e.path], state.pull[e.path] = nil, nil
        end
    end
    local ok, err = saveState(paths, state)
    if not ok then return nil, err end
    ok, err = os.remove(paths.pending)
    if not ok and Engine.isPending(paths) then return nil, err end
    removeTree(paths.staging)
    return true
end

Engine.readFile = readFile
Engine.writeFile = writeFile

return Engine
