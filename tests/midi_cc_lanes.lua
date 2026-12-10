local lanes = dofile('lib/midi_cc_lanes.lua')

local function count(text, pattern)
    local n = 0
    for _ in text:gmatch(pattern) do n = n + 1 end
    return n
end

local function source(lane_lines, extra)
    local lines = { '  <SOURCE MIDI', '    HASDATA 1 960 QN', '    E 0 b0 01 40', '    E 960 b0 0b 7f',
        '    IGNTEMPO 0 120 4 4' }
    for _, lane in ipairs(lane_lines) do lines[#lines + 1] = '    ' .. lane end
    lines[#lines + 1] = '    CFGEDITVIEW 0 0.1 64 16 0 0 0 0 0 0.5'
    lines[#lines + 1] = '    KEYSNAP 0'
    if extra then for _, line in ipairs(extra) do lines[#lines + 1] = line end end
    lines[#lines + 1] = '  >'
    return table.concat(lines, '\n')
end

local function item_chunk(...)
    local parts = { '<ITEM', '  POSITION 0', '  LENGTH 0.4' }
    for i, take in ipairs({ ... }) do
        if i > 1 then parts[#parts + 1] = '  TAKE' end
        parts[#parts + 1] = take
    end
    parts[#parts + 1] = '>'
    return table.concat(parts, '\n') .. '\n'
end

local woodwinds = { 'VELLANE 3 50 0 0 1', 'VELLANE 22 50 0 0 1', 'VELLANE 11 50 0 0 1', 'VELLANE -1 50 0 0 1' }
local spitfire = { 'VELLANE 131 40 0 0 1', 'VELLANE 1 40 0 0 1', 'VELLANE -1 40 0 0 1' }

-- replace: existing lanes swapped in place; events, nested blocks and other
-- lines untouched; unchanged items report false.
do
    local decoy = { '    <X', '      VELLANE 99 1 1 1 1', '    >' }
    local chunk = item_chunk(source(spitfire, decoy))
    local new, changed = lanes.replace(chunk, woodwinds)
    assert(changed)
    assert(table.concat(lanes.read(new), '|') == table.concat(woodwinds, '|'))
    assert(new:find('      VELLANE 99 1 1 1 1', 1, true), 'nested block left alone')
    assert(new:find('    E 960 b0 0b 7f', 1, true) and new:find('    KEYSNAP 0', 1, true))
    assert(not new:find('VELLANE 131', 1, true))
    assert(new:find('    VELLANE 3 50 0 0 1\n', 1, true), 'indentation copied')
    assert(new:find('IGNTEMPO 0 120 4 4\n    VELLANE 3', 1, true), 'lanes stay where the old ones were')
    local again, changed_again = lanes.replace(new, woodwinds)
    assert(not changed_again and again == new)
    -- Spacing differences alone are not a change.
    local spaced = { 'VELLANE  3 50 0 0 1 ', 'VELLANE 22 50 0 0 1', 'VELLANE 11 50 0 0 1', 'VELLANE -1 50 0 0 1' }
    assert(not select(2, lanes.replace(new, spaced)))
end

-- replace: an item without lanes gets them before CFGEDITVIEW; every MIDI
-- take changes, including one inside a non-MIDI source.
do
    local section = '  <SOURCE SECTION\n    LENGTH 2\n' .. source({}):gsub('\n', '\n  '):gsub('^', '  ') .. '\n  >'
    local chunk = item_chunk(source({}), source(spitfire), section)
    local new, changed = lanes.replace(chunk, woodwinds)
    assert(changed)
    assert(count(new, 'VELLANE 3 50 0 0 1') == 3)
    assert(count(new, 'VELLANE 131') == 0)
    assert(new:find('IGNTEMPO 0 120 4 4\n    VELLANE 3 50 0 0 1\n    VELLANE 22 50 0 0 1\n    VELLANE 11 50 0 0 1\n'
        .. '    VELLANE -1 50 0 0 1\n    CFGEDITVIEW', 1, true))
    assert(new:find('      VELLANE 3 50 0 0 1\n', 1, true), 'nested MIDI source keeps its own indentation')
    -- read follows the take number, and looks inside a section source.
    assert(#lanes.read(chunk, 1) == 0)
    assert(lanes.read(chunk, 2)[1] == 'VELLANE 131 40 0 0 1')
    assert(#lanes.read(chunk, 3) == 0 and lanes.read(new, 3)[1] == 'VELLANE 3 50 0 0 1')
    assert(lanes.read(chunk)[1] == nil)
    assert(lanes.read('<ITEM\n  <SOURCE WAVE\n    FILE "a.wav"\n  >\n>\n') == nil)
end

-- A fake project. Tracks: woodwind folder with two template tracks and a
-- flute without a template, all reaching the SWAM instrument track; a
-- Spitfire track with its template; a track with no route anywhere.
local function fake()
    local project = {}
    local tracks, all_items = {}, {}
    local function track(name, opt)
        local t = { name = name, items = {}, sends = {}, instrument = opt and opt.instrument, parent = opt and opt.parent,
            mainsend = not (opt and opt.no_mainsend) }
        tracks[#tracks + 1] = t
        return t
    end
    local function item(t, position, length, chunk, opt)
        local it = { track = t, position = position, length = length, chunk = chunk, midi = not (opt and opt.audio),
            curtake = opt and opt.curtake or 0 }
        t.items[#t.items + 1] = it
        all_items[#all_items + 1] = it
        return it
    end
    local swam = track('SWAM', { instrument = true })
    local strings = track('SWAM STRINGS', { instrument = true })
    local ve_so = track('VE SO', { instrument = true })
    local folder = track('SWAM WW')
    folder.sends[1] = { dest = swam, midiflags = 0, mute = 0 }
    local oboe = track('OBOE', { parent = folder })
    local clarinet = track('CLARINET', { parent = folder })
    local flute2 = track('FLUTE 2', { parent = folder })
    local horn = track('HORN')
    horn.sends[1] = { dest = ve_so, midiflags = 0, mute = 0 }
    local trumpet = track('TRUMPET')
    trumpet.sends[1] = { dest = ve_so, midiflags = 0, mute = 0 }
    local lost = track('LOST')
    local api = {
        CountTracks = function(p) assert(p == project); return #tracks end,
        GetTrack = function(_, i) return tracks[i + 1] end,
        GetTrackMediaItem = function(t, i) return t.items[i + 1] end,
        GetActiveTake = function(it) return it end,
        TakeIsMIDI = function(it) return it.midi end,
        GetMediaItemTrack = function(it) return it.track end,
        GetMediaItemInfo_Value = function(it, key)
            if key == 'D_POSITION' then return it.position end
            if key == 'D_LENGTH' then return it.length end
            if key == 'I_CURTAKE' then return it.curtake end
            error(key)
        end,
        GetItemStateChunk = function(it) return true, it.chunk end,
        SetItemStateChunk = function(it, chunk) it.chunk = chunk; return true end,
        TimeMap_QNToMeasures = function() return 1, 0, 4 end,
        TimeMap2_QNToTime = function(_, qn) return qn * 0.5 end,
        TrackFX_GetInstrument = function(t) return t.instrument and 0 or -1 end,
        GetTrackNumSends = function(t, category) assert(category == 0); return #t.sends end,
        GetTrackSendInfo_Value = function(t, _, i, key)
            local send = t.sends[i + 1]
            if key == 'P_DESTTRACK' then return send.dest end
            if key == 'I_MIDIFLAGS' then return send.midiflags end
            if key == 'B_MUTE' then return send.mute end
            error(key)
        end,
        GetParentTrack = function(t) return t.parent end,
        GetMediaTrackInfo_Value = function(t, key)
            if key == 'B_MAINSEND' then return t.mainsend and 1 or 0 end
            if key == 'IP_TRACKNUMBER' then for i, x in ipairs(tracks) do if x == t then return i end end end
            error(key)
        end,
        GetTrackName = function(t) return true, t.name end,
    }
    return {
        api = api, project = project, all_items = all_items, item = item,
        swam = swam, strings = strings, ve_so = ve_so, folder = folder, oboe = oboe, clarinet = clarinet,
        flute2 = flute2, horn = horn, trumpet = trumpet, lost = lost,
    }
end

-- instrument_track: sends, folder parents, disabled or muted MIDI sends, ties.
do
    local f = fake()
    local api = f.api
    assert(lanes.instrument_track(api, f.oboe) == f.swam)
    assert(lanes.instrument_track(api, f.horn) == f.ve_so)
    assert(lanes.instrument_track(api, f.swam) == f.swam)
    assert(lanes.instrument_track(api, f.lost) == nil)
    f.oboe.mainsend = false
    assert(lanes.instrument_track(api, f.oboe) == nil, 'no parent send, no route')
    f.oboe.mainsend = true
    f.folder.sends[1].midiflags = 31
    assert(lanes.instrument_track(api, f.oboe) == nil, 'MIDI-disabled send is not a route')
    f.folder.sends[1].midiflags = 0; f.folder.sends[1].mute = 1
    assert(lanes.instrument_track(api, f.oboe) == nil, 'muted send is not a route')
    f.folder.sends[1].mute = 0
    f.folder.sends[2] = { dest = f.strings, midiflags = 0, mute = 0 }
    assert(lanes.instrument_track(api, f.oboe) == nil, 'two instruments equally near')
    f.folder.sends[2] = nil
    -- A nearer instrument wins over a farther one.
    f.oboe.sends[1] = { dest = f.strings, midiflags = 0, mute = 0 }
    assert(lanes.instrument_track(api, f.oboe) == f.strings)
end

-- Templates, shared fallback, plan, apply and summary.
do
    local f = fake()
    local api, item = f.api, f.item
    local oboe_t = item(f.oboe, 0, 0.4, item_chunk(source(woodwinds)))
    local clar_t = item(f.clarinet, 0, 0.4, item_chunk(source(woodwinds)))
    local horn_t = item(f.horn, 0, 0.4, item_chunk(source(spitfire)))
    -- Trumpet's first item is too long to be a template (bar ends at 2 s).
    local trumpet_long = item(f.trumpet, 0, 3, item_chunk(source(woodwinds)))
    local oboe_rec = item(f.oboe, 10, 4, item_chunk(source(spitfire)))
    local oboe_ok = item(f.oboe, 20, 4, item_chunk(source(woodwinds)))
    local flute_rec = item(f.flute2, 10, 4, item_chunk(source({})))
    local horn_rec = item(f.horn, 10, 4, item_chunk(source(woodwinds)))
    local horn_open = item(f.horn, 30, 4, item_chunk(source(woodwinds)))
    local lost_rec = item(f.lost, 10, 4, item_chunk(source({})))
    local audio = item(f.lost, 20, 4, '<ITEM\n>\n', { audio = true })

    local resolve = lanes.templates(api, f.project)
    local found, how, template = resolve(f.oboe)
    assert(how == 'template' and template == oboe_t and found[1] == woodwinds[1])
    found, how = resolve(f.flute2)
    assert(how == 'shared' and found[1] == woodwinds[1], 'flute borrows the woodwind template')
    found, how = resolve(f.trumpet)
    assert(how == 'shared' and found[1] == spitfire[1], 'long first item is not a template')
    found, how = resolve(f.lost)
    assert(found == nil and how:find('no instrument', 1, true))

    -- Excluded items never count as templates.
    found, how = lanes.templates(api, f.project, { oboe_t })(f.oboe)
    assert(how == 'shared' and found[1] == woodwinds[1])
    -- A tie between different templates on one instrument gives no shared lanes.
    local tie = lanes.templates(api, f.project, { clar_t })
    assert(select(2, tie(f.oboe)) == 'template')
    local clar_chunk = clar_t.chunk
    clar_t.chunk = item_chunk(source(spitfire))
    found, how = lanes.templates(api, f.project)(f.flute2)
    assert(found == nil and how:find('same instrument', 1, true), 'two templates, one each: no majority')
    clar_t.chunk = clar_chunk
    -- A template's active take decides its lanes.
    local two_takes = item(f.strings, 0, 0.4, item_chunk(source(woodwinds), source(spitfire)), { curtake = 1 })
    assert(select(1, lanes.templates(api, f.project)(f.strings))[1] == spitfire[1])
    two_takes.position = 0.2
    assert(select(1, lanes.templates(api, f.project)(f.strings)) == nil, 'templates start at the project start')
    two_takes.position = 0

    local plan = lanes.plan(api, f.project, f.all_items, { open_takes = { [horn_open] = true } })
    local changing = {}
    for _, change in ipairs(plan.changes) do changing[change.item] = change.source end
    assert(changing[oboe_rec] == 'template' and changing[flute_rec] == 'shared' and changing[horn_rec] == 'template')
    assert(changing[trumpet_long] == 'shared')
    assert(not changing[oboe_t] and not changing[horn_t] and not changing[oboe_ok] and not changing[horn_open])
    assert(not changing[audio] and not changing[lost_rec] and not changing[two_takes])
    assert(plan.matching == 1, 'only oboe_ok already had the right lanes')
    assert(plan.skipped['open in the MIDI editor (close it and run again)'] == 1)
    assert(plan.skipped['LOST: no template, and no instrument found through its routing'] == 1)

    local before = oboe_rec.chunk
    oboe_rec.chunk = before:gsub('E 960 b0 0b 7f', 'E 960 b0 0b 10') -- an earlier step edited the item
    local changed = lanes.apply(api, plan)
    assert(changed == #plan.changes and changed == 4)
    assert(lanes.read(oboe_rec.chunk)[1] == woodwinds[1] and oboe_rec.chunk:find('E 960 b0 0b 10', 1, true))
    assert(lanes.read(flute_rec.chunk)[2] == woodwinds[2])
    assert(lanes.read(horn_rec.chunk)[1] == spitfire[1])
    assert(lanes.read(horn_open.chunk)[1] == woodwinds[1], 'open item untouched')
    assert(lanes.apply(api, plan) == 0, 'second run changes nothing')

    local text = lanes.summary(plan, changed)
    assert(text:find('^CC lanes: 4 items updated, 1 already matched%.'))
    assert(text:find('\n  1 skipped, LOST: no template', 1, true))
    assert(text:find('\n  1 skipped, open in the MIDI editor', 1, true))
    assert(lanes.summary({ changes = {}, matching = 1, skipped = {} }, 1) == 'CC lanes: 1 item updated, 1 already matched.')

    -- Recording finish excludes the new items, so a fresh recording at the
    -- project start is never taken for a template.
    local early = item(f.lost, 0, 0.4, item_chunk(source(spitfire)))
    f.lost.items = { early }
    local excluded = lanes.plan(api, f.project, { early }, { exclude = { early } })
    assert(excluded.considered == 1 and #excluded.changes == 0)
    local not_excluded = lanes.plan(api, f.project, { early })
    assert(not_excluded.considered == 0, 'without exclude it is a template and left alone')
end

-- The Fix CC lanes action: all MIDI items when none are selected, skips the
-- editor's takes, one Undo step, and no Undo step when nothing changes.
do
    local f = fake()
    local item = f.item
    item(f.oboe, 0, 0.4, item_chunk(source(woodwinds)))
    local wrong = item(f.oboe, 10, 4, item_chunk(source(spitfire)))
    local open = item(f.oboe, 20, 4, item_chunk(source(spitfire)))
    local log, undo, deferred, selected = {}, {}, 0, {}
    local extra = {
        EnumProjects = function() return f.project end,
        CountSelectedMediaItems = function() return #selected end,
        GetSelectedMediaItem = function(_, i) return selected[i + 1] end,
        CountMediaItems = function() return #f.all_items end,
        GetMediaItem = function(_, i) return f.all_items[i + 1] end,
        MIDIEditor_GetActive = function() return 'editor' end,
        MIDIEditor_EnumTakes = function(_, i) if i == 0 then return open end end,
        GetMediaItemTake_Item = function(take) return take end,
        Undo_BeginBlock2 = function() undo[#undo + 1] = 'begin' end,
        Undo_EndBlock2 = function(_, name) undo[#undo + 1] = name end,
        PreventUIRefresh = function() end,
        UpdateArrange = function() end,
        ShowConsoleMsg = function(text) log[#log + 1] = text end,
        defer = function() deferred = deferred + 1 end,
    }
    _G.reaper = setmetatable(extra, { __index = f.api })
    dofile('./GPhil_fixMidiCcLanes.lua')
    assert(lanes.read(wrong.chunk)[1] == woodwinds[1] and lanes.read(open.chunk)[1] == spitfire[1])
    assert(#undo == 2 and undo[2] == 'GPhil: Match MIDI CC lanes to track templates' and deferred == 0)
    assert(log[1]:find('^Fix CC lanes %(all MIDI items%)\nCC lanes: 1 item updated, 0 already matched%.'))
    assert(log[1]:find('1 skipped, open in the MIDI editor', 1, true))
    selected = { wrong }
    dofile('./GPhil_fixMidiCcLanes.lua')
    assert(#undo == 2 and deferred == 1 and log[2]:find('(selected items)', 1, true))
    assert(log[2]:find('0 items updated, 1 already matched.', 1, true))
    _G.reaper = nil
end

print('PASS: CC lane read/replace, instrument routing, templates, shared fallback, plan, apply, summary, fix action')
