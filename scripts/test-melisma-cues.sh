#!/usr/bin/env bash
# Compare the production skin adapter to the *actual* package implementation.
# @testable stays inside a scratch copy of the package, never in Muci.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
kit="$1"
revision=2f219015b54626bf7b6e38eb02fc4e36cfc7187e
[[ "$(git -C "$kit" rev-parse HEAD)" == "$revision" ]] || {
    echo "Cue parity requires the pinned MelismaKit 1.0.0 checkout" >&2
    exit 1
}
scratch="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/muci-cue-parity.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
cp -R "$kit/Package.swift" "$kit/Sources" "$kit/Tests" "$scratch/"
cp "$repo/kmgccc_player/Skins/SceneV2/SkinLyricsCueSheet.swift" \
   "$repo/Tests/SkinCueParityTests.swift" "$scratch/Tests/MelismaKitTests/"
swift test --package-path "$scratch" --filter SkinCueParityTests
