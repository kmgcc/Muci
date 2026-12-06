#!/usr/bin/env python3
"""Resource counters for one process via proc_pid_rusage (rusage_info_v6).

    procstat.py snapshot <pid>                 # JSON counters now
    procstat.py watch <pid> <seconds> [step]   # delta over a window + peak footprint
    procstat.py probe <seconds> [interval] -- <cmd...>
        # run <cmd> repeatedly (e.g. a cheap automation call that hops to the
        # main actor) and report its latency distribution: a proxy for
        # main-thread responsiveness while something else is going on.

Counters: CPU time (user+system), energy (ri_energy_nj), package idle and
interrupt wakeups, disk bytes read/written, logical writes, physical
footprint (current, interval max, lifetime max). Same-user processes only.
"""

from __future__ import annotations

import ctypes
import ctypes.util
import json
import statistics
import subprocess
import sys
import time

_libc = ctypes.CDLL(ctypes.util.find_library("c"))

_FIELDS = (
    ["user_time", "system_time", "pkg_idle_wkups", "interrupt_wkups", "pageins", "wired_size",
     "resident_size", "phys_footprint", "proc_start_abstime", "proc_exit_abstime",
     "child_user_time", "child_system_time", "child_pkg_idle_wkups", "child_interrupt_wkups",
     "child_pageins", "child_elapsed_abstime",
     "diskio_bytesread", "diskio_byteswritten",
     "cpu_time_qos_default", "cpu_time_qos_maintenance", "cpu_time_qos_background",
     "cpu_time_qos_utility", "cpu_time_qos_legacy", "cpu_time_qos_user_initiated",
     "cpu_time_qos_user_interactive", "billed_system_time", "serviced_system_time",
     "logical_writes", "lifetime_max_phys_footprint", "instructions", "cycles", "billed_energy",
     "serviced_energy", "interval_max_phys_footprint", "runnable_time",
     "flags",
     "user_ptime", "system_ptime", "pinstructions", "pcycles", "energy_nj", "penergy_nj",
     "secure_time_in_system", "secure_ptime_in_system", "neural_footprint",
     "lifetime_max_neural_footprint", "interval_max_neural_footprint"]
)


class _RUsageV6(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in _FIELDS] + [
        ("reserved", ctypes.c_uint64 * 9)]


class _Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


_tb = _Timebase()
_libc.mach_timebase_info(ctypes.byref(_tb))
_RUSAGE_INFO_V6 = 6


def snapshot(pid: int) -> dict:
    info = _RUsageV6()
    if _libc.proc_pid_rusage(pid, _RUSAGE_INFO_V6, ctypes.byref(info)) != 0:
        raise OSError(ctypes.get_errno(), f"proc_pid_rusage({pid}) failed")
    to_ns = lambda ticks: ticks * _tb.numer / _tb.denom
    return {
        "t": time.time(),
        "cpu_s": (to_ns(info.user_time) + to_ns(info.system_time)) / 1e9,
        "energy_j": info.energy_nj / 1e9,
        "idle_wakeups": info.pkg_idle_wkups,
        "interrupt_wakeups": info.interrupt_wkups,
        "disk_read_mb": info.diskio_bytesread / 1e6,
        "disk_written_mb": info.diskio_byteswritten / 1e6,
        "logical_writes_mb": info.logical_writes / 1e6,
        "footprint_mb": info.phys_footprint / 1e6,
        "interval_max_footprint_mb": info.interval_max_phys_footprint / 1e6,
        "lifetime_max_footprint_mb": info.lifetime_max_phys_footprint / 1e6,
    }


