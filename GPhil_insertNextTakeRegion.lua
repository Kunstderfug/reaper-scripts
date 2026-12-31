-- Insert a region from the time selection and open a name dialog filled in
-- with the next take name (take_3 -> take_4). Bind to Shift+R in place of REAPER's own action.
local root = assert(debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])'))
dofile(root .. 'lib/take_region_names.lua').insert(reaper)
