#!/usr/bin/env bash
set -euo pipefail

# Agent-side control for the isolated "Muci Dev" instance.
#
# It talks to the App through the normal Automation socket and captures windows
# with ScreenCaptureKit. It never activates the App, moves the cursor or uses
# AppleScript. The App must have been started with KMGCCC_TEST_MODE=1, which also
# keeps prompts and seasonal effects away, or with KMGCCC_DEBUG_UI_HOOKS=1.
#
# KMGCCC_DEV_IDENTITY=<name> addresses an instance started with
# build_and_run.sh --identity <name>.
#
#   ./scripts/dev-app.sh pid
#   ./scripts/dev-app.sh state [--json]
#   ./scripts/dev-app.sh action <name> [json-object]
#   ./scripts/dev-app.sh capture <out.png|jpg> [--title Muci] [--window <id>]
#   ./scripts/dev-app.sh frames <dir> <count> [interval-ms]
#   ./scripts/dev-app.sh windows
#   ./scripts/dev-app.sh call <method> [json-object]   # any automation method
#   ./scripts/dev-app.sh cli <args...>                 # raw player-automation CLI

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEV_ID="kmgccc.player.dev${KMGCCC_DEV_IDENTITY:+.$KMGCCC_DEV_IDENTITY}"
DEV_SUPPORT="$HOME/Library/Application Support/$DEV_ID"
SOCKET="$DEV_SUPPORT/Automation/automation.sock"
CLI="$HOME/Library/Application Support/kmgccc.player/Automation/bin/player-automation"
CAPTURE="$REPO_ROOT/build/devtools/dev-capture"

if [[ ! -x "$CLI" ]]; then
    echo "error: player-automation CLI not found at $CLI (start the App once)" >&2
    exit 1
fi

app_pid() {
    /usr/bin/pgrep -x kmgccc_player | while read -r pid; do
        if /usr/bin/lsappinfo info -only bundleid "$pid" 2>/dev/null | /usr/bin/grep -qF "\"$DEV_ID\""; then
            printf '%s\n' "$pid"
            return 0
        fi
    done | /usr/bin/head -n 1
}

require_socket() {
    if [[ ! -S "$SOCKET" ]]; then
        echo "error: Muci Dev automation socket not found at $SOCKET" >&2
        echo "       start it with: ./scripts/build_and_run.sh --dev --test-mode" >&2
        exit 1
    fi
}

ensure_capture() {
    if [[ ! -x "$CAPTURE" ]]; then
        "$REPO_ROOT/Tools/DevCapture/build.sh" >/dev/null
    fi
}

command="${1:-state}"
shift || true

case "$command" in
    pid)
        pid="$(app_pid || true)"
        [[ -n "$pid" ]] || { echo "error: Muci Dev is not running" >&2; exit 1; }
        printf '%s\n' "$pid"
        ;;
    state)
        require_socket
        KMGCCC_AUTOMATION_SOCKET="$SOCKET" "$CLI" automation call debug.ui.state --json "$@"
        ;;
    action)
        require_socket
        name="${1:?usage: action <name> [json-object]}"
        shift || true
        params="${1:-}"
        if [[ -z "$params" ]]; then
            params='{}'
        fi
        KMGCCC_AUTOMATION_SOCKET="$SOCKET" "$CLI" automation call debug.ui.action \
            --params-json "{\"action\":\"$name\",\"params\":$params}" --json
        ;;
    call)
        require_socket
        method="${1:?usage: call <method> [json-object]}"
        shift || true
        if (($# > 0)); then
            KMGCCC_AUTOMATION_SOCKET="$SOCKET" "$CLI" automation call "$method" --params-json "$1" --json
        else
            KMGCCC_AUTOMATION_SOCKET="$SOCKET" "$CLI" automation call "$method" --json
        fi
        ;;
    cli)
        require_socket
        KMGCCC_AUTOMATION_SOCKET="$SOCKET" "$CLI" "$@"
        ;;
    capture)
        ensure_capture
        pid="$(app_pid || true)"
        [[ -n "$pid" ]] || { echo "error: Muci Dev is not running" >&2; exit 1; }
        out="${1:?usage: capture <out> [--title text] [--window id]}"
        shift || true
        "$CAPTURE" capture --pid "$pid" --out "$out" "$@"
        ;;
    windows)
        ensure_capture
        pid="$(app_pid || true)"
        [[ -n "$pid" ]] || { echo "error: Muci Dev is not running" >&2; exit 1; }
        "$CAPTURE" windows --pid "$pid" "$@"
        ;;
    frames)
        ensure_capture
        pid="$(app_pid || true)"
        [[ -n "$pid" ]] || { echo "error: Muci Dev is not running" >&2; exit 1; }
        dir="${1:?usage: frames <dir> <count> [interval-ms]}"
        count="${2:?usage: frames <dir> <count> [interval-ms]}"
        interval="${3:-100}"
        "$CAPTURE" frames --pid "$pid" --out-dir "$dir" --count "$count" --interval-ms "$interval"
        ;;
    *)
        /usr/bin/sed -n '5,19p' "$0"
        exit 2
        ;;
esac
