-- Quantize examples: pairs of "as recorded" and "as finished" MIDI timing,
-- saved as small text files for learning how the user quantizes.
--
-- Layout under the examples folder:
--   projects/<project id>/project.txt          latest project name and path
--   projects/<project id>/raw/<stamp>_<take>.txt   a take right after recording
--   projects/<project id>/final/<take>.txt     the same music once finished
-- The project id is stored in the project itself (project ExtState), so it
-- survives renaming and the first save. Raw and final files are matched later
-- by track and time, so splitting or gluing items does not lose a pair.
local M = {}
local here = assert(debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])'))
local quantize = dofile(here .. 'smart_quantize_reaper.lua')
M.section = 'GPhil_QuantizeExamples'
M.default_folder = '/Volumes/DEV/gphil-quantize-examples'
M.version = 1

function M.folder(api)
    local custom = api.GetExtState(M.section, 'folder')
    return custom ~= '' and custom or M.default_folder
end

local function plain(value) return (tostring(value or ''):gsub('[\r\n\t]', ' ')) end
local function bare(guid) return (guid:gsub('[{}]', '')) end

function M.project_id(api, project)
    local _, id = api.GetProjExtState(project, M.section, 'id')
    if not id or id == '' then
        id = bare(api.genGuid(''))
        api.SetProjExtState(project, M.section, 'id', id)
    end
    return id
end

local function project_path(api, project)
    for i = 0, 1000 do
        local p, path = api.EnumProjects(i, '')
        if not p then break end
        if p == project then return path or '' end
    end
    return ''
end

local function write_file(path, text)
    local part = path .. '.part'
    local file = assert(io.open(part, 'w'), 'Cannot write ' .. part)
    file:write(text); file:close()
    os.remove(path)
    assert(os.rename(part, path), 'Cannot finish writing ' .. path)
end

local function read_file(path)
    local file = io.open(path, 'r')
    if not file then return nil end
    local text = file:read('a'); file:close()
    return text
end

local function project_dir(api, project)
    local dir = M.folder(api) .. '/projects/' .. M.project_id(api, project)
    for _, sub in ipairs({ '/raw', '/final' }) do
        api.RecursiveCreateDirectory(dir .. sub, 0)
    end
    local path = project_path(api, project)
    write_file(dir .. '/project.txt', 'name=' .. plain(path:match('([^/\\]+)$') or 'unsaved project')
        .. '\npath=' .. plain(path) .. '\n')
    return dir
end

function M.take_guid(api, take)
    local _, guid = api.GetSetMediaItemTakeInfo_String(take, 'GUID', '', false)
    return bare(guid)
end

-- The notes of a take as text lines, in project QN and seconds.
local function note_lines(api, take)
    local lines = {}
    local _, count = api.MIDI_CountEvts(take)
    for i = 0, count - 1 do
        local ok, _, muted, startppq, endppq, chan, pitch, vel = api.MIDI_GetNote(take, i)
        if ok then
            lines[#lines + 1] = string.format('note %.9f %.9f %.9f %.9f %d %d %d %d',
                api.MIDI_GetProjQNFromPPQPos(take, startppq), api.MIDI_GetProjQNFromPPQPos(take, endppq),
                api.MIDI_GetProjTimeFromPPQPos(take, startppq), api.MIDI_GetProjTimeFromPPQPos(take, endppq),
                pitch, chan, vel, muted and 1 or 0)
        end
    end
    return lines
end

