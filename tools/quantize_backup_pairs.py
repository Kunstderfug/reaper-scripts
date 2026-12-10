#!/usr/bin/env python3
"""Recover quantize examples from read-only REAPER project snapshots."""

import argparse
from bisect import bisect_left, bisect_right
from collections import defaultdict, deque
from concurrent.futures import ProcessPoolExecutor, as_completed
from dataclasses import dataclass
from datetime import datetime, timezone
import fcntl
import glob
import json
from math import floor
import os
from pathlib import Path
import re
import shutil
from statistics import median
from tempfile import NamedTemporaryFile, TemporaryDirectory
from zoneinfo import ZoneInfo

from autoplay_lib.tempo import Grid


OUTPUT = Path("/Volumes/DEV/gphil-quantize-examples/backups")
STAMP = re.compile(r"-(\d{4}-\d{2}-\d{2}_\d{4})\.rpp-bak$", re.IGNORECASE)
GUID = re.compile(r"[A-Za-z0-9_-]+")
EVENT = {b"E", b"e", b"Em", b"em", b"X", b"x", b"Xm", b"xm",
         b"<X", b"<x", b"<Xm", b"<xm"}
MATCH_QN = 1 / 8
REWRITE_RATE = 0.5
# A take that moved at least this far between backup and final most likely
# moved with the timeline (bars added or removed earlier). The timeline move is
# read from how far the bar lines moved; anything left over is the user nudging
# the take and stays part of the edit. Without a matching bar move, the take's
# own move is undone, rounded to this step. Smaller moves are kept as edits:
# they are the player's timing being corrected.
MOVE_MIN_QN = 1 / 4
MOVE_STEP_QN = 1 / 4
# Note positions this close (in QN) count as unchanged.
SAME_QN = 0.0005


def bare(value):
    return value.replace(b"{", b"").replace(b"}", b"").decode("ascii")


def plain(value):
    return str(value).translate(str.maketrans("\r\n\t", "   "))


def track_name(value):
    if value[:1] in (b'"', b"'", b"`") and value[-1:] == value[:1]:
        value = value[1:-1]
    return value.decode("utf-8", "replace")


class TempoMap:
    def __init__(self, default, points):
        bpm, numerator, denominator = default
        unique = {}
        for time, rate, shape, packed in points:
            previous_meter = unique.get(time, (0, 0, 0))[2]
            unique[time] = rate, shape, packed or previous_meter
        unique.setdefault(0.0, (bpm, 1, 0))
        self.grid = Grid([
            {"time": t, "bpm": rate, "shape": shape}
            for t, (rate, shape, _) in sorted(unique.items())
        ])
        self.meters = {0.0: 4 * numerator / denominator}
        for time, (_, _, packed) in sorted(unique.items()):
            if packed > 0:
                numerator, denominator = packed & 0xffff, packed >> 16
                if numerator and denominator:
                    self.meters[self.qn(time)] = 4 * numerator / denominator
        self.boundaries = list(self.meters)

    def qn(self, seconds):
        if seconds < 0:
            return seconds * self.grid.points[0]["bpm"] / 60
        return self.grid.quarter(seconds)

    def seconds(self, qn):
        if qn < 0:
            return 60 * qn / self.grid.points[0]["bpm"]
        return self.grid.seconds(qn)

    def bar(self, qn):
        index = max(0, bisect_right(self.boundaries, qn + 1e-9) - 1)
        origin = self.boundaries[index]
        length = self.meters[origin]
        bar_start = origin + floor((qn - origin + 1e-9) / length) * length
        bar_end = bar_start + length
        if index + 1 < len(self.boundaries):
            bar_end = min(bar_end, self.boundaries[index + 1])
        return bar_start, bar_end

    def bars(self, start, end):
        cursor = max(0.0, start)
        while cursor <= end + 1e-9:
            bar_start, bar_end = self.bar(cursor)
            yield bar_start, bar_end - bar_start
            cursor = bar_end


