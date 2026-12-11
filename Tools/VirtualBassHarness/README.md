# Virtual bass measurement harness

Offline harness for the two production virtual-bass kernels
(`DSPClassicBassKernel`, `DSPHybridBassKernel`). It compiles the real kernel
sources with `swiftc`, renders deterministic signals, and writes
`metrics.csv` plus loudness-matched WAVs. Nothing starts the app or touches
the library.

```bash
./Tools/VirtualBassHarness/run.sh                      # build/dsp-metrics/run
./Tools/VirtualBassHarness/run.sh build/dsp-metrics/after
```

The harness stubs the five non-bass kernels in `Stubs.swift` so it only pays
for the code it exercises. Baselines can be rebuilt the same way from any
revision by checking out the three kernel files into a scratch directory and
passing them to `swiftc` before the current ones.

## What is measured

- **Dry/wet alignment**: a 50 Hz note with an 8 ms attack; the onset lag of
  the harmonic band against the dry path, and the steady-state phase lag of
  the dominant harmonic. The wet path is isolated by subtracting the
  zero-intensity render after pulling the output back by `latencyFrames`,
  exactly as the renderer's lookahead does.
- **Intermodulation**: 45 + 60 Hz, each at −12 dBFS; levels at 15, 30, 75,
  90, 105, 120, 135, 150, 165 and 180 Hz relative to the input tone.
- **Harmonics and THD**: 40/50/60 Hz at −30, −20, −10, −6 and −1 dBFS.
- **Alias band**: 8–16 kHz and 16–20 kHz windowed band level against the
  fundamental; for the drum and the music excerpt, against the input band.
- **Level tracking**: output RMS minus input RMS over −30…−6 dBFS.
- **Peak**: output sample peak, and the kernel's declared static reserve.
- **Loudness-matched WAVs**: dry / classic / hybrid at −18 dBFS RMS, peak
  limited to −1 dBFS.

## Baseline vs reworked kernels (48 kHz, speakers default, intensity 50%)

Alignment after compensation (positive = harmonics still late):

| Kernel | 40 Hz | 50 Hz | 60 Hz | 80 Hz | declared |
| --- | --- | --- | --- | --- | --- |
| classic before | 24.4 ms | 23.1 ms | 21.3 ms | 15.1 ms | 0 |
| classic after | −2.9 ms | +1.3 ms | +0.1 ms | −4.4 ms | 942 frames |
| hybrid before | 42.5 ms | 37.7 ms | 33.4 ms | 19.5 ms | 0 |
| hybrid after | −4.5 ms | +1.7 ms | −0.3 ms | −7.3 ms | 1174 frames |

45 + 60 Hz intermodulation (dBc re one input tone):

| Kernel | 105 Hz sum | 15 Hz diff | 30 Hz | 75 Hz | H3 135 Hz | wet RMS |
| --- | --- | --- | --- | --- | --- | --- |
| classic before | −5.1 | −93.6 | −85.1 | −85.8 | −33.1 | −17.9 |
| classic after | −199.9 | −171.4 | −73.8 | −80.9 | −21.8 | −19.8 |
| hybrid before | −4.2 | −61.8 | −38.2 | −16.4 | −26.6 | −16.9 |
| hybrid after | −72.5 | −95.5 | −30.6 | −8.8 | −19.2 | −17.5 |

50 Hz at −10 dBFS:

| Kernel | output peak | H2 | H3 | THD | 8–16 kHz | wet RMS |
| --- | --- | --- | --- | --- | --- | --- |
| classic before | −13.31 | −4.8 | −17.0 | −4.58 | −212 | −17.6 |
| classic after | −13.42 | −192.8 | −5.7 | −5.71 | −215 | −18.7 |
| hybrid before | −9.90 | −3.2 | −12.7 | −2.72 | −165 | −15.7 |
| hybrid after | −9.18 | −127.9 | −1.1 | −1.14 | −166 | −14.3 |

Level tracking (output RMS minus input RMS, −30…−6 dBFS) is 0.00 dB/dB for
both kernels before and after. The 40 Hz drum adds +1.2 dB (classic) and
+2.0 dB (hybrid) of 8–16 kHz energy over the input's own band level; the
15.5% alias figures reported for pure tones are 165–220 dB below the
fundamental.

## Findings

- **The sum tone was the even-order term.** The classic kernel's `u²` weight
  and the hybrid's `0.42·u²` triode term both put `f1+f2` in the middle of
  the harmonic band. Restricting both generators to odd orders removes it by
  construction (−5 dBc → −200 dBc and −72 dBc). The price is that the
  second harmonic no longer exists; the third takes its place at about the
  same level, so the dominant added harmonic (−4.8 dBc before, −5.7 dBc
  after) is preserved.
- **The dry path needs the harmonics' delay, not the other way round.** The
  wet path carries 15–51 ms of analysis and post-filter delay; a pure delay
  on the dry path brings the two within −8…+2.3 ms. A single delay cannot
  flatten the remaining frequency dependence: the wet group delay falls
  from 40 to 80 Hz because the floor and post high-passes get faster. The
  residual is worst at 80 Hz (−8 ms) and smallest at 50–60 Hz.
- **Aliasing is not the mechanism behind the HF residue.** The highest
  generated order is bounded by `K·fc` (about 1.1 kHz at the maximum 160 Hz
  cutoff), far below Nyquist, and the post low-pass is fourth order. Pure
  tones measure −165…−220 dBc in 8–16 kHz; the drum's extra HF is the
  transient, not folded harmonics. No oversampling was added because it
  would only add latency.
- **The old 16× gain-recovery cap made the hybrid level-dependent.** Removing
  the even term lowered the harmonic envelope that the `g1/g2` ratio divides
  by, so the cap started binding above about −10 dBFS and compressed loud
  notes. Removing the cap restores the 1:1 level law; the static peak reserve
  covers the stronger output.
- **The real-music excerpt in the bundle has no bass.** `youdowhat.wav` is a
  mid-range loop (40–80 Hz band RMS −61 dBFS), so it is useful as an
  "effect off on bass-less material" control, not for auditioning the bass.
  The synthetic bed carries the listening test.
