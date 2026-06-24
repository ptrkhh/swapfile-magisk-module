#!/system/bin/sh
# uninstall.sh — run by the Magisk app on module removal.
SWAPFILE=/data/swapfile_magisk.img
STATEDIR=/data/adb/swapfile_magisk

# Bounded swapoff: a large attached file can be slow to read back. If it doesn't
# finish, leave the file in place (deleting an active swap leaks the space) — a
# reboot detaches it, then the file can be removed manually.
timeout 60 swapoff "$SWAPFILE" 2>/dev/null
if awk -v sf="$SWAPFILE" 'NR>1 && $1==sf{a=1} END{exit a?0:1}' /proc/swaps; then
  echo "$(date '+%F %T') UNINSTALL: swapoff failed/busy; reboot then delete $SWAPFILE manually" >>"$STATEDIR/monitor.log"
else
  rm -f "$SWAPFILE"
fi
rm -rf "$STATEDIR"
