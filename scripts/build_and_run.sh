#!/usr/bin/env bash
set -euo pipefail

# Default configuration is Debug
CONFIGURATION="${CONFIGURATION:-Debug}"
APP_NAME="kmgccc_player"
APP_PRODUCT="Muci"
BUNDLE_ID="kmgccc.player"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# --dev builds "Muci Dev", which keeps its own preferences, libraries and
# permissions. --fresh also moves that data to the Trash first, so the App
# starts as a new installation. --upgrade-from <build> starts it as the first
# launch after upgrading from that build, to check release notes, discovery
# cards and tips; every start with it replays that launch.
#
# --identity <name> builds a further installation, "Muci Dev <name>", for work
# that must not share data with the other development builds. It runs beside
# them and beside the daily App: only its own processes are ended.
#
# --unattended (implies --dev) lets automation scripts drive Muci Dev without a
# person: App-owned pickers take the path the caller passed and foreground
# confirmations are answered yes. The App honors it only under the development
# bundle identifier; see AutomationUnattended.swift.
#
# --test-mode sets KMGCCC_TEST_MODE=1 for automated runs: it turns on the debug
# UI hooks and keeps onboarding, release notes, tips, update checks and the
# seasonal decoration away. Combined with --upgrade-from, prompts still appear.
DEV_IDENTITY=0
IDENTITY_NAME=""
FRESH_START=0
UPGRADE_FROM=""
while (($# > 0)); do
    case "$1" in
        --dev) DEV_IDENTITY=1 ;;
        --unattended) DEV_IDENTITY=1; export KMGCCC_AUTOMATION_UNATTENDED=1 KMGCCC_LOG_PUBLIC=1 ;;
        --fresh) DEV_IDENTITY=1; FRESH_START=1 ;;
        --identity)
            DEV_IDENTITY=1
            IDENTITY_NAME="${2:-}"
            [[ "$IDENTITY_NAME" =~ ^[a-z][a-z0-9]*$ ]] || { echo "error: --identity needs a name of lowercase letters and digits" >&2; exit 2; }
            shift
            ;;
        --test-mode) export KMGCCC_TEST_MODE=1 ;;
        --upgrade-from)
            DEV_IDENTITY=1
            UPGRADE_FROM="${2:-}"
            [[ "$UPGRADE_FROM" =~ ^[0-9]+$ ]] || { echo "error: --upgrade-from needs a build number" >&2; exit 2; }
            shift
            ;;
        *) break ;;
    esac
    shift
done
MODE="${1:-run}"

if [[ -n "$UPGRADE_FROM" ]]; then
    if ((FRESH_START)); then
        echo "error: --fresh and --upgrade-from describe different installations" >&2
        exit 2
    fi
    if [[ "$CONFIGURATION" != "Debug" ]]; then
        echo "error: --upgrade-from needs the Debug configuration" >&2
        exit 2
    fi
    export KMGCCC_DEBUG_PROMPTS_SANDBOX="dev-upgrade"
    export KMGCCC_DEBUG_PROMPTS_RESET=1
    export KMGCCC_DEBUG_INSTALL_HISTORY="upgrade:$UPGRADE_FROM"
    export KMGCCC_DEBUG_PROMPTS_FAST="${KMGCCC_DEBUG_PROMPTS_FAST:-1}"
fi

if [[ "${KMGCCC_TEST_MODE:-}" == "1" && "$CONFIGURATION" != "Debug" ]]; then
    echo "error: test mode needs the Debug configuration" >&2
    exit 2
fi

IDENTITY_BUILD_SETTINGS=()
if ((DEV_IDENTITY)); then
    if [[ -n "${KMGCCC_PREBUILT_APP:-}" ]]; then
        echo "error: --dev and --fresh build the App themselves; unset KMGCCC_PREBUILT_APP" >&2
        exit 2
    fi
    APP_PRODUCT="Muci Dev${IDENTITY_NAME:+ $IDENTITY_NAME}"
    BUNDLE_ID="kmgccc.player.dev${IDENTITY_NAME:+.$IDENTITY_NAME}"
    DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-$REPO_ROOT/build/DerivedData-dev${IDENTITY_NAME:+-$IDENTITY_NAME}}"
    # Sparkle refuses an unknown channel, so the daily release never replaces this App.
    IDENTITY_BUILD_SETTINGS=(
        "APP_BUNDLE_IDENTIFIER=$BUNDLE_ID"
        "APP_PRODUCT_NAME=$APP_PRODUCT"
        "UPDATE_RELEASE_CHANNEL=development"
    )
