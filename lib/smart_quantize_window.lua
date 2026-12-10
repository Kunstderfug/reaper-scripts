-- Smart quantize window. Shares the MIDI tools' widgets and window pin.
local M = {}
local here = assert(debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])'))
local quantize = dofile(here .. 'smart_quantize_reaper.lua')
local widgets = dofile(here .. 'cc_widgets.lua')
local pins = dofile(here .. 'cc_pin.lua')
local TITLE = 'Smart quantize'

function M.open(api, g)
    local ui = widgets.new(g)
    local s = { scope = 'auto', settings = quantize.load_settings(api),
        status = 'Select MIDI items, or notes in the MIDI editor.' }
    local function allowed(sub)
        for _, v in ipairs(s.settings.subdivisions) do if v == sub then return true end end
        return false
    end
    local function toggle(sub)
        local list = {}
        for _, v in ipairs(s.settings.subdivisions) do if v ~= sub then list[#list + 1] = v end end
        if not allowed(sub) then list[#list + 1] = sub end
        table.sort(list)
        s.settings.subdivisions = list
    end
    local function refresh()
        s.signature = quantize.signature(api)
        s.project = api.EnumProjects(-1, '')
        local ok, result = xpcall(quantize.plan, debug.traceback, api, s.project, s.scope, s.settings)
        s.plan, s.problem = ok and result or nil, not ok and tostring(result) or nil
    end
    local function changed_settings()
        quantize.save_settings(api, s.settings); refresh()
    end
    local function apply()
        if quantize.signature(api) ~= s.signature then
            refresh(); s.status = 'Selection or MIDI changed. Check the preview and try again.'; return
        end
        local ok, result = xpcall(function()
            local plan = quantize.plan(api, s.project, s.scope, s.settings)
            local count = quantize.apply(api, s.project, plan)
            return { count = count, summary = quantize.summary(plan) }
        end, debug.traceback)
        s.error = not ok
        s.report = ok and result.summary or tostring(result)
        s.status = ok and ('Done - ' .. result.count .. ' notes moved. One Undo step.')
            or 'Stopped. Open Last report for details.'
        refresh()
    end
    refresh()
    local pin = pins.open(api, g, 'GPhil | ' .. TITLE, 660, 530)
    api.atexit(function() g.quit() end)
    local function draw()
        ui.begin()
        ui.text(20, 12, 'GPHIL / MIDI TOOLS', 10, 'accent')
        ui.text(20, 29, TITLE, 26)
        if s.report and ui.button(430, 28, 110, 26, 'Last report') then
            api.ShowMessageBox(s.report, TITLE, 0)
        end
        if ui.button(554, 28, 86, 26, pin.enabled and 'Pinned' or 'Pin', pin.enabled, pin.window ~= nil) then
            pin.set(not pin.enabled)
        end
        ui.text(20, 62, 'Finds the rhythm of each beat. Separately played notes never stack.', 13, 'muted')
        ui.rect(20, 84, 620, 1, 'line')

        ui.text(20, 96, '01  NOTES', 11, 'muted')
        local scopes = { { 'auto', 'Auto' }, { 'notes', 'Selected notes' }, { 'items', 'Selected items' } }
        for i, scope in ipairs(scopes) do
            if ui.button(20 + (i - 1) * 210, 114, 200, 32, scope[2], s.scope == scope[1]) then
                s.scope = scope[1]; refresh()
            end
        end
        local where = s.plan and quantize.describe_scope(s.plan) or ''
        ui.text(20, 157, where .. (s.plan and (' / ' .. s.plan.notes .. ' notes') or ''), 13, 'teal')
        local nearby = s.settings.nearby ~= false
        if ui.button(360, 151, 160, 26, 'Read nearby notes', nearby) then
            s.settings.nearby = not nearby; changed_settings()
        end
        if ui.button(530, 151, 110, 26, 'Refresh') then refresh() end

        ui.text(20, 196, '02  RHYTHMS IT MAY USE', 11, 'muted')
        for i, choice in ipairs(quantize.choices) do
            local sub, label = choice[1], choice[2]
            local x, y = 20 + ((i - 1) % 4) * 157, 214 + ((i - 1) // 4) * 38
            if ui.button(x, y, 149, 30, label, allowed(sub), sub ~= 1) then
                toggle(sub); changed_settings()
            end
        end

        ui.text(20, 300, '03  STRENGTH', 11, 'muted')
        for i, value in ipairs(quantize.strengths) do
            if ui.button(20 + (i - 1) * 76, 318, 70, 30, value .. '%', s.settings.strength == value) then
                s.settings.strength = value; changed_settings()
            end
        end
        ui.text(340, 300, 'NOTE ENDS', 11, 'muted')
        local ends = { { 'keep', 'Keep lengths' }, { 'grid', 'Snap ends' } }
        for i, mode in ipairs(ends) do
            if ui.button(340 + (i - 1) * 152, 318, 146, 30, mode[2], s.settings.ends == mode[1]) then
                s.settings.ends = mode[1]; changed_settings()
            end
        end
        ui.rect(20, 366, 620, 1, 'line')

        local report = s.problem or (s.plan and quantize.summary(s.plan)) or ''
        local line = 0
        for text in report:gmatch('[^\n]+') do
            if line < 3 then
                ui.text(20, 378 + line * 20, text, 13, s.problem and 'error' or line == 0 and 'teal' or 'muted')
            end
            line = line + 1
        end
        ui.text(20, 440, 'Uses the project tempo and time signatures. One Undo step.', 12, 'muted')
        local count = s.plan and s.plan.moved or 0
        if ui.button(440, 460, 200, 34, 'Quantize ' .. count .. ' notes', false, count > 0, true) then
            apply()
        end
        ui.wrap(20, 462, s.status, 405, 12, s.error and 'error' or 'teal', 3)
    end
    local function frame()
        local ok, err = xpcall(function()
            local key = g.getchar()
            if key < 0 or key == 27 then g.quit(); return end
            if api.time_precise() >= (s.next_check or 0) then
                s.next_check = api.time_precise() + .25
                if quantize.signature(api) ~= s.signature then refresh() end
            end
            if key == 13 and s.plan and s.plan.moved > 0 then apply() end
            draw(); g.update(); pin.update(); api.defer(frame)
        end, debug.traceback)
        if not ok then g.quit(); api.ShowMessageBox(tostring(err), TITLE, 0) end
    end
    frame()
end
return M
