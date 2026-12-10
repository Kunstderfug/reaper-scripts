-- Context-aware note quantization. Pure Lua: no REAPER calls.
--
-- Instead of snapping every note to one fixed grid, each quarter-note cell
-- (anchored on barlines) gets its own subdivision: straight, triplet, 16th,
-- sextuplet, 32nd and so on. A dynamic-programming search over the whole
-- note sequence picks the cell subdivisions and grid positions that best
-- explain the performance:
--
--   * a note may sit away from its grid point, but neighbouring notes should
--     share a similar offset (a rushed run drifts together; it does not jump),
--   * notes keep their played order, and two separately played notes share
--     one grid position only when they sound together like a chord,
--   * simpler positions and an unchanged subdivision are preferred unless
--     the timing clearly says otherwise.
--
-- Times are in quarter notes (QN). Each note also carries `spq`, the local
-- seconds per quarter note, so timing errors are judged in real seconds.
-- A note marked `context = true` is a neighbour outside the selection: it
-- takes part in the search (its offset and rhythm inform the notes next to
-- it) but callers do not move it, and its beats are left out of the counts.
local M = {}

M.defaults = {
    subdivisions = { 1, 2, 3, 4, 6, 8 },
    strength = 1,           -- 0..1, how far notes move toward the result
    ends = 'keep',          -- 'keep' note lengths, or snap ends to the 'grid'
    window_qn = 0.5,        -- search this far either side of each note
    dev_sigma = 0.1,        -- seconds: typical distance from the click
    drift_sigma = 0.025,    -- seconds: typical offset change between notes
    drift_growth = 0.004,   -- extra offset variance (s^2) per second of gap
    chord_spread = 0.012,   -- seconds: notes this close are one attack
    chord_sigma = 0.018,    -- seconds: spread tolerated for a shared position
    chord_cost = 1.0,       -- base cost of two attacks sharing a position
    position_weight = 0.6,  -- preference for simple positions
    change_cost = 0.5,      -- switching between unrelated subdivisions (3 vs 4)
    related_change_cost = 0.2, -- switching between related ones (2 vs 4)
    spacing_cost = 0.8,     -- cost per doubling/halving of the written spacing
    even_cost = 5.0,        -- extra spacing cost where the playing itself is even
    even_tolerance = 0.35,  -- played spacing ratio (log2) still counted as even
    resync_cost = 2.0,      -- player drops the drift and lands back on the click
    resync_beat_cost = 0.5, -- the same after rushing, landing on a beat
    resync_sigma = 0.04,    -- seconds: how close to the click a re-sync lands
    start_sigma = 0.05,     -- seconds: the first note is expected near the click
}

-- Cost of a position by the denominator of its offset within the cell.
local denominator_cost = {
    [1] = 0, [2] = 1, [4] = 2, [8] = 3, [16] = 4, [32] = 5,
    [3] = 2, [6] = 3, [12] = 4, [24] = 5,
    [5] = 3.5, [10] = 4.5, [20] = 5.5, [7] = 4, [14] = 5, [28] = 6,
}
-- Cost of choosing a subdivision for a cell. Overrides may replace single
-- entries, e.g. { subdivision_cost = { [3] = 0.4 } } makes triplets cheaper.
local subdivision_cost = {
    [1] = 0, [2] = 0, [4] = 0.2, [3] = 0.5, [8] = 0.8, [6] = 0.8,
    [16] = 1.6, [12] = 1.6, [5] = 2.0, [7] = 2.2,
}

M.names = {
    [1] = 'quarters', [2] = '8ths', [3] = '8th triplets', [4] = '16ths',
    [5] = 'quintuplets', [6] = '16th sextuplets', [7] = 'septuplets',
    [8] = '32nds', [12] = '32nd triplets', [16] = '64ths',
}

local EPS = 1e-9

local function gcd(a, b)
    while b ~= 0 do a, b = b, a % b end
    return a
end

