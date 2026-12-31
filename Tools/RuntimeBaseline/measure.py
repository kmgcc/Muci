#!/usr/bin/env python3
"""Measures the launch time and memory of a test App.

usage: measure.py [--foreground] APP OUTPUT launch ROUNDS
       measure.py [--foreground] APP OUTPUT memory [IDLE_SECONDS] [PLAYING_SECONDS]

APP is a build with an identity of its own, `kmgccc.player.dev.<name>`, whose
library was made beforehand. Any other identity is refused, so the daily App and
its library are never opened. By default the App starts behind the other windows
(`open -g`); pass `--foreground` to activate its window on screen. Only the
process started here is ended.

Launch time runs from the creation of the process to its first main window on
screen; a launch during a build of another project is repeated. Memory is the
footprint shown by Activity Monitor.
"""
import ctypes
import json
import os
import plistlib
import signal
import statistics
import subprocess
import sys
import time
from pathlib import Path


class Usage(ctypes.Structure):
    """rusage_info_v4."""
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


class Rect(ctypes.Structure):
    _fields_ = [(name, ctypes.c_double) for name in ("x", "y", "width", "height")]


class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


system = ctypes.CDLL("/usr/lib/libSystem.dylib")
cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
system.mach_absolute_time.restype = ctypes.c_uint64
timebase = Timebase()
system.mach_timebase_info(ctypes.byref(timebase))
cg.CGWindowListCopyWindowInfo.restype = ctypes.c_void_p
cg.CGWindowListCopyWindowInfo.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
cg.CGRectMakeWithDictionaryRepresentation.argtypes = [ctypes.c_void_p, ctypes.POINTER(Rect)]
cf.CFArrayGetCount.argtypes = [ctypes.c_void_p]
cf.CFArrayGetCount.restype = ctypes.c_long
cf.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]
cf.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
cf.CFDictionaryGetValue.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
cf.CFDictionaryGetValue.restype = ctypes.c_void_p
cf.CFNumberGetValue.argtypes = [ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p]
cf.CFRelease.argtypes = [ctypes.c_void_p]


def key(name):
    return ctypes.c_void_p.in_dll(cg, name)


OWNER, LAYER, BOUNDS = key("kCGWindowOwnerPID"), key("kCGWindowLayer"), key("kCGWindowBounds")


def seconds(ticks):
    return ticks * timebase.numer / timebase.denom / 1e9


def usage(pid):
    value = Usage()
    return value if system.proc_pid_rusage(pid, 4, ctypes.byref(value)) == 0 else None


def number(window, name):
    value, found = ctypes.c_int64(0), cf.CFDictionaryGetValue(window, name)
    if found:
        cf.CFNumberGetValue(found, 4, ctypes.byref(value))
    return value.value


def windows():
    """Ordinary windows on screen, front to back: process and frame."""
    listed = cg.CGWindowListCopyWindowInfo(1 | 16, 0)
    try:
        for index in range(cf.CFArrayGetCount(listed)):
            window = cf.CFArrayGetValueAtIndex(listed, index)
            if number(window, LAYER) != 0:
                continue
            frame = Rect()
            cg.CGRectMakeWithDictionaryRepresentation(cf.CFDictionaryGetValue(window, BOUNDS), ctypes.byref(frame))
            yield number(window, OWNER), frame
    finally:
        cf.CFRelease(listed)


def main_window(pid):
    """The main window. Stage Manager shows one in the background as a small picture at the side."""
    return next((frame for owner, frame in windows() if owner == pid and frame.width >= 100 and frame.height >= 100), None)


def shown(pid):
    frame = main_window(pid)
    if not frame:
        return "not on screen"
    return ("window" if frame.width >= 600 else "side picture") + f" {frame.width:.0f}x{frame.height:.0f}"


def processes(name="kmgccc_player"):
    return [int(pid) for pid in subprocess.run(["pgrep", "-x", name], capture_output=True, text=True).stdout.split()]


def heavy_work():
    """A compiler, or a task of the machine's shared build queue where there is one."""
    queue = Path.home() / ".local/bin/agent-build"
    if processes("swift-frontend"):
        return True
    return queue.exists() and subprocess.run([str(queue), "--status"], capture_output=True, text=True).stdout.startswith("busy")


def ticks():
    """Busy and total processor time of the whole machine since it started."""
    values, count = (ctypes.c_uint32 * 4)(), ctypes.c_uint32(4)
    system.host_statistics(system.mach_host_self(), 3, values, ctypes.byref(count))
    return sum(values) - values[2], sum(values)


def busy_share(before):
    now = ticks()
    return round((now[0] - before[0]) / max(1, now[1] - before[1]), 2)


def wait_until_quiet(limit=10800):
    """No heavy work and a mostly idle processor for five seconds in a row."""
    deadline, calm = time.monotonic() + limit, 0
    while calm < 5:
        before = ticks()
        time.sleep(1)
        share = busy_share(before)
        calm = calm + 1 if share < .3 and not heavy_work() and not processes() else 0
        if time.monotonic() > deadline:
            sys.exit(f"not quiet: processor {share:.0%} busy")


