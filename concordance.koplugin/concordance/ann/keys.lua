--[[--
Which record belongs to which item of a book's list.

A record's key is its item's creation time ("T"), or time and position
("T|pos") when a list had several items with that time. The form depends on
the list a device had, so one highlight can have a record under each: one
device had it alone at T, another had two items at T. So keys aren't worked
out from a list alone: its items are matched to the records there are, and
only an item without one gets a new key.

    view(merged)     the records as items: "T" and "T|pos" for one position
                     are one item, and so are exact copies ("T|pos#2" with
                     the same content), which an earlier version made
    encode(items)    a list's items, ready to be matched
    assign(…)        the key of each item

Every device works out the same view from the same records, and a list that
holds just what the view does matches it exactly, so devices with the same
records settle on the same list. The keys themselves are as they always
were, as other versions read them.
--]]

local AnnFormat = require("concordance/ann/format")

local Keys = {}

-- What a key's items share: the creation time.
local function groupOf(key)
    return key:match("^[^|]*")
end

local function timeOf(item)
    return type(item.datetime) == "string" and item.datetime or ""
end

--- What makes two items at one time and position copies of each other. Not
-- the time of the last edit: a copy can have been stamped since.
local function contentOf(item, pos)
    return AnnFormat.encodeValue{
        datetime = item.datetime, pos = pos, text = item.text, note = item.note,
        color = item.color, drawer = item.drawer, chapter = item.chapter,
    }
end

-- A live record's item, position and content, read once (most books never
-- need it: only times with several records or items do).
local function detail(rec, kind)
    if rec.pos == nil then
        local item = rec.fields and AnnFormat.itemFromJson(rec.fields)
        rec.pos = item and AnnFormat.positionKey(item, kind) or false
        rec.content = item and contentOf(item, rec.pos) or false
    end
    return rec
end

