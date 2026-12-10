-- Quick action: smart-quantize selected notes in the MIDI editor, or else the
-- selected MIDI items, using the settings last chosen in the Smart quantize
-- window. No window. The last result is kept in transient ExtState
-- GPhil_SmartQuantize/last_report.
local root = assert(debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])'))
-- Prevent REAPER's automatic script Undo point when nothing changes.
-- The quantize module supplies the explicit Undo block when notes move.
reaper.defer(function() end)
local ok, result = xpcall(function()
    local quantize = dofile(root .. 'lib/smart_quantize_reaper.lua')
    local project = reaper.EnumProjects(-1, '')
    local plan = quantize.plan(reaper, project, 'auto', quantize.load_settings(reaper))
    local moved = quantize.apply(reaper, project, plan)
    return moved .. ' notes moved.\n' .. quantize.summary(plan)
end, debug.traceback)
reaper.SetExtState('GPhil_SmartQuantize', 'last_report', ok and result or ('Failed: ' .. tostring(result)), false)
if not ok then reaper.ShowConsoleMsg('Smart quantize failed:\n' .. tostring(result) .. '\n') end