class Running:
    def __init__(self, app, environment=(), foreground=False):
        binary = str(app / "Contents/MacOS/kmgccc_player")
        extra = [part for item in environment for part in ("--env", item)]
        flags = ["-n"] if foreground else ["-g", "-n"]
        subprocess.run(["open", *flags, *extra, str(app)], check=True)
        deadline = time.monotonic() + 20
        self.pid = None
        while not self.pid:
            for pid in processes():
                path = subprocess.run(["ps", "-ww", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout.strip()
                if path.startswith(binary):
                    self.pid = pid
            if time.monotonic() > deadline:
                sys.exit("the test App did not start")
        self.started = usage(self.pid).proc_start_abstime

    def age(self):
        return seconds(system.mach_absolute_time() - self.started)

    def wait_for_window(self):
        while not main_window(self.pid):
            if self.age() > 60:
                self.quit()
                sys.exit("no main window after 60 s")
            time.sleep(.004)
        return self.age()

    def quit(self):
        os.kill(self.pid, signal.SIGTERM)
        deadline = time.monotonic() + 15
        while usage(self.pid):
            if time.monotonic() > deadline:
                sys.exit(f"the test App {self.pid} did not quit")
            time.sleep(.1)


def mib(value):
    return round(value / 2**20, 1)


def launch(app, rounds, foreground=False):
    clean = 0
    while clean < rounds:
        wait_until_quiet()
        machine = ticks()
        running = Running(app, foreground=foreground)
        window = running.wait_for_window()
        at_window, share = usage(running.pid), busy_share(machine)
        builds = 0
        while running.age() < 10:
            builds += heavy_work()
            time.sleep(.5)
        value = usage(running.pid)
        yield {"kind": "launch", "foreground": foreground, "round": (clean := clean + (not builds)), "windowSeconds": round(window, 3), "machineBusyUntilWindow": share,
               "cpuSecondsAtWindow": round(seconds(at_window.user_time + at_window.system_time), 3),
               "cpuSecondsAt10s": round(seconds(value.user_time + value.system_time), 3),
               "instructionsAt10s": value.instructions, "peakMiB": mib(value.lifetime_max_phys_footprint),
               "at10sMiB": mib(value.phys_footprint), "samplesWithBuilds": builds, "shown": shown(running.pid)}
        running.quit()
        time.sleep(3)


def sample(running, length, phase):
    values, began = [], usage(running.pid)
    start = time.monotonic()
    builds = 0
    while time.monotonic() - start < length:
        values.append(usage(running.pid).phys_footprint)
        builds += heavy_work()
        time.sleep(2)
    ended, elapsed, last = usage(running.pid), time.monotonic() - start, values[len(values) // 2:]
    return {"kind": phase, "seconds": round(elapsed), "medianMiB": mib(statistics.median(last)), "lowestMiB": mib(min(last)),
            "highestMiB": mib(max(last)), "wholePhaseHighestMiB": mib(max(values)), "peakSinceLaunchMiB": mib(ended.lifetime_max_phys_footprint),
            "cpuPercent": round(100 * seconds(ended.user_time + ended.system_time - began.user_time - began.system_time) / elapsed, 1),
            "shown": shown(running.pid), "samplesWithBuilds": builds,
            "curveMiB": [mib(value) for value in values[::max(1, len(values) // 12)]]}


def control(app, identity, *arguments):
    environment = {**os.environ, "KMGCCC_AUTOMATION_SOCKET": str(Path.home() / "Library/Application Support" / identity / "Automation/automation.sock")}
    done = subprocess.run([str(app / "Contents/Resources/Tools/player-automation"), *arguments, "--json", "--no-launch"],
                          capture_output=True, text=True, env=environment)
    if done.returncode:
        raise RuntimeError(f"{' '.join(arguments)}: {done.stdout}{done.stderr}")
    return json.loads(done.stdout)


def memory(app, identity, idle, playing, foreground=False):
    songs = os.environ["PLAY_TRACKS"].split(",")
    wait_until_quiet()
    running = Running(app, foreground=foreground)
    try:
        running.wait_for_window()
        time.sleep(5)
        idle_rec = sample(running, idle, "idle")
        idle_rec["foreground"] = foreground
        yield idle_rec
        control(app, identity, "playback", "play", *songs)
        time.sleep(3)
        before = control(app, identity, "playback", "state")
        record = sample(running, playing, "playing")
        record["foreground"] = foreground
        record["states"] = [before, control(app, identity, "playback", "state")]
        yield record
        control(app, identity, "playback", "pause")
        paused_rec = sample(running, 60, "paused")
        paused_rec["foreground"] = foreground
        yield paused_rec
    finally:
        if usage(running.pid):
            running.quit()


def main():
    args = sys.argv[1:]
    foreground = "--foreground" in args
    args = [arg for arg in args if arg != "--foreground"]
    app, output, kind = Path(args[0]).resolve(), Path(args[1]), args[2]
    identity = plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"]
    if not identity.startswith("kmgccc.player.dev.") or identity.startswith("kmgccc.player.dev.sources"):
        sys.exit(f"refused: {identity} is not a test identity")
    if processes():
        sys.exit("refused: a Muci process is running")
    numbers = [int(value) for value in args[3:]]
    records = launch(app, *numbers, foreground=foreground) if kind == "launch" else memory(app, identity, *(numbers or [180, 240]), foreground=foreground)
    with output.open("a") as file:
        for record in records:
            record["date"] = time.strftime("%Y-%m-%d %H:%M:%S")
            file.write(json.dumps(record, ensure_ascii=False) + "\n")
            file.flush()
            print({name: value for name, value in record.items() if name != "states"}, flush=True)


main()