-- Full file text for one take. `fields` are extra key=value header lines.
local function describe(api, project, item, take, notes, fields)
    local track = api.GetMediaItemTrack(item)
    local _, track_name = api.GetTrackName(track)
    local start = api.GetMediaItemInfo_Value(item, 'D_POSITION')
    local finish = start + api.GetMediaItemInfo_Value(item, 'D_LENGTH')
    local start_qn, end_qn = api.TimeMap2_timeToQN(project, start), api.TimeMap2_timeToQN(project, finish)
    local lines = { 'gphil-quantize-example ' .. M.version }
    for _, field in ipairs(fields) do lines[#lines + 1] = field[1] .. '=' .. plain(field[2]) end
    lines[#lines + 1] = 'track=' .. bare(api.GetTrackGUID(track))
    lines[#lines + 1] = 'track_name=' .. plain(track_name)
    lines[#lines + 1] = 'take=' .. M.take_guid(api, take)
    lines[#lines + 1] = string.format('item %.9f %.9f %.9f %.9f', start_qn, end_qn, start, finish)
    lines[#lines + 1] = 'saved=' .. os.date('!%Y-%m-%dT%H:%M:%SZ')
    local first, last = start_qn, end_qn
    for _, line in ipairs(notes) do
        local qn, stop = line:match('^note (%S+) (%S+)')
        first, last = math.min(first, tonumber(qn)), math.max(last, tonumber(stop))
    end
    for _, bar in ipairs(quantize.bars_between(api, project, first - 1, last + 1)) do
        lines[#lines + 1] = string.format('bar %.9f %.9f', bar.start, bar.length)
    end
    for _, line in ipairs(notes) do lines[#lines + 1] = line end
    return table.concat(lines, '\n') .. '\n'
end

-- Save a take exactly as recorded. `overdub` marks new notes merged into an
-- existing take (its older notes may already be quantized).
function M.save_raw(api, project, item, take, overdub)
    local dir = project_dir(api, project)
    local notes = note_lines(api, take)
    local stamp = os.date('%Y%m%d-%H%M%S')
    local base = dir .. '/raw/' .. stamp .. '_' .. M.take_guid(api, take)
    local path, n = base .. '.txt', 1
    while read_file(path) do n = n + 1; path = base .. '-' .. n .. '.txt' end
    write_file(path, describe(api, project, item, take, notes,
        { { 'kind', 'raw' }, { 'source', overdub and 'overdub' or 'new' } }))
    return path, notes
end

-- Save the finished version of a take. `label` is 'confirmed' (the user said
-- it is done) or 'saved' (captured when the project was saved). A 'saved'
-- capture never replaces a 'confirmed' one with the same notes.
function M.save_final(api, project, item, take, label)
    local dir = project_dir(api, project)
    local path = dir .. '/final/' .. M.take_guid(api, take) .. '.txt'
    local notes = note_lines(api, take)
    local old = read_file(path)
    if old then
        local old_notes = {}
        for line in old:gmatch('note [^\n]+') do old_notes[#old_notes + 1] = line end
        local same = table.concat(old_notes, '\n') == table.concat(notes, '\n')
        if same and (label == 'saved' or old:match('\nlabel=confirmed\n')) then return nil end
    end
    write_file(path, describe(api, project, item, take, notes, { { 'kind', 'final' }, { 'label', label } }))
    return path
end

-- Parse a saved file into { fields = {...}, item = {...}, bars = {...}, notes = {...} }.
function M.parse(text)
    local result = { fields = {}, bars = {}, notes = {} }
    local version = text:match('^gphil%-quantize%-example (%d+)')
    assert(version, 'Not a quantize example file.')
    result.version = tonumber(version)
    for line in text:gmatch('[^\n]+') do
        local key, value = line:match('^([%w_]+)=(.*)$')
        if key then
            result.fields[key] = value
        elseif line:match('^bar ') then
            local start, length = line:match('^bar (%S+) (%S+)')
            result.bars[#result.bars + 1] = { start = tonumber(start), length = tonumber(length) }
        elseif line:match('^item ') then
            local a, b, c, d = line:match('^item (%S+) (%S+) (%S+) (%S+)')
            result.item = { start_qn = tonumber(a), end_qn = tonumber(b), start = tonumber(c), finish = tonumber(d) }
        elseif line:match('^note ') then
            local v = {}
            for word in line:sub(6):gmatch('%S+') do v[#v + 1] = tonumber(word) end
            result.notes[#result.notes + 1] = { qn = v[1], end_qn = v[2], time = v[3], end_time = v[4],
                pitch = v[5], chan = v[6], vel = v[7], muted = v[8] == 1 }
        end
    end
    return result
end

-- Background helper for the recording toggle: saves every recording as raw,
-- then saves the finished versions whenever the project is saved.
function M.recorder(api)
    local recorder = { spans = {} }

    function recorder.recorded(batch)
        local saved = 0
        for _, item in ipairs(batch.items) do
            local take = api.GetActiveTake(item)
            if take and api.TakeIsMIDI(take) then
                local _, notes = M.save_raw(api, batch.project, item, take, batch.overdub and batch.overdub[item])
                local start = api.GetMediaItemInfo_Value(item, 'D_POSITION')
                recorder.spans[#recorder.spans + 1] = { project = batch.project,
                    track = api.GetMediaItemTrack(item), from = start,
                    to = start + api.GetMediaItemInfo_Value(item, 'D_LENGTH'),
                    take = M.take_guid(api, take), notes = table.concat(notes, '\n') }
                saved = saved + 1
            end
        end
        return saved
    end

    -- Finished versions of this session's recordings. A take that still has
    -- exactly its recorded notes is not finished yet and is left out.
    function recorder.save_finals(project)
        local saved = 0
        for i = 0, api.CountMediaItems(project) - 1 do
            local item = api.GetMediaItem(project, i)
            local take = api.GetActiveTake(item)
            if take and api.TakeIsMIDI(take) then
                local track = api.GetMediaItemTrack(item)
                local start = api.GetMediaItemInfo_Value(item, 'D_POSITION')
                local finish = start + api.GetMediaItemInfo_Value(item, 'D_LENGTH')
                local guid, wanted, untouched = M.take_guid(api, take), false, false
                for _, span in ipairs(recorder.spans) do
                    if span.project == project and span.track == track
                        and start < span.to and finish > span.from then
                        wanted = true
                        if span.take == guid and span.notes == table.concat(note_lines(api, take), '\n') then
                            untouched = true
                        end
                    end
                end
                if wanted and not untouched and M.save_final(api, project, item, take, 'saved') then
                    saved = saved + 1
                end
            end
        end
        return saved
    end

    -- Call from the defer loop. Returns the number of finals saved when the
    -- current project was just saved (it went from changed to unchanged).
    function recorder.poll()
        local project = api.EnumProjects(-1, '')
        local dirty = project and api.IsProjectDirty(project)
        if project ~= recorder.project then
            recorder.project, recorder.dirty = project, dirty
            return 0
        end
        local was = recorder.dirty
        recorder.dirty = dirty
        if was ~= 0 and dirty == 0 and #recorder.spans > 0 then return recorder.save_finals(project) end
        return 0
    end

    return recorder
end

return M
