#!/system/bin/sh
# uninstall.sh — run by the Magisk app on module removal.
SWAPFILE=/data/swapfile_magisk.img
STATEDIR=/data/adb/swapfile_magisk

swapoff "$SWAPFILE" 2>/dev/null
# Only delete if no longer active — removing an active swap's dentry leaks the space.
if awk -v sf="$SWAPFILE" 'NR>1 && $1==sf{a=1} END{exit a?0:1}' /proc/swaps; then
  echo "$(date '+%F %T') UNINSTALL swapoff failed; leaving $SWAPFILE in place" >>"$STATEDIR/daemon.log"
else
  rm -f "$SWAPFILE"
fi
rm -rf "$STATEDIR"
