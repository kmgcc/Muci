#!/usr/bin/env bash
set -euo pipefail

# Builds the Agent-side window capture helper used by local test runs.
# The binary lives under build/ and is never shipped inside the App.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
OUT_DIR="$REPO_ROOT/build/devtools"
BINARY="$OUT_DIR/dev-capture"
SOURCE="$SCRIPT_DIR/main.swift"

mkdir -p "$OUT_DIR"

if [[ -x "$BINARY" && "$BINARY" -nt "$SOURCE" ]]; then
    echo "$BINARY"
    exit 0
fi

/usr/bin/swiftc -parse-as-library -O "$SOURCE" -o "$BINARY"
echo "$BINARY"