@dataclass
class MidiSource:
    ppq: int = 0
    pool: str = ""
    fixed_bpm: float = 0
    events: list | None = None

    def collect(self, line, wanted, pools):
        tag, _, value = line.partition(b" ")
        if tag == b"HASDATA":
            fields = value.split()
            if len(fields) >= 3 and fields[0] == b"1" and fields[2] == b"QN":
                self.ppq = int(fields[1])
        elif tag == b"POOLEDEVTS":
            self.pool = bare(value.split()[0])
        elif tag == b"IGNTEMPO":
            flags, bpm, *_ = value.split()
            if int(flags):
                self.fixed_bpm = float(bpm)
        elif tag in EVENT and (wanted or (self.pool and self.pool not in pools)):
            if self.events is None:
                self.events = []
            self.events.append((tag, value))

    def decode(self):
        tick = 0
        pending = defaultdict(deque)
        notes = []
        for ordinal, (tag, value) in enumerate(self.events or ()):
            delta, *fields = value.split()
            tick += int(delta)
            if tag.lstrip(b"<")[:1].lower() != b"e" or len(fields) < 3:
                continue
            status = int(fields[0], 16)
            kind, channel = status & 0xf0, status & 0x0f
            if kind not in (0x80, 0x90):
                continue
            pitch, velocity = int(fields[1], 16), int(fields[2], 16)
            key = channel, pitch
            if kind == 0x90 and velocity:
                pending[key].append((tick, ordinal, velocity, int(b"m" in tag)))
            elif pending[key]:
                start, order, velocity, muted = pending[key].popleft()
                notes.append((start, order, tick, pitch, channel, velocity, muted))
        notes.sort()
        return tick, notes


@dataclass
class Track:
    guid: str = ""
    name: str = ""
    number: int = 0


@dataclass
class Take:
    guid: str = ""
    selected: bool = False
    offset_s: float = 0
    offset_qn: float | None = None
    playrate: float = 1
    source: MidiSource | None = None

    def field(self, tag, value):
        if tag == b"GUID":
            self.guid = bare(value.split()[0])
        elif tag == b"SOFFS":
            values = value.split()
            self.offset_s = float(values[0])
            if len(values) > 1:
                self.offset_qn = float(values[1])
        elif tag == b"PLAYRATE":
            self.playrate = float(value.split()[0])


@dataclass
class Item:
    track: Track
    position: float = 0
    length: float = 0
    loop: bool = True
    guid: str = ""

    def field(self, tag, value):
        if tag == b"POSITION":
            self.position = float(value.split()[0])
        elif tag == b"LENGTH":
            self.length = float(value.split()[0])
        elif tag == b"LOOP":
            self.loop = value.split()[0] != b"0"
        elif tag == b"IGUID":
            self.guid = bare(value.split()[0])


@dataclass
class Example:
    item: Item
    take: Take
    tempo: TempoMap
    bounds: tuple
    notes: list


def describe(item, take, tempo, source, decoded):
    if take.playrate <= 0 or source.ppq <= 0:
        return None, "unsupported_source"
    end_tick, events = decoded
    start_s, end_s = item.position, item.position + item.length
    start_qn, end_qn = tempo.qn(start_s), tempo.qn(end_s)
    rate = take.playrate * source.ppq
    if source.fixed_bpm:
        qn_per_second = source.fixed_bpm / 60
        origin = start_s - take.offset_s / take.playrate

        def convert(tick):
            seconds = origin + tick / (rate * qn_per_second)
            return tempo.qn(seconds), seconds

    else:
        # REAPER saves the musical offset separately from the seconds offset.
        if take.offset_qn is None:
            origin = tempo.qn(start_s - take.offset_s / take.playrate)
        else:
            origin = start_qn - take.offset_qn / take.playrate

        def convert(tick):
            qn = origin + tick / rate
            return qn, tempo.seconds(qn)

    if item.loop:
        # Source blocks end at the terminal event, normally all-notes-off.
        # Allow one source tick for the rounding of the item boundary.
        source_end, source_end_s = convert(end_tick + 1)
        if (source_end_s < end_s if source.fixed_bpm else source_end < end_qn):
            return None, "looped_source"
    notes = []
    for start, _, end, pitch, channel, velocity, muted in events:
        qn, time = convert(start)
        end_qn_note, end_time = convert(end)
        notes.append((qn, end_qn_note, time, end_time, pitch, channel, velocity, muted))
    return Example(item, take, tempo, (start_qn, end_qn, start_s, end_s), notes), None


