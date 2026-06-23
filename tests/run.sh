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

# read_psi: echoes 'some avg10'
PSIMEM="$HERE/fixtures/psi_high"; ok "psi_high"  "$(read_psi)" "25.00"
PSIMEM="$HERE/fixtures/psi_idle"; ok "psi_idle"  "$(read_psi)" "0.02"

# decide_attach psi_avg10 -> 1/0 (attach when > ATTACH_PSI=10)
ok "attach: psi 25"            "$(decide_attach 25.00)" "1"
ok "attach: psi 0.02"         "$(decide_attach 0.02)" "0"
ok "attach: psi 10 (==)"      "$(decide_attach 10.00)" "0"
ok "attach: psi 10.01"        "$(decide_attach 10.01)" "1"

# decide_detach psi_avg10 file_used MemAvailable -> 1/0 (DETACH_PSI=1, MARGIN=130)
ok "detach: cleared+safe"     "$(decide_detach 0.5 1000000 2000000)" "1"
ok "detach: not cleared"      "$(decide_detach 5 0 2000000)" "0"
ok "detach: cleared unsafe"   "$(decide_detach 0.5 2000000 1000000)" "0"
ok "detach: empty cleared"    "$(decide_detach 0.2 0 100000)" "1"

# swap_is_on uses $SWAPS
SWAPS="$HERE/fixtures/swaps_zram_full" ; swap_is_on ; ok "swap_is_on: present" "$?" "0"
SWAPS="$HERE/fixtures/swaps_none"      ; swap_is_on ; ok "swap_is_on: absent"  "$?" "1"
SWAPS="$HERE/fixtures/swaps_zram_full"

echo "----"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
