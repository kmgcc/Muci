# Library benchmark tools

Tools for measuring the library under load and for building test libraries.
They never touch the daily library: run them against the Muci Dev identity only.

| Tool | Purpose |
| --- | --- |
| `generate_synthetic_library.py` | Deterministic folder of short distinct MP3s with full ID3 tags, synced lyrics (USLT) and embedded covers; Artist/Album/NN Title.mp3 layout. `--tracks N --out DIR [--seed S]`. Needs ffmpeg. |
| `procstat.py` | Per-process counters from `proc_pid_rusage`: CPU time, energy, wakeups, disk bytes read/written, logical writes, footprint. `snapshot`, `watch <pid> <s>`, and `probe` (latency of a repeated cheap automation call as a main-thread responsiveness proxy). |
| `bench.py` | Runs the scenarios (import, switch, query, edit, cold start and others) in Muci Dev and records the results. See below. |
| `import_lab.py` | Builds songs of every kind and two empty libraries, one in place and one managed, for testing imports. `setup`, `open ref\|managed\|<name>`. |
| `muci-dev` | The automation CLI bound to the Muci Dev build of this worktree. Never starts an App and never talks to the daily one. |
| `repro/` | Small standalone programs that reproduce a single problem. |

Sizes with the default settings: about 70 KB per track (500 → 35 MB,
5,000 → 350 MB, 20,000 → 1.4 GB).

## Command-line driving and the memory guard

`bench.py` drives Muci Dev entirely through the automation CLI (`muci-dev`), never the UI. Build once with `scripts/build_and_run.sh --unattended`; afterwards `bench.py launch | quit | activate <libraryID>` start, stop and offline-switch the built bundle. `bench.py logs` reads App log text (public in these launches).

Every scenario runs under a watchdog (`bench.py guard <pid>`, started automatically) that SIGKILLs the App when its physical footprint passes 4 GB (`BENCH_MAX_FOOTPRINT_MB`) and writes `results/guard.log`. It watches `phys_footprint`, not RSS: the 2026-12-06 20k import grew to ~30 GB almost entirely in compressed memory and swap while RSS stayed under 100 MB. `repro/import-scan-url-growth.swift` reproduces that growth in isolation.
