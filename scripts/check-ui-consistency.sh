#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

usage() {
  printf '%s\n' \
    "Usage: ./scripts/check-ui-consistency.sh [--all] [--strict-copy] [--base <ref>] [path ...]" \
    "" \
    "Default mode checks added lines in changed tracked files and all lines in untracked files." \
    "--all checks the tracked UI source tree instead." \
    "--base <ref> compares against <ref> (default HEAD); use it in a gate to check the commits under review."
}

audit_all=0
strict_copy=0
base_ref="HEAD"
explicit_paths=()
explicit_count=0

while (($# > 0)); do
  case "$1" in
    --all)
      audit_all=1
      ;;
    --strict-copy)
      strict_copy=1
      ;;
    --base)
      base_ref="${2:-}"
      if [[ -z "$base_ref" ]]; then
        printf 'Missing value for --base\n' >&2
        usage >&2
        exit 2
      fi
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --)
      shift
      while (($# > 0)); do
        explicit_paths+=("$1")
        explicit_count=$((explicit_count + 1))
        shift
      done
      break
      ;;
    -*)
      printf 'Unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
    *)
      explicit_paths+=("$1")
      explicit_count=$((explicit_count + 1))
      ;;
  esac
  shift
done

is_ui_source() {
  case "$1" in
    # A skin draws its own look; only the pages around skins follow the interface rules.
    Dependencies/MuciSkins/Sources/MuciSkins/SceneV2/*|Dependencies/MuciSkins/Sources/MuciSkins/NowPlaying/*|Dependencies/MuciSkins/Sources/MuciSkins/Skins/*|Dependencies/MuciSkins/Sources/MuciSkins/Rendering/*)
      return 1
      ;;
    kmgccc_player/Views/*.swift|kmgccc_player/AppKit/*.swift|kmgccc_player/Services/*Dialog.swift|kmgccc_player/Utilities/*.swift|Dependencies/Muci*/Sources/*.swift)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

changed_paths() {
  if ((audit_all)); then
    git ls-files -- \
      'kmgccc_player/Views' \
      'kmgccc_player/AppKit' \
      'kmgccc_player/Services' \
      'kmgccc_player/Utilities' \
      'Dependencies/Muci*/Sources'
  else
    {
      git diff --name-only --diff-filter=ACMRTUXB "$base_ref" --
      git ls-files --others --exclude-standard
    } | sort -u
  fi
}

renames=""
if ((!audit_all && explicit_count == 0)); then
  renames="$(git diff --name-status --find-renames --diff-filter=R "$base_ref" --)"
fi

read_scan_content() {
  local path="$1"

  if ((audit_all)) || ((explicit_count > 0)); then
    sed -n '1,$p' "$path"
    return
  fi

  if git ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then
    # A moved file is compared with where it was, so only its changed lines count.
    local moved_from
    moved_from="$(printf '%s\n' "$renames" | awk -F'\t' -v path="$path" '$3 == path { print $2; exit }')"
    git diff --no-ext-diff --find-renames --unified=0 "$base_ref" -- "$path" ${moved_from:+"$moved_from"} |
      sed -n '/^+++/! s/^+//p'
  else
    sed -n '1,$p' "$path"
  fi
}