--- The merged records (key -> { updated, device, deleted, hash, fields }) as
-- items: the same map, except that records of one item are one entry, under
-- one of their keys, with the winner's content and `keys`, all of its keys.
-- Also returns the other keys: key -> the one it's under. `wins` is the
-- stores' rule for which record wins.
function Keys.view(merged, kind, wins)
    local view, alias, groups = {}, {}, {}
    for key, m in pairs(merged) do
        view[key] = m
        if not m.deleted then
            local g = groupOf(key)
            groups[g] = groups[g] or {}
            table.insert(groups[g], key)
        end
    end
    for time, keys in pairs(groups) do
        if #keys > 1 then
            table.sort(keys) -- so "T" is first, then "T|pos", then "T|pos#2"
            local sets = {}
            local function add(key, rec, joins)
                for _, set in ipairs(sets) do
                    if joins(set) then
                        set.keys[#set.keys + 1] = key
                        if wins(rec, set.rec) then set.rec = rec end
                        return
                    end
                end
                sets[#sets + 1] = { keys = { key }, rec = rec }
            end
            local plain = merged[time] and not merged[time].deleted and detail(merged[time], kind)
            local twin = plain and plain.pos and time .. "|" .. plain.pos
            for _, key in ipairs(keys) do
                add(key, detail(merged[key], kind), function(set)
                    return key == twin and set.keys[1] == time
                end)
            end
            -- Exact copies, by the content each now has.
            local joined = {}
            for _, set in ipairs(sets) do
                local into
                for _, other in ipairs(joined) do
                    if set.rec.content and set.rec.content == other.rec.content then into = other; break end
                end
                if into then
                    for _, key in ipairs(set.keys) do into.keys[#into.keys + 1] = key end
                    if wins(set.rec, into.rec) then into.rec = set.rec end
                else
                    joined[#joined + 1] = set
                end
            end
            for _, set in ipairs(joined) do
                if #set.keys > 1 then
                    local r = set.rec
                    for i = 2, #set.keys do
                        view[set.keys[i]] = nil
                        alias[set.keys[i]] = set.keys[1]
                    end
                    view[set.keys[1]] = { updated = r.updated, device = r.device, deleted = false, hash = r.hash,
                                          fields = r.fields, pos = r.pos, content = r.content, keys = set.keys }
                end
            end
        end
    end
    return view, alias
end

--- A list's items ready for assign(): { { item, index, time, hash, fields,
-- upd }, … }, and the number that can't be sent.
function Keys.encode(items, kind, md5)
    local entries, skipped = {}, 0
    for i, item in ipairs(items) do
        -- Only items whose position fits the list's kind: anything else
        -- would make a segment every other device rejects.
        local json = AnnFormat.validItem(item, kind) and AnnFormat.fieldsJson(item)
        if json then
            entries[#entries + 1] = { item = item, index = i, time = timeOf(item), hash = md5(json), fields = json,
                                      upd = AnnFormat.itemTime(item) }
        else
            skipped = skipped + 1
        end
    end
    return entries, skipped
end

local function byGroup(map)
    local groups = {}
    for key in pairs(map) do
        local g = groupOf(key)
        groups[g] = groups[g] or {}
        table.insert(groups[g], key)
    end
    for _, keys in pairs(groups) do table.sort(keys) end
    return groups
end

-- Takes exact copies out of the items at one time, keeping the one the
-- records hold, else the last edited.
local function dropCopies(list, live, view, copies)
    local kept, by_content = {}, {}
    local recorded = {}
    for _, key in ipairs(live) do recorded[view[key].hash] = true end
    for _, e in ipairs(list) do
        local at = e.content and by_content[e.content]
        if not at then
            kept[#kept + 1] = e
            if e.content then by_content[e.content] = #kept end
        else
            local k = kept[at]
            local better = recorded[e.hash] and not recorded[k.hash]
                or (recorded[e.hash] == recorded[k.hash] and (e.upd or 0) > (k.upd or 0))
            copies[#copies + 1] = better and k or e
            if better then kept[at] = e end
        end
    end
    return kept
end

--- The keys of a list's items (from encode()). view, alias: from view().
-- prev: this device's copy as last seen, key -> { hash }. observed: has it
-- been looked at before? Returns key -> entry, and the exact copies, which
-- have no key and are to be removed from the list.
function Keys.assign(entries, view, alias, prev, observed, kind)
    local snap, copies = {}, {}
    local groups = {}
    for _, e in ipairs(entries) do
        local g = groupOf(e.time)
        groups[g] = groups[g] or {}
        table.insert(groups[g], e)
    end
    local view_groups, prev_groups = byGroup(view), byGroup(prev)
    for g, list in pairs(groups) do
        local live = {}
        for _, key in ipairs(view_groups[g] or {}) do
            if not view[key].deleted then live[#live + 1] = key end
        end
        local seen = prev_groups[g] or {}
        if #list > 1 then
            for _, e in ipairs(list) do
                e.pos = AnnFormat.positionKey(e.item, kind)
                e.content = contentOf(e.item, e.pos)
            end
            list = dropCopies(list, live, view, copies)
        end

        -- Each step gives the items left a key, where it finds one.
        local function each(find)
            local left = {}
            for _, e in ipairs(list) do
                local key = find(e)
                if key then snap[key] = e else left[#left + 1] = e end
            end
            list = left
        end
        local alone = #list == 1
        -- Just as recorded.
        each(function(e)
            for _, key in ipairs(live) do
                if not snap[key] and view[key].hash == e.hash then return key end
            end
        end)
        -- Just as it was here last time: the record was changed elsewhere.
        each(function(e)
            for _, key in ipairs(seen) do
                local to = alias[key] or key
                if not snap[to] and prev[key].hash == e.hash then return to end
            end
        end)
        if #list > 0 then
            for _, e in ipairs(list) do e.pos = e.pos or AnnFormat.positionKey(e.item, kind) end
            -- An order that doesn't depend on the list's.
            table.sort(list, function(a, b)
                if a.pos ~= b.pos then return a.pos < b.pos end
                return a.hash < b.hash
            end)
            -- Edited: the record at its position, one seen here first.
            local here = {}
            for _, key in ipairs(seen) do here[alias[key] or key] = true end
            each(function(e)
                local other
                for _, key in ipairs(live) do
                    if not snap[key] and detail(view[key], kind).pos == e.pos then
                        if here[key] then return key end
                        other = other or key
                    end
                end
                return other
            end)
            -- Edited here and removed elsewhere, or moved here: the key it had.
            each(function(e)
                local name = e.time .. "|" .. e.pos
                for _, key in ipairs(seen) do
                    local to = alias[key] or key
                    if not snap[to] and (key == name or key:sub(1, #name + 1) == name .. "#") then return to end
                end
                if e.time ~= "" and prev[e.time] and not snap[e.time] then return e.time end
            end)
            -- New here: a removed record's key, if it's this position's;
            -- the time alone if nothing else has it; else with the position.
            each(function(e)
                local name = e.time .. "|" .. e.pos
                -- Not when the item there is under the time alone: the two
                -- keys would then be taken for one item.
                local first = snap[e.time]
                local function taken(key)
                    return snap[key] or alias[key]
                        or (key == name and first and (first.pos or AnnFormat.positionKey(first.item, kind)) == e.pos)
                end
                if view[name] and view[name].deleted and not taken(name) then return name end
                if alone and e.time ~= "" then
                    if #live == 0 and not view[e.time] then return e.time end
                    -- The first look at a book: likely the item recorded
                    -- there, adjusted or removed elsewhere. Later on, it's
                    -- another one (the record's was never here, or has gone).
                    if not observed and (#live == 0 or view[e.time]) then return e.time end
                end
                local key, n = name, 1
                while taken(key) do
                    n = n + 1
                    key = name .. "#" .. n
                end
                return key
            end)
        end
    end
    return snap, copies
end

return Keys
