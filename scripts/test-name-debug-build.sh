#!/bin/bash
# Tests scripts/name-debug-build.sh, which names a Debug build for its branch.
#
# Usage: scripts/test-name-debug-build.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=name-debug-build.sh
source "$SCRIPT_DIR/name-debug-build.sh"
set +e

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

check() {
  local name="$1" expected="$2" actual="$3"
  if [ "$actual" = "$expected" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: expected \"$expected\", got \"$actual\""
    FAILURES=$((FAILURES + 1))
  fi
}

slug() {
  check "$1" "$2" "$(slug_for_branch "$1")"
}

slug ryanm/small-ui-b4 small-ui-b4
slug ryanm/small-ui-b4-2a4b small-ui-b4
slug ryanm/dock-name-783 dock-name
slug ryanm/quota-suggestion-774 quota-suggestion
slug ryanm/promo-notch-740-07b2 promo-notch
slug ryanm/antigravity-search-plume-681 antigravity-search
slug ryanm/antigravity-context-jump-plume-707 antigravity-context
slug ryanm/dock-name-plume-1000 dock-name
slug ryanm/dock-name-plume-783-2a4b dock-name
slug ryanm/release-0.23.0 release-0.23.0
slug fix-the-face fix-the-face
slug beta-4 beta-4
slug ryanm/internationalization-of-everything internationalization
slug supercalifragilisticexpialidocious supercalifragilistic
slug main ""
slug "" ""

repo="$TMP/primary"
mkdir -p "$repo/.git"
echo "ref: refs/heads/ryanm/tables" > "$repo/.git/HEAD"
check "primary checkout" tables "$(build_slug "$repo" "")"
check "override wins" "new chat list" "$(build_slug "$repo" "  new chat list ")"
check "override is cut" "a-very-long-override" "$(build_slug "$repo" a-very-long-override-name)"
check "cut by character" "aaaaaaaaaaaaaaaaaaaé" "$(build_slug "$repo" aaaaaaaaaaaaaaaaaaaébc)"
check "no build setting" "a(USER)" "$(build_slug "$repo" 'a$(USER)')"
check "blank override" tables "$(build_slug "$repo" "  ")"

echo "0123456789012345678901234567890123456789" > "$repo/.git/HEAD"
check "detached HEAD" "" "$(build_slug "$repo" "")"
echo "ref: refs/heads/.invalid" > "$repo/.git/HEAD"
check "reftable stub" "" "$(build_slug "$repo" "")"

mkdir -p "$TMP/common/worktrees/wt" "$TMP/worktree" "$TMP/relative"
echo "ref: refs/heads/ryanm/in-a-worktree" > "$TMP/common/worktrees/wt/HEAD"
echo "gitdir: $TMP/common/worktrees/wt" > "$TMP/worktree/.git"
check "worktree" in-a-worktree "$(build_slug "$TMP/worktree" "")"
echo "gitdir: ../common/worktrees/wt" > "$TMP/relative/.git"
check "relative gitdir" in-a-worktree "$(build_slug "$TMP/relative" "")"

check "no git directory" "" "$(build_slug "$TMP" "")"

plist() {
  CONFIGURATION="$1" SRCROOT="$SCRIPT_DIR/.." DERIVED_FILE_DIR="$TMP/derived-$1" \
    PLUME_DISPLAY_NAME="Plume α" PLUME_BUILD_SLUG="R&D <1>" "$SCRIPT_DIR/name-debug-build.sh" >/dev/null
}

plist Debug
for key in CFBundleName CFBundleDisplayName; do
  check "$key" "Plume α R&D <1>" "$(plutil -extract "$key" raw "$TMP/derived-Debug/Info-Debug.plist")"
done
plist Release
check "Release writes nothing" no "$([ -e "$TMP/derived-Release" ] && echo yes || echo no)"

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES failed"; exit 1; }
