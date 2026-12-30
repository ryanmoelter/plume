#!/bin/bash
# Tests scripts/sign-commits.sh in a scratch repository with a throwaway key.
#
# Usage: scripts/test-sign-commits.sh
set -uo pipefail

SIGN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sign-commits.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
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

ssh-keygen -q -t ed25519 -N '' -f "$TMP/key"
echo "t@example.com $(cat "$TMP/key.pub")" > "$TMP/allowed"
git init -q -b main "$TMP/repo" && cd "$TMP/repo" || exit 1
git config user.name Tester
git config user.email t@example.com
git config gpg.format ssh
git config user.signingkey "$TMP/key"
git config gpg.ssh.allowedSignersFile "$TMP/allowed"

commit() { echo "$1" > "$1"; git add "$1"; git commit -q "${@:2}" -m "$1" -m "Body of $1"; }
statuses() { git log --topo-order --reverse --format=%G? main..HEAD | tr -d '\n'; }
history() { git log --topo-order --format='%an %ae %ad %cd %T %B' main..HEAD; }

commit root
git checkout -q -b work
commit first -S
FIRST="$(git rev-parse HEAD)"
commit second --author='Someone Else <else@example.com>' --date='2020-01-02T03:04:05 -0800'
git checkout -q -b side
commit third
git checkout -q work
commit fourth -S
git merge -q --no-ff -m "Merge side" side
BEFORE="$(history)"
OLD="$(git rev-parse HEAD)"

git config user.signingkey "$TMP/missing"
"$SIGN" >/dev/null 2>&1
check "a failed signing exits nonzero" 1 $?
check "a failed signing leaves the branch alone" "$OLD" "$(git rev-parse HEAD)"
git config user.signingkey "$TMP/key"

"$SIGN" >/dev/null
check "signs" 0 $?
check "every commit is signed" GGGGG "$(statuses)"
check "authors, dates, trees and messages stay" "$BEFORE" "$(history)"
check "a signed commit below the first unsigned one keeps its SHA" "$FIRST" "$(git rev-list --reverse main..HEAD | head -1)"
check "the merge stays a merge" 2 "$(git show -s --format=%P HEAD | wc -w | tr -d ' ')"
check "the working tree stays clean" "" "$(git status --porcelain)"

NEW="$(git rev-parse HEAD)"
"$SIGN" >/dev/null
check "a second run changes nothing" "$NEW" "$(git rev-parse HEAD)"

git checkout -q main
"$SIGN" work~1 >/dev/null 2>&1
check "refuses main" 1 $?

[ "$FAILURES" = 0 ] || { echo "$FAILURES failed"; exit 1; }
