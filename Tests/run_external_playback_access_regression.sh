#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/muci-external-access.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
swiftc=(swiftc)
if [[ -n "${SWIFTC:-}" ]]; then
  swiftc=("$SWIFTC")
elif [[ "$(uname -s)" == "Darwin" ]]; then
  swiftc=(xcrun swiftc)
fi
"${swiftc[@]}" -swift-version 6 -default-isolation MainActor -warnings-as-errors -parse-as-library \
  -module-cache-path "$WORK/modules" \
  "$ROOT/Dependencies/MuciPlayer/Sources/MuciPlayer/ExternalPlayback/ExternalPlaybackAccessState.swift" \
  "$ROOT/Dependencies/MuciPlayer/Sources/MuciPlayer/ExternalPlayback/ExternalPlaybackAccessCopy.swift" \
  "$ROOT/Tests/ExternalPlaybackAccessRegressionTests.swift" -o "$WORK/regression"
"$WORK/regression"
