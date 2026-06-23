# lib/swap-logic.sh — pure helpers for the swap monitor. No side effects.
# Tunables (overridable by caller/tests before use):
: "${SWAPFILE:=/data/swapfile_magisk.img}"
: "${SWAP_PRIO:=153}"   # well above zram (offload); below 32767 max to avoid ties
: "${ATTACH_PSI:=20}"     # attach when PSI memory 'some avg10' exceeds this
: "${MEMINFO:=/proc/meminfo}"
: "${PSIMEM:=/proc/pressure/memory}"
: "${SWAPS:=/proc/swaps}"

# Echo "MemTotal MemAvailable" (KB). Used only for the attach log line.
read_meminfo() {
  awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{print t, a}' "$MEMINFO"
}

# Echo PSI memory 'some avg10' (float: % of last 10s with >=1 task stalled on
# memory). Empty if PSI unavailable -> callers treat as 0.
read_psi() {
  awk '/^some /{for(i=1;i<=NF;i++) if($i ~ /^avg10=/){sub(/avg10=/,"",$i); print $i; exit}}' "$PSIMEM" 2>/dev/null
}

# Echo "zram_used zram_cap" (KB), summed over all zram devices ("0 0" if none).
read_zram() {
  awk 'NR>1 && $1 ~ /^\/dev\/(block\/)?zram[0-9]+$/ {u+=$4; c+=$3} END{printf "%d %d\n", u+0, c+0}' "$SWAPS"
}

# decide_attach psi_avg10 -> echoes 1/0. Attach when PSI exceeds ATTACH_PSI — the
# thrashing/stall signal lmkd kills on. Idle-safe: PSI ~0 at idle even when
# MemAvailable is low (this device idles ~18% free). A higher threshold lets zram
# fill more before flash engages (less flash use); too high risks attaching after
# lmkd starts killing. read_zram is logged at attach to help tune this.
decide_attach() {
  awk -v psi="$1" -v t="$ATTACH_PSI" 'BEGIN{ print (psi+0 > t) ? 1 : 0 }'
}

# swap_is_on -> exit 0 if $SWAPFILE listed in $SWAPS, else 1.
swap_is_on() {
  awk -v sf="$SWAPFILE" 'NR>1 && $1==sf {f=1} END{exit f?0:1}' "$SWAPS"
}
