#!/bin/bash
# The "Name Debug Build" phase of the Plume target. In Debug it writes the
# Info.plist the build processes, with a slug after the app name so builds
# running side by side are told apart in the Dock. The slug comes from
# PLUME_BUILD_SLUG, else from the checked-out branch.
#
# The build sandbox allows only the files the phase declares, so this script
# calls no git and writes no temporary files.
#
# Tested by scripts/test-name-debug-build.sh.
set -euo pipefail
# A slug is cut by character, not by byte.
export LC_ALL=en_US.UTF-8

SLUG_LIMIT=20

trim() {
  local text="$1"
  text="${text#"${text%%[![:space:]]*}"}"
  printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# The branch checked out in a source root; empty when detached or unreadable.
branch_of() {
  local root="$1" git_dir head line
  git_dir="$root/.git"
  if [ -f "$git_dir" ]; then
    # A worktree's .git is a file that points at its git directory.
    line=""
    read -r line < "$git_dir" 2>/dev/null || [ -n "$line" ] || return 0
    case "$line" in
      "gitdir: /"*) git_dir="${line#gitdir: }" ;;
      "gitdir: "*) git_dir="$root/${line#gitdir: }" ;;
      *) return 0 ;;
    esac
  fi
  [ -r "$git_dir/HEAD" ] || return 0
  head=""
  read -r head < "$git_dir/HEAD" || [ -n "$head" ] || return 0
  case "$head" in
    # A reftable repository's HEAD is a stub naming this placeholder.
    "ref: refs/heads/.invalid") ;;
    "ref: refs/heads/"*) printf '%s' "${head#ref: refs/heads/}" ;;
  esac
}

slug_for_branch() {
  local name="${1##*/}" slug="" word candidate
  [ "$1" != main ] || return 0
  # Before the hash rule, which would take a four-digit issue number alone.
  if [[ "$name" =~ ^(.+)-plume-[0-9]+$ ]]; then
    name="${BASH_REMATCH[1]}"
  fi
  # The four hex characters Plume ends a worktree branch with. One digit is
  # required so a word such as "face" stays.
  if [[ "${name: -4}" =~ [0-9] && "$name" =~ ^(.+)-[0-9a-f]{4}$ ]]; then
    name="${BASH_REMATCH[1]}"
  fi
  # An issue number, with its team prefix if it has one. A single digit stays,
  # as in "beta-4".
  if [[ "$name" =~ ^(.+)-[0-9]{2,}$ ]]; then
    name="${BASH_REMATCH[1]}"
    name="${name%-plume}"
  fi
  local IFS=-
  set -f
  for word in $name; do
    candidate="${slug:+$slug-}$word"
    [ "${#candidate}" -le "$SLUG_LIMIT" ] || break
    slug="$candidate"
  done
  set +f
  printf '%s' "${slug:-${name:0:$SLUG_LIMIT}}"
}

build_slug() {
  local root="$1" override slug
  override="$(trim "${2:-}")"
  if [ -n "$override" ]; then
    slug="$(trim "${override:0:$SLUG_LIMIT}")"
  else
    slug="$(slug_for_branch "$(branch_of "$root")")"
  fi
  # Info.plist processing would expand $(NAME) as a build setting.
  printf '%s' "${slug//$/}"
}

write_info_plist() {
  local input="$SRCROOT/Configuration/Info.plist" output="$DERIVED_FILE_DIR/Info-Debug.plist"
  local slug name plist
  slug="$(build_slug "$SRCROOT" "${PLUME_BUILD_SLUG:-}")"
  name="$PLUME_DISPLAY_NAME${slug:+ $slug}"
  plist="$(plutil -replace CFBundleName -string "$name" -o - "$input" |
    plutil -replace CFBundleDisplayName -string "$name" -o - -)"
  # An unchanged file keeps its date, so the build doesn't sign again.
  if [ ! -f "$output" ] || [ "$(< "$output")" != "$plist" ]; then
    mkdir -p "$DERIVED_FILE_DIR"
    printf '%s\n' "$plist" > "$output"
  fi
  echo "Debug build name: $name"
}

# Release processes Configuration/Info.plist as it is.
if [ "${BASH_SOURCE[0]}" = "$0" ] && [ "${CONFIGURATION:-}" = Debug ]; then
  write_info_plist
fi