fi

# Keep manual runs out of the ad-hoc test/agent build directory: sharing one
# DerivedData lets a rebuild swap the App bundle while another session's XCTest
# host is running from it. Override with DERIVED_DATA_PATH when needed.
DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-$REPO_ROOT/build/DerivedData-run}"
APP_BUNDLE="$DERIVED_DATA_PATH/Build/Products/$CONFIGURATION/$APP_PRODUCT.app"
PREBUILT_APP="${KMGCCC_PREBUILT_APP:-}"
if [[ -n "$PREBUILT_APP" ]]; then
    APP_BUNDLE="$PREBUILT_APP"
    [[ -d "$APP_BUNDLE" ]] || { echo "error: packaged App not found: $APP_BUNDLE" >&2; exit 1; }
fi
APP_BINARY="$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# Export log level for the app, defaulting to info
export KMGCCC_LOG_LEVEL="${KMGCCC_LOG_LEVEL:-info}"
KMGCCC_DEBUG_PERF="${KMGCCC_DEBUG_PERF:-0}"
# Allocation backtraces for memory investigation: "lite" keeps live allocations,
# "1" records every event and enables malloc_history -highWaterMark.
MALLOC_STACK_LOGGING="${KMGCCC_MALLOC_STACK_LOGGING:-}"
PROCESS_PREFLIGHT="$SCRIPT_DIR/check-app-process-state.sh"
DEPENDENCY_PREFLIGHT="$SCRIPT_DIR/check-melismakit-dependency.sh"
MELISMAKIT_EXPECTED_SOURCE="${MELISMAKIT_EXPECTED_SOURCE:-auto}"
BUILD_LOG="${KMGCCC_BUILD_LOG:-$REPO_ROOT/build/logs/build_and_run-$(date +%Y%m%d-%H%M%S)-$$.log}"
RUN_LOCK_DIR="${KMGCCC_RUN_LOCK_DIR:-${TMPDIR:-/tmp}/kmgccc-player-build-and-run.lock}"
RUN_LOCK_HELD=0

case "$MELISMAKIT_EXPECTED_SOURCE" in
    auto|local|remote) ;;
    *)
        echo "error: MELISMAKIT_EXPECTED_SOURCE must be auto, local or remote" >&2
        exit 2
        ;;
esac

case "$MODE" in
    run|--debug|debug|--logs|logs|--telemetry|telemetry|--verify|verify) ;;
    *)
        echo "usage: $0 [--dev|--identity <name>|--fresh|--unattended|--upgrade-from <build>] [--test-mode] [run|--debug|--logs|--telemetry|--verify]" >&2
        exit 2
        ;;
esac

# Only ever touches data that belongs to the development identity.
reset_dev_data() {
    local dev_id="$BUNDLE_ID"
    local path

    for path in \
        "$HOME/Library/Application Support/$dev_id" \
        "$HOME/Library/Caches/$dev_id" \
        "$HOME/Library/HTTPStorages/$dev_id" \
        "$HOME/Library/WebKit/$dev_id" \
        "$HOME/Library/Saved Application State/$dev_id.savedState" \
        "$HOME/Music/$APP_PRODUCT"; do
        if [[ -e "$path" ]]; then
            /usr/bin/trash "$path"
            echo "Moved to Trash: $path"
        fi
    done
    /usr/bin/defaults delete "$dev_id" >/dev/null 2>&1 || true
    /usr/bin/tccutil reset All "$dev_id" >/dev/null 2>&1 || true
}

dependency_preflight_args() {
    case "$MELISMAKIT_EXPECTED_SOURCE" in
        auto) printf '%s\n' --auto ;;
        local) printf '%s\n' --require-local ;;
        remote) printf '%s\n' --require-remote ;;
    esac
}

release_run_lock() {
    local owner_pid

    if ((RUN_LOCK_HELD == 0)); then
        return 0
    fi

    owner_pid="$(/bin/cat "$RUN_LOCK_DIR/pid" 2>/dev/null || true)"
    if [[ "$owner_pid" == "$$" ]]; then
        /bin/rm -f "$RUN_LOCK_DIR/pid"
        /bin/rmdir "$RUN_LOCK_DIR" 2>/dev/null || true
    fi
    RUN_LOCK_HELD=0
}

