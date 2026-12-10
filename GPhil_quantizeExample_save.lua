-- Save the selected MIDI items (or, with none selected, the MIDI editor's
-- takes) as finished quantize examples. Run it when a take's quantizing is
-- done. Recordings themselves are saved by the Prepare/Align recorded MIDI
-- toggles. Files go to /Volumes/DEV/gphil-quantize-examples unless ExtState
-- GPhil_QuantizeExamples/folder names another folder.
local root = assert(debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])'))
reaper.defer(function() end) -- no Undo point: nothing in the project changes
local ok, result = xpcall(function()
    local examples = dofile(root .. 'lib/quantize_examples.lua')
    local quantize = dofile(root .. 'lib/smart_quantize_reaper.lua')
    local project = reaper.EnumProjects(-1, '')
    local targets = {}
    for i = 0, reaper.CountSelectedMediaItems(project) - 1 do
        local item = reaper.GetSelectedMediaItem(project, i)
        local take = reaper.GetActiveTake(item)
        if take and reaper.TakeIsMIDI(take) then targets[#targets + 1] = { item = item, take = take } end
    end
    if #targets == 0 then
        for _, take in ipairs(quantize.editor_takes(reaper, project)) do
            targets[#targets + 1] = { item = reaper.GetMediaItemTake_Item(take), take = take }
        end
    end
    if #targets == 0 then return 'Select MIDI items to save as quantize examples.' end
    local saved = 0
    for _, target in ipairs(targets) do
        if examples.save_final(reaper, project, target.item, target.take, 'confirmed') then saved = saved + 1 end
    end
    local unchanged = #targets - saved
    return 'Saved ' .. saved .. ' quantize example' .. (saved == 1 and '' or 's')
        .. (unchanged > 0 and (' (' .. unchanged .. ' already saved)') or '') .. '.'
end, debug.traceback)
local message = ok and result or ('Saving quantize examples failed:\n' .. tostring(result))
reaper.SetExtState('GPhil_QuantizeExamples', 'last_report', message, false)
if not ok then
    reaper.ShowConsoleMsg(message .. '\n')
else
    -- A short note next to the mouse, cleared after two seconds.
    local x, y = reaper.GetMousePosition()
    reaper.TrackCtl_SetToolTip(message, x + 12, y + 12, true)
    local until_time = reaper.time_precise() + 2
    local function clear()
        if reaper.time_precise() < until_time then reaper.defer(clear)
        else reaper.TrackCtl_SetToolTip('', 0, 0, false) end
    end
    reaper.defer(clear)
end
