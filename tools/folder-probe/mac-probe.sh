#!/bin/bash
# The Mac half of the Spike app's "6. Library folder" checks (docs/LIBRARY-FORMAT-PLAN.md,
# spike 2). Point it at the same folder you picked on the iPhone (the one that contains
# "Lightsmith Probe"), e.g. ~/Library/CloudStorage/GoogleDrive-you@example.com/My\ Drive/Lightsmith
# or ~/Library/Mobile\ Documents/com~apple~CloudDocs/Lightsmith.
#
#   mac-probe.sh once  <folder>   write the shared record once as "mac" (latency: Watch on the phone)
#   mac-probe.sh race  <folder>   write it 10x fast; tap "Write shared record 10x fast" on the phone
#                                 at the same moment, then "Scan for conflicts" on both sides
#   mac-probe.sh order <folder>   write a new record, then a 34 MB original right after: does the
#                                 record reach the phone first? (Watch on the phone)
#   mac-probe.sh scan  <folder>   list conflict copies by name, and the shared record's contents
set -euo pipefail

cmd=${1:-}; root=${2:-}
[[ -n "$cmd" && -d "$root" ]] || { sed -n 2,14p "$0"; exit 1; }
probe="$root/Lightsmith Probe"
shared="$probe/DSCF0001.keepers/variant-shared.json"
mkdir -p "$(dirname "$shared")"

now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }

write_shared() {
  # Atomic, like the app: temp file, then rename over the record.
  local tmp="$shared.tmp.$$"
  printf '{"device":"mac","seq":%d,"written":%s}' "$1" "$(now)" > "$tmp"
  mv -f "$tmp" "$shared"
}

case "$cmd" in
  once)
    write_shared 1; echo "Wrote $(cat "$shared")" ;;
  race)
    for i in $(seq 1 10); do write_shared "$i"; sleep 0.3; done
    echo "Wrote 10x; last: $(cat "$shared")" ;;
  order)
    name="DSCF$(date +%H%M%S)"
    mkdir -p "$probe/$name.keepers"
    printf '{"key":"%s","written":%s}' "$name" "$(now)" > "$probe/$name.keepers/item.json"
    echo "$(date +%T) wrote $name.keepers/item.json"
    head -c $((34 * 1048576)) /dev/urandom > "$probe/$name.RAF"
    echo "$(date +%T) wrote $name.RAF (34 MB)" ;;
  scan)
    echo "Conflict copies by name:"
    find "$probe" -iname '* (*' -o -iname '*conflict*' -o -iname '*copy*' | sed "s|$probe/|  |" || true
    echo "Shared record: $(cat "$shared" 2>/dev/null || echo missing)" ;;
  *)
    sed -n 2,14p "$0"; exit 1 ;;
esac
