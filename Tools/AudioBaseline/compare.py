#!/usr/bin/env python3
"""Compares a recording of the audio baseline with earlier ones.

usage: compare.py BEFORE [BEFORE ...] AFTER

Every sample, meter value and warning must equal one of the earlier recordings.
Give several: the studio room does not sound the same after each launch. Items
that already differ between the earlier ones are named. Speed is only reported,
against the first: it is judged from recordings made one after the other.
"""
import array
import json
import math
import statistics
import sys
from pathlib import Path


def load(folder, name):
    path = folder / name
    return json.loads(path.read_text()) if path.exists() else None


def difference(before, after, name):
    first, second = before / f"{name}.f32", after / f"{name}.f32"
    if not first.exists() or not second.exists():
        return "samples not kept"
    a, b = array.array("f", first.read_bytes()), array.array("f", second.read_bytes())
    if len(a) != len(b):
        return f"{len(a)} and {len(b)} samples"
    gaps = [abs(x - y) for x, y in zip(a, b)]
    largest = max(gaps, default=0)
    if largest == 0:
        return "samples equal"
    return f"from sample {next(i for i, gap in enumerate(gaps) if gap)}, at most {20 * math.log10(largest):.1f} dBFS"


def items(folder, name):
    entries = load(folder, name)
    return None if entries is None else {entry.get("name") or entry["entry"]["name"]: entry for entry in entries}


def main():
    *earlier, after = map(Path, sys.argv[1:])
    before = earlier[0]
    failures, unsteady, compared = [], [], 0
    speed_only = not (after / "effects.json").exists() and (after / "speed.json").exists()
    for name in () if speed_only else ("effects.json", "changes.json", "decode.json", "loudness.json"):
        olds, new = [items(folder, name) for folder in earlier], items(after, name)
        if None in olds or new is None:
            failures.append(f"{name}: missing")
            continue
        known = set().union(*olds)
        failures += [f"{item}: only on one side" for item in sorted(known ^ new.keys())]
        for item in sorted(known & new.keys()):
            compared += 1
            choices = [old[item] for old in olds if item in old]
            if any(choice != choices[0] for choice in choices):
                unsteady.append(item)
            if new[item] not in choices:
                detail = "" if name == "loudness.json" else ": " + difference(before, after, item)
                failures.append(item + detail)
    print(f"{compared} compared, {len(failures)} different")
    print("\n".join(failures))
    if unsteady:
        print("Not the same in every earlier recording: " + ", ".join(unsteady))
    old, new = load(before, "speed.json"), load(after, "speed.json")
    if old and new:
        for unit in ("instructions", "cycles", "medianMicroseconds"):
            print(f"\n{unit + ' per block':32}{'before':>12}{'after':>12}{'change':>9}{'spread':>9}")
            for effect in dict.fromkeys(item["name"] for item in old):
                a = [item[unit] for item in old if item["name"] == effect]
                b = [item[unit] for item in new if item["name"] == effect]
                if not b:
                    continue
                first, second = statistics.median(a), statistics.median(b)
                spread = max((max(side) - min(side)) / statistics.median(side) for side in (a, b))
                print(f"{effect:32}{first:12.1f}{second:12.1f}{(second / first - 1) * 100:+8.1f}%{spread * 100:8.1f}%")
    sys.exit(bool(failures))


main()
