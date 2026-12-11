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
    "$ROOT/kmgccc_player/Services/Audio/DSP/AudioDSPModels.swift" \
    "$ROOT/kmgccc_player/Services/Audio/DSP/DSPEffectParameters.swift" \
    "$ROOT/kmgccc_player/Services/Audio/DSP/DSPEffectKernel.swift" \
    "$ROOT/kmgccc_player/Services/Audio/DSP/DSPClassicBassKernel.swift" \
    "$ROOT/kmgccc_player/Services/Audio/DSP/DSPHybridBassKernel.swift" \
    "$ROOT/kmgccc_player/Services/Audio/DSP/DSPParametricEQMath.swift" \
    "$ROOT/kmgccc_player/Services/Audio/DSP/DSPEqualLoudnessModels.swift" \
    "$ROOT/kmgccc_player/Services/Audio/Renderer/PlaybackOutputGainController.swift" \
    "$ROOT/kmgccc_player/Services/Audio/DSP/DSPNodeConfiguration+Script.swift" \
    "$ROOT/kmgccc_player/Services/Audio/DSP/DSPNativeEffectKernels.swift"

"$BIN" "$OUT"
