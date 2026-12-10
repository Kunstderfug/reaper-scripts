-- Give MIDI items the CC lanes of their track's template item: the short MIDI
-- item at the very start of the project whose lanes were set up by hand.
-- Tracks without a template borrow the lanes used by the other tracks that
-- play the same instrument (for example one Vienna Ensemble Pro instance).
--
-- Works on the selected items, or on every MIDI item when none are selected.
-- Items open in the MIDI editor are skipped (the editor would write its own
-- lanes back when it closes). One Undo step; the report goes to the console.
local root = assert(debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])'))
local lanes = dofile(root .. 'lib/midi_cc_lanes.lua')

local function open_takes(api)
    local open = {}
    local editor = api.MIDIEditor_GetActive()
    if not editor then return open end
    if api.MIDIEditor_EnumTakes then
        local i = 0
        while true do
            local take = api.MIDIEditor_EnumTakes(editor, i, false)
            if not take then break end
            open[api.GetMediaItemTake_Item(take)] = true
            i = i + 1
        end
    else
        local take = api.MIDIEditor_GetTake(editor)
        if take then open[api.GetMediaItemTake_Item(take)] = true end
    end
    return open
end

local function run(api)
    local project = api.EnumProjects(-1, '')
    local items = {}
    for i = 0, api.CountSelectedMediaItems(project) - 1 do items[#items + 1] = api.GetSelectedMediaItem(project, i) end
    local scope = 'selected items'
    if #items == 0 then
        scope = 'all MIDI items'
        for i = 0, api.CountMediaItems(project) - 1 do items[#items + 1] = api.GetMediaItem(project, i) end
    end
    local plan = lanes.plan(api, project, items, { open_takes = open_takes(api) })
    local changed = 0
    if #plan.changes > 0 then
        local originals = {}
        for _, change in ipairs(plan.changes) do
            local ok, chunk = api.GetItemStateChunk(change.item, '', false)
            assert(ok, 'Cannot read a MIDI item; nothing changed.')
            originals[#originals + 1] = { item = change.item, chunk = chunk }
        end
        api.Undo_BeginBlock2(project)
        api.PreventUIRefresh(1)
        local ok, err = xpcall(function() changed = lanes.apply(api, plan) end, debug.traceback)
        local restored = true
        if not ok then
            for _, original in ipairs(originals) do
                local success, value = pcall(api.SetItemStateChunk, original.item, original.chunk, false)
                restored = restored and success and value == true
            end
        end
        api.PreventUIRefresh(-1)
        api.Undo_EndBlock2(project, ok and 'GPhil: Match MIDI CC lanes to track templates'
            or 'GPhil: Match MIDI CC lanes failed (restore)', -1)
        api.UpdateArrange()
        if not ok then error(tostring(err) .. (restored and '\nItems restored.'
            or '\nRestoring failed. Use Undo to restore the items.'), 0) end
    end
    return 'Fix CC lanes (' .. scope .. ')\n' .. lanes.summary(plan, changed), #plan.changes
end

local ok, result, planned = xpcall(run, debug.traceback, reaper)
reaper.ShowConsoleMsg((ok and result or ('Fix CC lanes failed:\n' .. tostring(result))) .. '\n')
-- Without changes there is no Undo block; this keeps REAPER from adding an
-- empty Undo step for the script.
if not ok or planned == 0 then reaper.defer(function() end) end
