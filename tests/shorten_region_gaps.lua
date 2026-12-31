local plan = assert(loadfile('GPhil_shortenRegionGaps.lua'))('test')

local function item(start, finish)
    return { start = start, finish = finish }
end

local function near(actual, expected)
    assert(math.abs(actual - expected) < 1e-7, tostring(actual) .. ' ~= ' .. tostring(expected))
end

local function check(items, gap, expectedPositions, expectedCuts)
    local moves, cuts, total = plan(items, 10, 50, gap)
    assert(moves, cuts)
    for _, move in ipairs(moves) do
        near(move.position, assert(expectedPositions[move.item], 'unexpected or duplicate move'))
        expectedPositions[move.item] = nil
    end
    assert(next(expectedPositions) == nil, 'missing move')
    assert(#cuts == #expectedCuts, 'wrong cut count')
    local removed = 0
    for i, bounds in ipairs(expectedCuts) do
        local cut = cuts[i]
        assert(cut.start >= bounds[1] and cut.finish <= bounds[2], 'cut outside shared gap')
        near(cut.finish - cut.start, bounds[2] - bounds[1] - gap)
        removed = removed + bounds[2] - bounds[1] - gap
    end
    near(total, removed)
end

-- Tracks arrive out of order. A nested clip and an overlapping tail must not
-- create gaps. All microphones shift together, including a delayed start.
local main, side, bass = item(25, 29), item(25, 27), item(26, 30)
local short, exact, last = item(31, 32), item(34, 35), item(45, 48)
check({
    item(50, 55), main, last, item(11, 16), side, short, item(12, 13),
    item(1, 10), exact, bass, item(15, 18),
}, 2, {
    [main] = 20, [side] = 20, [bass] = 21, [short] = 26, [exact] = 29, [last] = 32,
}, { {18, 25}, {35, 45} })

-- Fractional and zero targets, including clips exactly on the region edges.
local ending = item(49.25, 50)
check({ item(10, 12.5), ending }, 0.25, { [ending] = 12.75 }, { {12.5, 49.25} })
check({ item(10, 12.5), ending }, 0, { [ending] = 12.5 }, { {12.5, 49.25} })

check({}, 2, {}, {})
check({ item(20, 30) }, 2, {}, {})
check({ item(10, 12), item(12, 15), item(16, 18), item(20, 25) }, 2, {}, {})

for _, crossing in ipairs({ item(9, 11), item(49, 51), item(9, 51) }) do
    local moves, message = plan({ item(15, 20), item(30, 35), crossing }, 10, 50, 2)
    assert(moves == nil and type(message) == 'string' and message ~= '', 'expected boundary error')
end

-- Run the full action with a selected parent and a separately selected child.
-- Clips at 10–14, 25–29 and 40–44 remove 16–25 and 31–40.
local function run_action(collapsed)
    local function region(id, start, finish, selected)
        return { I_NUMBER = id, D_STARTPOS = start, D_ENDPOS = finish,
            B_ISREGION = 1, B_UISEL = selected and 1 or 0 }
    end
    local timeline = {
        region(1, 10, 50, true),
        region(2, 10, 29),
        region(3, 25, 29),
        region(4, 26, 42, true),
        { B_ISREGION = 0, D_STARTPOS = 40 },
        region(5, 40, 50),
        region(6, 42, 55),
        region(7, 60, 70),
    }
    if collapsed then timeline[#timeline + 1] = region(8, 33, 38) end
    local clips = {}
    for _, position in ipairs({10, 25, 40}) do
        clips[#clips + 1] = { D_POSITION = position, D_LENGTH = 4, C_LOCK = 0 }
    end
    local writes, undo, warning = 0, 0, nil
    local function noop() end
    local api = {
        defer = noop, GetPlayState = function() return 0 end,
        GetExtState = function() return '' end, SetExtState = noop,
        GetUserInputs = function(_, count)
            assert(count == 2)
            return true, '1,2'
        end,
        ShowMessageBox = function(text) warning = text end,
        GetNumRegionsOrMarkers = function() return #timeline end,
        GetRegionOrMarker = function(_, i) return timeline[i + 1] end,
        GetRegionOrMarkerInfo_Value = function(_, ref, key) return ref[key] end,
        SetRegionOrMarkerInfo_Value = function(_, ref, key, value)
            writes = writes + 1
            ref[key] = value
            if ref.B_ISREGION == 1 then assert(ref.D_STARTPOS < ref.D_ENDPOS) end
            return true
        end,
        CountMediaItems = function() return #clips end,
        GetMediaItem = function(_, i) return clips[i + 1] end,
        GetMediaItemInfo_Value = function(ref, key) return ref[key] end,
        SetMediaItemPosition = function(ref, value)
            writes = writes + 1
            ref.D_POSITION = value
            return true
        end,
        Undo_BeginBlock2 = function() undo = undo + 1 end,
        Undo_EndBlock2 = noop, PreventUIRefresh = noop, UpdateArrange = noop,
    }
    local env = setmetatable({ reaper = api }, { __index = _G })
    assert(loadfile('GPhil_shortenRegionGaps.lua', 't', env))()
    if collapsed then
        assert(warning and writes == 0 and undo == 0, 'collapsed region must stop the entire edit')
        return
    end
    assert(not warning, warning)
    assert(undo == 1)
    for i, position in ipairs({10, 16, 22}) do near(clips[i].D_POSITION, position) end
    local expected = { {10, 32}, {10, 20}, {16, 20}, {17, 24}, {22}, {22, 32}, {42, 55}, {60, 70} }
    for i, bounds in ipairs(expected) do
        near(timeline[i].D_STARTPOS, bounds[1])
        if bounds[2] then near(timeline[i].D_ENDPOS, bounds[2]) end
    end
end

run_action(false)
run_action(true)
print('shorten_region_gaps passed')
