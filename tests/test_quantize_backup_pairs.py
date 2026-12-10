import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from quantize_backup_pairs import (main, pair_stats, parse_project, same_timing, serialize,
                                   take_shift, TempoMap)


def source(events="", pool="", ppq=960, fixed_bpm=0):
    pool_line = f"POOLEDEVTS {{{pool}}}\n" if pool else ""
    ignore = f"IGNTEMPO 1 {fixed_bpm} 4 4\n" if fixed_bpm else ""
    return f"<SOURCE MIDI\nHASDATA 1 {ppq} QN\n{pool_line}{ignore}{events}>\n"


def take(guid, midi, offset="0 0", rate=1):
    return f"GUID {{{guid}}}\nSOFFS {offset}\nPLAYRATE {rate}\n{midi}"


def item(body, position=0, length=2, loop=0):
    return (
        f"<ITEM\nPOSITION {position}\nLENGTH {length}\nLOOP {loop}\n"
        f"SEL 1\nIGUID {{ITEM-ID}}\n{body}>\n"
    )


def notes(delta, pitch=60):
    return source(f"E {delta} 90 {pitch:x} 40\nE 240 80 {pitch:x} 00\nE 1200 b0 7b 00\n")


class QuantizeBackupPairsTests(unittest.TestCase):
    def setUp(self):
        with_scratch = tempfile.TemporaryDirectory()
        self.addCleanup(with_scratch.cleanup)
        self.root = Path(with_scratch.name)

    def project(self, filename, items, tempo="TEMPO 120 4 4"):
        path = self.root / filename
        path.write_text(
            f"<REAPER_PROJECT\n{tempo}\n<TRACK {{HEADER-ID}}\n"
            f'NAME "First Violin"\nTRACKID {{TRACK-ID}}\n{items}>\n>\n',
            encoding="utf-8",
        )
        return path

    def test_tempo_ramp_and_partial_meter_boundaries(self):
        tempo = TempoMap((120, 4, 4), [
            (0, 120, 0, 0), (2, 60, 1, (8 << 16) + 5),
            (7, 90, 1, (4 << 16) + 3),
        ])
        self.assertAlmostEqual(tempo.qn(1), 1.75)
        self.assertAlmostEqual(tempo.qn(2), 3)
        self.assertAlmostEqual(tempo.qn(-1), -2)
        for time in (-1, 0, 0.5, 1, 2, 5, 7, 8):
            self.assertAlmostEqual(tempo.seconds(tempo.qn(time)), time)
        self.assertEqual(list(tempo.bars(-0.25, 8.5)),
                         [(0, 3), (3, 2.5), (5.5, 2.5), (8, 3)])
        self.assertEqual(list(TempoMap((100, 3, 4), []).bars(3, 3)), [(3, 3)])

    def test_midi_conversion_selected_muted_and_event_deltas(self):
        midi = source(
            "E 240 b0 01 60\n<X 120 0\n payload\n>\nx 120 0\n"
            "Em 240 92 3c 55\ne 0 90 3c 40\n"
            "em 240 92 3c 00\nE 240 80 3c 00\n"
        )
        tempo = "TEMPO 120 4 4\n<TEMPOENVEX\nPT 0 120 0\nPT 2 60 1\n>\n"
        body = take("inactive", notes(0)) + "TAKE SEL\n" + take("active", midi, "0.3 1", 2)
        path = self.project("project.RPP", item(body, position=2), tempo)
        guids, examples, skipped = parse_project(path)
        self.assertEqual(guids, {"active"})
        self.assertEqual(skipped, {})
        result = examples["active"]
        self.assertEqual(result.item.guid, "ITEM-ID")
        self.assertEqual(result.bounds, (3, 5, 2, 4))
        self.assertEqual(result.notes[0][4:], (60, 2, 85, 1))
        self.assertEqual(result.notes[1][4:], (60, 0, 64, 0))
        self.assertEqual(result.notes[0][:2], (2.875, 3.0))
        self.assertAlmostEqual(result.notes[0][2], TempoMap(
            (120, 4, 4), [(0, 120, 0, 0), (2, 60, 1, 0)]
        ).seconds(2.875))
        self.assertEqual(result.notes[1][1:2], (3.125,))
        txt = serialize(result, "2025-10-23T22:03:00Z", [("kind", "raw"), ("source", "backup")])
        self.assertTrue(txt.startswith(
            "gphil-quantize-example 1\nkind=raw\nsource=backup\n"
            "track=TRACK-ID\ntrack_name=First Violin\ntake=active\n"
            "item 3.000000000 5.000000000 2.000000000 4.000000000\n"
            "saved=2025-10-23T22:03:00Z\nbar 0.000000000 4.000000000\n"
            "bar 4.000000000 4.000000000\n"
        ))
        self.assertIn("note 2.875000000 3.125000000", txt)

    def test_pooled_forward_reference_with_inactive_definition_and_loops(self):
        reference = source(pool="pool")
        definition = source("E 120 90 3c 40\nE 120 80 3c 00\nE 720 b0 7b 00\n",
                            pool="pool")
        path = self.project(
            "project.RPP",
            item("<TAKE\n" + take("inactive", notes(0)) + ">\n"
                 "<TAKE SEL\n" + take("reference", reference) + ">\n",
                 position=1, length=0.5, loop=1)
            + item(take("loop", reference), position=1, length=2, loop=1)
            + item(take("missing", source(pool="missing-pool")))
            + item(take("donor", definition) + "TAKE SEL\n"
                   + take("audio", "<SOURCE WAVE\nFILE example.wav\n>\n")),
        )
        guids, examples, skipped = parse_project(path, {"reference", "loop", "missing"})
        self.assertEqual(guids, {"reference", "loop", "missing"})
        self.assertEqual(skipped, {"loop": "looped_source", "missing": "unresolved_pool"})
        self.assertEqual(examples["reference"].notes, [
            (2.125, 2.25, 1.0625, 1.125, 60, 0, 64, 0),
        ])

    def test_seconds_offset_and_fixed_source_tempo(self):
        path = self.project(
            "project.RPP",
            item(take("offset-seconds", notes(0), "0.25", 2), position=1)
            + item(take("fixed", source("E 480 90 3c 40\nE 480 80 3c 00\n",
                                       fixed_bpm=60), "0.5 999", 2), position=1),
        )
        _, examples, _ = parse_project(path)
        self.assertEqual(examples["offset-seconds"].notes[0][:4],
                         (1.75, 1.875, 0.875, 0.9375))
        self.assertEqual(examples["fixed"].notes[0][:4], (2, 2.5, 1, 1.25))

    def test_manifest_merges_oldest_take_and_counts_outcomes(self):
        final = self.project("Final.RPP", "".join(
            item(take(guid, notes(120))) for guid in ("pair", "same", "missing", "rewritten")
        ))
        os.utime(final, (0, 0))
        newest = self.project("Original-2025-10-23_1830.rpp-bak",
                              item(take("pair", notes(120))) + item(take("same", notes(120))))
        oldest = self.project(" Alias-2025-10-23_1800.rpp-bak",
                              item(take("pair", notes(50))) + item(take("extra", notes(120)))
                              + item(take("rewritten", notes(120, 61))))
        manifest = self.root / "manifest.json"
        groups = [
            {"backup_name": "Original", "backup_files": [str(newest)], "final_rpp": str(final)},
            {"backup_name": " Alias", "backup_files": [str(oldest)], "final_rpp": str(final)},
        ]
        manifest.write_text(json.dumps(groups), encoding="utf-8")
        output = self.root / "out"
        args = ["--manifest", str(manifest), "--output", str(output)]
        self.assertEqual(main(args), 0)
        directory = output / "Final"
        index = directory / "index.json"
        result = json.loads(index.read_text())
        self.assertEqual(result["counts"], {
            "backups": 2, "final_takes": 4, "matched": 3, "identical": 1,
            "emitted": 2, "rewritten": 1, "moved_identical": 0, "moved_pairs": 0, "unmatched_final": 1,
            "backup_only": 1, "skipped_matched": 0,
            "emitted_final_notes": 2, "emitted_final_notes_near_grid": 2,
        })
        self.assertEqual(result["backup_groups"], [" Alias", "Original"])
        self.assertIn('backup_groups=[" Alias", "Original"]', (directory / "project.txt").read_text())
        self.assertTrue(result["pairs"]["rewritten"]["rewritten"])
        self.assertAlmostEqual(result["pairs"]["pair"]["median_abs_shift_qn"], 70 / 960)
        self.assertEqual(result["pairs"]["pair"]["backup"], oldest.name)
        self.assertIn("saved=2025-10-23T22:00:00Z", (directory / "raw/pair.txt").read_text())
        self.assertIn("saved=1970-01-01T00:00:00Z", (directory / "final/pair.txt").read_text())
        self.assertEqual(json.loads((output / "summary.json").read_text())["totals"], result["counts"])
        index_mtime = index.stat().st_mtime_ns
        self.project(oldest.name, item(take("pair", notes(120))))
        self.assertEqual(main(args), 0)
        self.assertEqual(index.stat().st_mtime_ns, index_mtime)
        self.assertEqual(main([*args, "--force"]), 0)
        self.assertFalse((directory / "raw/pair.txt").exists())

    def test_pair_stats_use_nearest_same_pitch_within_window(self):
        project = self.project("project.RPP",
                               item(take("raw", notes(120))) + item(take("final", notes(240))))
        _, examples, _ = parse_project(project)
        stats = pair_stats(examples["raw"], examples["final"])
        self.assertEqual(stats["raw_notes_matched"], 1)
        self.assertEqual(stats["median_abs_shift_qn"], 0.125)
        self.assertFalse(stats["rewritten"])

    def test_moved_take_is_compared_after_undoing_the_move(self):
        project = self.project("project.RPP",
                               item(take("raw", notes(120))) +
                               item(take("moved", notes(120)), position=14) +
                               item(take("edited", notes(240)), position=14) +
                               item(take("nudged", notes(120)), position=0.05) +
                               item(take("moved_and_nudged", notes(120)), position=14.03))
        _, examples, _ = parse_project(project)
        raw = examples["raw"]

        shift = take_shift(raw, examples["moved"])
        self.assertEqual(shift, 28)
        self.assertTrue(same_timing(raw, examples["moved"], shift))
        self.assertFalse(pair_stats(raw, examples["moved"])["raw_notes_matched"])

        shift = take_shift(raw, examples["edited"])
        self.assertEqual(shift, 28)
        self.assertFalse(same_timing(raw, examples["edited"], shift))
        stats = pair_stats(raw, examples["edited"], shift)
        self.assertEqual(stats["median_abs_shift_qn"], 0.125)
        self.assertFalse(stats["rewritten"])

        # The bars moved 28 beats; the extra 0.06 beat is the user's own nudge.
        shift = take_shift(raw, examples["moved_and_nudged"])
        self.assertEqual(shift, 28)
        self.assertFalse(same_timing(raw, examples["moved_and_nudged"], shift))

        # A small whole-take nudge is the edit itself, not a timeline move.
        self.assertEqual(take_shift(raw, examples["nudged"]), 0)
        self.assertFalse(same_timing(raw, examples["nudged"], 0))


if __name__ == "__main__":
    unittest.main()