def parse_project(path, wanted=None):
    """Stream an RPP. Keep all active MIDI GUIDs, but decode only requested takes."""
    default = (120.0, 4, 4)
    points = []
    stack = []
    pools = {}
    candidates = []
    guids = set()
    track_count = 0
    track = item = take = active = source = None

    def finish_take():
        nonlocal active
        if active is None or take.selected:
            active = take

    with path.open("rb", buffering=1024 * 1024) as stream:
        for line in stream:
            line = line.strip()
            if not line:
                continue
            parent = stack[-1] if stack else b""
            if line == b">":
                if parent == b"MIDI":
                    if source.pool and source.events:
                        pools.setdefault(source.pool, source)
                    source = None
                elif parent == b"TAKE":
                    finish_take()
                    take = None
                elif parent == b"ITEM":
                    if take is not None:
                        finish_take()
                    if active and active.guid and active.source:
                        guids.add(active.guid)
                        if wanted is None or active.guid in wanted:
                            candidates.append((item, active))
                if not stack:
                    raise ValueError(f"Unexpected closing delimiter in {path}")
                stack.pop()
                continue
            if line[:1] == b"<":
                tag, _, value = line[1:].partition(b" ")
                if tag == b"TRACK" and parent == b"REAPER_PROJECT":
                    track_count += 1
                    guid = bare(value.split()[0]) if value else ""
                    track = Track(guid=guid, number=track_count)
                elif tag == b"ITEM" and parent == b"TRACK":
                    item, take, active = Item(track), Take(), None
                elif tag == b"TAKE" and parent == b"ITEM":
                    if take is not None and (take.guid or take.source):
                        finish_take()
                    take = Take(selected=b"SEL" in value.split())
                elif tag == b"SOURCE" and parent in (b"ITEM", b"TAKE"):
                    if value.split()[:1] == [b"MIDI"]:
                        tag = b"MIDI"
                        source = take.source = MidiSource()
                        keep_events = wanted is None or not take.guid or take.guid in wanted
                elif parent == b"MIDI":
                    source.collect(line, keep_events, pools)
                stack.append(tag)
                continue
            if parent == b"MIDI":
                source.collect(line, keep_events, pools)
                continue
            if parent not in (b"ITEM", b"TAKE", b"TRACK", b"REAPER_PROJECT", b"TEMPOENVEX"):
                continue
            tag, _, value = line.partition(b" ")
            if parent == b"ITEM" and tag == b"TAKE":
                finish_take()
                take = Take(selected=b"SEL" in value.split())
            elif parent in (b"ITEM", b"TAKE"):
                if parent == b"ITEM":
                    item.field(tag, value)
                    # SEL on the item is its edit selection, not the active take.
                if take is not None:
                    take.field(tag, value)
            elif parent == b"TRACK":
                if tag == b"TRACKID":
                    track.guid = bare(value.split()[0])
                elif tag == b"NAME":
                    track.name = track_name(value)
            elif parent == b"REAPER_PROJECT" and tag == b"TEMPO":
                bpm, numerator, denominator, *_ = value.split()
                default = float(bpm), int(numerator), int(denominator)
            elif parent == b"TEMPOENVEX" and tag == b"PT":
                time, bpm, shape, *tail = value.split(None, 4)
                points.append((float(time), float(bpm), int(shape), int(tail[0]) if tail else 0))

    if stack:
        raise ValueError(f"Unclosed block in {path}")
    if not candidates:
        return guids, {}, {}
    tempo = TempoMap(default, points)
    examples, skipped, pool_cache = {}, {}, {}
    for item, take in candidates:
        source = take.source
        payload = source if source.events or not source.pool else pools.get(source.pool)
        if payload is None:
            skipped[take.guid] = "unresolved_pool"
            continue
        if source.pool:
            if source.pool not in pool_cache:
                pool_cache[source.pool] = payload.decode()
            decoded = pool_cache[source.pool]
        else:
            decoded = payload.decode()
        if not source.ppq:
            source.ppq = payload.ppq
        example, reason = describe(item, take, tempo, source, decoded)
        if reason:
            skipped[take.guid] = reason
        else:
            examples[take.guid] = example
    return guids, examples, skipped


