local quantize = dofile('lib/smart_quantize_reaper.lua')
local PPQ = 960

-- A fake REAPER: 4/4 bars, one tempo (or a tempo change), takes with notes.
local function fixture(options)
    options = options or {}
    local bpm = options.bpm or 120
    local change_at = options.change_at -- QN where the tempo becomes change_bpm
    local function qn_to_time(qn)
        if change_at and qn > change_at then
            return change_at * 60 / bpm + (qn - change_at) * 60 / options.change_bpm
        end
        return qn * 60 / bpm
    end
    local function time_to_qn(time)
        local edge = change_at and change_at * 60 / bpm
        if edge and time > edge then return change_at + (time - edge) * options.change_bpm / 60 end
        return time * bpm / 60
    end
    local project = { changes = 0 }
    local state = { undo = 0, editor = nil, ext = {}, fail_set = false }
    local items = {}
    local function item(start_qn, length_qn, onsets, opts)
        opts = opts or {}
        local take = { origin = start_qn - (opts.offset or 0), notes = {} }
        for i, onset in ipairs(onsets) do
            local start = math.floor((onset - take.origin) * PPQ + 0.5)
            take.notes[i] = { start = start, finish = start + PPQ // 8, pitch = 60 + i % 12, chan = 0,
                sel = opts.selected and opts.selected[i] or false }
        end
        local it = { start_qn = start_qn, length_qn = length_qn, take = take, selected = opts.item_selected ~= false,
            lock = opts.lock or 0, loop = opts.loop or 0, mute = opts.mute or 0, track = opts.track or 'T1' }
        take.item = it
        items[#items + 1] = it
        return it
    end
    local function serialize(take)
        local parts = {}
        for _, n in ipairs(take.notes) do
            parts[#parts + 1] = table.concat({ n.start, n.finish, n.pitch, n.chan, tostring(n.sel) }, ':')
        end
        return table.concat(parts, ',')
    end
    local function selected_items()
        local list = {}
        for _, it in ipairs(items) do if it.selected then list[#list + 1] = it end end
        return list
    end
    local api = {
        EnumProjects = function() return project end,
        GetProjectStateChangeCount = function() return project.changes end,
        CountSelectedMediaItems = function() return #selected_items() end,
        GetSelectedMediaItem = function(_, i) return selected_items()[i + 1] end,
        GetActiveTake = function(it) return it.take end,
        TakeIsMIDI = function() return true end,
        CountTakes = function() return 1 end,
        GetItemStateChunk = function(it) return true, '<ITEM POOLEDEVTS {' .. (it.pool or tostring(it)) .. '}>' end,
        GetMediaItemTake_Item = function(take) return take.item end,
        GetMediaItemTake_Source = function(take) return take end,
        GetMediaSourceLength = function(take) return take.item.source_qn or take.item.length_qn, true end,
        GetMediaItemTakeInfo_Value = function() return 1 end,
        GetMediaItemInfo_Value = function(it, key)
            return ({ D_POSITION = qn_to_time(it.start_qn), C_LOCK = it.lock, B_LOOPSRC = it.loop, B_MUTE = it.mute,
                D_LENGTH = qn_to_time(it.start_qn + it.length_qn) - qn_to_time(it.start_qn) })[key]
        end,
        ValidatePtr2 = function() return true end,
        GetMediaItem_Track = function(it) return it.track end,
        CountTrackMediaItems = function(track)
            local n = 0
            for _, it in ipairs(items) do if it.track == track then n = n + 1 end end
            return n
        end,
        GetTrackMediaItem = function(track, i)
            for _, it in ipairs(items) do
                if it.track == track then
                    if i == 0 then return it end
                    i = i - 1
                end
            end
        end,
        MIDIEditor_GetActive = function() return state.editor end,
        MIDIEditor_GetTake = function(editor) return editor.take end,
        MIDI_EnumSelNotes = function(take, index)
            for i = index + 2, #take.notes do if take.notes[i].sel then return i - 1 end end
            return -1
        end,
        MIDI_CountEvts = function(take) return #take.notes, #take.notes, 0, 0 end,
        MIDI_GetNote = function(take, index)
            local n = take.notes[index + 1]
            if not n then return false end
            return true, n.sel, false, n.start, n.finish, n.chan, n.pitch, 96
        end,
        MIDI_SetNote = function(take, index, sel, muted, start, finish, chan, pitch, vel, no_sort)
            assert(sel == nil and muted == nil and chan == nil and pitch == nil and vel == nil and no_sort)
            if state.fail_set and index == state.fail_set then return false end
            local n = take.notes[index + 1]
            n.start, n.finish = start, finish
            return true
        end,
        MIDI_Sort = function(take)
            table.sort(take.notes, function(a, b)
                if a.start ~= b.start then return a.start < b.start end
                return a.pitch < b.pitch
            end)
        end,
        MIDI_GetHash = function(take) return true, serialize(take) end,
        MIDI_GetAllEvts = function(take)
            local copy = {}
            for i, n in ipairs(take.notes) do
                copy[i] = { start = n.start, finish = n.finish, pitch = n.pitch, chan = n.chan, sel = n.sel }
            end
            state.saved = state.saved or {}
            local key = 'saved' .. (#state.saved + 1)
            state.saved[#state.saved + 1] = copy
            return true, key
        end,
        MIDI_SetAllEvts = function(take, key)
            take.notes = state.saved[tonumber(key:match('%d+'))]
            return true
        end,
        MIDI_GetProjQNFromPPQPos = function(take, ppq) return take.origin + ppq / PPQ end,
        MIDI_GetPPQPosFromProjQN = function(take, qn) return (qn - take.origin) * PPQ end,
        TimeMap2_QNToTime = function(_, qn) return qn_to_time(qn) end,
        TimeMap2_timeToQN = function(_, time) return time_to_qn(time) end,
        TimeMap_QNToMeasures = function(_, qn)
            local bar = math.floor(qn / 4 + 1e-9); return bar, bar * 4, bar * 4 + 4
        end,
        Undo_BeginBlock2 = function() state.undo = state.undo + 1 end,
        Undo_EndBlock2 = function(_, name) state.undo_name = name end,
        PreventUIRefresh = function() end,
        UpdateArrange = function() end,
        GetExtState = function(section, key) return state.ext[section .. '/' .. key] or '' end,
        SetExtState = function(section, key, value) state.ext[section .. '/' .. key] = value end,
    }
    return api, project, state, item
end

local function onsets(take)
    local list = {}
    for i, n in ipairs(take.notes) do list[i] = take.origin + n.start / PPQ end
    return list
end
local function same(list, want, label)
    assert(#list == #want, label .. ': ' .. #list .. ' notes, want ' .. #want)
    for i, v in ipairs(want) do
        assert(math.abs(list[i] - v) < 0.6 / PPQ, string.format('%s: note %d at %.4f, want %.4f', label, i, list[i], v))
    end
end

-- 1. The rushed 16th scale from the report, in a selected item at bar 2.
do
    local api, project, state, item = fixture()
    local played = { 0, 1.00, 1.25, 1.49, 1.70, 1.87, 2.05, 2.22, 2.40, 3.0, 4.0 }
    for i, v in ipairs(played) do played[i] = v + 4 end
    local it = item(4, 8, played)
    local plan = quantize.plan(api, project, 'auto', quantize.default_settings())
    assert(plan.scope == 'items', 'auto scope without editor selection uses items')
    assert(plan.notes == 11 and plan.moved > 0, 'plan counts')
    assert(quantize.summary(plan):match('^Found: 16ths'), quantize.summary(plan))
    assert(quantize.apply(api, project, plan) == plan.moved)
    assert(state.undo == 1 and state.undo_name == 'GPhil: Smart quantize MIDI notes')
    same(onsets(it.take), { 4, 5, 5.25, 5.5, 5.75, 6, 6.25, 6.5, 6.75, 7, 8 }, 'rushed scale')
    -- Lengths are kept.
    for _, n in ipairs(it.take.notes) do assert(n.finish - n.start == PPQ // 8, 'length kept') end
    -- A second run has nothing left to move.
    local again = quantize.plan(api, project, 'auto', quantize.default_settings())
    assert(again.moved == 0 and #again.targets == 0, 'idempotent')
    assert(quantize.apply(api, project, again) == 0 and state.undo == 1, 'no empty Undo step')
end

-- 2. Selected notes in the MIDI editor: only they move, and auto picks them.
do
    local api, project, state, item = fixture()
    local it = item(0, 8, { 0.03, 1.02, 1.27, 1.52, 1.71, 2.04 },
        { selected = { false, true, true, true, true, false } })
    state.editor = { take = it.take }
    local plan = quantize.plan(api, project, 'auto', quantize.default_settings())
    assert(plan.scope == 'notes' and plan.notes == 4, 'selected notes scope')
    quantize.apply(api, project, plan)
    same(onsets(it.take), { 0.03, 1, 1.25, 1.5, 1.75, 2.04 }, 'selected notes')
    -- With the item scope forced, all notes are used.
    local all = quantize.plan(api, project, 'items', quantize.default_settings())
    assert(all.scope == 'items' and all.notes == 6)
end

-- 3. Locked items, pooled copies and looping items are skipped; hidden notes stay.
do
    local api, project, _, item = fixture()
    item(0, 4, { 0.02, 1.01 }, { lock = 1 })
    local a = item(4, 4, { 4.02, 5.01 }); a.pool = 'P'
    local b = item(8, 4, { 8.02, 9.01 }); b.pool = 'P'
    item(12, 8, { 12.02, 13.01 }, { loop = 1 }).source_qn = 2 -- 8 QN item, 2 QN source
    local hidden = item(20, 2, { 19.5, 20.02, 21.01, 22.5 }, { offset = 1 })
    local plan = quantize.plan(api, project, 'items', quantize.default_settings())
    local text = quantize.summary(plan)
    assert(plan.skipped['locked item'] == 1, text)
    assert(plan.skipped['pooled copy of another chosen item (quantized once)'] == 1, text)
    assert(plan.skipped['looping item (its notes repeat)'] == 1, text)
    quantize.apply(api, project, plan)
    same(onsets(a.take), { 4, 5 }, 'first pooled copy')
    same(onsets(hidden.take), { 19.5, 20, 21, 22.5 }, 'hidden notes stay')
end

-- 4. MIDI edited after planning: nothing is written.
do
    local api, project, state, item = fixture()
    local it = item(0, 4, { 0.04, 1.03 })
    local plan = quantize.plan(api, project, 'items', quantize.default_settings())
    it.take.notes[1].pitch = 72
    local ok, err = pcall(quantize.apply, api, project, plan)
    assert(not ok and tostring(err):match('MIDI changed'), tostring(err))
    assert(state.undo == 0)
    same(onsets(it.take), { 0.04, 1.03 }, 'unchanged after refusal')
end

-- 5. A failed write restores the original notes.
do
    local api, project, state, item = fixture()
    local it = item(0, 4, { 0.04, 1.03, 2.02 })
    local plan = quantize.plan(api, project, 'items', quantize.default_settings())
    state.fail_set = 1
    local ok, err = pcall(quantize.apply, api, project, plan)
    assert(not ok and tostring(err):match('Original notes restored'), tostring(err))
    same(onsets(it.take), { 0.04, 1.03, 2.02 }, 'restored after failure')
end

-- 6. Tempo changes: timing is judged in seconds at the local tempo.
do
    local api, project, _, item = fixture({ bpm = 60, change_at = 4, change_bpm = 120 })
    -- At 60 bpm a 30 ms early 8th is 0.03 QN; at 120 bpm it is 0.06 QN.
    local it = item(0, 8, { 0, 0.47, 1, 1.47, 4, 4.44, 5, 5.44 })
    quantize.apply(api, project, quantize.plan(api, project, 'items', quantize.default_settings()))
    same(onsets(it.take), { 0, 0.5, 1, 1.5, 4, 4.5, 5, 5.5 }, 'tempo change')
end

-- 7. Strength, note ends and allowed rhythms reach the core.
do
    local api, project, _, item = fixture()
    local it = item(0, 4, { 0, 1.08, 2 })
    local settings = quantize.default_settings(); settings.strength = 50
    quantize.apply(api, project, quantize.plan(api, project, 'items', settings))
    same(onsets(it.take), { 0, 1.04, 2 }, 'half strength')

    local api2, project2, _, item2 = fixture()
    local triplets = item2(0, 4, { 0, 0.35, 0.66, 1, 2 })
    local straight = quantize.default_settings(); straight.subdivisions = { 1, 2, 4 }
    quantize.apply(api2, project2, quantize.plan(api2, project2, 'items', straight))
    for _, v in ipairs(onsets(triplets.take)) do
        assert(math.abs(v * 4 - math.floor(v * 4 + 0.5)) < 1e-6, 'only straight positions: ' .. v)
    end

    local api3, project3, _, item3 = fixture()
    local ends = item3(0, 4, { 0, 1.01, 2 })
    ends.take.notes[2].finish = ends.take.notes[2].start + 200 -- about a 16th, played short
    local snap = quantize.default_settings(); snap.ends = 'grid'
    quantize.apply(api3, project3, quantize.plan(api3, project3, 'items', snap))
    local n = ends.take.notes[2]
    assert(n.start == PPQ and n.finish == PPQ + PPQ / 4, 'end snapped to a 16th: ' .. n.finish)
end

-- 8. Settings survive a round trip and ignore junk.
do
    local api = fixture()
    local settings = { subdivisions = { 1, 3, 4, 12 }, strength = 75, ends = 'grid' }
    quantize.save_settings(api, settings)
    local back = quantize.load_settings(api)
    assert(table.concat(back.subdivisions, ',') == '1,3,4,12' and back.strength == 75 and back.ends == 'grid')
    local junk = quantize.decode('subs=7,99,4;strength=500;ends=maybe')
    assert(table.concat(junk.subdivisions, ',') == '1,4' and junk.strength == 100 and junk.ends == 'keep')
    local default = quantize.load_settings(fixture())
    assert(table.concat(default.subdivisions, ',') == '1,2,3,4,6,8')
end

-- 9. The window's change detection notices edits and note selection.
do
    local api, _, state, item = fixture()
    local it = item(0, 4, { 0, 1 })
    state.editor = { take = it.take }
    local before = quantize.signature(api)
    assert(quantize.signature(api) == before, 'stable signature')
    it.take.notes[1].sel = true
    assert(quantize.signature(api) ~= before, 'selection changes the signature')
end

-- 10. The window: draws, toggles a rhythm (saved), and quantizes on click.
do
    local api, _, state, item = fixture()
    local it = item(0, 4, { 0.04, 1.03, 1.27, 1.52, 1.77, 2.02 })
    local frames, keys, texts = {}, {}, {}
    local g = { w = 660, h = 530, mouse_x = 0, mouse_y = 0, mouse_cap = 0 }
    function g.set() end
    function g.rect() end
    function g.setfont() end
    function g.drawstr(text) texts[#texts + 1] = text end
    function g.measurestr(text) return #text * 7, 14 end
    function g.getchar() return table.remove(keys, 1) or 0 end
    function g.update() end
    function g.init() end
    function g.quit() g.closed = true end
    api.atexit = function() end
    api.defer = function(fn) frames[#frames + 1] = fn end
    api.time_precise = function() return 0 end
    api.ShowMessageBox = function(text) error('unexpected message: ' .. text) end
    api.genGuid = function() return '{guid}' end
    local function step(x, y)
        texts = {}
        if x then g.mouse_x, g.mouse_y, g.mouse_cap = x, y, 1 else g.mouse_cap = 0 end
        table.remove(frames, 1)()
    end
    dofile('lib/smart_quantize_window.lua').open(api, g)
    local function shown(pattern)
        for _, text in ipairs(texts) do if text:match(pattern) then return true end end
        return false
    end
    step()
    assert(shown('^Quantize 6 notes$') and shown('^Found: 16ths'), table.concat(texts, ' | '))
    step(334 + 10, 252 + 10); step() -- Quintuplets on
    assert(state.ext['GPhil_SmartQuantize/settings_v1']:match('subs=1,2,3,4,5,6,8;'), 'toggle saved')
    step(440 + 10, 460 + 10); step()
    assert(shown('^Done %- 6 notes moved'), table.concat(texts, ' | '))
    same(onsets(it.take), { 0, 1, 1.25, 1.5, 1.75, 2 }, 'window apply')
    assert(state.undo == 1)
    keys[1] = 27; step()
    assert(g.closed and #frames == 0, 'Escape closes')
end

-- 11. Nearby notes: a run that starts rushed lands after the notes before it.
do
    local function run(mode, nearby, extra)
        local api, project, state, item = fixture()
        local played, sel = {}, {}
        for i = 0, 7 do played[#played + 1] = i * 0.25; sel[#sel + 1] = false end
        for i = 0, 5 do played[#played + 1] = 1.86 + i * 0.25; sel[#sel + 1] = true end
        played[#played + 1] = 4; sel[#sel + 1] = true
        local before, it
        if mode == 'items' then
            before = item(0, 1.8, { table.unpack(played, 1, 8) },
                { item_selected = false, mute = extra and extra.mute, track = extra and extra.track })
            it = item(1.8, 3, { table.unpack(played, 9) })
        else
            it = item(0, 8, played, { selected = sel, item_selected = false })
            state.editor = { take = it.take }
        end
        local settings = quantize.default_settings(); settings.nearby = nearby
        local plan = quantize.plan(api, project, mode, settings)
        quantize.apply(api, project, plan)
        return onsets(it.take), plan, before and onsets(before.take)
    end
    local rushed = { 1.75, 2, 2.25, 2.5, 2.75, 3, 4 }
    local right = { 2, 2.25, 2.5, 2.75, 3, 3.25, 4 }
    local alone = run('items', false)
    same(alone, rushed, 'a take alone reads the rushed run one 16th early')
    local got, plan, before = run('items', true)
    same(got, right, 'the take before keeps the run in place')
    same(before, { 0, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75 }, 'nearby notes never move')
    assert(plan.nearby == 8 and plan.notes == 7, 'nearby ' .. plan.nearby .. ', notes ' .. plan.notes)
    assert(quantize.summary(plan):match('nearby notes; they do not move'), quantize.summary(plan))
    -- Muted takes and other tracks are not read.
    same(run('items', true, { mute = 1 }), rushed, 'muted take ignored')
    same(run('items', true, { track = 'T2' }), rushed, 'other track ignored')
    -- Selected notes read the unselected notes of their own take.
    local notes = run('notes', true)
    same({ table.unpack(notes, 1, 8) }, { 0, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75 }, 'unselected notes stay')
    same({ table.unpack(notes, 9) }, right, 'selected notes with nearby notes')
    same({ table.unpack(run('notes', false), 9) }, rushed, 'selected notes alone')
end

-- 12. Nearby notes stop at the limits; unselected notes inside the selection are not read.
do
    local api, project, state, item = fixture()
    local far = {}
    for i = 1, 40 do far[i] = 20 + i * 0.25 end -- 40 notes from QN 20.25 to 30
    item(0, 31, far, { item_selected = false })
    item(33, 2, { 33, 34 }) -- 3 QN after QN 30: the last 32 notes are within 16 QN
    item(60, 2, { 60, 61 }) -- 26 QN after QN 34: too far
    local plan = quantize.plan(api, project, 'items', quantize.default_settings())
    assert(plan.nearby == 32, 'nearby limits: ' .. plan.nearby) -- 32 of 40 before QN 33; QN 60 reads nothing

    local api2, project2, state2, item2 = fixture()
    local inner = item2(0, 4, { 0, 0.5, 1, 1.33, 1.67, 2 },
        { selected = { true, false, true, false, false, true }, item_selected = false })
    state2.editor = { take = inner.take }
    local plan2 = quantize.plan(api2, project2, 'notes', quantize.default_settings())
    assert(plan2.notes == 3 and plan2.nearby == 0, 'inner notes are not context: ' .. plan2.nearby)
end

-- 13. The nearby setting is saved; older settings default to on.
do
    local settings = quantize.default_settings(); settings.nearby = false
    assert(quantize.decode(quantize.encode(settings)).nearby == false)
    assert(quantize.decode('subs=1,2,4;strength=100;ends=keep').nearby == true)
end

print('smart_quantize_reaper tests passed')
