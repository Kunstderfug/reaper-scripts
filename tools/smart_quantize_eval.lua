-- Score smart quantize against the user's own quantizing.
--
-- For every before/after pair the backup extractor saved
-- (<examples>/<project>/raw/<take>.txt and final/<take>.txt), run smart
-- quantize on the raw take and compare each note with where the user put it
-- in the final project. Fixed grids (8ths, 16ths, and the single best grid for
-- each take) are scored the same way for comparison. Nothing is written back.
--
-- Usage: lua tools/smart_quantize_eval.lua [examples folder] [report.md | -]
--        [settings overrides as key=value ...]
-- `subN=x` sets the cost of subdivision N (sub3=0.4: triplets cheaper).
-- Environment:
--   SQ_MIN_BEST=0.6  skip takes where no single grid matches the user on at
--                    least this share of notes (likely extraction problems)
--   SQ_ONLY=<file>   score only the projects listed in this file, one per line
--   SQ_JSON=1        print per-project counts as JSON instead of the report
local root = (arg[0]:match('^(.*)/tools/[^/]+$') or '.')
local core = dofile(root .. '/lib/smart_quantize.lua')
local examples = dofile(root .. '/lib/quantize_examples.lua')

local folder = arg[1] or '/Volumes/DEV/gphil-quantize-examples/backups'
local report_path = arg[2] ~= '-' and arg[2] or nil
local overrides = { subdivisions = { 1, 2, 3, 4, 6, 8 }, strength = 1 }
for i = 3, #arg do
    local key, value = arg[i]:match('^([%w_]+)=(.+)$')
    assert(key, 'Settings must look like key=value: ' .. arg[i])
    local sub = key:match('^sub(%d+)$')
    if sub then
        overrides.subdivision_cost = overrides.subdivision_cost or {}
        overrides.subdivision_cost[tonumber(sub)] = tonumber(value)
    elseif key == 'subdivisions' then
        local list = {}
        for v in value:gmatch('%d+') do list[#list + 1] = tonumber(v) end
        overrides[key] = list
    else
        overrides[key] = tonumber(value) or value
    end
end

-- QN: a position this close to a grid point is on it. Quantizing in REAPER
-- lands within half a MIDI tick (1/1920 QN at 960 ticks per quarter); a wider
-- margin catches unquantized notes that sit near a fine grid point by chance.
local ON_GRID = 0.0006
local SAME = 0.004        -- QN: two positions this close are the same
local MIN_MATCHED = 0.5   -- takes with fewer matched notes were re-played, skip
-- Finer grids (32nd triplets, 64ths) are left out: by chance alone too many
-- untouched notes sit on them.
local DENOMS = { 1, 2, 3, 4, 6, 8 }
local FIXED = { 1, 2, 3, 4, 6, 8 }

local function read(path)
    local file = io.open(path, 'r')
    if not file then return nil end
    local text = file:read('a'); file:close()
    return text
end

local function cell_at(grid, qn)
    local starts = grid.starts
    if #starts == 0 or qn < starts[1] - 1e-9 then return nil end
    local lo, hi = 1, #starts
    while lo < hi do
        local mid = (lo + hi + 1) // 2
        if starts[mid] <= qn + 1e-9 then lo = mid else hi = mid - 1 end
    end
    return lo
end

-- Smallest subdivision of its beat that `qn` sits on, or nil.
local function grid_of(grid, qn)
    local c = cell_at(grid, qn)
    if not c then return nil end
    local offset = qn - grid.starts[c]
    if offset > grid.lengths[c] - ON_GRID then return 1 end -- next beat
    for _, d in ipairs(DENOMS) do
        if math.abs(offset * d - math.floor(offset * d + 0.5)) / d <= ON_GRID then return d end
    end
    return nil
end

local function snap(grid, qn, d)
    local c = cell_at(grid, qn)
    if not c then return qn end
    local start, length = grid.starts[c], grid.lengths[c]
    local k = math.floor((qn - start) * d + 0.5)
    return math.min(start + k / d, start + length)
end

-- Pair raw notes with final notes of the same pitch. When a pitch has the
-- same count on both sides and the notes stay close, pair them in order;
-- otherwise take the nearest one-to-one pairs within a quarter beat.
local function match(raw_notes, final_notes, shift)
    local by_pitch = {}
    local function bucket(p)
        by_pitch[p] = by_pitch[p] or { raw = {}, final = {} }
        return by_pitch[p]
    end
    for i, n in ipairs(raw_notes) do local b = bucket(n.pitch); b.raw[#b.raw + 1] = i end
    for _, n in ipairs(final_notes) do local b = bucket(n.pitch); b.final[#b.final + 1] = n.qn - shift end
    local target = {}
    for _, b in pairs(by_pitch) do
        table.sort(b.raw, function(x, y) return raw_notes[x].qn < raw_notes[y].qn end)
        table.sort(b.final)
        local in_order = #b.raw == #b.final
        if in_order then
            for k, i in ipairs(b.raw) do
                if math.abs(raw_notes[i].qn - b.final[k]) > 0.5 then in_order = false; break end
            end
        end
        if in_order then
            for k, i in ipairs(b.raw) do target[i] = b.final[k] end
        else
            local pairs_ = {}
            for _, i in ipairs(b.raw) do
                for k, f in ipairs(b.final) do
                    local d = math.abs(raw_notes[i].qn - f)
                    if d <= 0.25 then pairs_[#pairs_ + 1] = { i = i, k = k, d = d } end
                end
            end
            table.sort(pairs_, function(x, y) return x.d < y.d end)
            local used_raw, used_final = {}, {}
            for _, p in ipairs(pairs_) do
                if not used_raw[p.i] and not used_final[p.k] then
                    used_raw[p.i], used_final[p.k] = true, true
                    target[p.i] = b.final[p.k]
                end
            end
        end
    end
    return target
end

local function family(d)
    if d == 1 then return 'beat' end
    if d % 3 == 0 then return 'triplet' end
    return 'straight'
end

local NAMES = { [1] = 'quarters', [2] = '8ths', [3] = '8th triplets', [4] = '16ths',
    [6] = '16th sextuplets', [8] = '32nds', [12] = '32nd triplets', [16] = '64ths' }

local total = { takes = 0, skipped_takes = 0, raw_notes = 0, matched = 0,
    user_loose = 0, user_partial = 0, scored = 0, already = 0, smart = 0,
    smart_moved_loose = 0, merged = 0, split = 0, gaps = 0,
    fixed = {}, best_take = 0, errors = {}, by_grid = {}, failed = 0 }
for _, d in ipairs(FIXED) do total.fixed[d] = 0 end
local projects, takes = {}, {}
-- Moved notes only: the ones you actually corrected.
local moved_total = { scored = 0, smart = 0, best = 0, fixed = {}, by_grid = {} }
for _, d in ipairs(FIXED) do moved_total.fixed[d] = 0 end
local MIN_BEST = tonumber(os.getenv('SQ_MIN_BEST') or '') or 0
local only
if os.getenv('SQ_ONLY') then
    only = {}
    for line in io.lines(os.getenv('SQ_ONLY')) do
        if line ~= '' then only[line] = true end
    end
end
total.suspect_takes = 0
local dump = os.getenv('SQ_DUMP') and assert(io.open(os.getenv('SQ_DUMP'), 'w'))

local function add(t, key, n) t[key] = (t[key] or 0) + (n or 1) end

local function evaluate(project, guid, raw, final)
    local shift = tonumber(raw.fields.shift_qn) or 0
    local notes = {}
    local item_spq = (raw.item.finish - raw.item.start) / math.max(raw.item.end_qn - raw.item.start_qn, 1e-6)
    for _, n in ipairs(raw.notes) do
        local spq = item_spq
        if n.end_qn - n.qn > 0.01 then spq = (n.end_time - n.time) / (n.end_qn - n.qn) end
        notes[#notes + 1] = { qn = n.qn, end_qn = n.end_qn, pitch = n.pitch,
            key = n.chan * 128 + n.pitch, spq = math.max(spq, 1e-3) }
    end
    if #notes == 0 then return end
    local target = match(notes, final.notes, shift)
    local matched = 0
    for _ in pairs(target) do matched = matched + 1 end
    total.raw_notes = total.raw_notes + #notes
    if matched < MIN_MATCHED * #notes then
        total.skipped_takes = total.skipped_takes + 1
        return
    end
    local grid = core.grid_from_bars(raw.bars)
    if MIN_BEST > 0 then
        local n_scored, hits, best = 0, {}, 0
        for i, n in ipairs(notes) do
            local u = target[i]
            if u and grid_of(grid, u) then
                n_scored = n_scored + 1
                for _, d in ipairs(FIXED) do
                    if math.abs(snap(grid, n.qn, d) - u) <= SAME then
                        hits[d] = (hits[d] or 0) + 1
                        best = math.max(best, hits[d])
                    end
                end
            end
        end
        if n_scored > 0 and best < MIN_BEST * n_scored then
            total.suspect_takes = total.suspect_takes + 1
            return
        end
    end
    local ok, out = pcall(core.plan, notes, grid, overrides)
    if not ok then
        total.failed = total.failed + 1
        io.stderr:write(project .. '/' .. guid .. ': ' .. tostring(out) .. '\n')
        return
    end
    total.takes = total.takes + 1
    total.matched = total.matched + matched
    local p = projects[project] or { takes = 0, scored = 0, smart = 0, best = 0, n16 = 0, moved = 0,
        moved_smart = 0 }
    projects[project] = p
    p.takes = p.takes + 1
    local take = { project = project, guid = guid, track = final.fields.track_name or '',
        time = final.item.start, scored = 0, smart = 0, fixed = {} }
    for _, d in ipairs(FIXED) do take.fixed[d] = 0 end
    local moved_fixed, moved_smart = {}, 0
    for _, d in ipairs(FIXED) do moved_fixed[d] = 0 end
    local scored = {}
    for i, n in ipairs(notes) do
        local u = target[i]
        if u then
            local q = out[i].qn
            local du = grid_of(grid, u)
            local moved = math.abs(u - n.qn) > SAME
            if not du then
                if dump then
                    dump:write(string.format('%s\t%s\t%s\t%.6f\t%.6f\t%.6f\t0\t%d\t%s\t%d\n', project, guid,
                        take.track, n.qn, u, q, moved and 1 or 0, raw.fields.shift_qn or '0', n.pitch))
                end
                if moved then total.user_partial = total.user_partial + 1
                else
                    total.user_loose = total.user_loose + 1
                    if math.abs(q - n.qn) > SAME then total.smart_moved_loose = total.smart_moved_loose + 1 end
                end
            else
                total.scored = total.scored + 1
                take.scored = take.scored + 1
                if not moved then total.already = total.already + 1 end
                local g = total.by_grid[du] or { n = 0, smart = 0, n16 = 0 }
                total.by_grid[du] = g
                g.n = g.n + 1
                local mg = moved_total.by_grid[du] or { n = 0, smart = 0, n16 = 0 }
                if moved then
                    moved_total.by_grid[du] = mg
                    mg.n = mg.n + 1
                    moved_total.scored = moved_total.scored + 1
                    p.moved = p.moved + 1
                    if math.abs(q - u) <= SAME then moved_smart = moved_smart + 1; mg.smart = mg.smart + 1 end
                end
                for _, d in ipairs(FIXED) do
                    if math.abs(snap(grid, n.qn, d) - u) <= SAME then
                        take.fixed[d] = take.fixed[d] + 1
                        total.fixed[d] = total.fixed[d] + 1
                        if d == 4 then g.n16 = g.n16 + 1 end
                        if moved then
                            moved_fixed[d] = moved_fixed[d] + 1
                            if d == 4 then mg.n16 = mg.n16 + 1 end
                        end
                    end
                end
                if dump then
                    dump:write(string.format('%s\t%s\t%s\t%.6f\t%.6f\t%.6f\t%d\t%d\t%s\t%d\n', project, guid,
                        take.track, n.qn, u, q, du, moved and 1 or 0, raw.fields.shift_qn or '0', n.pitch))
                end
                scored[#scored + 1] = { r = n.qn, u = u, q = q }
                if math.abs(q - u) <= SAME then
                    total.smart = total.smart + 1
                    take.smart = take.smart + 1
                    g.smart = g.smart + 1
                else
                    local dq = grid_of(grid, q)
                    local fu, fq = family(du), dq and family(dq) or 'none'
                    local step = 1 / math.max(du, dq or du)
                    if fu ~= 'beat' and fq ~= 'beat' and fq ~= 'none' and fu ~= fq then
                        add(total.errors, 'triplets mistaken for straight notes, or the reverse')
                    elseif math.abs(q - u) <= step + SAME then
                        if (q - u) * (n.qn - u) > 0 then
                            add(total.errors, 'one grid step off, on the side the note was played')
                        else
                            add(total.errors, 'one grid step off, against the side it was played')
                        end
                    elseif dq and dq < du then
                        add(total.errors, 'grid too coarse (user wrote a finer rhythm)')
                    elseif dq and dq > du then
                        add(total.errors, 'grid too fine (user wrote a simpler rhythm)')
                    else
                        add(total.errors, 'other')
                    end
                end
            end
        end
    end
    -- Attacks that smart quantize joins but the user kept apart, and the reverse.
    table.sort(scored, function(a, b) return a.r < b.r end)
    for j = 2, #scored do
        local a, b = scored[j - 1], scored[j]
        if math.abs(a.r - b.r) > SAME then
            total.gaps = total.gaps + 1
            local q_same, u_same = math.abs(a.q - b.q) <= SAME, math.abs(a.u - b.u) <= SAME
            if q_same and not u_same then total.merged = total.merged + 1 end
            if u_same and not q_same then total.split = total.split + 1 end
        end
    end
    local best, moved_best = 0, 0
    for _, d in ipairs(FIXED) do
        best = math.max(best, take.fixed[d])
        moved_best = math.max(moved_best, moved_fixed[d])
        moved_total.fixed[d] = moved_total.fixed[d] + moved_fixed[d]
    end
    moved_total.smart = moved_total.smart + moved_smart
    p.moved_smart = p.moved_smart + moved_smart
    moved_total.best = moved_total.best + moved_best
    total.best_take = total.best_take + best
    p.scored, p.smart, p.best, p.n16 = p.scored + take.scored, p.smart + take.smart, p.best + best,
        p.n16 + take.fixed[4]
    take.best = best
    if take.scored > 0 then takes[#takes + 1] = take end
end

local list = io.popen('cd "' .. folder .. '" && ls -d */raw/*.txt 2>/dev/null')
local count = 0
for rel in list:lines() do
    local project, guid = rel:match('^([^/]+)/raw/(.+)%.txt$')
    if only and not only[project] then goto next_take end
    local raw_text = read(folder .. '/' .. rel)
    local final_text = read(folder .. '/' .. project .. '/final/' .. guid .. '.txt')
    if raw_text and final_text then
        evaluate(project, guid, examples.parse(raw_text), examples.parse(final_text))
        count = count + 1
        if count % 500 == 0 and not os.getenv('SQ_JSON') then io.stderr:write(count .. ' takes\n') end
    end
    ::next_take::
end
list:close()

if os.getenv('SQ_JSON') then
    local parts = {}
    local names = {}
    for name in pairs(projects) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do
        local p = projects[name]
        parts[#parts + 1] = string.format('"%s": [%d, %d, %d, %d]', name, p.scored, p.smart, p.moved, p.moved_smart)
    end
    io.write('{' .. table.concat(parts, ', ') .. '}\n')
    if dump then dump:close() end
    return
end

local function pct(a, b) return b > 0 and string.format('%.1f%%', 100 * a / b) or '-' end
local lines = {}
local function say(s) lines[#lines + 1] = s or '' end
local settings_text = {}
for k, v in pairs(overrides) do
    if k == 'subdivision_cost' then
        for s, c in pairs(v) do settings_text[#settings_text + 1] = 'sub' .. s .. '=' .. c end
    else
        settings_text[#settings_text + 1] = k .. '=' .. (type(v) == 'table' and table.concat(v, ',') or tostring(v))
    end
end
table.sort(settings_text)
say('# Smart quantize against your own quantizing')
say()
say('Settings: ' .. table.concat(settings_text, ' '))
say()
say(string.format('Takes scored: %d (skipped %d re-played takes, %d suspect takes, %d errors)', total.takes,
    total.skipped_takes, total.suspect_takes, total.failed))
say(string.format('Notes matched between raw and final: %d', total.matched))
say(string.format('- you put on a grid: %d (%d of them were already there when played)', total.scored, total.already))
say(string.format('- you left exactly as played, off the grid: %d; smart quantize would move %s of these',
    total.user_loose, pct(total.smart_moved_loose, total.user_loose)))
say(string.format('- you moved, but not onto a grid (partial strength or by hand): %d', total.user_partial))
say()
say('## Notes you put on a grid: who lands where you did')
say()
say(string.format('All %d notes, and the %d you actually moved (the real test).', total.scored, moved_total.scored))
say()
say('| Method | All notes | Notes you moved |')
say('|---|---|---|')
say('| Smart quantize | ' .. pct(total.smart, total.scored) .. ' | ' .. pct(moved_total.smart, moved_total.scored) .. ' |')
say('| Best single grid for each take (chosen with hindsight) | ' .. pct(total.best_take, total.scored)
    .. ' | ' .. pct(moved_total.best, moved_total.scored) .. ' |')
for _, d in ipairs(FIXED) do
    say('| Fixed ' .. NAMES[d] .. ' | ' .. pct(total.fixed[d], total.scored) .. ' | '
        .. pct(moved_total.fixed[d], moved_total.scored) .. ' |')
end
say()
say('## By the rhythm you wrote')
say()
say('| Your rhythm | Notes | Smart | Fixed 16ths | Notes you moved | Smart | Fixed 16ths |')
say('|---|---|---|---|---|---|---|')
for _, d in ipairs(DENOMS) do
    local g = total.by_grid[d]
    local m = moved_total.by_grid[d] or { n = 0, smart = 0, n16 = 0 }
    if g then
        say(string.format('| %s | %d | %s | %s | %d | %s | %s |', NAMES[d], g.n, pct(g.smart, g.n), pct(g.n16, g.n),
            m.n, pct(m.smart, m.n), pct(m.n16, m.n)))
    end
end
say()
say('## Where smart quantize disagrees')
say()
local errs = {}
for k, v in pairs(total.errors) do errs[#errs + 1] = { k, v } end
table.sort(errs, function(a, b) return a[2] > b[2] end)
local wrong = total.scored - total.smart
for _, e in ipairs(errs) do say(string.format('- %s: %d (%s)', e[1], e[2], pct(e[2], wrong))) end
say(string.format('- notes it put together that you kept apart: %d of %d neighbouring pairs', total.merged, total.gaps))
say(string.format('- notes you put together that it kept apart: %d', total.split))
say()
say('## By project')
say()
say('| Project | Takes | Notes | Smart | Best grid per take | Fixed 16ths |')
say('|---|---|---|---|---|---|')
local names = {}
for name in pairs(projects) do names[#names + 1] = name end
table.sort(names, function(a, b) return projects[a].scored > projects[b].scored end)
for _, name in ipairs(names) do
    local p = projects[name]
    if p.scored > 0 then
        say(string.format('| %s | %d | %d | %s | %s | %s |', name, p.takes, p.scored, pct(p.smart, p.scored),
            pct(p.best, p.scored), pct(p.n16, p.scored)))
    end
end
say()
say('## Takes where smart quantize does worst against the best single grid')
say()
say('| Project | Track | At (min:sec) | Notes | Smart | Best grid |')
say('|---|---|---|---|---|---|')
table.sort(takes, function(a, b) return (a.best - a.smart) > (b.best - b.smart) end)
for i = 1, math.min(20, #takes) do
    local t = takes[i]
    say(string.format('| %s | %s | %d:%02d | %d | %s | %s |', t.project, t.track, math.floor(t.time / 60),
        math.floor(t.time % 60), t.scored, pct(t.smart, t.scored), pct(t.best, t.scored)))
end
local text = table.concat(lines, '\n') .. '\n'
if report_path then
    local file = assert(io.open(report_path, 'w'))
    file:write(text); file:close()
end
if dump then dump:close() end
io.write(text)
