#!/system/bin/sh
# service.sh — runs at late_start (post /data decrypt+mount). Launch daemon detached.
MODDIR=${0%/*}
STATEDIR=/data/adb/swapfile_magisk
SWAPFILE=/data/swapfile_magisk.img
mkdir -p "$STATEDIR"; chmod 700 "$STATEDIR"

# Wait (bounded) for the swapfile to appear in case /data decrypt lags.
i=0
while [ ! -e "$SWAPFILE" ] && [ "$i" -lt 60 ]; do sleep 1; i=$((i+1)); done
[ -e "$SWAPFILE" ] || { echo "$(date '+%F %T') service: swapfile missing, not starting" >>"$STATEDIR/daemon.log"; exit 0; }

if command -v setsid >/dev/null 2>&1; then
  exec setsid sh "$MODDIR/swap-daemon.sh" </dev/null >>"$STATEDIR/daemon.log" 2>&1 &
else
  ( nohup sh "$MODDIR/swap-daemon.sh" </dev/null >>"$STATEDIR/daemon.log" 2>&1 & ) &
fi
