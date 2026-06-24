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

# read_zram: echoes "zram_used zram_cap"
SWAPS="$HERE/fixtures/swaps_zram_full"; ok "read_zram: full" "$(read_zram)" "5800000 6000000"
SWAPS="$HERE/fixtures/swaps_none";      ok "read_zram: none" "$(read_zram)" "0 0"

# decide_attach psi zram_used zram_cap ram_used ram_total -> 1/0
# (ATTACH_PSI=20, ZRAM_PCT=80, RAM_PCT=80)
ok "attach: psi spike"        "$(decide_attach 65 1000000 6000000 1000000 8000000)" "1"
ok "attach: zram 80%"         "$(decide_attach 5 4800000 6000000 1000000 8000000)" "1"
ok "attach: zram 79%"         "$(decide_attach 5 4700000 6000000 1000000 8000000)" "0"
ok "attach: no-zram RAM 80%"  "$(decide_attach 5 0 0 6400000 8000000)" "1"
ok "attach: no-zram RAM 79%"  "$(decide_attach 5 0 0 6300000 8000000)" "0"
ok "attach: all low"          "$(decide_attach 5 1000000 6000000 1000000 8000000)" "0"

# swap_is_on uses $SWAPS
SWAPS="$HERE/fixtures/swaps_zram_full" ; swap_is_on ; ok "swap_is_on: present" "$?" "0"
SWAPS="$HERE/fixtures/swaps_none"      ; swap_is_on ; ok "swap_is_on: absent"  "$?" "1"

echo "----"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
