#!/system/bin/sh
# swap-daemon.sh — poll loop; attaches/detaches the swapfile. Launched by service.sh.
MODDIR=${0%/*}
STATEDIR=/data/adb/swapfile_magisk
. "$MODDIR/lib/swap-logic.sh"

LOCK="$STATEDIR/daemon.lock"
INFLIGHT="$STATEDIR/swapoff.inflight"
LOG="$STATEDIR/daemon.log"
LOGMAX=262144
POLL=30
HOLD=2

mkdir -p "$STATEDIR"; chmod 700 "$STATEDIR"

# Single-instance guard.
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK"
  flock -n 9 || { echo "$(date '+%F %T') exit: lock held"; exit 0; }
else
  # Fallback: atomic mkdir lock with stale-PID cleanup.
  if ! mkdir "$LOCK.d" 2>/dev/null; then
    op=$(cat "$LOCK.d/pid" 2>/dev/null)
    if [ -n "$op" ] && kill -0 "$op" 2>/dev/null; then echo "exit: lock held"; exit 0; fi
    rm -rf "$LOCK.d"; mkdir "$LOCK.d" 2>/dev/null || exit 0
  fi
  echo $$ > "$LOCK.d/pid"
fi

_rotate() {
  sz=$(stat -c %s "$LOG" 2>/dev/null || echo 0)
  [ "$sz" -gt "$LOGMAX" ] && mv -f "$LOG" "$LOG.1" 2>/dev/null
}
log() { echo "$(date '+%F %T') $*"; _rotate; }

# Magisk busybox swapon lacks FEATURE_SWAPON_PRI (no -p); bare `swapon` resolves
# to it in the module PATH. Use toybox's by absolute path for the -p priority.
SWAPON=/system/bin/swapon

# Side-effecting swap ops; honor DRY_RUN for manual fixture testing.
do_swapon()  { [ -n "${DRY_RUN:-}" ] && return 0; "$SWAPON" -p "$SWAP_PRIO" "$SWAPFILE"; }
do_swapoff() { [ -n "${DRY_RUN:-}" ] && return 0; timeout 60 swapoff "$SWAPFILE"; }

log "START prio=$SWAP_PRIO file=$SWAPFILE poll=${POLL}s hold=$HOLD"
a_hold=0; d_hold=0
while :; do
  set -- $(read_meminfo); MT=${1:-0}; MA=${2:-0}; RU=$(( MT - MA ))
  set -- $(read_swaps);  ZC=${1:-0}; ZU=${2:-0}; FU=${3:-0}

  if swap_is_on; then
    a_hold=0
    if [ ! -e "$INFLIGHT" ] && [ "$(decide_detach "$FU" "$MA")" = 1 ]; then
      d_hold=$((d_hold+1))
      if [ "$d_hold" -ge "$HOLD" ]; then
        log "DETACH ram_used=$RU memavail=$MA zram_used=$ZU zram_cap=$ZC file_used=$FU"
        ( : >"$INFLIGHT"
          if do_swapoff; then :; else echo "$(date '+%F %T') DETACH_FAIL rc=$?" >>"$LOG"; fi
          rm -f "$INFLIGHT" ) &
        d_hold=0
      fi
    else
      d_hold=0
    fi
  else
    d_hold=0
    if [ "$(decide_attach "$RU" "$ZU" "$MT" "$ZC")" = 1 ]; then
      a_hold=$((a_hold+1))
      if [ "$a_hold" -ge "$HOLD" ]; then
        if do_swapon; then
          log "ATTACH ram_used=$RU memavail=$MA zram_used=$ZU zram_cap=$ZC file_used=$FU"
        else
          log "ATTACH_FAIL rc=$?"
        fi
        a_hold=0
      fi
    else
      a_hold=0
    fi
  fi
  sleep "$POLL"
done
