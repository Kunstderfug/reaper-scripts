-- Name a new region after the previous take: take_3 -> take_4.
--
-- "Previous take" is the nearest region before the new one whose name has a
-- number between underscores, at the end or followed by more text
-- (take_3, CHOPIN_NOCTURNO_7_voicing). The last such number is the take
-- number. The new name keeps the text before it and drops any text after it
-- (CHOPIN_NOCTURNO_7_voicing -> CHOPIN_NOCTURNO_8). The new number is one
-- more than the highest number already used with that same prefix, so names
-- never repeat. With no such region yet, the new region stays unnamed.
local M = {}

local function trim(text) return (text or ''):match('^%s*(.-)%s*$') end

-- 'Mvt2_take_07' -> 'Mvt2_take_', '07', ''
-- 'CHOPIN_NOCTURNO_7_voicing' -> 'CHOPIN_NOCTURNO_', '7', '_voicing'
function M.parse(name)
    name = trim(name)
    local prefix, digits = name:match('^(.+_)(%d+)$')
    if prefix then return prefix, digits, '' end
    local suffix
    prefix, digits, suffix = name:match('^(.+_)(%d+)(_.*)$')
    if prefix then return prefix, digits, suffix end
end

-- regions: { start = seconds, name = string, color = REAPER color }. Returns
-- the name for a region starting at `start` and the color of the take it
-- follows, or nil when no region looks like a take yet.
function M.next_name(regions, start)
    local takes = {}
    for _, region in ipairs(regions) do
        local prefix, digits = M.parse(region.name)
        if prefix then
            takes[#takes + 1] = { start = region.start, prefix = prefix, digits = digits, number = tonumber(digits),
                color = region.color or 0 }
        end
    end
    if #takes == 0 then return nil end
    local function later(a, b)
        if not b then return true end
        if a.start ~= b.start then return a.start > b.start end
        return a.number > b.number
    end
    local previous, last
    for _, take in ipairs(takes) do
        if take.start <= start and later(take, previous) then previous = take end
        if later(take, last) then last = take end
    end
    -- A region placed before every take continues the newest take series.
    previous = previous or last
    local highest = 0
    for _, take in ipairs(takes) do
        if take.prefix == previous.prefix and take.number > highest then highest = take.number end
    end
    return previous.prefix .. string.format('%0' .. #previous.digits .. 'd', highest + 1), previous.color
end

local function read_regions(api, project)
    local regions = {}
    local _, markers, region_count = api.CountProjectMarkers(project)
    local total = (markers or 0) + (region_count or 0)
    for index = 0, total - 1 do
        local found, is_region, start, finish, name, number, color = api.EnumProjectMarkers3(project, index)
        if found ~= 0 and is_region then
            local _, guid = api.GetSetProjectInfo_String(project, 'MARKER_GUID:' .. index, '', false)
            regions[#regions + 1] = {
                index = index, start = start, finish = finish, name = name or '', number = number,
                color = color or 0, key = (guid ~= nil and guid ~= '') and guid or ('#' .. tostring(number)),
            }
        end
    end
    return regions
end

-- Insert a region from the time selection (REAPER's own Shift+R action), then
-- ask for its name with the next take name filled in: Enter keeps it, or type
-- over it. Cancel keeps the suggested name. Colored after the previous take,
-- all as one undo step. Returns the new names.
local INSERT_REGION_FROM_TIME_SELECTION = 40174

local function ask_name(api, suggested)
    local ok, typed = api.GetUserInputs('Name region', 1, 'Region name:,separator=\n,extrawidth=220', suggested or '')
    if not ok then return suggested end
    typed = trim(typed)
    if typed == '' then return nil end
    return typed
end

function M.insert(api)
    local project = api.EnumProjects(-1, '')
    local before = {}
    for _, region in ipairs(read_regions(api, project)) do before[region.key] = true end
    api.Undo_BeginBlock2(project)
    api.Main_OnCommand(INSERT_REGION_FROM_TIME_SELECTION, 0)
    api.UpdateTimeline()
    local regions = read_regions(api, project)
    local fresh, named = {}, {}
    for _, region in ipairs(regions) do
        if not before[region.key] then fresh[#fresh + 1] = region
        elseif trim(region.name) ~= '' then named[#named + 1] = region end
    end
    local names = {}
    for _, region in ipairs(fresh) do
        local suggested, color = M.next_name(named, region.start)
        local name = ask_name(api, suggested)
        if name then
            if not suggested then color = region.color end
            api.SetProjectMarkerByIndex2(project, region.index, true, region.start, region.finish,
                region.number, name, color, 0)
            named[#named + 1] = { start = region.start, name = name, color = color }
            names[#names + 1] = name
        end
    end
    api.UpdateTimeline()
    local label = 'Insert region from time selection'
    if names[1] then label = 'Insert take region ' .. names[1] end
    api.Undo_EndBlock2(project, label, -1)
    return names
end

return M
