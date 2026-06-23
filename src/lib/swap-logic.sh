# lib/swap-logic.sh — pure parse + decide helpers. No swap side effects.
# Tunables (overridable by caller/tests before use):
: "${SWAPFILE:=/data/swapfile_magisk.img}"
: "${SWAP_PRIO:=9173}"
: "${ATTACH_PCT:=85}"     # combined-pressure threshold (Task A)
: "${ZRAM_SAT_PCT:=90}"   # zram-saturation sub-gate (Task A)
: "${MARGIN_PCT:=130}"    # detach RAM-headroom margin (Task B)
: "${MEMINFO:=/proc/meminfo}"
: "${SWAPS:=/proc/swaps}"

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
