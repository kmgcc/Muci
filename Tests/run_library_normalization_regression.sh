#!/usr/bin/env bash
# Standalone regression runner for LibraryNormalization.
#
# The regression file lives outside the xcodebuild scheme on purpose: it
# compiles the normalization sources directly so the rules stay honest
# without dragging the App in. Keep the source list in sync with the
# real dependencies of LibraryNormalization.swift.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCES="$ROOT/Dependencies/MuciMetadata/Sources/MuciMetadata/Text"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/library-normalization.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
OUTPUT="$WORK/library_normalization_regression"

# The tests bring their own `Log`, so the module that has the real one is left out.
grep -v '^import MuciFoundation$' "$SOURCES/LibraryNormalization.swift" > "$WORK/LibraryNormalization.swift"

xcrun swiftc -parse-as-library \
  "$SOURCES/LibraryTextNormalization.swift" \
  "$WORK/LibraryNormalization.swift" \
  "$ROOT/Tests/LibraryNormalizationRegressionTests.swift" \
  -o "$OUTPUT"

"$OUTPUT"