acquire_run_lock() {
    local owner_pid

    if /bin/mkdir "$RUN_LOCK_DIR" 2>/dev/null; then
        RUN_LOCK_HELD=1
        trap release_run_lock EXIT
        printf '%s\n' "$$" >"$RUN_LOCK_DIR/pid"
        return 0
    fi

    owner_pid="$(/bin/cat "$RUN_LOCK_DIR/pid" 2>/dev/null || true)"
    if [[ "$owner_pid" =~ ^[0-9]+$ ]] && ! /bin/kill -0 "$owner_pid" 2>/dev/null; then
        /bin/rm -f "$RUN_LOCK_DIR/pid"
        /bin/rmdir "$RUN_LOCK_DIR" 2>/dev/null || true
        if /bin/mkdir "$RUN_LOCK_DIR" 2>/dev/null; then
            RUN_LOCK_HELD=1
            trap release_run_lock EXIT
            printf '%s\n' "$$" >"$RUN_LOCK_DIR/pid"
            return 0
        fi
    fi

    if [[ -n "$owner_pid" ]]; then
        echo "error: another build_and_run.sh process owns the run lock (PID $owner_pid)" >&2
    else
        echo "error: another build_and_run.sh process owns the run lock at $RUN_LOCK_DIR" >&2
    fi
    exit 4
}

prepare_for_test() {
    local pid
    if [[ -n "$IDENTITY_NAME" ]]; then
        for pid in $(running_pids); do
            /bin/kill -TERM "$pid" 2>/dev/null || true
        done
        for _ in {1..40}; do
            [[ -z "$(running_pids)" ]] && return 0
            sleep 0.25
        done
        echo "error: $APP_PRODUCT is still running; quit it first." >&2
        exit 3
    fi
    if ! "$PROCESS_PREFLIGHT" --terminate-existing; then
        echo "error: could not clear existing $APP_NAME process(es); refusing to launch another instance." >&2
        exit 3
    fi
}

# A named identity has its own library, so other Apps are none of its business.
running_pids() {
    local pid
    for pid in $(/usr/bin/pgrep -x "$APP_NAME" || true); do
        if [[ -z "$IDENTITY_NAME" || "$(/bin/ps -ww -p "$pid" -o command= 2>/dev/null)" == *"/$APP_PRODUCT.app/Contents/MacOS/$APP_NAME"* ]]; then
            printf '%s\n' "$pid"
        fi
    done
}

wait_for_single_process() {
    local attempt
    local pids
    local pid_count

    for attempt in {1..40}; do
        pids="$(running_pids)"
        pid_count=0
        for _ in $pids; do
            pid_count=$((pid_count + 1))
        done

        if ((pid_count == 1)); then
            echo "Verified exactly one running process: $APP_NAME"
            /bin/ps -ww -p "$pids" -o pid=,ppid=,user=,lstart=,command=
            return 0
        fi

        if ((pid_count > 1)); then
            echo "error: more than one $APP_NAME process appeared after launch; clearing all exact matches." >&2
            if [[ -n "$IDENTITY_NAME" ]]; then /bin/kill -TERM $pids || true; else "$PROCESS_PREFLIGHT" --terminate-existing || true; fi
            return 1
        fi
        sleep 0.25
    done

    echo "error: $APP_NAME did not remain running after launch" >&2
    return 1
}

acquire_run_lock

"$DEPENDENCY_PREFLIGHT" "$(dependency_preflight_args)"

# The library is exclusive. The main test entry has explicit authorization to
# end exact matching app processes before building and again before launching.
prepare_for_test

if [[ -z "$PREBUILT_APP" ]]; then
echo "========================================"
echo "Building $APP_PRODUCT ($CONFIGURATION) via xcodebuild..."
echo "========================================"

mkdir -p "$(dirname "$BUILD_LOG")"
XCODEBUILD_EXTRA_ARGS=(-showBuildTimingSummary)
if [[ -n "${KMGCCC_BUILD_JOBS:-}" ]]; then XCODEBUILD_EXTRA_ARGS+=(-jobs "$KMGCCC_BUILD_JOBS"); fi
if [[ "$CONFIGURATION" == "Release" ]]; then
    # Override inherited coverage settings without changing -O or WMO.
    XCODEBUILD_EXTRA_ARGS+=(ENABLE_CODE_COVERAGE=NO CLANG_ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO)