class _BSDInfo(ctypes.Structure):
    # struct proc_bsdinfo (sys/proc_info.h)
    _fields_ = [("pbi_flags", ctypes.c_uint32), ("pbi_status", ctypes.c_uint32),
                ("pbi_xstatus", ctypes.c_uint32), ("pbi_pid", ctypes.c_uint32),
                ("pbi_ppid", ctypes.c_uint32), ("pbi_uid", ctypes.c_uint32),
                ("pbi_gid", ctypes.c_uint32), ("pbi_ruid", ctypes.c_uint32),
                ("pbi_rgid", ctypes.c_uint32), ("pbi_svuid", ctypes.c_uint32),
                ("pbi_svgid", ctypes.c_uint32), ("rfu_1", ctypes.c_uint32),
                ("pbi_comm", ctypes.c_char * 16), ("pbi_name", ctypes.c_char * 32),
                ("pbi_nfiles", ctypes.c_uint32), ("pbi_pgid", ctypes.c_uint32),
                ("pbi_pjobc", ctypes.c_uint32), ("e_tdev", ctypes.c_uint32),
                ("e_tpgid", ctypes.c_uint32), ("pbi_nice", ctypes.c_int32),
                ("pbi_start_tvsec", ctypes.c_uint64), ("pbi_start_tvusec", ctypes.c_uint64)]


def start_time(pid: int) -> float:
    """Wall-clock process start time with microsecond resolution."""
    info = _BSDInfo()
    size = _libc.proc_pidinfo(pid, 3, 0, ctypes.byref(info), ctypes.sizeof(info))  # PROC_PIDTBSDINFO
    if size != ctypes.sizeof(info):
        raise OSError(f"proc_pidinfo({pid}) failed")
    return info.pbi_start_tvsec + info.pbi_start_tvusec / 1e6


def delta(a: dict, b: dict) -> dict:
    seconds = b["t"] - a["t"]
    out = {"seconds": round(seconds, 2)}
    for key in ("cpu_s", "energy_j", "idle_wakeups", "interrupt_wakeups",
                "disk_read_mb", "disk_written_mb", "logical_writes_mb"):
        out[key] = round(b[key] - a[key], 3)
    out["cpu_avg_pct"] = round(100 * out["cpu_s"] / seconds, 2) if seconds else 0
    out["power_avg_mw"] = round(1000 * out["energy_j"] / seconds, 1) if seconds else 0
    out["wakeups_per_s"] = round((out["idle_wakeups"] + out["interrupt_wakeups"]) / seconds, 1) if seconds else 0
    out["footprint_end_mb"] = round(b["footprint_mb"], 1)
    out["lifetime_max_footprint_mb"] = round(b["lifetime_max_footprint_mb"], 1)
    return out


def watch(pid: int, seconds: float, step: float) -> dict:
    first = snapshot(pid)
    peak = first["footprint_mb"]
    end = first["t"] + seconds
    while time.time() < end:
        time.sleep(min(step, max(0.0, end - time.time())))
        peak = max(peak, snapshot(pid)["footprint_mb"])
    result = delta(first, snapshot(pid))
    result["window_peak_footprint_mb"] = round(peak, 1)
    return result


def probe(seconds: float, interval: float, cmd: list[str]) -> dict:
    latencies = []
    failures = 0
    end = time.time() + seconds
    while time.time() < end:
        start = time.perf_counter()
        ok = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
        elapsed = (time.perf_counter() - start) * 1000
        if ok:
            latencies.append(elapsed)
        else:
            failures += 1
        time.sleep(max(0.0, interval - elapsed / 1000))
    if not latencies:
        return {"samples": 0, "failures": failures}
    latencies.sort()
    pick = lambda q: round(latencies[min(len(latencies) - 1, int(q * len(latencies)))], 1)
    return {"samples": len(latencies), "failures": failures, "p50_ms": pick(0.5), "p90_ms": pick(0.9),
            "p99_ms": pick(0.99), "max_ms": round(latencies[-1], 1),
            "over_250ms": sum(1 for x in latencies if x > 250), "mean_ms": round(statistics.mean(latencies), 1)}


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[0] == "snapshot":
        print(json.dumps(snapshot(int(argv[1])), indent=2))
    elif len(argv) >= 3 and argv[0] == "watch":
        step = float(argv[3]) if len(argv) > 3 else 0.5
        print(json.dumps(watch(int(argv[1]), float(argv[2]), step), indent=2))
    elif len(argv) >= 4 and argv[0] == "probe" and "--" in argv:
        split = argv.index("--")
        head = argv[1:split]
        interval = float(head[1]) if len(head) > 1 else 0.25
        print(json.dumps(probe(float(head[0]), interval, argv[split + 1:]), indent=2))
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
