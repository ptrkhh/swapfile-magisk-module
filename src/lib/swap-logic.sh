# lib/swap-logic.sh — pure helpers for the swap monitor. No side effects.
# Tunables (overridable by caller/tests before use):
: "${SWAPFILE:=/data/swapfile_magisk.img}"
: "${SWAP_PRIO:=153}"   # well above zram (offload); below 32767 max to avoid ties
: "${ATTACH_PSI:=60}"     # attach when PSI 'some avg10' exceeds this (rarely reached,
                          # measured peak ~44 — effectively makes zram% the trigger)
: "${ZRAM_PCT:=80}"       # OR zram is this % full (capacity gate, if zram exists)
: "${RAM_PCT:=80}"        # OR physical RAM is this % full (capacity gate, no zram)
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

# Echo "zram_used zram_cap" (KB), summed over all zram devices ("0 0" if none).
read_zram() {
  awk 'NR>1 && $1 ~ /^\/dev\/(block\/)?zram[0-9]+$/ {u+=$4; c+=$3} END{printf "%d %d\n", u+0, c+0}' "$SWAPS"
}

# decide_attach psi zram_used zram_cap ram_used ram_total -> echoes 1/0.
# Attach when EITHER memory PSI spikes above ATTACH_PSI (sudden thrashing — the
# burst case lmkd kills on) OR the primary swap capacity is filling: zram >=
# ZRAM_PCT full if zram exists, else physical RAM >= RAM_PCT full. The capacity
# gate catches gradual fills (PSI lags there — it only spikes once zram saturates);
# the PSI gate catches fast bursts. Whichever trips first attaches the file.
decide_attach() {
  awk -v psi="$1" -v zu="$2" -v zc="$3" -v mu="$4" -v mt="$5" \
      -v t="$ATTACH_PSI" -v zp="$ZRAM_PCT" -v rp="$RAM_PCT" 'BEGIN{
    psi_hi = (psi+0 > t)
    cap_hi = (zc > 0) ? (zu*100 >= zp*zc) : (mt > 0 && mu*100 >= rp*mt)
    print (psi_hi || cap_hi) ? 1 : 0
  }'
}

# swap_is_on -> exit 0 if $SWAPFILE listed in $SWAPS, else 1.
swap_is_on() {
  awk -v sf="$SWAPFILE" 'NR>1 && $1==sf {f=1} END{exit f?0:1}' "$SWAPS"
}
