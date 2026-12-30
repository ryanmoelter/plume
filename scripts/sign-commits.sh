#!/bin/bash
# Signs the current branch's unsigned commits, right before they reach main or a
# pull request. Commits made while working stay unsigned (CLAUDE.md, Commits).
#
# Usage: scripts/sign-commits.sh [<base>]    (default base: main)
#
# Every commit in <base>..HEAD keeps its tree, message, author and dates. The
# first unsigned commit and everything after it get new SHAs, so a branch cut
# from the old tip moves over with the `git rebase --onto` the script prints.
set -euo pipefail

fail() { echo "sign-commits: $*" >&2; exit 1; }

BASE="${1:-main}"
BRANCH="$(git symbolic-ref -q HEAD)" || fail "HEAD is detached; check out the branch to sign"
[ "$BRANCH" != refs/heads/main ] || fail "never rewrite main; sign the branch before merging it"
git rev-parse -q --verify "$BASE^{commit}" >/dev/null || fail "no such base: $BASE"
git config user.signingkey >/dev/null || fail "no user.signingkey is configured"

OLD_TIP="$(git rev-parse HEAD)"
MAP="$(mktemp -d)"
trap 'rm -rf "$MAP"' EXIT
signed=0

for commit in $(git rev-list --topo-order --reverse "$BASE..HEAD"); do
  parents=()
  moved=false
  for parent in $(git show -s --format=%P "$commit"); do
    if [ -f "$MAP/$parent" ]; then
      parent="$(cat "$MAP/$parent")"
      moved=true
    fi
    parents+=(-p "$parent")
  done
  case "$(git show -s --format=%G? "$commit")" in
    N | B) ;;
    *) $moved || continue ;;
  esac
  { IFS= read -r an; IFS= read -r ae; IFS= read -r ad
    IFS= read -r cn; IFS= read -r ce; IFS= read -r cd; IFS= read -r tree
  } < <(git show -s --date=raw --format='%an%n%ae%n%ad%n%cn%n%ce%n%cd%n%T' "$commit")
  git cat-file commit "$commit" | sed '1,/^$/d' | GIT_AUTHOR_NAME="$an" GIT_AUTHOR_EMAIL="$ae" GIT_AUTHOR_DATE="$ad" \
    GIT_COMMITTER_NAME="$cn" GIT_COMMITTER_EMAIL="$ce" GIT_COMMITTER_DATE="$cd" \
    git commit-tree -S ${parents[@]+"${parents[@]}"} "$tree" > "$MAP/$commit" \
    || fail "signing failed, and the branch is unchanged. Unlock 1Password and run this again."
  signed=$((signed + 1))
done

if [ "$signed" = 0 ]; then
  echo "every commit in $BASE..HEAD is already signed"
  exit 0
fi

NEW_TIP="$(cat "$MAP/$OLD_TIP")"
git diff --quiet "$OLD_TIP" "$NEW_TIP" || fail "the signed copy differs from $OLD_TIP; the branch is unchanged"
git update-ref -m "sign-commits" "$BRANCH" "$NEW_TIP" "$OLD_TIP"
echo "signed $signed commits: $(git rev-parse --short "$OLD_TIP") -> $(git rev-parse --short "$NEW_TIP")"
echo "move a branch cut from the old tip with: git rebase --onto $NEW_TIP $OLD_TIP <branch>"
