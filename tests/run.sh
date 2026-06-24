#!/usr/bin/env bash
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
PASS=0; FAIL=0
ok()  { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — got '$2' want '$3'"; fi; }

export SWAPFILE=/data/swapfile_magisk.img
. "$HERE/../src/lib/swap-logic.sh"

# read_meminfo: echoes "MemTotal MemAvailable"
MEMINFO="$HERE/fixtures/meminfo_high"; ok "meminfo_high" "$(read_meminfo)" "8000000 800000"
MEMINFO="$HERE/fixtures/meminfo_low";  ok "meminfo_low"  "$(read_meminfo)" "8000000 6000000"

# read_psi: echoes 'some avg10'
PSIMEM="$HERE/fixtures/psi_high"; ok "psi_high"  "$(read_psi)" "25.00"
PSIMEM="$HERE/fixtures/psi_idle"; ok "psi_idle"  "$(read_psi)" "0.02"

# read_zram: echoes "zram_used zram_cap"
SWAPS="$HERE/fixtures/swaps_zram_full"; ok "read_zram: full" "$(read_zram)" "5800000 6000000"
SWAPS="$HERE/fixtures/swaps_none";      ok "read_zram: none" "$(read_zram)" "0 0"

# decide_attach psi_avg10 -> 1/0 (attach when > ATTACH_PSI=10)
ok "attach: psi 25"      "$(decide_attach 25.00)" "1"
ok "attach: psi 0.02"    "$(decide_attach 0.02)" "0"
ok "attach: psi 10 (==)" "$(decide_attach 10.00)" "0"
ok "attach: psi 10.01"   "$(decide_attach 10.01)" "1"

# swap_is_on uses $SWAPS
SWAPS="$HERE/fixtures/swaps_zram_full" ; swap_is_on ; ok "swap_is_on: present" "$?" "0"
SWAPS="$HERE/fixtures/swaps_none"      ; swap_is_on ; ok "swap_is_on: absent"  "$?" "1"

echo "----"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
