-- Shorten empty space shared by all tracks in one selected region.
-- Media stays intact. Track automation, tempo and non-contained regions stay at project time.
local EPS = 0.0000005

local function plan(items, start, finish, gap)
    local inside = {}
    for _, item in ipairs(items) do
        if item.finish > start + EPS and item.start < finish - EPS then
            if item.start < start - EPS or item.finish > finish + EPS then
                return nil, "An item crosses a region edge. Adjust the region to contain whole clips."
            end
            inside[#inside + 1] = item
        end
    end
    table.sort(inside, function(a, b) return a.start < b.start end)

    -- The furthest occupied edge includes overlapping takes and staggered mics.
    local moves, cuts, removed = {}, {}, 0
    local edge
    for _, item in ipairs(inside) do
        if edge and item.start > edge + gap + EPS then
            cuts[#cuts + 1] = { start = edge + gap, finish = item.start }
            removed = removed + (item.start - edge - gap)
        end
        if removed > 0 then
            moves[#moves + 1] = { item = item, position = item.start - removed }
        end
        edge = math.max(edge or item.finish, item.finish)
    end
    return moves, cuts, removed
end

if ... == "test" then return plan end

local r = reaper
local title = "Shorten gaps in selected region"
local section = "GPhil_shortenRegionGaps"
local function message(text) r.ShowMessageBox(text, title, 0) end

local function read_timeline()
    local selected, regions, markers = {}, {}, {}
    for i = 0, r.GetNumRegionsOrMarkers(0) - 1 do
        local ref = r.GetRegionOrMarker(0, i, "")
        local function get(key) return r.GetRegionOrMarkerInfo_Value(0, ref, key) end
        local entry = { ref = ref, start = get("D_STARTPOS") }
        if get("B_ISREGION") == 0 then
            markers[#markers + 1] = entry
        else
            entry.finish = get("D_ENDPOS")
            entry.id = math.floor(get("I_NUMBER"))
            regions[#regions + 1] = entry
            if get("B_UISEL") > 0 then selected[#selected + 1] = entry end
        end
    end
    return selected, regions, markers
end

local function prompt(regions)
    if #regions == 0 then return message("Select a region in the ruler or Region/Marker Manager.") end
    local default = r.GetExtState(section, "gap")
    if default == "" then default = "2" end
    local region = regions[1]
    local ok, value
    if #regions == 1 then
        ok, value = r.GetUserInputs(title .. " #" .. region.id, 1, "Maximum gap (seconds)", default)
    else
        local ids = {}
        for _, row in ipairs(regions) do ids[#ids + 1] = tostring(row.id) end
        ok, value = r.GetUserInputs("Selected regions " .. table.concat(ids, " / "), 2,
            "Region number,Maximum gap (seconds)", "," .. default)
        if not ok then return end
        local id, seconds = value:match("^([^,]*),(.*)$")
        region = nil
        for _, row in ipairs(regions) do
            if row.id == tonumber(id) then region = row end
        end
        if not region then return message("Enter one of the selected region numbers.") end
        value = seconds
    end
    if not ok then return end
    local gap = tonumber(value)
    if not gap or gap < 0 or gap >= math.huge then return message("Enter zero or a positive number of seconds.") end
    r.SetExtState(section, "gap", tostring(gap), true)
    return region, gap
end

local function read_items()
    local items = {}
    for i = 0, r.CountMediaItems(0) - 1 do
        local ref = r.GetMediaItem(0, i)
        local start = r.GetMediaItemInfo_Value(ref, "D_POSITION")
        items[#items + 1] = { ref = ref, start = start, finish = start + r.GetMediaItemInfo_Value(ref, "D_LENGTH") }
    end
    return items
end

local function shifted(time, cuts)
    local removed = 0
    for _, cut in ipairs(cuts) do
        if time <= cut.start then break end
        removed = removed + math.min(time, cut.finish) - cut.start
    end
    return time - removed
end

-- Map both edges from the original timeline, even for nested regions that
-- aren't selected. A region spanning a cut loses only the time cut inside it.
local function plan_regions(parent, regions, cuts)
    local edits = {}
    for _, row in ipairs(regions) do
        if row.start >= parent.start - EPS and row.finish <= parent.finish + EPS then
            local start, finish = shifted(row.start, cuts), shifted(row.finish, cuts)
            if start ~= row.start or finish ~= row.finish then
                if finish <= start + EPS then
                    return nil, "This gap would erase region #" .. row.id ..
                        ". Increase the gap or adjust that region. No changes made."
                end
                edits[#edits + 1] = { row = row, start = start, finish = finish }
            end
        end
    end
    return edits
end

local function set_position(ref, key, position)
    r.SetRegionOrMarkerInfo_Value(0, ref, key, position)
    assert(math.abs(r.GetRegionOrMarkerInfo_Value(0, ref, key) - position) < EPS,
        "Could not update a region or marker.")
end

local function apply(moves, edits, markers, region, cuts)
    for _, move in ipairs(moves) do
        assert(r.SetMediaItemPosition(move.item.ref, move.position, false), "Could not move an item.")
    end
    for _, marker in ipairs(markers) do
        if marker.start > region.start and marker.start < region.finish then
            local position = shifted(marker.start, cuts)
            if position ~= marker.start then
                set_position(marker.ref, "D_STARTPOS", position)
            end
        end
    end
    for _, edit in ipairs(edits) do
        -- Move the left edge first so the new end never precedes the old start.
        if edit.start ~= edit.row.start then
            set_position(edit.row.ref, "D_STARTPOS", edit.start)
        end
        set_position(edit.row.ref, "D_ENDPOS", edit.finish)
    end
end

local function main()
    if r.GetPlayState() ~= 0 then return message("Stop playback or recording first.") end
    local selected, regions, markers = read_timeline()
    local region, gap = prompt(selected)
    if not region then return end
    local moves, cuts = plan(read_items(), region.start, region.finish, gap)
    if not moves then return message(cuts) end
    if #cuts == 0 then return message("No shared gaps longer than the maximum.") end
    for _, move in ipairs(moves) do
        if math.floor(r.GetMediaItemInfo_Value(move.item.ref, "C_LOCK")) & 1 ~= 0 then
            return message("A clip that would move is locked. No changes made.")
        end
    end

    local edits, err = plan_regions(region, regions, cuts)
    if not edits then return message(err) end

    r.Undo_BeginBlock2(0)
    r.PreventUIRefresh(1)
    local ok, err = pcall(apply, moves, edits, markers, region, cuts)
    r.PreventUIRefresh(-1)
    r.Undo_EndBlock2(0, title .. " #" .. region.id, -1)
    r.UpdateArrange()
    if not ok then message(tostring(err) .. "\nUndo this action to revert partial changes.") end
end

r.defer(function() end) -- No automatic undo point for cancel or no changes.
main()
