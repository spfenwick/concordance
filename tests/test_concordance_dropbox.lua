-- The Dropbox transport for statistics and annotation sync (sync/dropbox.lua)
-- and the Dropbox API it shares with settings sync (sync/dropboxapi.lua),
-- against an in-memory Dropbox that answers as the real one does: 409 for
-- endpoint errors, paged listings, paths in any case, 429 and expired
-- tokens when asked. Then NetJob syncs two devices through it.
--
-- Plain LuaJIT: no KOReader sources needed.

package.path = "concordance.koplugin/?.lua;" .. package.path

local DropboxApi = require("concordance/sync/dropboxapi")
local Dropbox = require("concordance/sync/dropbox")
local NetJob = require("concordance/sync/netjob")
local Codec = require("concordance/core/codec")
local Http = require("concordance/sync/http")
local Json = Codec

local failures, count = 0, 0
local function check(cond, msg)
    count = count + 1
    if not cond then
        failures = failures + 1
        print("FAIL: " .. msg)
    end
    return cond
end

local function readFile(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local d = f:read("*a")
    f:close()
    return d
end
local function writeFile(path, data)
    local f = assert(io.open(path, "wb"))
    f:write(data)
    f:close()
end

local TMP = os.getenv("CONCORDANCE_TMP") or "/tmp"
TMP = TMP .. "/dropbox-test-" .. tostring(os.time()) .. "-" .. tostring(math.random(1e6))
os.execute("mkdir -p '" .. TMP .. "'")

-- An in-memory Dropbox ---------------------------------------------------------

local Fake = {}
Fake.__index = Fake

--- opts.page: entries per listing page.
function Fake.new(opts)
    opts = opts or {}
    local self = setmetatable({
        files = {},   -- lower-case path -> { display, data, rev }
        folders = {}, -- lower-case path -> display path
        page = opts.page or 1000,
        revs = 0,
        log = {},     -- "endpoint path" of each request
        forced = {},  -- responses to give first: { code, body, headers }
        tokens = 0,   -- logins
        expire = false, -- the next call with a token says it expired
        token = nil,
        secret_seen = {}, -- every header and body, to look for the secret
    }, Fake)
    self.request = function(o) return self:handle(o) end
    return self
end

-- As Dropbox does it: letters beyond ASCII too.
local function lower(p) return (p:lower():gsub("\195\137", "\195\169")) end
local function parent(p) return p:match("^(.*)/[^/]*$") or "" end

function Fake:put(path, data)
    -- Folders keep the case they were first made with, as on Dropbox.
    local dir = parent(path)
    local made = {}
    while dir ~= "" do
        table.insert(made, 1, dir)
        dir = parent(dir)
    end
    for _, d in ipairs(made) do
        local l = lower(d)
        if not self.folders[l] then
            local p = parent(d)
            self.folders[l] = (p ~= "" and self.folders[lower(p)] or "") .. "/" .. d:match("[^/]+$")
        end
    end
    self.revs = self.revs + 1
    local p = parent(path)
    self.files[lower(path)] = { display = (p ~= "" and self.folders[lower(p)] or "") .. "/" .. path:match("[^/]+$"),
                                data = data, rev = string.format("%09x", self.revs) }
end

local function err(summary) return 409, Json.encode({ error_summary = summary }) end

function Fake:meta(l)
    local f = self.files[l]
    if f then
        return { [".tag"] = "file", name = f.display:match("[^/]+$"), path_display = f.display,
                 path_lower = l, size = #f.data, rev = f.rev, server_modified = "2026-12-01T00:00:00Z" }
    end
    local d = self.folders[l]
    if d then return { [".tag"] = "folder", name = d:match("[^/]+$"), path_display = d, path_lower = l } end
end

function Fake:children(path, recursive)
    local l = lower(path)
    local out = {}
    local function under(fl)
        if recursive then return fl:sub(1, #l + 1) == l .. "/" end
        return parent(fl) == l
    end
    for fl in pairs(self.folders) do
        if under(fl) then out[#out + 1] = self:meta(fl) end
    end
    for fl in pairs(self.files) do
        if under(fl) then out[#out + 1] = self:meta(fl) end
    end
    table.sort(out, function(a, b) return a.path_lower < b.path_lower end)
    return out
end

function Fake:pageOf(entries, from)
    local page = {}
    for i = from, math.min(#entries, from + self.page - 1) do page[#page + 1] = entries[i] end
    local more = from + self.page <= #entries
    local cursor
    if more then
        self.cursors = self.cursors or {}
        self.ncursors = (self.ncursors or 0) + 1
        cursor = "c" .. tostring(self.ncursors)
        self.cursors[cursor] = { entries = entries, from = from + self.page }
    end
    return 200, Json.encode({ entries = page, has_more = more, cursor = cursor })
end

function Fake:rpc(endpoint, args)
    if endpoint == "files/list_folder" then
        local l = lower(args.path)
        if l ~= "" and not self.folders[l] then
            if self.files[l] then return err("path/not_folder/..") end
            return err("path/not_found/..")
        end
        return self:pageOf(self:children(args.path, args.recursive), 1)
    elseif endpoint == "files/list_folder/continue" then
        local c = self.cursors and self.cursors[args.cursor]
        if not c then return err("reset/..") end
        return self:pageOf(c.entries, c.from)
    elseif endpoint == "files/get_metadata" then
        local m = self:meta(lower(args.path))
        if not m then return err("path/not_found/..") end
        return 200, Json.encode(m)
    elseif endpoint == "files/delete_v2" then
        local l = lower(args.path)
        if self.files[l] then
            local m = self:meta(l)
            self.files[l] = nil
            return 200, Json.encode({ metadata = m })
        end
        return err("path_lookup/not_found/..")
    end
    return 400, "unknown endpoint " .. endpoint
end

function Fake:handle(o)
    for k, v in pairs(o.headers or {}) do table.insert(self.secret_seen, k .. ": " .. tostring(v)) end
    table.insert(self.secret_seen, o.body or "")
    if o.url == DropboxApi.TOKEN then
        table.insert(self.log, "token")
        if o.headers.Authorization ~= "Basic b64(key:secret)" or o.body ~= "grant_type=refresh_token&refresh_token=refresh" then
            return 400, {}, '{"error": "invalid_grant"}'
        end
        self.tokens = self.tokens + 1
        self.token = "tok" .. self.tokens
        return 200, {}, Json.encode({ access_token = self.token, expires_in = 14400, token_type = "bearer" })
    end
    local endpoint = o.url:gsub("^https://[^/]+/2/", "")
    local args = Json.decode(o.headers["Dropbox-API-Arg"] or o.body or "") or {}
    table.insert(self.log, endpoint .. " " .. tostring(args.path or args.cursor))
    local function respond(code, body, headers)
        if o.sink_path then
            -- Downloads (and their errors) go into the file.
            writeFile(o.sink_path, body or "")
            body = ""
        end
        return code, headers or {}, body or ""
    end
    if o.headers.Authorization ~= "Bearer " .. tostring(self.token) then
        return respond(401, '{"error_summary": "invalid_access_token/.."}')
    end
    if self.expire then
        self.expire = false
        self.token = nil
        return respond(401, '{"error_summary": "expired_access_token/.."}')
    end
    local forced = table.remove(self.forced, 1)
    if forced then return respond(forced[1], forced[2], forced[3]) end
    if endpoint == "files/upload" then
        local data = assert(readFile(o.source_path))
        local l = lower(args.path)
        local mode = args.mode
        if mode == "add" and (self.files[l] or self.folders[l]) then
            -- strict_conflict: a conflict even with the same contents.
            if args.strict_conflict or self.files[l].data ~= data then
                return respond(err("path/conflict/file/.."))
            end
        end
        self:put(args.path, data)
        return respond(200, Json.encode(self:meta(l)))
    elseif endpoint == "files/download" then
        local l = lower(args.path)
        local f = self.files[l]
        if not f then return respond(err("path/not_found/..")) end
        return respond(200, f.data, { ["dropbox-api-result"] = Json.encode(self:meta(l)) })
    end
    return respond(self:rpc(endpoint, args))
end

local function b64(s) return "b64(" .. s .. ")" end
local SERVER = { type = "dropbox", name = "Box", address = "key:secret", password = "refresh" }

local function transport(fake, root, extra)
    local waits = {}
    local opts = { server = (extra and extra.server) or SERVER, request = fake.request, base64 = b64, root = root,
                   sleep = function(s) table.insert(waits, s) end }
    local t = Dropbox.new(opts)
    return t, waits
end

-- The API ---------------------------------------------------------------------------

do
    local fake = Fake.new()
    local t, waits = transport(fake, "KOReader/Reading")
    local src = TMP .. "/up.bin"
    writeFile(src, "hello")

    check(t:path("") == "/KOReader/Reading" and t:path("devices/x") == "/KOReader/Reading/devices/x",
        "paths under the root")
    check(transport(fake, ""):path("") == "", "the Dropbox root is \"\"")

    -- Missing folder: 404, so NetJob creates it.
    local entries, e, code = t:list("devices")
    check(not entries and code == 404, "listing a missing folder: 404 (" .. tostring(code) .. ")")
    check(fake.tokens == 1 and fake.log[1] == "token", "logged in once, first")

    check(t:put_new("devices/ABCdef12/seg-1", src) == true, "put_new into a new folder")
    check(t:put_new("devices/ABCdef12/seg-1", src) == false, "put_new: the name is taken, even with the same contents")
    check(t:mkdir("devices/x") == true, "mkdir does nothing")

    -- Case: the folder keeps the case it was made with.
    check(t:put("devices/abcdef12/meta.json", src) == true, "put")
    entries = t:list("devices")
    check(entries and #entries == 1 and entries[1].name == "ABCdef12" and entries[1].is_dir,
        "a folder's name as it was made: " .. tostring(entries and entries[1] and entries[1].name))
    entries = t:list("devices/ABCdef12")
    local names = {}
    for _, en in ipairs(entries or {}) do names[en.name] = en end
    check(names["seg-1"] and names["seg-1"].size == 5 and names["seg-1"].etag and not names["seg-1"].is_dir
        and names["meta.json"], "a folder's files, with size and rev")

    local st = t:stat("devices/ABCdef12/seg-1")
    check(st and st.size == 5 and st.etag == names["seg-1"].etag, "stat")
    local _, _, scode = t:stat("devices/ABCdef12/nope")
    check(scode == 404, "stat of a missing file: 404")

    local dst = TMP .. "/down.bin"
    local ok, info = t:get("devices/ABCdef12/seg-1", dst)
    check(ok and readFile(dst) == "hello" and info.etag == names["seg-1"].etag, "get")
    local gok, _, gcode = t:get("devices/ABCdef12/seg-2", dst)
    check(not gok and gcode == 404 and not readFile(dst), "get of a missing file: 404, nothing left")

    check(t:delete("devices/ABCdef12/seg-1") == true and t:delete("devices/ABCdef12/seg-1") == true,
        "delete, and of a missing file")

    -- A file where a folder is listed: an error, not a missing folder.
    local lok, lerr, lcode = t:list("devices/ABCdef12/meta.json")
    check(not lok and lcode ~= 404 and lcode ~= 409 and lerr:find("not_folder", 1, true),
        "other endpoint errors aren't passed on as 409 or 404: " .. tostring(lcode) .. " " .. tostring(lerr))

    -- Paging.
    fake.page = 2
    for i = 1, 5 do t:put("devices/p/f" .. i, src) end
    entries = t:list("devices/p")
    check(entries and #entries == 5, "listing in pages: " .. tostring(entries and #entries))
    fake.page = 1000

    -- The whole tree in one listing (paged): names in the case they were made.
    fake.page = 3
    t:put("devices/ABCdef12/sub/deeper", src)
    local requests = #fake.log
    local tree = t:list_tree("devices")
    check(#fake.log - requests >= 2, "list_tree reads every page")
    local top = {}
    for _, en in ipairs(tree and tree.entries or {}) do top[en.name] = en end
    check(tree and top.ABCdef12 and top.ABCdef12.is_dir and top.p and top.p.is_dir, "list_tree: the folders in it")
    local kids = {}
    for _, en in ipairs(tree and tree.children.ABCdef12 or {}) do kids[en.name] = en end
    check(kids["meta.json"] and kids["meta.json"].size == 5 and kids.sub and kids.sub.is_dir and not kids.deeper,
        "list_tree: a folder's files, keyed by its name as made, nothing deeper")
    check(tree and #tree.children.p == 5, "list_tree: every file of a folder across pages: " .. tostring(tree and #tree.children.p))
    local _, _, tcode = t:list_tree("nowhere")
    check(tcode == 404, "list_tree of a missing folder: 404")
    fake.page = 1000

    -- A folder with capitals beyond ASCII, which Lua's lower() leaves alone.
    local accented = transport(Fake.new(), "\195\137t\195\169/Reading")
    accented:put("devices/dev1/f", src)
    tree = accented:list_tree("devices")
    check(tree and #tree.entries == 1 and tree.children.dev1 and tree.children.dev1[1].name == "f",
        "list_tree: under a folder named with an \195\137")

    -- Dropbox asks to wait: tried again after Retry-After (capped).
    fake.forced = { { 429, '{"error_summary": "too_many_requests/.."}', { ["retry-after"] = "3" } },
                    { 409, '{"error_summary": "path/too_many_write_operations/.."}' } }
    check(t:put_new("devices/p/f9", src) == true and waits[1] == 3 and waits[2] == 1, "429 and too_many_write_operations: waited and sent again")
    fake.forced = {}
    for _ = 1, DropboxApi.MAX_TRIES do table.insert(fake.forced, { 429, "{}", { ["retry-after"] = "999" } }) end
    local pok, perr, pcode = t:put("devices/p/f10", src)
    check(not pok and pcode == 429 and waits[#waits] == DropboxApi.MAX_WAIT, "gives up after MAX_TRIES: " .. tostring(perr))
    fake.forced = {}

    -- An expired token: logged in again, once.
    fake.expire = true
    check(t:stat("devices/p/f1") and fake.tokens == 2, "expired token: logged in again")

    -- A 5xx is an error, not retried.
    fake.forced = { { 503, "busy" } }
    local _, _, c5 = t:stat("devices/p/f1")
    check(c5 == 503, "a 503 is passed on")

    -- Bad login.
    local bad = transport(fake, "x", { server = { type = "dropbox", address = "key:wrong", password = "refresh" } })
    local _, berr = bad:list("")
    check(berr and berr:find("Dropbox login failed", 1, true), "a failed login says so: " .. tostring(berr))

    local asked
    local api = DropboxApi.new{ server = { address = "k:s", password = "a+b/c=" }, base64 = function(s) return s end,
                                request = function(o) asked = o.body; return nil, "no route to host" end }
    local aok, aerr = api:auth()
    check(asked == "grant_type=refresh_token&refresh_token=a%2Bb%2Fc%3D", "the refresh token is encoded: " .. tostring(asked))
    check(not aok and aerr == "Dropbox login failed (no route to host)", "no answer: the error says why: " .. tostring(aerr))
    api = DropboxApi.new{ server = { address = "" }, base64 = tostring, request = function() error("asked") end }
    aok, aerr = api:auth()
    check(not aok and tostring(aerr):find("no token", 1, true), "no token at all: an error: " .. tostring(aerr))

    -- A long-lived token in the password, no app key.
    fake.token = "long"
    local long = transport(fake, "x", { server = { type = "dropbox", address = "", password = "long" } })
    local tokens = fake.tokens
    check(long:put("y", src) and fake.tokens == tokens, "a long-lived token is used as it is")

    -- The secret never goes anywhere but the token request's login.
    local leaked = false
    for i, line in ipairs(fake.secret_seen) do
        if line:find("secret", 1, true) and not line:find("^Authorization: Basic b64%(key:secret%)") then leaked = i end
    end
    check(not leaked, "the app secret only goes into the login: " .. tostring(leaked and fake.secret_seen[leaked]))
end

-- sync/http.lua: LuaSocket's interface ----------------------------------------------------

do
    local seen
    local http = { request = function(reqt)
        seen = reqt
        local parts = {}
        if reqt.source then
            while true do
                local c = reqt.source()
                if not c then break end
                parts[#parts + 1] = c
            end
        end
        seen.sent = table.concat(parts)
        reqt.sink("reply")
        reqt.sink(nil)
        return 1, 200, { ["Dropbox-API-Result"] = "{}" }, "HTTP/1.1 200 OK"
    end }
    local counter = {}
    local request = Http.requester(http, counter)
    local src = TMP .. "/up2.bin"
    writeFile(src, "abcdef")
    local code, headers, body = request{ url = "https://x/2/files/upload", method = "POST", source_path = src, headers = { A = "1" } }
    check(code == 200 and body == "reply" and headers["dropbox-api-result"] == "{}", "the request: response, headers in lower case")
    check(seen.sent == "abcdef" and seen.headers["Content-Length"] == "6" and seen.retry_source, "the request: file upload, sent again if need be")
    check(counter.bytes_up == 6 and counter.bytes_down == 5 and counter.requests == 1, "the request: counted")
    request{ url = "https://x/2/files/delete_v2", method = "POST", body = "{}" }
    check(seen.headers["Content-Length"] == "2" and seen.sent == "{}", "the request: a body")
    local dst = TMP .. "/down2.bin"
    request{ url = "https://x/2/files/download", method = "GET", sink_path = dst }
    check(readFile(dst) == "reply", "the request: download into a file")
    if io.open("/dev/full", "rb") then -- Linux: a device where every write fails
        local got, err = request{ url = "https://x/2/files/download", method = "GET", sink_path = "/dev/full" }
        check(got == nil and err and err:find("can't write", 1, true), "the request: a full disk is an error (" .. tostring(err) .. ")")
    end
end

-- NetJob: two devices through Dropbox ------------------------------------------------

do
    local fake = Fake.new({ page = 3 })
    local tmp = TMP .. "/netjob"
    os.execute("mkdir -p '" .. tmp .. "'")
    local meta = tmp .. "/meta.json"
    writeFile(meta, "{}")
    local function seg(name, data)
        local p = tmp .. "/" .. name
        writeFile(p, data)
        return { path = p, size = #data }
    end
    -- What a run asked for, apart from the listing's pages: "token",
    -- "list" (once per listing, however many pages) and the rest.
    local function asked(from)
        local out = {}
        for i = from + 1, #fake.log do
            local l = fake.log[i]
            if l:find("^files/list_folder ") then out[#out + 1] = "list " .. l:match(" (.*)$")
            elseif not l:find("^files/list_folder/continue") then out[#out + 1] = l end
        end
        return out
    end
    local function run(dev, params)
        params.device_id, params.meta_path, params.tmp_dir = dev, meta, tmp
        return NetJob.run(params, (transport(fake, "KOReader/Reading")))
    end

    -- First device: a new folder.
    local r = run("devA", { pending = seg("a1", "one"), seen = {} })
    check(r.ok and r.uploaded and r.uploaded.verified and r.uploaded.name == Codec.segmentName(1),
        "first upload into a new folder: " .. tostring(r.error or r.upload_error))
    local seenA = { devA = { [r.uploaded.name] = { size = 3, etag = r.uploaded.etag } } }
    r = run("devA", { pending = seg("a2", "two"), seen = seenA })
    check(r.ok and r.uploaded and r.uploaded.name == Codec.segmentName(2), "second upload: the next number")
    seenA.devA[r.uploaded.name] = { size = 3 }

    -- Second device, ordinary sync: finds A's segments by number.
    r = run("devB", { pending = seg("b1", "bee"), seen = {} })
    local got = {}
    for _, d in ipairs(r.downloads) do got[d.device .. "/" .. d.name] = readFile(d.path) end
    check(r.ok and got["devA/" .. Codec.segmentName(1)] == "one" and got["devA/" .. Codec.segmentName(2)] == "two",
        "the other device's segments, by number")
    check(r.folders.devA == nil, "Dropbox folders have no dates: never skipped as unchanged")

    -- An ordinary sync with nothing new: one listing, no segment asked for by
    -- name, no meta.json read.
    local seenB = { devB = { [Codec.segmentName(1)] = { size = 3 } } }
    for _, d in ipairs(r.downloads) do seenB[d.device] = seenB[d.device] or {}; seenB[d.device][d.name] = { size = d.size } end
    local from = #fake.log
    r = run("devB", { seen = seenB })
    local got_asked = asked(from)
    check(r.ok and #r.downloads == 0 and #got_asked == 2 and got_asked[1] == "token"
        and got_asked[2] == "list /KOReader/Reading/devices",
        "nothing new: a login and one listing: " .. table.concat(got_asked, ", "))
    -- Something new from A: listed, then downloaded; still nothing by name that isn't there.
    run("devA", { pending = seg("a3x", "new"), seen = seenA })
    seenA.devA[Codec.segmentName(3)] = { size = 3 }
    from = #fake.log
    r = run("devB", { seen = seenB })
    got_asked = asked(from)
    check(r.ok and #r.downloads == 1 and r.downloads[1].name == Codec.segmentName(3) and #got_asked == 3
        and got_asked[3]:find("files/download", 1, true), "something new: one listing, one download: " .. table.concat(got_asked, ", "))
    -- A full listing reads this device's own meta.json.
    from = #fake.log
    run("devB", { seen = seenB, full_list = true })
    local read_meta = false
    for i = from + 1, #fake.log do
        if fake.log[i]:find("download .*/devB/meta.json") then read_meta = true end
    end
    check(read_meta, "a full listing reads this device's meta.json")

    -- A full listing, in pages.
    r = run("devA", { seen = seenA, full_list = true })
    got = {}
    for _, d in ipairs(r.downloads) do got[d.device .. "/" .. d.name] = readFile(d.path) end
    check(r.ok and r.full_listed and got["devB/" .. Codec.segmentName(1)] == "bee" and #r.downloads == 1,
        "full listing: only what's new")

    -- This device's record is behind (restored from a backup): the name is
    -- taken, so it lists its folder and uses the next free number.
    r = run("devA", { pending = seg("a3", "three"), seen = { devA = {} } })
    check(r.ok and r.uploaded and r.uploaded.name == Codec.segmentName(4), "record behind: the next free number: "
        .. tostring(r.uploaded and r.uploaded.name or r.upload_error))

    -- Expected its own folder, which isn't there (another folder): stops.
    local other = NetJob.run({ device_id = "devA", meta_path = meta, tmp_dir = tmp, seen = seenA, expect_own = true },
        (transport(fake, "Elsewhere/Reading")))
    check(not other.ok and other.missing_own and not fake.folders["/elsewhere"], "a different folder: nothing written")

    -- A Dropbox error listing devices isn't taken for a missing folder.
    fake.forced = { { 409, '{"error_summary": "path/restricted_content/.."}' } }
    local rr = NetJob.run({ device_id = "devA", meta_path = meta, tmp_dir = tmp, seen = seenA, expect_own = true },
        (transport(fake, "KOReader/Reading")))
    check(not rr.ok and not rr.missing_own and rr.error:find("restricted_content", 1, true),
        "an error listing devices fails the sync: " .. tostring(rr.error))
end

os.execute("rm -rf '" .. TMP .. "'")
print(string.format("concordance dropbox: %d checks, %d failures", count, failures))
os.exit(failures == 0 and 0 or 1)
