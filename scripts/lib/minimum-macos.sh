#!/usr/bin/env bash

# The oldest macOS the App runs on (MACOSX_DEPLOYMENT_TARGET of the App
# target). Every executable, library and extension in it has to run there.
MINIMUM_MACOS="26.0"

# version_at_most 11.0 26.0
version_at_most() {
  [[ -n "$1" && "$(printf '%s\n%s\n' "$1" "$2" | /usr/bin/sort -t. -k1,1n -k2,2n -k3,3n | /usr/bin/tail -n 1)" == "$2" || "$1" == "$2" ]]
}

# Lists the binaries below a directory that need a newer macOS.
binaries_needing_newer_macos() {
  local file version
  while IFS= read -r -d '' file; do
    while read -r version; do
      version_at_most "$version" "$MINIMUM_MACOS" || printf '%s (macOS %s)\n' "${file#"$1"/}" "$version"
    done < <(/usr/bin/xcrun vtool -show-build "$file" 2>/dev/null \
      | /usr/bin/awk '/LC_BUILD_VERSION/ { build = 1 } /LC_VERSION_MIN_MACOSX/ { old = 1 }
                      build && $1 == "minos" { print $2; build = 0 } old && $1 == "version" { print $2; old = 0 }')
  done < <(/usr/bin/find "$1" -type f \( -perm -u+x -o -name '*.dylib' -o -name '*.so' -o -path '*.framework/*' \) -print0)
}

runs_on_minimum_macos() {
  [[ -z "$(binaries_needing_newer_macos "$1")" ]]
}
