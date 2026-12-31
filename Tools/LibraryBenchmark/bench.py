#!/usr/bin/env python3
"""Command-line baseline driver for Muci Dev (no UI automation).

Build once with `scripts/build_and_run.sh --unattended`; afterwards `bench.py
launch` / `quit` start and stop the built bundle with the same environment. Every scenario
prints one JSON object and appends it to results/<date>.jsonl next to this file.

    bench.py create <referenced|managed> <name>            create + activate a library
    bench.py import <path> [--label L]                      import a folder, wait, measure
    bench.py idle <seconds> [--label L]                     resource use while idle
    bench.py switch <libraryID> [--expect N] [--label L]    switch library, time until N tracks answer
    bench.py query [--label L]                              library.tracks: all, sorted, search
    bench.py edit [--label L]                               metadata.patch on one track
    bench.py external-add <srcFile> <destDir> [--label L]   copy a new file into a source, time until it appears
    bench.py coldstart [--expect N] [--label L]             quit + relaunch built bundle, time to N tracks + CPU settle
    bench.py activate <libraryID>                           offline switch: quit, set registry active library, launch
    bench.py guard <pid> [--limit-mb 4096]                  SIGKILL the App past a footprint limit (launch starts one)
    bench.py launch | quit                                  start (unattended + UI hooks) / stop Muci Dev, no rebuild
    bench.py ui <action> [--label L]                        DebugUIActions Darwin notification + probe
    bench.py logs [--last 5m] [--grep TEXT]                 App log text (public in unattended launches)

Main-thread responsiveness is approximated by `probe`: system.ping round trips
(handled on the MainActor) every 250 ms while the scenario runs.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
CLI = HERE / "muci-dev"
RESULTS = HERE / "results"
# Benchmark data lives beside the checkout, outside the repository.
BENCH_ROOT = Path(os.environ.get("BENCH_ROOT", str(ROOT.parent / "library-v2-bench")))
LIB_PARENT = BENCH_ROOT / "libraries"

sys.path.insert(0, str(HERE))
import procstat  # noqa: E402


# --- automation ---------------------------------------------------------------

def call(method: str, params: dict | None = None, timeout: int = 120) -> dict:
    cmd = [str(CLI), "automation", "call", method, "--json", "--timeout", str(timeout)]
    if params is not None:
        cmd += ["--params-json", json.dumps(params, ensure_ascii=False)]
    out = subprocess.run(cmd, capture_output=True, text=True)
    try:
        data = json.loads(out.stdout)
    except json.JSONDecodeError:
        raise RuntimeError(f"{method}: {out.stdout[:400]} {out.stderr[:400]}")
    if "error" in data and data["error"]:
        raise RuntimeError(f"{method}: {json.dumps(data['error'], ensure_ascii=False)[:600]}")
    return data.get("result", data)


def app_pid() -> int:
    for line in subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout.splitlines():
        pid, _, command = line.strip().partition(" ")
        if "Muci Dev.app/Contents/MacOS/kmgccc_player" in command:
            ensure_guard(int(pid))
            return int(pid)
    raise RuntimeError("Muci Dev is not running")


def ensure_guard(pid: int) -> None:
    """Every scenario runs under the footprint watchdog, however the App was
    started (bench.py launch, or scripts/build_and_run.sh --unattended)."""
    out = subprocess.run(["ps", "-axo", "command="], capture_output=True, text=True).stdout
    if f"bench.py guard {pid}" not in out:
        start_guard(pid)


def track_count() -> int:
    stats = call("library.stats")
    for key in ("trackCount", "tracks", "totalTracks"):
        if isinstance(stats.get(key), int):
            return stats[key]
    counts = stats.get("counts") or {}
    return int(counts.get("tracks", -1))


# --- measurement ----------------------------------------------------------------

class Probe(threading.Thread):
    def __init__(self, interval: float = 0.25):
        super().__init__(daemon=True)
        self.interval, self.samples, self.failures = interval, [], 0
        self._stop_event = threading.Event()

    def run(self):
        while not self._stop_event.is_set():
            start = time.perf_counter()
            ok = subprocess.run([str(CLI), "automation", "call", "system.ping", "--timeout", "30"],
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
            elapsed = (time.perf_counter() - start) * 1000
            if ok:
                self.samples.append(elapsed)
            else:
                self.failures += 1
            self._stop_event.wait(max(0.0, self.interval - elapsed / 1000))

    def stop(self) -> dict:
        self._stop_event.set()
        self.join(timeout=35)
        s = sorted(self.samples)
        if not s:
            return {"samples": 0, "failures": self.failures}
        pick = lambda q: round(s[min(len(s) - 1, int(q * len(s)))], 1)
        return {"samples": len(s), "failures": self.failures, "p50_ms": pick(.5), "p90_ms": pick(.9),
                "p99_ms": pick(.99), "max_ms": round(s[-1], 1),
                "over_250ms": sum(1 for x in s if x > 250), "over_1000ms": sum(1 for x in s if x > 1000)}


class Window:
    """procstat delta + peak footprint + probe over a block of work."""

    def __init__(self, pid: int, probe: bool = True):
        self.pid, self.use_probe = pid, probe

    def __enter__(self):
        self.first = procstat.snapshot(self.pid)
        self.peak = self.first["footprint_mb"]
        self._stop = threading.Event()
        self._sampler = threading.Thread(target=self._sample, daemon=True)
        self._sampler.start()
        self.probe = Probe() if self.use_probe else None
        if self.probe:
            self.probe.start()
        self.t0 = time.perf_counter()
        return self

    def _sample(self):
        while not self._stop.wait(0.5):
            try:
                self.peak = max(self.peak, procstat.snapshot(self.pid)["footprint_mb"])
            except OSError:
                return

    def __exit__(self, *exc):
        self.wall_s = round(time.perf_counter() - self.t0, 3)
        self._stop.set()
        self._sampler.join()
        self.resources = procstat.delta(self.first, procstat.snapshot(self.pid))
        self.resources["window_peak_footprint_mb"] = round(self.peak, 1)
        self.responsiveness = self.probe.stop() if self.probe else None
        return False

    def report(self) -> dict:
        out = {"wall_s": self.wall_s, "resources": self.resources}
        if self.responsiveness is not None:
            out["main_thread_probe"] = self.responsiveness
        return out


def emit(scenario: str, label: str | None, data: dict):
    record = {"scenario": scenario, "label": label, "at": dt.datetime.now().isoformat(timespec="seconds"), **data}
    RESULTS.mkdir(exist_ok=True)
    with open(RESULTS / f"{dt.date.today().isoformat()}.jsonl", "a") as f:
        f.write(json.dumps(record, ensure_ascii=False) + "\n")
    print(json.dumps(record, ensure_ascii=False, indent=1))


# --- scenarios ------------------------------------------------------------------

def wait_import(pid: int, expected_tracks: int, t0: float, settle_cpu_pct: float = 8.0,
                settle_seconds: float = 10.0, limit_s: float = 3600) -> dict:
    """Polls library.stats instead of jobs.wait: a finished large import's job
    payload (per-file mappings) exceeds the 1 MiB automation frame limit."""
    visible_at, settled_at = None, None
    last = procstat.snapshot(pid)
    quiet_since = None
    count, last_stats = -1, 0.0
    # Each library.stats costs ~0.27 ms of main-thread work per track today.
    stats_every_s = max(1.0, expected_tracks / 1000)
    while time.perf_counter() - t0 < limit_s:
        time.sleep(1.0)
        if visible_at is None and time.perf_counter() - last_stats >= stats_every_s:
            last_stats = time.perf_counter()
            # library.stats projects every track (artwork file checks, lyrics
            # format sniffing): stop asking once the count is reached so the
            # settle measurement is not our own load.
            try:
                count = track_count()
            except RuntimeError:
                count = -1  # main thread busy; try again
        now = procstat.snapshot(pid)
        cpu_pct = 100 * (now["cpu_s"] - last["cpu_s"]) / max(1e-3, now["t"] - last["t"])
        last = now
        if visible_at is None and count >= expected_tracks:
            visible_at = round(time.perf_counter() - t0, 1)
        if visible_at is not None:
            if cpu_pct < settle_cpu_pct:
                quiet_since = quiet_since or time.perf_counter()
                if time.perf_counter() - quiet_since >= settle_seconds:
                    settled_at = round(quiet_since - t0, 1)
                    break
            else:
                quiet_since = None
        print(f"  t={time.perf_counter() - t0:6.0f}s tracks={count} cpu={cpu_pct:5.1f}%", file=sys.stderr, flush=True)
    return {"tracks_visible_s": visible_at, "cpu_settled_s": settled_at, "tracks_after": track_count(),
            "note": "settle = CPU < %.0f%% for %.0f s; stats polling stops once tracks are visible"
                    % (settle_cpu_pct, settle_seconds)}


def cmd_create(a):
    with Window(app_pid(), probe=False) as w:
        r = call("library.create", {"mode": a.mode, "displayName": a.name,
                                    "parentPath": str(LIB_PARENT), "confirm": True})
    emit("create", a.label, {"libraryID": r.get("libraryID"), "path": r.get("path"), **w.report()})


def cmd_import(a):
    pid = app_pid()
    audio = sum(1 for p in Path(a.path).rglob("*.mp3"))
    before = track_count()
    with Window(pid) as w:
        t0 = time.perf_counter()
        r = call("library.import", {"filePaths": [a.path], "enrichmentPolicy": "migration"})
        progress = wait_import(pid, before + audio, t0)
    emit("import", a.label, {"path": a.path, "files": audio, "jobID": r["job"]["id"], **progress, **w.report()})


def cmd_idle(a):
    with Window(app_pid(), probe=False) as w:
        time.sleep(a.seconds)
    emit("idle", a.label, w.report())


def wait_tracks(expect: int | None, t0: float, limit_s: float = 300) -> tuple[float | None, int]:
    """Seconds until library.stats answers with `expect` tracks (or, without an
    expectation, the same non-zero count twice 1 s apart)."""
    last = None
    while time.perf_counter() - t0 < limit_s:
        try:
            count = track_count()
        except RuntimeError:
            count = None
        if count is not None:
            if expect is not None and count == expect:
                return round(time.perf_counter() - t0, 2), count
            if expect is None and count and count == last:
                return round(time.perf_counter() - t0 - 1.0, 2), count
            last = count
        time.sleep(0.1 if expect is not None else 1.0)
    return None, last or -1


def cmd_switch(a):
    pid = app_pid()
    with Window(pid) as w:
        t0 = time.perf_counter()
        r = call("library.switch", {"libraryID": a.library, "confirm": True})
        returned = round(time.perf_counter() - t0, 2)
        loaded, count = wait_tracks(a.expect, t0)
    emit("switch", a.label, {"libraryID": a.library, "call_returned_s": returned, "tracks_ready_s": loaded,
                             "tracks": count, **w.report()})


def timed(fn):
    t = time.perf_counter()
    result = fn()
    return round((time.perf_counter() - t) * 1000, 1), result


def cmd_query(a):
    pid = app_pid()
    out = {}
    with Window(pid) as w:
        out["all_first_page_ms"], _ = timed(lambda: call("library.tracks", {"limit": 100}))
        out["sorted_title_ms"], _ = timed(lambda: call("library.tracks", {"limit": 100, "sort": [{"field": "title", "direction": "asc"}]}))
        out["sorted_added_ms"], _ = timed(lambda: call("library.tracks", {"limit": 100, "sort": [{"field": "addedAt", "direction": "desc"}]}))
        for q in ("夜空", "Midnight", "君の", "ech", "Luna Hart", "风吹过"):
            ms, r = timed(lambda q=q: call("library.tracks", {"query": q, "limit": 50}))
            out[f"search[{q}]_ms"] = ms
            out[f"search[{q}]_hits"] = r.get("total", len(r.get("tracks", [])))
    emit("query", a.label, {"timings": out, **w.report()})


def cmd_edit(a):
    pid = app_pid()
    tracks = call("library.tracks", {"limit": 1}).get("tracks") or []
    if not tracks:
        raise SystemExit("no tracks")
    track = tracks[0]
    new_title = f"{track.get('title', 'Track')} ·bench {int(time.time())}"
    with Window(pid) as w:
        ms, r = timed(lambda: call("metadata.patch", {"trackID": track["id"], "patch": {"title": new_title},
                                                      "confirm": True}))
        time.sleep(5)  # let follow-up writes (index, caches) land inside the window
    emit("edit", a.label, {"trackID": track["id"], "patch_ms": ms, "result": {k: v for k, v in r.items() if not isinstance(v, (list, dict))}, **w.report()})


def cmd_external_add(a):
    pid = app_pid()
    before = track_count()
    dest = Path(a.dest) / f"bench-added-{int(time.time())}.mp3"
    with Window(pid) as w:
        t0 = time.perf_counter()
        subprocess.run(["cp", a.src, str(dest)], check=True)
        appeared = None
        while time.perf_counter() - t0 < 120:
            if track_count() > before:
                appeared = round(time.perf_counter() - t0, 2)
                break
            time.sleep(0.5)
        time.sleep(5)
    emit("external-add", a.label, {"file": str(dest), "appeared_after_s": appeared, **w.report()})


APP = ROOT / "build/DerivedData-dev/Build/Products" / os.environ.get("CONFIGURATION", "Release") / "Muci Dev.app"
LAUNCH_ENV = {"KMGCCC_LOG_LEVEL": "info", "KMGCCC_AUTOMATION_UNATTENDED": "1", "KMGCCC_DEBUG_UI_HOOKS": "1", "KMGCCC_LOG_PUBLIC": "1",
              # Paths the `library.import` UI hook imports, one a line.
              "KMGCCC_DEBUG_IMPORT_LIST": "/tmp/muci-dev-import.txt"}


def dev_pids() -> list[int]:
    out = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    return [int(l.split()[0]) for l in out.splitlines() if "Muci Dev.app/Contents/MacOS/kmgccc_player" in l]


def quit_app(timeout_s: float = 30) -> None:
    pids = dev_pids()
    if not pids:
        return
    subprocess.run(["osascript", "-e", 'tell application id "kmgccc.player.dev" to quit'],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    end = time.time() + timeout_s
    while time.time() < end and dev_pids():
        time.sleep(0.2)
    if dev_pids():
        raise RuntimeError(f"Muci Dev did not quit within {timeout_s}s: {dev_pids()}")


MAX_FOOTPRINT_MB = float(os.environ.get("BENCH_MAX_FOOTPRINT_MB", "4096"))
GUARD_LOG = RESULTS / "guard.log"


def guard(pid: int, limit_mb: float = MAX_FOOTPRINT_MB) -> None:
    """Kill Muci Dev (SIGKILL) once its physical footprint passes the limit.

    On 2026-12-06 a 20k-file referenced import grew to ~30 GB (autoreleased
    URLs in the quadratic import scan) and dragged macOS into swap; resident
    size stayed small because the growth was compressed / swapped, so this
    watches phys_footprint, not RSS. Runs until the App exits."""
    import signal
    peak = 0.0
    while True:
        try:
            mb = procstat.snapshot(pid)["footprint_mb"]
        except OSError:
            return  # App gone
        peak = max(peak, mb)
        if mb > limit_mb:
            os.kill(pid, signal.SIGKILL)
            RESULTS.mkdir(exist_ok=True)
            line = (f"{dt.datetime.now().isoformat(timespec='seconds')} killed pid {pid}: "
                    f"footprint {mb:.0f} MB > limit {limit_mb:.0f} MB\n")
            with open(GUARD_LOG, "a") as f:
                f.write(line)
            print(line.strip(), file=sys.stderr, flush=True)
            return
        time.sleep(0.5)


def start_guard(pid: int) -> None:
    """Detached watchdog process that outlives this bench.py invocation."""
    subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "guard", str(pid)],
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True)


def cmd_guard(a):
    guard(int(a.pid), a.limit_mb)


def launch_app() -> int:
    """Opens the already-built Muci Dev bundle directly (no rebuild, and no
    build_and_run preflight, which would also stop the daily Muci)."""
    if dev_pids():
        raise RuntimeError("Muci Dev is already running")
    if not APP.exists():
        raise RuntimeError(f"{APP} not built; run scripts/build_and_run.sh --unattended once")
    args = ["/usr/bin/open", "-g", "-n"]  # stay behind the user's windows
    for k, v in LAUNCH_ENV.items():
        args += ["--env", f"{k}={v}"]
    subprocess.run(args + [str(APP)], check=True)
    for _ in range(100):
        if dev_pids():
            pid = dev_pids()[0]
            start_guard(pid)
            return pid
        time.sleep(0.05)
    raise RuntimeError("Muci Dev did not start")


REGISTRY = Path.home() / "Library/Application Support/kmgccc.player.dev/LibraryRegistry.json"


def cmd_activate(a):
    """Offline switch: quit, point the dev registry's activeLibraryID at the
    library, relaunch. Avoids library.switch, which waits for the outgoing
    library's (uncancellable) source scan and is cancelled when the 120 s
    automation request times out."""
    quit_app()
    registry = json.loads(REGISTRY.read_text())
    ids = [lib.get("id") for lib in registry.get("libraries", [])]
    if a.library not in ids:
        raise SystemExit(f"{a.library} is not in {REGISTRY}: {ids}")
    registry["activeLibraryID"] = a.library
    tmp = REGISTRY.with_suffix(".json.bench-tmp")
    tmp.write_text(json.dumps(registry, ensure_ascii=False, indent=2))
    os.replace(tmp, REGISTRY)
    cmd_launch(a)


def cmd_quit(a):
    quit_app()
    print("quit")


def cmd_launch(a):
    pid = launch_app()
    started = procstat.start_time(pid)
    while time.time() - started < 60:
        if subprocess.run([str(CLI), "automation", "call", "system.ping", "--timeout", "5"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
            print(f"Muci Dev pid {pid}, automation ready after {time.time() - started:.2f}s")
            return
        time.sleep(0.1)
    raise SystemExit("automation did not come up within 60s")


def cmd_coldstart(a):
    expect = a.expect if a.expect is not None else track_count()
    quit_app()
    time.sleep(2)
    pid = launch_app()
    started = procstat.start_time(pid)
    first_ping = None
    while time.time() - started < 60:
        if subprocess.run([str(CLI), "automation", "call", "system.ping", "--timeout", "5"],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
            first_ping = round(time.time() - started, 2)
            break
        time.sleep(0.05)
    loaded = None
    while time.time() - started < 300:
        try:
            if track_count() == expect:
                loaded = round(time.time() - started, 2)
                break
        except RuntimeError:
            pass
        time.sleep(0.1)
    # Launch work continues after the first answer (artwork, search, sync):
    # sample until CPU settles to see the whole launch cost.
    settle_from, last = None, procstat.snapshot(pid)
    while time.time() - started < 300:
        time.sleep(1)
        now = procstat.snapshot(pid)
        pct = 100 * (now["cpu_s"] - last["cpu_s"]) / (now["t"] - last["t"])
        last = now
        if pct < 5:
            settle_from = settle_from or now["t"] - 1
            if now["t"] - settle_from >= 5:
                break
        else:
            settle_from = None
    snap = procstat.snapshot(pid)
    emit("coldstart", a.label, {"tracks": expect, "automation_ready_s": first_ping, "tracks_ready_s": loaded,
                                "cpu_settled_s": round(settle_from - started, 1) if settle_from else None,
                                "cpu_s_until_settled": round(snap["cpu_s"], 2),
                                "disk_read_mb": round(snap["disk_read_mb"], 1),
                                "disk_written_mb": round(snap["disk_written_mb"], 2),
                                "footprint_settled_mb": round(snap["footprint_mb"], 1),
                                "lifetime_max_footprint_mb": round(snap["lifetime_max_footprint_mb"], 1)})


def cmd_logs(a):
    """App log text (needs KMGCCC_LOG_PUBLIC=1, set by launch / --unattended)."""
    args = ["/usr/bin/log", "show", "--style", "compact", "--info", "--last", a.last,
            "--predicate", 'subsystem == "kmg.myplayer2"']
    out = subprocess.run(args, capture_output=True, text=True).stdout.splitlines()[1:]
    pattern = a.grep.lower() if a.grep else None
    for line in out:
        if pattern and pattern not in line.lower():
            continue
        print(line)


def cmd_ui(a):
    with Window(app_pid()) as w:
        subprocess.run(["notifyutil", "-p", f"kmgccc.player.debug.{a.action}"], check=True)
        time.sleep(a.settle)
    emit("ui", a.label, {"action": a.action, **w.report()})


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    def add(name, fn, *args):
        sp = sub.add_parser(name)
        for arg in args:
            sp.add_argument(*arg[0], **arg[1])
        sp.add_argument("--label")
        sp.set_defaults(fn=fn)
    add("create", cmd_create, (("mode",), {"choices": ["referenced", "managed"]}), (("name",), {}))
    add("import", cmd_import, (("path",), {}))
    add("idle", cmd_idle, (("seconds",), {"type": float}))
    add("switch", cmd_switch, (("library",), {}), (("--expect",), {"type": int}))
    add("query", cmd_query)
    add("edit", cmd_edit)
    add("external-add", cmd_external_add, (("src",), {}), (("dest",), {}))
    add("coldstart", cmd_coldstart, (("--expect",), {"type": int}))
    add("launch", cmd_launch)
    add("guard", cmd_guard, (("pid",), {}), (("--limit-mb",), {"type": float, "default": MAX_FOOTPRINT_MB}))
    add("activate", cmd_activate, (("library",), {}))
    add("logs", cmd_logs, (("--last",), {"default": "5m"}), (("--grep",), {}))
    add("quit", cmd_quit)
    add("ui", cmd_ui, (("action",), {}), (("--settle",), {"type": float, "default": 3.0}))
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
