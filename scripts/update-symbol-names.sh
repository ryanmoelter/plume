#!/bin/bash
# Regenerates the SF Symbol names the icon name field searches, from this Mac's
# own symbol catalog. Run it on the newest macOS available: a symbol newer than
# this Mac is missing from its catalog. Only names are written.
#
#   scripts/update-symbol-names.sh

set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
list="$root/Plume/Resources/Symbols/symbol-names.txt"
catalog=/System/Library/PrivateFrameworks/SFSymbols.framework/Versions/A/Resources/CoreGlyphs.bundle/Contents/Resources/name_availability.plist

[ -r "$catalog" ] || { echo "error: no symbol catalog at $catalog" >&2; exit 1; }

new="$(mktemp)"
trap 'rm -f "$new"' EXIT
plutil -convert json -o - "$catalog" \
  | python3 -c 'import json, sys; print("\n".join(sorted(json.load(sys.stdin)["symbols"])))' > "$new"
[ "$(wc -l < "$new")" -gt 1000 ] || { echo "error: the catalog's format changed; nothing written" >&2; exit 1; }

if [ -f "$list" ]; then
  echo "Added:   $(LC_ALL=C comm -13 "$list" "$new" | wc -l | tr -d ' ')"
  removed="$(LC_ALL=C comm -23 "$list" "$new")"
  if [ -n "$removed" ]; then
    echo "error: this Mac's catalog lacks names the list has; run this on a newer macOS:" >&2
    echo "$removed" >&2
    exit 1
  fi
fi

mkdir -p "$(dirname "$list")"
cp "$new" "$list"
chmod 644 "$list"
echo "Total:   $(wc -l < "$list" | tr -d ' ') names from macOS $(sw_vers -productVersion)"
