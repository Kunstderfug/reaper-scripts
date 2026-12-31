local takes = dofile('lib/take_region_names.lua')

-- Naming rules.
local function r(start, name) return { start = start, name = name } end
assert(takes.next_name({}, 10) == nil)
assert(takes.next_name({ r(0, 'Intro'), r(5, 'tuning') }, 10) == nil)
assert(takes.next_name({ r(0, 'take_1'), r(5, 'take_2') }, 10) == 'take_3')
assert(takes.next_name({ r(0, 'take_09') }, 10) == 'take_10')
assert(takes.next_name({ r(0, 'take_007') }, 10) == 'take_008')
assert(takes.next_name({ r(0, 'Mvt2_take_3 ') }, 10) == 'Mvt2_take_4')
-- The nearest earlier take decides the series; a new piece continues its own.
assert(takes.next_name({ r(0, 'Brahms_12'), r(50, 'Mozart_2'), r(5, 'Brahms_13') }, 60) == 'Mozart_3')
assert(takes.next_name({ r(0, 'Brahms_12'), r(50, 'Mozart_2') }, 30) == 'Brahms_13')
-- Never repeat a name: bump past the highest number in that series.
assert(takes.next_name({ r(0, 'take_1'), r(5, 'take_7'), r(9, 'take_2') }, 10) == 'take_8')
-- A region before every take continues the newest series.
assert(takes.next_name({ r(20, 'take_4'), r(30, 'other_1') }, 1) == 'other_2')
-- The color comes from the take the name follows (0 = REAPER's default).
local function c(start, name, color) return { start = start, name = name, color = color } end
local name, color = takes.next_name({ c(0, 'Brahms_12', 0x1000001), c(50, 'Mozart_2', 0x1000002) }, 60)
assert(name == 'Mozart_3' and color == 0x1000002)
name, color = takes.next_name({ c(0, 'take_1', 0x1000003), c(5, 'take_7', 0) }, 10)
assert(name == 'take_8' and color == 0)
-- Text after the number is dropped; the number alone decides the series.
assert(takes.next_name({ r(0, 'CHOPIN_NOCTURNO_7_voicing') }, 10) == 'CHOPIN_NOCTURNO_8')
assert(takes.next_name({ r(0, 'CHOPIN_NOCTURNO_07_voicing ') }, 10) == 'CHOPIN_NOCTURNO_08')
assert(takes.next_name({ r(0, 'X_7_voicing'), r(2, 'X_9_tempo'), r(5, 'X_8') }, 10) == 'X_10')
-- The last number between underscores is the take number.
assert(takes.next_name({ r(0, 'Op_9_2_voicing') }, 10) == 'Op_9_3')
assert(takes.next_name({ r(0, 'Op_9_take_2') }, 10) == 'Op_9_take_3')
-- Non-take names are ignored.
assert(takes.next_name({ r(0, 'take_2'), r(5, 'take 3'), r(6, '_'), r(7, 'take_3b') }, 10) == 'take_3')

-- Insert: runs REAPER's own action, names only the region it created, one undo step.
local function fixture(regions, on_insert, answer)
    local state = { regions = regions, undo = {}, names = {}, prompts = {} }
    local api = {
        GetUserInputs = function(title, count, labels, default)
            assert(count == 1 and labels:find('separator=\n', 1, true))
            state.prompts[#state.prompts + 1] = default
            if answer then return answer(default) end
            return true, default
        end,
        EnumProjects = function() return 'project', '/a.rpp' end,
        CountProjectMarkers = function() return #state.regions, 0, #state.regions end,
        EnumProjectMarkers3 = function(_, i)
            local x = state.regions[i + 1]
            return 1, true, x.start, x.finish, x.name, x.number, x.color or 0
        end,
        GetSetProjectInfo_String = function(_, key)
            return true, state.regions[tonumber(key:match('%d+$')) + 1].guid
        end,
        Undo_BeginBlock2 = function() state.undo[#state.undo + 1] = 'begin' end,
        Undo_EndBlock2 = function(_, label) state.undo[#state.undo + 1] = label end,
        UpdateTimeline = function() end,
        Main_OnCommand = function(command) assert(command == 40174); on_insert(state) end,
        SetProjectMarkerByIndex2 = function(_, index, isrgn, _, _, _, name, color)
            assert(isrgn)
            state.regions[index + 1].name = name
            state.regions[index + 1].color = color
        end,
    }
    return api, state
end
local api, s = fixture({
    { start = 0, finish = 4, name = 'take_1', number = 1, guid = 'a' },
    { start = 5, finish = 9, name = '', number = 2, guid = 'b' },     -- older unnamed: left alone
    { start = 10, finish = 14, name = 'take_2', number = 3, guid = 'c', color = 0x10000ff },
}, function(state)
    table.insert(state.regions, { start = 20, finish = 25, name = '', number = 4, guid = 'd' })
end)
local names = takes.insert(api)
assert(#names == 1 and names[1] == 'take_3')
assert(s.regions[4].name == 'take_3' and s.regions[4].color == 0x10000ff and s.regions[2].name == '')
assert(s.undo[1] == 'begin' and s.undo[2] == 'Insert take region take_3' and #s.undo == 2)
assert(#s.prompts == 1 and s.prompts[1] == 'take_3')

-- The name dialog: typed names win, Cancel keeps the suggestion, an empty name leaves it unnamed.
local function one_take(answer)
    return fixture({ { start = 0, finish = 4, name = 'take_1', number = 1, guid = 'a', color = 0x1000005 } },
        function(state) table.insert(state.regions, { start = 5, finish = 9, name = '', number = 2, guid = 'b' }) end,
        answer)
end
api, s = one_take(function() return true, '  take_1, retry ' end)
assert(takes.insert(api)[1] == 'take_1, retry' and s.regions[2].name == 'take_1, retry' and s.regions[2].color == 0x1000005)
api, s = one_take(function() return false, '' end)
assert(takes.insert(api)[1] == 'take_2' and s.regions[2].name == 'take_2')
api, s = one_take(function() return true, '  ' end)
assert(#takes.insert(api) == 0 and s.regions[2].name == '' and s.undo[2] == 'Insert region from time selection')

-- No time selection: REAPER makes nothing, so nothing is renamed and no dialog opens.
api, s = fixture({ { start = 0, finish = 4, name = 'take_1', number = 1, guid = 'a' } }, function() end)
assert(#takes.insert(api) == 0 and s.regions[1].name == 'take_1' and #s.prompts == 0)

-- No take named yet: the dialog opens empty; leaving it empty keeps the region unnamed.
api, s = fixture({}, function(state)
    table.insert(state.regions, { start = 0, finish = 4, name = '', number = 1, guid = 'a' })
end)
assert(#takes.insert(api) == 0 and s.regions[1].name == '' and s.undo[2] == 'Insert region from time selection')
assert(s.prompts[1] == '')
-- ...and a typed first name starts the series.
api, s = fixture({}, function(state)
    table.insert(state.regions, { start = 0, finish = 4, name = '', number = 1, guid = 'a', color = 0x1000009 })
end, function() return true, 'CHOPIN_NOCTURNO_1' end)
assert(takes.insert(api)[1] == 'CHOPIN_NOCTURNO_1' and s.regions[1].color == 0x1000009)

print('PASS: take naming and color, series choice, padding, no repeats, name dialog, and one-step insert')
