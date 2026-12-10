local sq = dofile('lib/smart_quantize.lua')

-- SQ_TEST_SETTINGS="dev_sigma=0.07 sub3=0.2" runs every case with other
-- settings (each case's own settings still win). tools/smart_quantize_fit.py
-- uses this to reject tuned settings that break any of these musical cases.
if os.getenv('SQ_TEST_SETTINGS') then
    local base = { subdivision_cost = {} }
    for key, value in os.getenv('SQ_TEST_SETTINGS'):gmatch('([%w_]+)=([^%s]+)') do
        local sub = key:match('^sub(%d+)$')
        if sub then base.subdivision_cost[tonumber(sub)] = tonumber(value)
        else base[key] = tonumber(value) end
    end
    local plan = sq.plan
    sq.plan = function(notes, grid, overrides)
        local merged = {}
        for k, v in pairs(base) do merged[k] = v end
        for k, v in pairs(overrides or {}) do merged[k] = v end
        return plan(notes, grid, merged)
    end
end

-- Deterministic random numbers, independent of the Lua version.
local seed = 12345
local function rand()
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed / 2147483648
end
local function gauss()
    local u1, u2 = math.max(rand(), 1e-12), rand()
    return math.sqrt(-2 * math.log(u1)) * math.cos(2 * math.pi * u2)
end

-- Build a performance: `truth` lists notated onsets (QN); `offset(i, qn)`
-- returns the systematic timing error in seconds; jitter is random (seconds).
local function perform(truth, bpm, jitter, offset)
    local spq = 60 / bpm
    local notes = {}
    for i, q in ipairs(truth) do
        local err = (offset and offset(i, q) or 0) + gauss() * (jitter or 0)
        notes[i] = { qn = q + err / spq, spq = spq, key = 60 + (i % 12) }
    end
    return notes
end

local function check(name, truth, notes, overrides, grid, allowed_misses)
    grid = grid or sq.uniform_grid(-2, (truth[#truth] or 0) + 3)
    local plan = sq.plan(notes, grid, overrides)
    local misses = {}
    for i, q in ipairs(truth) do
        if math.abs(plan[i].qn - q) > 1e-6 then
            misses[#misses + 1] = string.format('#%d %.3f->%.3f (want %.3f)', i, notes[i].qn, plan[i].qn, q)
        end
    end
    if #misses > (allowed_misses or 0) then
        error(name .. ': ' .. #misses .. ' wrong of ' .. #truth .. '\n  ' .. table.concat(misses, '\n  '), 2)
    end
    return plan
end

local function seq(start, step, count)
    local out = {}
    for i = 0, count - 1 do out[#out + 1] = start + i * step end
    return out
end
local function concat(...)
    local out = {}
    for _, list in ipairs({ ... }) do for _, v in ipairs(list) do out[#out + 1] = v end end
    return out
end

-- 1. The reported failure: an 8-note 16th scale whose second half rushes,
--    so a fixed 16th grid stacks two neighbouring notes on one position.
do
    local truth = concat({ 0 }, seq(1, 0.25, 8), { 3, 4 })
    local performances = {
        { 0, 1.00, 1.25, 1.49, 1.70, 1.87, 2.05, 2.22, 2.40, 3.0, 4.0 }, -- notes 4 and 5 collide
        { 0, 1.00, 1.25, 1.50, 1.74, 1.93, 2.10, 2.27, 2.44, 3.0, 4.0 }, -- notes 5 and 6 collide
        { 0, 1.00, 1.22, 1.43, 1.64, 1.85, 2.06, 2.27, 2.48, 3.0, 4.0 }, -- even rush from note 2
        { 0, 1.00, 1.25, 1.49, 1.72, 1.86, 2.07, 2.30, 2.52, 3.0, 4.0 }, -- jump early, then steady
        { 0, 1.00, 1.25, 1.49, 1.72, 1.86, 2.11, 2.36, 2.61, 3.0, 4.0 }, -- second half shifted early
    }
    for n, played in ipairs(performances) do
        local notes, snapped, collided = {}, {}, false
        for i, q in ipairs(played) do
            notes[i] = { qn = q, spq = 0.5, key = 60 + i }
            local g = math.floor(q * 4 + .5)
            collided = collided or snapped[g]; snapped[g] = true
        end
        assert(collided, 'performance ' .. n .. ' should defeat a fixed 16th grid')
        check('rushed scale ' .. n, truth, notes)
        -- Same at 150 bpm. (At slow tempos the same rush in beats is a much
        -- longer rush in seconds; performance 5 covers 80 bpm.)
        for _, note in ipairs(notes) do note.spq = 0.4 end
        check('rushed scale ' .. n .. ' at 150 bpm', truth, notes)
        if n == 5 then
            for _, note in ipairs(notes) do note.spq = 0.75 end
            check('rushed scale ' .. n .. ' at 80 bpm', truth, notes)
        end
    end
end

-- 2. Rushing that grows through a 16-note run at 132 bpm, then recovers.
do
    local truth = concat({ 0, 1 }, seq(2, 0.25, 16), { 6, 7, 8 })
    local notes = perform(truth, 132, 0.008, function(i, q)
        if q >= 2 and q < 6 then return -0.012 * (q - 2) * 4 * 0.5 end
        return 0
    end)
    check('growing rush', truth, notes)
end

-- 3. One bar each of 8ths, 16ths, triplets and sextuplets, repeated.
do
    local truth = {}
    for bar = 0, 3 do
        local b = bar * 4
        for _, list in ipairs({ seq(b, 0.5, 2), seq(b + 1, 0.25, 4), seq(b + 2, 1 / 3, 3), seq(b + 3, 1 / 6, 6) }) do
            for _, v in ipairs(list) do truth[#truth + 1] = v end
        end
    end
    truth[#truth + 1] = 16
    check('mixed subdivisions 96 bpm', truth, perform(truth, 96, 0.010))
    check('mixed subdivisions 120 bpm', truth, perform(truth, 120, 0.010))
end

-- 4. Long values (whole, half, quarter, dotted) with loose timing.
do
    local truth = { 0, 4, 6, 7, 8, 9.5, 10, 11.75, 12, 14, 16 }
    check('long values', truth, perform(truth, 72, 0.035))
end

-- 5. 32nd-note run at 76 bpm and quarter-note triplets over two beats.
do
    local truth = concat({ 0, 1 }, seq(2, 0.125, 16), { 4, 5 })
    check('32nds', truth, perform(truth, 76, 0.007))
    local trip = { 0, 1, 2, 2 + 2 / 3, 2 + 4 / 3, 4, 5, 6 }
    check('quarter triplets', trip, perform(trip, 90, 0.012))
end

-- 6. A rolled chord stays together; separate fast notes never collapse.
do
    local notes = {
        { qn = 0.00, spq = .5, key = 48 }, { qn = 0.03, spq = .5, key = 52 },
        { qn = 0.05, spq = .5, key = 55 }, { qn = 0.06, spq = .5, key = 60 },
        { qn = 1.00, spq = .5, key = 62 }, { qn = 2.0, spq = .5, key = 64 },
    }
    local plan = check('rolled chord', { 0, 0, 0, 0, 1, 2 }, notes)
    assert(plan[1].qn == plan[4].qn)
end

-- 7. Dotted 8th + 16th figures, and a 7/8 bar followed by 4/4.
do
    local truth = { 0, 0.75, 1, 1.75, 2, 2.75, 3, 4 }
    check('dotted', truth, perform(truth, 100, 0.012))
    local grid = sq.grid_from_bars({ { start = 0, length = 3.5 }, { start = 3.5, length = 4 }, { start = 7.5, length = 4 } })
    assert(#grid.starts == 12 and grid.lengths[4] == 0.5 and grid.starts[5] == 3.5)
    -- Triplets in the 4/4 bar after 7/8 are anchored on its beats (x.5).
    local t2 = concat({ 0, 1, 2, 3, 3.5 }, seq(4.5, 1 / 3, 3), { 5.5, 7.5 })
    check('7/8 then triplets', t2, perform(t2, 100, 0.010), nil, grid)
end

-- 8. Note ends: keep length, snap to grid, never overlap the next same key.
do
    local notes = {
        { qn = 0.02, end_qn = 0.47, spq = .5, key = 60 },
        { qn = 0.49, end_qn = 1.10, spq = .5, key = 60 },
        { qn = 1.03, end_qn = 1.30, spq = .5, key = 62 },
    }
    local grid = sq.uniform_grid(0, 3)
    local keep = sq.plan(notes, grid)
    assert(math.abs(keep[1].qn) < 1e-9 and math.abs(keep[1].end_qn - 0.45) < 1e-9)
    assert(keep[2].qn == 0.5 and math.abs(keep[2].end_qn - 1.11) < 1e-9)
    local snapped = sq.plan(notes, grid, { ends = 'grid' })
    assert(snapped[1].end_qn == 0.5 and snapped[2].end_qn == 1 and snapped[3].end_qn == 1.25)
    local overlap = sq.plan({
        { qn = 0.00, end_qn = 0.60, spq = .5, key = 60 },
        { qn = 0.55, end_qn = 0.90, spq = .5, key = 60 },
    }, grid)
    assert(overlap[1].end_qn == 0.5, overlap[1].end_qn)
end

-- 9. Strength moves notes part of the way; zero strength changes nothing.
do
    local notes = { { qn = 0.1, spq = .5 }, { qn = 1.06, spq = .5 } }
    local grid = sq.uniform_grid(0, 3)
    local half = sq.plan(notes, grid, { strength = 0.5 })
    assert(math.abs(half[1].qn - 0.05) < 1e-9 and math.abs(half[2].qn - 1.03) < 1e-9)
    local none = sq.plan(notes, grid, { strength = 0 })
    assert(none[1].qn == 0.1 and none[2].qn == 1.06)
end

-- 10. Only the allowed subdivisions are used.
do
    local truth = concat({ 0 }, seq(1, 1 / 3, 3), { 2, 3 })
    local notes = perform(truth, 100, 0.005)
    local plan = sq.plan(notes, sq.uniform_grid(0, 5), { subdivisions = { 1, 2, 4 } })
    for _, p in ipairs(plan) do assert(p.s == 1 or p.s == 2 or p.s == 4) end
    check('quintuplets', concat({ 0 }, seq(1, 0.2, 5), { 2, 3 }),
        perform(concat({ 0 }, seq(1, 0.2, 5), { 2, 3 }), 80, 0.006),
        { subdivisions = { 1, 2, 3, 4, 5, 6, 8 } })
end

-- 11. Order is always kept, and the summary names what was found.
do
    local truth = concat(seq(0, 0.25, 16), seq(4, 1 / 3, 6), { 6 })
    local notes = perform(truth, 112, 0.012)
    local plan, analysis = sq.plan(notes, sq.uniform_grid(0, 8))
    local order = {}
    for i = 1, #notes do order[i] = i end
    table.sort(order, function(a, b) return notes[a].qn < notes[b].qn end)
    for j = 2, #order do assert(plan[order[j]].qn >= plan[order[j - 1]].qn) end
    local text = sq.summary(analysis)
    assert(text:find('16ths') and text:find('8th triplets'), text)
end

-- 12. Random rhythms: accuracy against the notation and a plain 16th grid.
do
    local patterns = {
        { 0 }, { 0, .5 }, { 0, .25, .5, .75 }, { 0, 1 / 3, 2 / 3 }, { 0, .75 }, { 0, .5, .75 },
        { 0, .25, .5 }, { 0, 1 / 6, 2 / 6, 3 / 6, 4 / 6, 5 / 6 }, { .5 }, { 0, .25, .75 },
    }
    local total, smart_wrong, grid_wrong, collisions = 0, 0, 0, 0
    for run = 1, 30 do
        local truth = {}
        for beat = 0, 31 do
            local pattern = patterns[1 + math.floor(rand() * #patterns)]
            -- Phrases keep one feel for a few beats, as real music does.
            if beat % 4 ~= 0 and rand() < 0.6 and truth.last then pattern = truth.last end
            truth.last = pattern
            for _, v in ipairs(pattern) do truth[#truth + 1] = beat + v end
        end
        truth.last = nil
        local bpm = 70 + rand() * 60
        local phase = rand() * 6
        local notes = perform(truth, bpm, 0.010, function(_, q) return 0.025 * math.sin(q / 3 + phase) end)
        local plan = sq.plan(notes, sq.uniform_grid(-1, 34))
        local used = {}
        for i, q in ipairs(truth) do
            total = total + 1
            if math.abs(plan[i].qn - q) > 1e-6 then smart_wrong = smart_wrong + 1 end
            local g = math.floor(notes[i].qn * 4 + .5) / 4
            if math.abs(g - q) > 1e-6 then grid_wrong = grid_wrong + 1 end
            if used[g] then collisions = collisions + 1 end
            used[g] = true
        end
    end
    local accuracy = 1 - smart_wrong / total
    print(string.format('random rhythms: smart %.1f%% correct, fixed 16th grid %.1f%% (%d collisions), %d notes',
        accuracy * 100, (1 - grid_wrong / total) * 100, collisions, total))
    assert(accuracy >= 0.97, 'smart quantize accuracy too low: ' .. accuracy)
end

-- 11. Context notes shape the search but are left out of the rhythm counts.
do
    local notes = {}
    for i = 0, 5 do notes[#notes + 1] = { qn = i / 3, spq = 0.5, context = true } end -- triplets
    for i = 0, 7 do notes[#notes + 1] = { qn = 2 + i / 4, spq = 0.5 } end            -- 16ths
    local _, analysis = sq.plan(notes, sq.uniform_grid(0, 5))
    assert(sq.summary(analysis) == '16ths 2', sq.summary(analysis))
    -- A chord that mixes a context note and a chosen note counts as chosen.
    local mixed = { { qn = 0.5, spq = 0.5, context = true }, { qn = 0.502, spq = 0.5 }, { qn = 0, spq = 0.5 } }
    local _, chord = sq.plan(mixed, sq.uniform_grid(0, 2))
    assert(sq.summary(chord) == '8ths 1', sq.summary(chord))
end

print('smart_quantize tests passed')
