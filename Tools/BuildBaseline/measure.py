#!/usr/bin/env python3
"""Runs a build and records its time and the memory its largest compiler took.

usage: measure.py RESULTS.jsonl NAME DERIVED_DATA -- COMMAND ...

The memory is each process's own highest footprint as the system counts it,
swapped and compressed pages included. Compilers of other builds are told apart
by DERIVED_DATA and only counted as disturbance. The build is stopped when the disk runs
low, because swap shares it.
"""
import ctypes
import json
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

LOWEST_FREE_BYTES = 3 << 30


class Usage(ctypes.Structure):
    """rusage_info_v4; only the footprints are read."""
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [
        (name, ctypes.c_uint64) for name in (
            "user_time", "system_time", "pkg_idle_wkups", "interrupt_wkups", "pageins", "wired_size",
            "resident_size", "phys_footprint", "proc_start_abstime", "proc_exit_abstime", "child_user_time",
            "child_system_time", "child_pkg_idle_wkups", "child_interrupt_wkups", "child_pageins",
            "child_elapsed_abstime", "diskio_bytesread", "diskio_byteswritten", "cpu_time_qos_default",
            "cpu_time_qos_maintenance", "cpu_time_qos_background", "cpu_time_qos_utility", "cpu_time_qos_legacy",
            "cpu_time_qos_user_initiated", "cpu_time_qos_user_interactive", "billed_system_time",
            "serviced_system_time", "logical_writes", "lifetime_max_phys_footprint", "instructions", "cycles",
            "billed_energy", "serviced_energy", "interval_max_phys_footprint", "runnable_time")]


system = ctypes.CDLL("/usr/lib/libSystem.dylib")


def usage(pid):
    value = Usage()
    return value if system.proc_pid_rusage(pid, 4, ctypes.byref(value)) == 0 else None


def compilers(folder):
    """The running Swift compilers: process, module, and whether it is this build's."""
    rows = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout.splitlines()
    for row in rows:
        pid, command = row.split(None, 1)
        words = command.split()
        if not words[0].endswith("/swift-frontend"):
            continue
        module = words[words.index("-module-name") + 1] if "-module-name" in words[:-1] else "?"
        yield int(pid), module, folder in command


def swap_used():
    text = subprocess.run(["sysctl", "-n", "vm.swapusage"], capture_output=True, text=True).stdout
    return float(text.split("used = ")[1].split("M")[0])


def main():
    results, name, folder = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
    command = sys.argv[5:]
    swap_before = highest_swap = swap_used()
    lowest_disk = shutil.disk_usage(results.parent).free
    peaks, together, disturbed = {}, 0, 0
    started = time.monotonic()
    build = subprocess.Popen(command, start_new_session=True)
    stopped = None
    while build.poll() is None:
        now, others = 0, False
        for pid, module, ours in compilers(folder):
            others = others or not ours
            value = usage(pid) if ours else None
            if value:
                now += value.phys_footprint
                peaks[pid] = (max(value.lifetime_max_phys_footprint, peaks.get(pid, (0,))[0]), module)
        together = max(together, now)
        disturbed += others
        highest_swap = max(highest_swap, swap_used())
        lowest_disk = min(lowest_disk, shutil.disk_usage(results.parent).free)
        if lowest_disk < LOWEST_FREE_BYTES and not stopped:
            stopped = "disk"
            os.killpg(build.pid, signal.SIGTERM)
        time.sleep(1)
    seconds = time.monotonic() - started
    peak, module = max(peaks.values(), default=(0, ""))
    record = {
        "name": name, "seconds": round(seconds, 1), "exit": build.returncode, "stopped": stopped,
        "largestCompilerGiB": round(peak / 2**30, 2), "largestCompilerModule": module,
        "allCompilersGiB": round(together / 2**30, 2),
        "samplesWithOtherBuilds": disturbed, "swapBeforeMiB": swap_before, "highestSwapMiB": highest_swap, "lowestFreeDiskGiB": round(lowest_disk / 2**30, 1),
        "date": time.strftime("%Y-%m-%d %H:%M:%S"),
    }
    with results.open("a") as file:
        file.write(json.dumps(record) + "\n")
    print(json.dumps(record))
    sys.exit(build.returncode)


main()
