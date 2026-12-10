# Smart quantize

Quantizes MIDI notes by musical context instead of one fixed grid. Each beat
gets its own rhythm: quarters, 8ths, triplets, 16ths, sextuplets, 32nds, and
optionally quintuplets or 32nd triplets. A melody that mixes 8ths, 16ths and
triplets is handled in one pass, without changing the grid per passage.

## Scripts

- `GPhil_smartQuantize_gfx.lua` opens the window: choose which notes, whether
  nearby notes are read, which rhythms are allowed, strength, and whether note
  ends snap. The window shows a
  preview ("Found: 16ths 12, 8th triplets 4 / 42 of 64 notes move; largest
  move 85 ms") before anything changes.
- `GPhil_smartQuantize.lua` is the one-key action. It uses the settings last
  chosen in the window. The result is in ExtState
  `GPhil_SmartQuantize/last_report`.

Which notes: notes selected in the MIDI editor when there are any, otherwise
every visible note of the selected MIDI items. Each take is quantized on its
own. Every run is one Undo step.

## Nearby notes

With "Read nearby notes" on (the default), the script also reads the notes
just around the ones it quantizes: the end of the take before and the start
of the take after on the same track, and for selected notes, the unselected
notes of the same take before and after the selection. Up to 32 notes on each
side, no further than 16 quarter notes away. Muted items and other tracks are
not read.

Nearby notes never move. They tell the script where the music already is, so
a take that starts in the middle of a rushed run lands after the previous
take's last note instead of on top of it. Unselected notes between selected
ones are not read: a voice left out of the selection may follow a different
rhythm. The preview says how many nearby notes were read.

## How it decides

The script looks at the whole passage at once and picks the reading that best
explains the playing:

- Notes may sit off the click, but neighbouring notes tend to share the same
  offset. A rushed run drifts early together; it does not jump around.
- Notes keep their played order. Two separately played notes never land on
  the same spot; only notes played together (within 12 ms) form a chord.
- An evenly played run keeps one note value, even if it is rushed. So a
  16th scale whose second half rushes stays 16ths instead of collapsing two
  notes onto one 16th position or turning into sextuplets.
- After rushing, a player usually waits and lands back on a beat; that is
  expected rather than read as a rhythm change.
- Simple positions and an unchanged rhythm are preferred unless the timing
  clearly says otherwise.

Timing is judged in seconds at the local project tempo, so it works across
tempo changes. Beats are counted from the project's barlines and time
signatures, including odd meters such as 7/8.

## Assumptions and limits

- The MIDI was recorded against the project tempo (the click). Free-time
  recordings need a tempo map first.
- A rush larger than about one 16th note, or above roughly 200 ms at slow
  tempos, can be read as a different rhythm. Fix those notes by hand or lower
  the strength.
- One take is one line of rhythm. Three against four between the hands in a
  single take is not supported unless 32nd triplets are allowed; separate
  takes work.
- Trills, grace notes and very fast ornaments are best left unselected.
- Looping items whose notes repeat, locked items and second copies of a
  pooled item are skipped and listed in the report.

## Code

- `lib/smart_quantize.lua` is the rhythm detection, pure Lua.
- `lib/smart_quantize_reaper.lua` reads notes, builds the bar grid, plans and
  applies changes, and stores settings.
- `lib/smart_quantize_window.lua` is the GFX window.
- Tests: `lua tests/smart_quantize.lua` and `lua tests/smart_quantize_reaper.lua`
  (run from the repo root).

## Checking against your own quantizing

`tools/quantize_backup_pairs.py` collects played/quantized pairs of the same
take from project backups. `tools/smart_quantize_eval.lua` scores the
settings against them, and `tools/smart_quantize_fit.py` tries to tune the
settings on some projects and checks the result on held-back projects.

Result (2026-12-10, 2,881 takes, 61k notes on a grid): the standard settings
match your quantizing on 98.4% of notes on held-back projects. Tuning on the
backups alone reached 98.8%, but only by trusting played positions more,
which broke the rushed 16th scale this tool exists for. With the musical
cases in `tests/smart_quantize.lua` as a hard rule, tuning found no gain, so
the standard settings stay and there is no separate style option.

`SQ_TEST_SETTINGS="dev_sigma=0.09 sub3=0.4" lua tests/smart_quantize.lua` runs
the musical cases with other settings. The rushed scales sit close to the
edge: lowering `dev_sigma` or `drift_sigma` by 10% already breaks one.