def serialize(example, saved, fields):
    item, take = example.item, example.take
    fields = [
        *fields, ("track", item.track.guid),
        ("track_name", item.track.name or f"Track {item.track.number}"),
        ("take", take.guid),
    ]
    lines = ["gphil-quantize-example 1", *(f"{k}={plain(v)}" for k, v in fields)]
    lines.append("item %.9f %.9f %.9f %.9f" % example.bounds)
    lines.append("saved=" + saved)
    first, last = example.bounds[:2]
    if example.notes:
        first = min(first, example.notes[0][0])
        last = max(last, max(note[1] for note in example.notes))
    lines.extend("bar %.9f %.9f" % bar for bar in example.tempo.bars(first - 1, last + 1))
    lines.extend("note %.9f %.9f %.9f %.9f %d %d %d %d" % note for note in example.notes)
    return "\n".join(lines) + "\n"


def same_timing(raw, final, shift):
    """True when the notes keep their QN starts and ends once `shift` is undone."""
    if len(raw.notes) != len(final.notes):
        return False

    def key(notes, offset):
        return sorted((round(n[0] + offset, 3), n[4], n[5], n[0] + offset, n[1] + offset) for n in notes)

    for a, b in zip(key(raw.notes, shift), key(final.notes, 0)):
        if a[1:3] != b[1:3] or abs(a[3] - b[3]) > SAME_QN or abs(a[4] - b[4]) > SAME_QN:
            return False
    return True


def take_shift(raw, final):
    """QN to add to raw positions to line them up with the final project.

    The item's own move is tried against no move at all; the one that lines
    up more same-pitch notes wins, so a trimmed item edge is not mistaken for
    a timeline move."""
    moved = final.bounds[0] - raw.bounds[0]
    if abs(moved) < MOVE_MIN_QN:
        return 0.0
    raw_bars = [start for start, _ in raw.tempo.bars(raw.bounds[0] - 8, raw.bounds[0] + 8)]
    final_bars = [start for start, _ in final.tempo.bars(final.bounds[0] - 8, final.bounds[0] + 8)]
    timeline = min((f - r for f in final_bars for r in raw_bars), key=lambda d: abs(d - moved), default=None)
    if timeline is not None and abs(timeline - moved) < MOVE_MIN_QN:
        shift = round(timeline, 6)
    else:
        shift = round(moved / MOVE_STEP_QN) * MOVE_STEP_QN
    if shift and pair_stats(raw, final, shift)["raw_notes_matched"] > pair_stats(raw, final)["raw_notes_matched"]:
        return shift
    return 0.0


def pair_stats(raw, final, shift=0.0):
    by_pitch = defaultdict(list)
    for qn, _, _, _, pitch, *_ in final.notes:
        by_pitch[pitch].append(qn)
    for starts in by_pitch.values():
        starts.sort()
    shifts = []
    for qn, _, _, _, pitch, *_ in raw.notes:
        qn += shift
        starts = by_pitch.get(pitch)
        if starts:
            i = bisect_left(starts, qn)
            distance = min(abs(other - qn) for other in starts[max(0, i - 1):i + 1])
            if distance <= MATCH_QN:
                shifts.append(distance)
    rate = len(shifts) / len(raw.notes) if raw.notes else 0
    return {
        "raw_notes": len(raw.notes), "final_notes": len(final.notes),
        "raw_notes_matched": len(shifts), "match_rate": rate,
        "median_abs_shift_qn": median(shifts) if shifts else None,
        "rewritten": rate < REWRITE_RATE,
    }


def grid_check(example):
    near_grid = 0
    for note in example.notes:
        qn = note[0]
        bar_start, _ = example.tempo.bar(qn)
        phase = qn - bar_start
        error = min(abs(phase - round(phase * division) / division)
                    for division in (4, 6, 8))
        near_grid += error <= 0.0021
    return near_grid


def backup_stamp(path):
    match = STAMP.search(path.name)
    if match is None:
        raise ValueError(f"Missing backup timestamp in {path.name}")
    return datetime.strptime(match[1], "%Y-%m-%d_%H%M")


def utc_stamp(time):
    return time.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def write_json(path, value):
    with NamedTemporaryFile(
        mode="w", encoding="utf-8", prefix=f".{path.name}-", dir=path.parent, delete=False
    ) as stream:
        staged = Path(stream.name)
        try:
            json.dump(value, stream, indent=2)
            stream.write("\n")
            stream.close()
            staged.replace(path)
        finally:
            staged.unlink(missing_ok=True)


