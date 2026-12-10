-- One transaction for recorded-item bounds, CC curves and CC lanes, followed
-- by editor UI.
local M = {}
local here = assert(debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])'))
local bounds = dofile(here .. 'midi_item_bounds.lua')
local optimizer = dofile(here .. 'cc_optimizer.lua')
local cc_lanes = dofile(here .. 'midi_cc_lanes.lua')

function M.run(api, root, batch, options, services)
    local opt = options or {}
    local edges, curves, lanes = bounds, optimizer, cc_lanes
    if services then edges, curves, lanes = services.bounds, services.optimizer, services.lanes end
    local project = batch.project
    assert(api.EnumProjects(-1, '') == project, 'Recording project is no longer active.')
    assert(api.GetPlayStateEx(project) == 0, 'Transport must be stopped.')
    if #batch.items == 0 then return end
    local plan = edges.plan(api, project, batch.items, 'both', { lead_in = false })
    local result = { aligned = 0, optimized = 0, lanes = 0, report = edges.summary(plan) }
    -- Lanes come from each track's template item. If finding them fails, only
    -- the lanes are left out; a failed write rolls back the whole step.
    local lane_plan
    if lanes and opt.lanes ~= false then
        local ok, value = pcall(lanes.plan, api, project, batch.items, { exclude = batch.items })
        if ok then lane_plan = value
        else result.report = result.report .. '\nCC lanes not set: ' .. tostring(value) end
    end
    local originals, snapshotted = {}, {}
    local function snapshot(item)
        if snapshotted[item] then return end
        snapshotted[item] = true
        local ok, chunk = api.GetItemStateChunk(item, '', false)
        assert(ok, 'Cannot snapshot recorded item; nothing changed.')
        originals[#originals + 1] = { item = item, chunk = chunk }
    end
    for _, item in ipairs(plan.eligible) do snapshot(item) end
    if lane_plan then for _, change in ipairs(lane_plan.changes) do snapshot(change.item) end end
    if #originals > 0 then
        -- Modules keep their verification and refresh balancing; the workflow
        -- owns the encompassing Undo block and full-item rollback.
        local transaction_api = setmetatable({
            Undo_BeginBlock2 = function() end,
            Undo_EndBlock2 = function() end,
        }, { __index = api })
        api.Undo_BeginBlock2(project)
        local ok, err = xpcall(function()
            if #plan.eligible > 0 then result.aligned = edges.apply(transaction_api, project, plan) end
            if opt.optimize_cc ~= false and #plan.eligible > 0 then
                local optimized = curves.run(transaction_api, root, {
                    prompt = false, scope = 'items', items = plan.eligible,
                    ccs = opt.ccs or 'auto', tolerance = opt.tolerance or 4,
                    jitter = opt.jitter ~= false,
                })
                result.optimized = optimized and optimized.changed or 0
            end
            if lane_plan then result.lanes = lanes.apply(transaction_api, lane_plan) end
        end, debug.traceback)
        local restored = true
        if not ok then
            for _, original in ipairs(originals) do
                local success, value = pcall(api.SetItemStateChunk, original.item, original.chunk, false)
                restored = restored and success and value == true
            end
        end
        api.Undo_EndBlock2(project, ok and 'GPhil: Prepare recorded MIDI for editing'
            or 'GPhil: Recorded MIDI preparation failed (restore)', -1)
        api.UpdateArrange()
        if not ok then error(tostring(err) .. (restored and '\nRecorded items restored.'
            or '\nItem restoration failed. Use Undo to restore recorded items.'), 0) end
    end
    if lane_plan then result.report = result.report .. '\n' .. lanes.summary(lane_plan, result.lanes) end
    -- Explicit selection makes the editor action independent of selection left
    -- behind by REAPER's recording/save dialog or a previous editing session.
    api.SelectAllMediaItems(project, false)
    for i, item in ipairs(batch.items) do
        if opt.open_all ~= false or i == 1 then api.SetMediaItemSelected(item, true) end
    end
    api.Main_OnCommandEx(40153, 0, project)
    return result
end
return M
