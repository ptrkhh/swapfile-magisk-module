#!/system/bin/sh
# swap-daemon.sh — poll loop; attaches/detaches the swapfile. Launched by service.sh.
MODDIR=${0%/*}
STATEDIR=/data/adb/swapfile_magisk
. "$MODDIR/lib/swap-logic.sh"

LOCKD="$STATEDIR/daemon.lock.d"
INFLIGHT="$STATEDIR/swapoff.inflight"
LOG="$STATEDIR/daemon.log"
LOGMAX=262144
POLL=5
HOLD=2

mkdir -p "$STATEDIR"; chmod 700 "$STATEDIR"

# Single-instance guard via atomic mkdir (portable). The util-linux `flock -n FD`
# idiom is unreliable on Android — toybox/busybox flock returned EBADF on the
# inherited fd. We deliberately set NO signal trap: trapping TERM would make the
# daemon unkillable (handler runs, loop resumes), spawning duplicates. A stale
# lock is reclaimed when its boot_id differs (survived a reboot — PID could be
# reused) or its recorded PID is dead.
BOOTID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
if ! mkdir "$LOCKD" 2>/dev/null; then
  ob=$(cat "$LOCKD/bootid" 2>/dev/null)
  op=$(cat "$LOCKD/pid" 2>/dev/null)
  if [ "$ob" = "$BOOTID" ] && [ -n "$op" ] && kill -0 "$op" 2>/dev/null; then
    echo "$(date '+%F %T') exit: live daemon (pid $op) holds the lock"; exit 0
  fi
  rm -rf "$LOCKD"; mkdir "$LOCKD" 2>/dev/null || { echo "$(date '+%F %T') exit: lock race"; exit 0; }
fi
echo "$BOOTID" > "$LOCKD/bootid"; echo $$ > "$LOCKD/pid"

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
  PSI=$(read_psi); PSI=${PSI:-0}

  if swap_is_on; then
    a_hold=0
    if [ ! -e "$INFLIGHT" ] && [ "$(decide_detach "$PSI" "$FU" "$MA")" = 1 ]; then
      d_hold=$((d_hold+1))
      if [ "$d_hold" -ge "$HOLD" ]; then
        log "DETACH psi=$PSI memavail=$MA file_used=$FU zram_used=$ZU"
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
    if [ "$(decide_attach "$PSI")" = 1 ]; then
      a_hold=$((a_hold+1))
      if [ "$a_hold" -ge "$HOLD" ]; then
        if do_swapon; then
          log "ATTACH psi=$PSI memavail=$MA ram_used=$RU zram_used=$ZU zram_cap=$ZC"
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