def extract(group, staging, backup_zone):
    final_path = Path(group["final_rpp"])
    contributors = group.get("backup_groups", [group["backup_name"]])
    backups = sorted(set(map(Path, group["backup_files"])), key=lambda p: (backup_stamp(p), p))
    final_guids, finals, final_skips = parse_project(final_path)
    final_saved = utc_stamp(datetime.fromtimestamp(final_path.stat().st_mtime, timezone.utc))
    (staging / "project.txt").write_text(
        f"name={plain(final_path.name)}\npath={plain(final_path)}\n"
        f"backup_groups={json.dumps(contributors, ensure_ascii=False)}\n", encoding="utf-8"
    )
    for sub in ("raw", "final"):
        (staging / sub).mkdir()
    pending = final_guids.copy()
    extra = set()
    identical = []
    moved_identical = 0
    skips = {}
    pairs = {}
    for path in backups:
        guids, raw, raw_skips = parse_project(path, pending & finals.keys())
        extra.update(guids - final_guids)
        first_matches = guids & pending
        pending.difference_update(first_matches)
        for guid in sorted(first_matches):
            if guid in final_skips or guid in raw_skips:
                skips[guid] = {
                    "backup": path.name, "raw_reason": raw_skips.get(guid),
                    "final_reason": final_skips.get(guid),
                }
                continue
            before, after = raw[guid], finals[guid]
            shift = take_shift(before, after)
            if same_timing(before, after, shift):
                identical.append(guid)
                if shift:
                    moved_identical += 1
                continue
            if not GUID.fullmatch(guid):
                raise ValueError(f"Invalid take GUID: {guid!r}")
            saved = utc_stamp(backup_stamp(path).replace(tzinfo=backup_zone))
            (staging / "raw" / (guid + ".txt")).write_text(
                serialize(before, saved, [("kind", "raw"), ("source", "backup"), ("backup", path.name),
                                          ("shift_qn", "%.9f" % shift)]),
                encoding="utf-8",
            )
            (staging / "final" / (guid + ".txt")).write_text(
                serialize(after, final_saved, [("kind", "final"), ("label", "final_project")]),
                encoding="utf-8",
            )
            pairs[guid] = {"backup": path.name, "track_name": after.item.track.name,
                           "shift_qn": shift, **pair_stats(before, after, shift),
                           "raw_near_grid": grid_check(before), "final_near_grid": grid_check(after)}
    return {
        "backup_name": group["backup_name"], "final_rpp": str(final_path),
        "backup_timezone": backup_zone.key, "backup_groups": contributors,
        "counts": {
            "backups": len(backups), "final_takes": len(final_guids),
            "matched": len(final_guids) - len(pending), "identical": len(identical), "emitted": len(pairs),
            "rewritten": sum(p["rewritten"] for p in pairs.values()),
            "moved_identical": moved_identical,
            "moved_pairs": sum(bool(p["shift_qn"]) for p in pairs.values()),
            "unmatched_final": len(pending), "backup_only": len(extra),
            "skipped_matched": len(skips),
            "emitted_final_notes": sum(p["final_notes"] for p in pairs.values()),
            "emitted_final_notes_near_grid": sum(grid_check(finals[g]) for g in pairs),
        },
        "match_window_qn": MATCH_QN, "rewrite_threshold": REWRITE_RATE,
        "identical_takes": identical, "unmatched_final_takes": sorted(pending),
        "final_skips": final_skips, "skipped_matches": skips, "pairs": pairs,
    }


def process_group(group, output, force, timezone_name):
    name = group["backup_name"]
    if not name.strip() or Path(name).name != name or name in {".", "..", "summary.json"}:
        raise ValueError(f"Invalid backup group name: {name!r}")
    if not group["backup_files"]:
        raise ValueError(f"No backups for {name}")
    directory = output / name
    directory.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(directory, os.O_RDONLY)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        index = directory / "index.json"
        if index.exists() and not force:
            saved = json.loads(index.read_text(encoding="utf-8"))
            if (saved.get("backup_groups") == group.get("backup_groups", [name])
                    and saved.get("final_rpp") == group["final_rpp"]
                    and saved.get("backup_timezone") == timezone_name):
                return saved
        with TemporaryDirectory(prefix=".extract-", dir=directory) as scratch:
            staging = Path(scratch)
            result = extract(group, staging, ZoneInfo(timezone_name))
            index.unlink(missing_ok=True)
            for sub in ("raw", "final", "project.txt"):
                target = directory / sub
                if target.is_dir():
                    shutil.rmtree(target)
                (staging / sub).replace(target)
            write_json(index, result)
    finally:
        os.close(descriptor)
    return result


