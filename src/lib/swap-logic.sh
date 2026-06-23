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

# decide_attach RAM_used zram_used MemTotal zram_cap -> echoes 1/0
decide_attach() {
  awk -v ru="$1" -v zu="$2" -v mt="$3" -v zc="$4" \
      -v ap="$ATTACH_PCT" -v sp="$ZRAM_SAT_PCT" 'BEGIN{
    pressure = (100*(ru+zu) > ap*(mt+zc))
    sat = (zc==0) ? 1 : (100*zu > sp*zc)
    print (pressure && sat) ? 1 : 0
  }'
}

# decide_detach file_used MemAvailable -> echoes 1/0
decide_detach() {
  awk -v fu="$1" -v ma="$2" -v mp="$MARGIN_PCT" 'BEGIN{
    print (fu==0 || 100*ma > mp*fu) ? 1 : 0
  }'
}

# swap_is_on -> exit 0 if $SWAPFILE listed in $SWAPS, else 1
swap_is_on() {
  awk -v sf="$SWAPFILE" 'NR>1 && $1==sf {f=1} END{exit f?0:1}' "$SWAPS"
}
