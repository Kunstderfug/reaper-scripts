#!/usr/bin/env python3
"""Fit smart quantize settings to the user's own quantizing.

Splits the example projects into training and test pieces (projects that share
takes always land on the same side), tunes one setting at a time on the
training pieces only, then scores defaults and the fitted settings once on the
test pieces. Scoring runs tools/smart_quantize_eval.lua in parallel.

Usage: python3 tools/smart_quantize_fit.py [--examples DIR] [--out DIR] [--jobs N]
"""
import argparse
import hashlib
import json
import os
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
EVAL = ROOT / "tools" / "smart_quantize_eval.lua"
EXAMPLES = Path("/Volumes/DEV/gphil-quantize-examples/backups")
MIN_BEST = "0.6"
TEST_SHARE = 1 / 3
MIN_GAIN = 5  # notes: smaller training gains are not worth a change

# Settings tuned, with the defaults in lib/smart_quantize.lua.
DEFAULTS = {
    "dev_sigma": 0.1, "drift_sigma": 0.025, "drift_growth": 0.004,
    "chord_spread": 0.012, "chord_sigma": 0.018, "chord_cost": 1.0,
    "position_weight": 0.6, "change_cost": 0.5, "related_change_cost": 0.2,
    "spacing_cost": 0.8, "even_cost": 5.0, "even_tolerance": 0.35,
    "resync_cost": 2.0, "resync_beat_cost": 0.5, "resync_sigma": 0.04,
    "start_sigma": 0.05, "sub3": 0.5, "sub4": 0.2, "sub6": 0.8, "sub8": 0.8,
}
PASSES = [[0.35, 0.5, 0.7, 1.4, 2.0, 2.8], [0.8, 1.25], [0.9, 1.1]]


def score(settings, only, tmp):
    args = ["lua", str(EVAL), str(EXAMPLES), "-"]
    args += [f"{k}={v:.6g}" for k, v in sorted(settings.items())]
    env = dict(os.environ, SQ_JSON="1", SQ_MIN_BEST=MIN_BEST, SQ_ONLY=str(only), TMPDIR=str(tmp))
    out = subprocess.run(args, cwd=ROOT, env=env, capture_output=True, text=True, check=True).stdout
    return json.loads(out)


def passes_tests(settings, tmp):
    """The musical cases in tests/smart_quantize.lua (rushed scales, mixed
    rhythms, chords...) must still pass; real takes rarely contain them."""
    env = dict(os.environ, SQ_TEST_SETTINGS=" ".join(f"{k}={v:.6g}" for k, v in settings.items()),
               TMPDIR=str(tmp))
    return subprocess.run(["lua", "tests/smart_quantize.lua"], cwd=ROOT, env=env,
                          capture_output=True).returncode == 0


def totals(counts):
    t = [0, 0, 0, 0]
    for row in counts.values():
        t = [a + b for a, b in zip(t, row)]
    return {"notes": t[0], "agree": t[1], "moved": t[2], "moved_agree": t[3]}


def split_projects(examples, counts):
    """Projects sharing any take go together; about a third of notes go to test."""
    parent = {}

    def find(x):
        while parent.setdefault(x, x) != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    owner = {}
    for path in examples.glob("*/raw/*.txt"):
        project, take = path.parts[-3], path.stem
        find(project)
        if take in owner:
            parent[find(project)] = find(owner[take])
        owner[take] = project
    groups = {}
    for project in counts:
        groups.setdefault(find(project), []).append(project)
    order = sorted(groups, key=lambda g: hashlib.md5(g.encode()).hexdigest())
    total = sum(row[0] for row in counts.values())
    train, test, test_notes = [], [], 0
    for g in order:
        notes = sum(counts[p][0] for p in groups[g])
        if test_notes + notes <= TEST_SHARE * total * 1.05:
            test += groups[g]
            test_notes += notes
        else:
            train += groups[g]
    return sorted(train), sorted(test)