report_matches() {
  local path="$1"
  local label="$2"
  local pattern="$3"
  local content="$4"
  local matches

  matches="$(printf '%s\n' "$content" | grep -nE "$pattern" || true)"
  [[ -n "$matches" ]] || return 0

  # These lifted drag surfaces have documented UI exceptions in their source.
  # Keep the exemption tied to the existing shadow token and exact hairline;
  # other shadows, strokes and glows still fail the gate.
  case "$path" in
    kmgccc_player/Views/Prompts/MainWindowModalPresenter.swift)
      # Explicitly requested: the in-window modal has no scrim, so one diffuse
      # shadow lifts the card off the window.
      if [[ "$label" == "shadow or glow is not allowed on app-owned UI" ]]; then
        matches="$(printf '%s\n' "$matches" | grep -vF '.shadow(color: .black.opacity(0.28), radius: 36, y: 14)' || true)"
      fi
      ;;
    Dependencies/MuciLibraryPages/Sources/MuciLibraryPages/Library/CollectionListRows.swift)
      # List covers, moved unchanged from the album, artist and playlist pages.
      if [[ "$label" == "shadow or glow is not allowed on app-owned UI" ]]; then
        matches="$(printf '%s\n' "$matches" | while IFS= read -r match; do
          local_line="${match%%:*}"
          if [[ "${match#*:}" =~ ^[[:space:]]*\.shadow\($ ]] \
            && printf '%s\n' "$content" | sed -n "$((local_line + 1))p" \
              | grep -qF 'color: .black.opacity(colorScheme == .dark ? 0.3 : 0.1),'; then
            continue
          fi
          printf '%s\n' "$match"
        done)"
      fi
      ;;
    Dependencies/MuciLibraryPages/Sources/MuciLibraryPages/Library/LibraryHeaderEnvironment.swift)
      # Glass buttons over header artwork, moved unchanged from the detail header.
      if [[ "$label" == "shadow or glow is not allowed on app-owned UI" ]]; then
        matches="$(printf '%s\n' "$matches" | grep -vF '.shadow(color: .black.opacity(0.2), radius: 3, x: 0, y: 1)' || true)"
      elif [[ "$label" == "stroke is not a default hierarchy treatment" ]]; then
        matches="$(printf '%s\n' "$matches" | grep -vE '\.strokeBorder\(Color\.white\.opacity\(0\.1[58]\), lineWidth: 0\.5\)' || true)"
      fi
      ;;
    Dependencies/MuciLibraryPages/Sources/MuciLibraryPages/Library/LibraryPageStateViews.swift)
      # The one action of an empty page, moved unchanged from the library pages.
      if [[ "$label" == "system bordered button style must use the shared capsule style" ]]; then
        matches="$(printf '%s\n' "$matches" | grep -vF '.buttonStyle(.borderedProminent)' || true)"
      fi
      ;;
    Dependencies/MuciLibraryPages/Sources/MuciLibraryPages/Library/SongDownloadMark.swift)
      # The ring is the progress itself, not an outline.
      if [[ "$label" == "stroke is not a default hierarchy treatment" ]]; then
        matches="$(printf '%s\n' "$matches" | grep -vF -e '.stroke(.foreground.opacity(0.2), lineWidth: lineWidth)' -e '.stroke(.foreground, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))' || true)"
      fi
      ;;
    kmgccc_player/Views/WhatsNew/WhatsNewTrail.swift)
      # The dashed line between two stops is the drawing itself, not an outline.
      if [[ "$label" == "stroke is not a default hierarchy treatment" ]]; then
        matches="$(printf '%s\n' "$matches" | grep -vF '.stroke(lineColor, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: drawing.dash))' || true)"
      fi
      ;;
    kmgccc_player/Views/Settings/Appearance/SidebarSetBarEditorGeometry.swift)
      # Explicitly requested, transient drag/drop target; not permanent UI hierarchy.
      if [[ "$label" == "stroke is not a default hierarchy treatment" ]]; then
        matches="$(printf '%s\n' "$matches" | grep -vF '.strokeBorder(dropTargetColor, style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))' || true)"
      fi
      ;;
    Dependencies/MuciLibraryPages/Sources/MuciLibraryPages/AppKit/LibraryTrackDragWindowSession.swift|\
    Dependencies/MuciLibraryPages/Sources/MuciLibraryPages/Library/ReorderableMultiselectRowsSection.swift)
      if [[ "$label" == "shadow or glow is not allowed on app-owned UI" ]]; then
        matches="$(printf '%s\n' "$matches" | while IFS= read -r match; do
          local_line="${match%%:*}"
          if [[ "${match#*:}" =~ ^[[:space:]]*\.shadow\($ ]] \
            && printf '%s\n' "$content" | sed -n "$((local_line + 1))p" \
              | grep -qE '^[[:space:]]*color: GlassStyleTokens\.subtleShadowColor\.opacity\((glassOpacity|pose\.glassOpacity)\),$'; then
            continue
          fi
          printf '%s\n' "$match"
        done)"
      elif [[ "$path" == Dependencies/MuciLibraryPages/Sources/MuciLibraryPages/AppKit/LibraryTrackDragWindowSession.swift \
        && "$label" == "stroke is not a default hierarchy treatment" ]]; then
        matches="$(printf '%s\n' "$matches" | grep -vF '.strokeBorder(Color.white.opacity(0.16 * glassOpacity), lineWidth: 0.8)' || true)"
      fi
      ;;
  esac
  [[ -n "$matches" ]] || return 0

  printf '[FAIL] %s: %s\n' "$path" "$label"
  printf '%s\n' "$matches" | sed 's/^/  /'
  violations=$((violations + 1))
}

report_copy_review() {
  local path="$1"
  local content="$2"
  local matches

  matches="$(printf '%s\n' "$content" |
    grep -nE '(Text|Button|Label)\([^"]*"[^"]*(不是|并非|不会|不要|不支持|无需|不需要|不能)[^"]*"' ||
    true)"
  [[ -n "$matches" ]] || return 0

  printf '[REVIEW] %s: user-facing copy may contain a reverse explanation\n' "$path"
  printf '%s\n' "$matches" | sed 's/^/  /'
  copy_reviews=$((copy_reviews + 1))
  if ((strict_copy)); then
    violations=$((violations + 1))
  fi
}

violations=0
copy_reviews=0
path_count=0

if ((explicit_count > 0)); then
  path_source="$(printf '%s\n' "${explicit_paths[@]}")"
else
  path_source="$(changed_paths)"
fi

while IFS= read -r path; do
  [[ -n "$path" ]] || continue
  [[ -f "$path" ]] || continue
  is_ui_source "$path" || continue

  content="$(read_scan_content "$path")"
  [[ -n "$content" ]] || continue
  path_count=$((path_count + 1))

  report_matches "$path" "shadow or glow is not allowed on app-owned UI" \
    '\.(shadow|shadowed|glow)[[:space:]]*\(' "$content"
  report_matches "$path" "stroke is not a default hierarchy treatment" \
    '\.(stroke|strokeBorder)[[:space:]]*\(' "$content"
  report_matches "$path" "system bordered button style must use the shared capsule style" \
    '\.buttonStyle\([[:space:]]*\.bordered(Prominent)?([[:space:]]|\)|,)' "$content"
  report_matches "$path" "checkbox toggle style does not satisfy the settings switch contract" \
    '\.toggleStyle\([[:space:]]*\.checkbox[[:space:]]*\)' "$content"
  report_copy_review "$path" "$content"
done <<< "$path_source"

if ((path_count == 0)); then
  printf 'RESULT: NOTHING TO CHECK (no added UI source lines to inspect)\n'
  exit 0
fi

if ((copy_reviews > 0)) && ((strict_copy == 0)); then
  printf '[INFO] %s copy review item(s) require human judgment; use --strict-copy to make them blocking.\n' "$copy_reviews"
fi

if ((violations > 0)); then
  printf 'RESULT: FAIL (%s blocking issue(s) across %s UI file(s))\n' "$violations" "$path_count"
  exit 1
fi

printf 'RESULT: PASS (%s UI file(s) inspected)\n' "$path_count"
