#!/bin/bash
# Deletes the throwaway UserDefaults plists PlumeTests leaves in
# ~/Library/Preferences. Every name it matches ends in a UUID, so it never
# touches a real app's domain. Files newer than an hour are skipped, since a
# test run still in progress may own them.
#
#   scripts/clean-test-defaults.sh            # count what would go
#   scripts/clean-test-defaults.sh --delete   # delete it

set -euo pipefail

prefs="$HOME/Library/Preferences"
uuid='[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
named="^([A-Za-z.]*[Tt]ests?[A-Za-z.]*|plume-[a-z-]+|SlashCommandMemory|StaleBench|ZZInjectProbe|zz\.scratchprobe)[-.]${uuid}\.plist\$"
bare="^${uuid}\.plist\$"

cd "$prefs"
old=$(find . -maxdepth 1 -name '*.plist' -mmin +60 | sed 's|^\./||')

matched=$(printf '%s\n' "$old" | grep -E "$named" || true)

# A bare-UUID plist is LastOpenTaskTests' only if it holds nothing but its keys.
bare_matched=$(printf '%s\n' "$old" | grep -E "$bare" | python3 -c '
import plistlib, sys
allowed = {"lastOpenTaskID", "lastSelectedTaskID"}
for name in sys.stdin.read().split():
    try:
        with open(name, "rb") as f:
            keys = set(plistlib.load(f))
    except Exception:
        continue
    if keys <= allowed:
        print(name)
')

all=$(printf '%s\n' "$matched"$'\n'"$bare_matched" | sed '/^$/d')
count=$(printf '%s\n' "$all" | sed '/^$/d' | wc -l | tr -d ' ')

if [[ "${1:-}" != "--delete" ]]; then
  echo "$count test plists older than an hour in $prefs. Re-run with --delete to remove them."
  exit 0
fi

printf '%s\n' "$all" | sed '/^$/d' | xargs -n 500 rm -f
killall cfprefsd 2>/dev/null || true
echo "Deleted $count test plists."
