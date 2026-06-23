#!/usr/bin/env bash
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
PASS=0; FAIL=0
ok()  { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — got '$2' want '$3'"; fi; }

# Point the lib at fixtures and a known swapfile path.
export SWAPFILE=/data/swapfile_magisk.img
. "$HERE/../src/lib/swap-logic.sh"

# read_meminfo: echoes "MemTotal MemAvailable"
MEMINFO="$HERE/fixtures/meminfo_high"; ok "meminfo_high" "$(read_meminfo)" "8000000 800000"
MEMINFO="$HERE/fixtures/meminfo_low";  ok "meminfo_low"  "$(read_meminfo)" "8000000 6000000"

# read_swaps: echoes "zram_cap zram_used file_used"
SWAPS="$HERE/fixtures/swaps_zram_full"; ok "swaps_full" "$(read_swaps)" "6000000 5800000 1000000"
SWAPS="$HERE/fixtures/swaps_none";      ok "swaps_none" "$(read_swaps)" "0 0 0"

# decide_attach RAM_used zram_used MemTotal zram_cap -> 1/0
ok "attach: pressure+sat"      "$(decide_attach 7000000 5800000 8000000 6000000)" "1"
ok "attach: pressure no-sat"   "$(decide_attach 12000000 1000000 8000000 6000000)" "0"
ok "attach: no-zram pressure"  "$(decide_attach 7200000 0 8000000 0)" "1"
ok "attach: low pressure"      "$(decide_attach 1000000 0 8000000 0)" "0"

# decide_detach file_used MemAvailable -> 1/0
ok "detach: empty file"        "$(decide_detach 0 100000)" "1"
ok "detach: ample headroom"    "$(decide_detach 1000000 2000000)" "1"
ok "detach: insufficient RAM"  "$(decide_detach 2000000 1000000)" "0"

# swap_is_on uses $SWAPS
SWAPS="$HERE/fixtures/swaps_zram_full" ; swap_is_on ; ok "swap_is_on: present" "$?" "0"
SWAPS="$HERE/fixtures/swaps_none"      ; swap_is_on ; ok "swap_is_on: absent"  "$?" "1"
SWAPS="$HERE/fixtures/swaps_zram_full"

echo "----"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
