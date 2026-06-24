#!/system/bin/sh
# swap-monitor.sh — ONE-SHOT. Watches memory PSI; on sustained pressure it attaches
# the swapfile ABOVE zram (offload) so flash frees physical RAM and lmkd stops
# killing apps, then EXITS. By design we never detach (reboot to reset), so there
# is nothing to poll for afterward — no periodic loop, no battery cost, and the
# whole runaway-swapoff bug class is impossible.
MODDIR=${0%/*}
STATEDIR=/data/adb/swapfile_magisk
. "$MODDIR/lib/swap-logic.sh"

LOCKD="$STATEDIR/monitor.lock.d"
LOG="$STATEDIR/monitor.log"
POLL=5
HOLD=2
SWAPON=/system/bin/swapon   # toybox: Magisk busybox swapon lacks -p

mkdir -p "$STATEDIR"; chmod 700 "$STATEDIR"
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

# Single-instance guard: atomic mkdir keyed by boot_id + PID. No signal trap (a
# TERM trap would make us unkillable). Stale lock reclaimed if boot_id differs
# (survived a reboot) or the PID is dead.
BOOTID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
if ! mkdir "$LOCKD" 2>/dev/null; then
  ob=$(cat "$LOCKD/bootid" 2>/dev/null); op=$(cat "$LOCKD/pid" 2>/dev/null)
  if [ "$ob" = "$BOOTID" ] && [ -n "$op" ] && kill -0 "$op" 2>/dev/null; then exit 0; fi
  rm -rf "$LOCKD"; mkdir "$LOCKD" 2>/dev/null || exit 0
fi
echo "$BOOTID" > "$LOCKD/bootid"; echo $$ > "$LOCKD/pid"

# Already attached (e.g. relaunch after a prior attach this boot)? Nothing to do.
if swap_is_on; then log "monitor: swap already on; exit"; rm -rf "$LOCKD"; exit 0; fi

log "monitor start: attach at PSI>$ATTACH_PSI OR zram>=${ZRAM_PCT}% (poll ${POLL}s, hold $HOLD), prio $SWAP_PRIO"
hold=0
while :; do
  PSI=$(read_psi); PSI=${PSI:-0}
  set -- $(read_zram);    ZU=${1:-0}; ZC=${2:-0}
  set -- $(read_meminfo); MT=${1:-0}; MA=${2:-0}; MU=$(( MT - MA ))
  if [ "$(decide_attach "$PSI" "$ZU" "$ZC" "$MU" "$MT")" = 1 ]; then
    hold=$((hold+1))
    if [ "$hold" -ge "$HOLD" ]; then
      if "$SWAPON" -p "$SWAP_PRIO" "$SWAPFILE"; then
        log "ATTACH psi=$PSI zram=${ZU}/${ZC} ram_used=${MU}/${MT} prio=$SWAP_PRIO — monitor exiting (no detach by design)"
      else
        log "ATTACH_FAIL rc=$? psi=$PSI"
      fi
      rm -rf "$LOCKD"
      exit 0
    fi
  else
    hold=0
  fi
  sleep "$POLL"
done
