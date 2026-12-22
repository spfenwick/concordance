--[[--
The setup wizard's screens and the moves between them, shared by Athenæum
and Concordance: the same file in both (athenaeum/support/quickstartcore.lua,
concordance/quickstartcore.lua); keep them the same. Each plugin gives its
own steps (athenaeum/library/quickstart.lua, concordance/quickstart.lua).

    local W = QuickstartCore.new{
        title = "Set up Athenæum and Concordance",
        intro = "…",                -- the welcome screen's text
        steps = { step, … },        -- in order; see below
        onDone = function(state) end,      -- after every step's finish
        onDontAsk = function() end,        -- "Don't ask again"
    }
    W:start()          -- the welcome screen, then the steps
    W:start(true)      -- straight to the first step (from a menu)

A step: { id, applies = function(state) -> bool (optional, when the
          wizard starts), skip = function(state) -> bool (optional, when the
          step is reached: passed over, either way, and not finished),
          show = function(W, state), summary = function(state) -> line or nil,
          finish = function(state) }.
show puts up one screen or more with W:screen, and calls W:next() when
it's done, W:back() to go back, W:skipStep() to leave it unset. finish
runs at Finish, in order. Nothing is saved before Finish.
--]]

local UIManager = require("ui/uimanager")
local _ = require("gettext")

local QuickstartCore = {}
QuickstartCore.__index = QuickstartCore

function QuickstartCore.new(opts)
    local W = setmetatable({
        title = opts.title,
        intro = opts.intro,
        all_steps = opts.steps or {},
        onDone = opts.onDone,
        onDontAsk = opts.onDontAsk,
        state = opts.state or {},
        dialog = nil,
        pos = 0,
        skipped = {},
    }, QuickstartCore)
    return W
end

function QuickstartCore:closeDialog()
    if self.dialog then
        local d = self.dialog
        self.dialog = nil
        UIManager:close(d)
    end
end

--- One screen: text, then a button per choice (each { text, callback,
-- enabled }), then the way back and out: Back (unless opts.no_back) and
-- Cancel, or opts.nav for other buttons on that row.
function QuickstartCore:screen(opts)
    self:closeDialog()
    local ButtonDialog = require("ui/widget/buttondialog")
    local buttons = {}
    for _i, c in ipairs(opts.choices or {}) do
        table.insert(buttons, {{
            text = c.text,
            enabled = c.enabled ~= false,
            callback = function()
                if not c.keep_open then self:closeDialog() end
                c.callback()
            end,
        }})
    end
    local nav = {}
    if not opts.no_back then
        table.insert(nav, { text = _("Back"), callback = function() self:closeDialog() self:back() end })
    end
    for _i, b in ipairs(opts.nav or {}) do
        table.insert(nav, { text = b.text, callback = function() self:closeDialog() b.callback() end })
    end
    table.insert(nav, { text = _("Cancel"), callback = function() self:cancel() end })
    table.insert(buttons, nav)
    self.dialog = ButtonDialog:new{
        title = (opts.heading and (opts.heading .. "\n\n") or "") .. (opts.text or ""),
        title_align = "left",
        buttons = buttons,
        dismissable = false,
    }
    UIManager:show(self.dialog)
    return self.dialog
end

--- A short message over the wizard (it stays underneath).
function QuickstartCore.notify(text)
    local InfoMessage = require("ui/widget/infomessage")
    UIManager:show(InfoMessage:new{ text = text })
end

--- Runs task (returns a string) in a subprocess with a message up, then
-- on_result(string, or nil if cancelled or it failed). For connection tests:
-- the screen stays responsive, and tapping the message cancels.
function QuickstartCore:test(message, task, on_result)
    local Trapper = require("ui/trapper")
    Trapper:wrap(function()
        local InfoMessage = require("ui/widget/infomessage")
        local msg = InfoMessage:new{ text = message }
        UIManager:show(msg)
        UIManager:forceRePaint()
        local completed, result = Trapper:dismissableRunInSubprocess(task, msg, true)
        UIManager:close(msg)
        on_result(completed and result or nil)
    end)
end

function QuickstartCore:applicable()
    local steps = {}
    for _i, s in ipairs(self.all_steps) do
        if s.applies == nil or s.applies(self.state) then table.insert(steps, s) end
    end
    return steps
end

function QuickstartCore:start(skip_welcome)
    self.steps = self:applicable()
    self.pos = 0
    self.backward = false -- back here from a step: "Set up now" goes forward again
    if #self.steps == 0 then return false end
    if skip_welcome then
        self.no_welcome = true
        self:go(1)
        return true
    end
    self:screen{
        heading = self.title,
        text = self.intro,
        no_back = true,
        choices = {
            { text = _("Set up now"), callback = function() self:go(1) end },
        },
        nav = self.onDontAsk and {
            { text = _("Don't ask again"), callback = function() self.onDontAsk() self:cancel() end },
        } or nil,
    }
    return true
end

function QuickstartCore:go(i)
    if i < 1 then
        if self.no_welcome then return self:cancel() end
        return self:start()
    end
    self.pos = i
    local step = self.steps[i]
    if not step then return self:done() end
    self.skipped[step.id] = nil
    if step.skip and step.skip(self.state) then
        self.skipped[step.id] = true
        return self:go(i + (self.backward and -1 or 1))
    end
    step.show(self, self.state)
end

function QuickstartCore:next()
    self.backward = false
    self:go(self.pos + 1)
end

function QuickstartCore:back()
    self.backward = true
    self:go(self.pos - 1)
end

--- Leaves the current step unset (its finish doesn't run) and goes on.
function QuickstartCore:skipStep()
    local step = self.steps[self.pos]
    if step then self.skipped[step.id] = true end
    self:next()
end

--- Whether a step was left unset (skipped, or passed over).
function QuickstartCore:wasSkipped(id) return self.skipped[id] == true end

function QuickstartCore:cancel()
    self:closeDialog()
    self.cancelled = true
end

function QuickstartCore:done()
    self.pos = #self.steps + 1
    local lines = {}
    for _i, s in ipairs(self.steps) do
        if not self.skipped[s.id] then
            local line = s.summary and s.summary(self.state)
            if line then table.insert(lines, "• " .. line) end
        end
    end
    if #lines == 0 then table.insert(lines, _("Nothing to set: everything was skipped.")) end
    self:screen{
        heading = _("Ready"),
        text = table.concat(lines, "\n"),
        nav = {{ text = _("Finish"), callback = function() self:finish() end }},
    }
end

function QuickstartCore:finish()
    self:closeDialog()
    for _i, s in ipairs(self.steps) do
        if not self.skipped[s.id] and s.finish then
            local ok, err = pcall(s.finish, self.state)
            if not ok then
                require("logger").warn("Quickstart: step", s.id, "failed to finish:", err)
                QuickstartCore.notify(_("Part of the setup couldn't be saved:") .. "\n" .. tostring(err))
            end
        end
    end
    self.finished = true
    if self.onDone then self.onDone(self.state, self.skipped) end
end

--- KOReader's default OPDS catalogs (plugins/opds.koplugin), which aren't
-- a library's: left out of the catalogs offered. Compared without a
-- trailing slash, case of the scheme and host aside.
QuickstartCore.DEFAULT_OPDS = {
    "https://m.gutenberg.org/ebooks.opds/?format=opds",
    "https://standardebooks.org/feeds/opds",
    "http://manybooks.net/opds/index.php",
    "https://bookserver.archive.org",
    "https://www.textos.info/catalogo.atom",
    "https://gallica.bnf.fr/opds",
}

return QuickstartCore
