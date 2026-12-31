#!/bin/zsh
set -euo pipefail

# Builds and runs the offline virtual-bass measurement harness against the
# production kernels. Writes metrics.csv and loudness-matched WAVs.
#
#   ./Tools/VirtualBassHarness/run.sh [output-directory]
#
# Defaults to build/dsp-metrics/<label> where label is passed as the second
# argument; the raw output goes to the first.

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$ROOT/Tools/VirtualBassHarness"
OUT="${1:-$ROOT/build/dsp-metrics/run}"
BIN="$OUT/VirtualBassHarness"

mkdir -p "$OUT"

swiftc -O -o "$BIN" \
    "$HERE/main.swift" "$HERE/Stubs.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/DSP/AudioDSPModels.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/DSP/DSPEffectParameters.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/DSP/DSPEffectKernel.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/DSP/DSPClassicBassKernel.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/DSP/DSPHybridBassKernel.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/DSP/DSPParametricEQMath.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/DSP/DSPEqualLoudnessModels.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/Renderer/PlaybackOutputGainController.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/DSP/DSPNodeConfiguration+Script.swift" \
    "$ROOT/Dependencies/MuciAudio/Sources/MuciAudio/DSP/DSPNativeEffectKernels.swift"

"$BIN" "$OUT"
