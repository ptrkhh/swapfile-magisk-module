#!/system/bin/sh
# service.sh — boot (late_start). Launch the one-shot PSI monitor that attaches the
# swapfile (offload) on first sustained memory pressure. No zram changes: the file's
# high priority alone (above zram) gives offload once attached.
MODDIR=${0%/*}
STATEDIR=/data/adb/swapfile_magisk
SWAPFILE=/data/swapfile_magisk.img
mkdir -p "$STATEDIR"; chmod 700 "$STATEDIR"

# Wait (bounded) for the swapfile to appear in case /data decrypt lags.
i=0
while [ ! -e "$SWAPFILE" ] && [ "$i" -lt 60 ]; do sleep 1; i=$((i+1)); done
[ -e "$SWAPFILE" ] || { echo "$(date '+%F %T') service: swapfile missing, not starting" >>"$STATEDIR/monitor.log"; exit 0; }

if command -v setsid >/dev/null 2>&1; then
  exec setsid sh "$MODDIR/swap-monitor.sh" </dev/null >>"$STATEDIR/monitor.log" 2>&1 &
else
  ( nohup sh "$MODDIR/swap-monitor.sh" </dev/null >>"$STATEDIR/monitor.log" 2>&1 & ) &
fi
