-- Give MIDI items the CC lanes of their track's template item.
--
-- A template is a short MIDI item at the very start of the project (shorter
-- than the first bar) whose lanes were set up by hand. Every other MIDI item
-- on that track gets the template's VELLANE lines. A track without a template
-- borrows one from tracks that play the same instrument: the nearest track
-- with an instrument plugin (for example one Vienna Ensemble Pro instance),
-- reached through sends or folder parents.
--
-- Only the VELLANE lines inside MIDI sources change; notes, CCs and all other
-- item settings are copied unchanged.
local M = {}

local function split(chunk)
    local lines = {}
    for line in (chunk .. '\n'):gmatch('([^\n]*)\n') do lines[#lines + 1] = line end
    if lines[#lines] == '' then lines[#lines] = nil end
    return lines
end

local function trim(line) return (line:gsub('^%s+', ''):gsub('%s+$', ''):gsub('%s+', ' ')) end

-- MIDI source blocks: { open = line, close = line, inner = depth inside }.
-- `top` marks sources directly inside the item, in take order.
local function sources(lines)
    local found, depth, open = {}, 0, {}
    for i, line in ipairs(lines) do
        local text = line:match('^%s*(.-)%s*$')
        if text:sub(1, 1) == '<' then
            depth = depth + 1
            if text:match('^<SOURCE%s') then
                open[depth] = { open = i, inner = depth, midi = text:match('^<SOURCE%s+MIDI') ~= nil, top = depth == 2 }
            end
        elseif text == '>' then
            local block = open[depth]
            if block then block.close = i; found[#found + 1] = block; open[depth] = nil end
            depth = depth - 1
        end
    end
    table.sort(found, function(a, b) return a.open < b.open end)
    return found
end

local function lane_lines(lines, block, depth_of)
    local out = {}
    for i = block.open + 1, block.close - 1 do
        if depth_of[i] == block.inner and lines[i]:match('^%s*VELLANE%s') then out[#out + 1] = trim(lines[i]) end
    end
    return out
end

local function depths(lines)
    local depth_of, depth = {}, 0
    for i, line in ipairs(lines) do
        local text = line:match('^%s*(.-)%s*$')
        if text == '>' then depth_of[i] = depth; depth = depth - 1
        else
            depth_of[i] = depth
            if text:sub(1, 1) == '<' then depth = depth + 1 end
        end
    end
    return depth_of
end

-- Lanes of one take (1-based take number), or of the first MIDI source.
function M.read(chunk, take_number)
    local lines = split(chunk)
    local depth_of, blocks = depths(lines), sources(lines)
    local top = {}
    for _, block in ipairs(blocks) do if block.top then top[#top + 1] = block end end
    local outer = top[take_number or 1]
    local chosen = outer
    if outer and not outer.midi then
        chosen = nil
        for _, block in ipairs(blocks) do
            if block.midi and block.open > outer.open and block.close < outer.close then chosen = block; break end
        end
    end
    if not chosen then
        for _, block in ipairs(blocks) do if block.midi then chosen = block; break end end
    end
    if not chosen then return nil end
    return lane_lines(lines, chosen, depth_of)
end

local anchors = { CFGEDITVIEW = true, KEYSNAP = true, TRACKSEL = true, CFGEDIT = true }

-- Returns the new chunk and whether anything changed. Every MIDI source in the
-- item gets `lanes`.
function M.replace(chunk, lanes)
    local lines = split(chunk)
    local depth_of, blocks = depths(lines), sources(lines)
    local insert_at, remove, changed = {}, {}, false
    for _, block in ipairs(blocks) do
        if block.midi then
            local current, first, anchor, indent = {}, nil, nil, nil
            for i = block.open + 1, block.close - 1 do
                if depth_of[i] == block.inner then
                    local text = lines[i]
                    indent = indent or text:match('^(%s*)')
                    if text:match('^%s*VELLANE%s') then
                        current[#current + 1] = trim(text); remove[i] = true
                        first = first or i
                    elseif not anchor and anchors[text:match('^%s*(%S+)') or ''] then
                        anchor = i
                    end
                end
            end
            local same = #current == #lanes
            for k = 1, #lanes do same = same and current[k] == trim(lanes[k]) end
            if not same then changed = true end
            local at = first or anchor or block.close
            indent = indent or ((lines[block.open]:match('^(%s*)') or '') .. '  ')
            insert_at[at] = { lanes = lanes, indent = indent }
        end
    end
    if not changed then return chunk, false end
    local out = {}
    for i, line in ipairs(lines) do
        local add = insert_at[i]
        if add then for _, lane in ipairs(add.lanes) do out[#out + 1] = add.indent .. trim(lane) end end
        if not remove[i] then out[#out + 1] = line end
    end
    return table.concat(out, '\n') .. '\n', true
end

local function is_midi_item(api, item)
    local take = api.GetActiveTake(item)
    return take and api.TakeIsMIDI(take)
end

local function template_of(api, project, track, bar_end, exclude)
    local item = api.GetTrackMediaItem(track, 0)
    if not item or exclude[item] or not is_midi_item(api, item) then return nil end
    local position = api.GetMediaItemInfo_Value(item, 'D_POSITION')
    local length = api.GetMediaItemInfo_Value(item, 'D_LENGTH')
    if position > 0.05 or position + length > bar_end + 1e-6 then return nil end
    local ok, chunk = api.GetItemStateChunk(item, '', false)
    if not ok then return nil end
    local lanes = M.read(chunk, math.floor(api.GetMediaItemInfo_Value(item, 'I_CURTAKE')) + 1)
    if not lanes or #lanes == 0 then return nil end
    return { item = item, lanes = lanes }
end

-- The nearest track with an instrument plugin that this track's MIDI reaches.
-- Nil when there is none, or when two are equally near.
function M.instrument_track(api, track)
    local level, seen = { track }, { [track] = true }
    for _ = 1, 16 do
        local hits, next_level = {}, {}
        for _, node in ipairs(level) do
            if api.TrackFX_GetInstrument(node) >= 0 then hits[#hits + 1] = node end
        end
        if #hits == 1 then return hits[1] end
        if #hits > 1 then return nil end
        for _, node in ipairs(level) do
            for i = 0, api.GetTrackNumSends(node, 0) - 1 do
                local dest = api.GetTrackSendInfo_Value(node, 0, i, 'P_DESTTRACK')
                local midi_off = math.floor(api.GetTrackSendInfo_Value(node, 0, i, 'I_MIDIFLAGS')) & 31 == 31
                local muted = api.GetTrackSendInfo_Value(node, 0, i, 'B_MUTE') ~= 0
                if dest and not seen[dest] and not midi_off and not muted then
                    seen[dest] = true; next_level[#next_level + 1] = dest
                end
            end
            local parent = api.GetParentTrack(node)
            if parent and not seen[parent] and api.GetMediaTrackInfo_Value(node, 'B_MAINSEND') ~= 0 then
                seen[parent] = true; next_level[#next_level + 1] = parent
            end
        end
        if #next_level == 0 then return nil end
        level = next_level
    end
    return nil
end

local function key(lanes) return table.concat(lanes, '|') end

-- Returns a resolver: resolve(track) -> lanes, 'template' | 'shared', template
-- item; or nil and the reason. Items in `exclude` (for example a recording
-- that was just made) never count as templates.
function M.templates(api, project, exclude_items)
    local _, _, bar_qn_end = api.TimeMap_QNToMeasures(project, 0)
    local bar_end = api.TimeMap2_QNToTime(project, bar_qn_end)
    local exclude = {}
    for _, item in ipairs(exclude_items or {}) do exclude[item] = true end
    local own, groups, scanned = {}, nil, {}
    local function own_template(track)
        if scanned[track] == nil then scanned[track] = template_of(api, project, track, bar_end, exclude) or false end
        return scanned[track] or nil
    end
    local function shared(instrument)
        if not groups then
            groups = {}
            for i = 0, api.CountTracks(project) - 1 do
                local track = api.GetTrack(project, i)
                local template = own_template(track)
                if template then
                    local target = M.instrument_track(api, track)
                    if target then
                        local group = groups[target] or { counts = {}, lanes = {} }
                        groups[target] = group
                        local k = key(template.lanes)
                        group.counts[k] = (group.counts[k] or 0) + 1
                        group.lanes[k] = template.lanes
                    end
                end
            end
        end
        local group = groups[instrument]
        if not group then return nil end
        local best, best_count, tie = nil, 0, false
        for k, count in pairs(group.counts) do
            if count > best_count then best, best_count, tie = k, count, false
            elseif count == best_count then tie = true end
        end
        if tie then return nil end
        return group.lanes[best]
    end
    return function(track)
        if own[track] ~= nil then return table.unpack(own[track], 1, 3) end
        local result
        local template = own_template(track)
        if template then result = { template.lanes, 'template', template.item }
        else
            local instrument = M.instrument_track(api, track)
            local lanes = instrument and shared(instrument)
            if lanes then result = { lanes, 'shared' }
            elseif instrument then result = { nil, 'no template on tracks that play the same instrument' }
            else result = { nil, 'no template, and no instrument found through its routing' } end
        end
        own[track] = result
        return table.unpack(result, 1, 3)
    end
end

local function track_name(api, track)
    local _, name = api.GetTrackName(track)
    return name ~= '' and name or ('Track ' .. math.floor(api.GetMediaTrackInfo_Value(track, 'IP_TRACKNUMBER')))
end

-- Works out which items need new lanes. Template items are left alone.
-- options.exclude: items that must not count as templates.
-- options.open_takes: items open in the MIDI editor, which are skipped.
function M.plan(api, project, items, options)
    local opt = options or {}
    local resolve = M.templates(api, project, opt.exclude)
    local plan = { changes = {}, matching = 0, skipped = {}, considered = 0 }
    local open = opt.open_takes or {}
    for _, item in ipairs(items) do
        local take = api.GetActiveTake(item)
        if take and api.TakeIsMIDI(take) then
            local track = api.GetMediaItemTrack(item)
            local lanes, source, template_item = resolve(track)
            if template_item ~= item then
                plan.considered = plan.considered + 1
                if not lanes then
                    local reason = track_name(api, track) .. ': ' .. source
                    plan.skipped[reason] = (plan.skipped[reason] or 0) + 1
                elseif open[item] then
                    local reason = 'open in the MIDI editor (close it and run again)'
                    plan.skipped[reason] = (plan.skipped[reason] or 0) + 1
                else
                    local ok, chunk = api.GetItemStateChunk(item, '', false)
                    assert(ok, 'Cannot read a MIDI item; nothing changed.')
                    local _, changed = M.replace(chunk, lanes)
                    if changed then plan.changes[#plan.changes + 1] = { item = item, lanes = lanes, source = source }
                    else plan.matching = plan.matching + 1 end
                end
            end
        end
    end
    return plan
end

-- Applies a plan. Rereads each chunk, so earlier steps (edge alignment, CC
-- optimization) are kept. The caller owns the Undo block.
function M.apply(api, plan)
    local changed = 0
    for _, change in ipairs(plan.changes) do
        local ok, chunk = api.GetItemStateChunk(change.item, '', false)
        assert(ok, 'Cannot read a MIDI item.')
        local new, differs = M.replace(chunk, change.lanes)
        if differs then
            assert(api.SetItemStateChunk(change.item, new, false), 'Cannot write CC lanes to a MIDI item.')
            changed = changed + 1
        end
    end
    return changed
end

function M.summary(plan, changed)
    local text = string.format('CC lanes: %d item%s updated, %d already matched.', changed or #plan.changes,
        (changed or #plan.changes) == 1 and '' or 's', plan.matching)
    local reasons = {}
    for reason, count in pairs(plan.skipped) do reasons[#reasons + 1] = string.format('  %d skipped, %s', count, reason) end
    table.sort(reasons)
    if #reasons > 0 then text = text .. '\n' .. table.concat(reasons, '\n') end
    return text
end

return M
