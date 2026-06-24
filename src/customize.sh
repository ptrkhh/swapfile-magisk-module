#!/system/bin/sh
# customize.sh — sourced by the Magisk module installer. @SIZE_MB@ is stamped by build.sh.
SKIPUNZIP=0
SWAPFILE=/data/swapfile_magisk.img
STATEDIR=/data/adb/swapfile_magisk
SWAP_PRIO=153
SIZE_MB=@SIZE_MB@
# Magisk's busybox swapon is built WITHOUT FEATURE_SWAPON_PRI (no -p option),
# and bare `swapon` resolves to it in the module-script PATH. Use toybox's
# swapon by absolute path, which supports -p (required for the offload priority).
SWAPON=/system/bin/swapon

abort_clean() { ui_print "! $1"; rm -f "$SWAPFILE" 2>/dev/null; abort "  install aborted"; }

# 0. Context guard — pinhelper needs the live system linker.
[ "$BOOTMODE" = true ] || abort "! Install from the Magisk app (normal boot), not recovery"
[ -e /system/bin/linker64 ] || abort "! /system/bin/linker64 missing (recovery?)"

# 1. Permissions.
set_perm "$MODPATH/pinhelper" 0 0 0755

# 2. Refuse if a foreign (non-zram, non-ours) swap is already active.
if awk -v sf="$SWAPFILE" 'NR>1 && $1 !~ /^\/dev\/(block\/)?zram[0-9]+$/ && $1 != sf {f=1} END{exit f?0:1}' /proc/swaps; then
  abort "! Another swap is already active; refusing to add a second"
fi

# 3. F2FS-only.
DFS=$(awk '$2=="/data"{print $3; exit}' /proc/mounts)
[ "$DFS" = f2fs ] || abort "! /data is '$DFS', not f2fs; this module is F2FS-only"

# 4. Existing swapfile: reuse if same size, else recreate.
RECREATE=1
if [ -e "$SWAPFILE" ]; then
  if awk -v sf="$SWAPFILE" 'NR>1 && $1==sf{a=1} END{exit a?0:1}' /proc/swaps; then
    swapoff "$SWAPFILE" 2>/dev/null || abort "! Existing swapfile active and busy; cannot modify"
  fi
  CUR_MB=$(( $(stat -c %s "$SWAPFILE") / 1048576 ))
  if [ "$CUR_MB" = "$SIZE_MB" ]; then
    ui_print "- Reusing existing ${SIZE_MB} MB swapfile"; RECREATE=0
  else
    ui_print "- Resizing swapfile ${CUR_MB} MB -> ${SIZE_MB} MB"; rm -f "$SWAPFILE"
  fi
fi

# 5/6. Allocate (only when (re)creating).
if [ "$RECREATE" = 1 ]; then
  # Parse Available robustly: busybox df wraps the long /dev/block/by-name path
  # onto its own line, so a fixed NR==2/$4 breaks. The last line always carries
  # the numeric row; Available is the 3rd-from-last field (… Available Use% Mounted).
  AVAIL=$(df -k /data | awk 'END{print $(NF-2)}')
  NEED=$(( (SIZE_MB + 512) * 1024 ))
  [ "$AVAIL" -ge "$NEED" ] || abort "! Not enough free space on /data (need ~$((SIZE_MB+512)) MB, have $((AVAIL/1024)) MB)"
  truncate -s 0 "$SWAPFILE"                || abort_clean "truncate failed"
  "$MODPATH/pinhelper" "$SWAPFILE"         || abort_clean "F2FS pin failed"
  fallocate -l "${SIZE_MB}M" "$SWAPFILE"   || abort_clean "fallocate failed"
  ACT_MB=$(( $(stat -c %s "$SWAPFILE") / 1048576 ))
  [ "$ACT_MB" = "$SIZE_MB" ]               || abort_clean "allocation mismatch (${ACT_MB} != ${SIZE_MB} MB)"
fi

chmod 600 "$SWAPFILE"
mkswap "$SWAPFILE" >/dev/null 2>&1         || abort_clean "mkswap failed"

# 7. Smoke test: swapon must succeed AND honor -p.
"$SWAPON" -p "$SWAP_PRIO" "$SWAPFILE"      || abort_clean "swapon smoke test failed (no F2FS swap backport on this kernel?)"
PRI=$(awk -v sf="$SWAPFILE" 'NR>1 && $1==sf{print $5}' /proc/swaps)
swapoff "$SWAPFILE" 2>/dev/null
[ "$PRI" = "$SWAP_PRIO" ]                  || abort_clean "swapon ignored -p (got '$PRI'); busybox lacks FEATURE_SWAPON_PRI"

# 8. State dir; leave swap OFF (the boot monitor attaches it under pressure).
mkdir -p "$STATEDIR"; chmod 700 "$STATEDIR"
ui_print "- Swapfile ready (${SIZE_MB} MB); attaches automatically under memory pressure"