fi
if ! xcodebuild \
    -project "$REPO_ROOT/kmgccc_player.xcodeproj" \
    -scheme "$APP_NAME" \
    -configuration "$CONFIGURATION" \
    -destination 'platform=macOS' \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    CODE_SIGNING_ALLOWED="${CODE_SIGNING_ALLOWED:-YES}" \
    ${IDENTITY_BUILD_SETTINGS[@]+"${IDENTITY_BUILD_SETTINGS[@]}"} \
    "${XCODEBUILD_EXTRA_ARGS[@]}" \
    -verbose \
    build >"$BUILD_LOG" 2>&1; then
    echo "error: xcodebuild failed; recent output:" >&2
    tail -n 100 "$BUILD_LOG" >&2 || true
    echo "Full build log: $BUILD_LOG" >&2
    exit 1
fi

echo "Build log: $BUILD_LOG"
"$DEPENDENCY_PREFLIGHT" "$(dependency_preflight_args)" --build-log "$BUILD_LOG"
else
    echo "Using packaged App: $APP_BUNDLE"
fi

if [ ! -d "$APP_BUNDLE" ]; then
    echo "error: build succeeded but App Bundle not found at: $APP_BUNDLE" >&2
    exit 1
fi

if [ ! -x "$APP_BINARY" ]; then
    echo "error: App binary not found or not executable at: $APP_BINARY" >&2
    exit 1
fi

open_app() {
    local env_args=(
        --env "KMGCCC_LOG_LEVEL=$KMGCCC_LOG_LEVEL"
        --env "KMGCCC_DEBUG_PERF=$KMGCCC_DEBUG_PERF"
    )
    if [ -n "$MALLOC_STACK_LOGGING" ]; then
        env_args+=(--env "MallocStackLogging=$MALLOC_STACK_LOGGING")
    fi
    # Darwin-notification UI actions for local memory measurement (DebugUIActions).
    if [ -n "${KMGCCC_DEBUG_UI_HOOKS:-}" ]; then
        env_args+=(--env "KMGCCC_DEBUG_UI_HOOKS=$KMGCCC_DEBUG_UI_HOOKS")
    fi
    if [ -n "${KMGCCC_CI_MEMORY_LIMIT_MB:-}" ]; then
        env_args+=(--env "KMGCCC_CI_MEMORY_LIMIT_MB=$KMGCCC_CI_MEMORY_LIMIT_MB")
    fi
    # Forward every other exported KMGCCC_* variable so measurement scenarios
    # (KMGCCC_DEBUG_PROOF_*, KMGCCC_DEBUG_MAIN_THREAD_STALL, ...) reach the App
    # without growing this whitelist one entry per experiment.
    local forwarded
    while IFS= read -r forwarded; do
        case "$forwarded" in
            KMGCCC_LOG_LEVEL|KMGCCC_DEBUG_PERF|KMGCCC_DEBUG_UI_HOOKS|KMGCCC_CI_MEMORY_LIMIT_MB) continue ;;
        esac
        env_args+=(--env "${forwarded}=${!forwarded}")
    done < <(compgen -e | grep '^KMGCCC_' || true)
    if [ "$#" -gt 0 ]; then
        /usr/bin/open -n "${env_args[@]}" "$APP_BUNDLE" --args "$@"
    else
        /usr/bin/open -n "${env_args[@]}" "$APP_BUNDLE"
    fi
}

# System spatial audio treats the process as a regular media app only when it
# has a real development/distribution signature and is launched through
# LaunchServices. Verify the produced bundle before opening it.
if [ -e "$APP_BUNDLE/Contents/_CodeSignature/CodeResources" ]; then
    /usr/bin/codesign --verify --deep --strict "$APP_BUNDLE"
fi

echo "========================================"
echo "Launching $APP_BUNDLE..."
echo "========================================"

prepare_for_test
if ((FRESH_START)); then
    reset_dev_data
fi

if [ "$#" -gt 0 ]; then
    shift
fi
case "$MODE" in
    run)
        open_app "$@"
        wait_for_single_process
        ;;
    --debug|debug)
        lldb -- "$APP_BINARY"
        ;;
    --logs|logs)
        open_app "$@"
        wait_for_single_process
        /usr/bin/log stream --info --style compact --predicate "process == \"$APP_NAME\""
        ;;
    --telemetry|telemetry)
        open_app "$@"
        wait_for_single_process
        /usr/bin/log stream --info --style compact --predicate "subsystem == \"$BUNDLE_ID\""
        ;;
    --verify|verify)
        open_app "$@"
        wait_for_single_process
        ;;
    *)
        echo "usage: $0 [run|--debug|--logs|--telemetry|--verify]" >&2
        exit 2
        ;;
esac
