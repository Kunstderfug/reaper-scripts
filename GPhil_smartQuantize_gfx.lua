-- Context-aware MIDI quantize window: picks the rhythm of each beat by itself.
local root = assert(debug.getinfo(1, 'S').source:sub(2):match('^(.*[/\\])'))
dofile(root .. 'lib/smart_quantize_window.lua').open(reaper, gfx)
