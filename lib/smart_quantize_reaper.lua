-- REAPER side of smart quantize: find the notes, build the bar grid from the
-- project's tempo map and time signatures, and move the notes in one Undo step.
-- The rhythm detection itself lives in smart_quantize.lua (pure Lua).
local M = {}
local here = assert(debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])'))
local core = dofile(here .. 'smart_quantize.lua')
M.core = core
M.section = 'GPhil_SmartQuantize'
local EPS = 1e-7

-- Rhythms the window offers. Quarters are always allowed.
M.choices = {
    { 1, 'Quarters' }, { 2, '8ths' }, { 3, 'Triplets' }, { 4, '16ths' },
    { 6, 'Sextuplets' }, { 8, '32nds' }, { 5, 'Quintuplets' }, { 12, '32nd triplets' },
}
M.strengths = { 100, 75, 50, 25 }
-- Selected notes also read up to this many unselected notes on each side,
-- no further than this many quarter notes away, as context. They never move.
M.nearby_notes = 32
M.nearby_qn = 16

function M.default_settings()
    return { subdivisions = { 1, 2, 3, 4, 6, 8 }, strength = 100, ends = 'keep', nearby = true }
end

function M.encode(settings)
    local subs = {}
    for _, s in ipairs(settings.subdivisions) do subs[#subs + 1] = tostring(s) end
    return 'subs=' .. table.concat(subs, ',') .. ';strength=' .. settings.strength
        .. ';ends=' .. settings.ends .. ';nearby=' .. (settings.nearby == false and '0' or '1')
end

function M.decode(text)
    local settings = M.default_settings()
    if not text or text == '' then return settings end
    local subs = text:match('subs=([%d,]+)')
    if subs then
        local list, allowed = { 1 }, {}
        for _, choice in ipairs(M.choices) do allowed[choice[1]] = true end
        for value in subs:gmatch('%d+') do
            local s = tonumber(value)
            if allowed[s] and s ~= 1 then list[#list + 1] = s end
        end
        table.sort(list)
        settings.subdivisions = list
    end
    local strength = tonumber(text:match('strength=(%d+)'))
    if strength and strength >= 1 and strength <= 100 then settings.strength = strength end
    local ends = text:match('ends=(%a+)')
    if ends == 'keep' or ends == 'grid' then settings.ends = ends end
    if text:match('nearby=0') then settings.nearby = false end
    return settings
end

function M.load_settings(api) return M.decode(api.GetExtState(M.section, 'settings_v1')) end
function M.save_settings(api, settings)
    api.SetExtState(M.section, 'settings_v1', M.encode(settings), true)
end

-- Takes open for editing in the active MIDI editor that belong to `project`.
function M.editor_takes(api, project)
    local editor = api.MIDIEditor_GetActive and api.MIDIEditor_GetActive()
    if not editor then return {} end
    local takes, seen = {}, {}
    local function add(take)
        if take and not seen[take] and api.ValidatePtr2(project, take, 'MediaItem_Take*') then
            seen[take] = true; takes[#takes + 1] = take
        end
    end
    if api.MIDIEditor_EnumTakes then
        local i = 0
        while true do
            local take = api.MIDIEditor_EnumTakes(editor, i, true)
            if not take then break end
            add(take); i = i + 1
        end
    end
    if #takes == 0 then add(api.MIDIEditor_GetTake(editor)) end
    return takes
end

local function selected_notes(api, take)
    local list, index = {}, api.MIDI_EnumSelNotes(take, -1)
    while index and index >= 0 do
        list[#list + 1] = index
        index = api.MIDI_EnumSelNotes(take, index)
    end
    return list
end

-- 'notes' when notes are selected in the MIDI editor, otherwise 'items'.
function M.resolve_scope(api, project, wanted)
    if wanted == 'notes' or wanted == 'items' then return wanted end
    for _, take in ipairs(M.editor_takes(api, project)) do
        if api.MIDI_EnumSelNotes(take, -1) >= 0 then return 'notes' end
    end
    return 'items'
end

-- Cheap fingerprint of everything a plan depends on, for the window to notice
-- edits, selection changes and project switches.
function M.signature(api)
    local project = api.EnumProjects(-1, '')
    local parts = { tostring(project), tostring(api.GetProjectStateChangeCount(project)) }
    for i = 0, api.CountSelectedMediaItems(project) - 1 do
        parts[#parts + 1] = tostring(api.GetSelectedMediaItem(project, i))
    end
    for _, take in ipairs(M.editor_takes(api, project)) do
        local _, hash = api.MIDI_GetHash(take, true, '')
        local selected = selected_notes(api, take)
        parts[#parts + 1] = tostring(take) .. ':' .. hash .. ':' .. table.concat(selected, ',')
    end
    return table.concat(parts, '|')
end

-- Seconds per quarter note at a project QN position.
local function spq_at(api, project, qn)
    local a = api.TimeMap2_QNToTime(project, qn)
    local b = api.TimeMap2_QNToTime(project, qn + 1 / 64)
    return math.max((b - a) * 64, 1e-3)
end

-- Bars covering [from, to] as { start = qn, length = qn }.
function M.bars_between(api, project, from, to)
    local bars = {}
    local _, start, finish = api.TimeMap_QNToMeasures(project, math.max(0, from))
    for _ = 1, 200000 do
        if finish <= start + EPS then break end
        bars[#bars + 1] = { start = start, length = finish - start }
        if finish > to then break end
        local _, next_start, next_finish = api.TimeMap_QNToMeasures(project, finish + 1e-6)
        if next_start <= start + EPS then break end
        start, finish = next_start, next_finish
    end
    return bars
end

local function pool_id(api, item, take)
    if api.BR_GetMidiTakePoolGUID then
        local guid = api.BR_GetMidiTakePoolGUID(take)
        if guid and guid ~= '' then return guid end
    end
    if api.CountTakes(item) == 1 and api.GetItemStateChunk then
        local ok, chunk = api.GetItemStateChunk(item, '', false)
        local guid = ok and chunk:match('POOLEDEVTS%s+({[^}]+})')
        if guid then return guid end
    end
    return tostring(take)
end

local function add_skip(plan, reason) plan.skipped[reason] = (plan.skipped[reason] or 0) + 1 end

-- Takes to quantize, each with the note indexes it owns.
local function collect(api, project, scope, plan)
    local entries = {}
    if scope == 'notes' then
        for _, take in ipairs(M.editor_takes(api, project)) do
            local indexes = selected_notes(api, take)
            if #indexes > 0 then
                entries[#entries + 1] = { take = take, item = api.GetMediaItemTake_Item(take),
                    indexes = indexes }
            end
        end
    else
        for i = 0, api.CountSelectedMediaItems(project) - 1 do
            local item = api.GetSelectedMediaItem(project, i)
            local take = api.GetActiveTake(item)
            if take and api.TakeIsMIDI(take) then
                entries[#entries + 1] = { take = take, item = item }
            end
        end
    end
    local result, pools = {}, {}
    for _, entry in ipairs(entries) do
        local item, take = entry.item, entry.take
        plan.takes = plan.takes + 1
        local reason
        if api.GetMediaItemInfo_Value(item, 'C_LOCK') & 1 ~= 0 then reason = 'locked item' end
        local pool = not reason and #entries > 1 and pool_id(api, item, take) or tostring(take)
        if not reason and pools[pool] then reason = 'pooled copy of another chosen item (quantized once)' end
        pools[pool] = true
        if not reason and not entry.indexes and api.GetMediaItemInfo_Value(item, 'B_LOOPSRC') ~= 0 then
            -- A looping item repeats its notes; quantizing the source would move
            -- every repeat by what one repeat needs.
            local source = api.GetMediaItemTake_Source(take)
            local length, in_qn = api.GetMediaSourceLength(source)
            local start = api.GetMediaItemInfo_Value(item, 'D_POSITION')
            local finish = start + api.GetMediaItemInfo_Value(item, 'D_LENGTH')
            local origin = api.MIDI_GetProjQNFromPPQPos(take, 0)
            local rate = api.GetMediaItemTakeInfo_Value(take, 'D_PLAYRATE')
            if not in_qn or api.TimeMap2_timeToQN(project, start) < origin - EPS
                or api.TimeMap2_timeToQN(project, finish) > origin + length / rate + EPS then
                reason = 'looping item (its notes repeat)'
            end
        end
        if reason then add_skip(plan, reason) else result[#result + 1] = entry end
    end
    return result
end

local function read_note(api, project, take, index)
    local ok, _, _, startppq, endppq, chan, pitch = api.MIDI_GetNote(take, index)
    if not ok then return nil end
    local qn = api.MIDI_GetProjQNFromPPQPos(take, startppq)
    return { index = index, startppq = startppq, endppq = endppq, qn = qn,
        end_qn = api.MIDI_GetProjQNFromPPQPos(take, endppq), key = chan * 128 + pitch,
        spq = spq_at(api, project, qn) }
end

local function all_indexes(api, take)
    local indexes = {}
    local _, count = api.MIDI_CountEvts(take)
    for i = 0, count - 1 do indexes[#indexes + 1] = i end
    return indexes
end

-- Visible range of an item in project QN.
local function visible_range(api, project, item)
    local start = api.GetMediaItemInfo_Value(item, 'D_POSITION')
    local finish = start + api.GetMediaItemInfo_Value(item, 'D_LENGTH')
    return math.max(0, api.TimeMap2_timeToQN(project, start) - 1e-6), api.TimeMap2_timeToQN(project, finish)
end

-- Notes just before and just after the ones being quantized, as context:
-- unselected notes of the same take, and notes of the track's other MIDI
-- items (earlier or later takes). Up to M.nearby_notes on each side, no
-- further than M.nearby_qn away. Notes inside the quantized span are left
-- out: a voice left unselected there may follow a different rhythm.
local function nearby_notes(api, project, entry, notes)
    local first, last, chosen = math.huge, -math.huge, {}
    for _, note in ipairs(notes) do
        first, last = math.min(first, note.qn), math.max(last, note.qn)
        chosen[note.index] = true
    end
    local before, after = {}, {}
    local function consider(note, from, to)
        if note and note.qn >= from and note.qn < to then
            if note.qn < first and first - note.qn <= M.nearby_qn then
                before[#before + 1] = note
            elseif note.qn > last and note.qn - last <= M.nearby_qn then
                after[#after + 1] = note
            end
        end
    end
    if entry.indexes then
        local from, to = visible_range(api, project, entry.item)
        for _, index in ipairs(all_indexes(api, entry.take)) do
            if not chosen[index] then consider(read_note(api, project, entry.take, index), from, to) end
        end
    end
    local track = api.GetMediaItem_Track and api.GetMediaItem_Track(entry.item)
    for i = 0, (track and api.CountTrackMediaItems(track) or 0) - 1 do
        local item = api.GetTrackMediaItem(track, i)
        local take = item ~= entry.item and api.GetActiveTake(item)
        if take and api.TakeIsMIDI(take) and api.GetMediaItemInfo_Value(item, 'B_MUTE') == 0 then
            local from, to = visible_range(api, project, item)
            if to >= first - M.nearby_qn and from <= last + M.nearby_qn then
                for _, index in ipairs(all_indexes(api, take)) do
                    consider(read_note(api, project, take, index), from, to)
                end
            end
        end
    end
    table.sort(before, function(a, b) return a.qn > b.qn end)
    table.sort(after, function(a, b) return a.qn < b.qn end)
    local added = 0
    for _, list in ipairs({ before, after }) do
        for i = 1, math.min(#list, M.nearby_notes) do
            list[i].context = true
            notes[#notes + 1] = list[i]
            added = added + 1
        end
    end
    return added
end

local function read_notes(api, project, entry, nearby)
    local take = entry.take
    local visible_from, visible_to = visible_range(api, project, entry.item)
    local notes = {}
    for _, index in ipairs(entry.indexes or all_indexes(api, take)) do
        local note = read_note(api, project, take, index)
        -- Selected notes are used wherever they are; whole items only where visible.
        if note and note.qn >= 0 and (entry.indexes or (note.qn >= visible_from and note.qn < visible_to)) then
            notes[#notes + 1] = note
        end
    end
    local added = 0
    if nearby and #notes > 0 then added = nearby_notes(api, project, entry, notes) end
    return notes, added
end

local function round(x) return math.floor(x + 0.5) end

-- Plan every take in scope without changing anything.
-- `settings` is the window form: { subdivisions, strength (1..100), ends }.
function M.plan(api, project, scope, settings)
    settings = settings or M.default_settings()
    scope = M.resolve_scope(api, project, scope)
    local plan = { scope = scope, targets = {}, skipped = {}, takes = 0, notes = 0, moved = 0,
        largest_ms = 0, counts = {}, nearby = 0 }
    local overrides = { subdivisions = settings.subdivisions, strength = settings.strength / 100,
        ends = settings.ends }
    for _, entry in ipairs(collect(api, project, scope, plan)) do
        local take = entry.take
        local notes, nearby = read_notes(api, project, entry, settings.nearby ~= false)
        if #notes > nearby then
            local first, last = math.huge, -math.huge
            for _, note in ipairs(notes) do
                first = math.min(first, note.qn)
                last = math.max(last, note.qn, note.end_qn)
            end
            local grid = core.grid_from_bars(M.bars_between(api, project, first - 1, last + 1))
            local out, analysis = core.plan(notes, grid, overrides)
            core.counts(analysis, plan.counts)
            local changes = {}
            for i, note in ipairs(notes) do
                if note.context then goto continue end
                local startppq = round(api.MIDI_GetPPQPosFromProjQN(take, out[i].qn))
                local endppq = out[i].end_qn and round(api.MIDI_GetPPQPosFromProjQN(take, out[i].end_qn))
                    or note.endppq
                if endppq <= startppq then endppq = startppq + 1 end
                if startppq ~= note.startppq or endppq ~= note.endppq then
                    changes[#changes + 1] = { index = note.index, startppq = startppq, endppq = endppq }
                    local moved = math.abs(api.TimeMap2_QNToTime(project, out[i].qn)
                        - api.TimeMap2_QNToTime(project, note.qn)) * 1000
                    plan.largest_ms = math.max(plan.largest_ms, moved)
                end
                ::continue::
            end
            plan.notes = plan.notes + #notes - nearby
            plan.nearby = plan.nearby + nearby
            plan.moved = plan.moved + #changes
            if #changes > 0 then
                local _, hash = api.MIDI_GetHash(take, false, '')
                plan.targets[#plan.targets + 1] = { take = take, item = entry.item, changes = changes,
                    hash = hash }
            end
        end
    end
    return plan
end

-- Move the planned notes in one Undo step. Every take is checked against the
-- state it was planned from first; on any failure the takes are restored.
function M.apply(api, project, plan)
    if #plan.targets == 0 then return 0 end
    assert(api.EnumProjects(-1, '') == project, 'Project changed; nothing was quantized.')
    for _, target in ipairs(plan.targets) do
        assert(api.ValidatePtr2(project, target.take, 'MediaItem_Take*'),
            'A planned MIDI take no longer exists; nothing was quantized.')
        local _, hash = api.MIDI_GetHash(target.take, false, '')
        assert(hash == target.hash, 'MIDI changed since the plan was made; nothing was quantized.')
    end
    api.Undo_BeginBlock2(project)
    api.PreventUIRefresh(1)
    local saved, moved = {}, 0
    local ok, err = xpcall(function()
        for _, target in ipairs(plan.targets) do
            local got, data = api.MIDI_GetAllEvts(target.take, '')
            assert(got, 'Cannot read MIDI data.')
            saved[#saved + 1] = { take = target.take, data = data }
            for _, change in ipairs(target.changes) do
                assert(api.MIDI_SetNote(target.take, change.index, nil, nil, change.startppq,
                    change.endppq, nil, nil, nil, true), 'Cannot move a note.')
            end
            api.MIDI_Sort(target.take)
            moved = moved + #target.changes
        end
    end, debug.traceback)
    local restored = true
    if not ok then
        for i = #saved, 1, -1 do
            if not api.MIDI_SetAllEvts(saved[i].take, saved[i].data) then restored = false end
        end
    end
    api.PreventUIRefresh(-1)
    api.UpdateArrange()
    api.Undo_EndBlock2(project, 'GPhil: Smart quantize MIDI notes', -1)
    if not ok then error(tostring(err) .. (restored and '\nOriginal notes restored.'
        or '\nRestoring failed. Use Undo to restore the notes.'), 0) end
    return moved
end

function M.describe_scope(plan)
    return plan.scope == 'notes' and 'Selected notes in the MIDI editor' or 'Selected MIDI items'
end

-- Several lines: what was found, what will move, what was skipped.
function M.summary(plan)
    local lines = {}
    if plan.notes == 0 then
        lines[1] = plan.scope == 'notes' and 'No notes selected in the MIDI editor.'
            or 'No notes in the selected MIDI items.'
    else
        local found = core.summary(plan.counts)
        lines[1] = 'Found: ' .. (found ~= '' and found or 'quarters only')
        lines[2] = string.format('%d of %d notes move; largest move %d ms.', plan.moved, plan.notes,
            round(plan.largest_ms))
        if plan.nearby > 0 then
            lines[3] = 'Timing also read from ' .. plan.nearby .. ' nearby notes; they do not move.'
        end
    end
    local reasons = {}
    for reason in pairs(plan.skipped) do reasons[#reasons + 1] = reason end
    table.sort(reasons)
    for _, reason in ipairs(reasons) do
        lines[#lines + 1] = plan.skipped[reason] .. ' skipped: ' .. reason
    end
    return table.concat(lines, '\n')
end

return M
