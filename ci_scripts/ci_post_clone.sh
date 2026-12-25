#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"
export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1

REPO_ROOT="${CI_PRIMARY_REPOSITORY_PATH:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$REPO_ROOT"

phase_start() {
  printf '\n[ci_post_clone] === %s (%s) ===\n' "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

T0="$(date +%s)"
phase_start "Environment"
sw_vers
printf 'arch: %s\n' "$(uname -m)"
printf 'ncpu: %s\n' "$(sysctl -n hw.ncpu)"
printf 'mem_bytes: %s\n' "$(sysctl -n hw.memsize)"
xcodebuild -version
swift --version
df -h / "$REPO_ROOT" || true
printf 'CI_BRANCH=%s CI_COMMIT=%s CI_XCODEBUILD_ACTION=%s CI_WORKFLOW=%s\n' \
  "${CI_BRANCH:-}" "${CI_COMMIT:-}" "${CI_XCODEBUILD_ACTION:-}" "${CI_WORKFLOW:-}"

phase_start "Ensure cmake, uv, and ripgrep"
T_TOOLS="$(date +%s)"
MISSING_BREW=()
command -v cmake >/dev/null 2>&1 || MISSING_BREW+=(cmake)
command -v uv >/dev/null 2>&1 || MISSING_BREW+=(uv)
command -v rg >/dev/null 2>&1 || MISSING_BREW+=(ripgrep)
if ((${#MISSING_BREW[@]} > 0)); then
  brew install "${MISSING_BREW[@]}"
fi
cmake --version | head -n 1
uv --version
rg --version | head -n 1
printf '[ci_post_clone] Tools ready in %ss\n' "$(( $(date +%s) - T_TOOLS ))"

phase_start "Verify remote MelismaKit dependency config"
./scripts/check-melismakit-dependency.sh --require-remote

phase_start "Ensure MetalToolchain"
T_METAL="$(date +%s)"
if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
  printf '[ci_post_clone] MetalToolchain missing; downloading...\n'
  xcodebuild -downloadComponent MetalToolchain
fi
xcrun -sdk macosx metal --version
printf '[ci_post_clone] MetalToolchain ready in %ss\n' "$(( $(date +%s) - T_METAL ))"

phase_start "Ensure portable ARM64 Python 3.12 via uv"
T_PY="$(date +%s)"
uv python install 3.12
KMGCCC_ARM_PYTHON="$(uv python find --managed-python 3.12)"
export KMGCCC_ARM_PYTHON
printf 'KMGCCC_ARM_PYTHON=%s\n' "$KMGCCC_ARM_PYTHON"
"$KMGCCC_ARM_PYTHON" --version
"$KMGCCC_ARM_PYTHON" -c 'import platform, sysconfig; print("machine:", platform.machine(), "min_macos:", sysconfig.get_config_var("MACOSX_DEPLOYMENT_TARGET"))'
printf '[ci_post_clone] Python ready in %ss\n' "$(( $(date +%s) - T_PY ))"

phase_start "Run bootstrap.sh"
T_BOOT="$(date +%s)"
if ! ./scripts/bootstrap.sh; then
  printf '[ci_post_clone] bootstrap.sh failed; dumping .build/logs/*.log tails\n' >&2
  for log in .build/logs/*.log; do
    [[ -f "$log" ]] || continue
    printf '--- %s ---\n' "$log" >&2
    tail -n 60 "$log" >&2 || true
  done
  exit 1
fi
./scripts/bootstrap.sh --check
printf '[ci_post_clone] bootstrap.sh finished in %ss\n' "$(( $(date +%s) - T_BOOT ))"

printf '\n[ci_post_clone] TOTAL=%ss (%s)\n' "$(( $(date +%s) - T0 ))" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
