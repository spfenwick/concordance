--[[--
What the parts that work inside KOReader share (ann/sync.lua, book/sync.lua,
book/coll.lua, book/hist.lua): whether they're on, KOReader's modules, the
open book, and trying again while the user is busy.

LiveSync.methods(Class) gives a class these methods. They use self.deps
(anything in it replaces KOReader's own, for the tests), self.log and
self.deps.schedule(delay, fn).
--]]

local Problems = require("concordance/problems")

local LiveSync = {}

LiveSync.RETRY_DELAY = 2   -- s between tries while the user is busy (a menu, a dialog)
LiveSync.RETRY_TRIES = 90  -- then leave it for the next sync, close or open

local methods = {}

--- Whether this kind is on in "What to sync" (deps.enabled; on without it).
-- While it's off, changes made here are still recorded, and sent once it's
-- on again, but nothing is applied and nothing is asked.
function methods:_enabled()
    return self.deps.enabled == nil or self.deps.enabled() == true
end

--- Whether ZenOS's incognito mode is on (deps.incognito).
function methods:_incognito()
    if not self.deps.incognito then return false end
    local ok, on = pcall(self.deps.incognito)
    return ok and on == true
end

function methods:_mod(dep, name)
    if self.deps[dep] then return self.deps[dep] end
    return require(name)
end

function methods:_lfs() return self:_mod("lfs", "libs/libkoreader-lfs") end

function methods:_isFile(path)
    return type(path) == "string" and self:_lfs().attributes(path, "mode") == "file"
end

function methods:_realpath(path)
    if self.deps.realpath then return self.deps.realpath(path) or path end
    local ok, ffiUtil = pcall(require, "ffi/util")
    return ok and ffiUtil.realpath(path) or path
end

function methods:_bookList()
    if self.deps.booklist then return self.deps.booklist end
    local ok, BookList = pcall(require, "ui/widget/booklist")
    return ok and BookList or nil
end

--- The open ReaderUI, or nil.
function methods:_readerUI()
    if self.deps.readerUI then return self.deps.readerUI() end
    local ok, ReaderUI = pcall(require, "apps/reader/readerui")
    return ok and ReaderUI.instance or nil
end

--- The open book's file, or nil. Asked for again before each closed book is
-- read or written: that's done over many UI ticks, and one of them can be
-- opened in between. KOReader then has its settings and highlights in
-- memory and saves those, over what was written into the sidecar.
function methods:_openFile()
    local ui = self:_readerUI()
    return ui and ui.document and ui.document.file
end

--- Is the user in the middle of something with the reader (a dialog, a selection)?
function methods:_busy(ui)
    local um = self.deps.ui_manager
    if um and um.getTopmostVisibleWidget and um:getTopmostVisibleWidget() ~= (ui.dialog or ui) then return true end
    local hl = ui.highlight
    return hl ~= nil and (hl.selected_text ~= nil or hl.hold_pos ~= nil)
end

--- Starts work that takes many UI ticks: sets self[flag], and clears it
-- again if fn fails (left set, the work would be refused until a restart).
-- Returns fn's result, or nil if it failed.
function methods:_start(flag, fn, id, what)
    self[flag] = true
    local ok, res = pcall(fn)
    if ok then return res end
    self[flag] = false
    self.log.warn("Concordance:", what, "-", res)
    Problems.report(id, what, res)
end

--- Calls try() every RETRY_DELAY seconds until it does something else than
-- return nil and "busy", at most RETRY_TRIES times. Does nothing if that's
-- already going on. id and what: the problem to report if try() raises.
function methods:_retryWhileBusy(try, id, what)
    if self.retrying then return end
    self.retrying = true
    local tries = 0
    local function again()
        tries = tries + 1
        local ok, n, why = pcall(try)
        if ok and not n and why == "busy" and tries < self.RETRY_TRIES then
            self.deps.schedule(self.RETRY_DELAY, again)
            return
        end
        if not ok then
            self.log.warn("Concordance:", what, "-", n)
            Problems.report(id, what, n)
        end
        self.retrying = false
    end
    self.deps.schedule(self.RETRY_DELAY, again)
end

--- Gives Class the methods above, and the two settings.
function LiveSync.methods(Class)
    Class.RETRY_DELAY, Class.RETRY_TRIES = LiveSync.RETRY_DELAY, LiveSync.RETRY_TRIES
    for name, fn in pairs(methods) do Class[name] = fn end
end

return LiveSync
