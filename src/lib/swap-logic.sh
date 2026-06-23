# lib/swap-logic.sh — pure parse + decide helpers. No swap side effects.
# Tunables (overridable by caller/tests before use):
: "${SWAPFILE:=/data/swapfile_magisk.img}"
: "${SWAP_PRIO:=9173}"
: "${ATTACH_PSI:=10}"     # attach when PSI memory 'some avg10' exceeds this (Task A)
: "${DETACH_PSI:=1}"      # detach only once 'some avg10' falls below this (Task B)
: "${MARGIN_PCT:=130}"    # detach RAM-headroom safety margin (Task B)
: "${MEMINFO:=/proc/meminfo}"
: "${SWAPS:=/proc/swaps}"
: "${PSIMEM:=/proc/pressure/memory}"

# Echo "MemTotal MemAvailable" (KB).
read_meminfo() {
  awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{print t, a}' "$MEMINFO"
}

# Echo "zram_cap zram_used file_used" (KB). zram rows summed; file row exact-match.
read_swaps() {
  awk -v sf="$SWAPFILE" '
    NR==1 { next }
    {
      if ($1 ~ /^\/dev\/(block\/)?zram[0-9]+$/) { zc += $3; zu += $4 }
      else if ($1 == sf)                        { fu = $4 }
    }
    END { printf "%d %d %d\n", zc, zu, fu }
  ' "$SWAPS"
}

# Echo PSI memory 'some avg10' (float: % of last 10s with >=1 task stalled on
# memory). Empty if PSI unavailable -> callers treat as 0.
read_psi() {
  awk '/^some /{for(i=1;i<=NF;i++) if($i ~ /^avg10=/){sub(/avg10=/,"",$i); print $i; exit}}' "$PSIMEM" 2>/dev/null
}

# decide_attach psi_avg10 -> echoes 1/0
# Attach when memory PSI exceeds ATTACH_PSI — the thrashing/stall signal lmkd
# itself kills on. Idle-safe: PSI ~0 at idle even when MemAvailable is low, so
# swap engages only under genuine pressure (not this device's tight baseline).
decide_attach() {
  awk -v psi="$1" -v t="$ATTACH_PSI" 'BEGIN{ print (psi+0 > t) ? 1 : 0 }'
}

# decide_detach psi_avg10 file_used MemAvailable -> echoes 1/0
# Detach only once pressure has cleared (PSI < DETACH_PSI) AND physical RAM can
# absorb the file's resident pages (swapoff reads them back into RAM). The PSI
# hysteresis band [DETACH_PSI, ATTACH_PSI] prevents attach/detach flapping.
decide_detach() {
  awk -v psi="$1" -v fu="$2" -v ma="$3" -v mp="$MARGIN_PCT" -v t="$DETACH_PSI" 'BEGIN{
    cleared = (psi+0 < t)
    safe = (fu==0 || 100*ma > mp*fu)
    print (cleared && safe) ? 1 : 0
  }'
}

# swap_is_on -> exit 0 if $SWAPFILE listed in $SWAPS, else 1
swap_is_on() {
  awk -v sf="$SWAPFILE" 'NR>1 && $1==sf {f=1} END{exit f?0:1}' "$SWAPS"
}
