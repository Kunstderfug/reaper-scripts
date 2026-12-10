local examples = dofile('lib/quantize_examples.lua')
local PPQ = 960
local folder = '/Volumes/DEV/agent-tmp/quantize-examples-test'
os.execute("rm -rf '" .. folder .. "'")

-- Fake REAPER: 120 bpm, 4/4, items with one MIDI take each.
local function fixture()
    local project = { ext = {}, dirty = 0 }
    local items, guid_count = {}, 0
    local tracks = { { guid = '{T1}', name = 'Piano RH' }, { guid = '{T2}', name = 'Piano LH' } }
    local function add(track, start_qn, length_qn, onsets, guid)
        local take = { guid = guid, origin = start_qn, notes = {} }
        for i, q in ipairs(onsets) do
            local s = math.floor((q - start_qn) * PPQ + 0.5)
            take.notes[i] = { start = s, finish = s + 200, pitch = 60 + i, chan = 0, vel = 90 }
        end
        local item = { track = tracks[track], start_qn = start_qn, length_qn = length_qn, take = take }
        items[#items + 1] = item
        return item
    end
    local api = {
        GetExtState = function(section, key)
            assert(section == 'GPhil_QuantizeExamples' and key == 'folder'); return folder
        end,
        GetProjExtState = function(_, _, key) return 1, project.ext[key] or '' end,
        SetProjExtState = function(_, _, key, value) project.ext[key] = value end,
        genGuid = function() guid_count = guid_count + 1; return '{P' .. guid_count .. '}' end,
        EnumProjects = function(i)
            if i == -1 or i == 0 then return project, '/Music/Concerto.RPP' end
        end,
        RecursiveCreateDirectory = function(path) os.execute("mkdir -p '" .. path .. "'"); return 1 end,
        GetSetMediaItemTakeInfo_String = function(take) return true, take.guid end,
        MIDI_CountEvts = function(take) return #take.notes, #take.notes, 0, 0 end,
        MIDI_GetNote = function(take, i)
            local n = take.notes[i + 1]
            return true, false, false, n.start, n.finish, n.chan, n.pitch, n.vel
        end,
        MIDI_GetProjQNFromPPQPos = function(take, ppq) return take.origin + ppq / PPQ end,
        MIDI_GetProjTimeFromPPQPos = function(take, ppq) return (take.origin + ppq / PPQ) / 2 end,
        GetMediaItemTrack = function(item) return item.track end,
        GetTrackName = function(track) return true, track.name end,
        GetTrackGUID = function(track) return track.guid end,
        GetMediaItemInfo_Value = function(item, key)
            return ({ D_POSITION = item.start_qn / 2, D_LENGTH = item.length_qn / 2 })[key]
        end,
        TimeMap2_timeToQN = function(_, time) return time * 2 end,
        TimeMap2_QNToTime = function(_, qn) return qn / 2 end,
        TimeMap_QNToMeasures = function(_, qn)
            local bar = math.floor(qn / 4 + 1e-9); return bar, bar * 4, bar * 4 + 4
        end,
        GetActiveTake = function(item) return item.take end,
        TakeIsMIDI = function() return true end,
        CountMediaItems = function() return #items end,
        GetMediaItem = function(_, i) return items[i + 1] end,
        IsProjectDirty = function() return project.dirty end,
    }
    return api, project, add
end

local function read(path)
    local file = assert(io.open(path, 'r')); local text = file:read('a'); file:close(); return text
end
local function list(dir)
    local names = {}
    local pipe = io.popen("ls '" .. dir .. "' 2>/dev/null")
    for name in pipe:lines() do names[#names + 1] = name end
    pipe:close()
    return names
end

local api, project, add = fixture()
local recorder = examples.recorder(api)
local played = add(1, 4, 8, { 4.02, 4.97, 5.26, 5.49, 5.71 }, '{TAKE-A}')
local other = add(2, 4, 8, { 4.01, 6.02 }, '{TAKE-B}') -- not recorded this session

-- 1. A recording is saved as played, with its bars and an overdub flag.
recorder.poll()
assert(recorder.recorded({ project = project, items = { played }, overdub = {} }) == 1)
local dir = folder .. '/projects/P1'
assert(project.ext.id == 'P1', 'project id stored in the project')
assert(read(dir .. '/project.txt'):match('name=Concerto.RPP\npath=/Music/Concerto.RPP'))
local raws = list(dir .. '/raw')
assert(#raws == 1 and raws[1]:match('_TAKE%-A%.txt$'), table.concat(raws, ','))
local raw = examples.parse(read(dir .. '/raw/' .. raws[1]))
assert(raw.fields.kind == 'raw' and raw.fields.source == 'new' and raw.fields.track == 'T1')
assert(raw.fields.track_name == 'Piano RH' and raw.fields.take == 'TAKE-A')
assert(#raw.notes == 5 and math.abs(raw.notes[2].qn - 4.97) < 1e-3 and raw.notes[2].pitch == 62)
assert(math.abs(raw.notes[2].time - raw.notes[2].qn / 2) < 1e-9 and raw.notes[1].vel == 90)
assert(raw.item.start_qn == 4 and raw.item.end_qn == 12)
assert(#raw.bars >= 3 and raw.bars[1].start == 0 and raw.bars[1].length == 4, 'bars cover the item')
-- An overdub of the same take is kept as a second raw file.
recorder.recorded({ project = project, items = { played }, overdub = { [played] = true } })
raws = list(dir .. '/raw')
assert(#raws == 2, 'second raw file')
local sources = {}
for _, name in ipairs(raws) do sources[examples.parse(read(dir .. '/raw/' .. name)).fields.source] = true end
assert(sources.new and sources.overdub)

-- 2. Saving the project before quantizing saves no final: nothing is finished.
project.dirty = 1; recorder.poll()
project.dirty = 0
assert(recorder.poll() == 0 and #list(dir .. '/final') == 0, 'untouched take is not a final')

-- 3. After quantizing, saving the project saves the final of the recorded take only.
for _, n in ipairs(played.take.notes) do n.start = math.floor(n.start / 240 + 0.5) * 240 end
project.dirty = 1; assert(recorder.poll() == 0)
project.dirty = 0; assert(recorder.poll() == 1)
local finals = list(dir .. '/final')
assert(#finals == 1 and finals[1] == 'TAKE-A.txt', table.concat(finals, ','))
local final = examples.parse(read(dir .. '/final/TAKE-A.txt'))
assert(final.fields.kind == 'final' and final.fields.label == 'saved')
assert(math.abs(final.notes[2].qn - 5) < 1e-9 and math.abs(final.notes[3].qn - 5.25) < 1e-9)

-- 4. Unchanged notes are not rewritten; "confirmed" upgrades and then sticks.
assert(examples.save_final(api, project, played, played.take, 'saved') == nil)
assert(examples.save_final(api, project, played, played.take, 'confirmed'))
assert(examples.parse(read(dir .. '/final/TAKE-A.txt')).fields.label == 'confirmed')
assert(examples.save_final(api, project, played, played.take, 'saved') == nil)
assert(examples.parse(read(dir .. '/final/TAKE-A.txt')).fields.label == 'confirmed')
-- Any item can be confirmed by hand, even without a raw recording.
assert(examples.save_final(api, project, other, other.take, 'confirmed'))
assert(#list(dir .. '/final') == 2)
assert(#list(dir .. '/raw') == 2 and not read(dir .. '/raw/' .. raws[1]):match('%.part'))

-- 5. The recording toggle saves the raw take before preparing it, polls for
--    project saves between recordings, and keeps preparing if saving fails.
do
    local toggle = dofile('lib/midi_record_toggle.lua')
    local order, deferred, ext, polls = {}, {}, {}, 0
    local batch
    local fake_api = {
        get_action_context = function() return false, '', 0, 5 end,
        GetExtState = function(_, key) return ext[key] or '' end,
        SetExtState = function(_, key, value) ext[key] = value end,
        DeleteExtState = function(_, key) ext[key] = nil end,
        SetToggleCommandState = function() end, RefreshToolbar2 = function() end,
        time_precise = function() return 1 end, atexit = function() end,
        defer = function(fn) deferred[#deferred + 1] = fn end,
        ShowConsoleMsg = function(text) order[#order + 1] = 'console:' .. text:match('^[^\n]*') end,
    }
    local services = {
        native = { resolve_binary = function() return '/bin' end },
        watcher = { new = function()
            return { poll = function() local b = batch; batch = nil; return b end }
        end },
        finish = { run = function() order[#order + 1] = 'finish'; return nil end },
        examples = {
            recorded = function() order[#order + 1] = 'raw'; error('disk full') end,
            poll = function() polls = polls + 1; return 0 end,
        },
    }
    toggle.start(fake_api, '/bundle/', 'align', services)
    assert(polls == 1, 'polls for saves while idle')
    batch = { items = {} }
    table.remove(deferred, 1)()
    assert(order[1] == 'raw' and order[2] == 'console:Saving the quantize example failed:'
        and order[3] == 'finish', table.concat(order, ' / '))
    assert(polls == 1, 'no save poll on a recording tick')
end

os.execute("rm -rf '" .. folder .. "'")
print('quantize_examples tests passed')