def merge_manifest(groups):
    by_final = {}
    for group in groups:
        final = Path(group["final_rpp"]).resolve()
        merged = by_final.setdefault(final, {
            "backup_name": final.stem, "final_rpp": str(final),
            "backup_files": [], "backup_groups": [],
        })
        merged["backup_files"].extend(group["backup_files"])
        merged["backup_groups"].append(group["backup_name"])
    names = [group["backup_name"] for group in by_final.values()]
    if len(set(names)) != len(names):
        raise ValueError("Different final RPP paths have the same stem")
    for group in by_final.values():
        group["backup_groups"] = sorted(set(group["backup_groups"]))
    return list(by_final.values())


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    inputs = parser.add_mutually_exclusive_group(required=True)
    inputs.add_argument("--manifest", type=Path)
    inputs.add_argument("--backups", nargs="+", help="backup paths or quoted glob patterns")
    parser.add_argument("--final", type=Path)
    parser.add_argument("--backup-name", help="override the group name in direct mode")
    parser.add_argument("--output", type=Path, default=OUTPUT)
    parser.add_argument("--backup-timezone", default="America/New_York")
    parser.add_argument("--jobs", type=int, default=min(4, os.cpu_count() or 1))
    parser.add_argument("--force", action="store_true")
    args = parser.parse_args(argv)

    if args.jobs < 1:
        parser.error("--jobs must be positive")
    if args.manifest:
        if args.final or args.backup_name:
            parser.error("--final and --backup-name are for direct mode")
        try:
            groups = merge_manifest(json.loads(args.manifest.read_text(encoding="utf-8")))
        except ValueError as error:
            parser.error(str(error))
    else:
        if args.final is None:
            parser.error("--backups requires --final")
        backups = []
        for pattern in args.backups:
            matches = [pattern] if Path(pattern).is_file() else glob.glob(pattern)
            if not matches:
                parser.error(f"No backups match {pattern!r}")
            backups.extend(matches)
        first = Path(backups[0]).name
        match = STAMP.search(first)
        name = args.backup_name or (first[:match.start()] if match else args.final.stem)
        groups = [{"backup_name": name, "backup_files": backups, "final_rpp": str(args.final)}]

    args.output.mkdir(parents=True, exist_ok=True)
    jobs = [(group, args.output, args.force, args.backup_timezone) for group in groups]
    totals = defaultdict(int)
    summaries, errors = [], []
    if len(jobs) > 1 and args.jobs > 1:
        executor = ProcessPoolExecutor(max_workers=min(args.jobs, len(jobs)))
        submitted = {executor.submit(process_group, *job): job for job in jobs}
        results = ((submitted[future], future) for future in as_completed(submitted))
    else:
        executor = None
        results = ((job, None) for job in jobs)
    try:
        for job, future in results:
            name = job[0]["backup_name"]
            try:
                result = future.result() if future else process_group(*job)
            except (OSError, ValueError, KeyError) as error:
                errors.append({"backup_name": name, "error": str(error)})
                print(f"{name}: {error}", flush=True)
                continue
            counts = result["counts"]
            for key, value in counts.items():
                totals[key] += value
            summaries.append({"backup_name": name, **counts})
            print(f"{name}: {json.dumps(counts)}", flush=True)
    finally:
        if executor:
            executor.shutdown()
    if args.manifest:
        summaries.sort(key=lambda group: group["backup_name"])
        errors.sort(key=lambda group: group["backup_name"])
        summary = {"groups": summaries, "totals": dict(totals), "errors": errors}
        write_json(args.output / "summary.json", summary)
        print(json.dumps(summary["totals"]), flush=True)
    return int(bool(errors))


if __name__ == "__main__":
    raise SystemExit(main())