local function settings_with(overrides)
    local s = {}
    for k, v in pairs(M.defaults) do s[k] = v end
    for k, v in pairs(overrides or {}) do s[k] = v end
    local subs, seen = {}, {}
    for _, v in ipairs(s.subdivisions) do
        v = math.floor(v)
        if v >= 1 and not seen[v] then seen[v] = true; subs[#subs + 1] = v end
    end
    if not seen[1] then subs[#subs + 1] = 1 end
    table.sort(subs)
    s.subdivisions = subs
    local costs = {}
    for k, v in pairs(subdivision_cost) do costs[k] = v end
    for k, v in pairs(overrides and overrides.subdivision_cost or {}) do costs[k] = v end
    s.subdivision_cost = costs
    s.strength = math.max(0, math.min(1, s.strength))
    return s
end

-- Grid cells: quarter-note spans anchored on each barline. A bar whose length
-- is not a whole number of quarters (7/8) ends with a shorter cell.
-- `bars` is a sorted list of { start = qn, length = qn }.
function M.grid_from_bars(bars)
    local starts, lengths = {}, {}
    for _, bar in ipairs(bars) do
        local offset = 0
        while offset < bar.length - EPS do
            starts[#starts + 1] = bar.start + offset
            lengths[#lengths + 1] = math.min(1, bar.length - offset)
            offset = offset + 1
        end
    end
    return { starts = starts, lengths = lengths }
end

-- Convenience grid of whole-quarter cells covering [from, to).
function M.uniform_grid(from, to)
    local starts, lengths = {}, {}
    for q = math.floor(from), math.ceil(to) do
        starts[#starts + 1] = q; lengths[#lengths + 1] = 1
    end
    return { starts = starts, lengths = lengths }
end

local function cell_index(grid, qn)
    local starts = grid.starts
    local lo, hi = 1, #starts
    if hi == 0 or qn < starts[1] then return nil end
    while lo < hi do
        local mid = (lo + hi + 1) // 2
        if starts[mid] <= qn + EPS then lo = mid else hi = mid - 1 end
    end
    return lo
end

-- Group attacks that start (almost) together.
local function attacks(notes, settings)
    local order = {}
    for i = 1, #notes do order[i] = i end
    table.sort(order, function(a, b)
        if notes[a].qn ~= notes[b].qn then return notes[a].qn < notes[b].qn end
        return a < b
    end)
    local events = {}
    for _, index in ipairs(order) do
        local note = notes[index]
        local last = events[#events]
        if last and (note.qn - last.first) * note.spq <= settings.chord_spread then
            last.members[#last.members + 1] = index
            last.sum = last.sum + note.qn
            last.spq_sum = last.spq_sum + note.spq
            if not note.context then last.context = false end
        else
            events[#events + 1] = { first = note.qn, members = { index },
                sum = note.qn, spq_sum = note.spq, context = note.context == true }
        end
    end
    for _, event in ipairs(events) do
        event.qn = event.sum / #event.members
        event.spq = event.spq_sum / #event.members
    end
    return events
end

local function candidates(event, grid, settings)
    local list = {}
    local window = settings.window_qn
    local sigma = settings.dev_sigma
    while #list == 0 do
        local first = cell_index(grid, event.qn - window) or 1
        local last = cell_index(grid, event.qn + window) or 0
        for c = first, last do
            local start, length = grid.starts[c], grid.lengths[c]
            for _, s in ipairs(settings.subdivisions) do
                local k_end = math.ceil(length * s - EPS) - 1
                for k = 0, k_end do
                    local p = start + k / s
                    local forced = settings.debug_targets and settings.debug_targets[event.index]
                    if math.abs(p - event.qn) <= window + EPS
                        and (not forced or math.abs(forced - p) < 1e-6) then
                        local d = (event.qn - p) * event.spq
                        local den = s // gcd(k, s)
                        local emit = d * d / (2 * sigma * sigma)
                            + settings.position_weight * (denominator_cost[den] or 6)
                        list[#list + 1] = { cell = c, s = s, k = k, p = p, d = d, emit = emit }
                    end
                end
            end
        end
        window = window * 2
        if window > 64 then break end
    end
    return list
end

local function change_cost(a, b, settings)
    if a == b then return 0 end
    if a % b == 0 or b % a == 0 then return settings.related_change_cost end
    return settings.change_cost
end

-- Returns { events = {...}, cells = { [cell] = s }, notes = { [i] = {...} } }.
-- `notes` items need `qn` (onset) and `spq`; optional `end_qn`, `key`.
function M.analyze(notes, grid, overrides)
    local settings = settings_with(overrides)
    local events = attacks(notes, settings)
    if #events == 0 then return { events = {}, cells = {}, notes = {}, settings = settings } end
    if #grid.starts == 0 then error('Smart quantize needs a bar grid covering the notes.') end
    -- How much the played spacing changes at each attack: the larger of the
    -- change into it and the change just after it, so a passage only counts
    -- as evenly played when the evenness carries on past this note.
    local gaps = {}
    for i = 2, #events do
        gaps[i] = math.max((events[i].qn - events[i - 1].qn) * events[i].spq, 1e-3)
    end
    for i, event in ipairs(events) do
        local change = math.huge
        if gaps[i] and gaps[i - 1] then
            change = math.abs(math.log(gaps[i] / gaps[i - 1], 2))
            if gaps[i + 1] then change = math.max(change, math.abs(math.log(gaps[i + 1] / gaps[i], 2))) end
        end
        event.played_change = change
    end
    local layers, previous = {}, nil
    for i, event in ipairs(events) do
        event.index = i
        local states = candidates(event, grid, settings)
        if #states == 0 then error('No grid positions near note ' .. i .. '.') end
        for _, b in ipairs(states) do
            if not previous then
                b.cost = b.emit + (settings.subdivision_cost[b.s] or 2.5)
                    + b.d * b.d / (2 * settings.start_sigma ^ 2)
            else
                local prev_event = events[i - 1]
                local gap = math.max(0, (event.qn - prev_event.qn) * event.spq)
                local drift_var = 2 * (settings.drift_sigma ^ 2 + settings.drift_growth * gap)
                local chord = settings.chord_cost + gap * gap / (2 * settings.chord_sigma ^ 2)
                local entering = settings.subdivision_cost[b.s] or 2.5
                local resync = settings.resync_cost + b.d * b.d / (2 * settings.resync_sigma ^ 2)
                -- A player who rushed most often waits and falls back in on a beat.
                local resync_beat = b.k == 0
                    and settings.resync_beat_cost + b.d * b.d / (2 * settings.resync_sigma ^ 2)
                local best, from, best_written = math.huge, nil, nil
                for _, a in ipairs(previous) do
                    if a.cost < best then
                        local step, written_used
                        if b.p < a.p - EPS then
                            step = nil
                        elseif b.p <= a.p + EPS then
                            -- Same position: only as one chord, same cell meaning.
                            if a.s == b.s then step, written_used = chord, a.written end
                        elseif a.cell == b.cell and a.s ~= b.s then
                            step = nil
                        else
                            local dd = b.d - a.d
                            step = math.min(dd * dd / drift_var,
                                (resync_beat and a.d < b.d) and resync_beat or resync)
                            if a.cell ~= b.cell then
                                step = step + entering + change_cost(a.s, b.s, settings)
                            end
                            local written = (b.p - a.p) * event.spq
                            written_used = written
                            -- Written rhythm tends to keep its note values, and an evenly
                            -- played passage (a run, even a rushed one) almost always does.
                            if a.written then
                                local change = math.abs(math.log(written / a.written, 2))
                                local even = math.max(0, 1 - event.played_change / settings.even_tolerance)
                                step = step + (settings.spacing_cost + settings.even_cost * even) * change
                            end
                        end
                        if step and a.cost + step < best then
                            best, from, best_written = a.cost + step, a, written_used
                        end
                    end
                end
                b.written = best_written
                b.cost = best + b.emit
                b.from = from
            end
        end
        layers[i] = states
        previous = states
    end
    local best
    for _, state in ipairs(previous) do
        if state.cost < math.huge and (not best or state.cost < best.cost) then best = state end
    end
    if not best then error('Smart quantize could not keep the played note order.') end
    local total_cost = best.cost
    local chosen = {}
    for i = #events, 1, -1 do chosen[i] = best; best = best.from end
    local cells = {}
    for i, event in ipairs(events) do
        local state = chosen[i]
        event.target, event.s, event.cell, event.k = state.p, state.s, state.cell, state.k
        event.cost, event.d = state.cost, state.d
        local cell = cells[state.cell] or { s = state.s, count = 0, inner = 0, own_inner = 0 }
        cells[state.cell] = cell
        cell.count = cell.count + 1
        if not event.context then cell.own = true end
        if state.k ~= 0 then
            cell.s = state.s; cell.inner = cell.inner + 1
            if not event.context then cell.own_inner = cell.own_inner + 1 end
        end
    end
    -- A cell holding only its downbeat says nothing about subdivision.
    for _, cell in pairs(cells) do cell.downbeat_only = cell.inner == 0 end
    local results = {}
    for _, event in ipairs(events) do
        for _, index in ipairs(event.members) do
            results[index] = { event = event, target = event.target, s = event.s, cell = event.cell }
        end
    end
    return { events = events, cells = cells, notes = results, settings = settings, grid = grid,
        cost = total_cost }
end

-- Snap a note end to the subdivision used where it lands. Where that beat
-- says nothing about subdivision, use the finest allowed of 16ths/8ths/quarters.
local function snap_end(analysis, start_qn, end_qn, own_s)
    local grid = analysis.grid
    local c = cell_index(grid, end_qn)
    local s = 1
    for _, v in ipairs(analysis.settings.subdivisions) do
        if v == 2 or v == 4 then s = v end
    end
    if c then
        local cell = analysis.cells[c]
        if cell and not cell.downbeat_only then s = cell.s end
        local start, length = grid.starts[c], grid.lengths[c]
        local k = math.floor((end_qn - start) * s + 0.5)
        local snapped = start + math.min(k, math.ceil(length * s - EPS)) / s
        if snapped > start_qn + EPS then return snapped end
    end
    return start_qn + 1 / own_s
end

-- Final note positions. Returns a list parallel to `notes` with
-- { qn = new onset, end_qn = new end (or nil), s = subdivision }.
function M.plan(notes, grid, overrides)
    local analysis = M.analyze(notes, grid, overrides)
    local settings = analysis.settings
    local out = {}
    for i, note in ipairs(notes) do
        local r = analysis.notes[i]
        local qn = note.qn + settings.strength * (r.target - note.qn)
        local new_end
        if note.end_qn then
            if settings.ends == 'grid' then
                local snapped = snap_end(analysis, r.target, note.end_qn, r.s)
                local shifted = note.end_qn + (qn - note.qn)
                new_end = shifted + settings.strength * (snapped - shifted)
            else
                new_end = note.end_qn + (qn - note.qn)
            end
        end
        out[i] = { qn = qn, end_qn = new_end, s = r.s, target = r.target }
    end
    -- Never let a note run into the next attack of the same key.
    local by_key = {}
    for i, note in ipairs(notes) do
        if note.key and out[i].end_qn then
            by_key[note.key] = by_key[note.key] or {}
            local list = by_key[note.key]; list[#list + 1] = i
        end
    end
    for _, list in pairs(by_key) do
        table.sort(list, function(a, b)
            if out[a].qn ~= out[b].qn then return out[a].qn < out[b].qn end
            return a < b
        end)
        for j = 1, #list - 1 do
            local cur, nxt = out[list[j]], out[list[j + 1]]
            if cur.end_qn > nxt.qn + EPS and nxt.qn > cur.qn + EPS then cur.end_qn = nxt.qn end
        end
    end
    return out, analysis
end

-- Beats per subdivision name, e.g. { ['16ths'] = 4, ['8th triplets'] = 2 }.
-- Beats holding only their downbeat are left out: they show no subdivision.
-- So are beats whose subdivided notes are all context notes.
-- Adds into `into` when given, so several takes can share one count.
function M.counts(analysis, into)
    local counts = into or {}
    for _, cell in pairs(analysis.cells) do
        if cell.own_inner > 0 then
            local name = M.names[cell.s] or (cell.s .. '-tuplets')
            counts[name] = (counts[name] or 0) + 1
        end
    end
    return counts
end

-- Human-readable counts, e.g. "16ths 4, 8th triplets 2". Accepts an analysis
-- or a counts table from M.counts.
function M.summary(source)
    local counts = source.cells and M.counts(source) or source
    local lines = {}
    for name, count in pairs(counts) do lines[#lines + 1] = name .. ' ' .. count end
    table.sort(lines)
    return table.concat(lines, ', ')
end

return M