def main():
    global EXAMPLES
    parser = argparse.ArgumentParser()
    parser.add_argument("--examples", type=Path, default=EXAMPLES)
    parser.add_argument("--out", type=Path,
                        default=Path("/Volumes/DEV/gphil-quantize-examples/reports/fit-" + time.strftime("%Y-%m-%d")))
    parser.add_argument("--jobs", type=int, default=6)
    args = parser.parse_args()
    EXAMPLES = args.examples
    out = args.out
    out.mkdir(parents=True, exist_ok=True)
    tmp = out / "tmp"
    tmp.mkdir(exist_ok=True)
    log_file = open(out / "log.txt", "a")

    def log(text):
        line = time.strftime("%H:%M:%S ") + text
        print(line, flush=True)
        log_file.write(line + "\n")
        log_file.flush()

    everything = out / "all.txt"
    everything.write_text("\n".join(sorted(p.name for p in EXAMPLES.iterdir() if p.is_dir())) + "\n")
    base = score({}, everything, tmp)
    train, test = split_projects(EXAMPLES, base)
    (out / "train.txt").write_text("\n".join(train) + "\n")
    (out / "test.txt").write_text("\n".join(test) + "\n")
    train_t = totals({p: base[p] for p in train})
    test_t = totals({p: base[p] for p in test})
    log(f"train: {len(train)} projects, {train_t['notes']} notes; test: {len(test)} projects, {test_t['notes']} notes")
    log(f"defaults on train: {train_t['agree']}/{train_t['notes']}, moved {train_t['moved_agree']}/{train_t['moved']}")

    current = dict(DEFAULTS)
    best = train_t["agree"]
    pool = ThreadPoolExecutor(args.jobs)
    for multipliers in PASSES:
        for _ in range(2):  # each step size at most twice; stop when it no longer helps
            changed = False
            for key in DEFAULTS:
                candidates = [dict(current, **{key: current[key] * m}) for m in multipliers]
                def trial(s):
                    if not passes_tests(s, tmp):
                        return {"agree": -1, "moved_agree": 0, "moved": 0, "fails": True}
                    return totals(score(s, out / "train.txt", tmp))
                results = list(pool.map(trial, candidates))
                failed = [f"{c[key]:.6g}" for c, r in zip(candidates, results) if r.get("fails")]
                if failed:
                    log(f"{key}: breaks musical cases at {', '.join(failed)}")
                top = max(range(len(results)), key=lambda i: results[i]["agree"])
                gain = results[top]["agree"] - best
                if gain >= MIN_GAIN:
                    log(f"{key}: {current[key]:.6g} -> {candidates[top][key]:.6g} (+{gain} notes,"
                        f" moved {results[top]['moved_agree']}/{results[top]['moved']})")
                    current = candidates[top]
                    best = results[top]["agree"]
                    changed = True
                else:
                    log(f"{key}: keep {current[key]:.6g} (best change {gain:+d})")
            if not changed:
                break

    fitted = {k: v for k, v in current.items() if abs(v - DEFAULTS[k]) > 1e-12}
    assert passes_tests(fitted, tmp), "fitted settings must pass the musical cases"
    (out / "settings.json").write_text(json.dumps(fitted, indent=2) + "\n")
    log("fitted changes: " + json.dumps(fitted))
    for name, settings in (("defaults", {}), ("fitted", fitted)):
        t = totals(score(settings, out / "test.txt", tmp))
        log(f"TEST {name}: all {t['agree']}/{t['notes']} = {100 * t['agree'] / t['notes']:.2f}%,"
            f" moved {t['moved_agree']}/{t['moved']} = {100 * t['moved_agree'] / t['moved']:.2f}%")
        report = out / f"test-{name}.md"
        env = dict(os.environ, SQ_MIN_BEST=MIN_BEST, SQ_ONLY=str(out / "test.txt"), TMPDIR=str(tmp))
        subprocess.run(["lua", str(EVAL), str(EXAMPLES), str(report)]
                       + [f"{k}={v:.6g}" for k, v in sorted(settings.items())],
                       cwd=ROOT, env=env, capture_output=True, check=True)
    os.rmdir(tmp) if not any(tmp.iterdir()) else None
    return 0


if __name__ == "__main__":
    sys.exit(main())
