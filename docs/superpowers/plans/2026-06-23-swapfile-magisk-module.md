# Swapfile Magisk Module — Implementation Plan

> **⚠ HISTORICAL (2026-06-23).** This plan built a periodic PSI daemon with dynamic
> attach **and detach**. On-device testing then collapsed the design to a **one-shot
> "lazy offload" monitor** — see the **FINAL SHIPPED DESIGN** banner at the top of the
> reference spec. Key divergences from the steps below:
> - **`swap-daemon.sh` → `swap-monitor.sh`**: a one-shot that polls PSI, attaches the
>   file **above zram** (offload, `SWAP_PRIO=32766`) on sustained pressure, then
>   **exits**. No periodic loop after attach.
> - **All detach logic removed** (`decide_detach`, `read_swaps`, RAM/zram math). The
>   reset is a reboot. Reason: swapoff of a large high-priority file can't drain under
>   pressure (it refills/OOMs).
> - **Trigger is PSI** (`/proc/pressure/memory some avg10 > 10`), never free-RAM or
>   combined/zram-saturation. Overflow / zram-first was proven not to prevent kills.
> The task list below is kept for provenance (pin helper, install flow, build, the
> busybox/toybox fixes are all still accurate); ignore its daemon/detach specifics.

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A Magisk-format module that creates a pinned F2FS swapfile and runs a daemon that attaches it above zram under memory pressure and detaches it when physical RAM frees, built as 2/4/8 GB variants from one source.

**Architecture:** All decision logic and `/proc` parsing live in a sourceable, side-effect-free `lib/swap-logic.sh` (unit-tested with fixtures, no root). The daemon (`swap-daemon.sh`) is a thin loop that wires those pure functions to `swapon`/`swapoff` with a `flock` single-instance guard, a 2-poll anti-flap hold, and a backgrounded `timeout`-bounded `swapoff`. Install (`customize.sh`) pins + allocates + smoke-tests the file. A `build.sh` compiles the bionic `pinhelper` once and stamps the size constant into three zip variants.

**Tech Stack:** POSIX `sh` (busybox ash at runtime, Termux/bash for tests/build), `awk` for all arithmetic, C (one ~15-line `pinhelper` built with Termux's `aarch64-linux-android-clang`), Magisk module format.

**Reference spec:** `docs/superpowers/specs/2026-06-21-swapfile-magisk-module-design.md`

---

## File Structure

```
swapfile-magisk-module/
├── src/
│   ├── pin.c                     # F2FS pin ioctl helper (compiled to pinhelper)
│   ├── module.prop.in            # template; @SIZE_LABEL@ stamped per variant
│   ├── customize.sh              # install: pin+alloc+verify+smoke; @SIZE_MB@ stamped
│   ├── service.sh                # boot late_start: launch daemon detached
│   ├── swap-daemon.sh            # poll loop + state machine  [HISTORICAL → shipped as swap-monitor.sh, one-shot]
│   ├── lib/
│   │   └── swap-logic.sh         # PURE parse + decide functions (unit-tested)
│   └── META-INF/com/google/android/
│       ├── update-binary         # official Magisk module installer stub
│       └── updater-script        # "#MAGISK"
├── prebuilt/
│   └── pinhelper                 # compiled aarch64 bionic binary (build output)
├── tests/
│   ├── run.sh                    # test runner (no root)
│   └── fixtures/                 # sample /proc/meminfo & /proc/swaps
├── build/
│   └── build.sh                  # compiles pinhelper, emits 3 variant zips to dist/
├── dist/                         # build output (gitignored)
└── docs/superpowers/{specs,plans}/...
```

**Responsibilities:**
- `lib/swap-logic.sh` — the only file with the math; pure, testable, root-free.
- `swap-daemon.sh` — orchestration only (state, hold counters, logging, real swapon/swapoff).
- `customize.sh` — one-time install side effects.
- `build.sh` — reproducible artifacts; the only place `SIZE_MB` differs.

---

## Task 0: Preflight — confirm root provider & toolchain

**Files:** none (verification only)

- [ ] **Step 1: Confirm the cross-compiler and root**

Run:
```bash
command -v aarch64-linux-android-clang && su -c 'id' && su -c 'awk --version 2>/dev/null | head -1; command -v flock timeout setsid swapon mkswap fallocate truncate'
```
Expected: clang path prints; `id` shows `uid=0`; the applets resolve (paths or busybox-provided). Note which root manager is active (Magisk / KernelSU / APatch) — all accept Magisk-format modules + `customize.sh`; the scripts call applets bare and rely on the module-script busybox PATH, so the design is provider-agnostic.

- [ ] **Step 2: Record findings**

If any runtime applet (`flock`, `timeout`, `setsid`) is missing from the root manager's busybox, note it — Task 6/7 fallbacks (`mkdir`-lock, `nohup`) become required. Do not change the plan unless an applet is actually absent.

---

## Task 1: Repo scaffolding

**Files:**
- Create: `.gitignore`
- Create: `src/`, `src/lib/`, `src/META-INF/com/google/android/`, `tests/fixtures/`, `build/`, `prebuilt/` (via the files below)

- [ ] **Step 1: Write `.gitignore`**

Create `.gitignore`:
```
dist/
*.o
```
(Keep `prebuilt/pinhelper` committed once built, so the module is reproducible without a toolchain.)

- [ ] **Step 2: Commit**

```bash
git add .gitignore
git commit -m "chore: scaffold swapfile module repo"
```

---

## Task 2: pinhelper (F2FS pin binary)

**Files:**
- Create: `src/pin.c`
- Output: `prebuilt/pinhelper`

- [ ] **Step 1: Write `src/pin.c`**

```c
#include <stdio.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <linux/types.h>
/* F2FS_IOC_SET_PIN_FILE = _IOW(0xf5, 13, __u32) */
#define F2FS_IOC_SET_PIN_FILE _IOW(0xf5, 13, __u32)
int main(int argc, char **argv) {
  if (argc < 2) { fprintf(stderr, "usage: pinhelper <file>\n"); return 2; }
  int fd = open(argv[1], O_RDWR);
  if (fd < 0) { perror("open"); return 1; }
  /* Pin must be set on a zero-length file before allocation. */
  if (ftruncate(fd, 0) < 0) { perror("ftruncate"); close(fd); return 1; }
  __u32 set = 1;
  if (ioctl(fd, F2FS_IOC_SET_PIN_FILE, &set) < 0) { perror("ioctl pin"); close(fd); return 1; }
  printf("pinned ok\n");
  close(fd);
  return 0;
}
```

- [ ] **Step 2: Compile (bionic dynamic, aarch64)**

Run:
```bash
mkdir -p prebuilt && aarch64-linux-android-clang -O2 -o prebuilt/pinhelper src/pin.c && file prebuilt/pinhelper
```
Expected: `ELF 64-bit LSB pie executable, ARM aarch64 ... dynamically linked, interpreter /system/bin/linker64`.

- [ ] **Step 3: On-device functional test**

Run:
```bash
T=~/.pinhelper_test.img; su -c "
truncate -s 0 $T; $(pwd)/prebuilt/pinhelper $T; fallocate -l 32M $T; chmod 600 $T
mkswap $T >/dev/null 2>&1
swapon -p 9173 $T && grep -q pinhelper_test /proc/swaps && echo SWAPON_OK
awk -v sf=$T 'NR>1 && \$1==sf{print \"PRIO=\" \$5}' /proc/swaps
swapoff $T; rm -f $T"
```
Expected: `pinned ok`, `SWAPON_OK`, `PRIO=9173`.

- [ ] **Step 4: Commit**

```bash
git add src/pin.c prebuilt/pinhelper
git commit -m "feat: add F2FS pin helper (bionic aarch64)"
```

---

## Task 3: Pure logic library — metric parsing (TDD)

**Files:**
- Create: `src/lib/swap-logic.sh`
- Create: `tests/fixtures/meminfo_high`, `tests/fixtures/meminfo_low`, `tests/fixtures/swaps_zram_full`, `tests/fixtures/swaps_none`
- Create/Test: `tests/run.sh`

- [ ] **Step 1: Write fixtures**

Create `tests/fixtures/meminfo_high`:
```
MemTotal:        8000000 kB
MemFree:          200000 kB
MemAvailable:     800000 kB
```
Create `tests/fixtures/meminfo_low`:
```
MemTotal:        8000000 kB
MemFree:         5000000 kB
MemAvailable:    6000000 kB
```
Create `tests/fixtures/swaps_zram_full` (Filename Type Size Used Priority):
```
Filename				Type		Size	Used	Priority
/dev/block/zram0                        partition	6000000	5800000	-2
/data/swapfile_magisk.img               file		4194304	1000000	9173
```
Create `tests/fixtures/swaps_none`:
```
Filename				Type		Size	Used	Priority
```

- [ ] **Step 2: Write the failing test runner**

Create `tests/run.sh`:
```sh
#!/usr/bin/env bash
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
PASS=0; FAIL=0
ok()  { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 — got '$2' want '$3'"; fi; }

# Point the lib at fixtures and a known swapfile path.
export SWAPFILE=/data/swapfile_magisk.img
. "$HERE/../src/lib/swap-logic.sh"

# read_meminfo: echoes "MemTotal MemAvailable"
MEMINFO="$HERE/fixtures/meminfo_high" ok "meminfo_high" "$(read_meminfo)" "8000000 800000"
MEMINFO="$HERE/fixtures/meminfo_low"  ok "meminfo_low"  "$(read_meminfo)" "8000000 6000000"

# read_swaps: echoes "zram_cap zram_used file_used"
SWAPS="$HERE/fixtures/swaps_zram_full" ok "swaps_full" "$(read_swaps)" "6000000 5800000 1000000"
SWAPS="$HERE/fixtures/swaps_none"      ok "swaps_none" "$(read_swaps)" "0 0 0"

echo "----"; echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
```
Make executable: `chmod +x tests/run.sh`.

- [ ] **Step 3: Run to verify it fails**

Run: `bash tests/run.sh`
Expected: FAIL — `swap-logic.sh` does not exist / functions undefined.

- [ ] **Step 4: Write minimal `src/lib/swap-logic.sh` (parsing only)**

```sh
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
```

- [ ] **Step 5: Run to verify parsing tests pass**

Run: `bash tests/run.sh`
Expected: the 4 parsing assertions PASS (`FAIL=0`).

- [ ] **Step 6: Commit**

```bash
git add src/lib/swap-logic.sh tests/run.sh tests/fixtures
git commit -m "feat: add /proc parsing helpers with fixture tests"
```

---

## Task 4: Pure logic library — decisions (TDD)

**Files:**
- Modify: `src/lib/swap-logic.sh` (append decision functions)
- Modify: `tests/run.sh` (append assertions)

- [ ] **Step 1: Append failing decision assertions to `tests/run.sh`**

Insert before the `echo "----"` summary line:
```sh
# decide_attach RAM_used zram_used MemTotal zram_cap -> 1/0
ok "attach: pressure+sat"      "$(decide_attach 7000000 5800000 8000000 6000000)" "1"
ok "attach: pressure no-sat"   "$(decide_attach 12000000 1000000 8000000 6000000)" "0"
ok "attach: no-zram pressure"  "$(decide_attach 7200000 0 8000000 0)" "1"
ok "attach: low pressure"      "$(decide_attach 1000000 0 8000000 0)" "0"

# decide_detach file_used MemAvailable -> 1/0
ok "detach: empty file"        "$(decide_detach 0 100000)" "1"
ok "detach: ample headroom"    "$(decide_detach 1000000 2000000)" "1"
ok "detach: insufficient RAM"  "$(decide_detach 2000000 1000000)" "0"

# swap_is_on uses $SWAPS
SWAPS="$HERE/fixtures/swaps_zram_full" ; swap_is_on ; ok "swap_is_on: present" "$?" "0"
SWAPS="$HERE/fixtures/swaps_none"      ; swap_is_on ; ok "swap_is_on: absent"  "$?" "1"
SWAPS="$HERE/fixtures/swaps_zram_full"
```

- [ ] **Step 2: Run to verify it fails**

Run: `bash tests/run.sh`
Expected: FAIL — `decide_attach`/`decide_detach`/`swap_is_on` undefined.

- [ ] **Step 3: Append decision functions to `src/lib/swap-logic.sh`**

```sh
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
```

- [ ] **Step 4: Run to verify all tests pass**

Run: `bash tests/run.sh`
Expected: `FAIL=0` (all parsing + decision + state assertions PASS).

- [ ] **Step 5: Commit**

```bash
git add src/lib/swap-logic.sh tests/run.sh
git commit -m "feat: add attach/detach decision logic with tests"
```

---

## Task 5: Daemon loop

**Files:**
- Create: `src/swap-daemon.sh`

- [ ] **Step 1: Write `src/swap-daemon.sh`**

```sh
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

# Side-effecting swap ops; honor DRY_RUN for manual fixture testing.
do_swapon()  { [ -n "${DRY_RUN:-}" ] && return 0; swapon -p "$SWAP_PRIO" "$SWAPFILE"; }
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
```

- [ ] **Step 2: Syntax check**

Run: `sh -n src/swap-daemon.sh && echo SYNTAX_OK`
Expected: `SYNTAX_OK`.

- [ ] **Step 3: One-iteration dry-run with fixtures (root-free)**

Run (simulates high pressure + zram full, swap currently off → expect attach decision twice):
```bash
cd src && env DRY_RUN=1 SWAPFILE=/data/swapfile_magisk.img \
  MEMINFO=../tests/fixtures/meminfo_high \
  SWAPS=../tests/fixtures/swaps_none \
  POLL=0 sh -c '
    . ./lib/swap-logic.sh
    a=$(decide_attach 7200000 0 8000000 0); echo "attach_decision=$a"
  '; cd ..
```
Expected: `attach_decision=1`. (Full-loop integration is covered on-device in Task 10; this confirms the wiring inputs.)

- [ ] **Step 4: Commit**

```bash
git add src/swap-daemon.sh
git commit -m "feat: add swap daemon loop with flock guard and bounded swapoff"
```

---

## Task 6: Boot service

**Files:**
- Create: `src/service.sh`

- [ ] **Step 1: Write `src/service.sh`**

```sh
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
```

- [ ] **Step 2: Syntax check**

Run: `sh -n src/service.sh && echo SYNTAX_OK`
Expected: `SYNTAX_OK`.

- [ ] **Step 3: Commit**

```bash
git add src/service.sh
git commit -m "feat: add boot service to launch daemon detached"
```

---

## Task 7: Install script

**Files:**
- Create: `src/customize.sh`

- [ ] **Step 1: Write `src/customize.sh`**

```sh
#!/system/bin/sh
# customize.sh — sourced by the Magisk module installer. @SIZE_MB@ is stamped by build.sh.
SKIPUNZIP=0
SWAPFILE=/data/swapfile_magisk.img
STATEDIR=/data/adb/swapfile_magisk
SWAP_PRIO=9173
SIZE_MB=@SIZE_MB@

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
  AVAIL=$(df -k /data | awk 'NR==2{print $4}')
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
swapon -p "$SWAP_PRIO" "$SWAPFILE"         || abort_clean "swapon smoke test failed (no F2FS swap backport on this kernel?)"
PRI=$(awk -v sf="$SWAPFILE" 'NR>1 && $1==sf{print $5}' /proc/swaps)
swapoff "$SWAPFILE" 2>/dev/null
[ "$PRI" = "$SWAP_PRIO" ]                  || abort_clean "swapon ignored -p (got '$PRI'); busybox lacks FEATURE_SWAPON_PRI"

# 8. State dir; leave swap OFF (daemon decides).
mkdir -p "$STATEDIR"; chmod 700 "$STATEDIR"
ui_print "- Swapfile ready (${SIZE_MB} MB); daemon manages it on boot"
```

- [ ] **Step 2: Syntax check (with a stamped size so `@SIZE_MB@` parses)**

Run: `sed 's/@SIZE_MB@/4096/' src/customize.sh | sh -n - && echo SYNTAX_OK`
Expected: `SYNTAX_OK`.

- [ ] **Step 3: Verify the foreign-swap regex on real `/proc/swaps`**

Run:
```bash
su -c "awk -v sf=/data/swapfile_magisk.img 'NR>1 && \$1 !~ /^\/dev\/(block\/)?zram[0-9]+\$/ && \$1 != sf {print \"FOREIGN:\" \$1}' /proc/swaps"
```
Expected: if your existing `~/.swapfile` is still active it prints `FOREIGN:/data/.../.swapfile` (confirming the abort would fire — see migration note); if you've already `swapoff`'d it, no output.

- [ ] **Step 4: Commit**

```bash
git add src/customize.sh
git commit -m "feat: add install script (pin, allocate, verify, smoke test)"
```

---

## Task 8: Uninstall script

**Files:**
- Create: `src/uninstall.sh`

- [ ] **Step 1: Write `src/uninstall.sh`**

```sh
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
```

- [ ] **Step 2: Syntax check**

Run: `sh -n src/uninstall.sh && echo SYNTAX_OK`
Expected: `SYNTAX_OK`.

- [ ] **Step 3: Commit**

```bash
git add src/uninstall.sh
git commit -m "feat: add conditional uninstall (safe swapoff before delete)"
```

---

## Task 9: Module metadata + build (3 variants)

**Files:**
- Create: `src/module.prop.in`
- Create: `src/META-INF/com/google/android/updater-script`
- Create: `src/META-INF/com/google/android/update-binary`
- Create: `build/build.sh`

- [ ] **Step 1: Write `src/module.prop.in`**

```
id=swapfile_magisk
name=Swapfile (@SIZE_LABEL@)
version=v1.0.0-@SIZE_LABEL@
versionCode=1
author=Patrick Hermawan
description=Dynamic F2FS swapfile (@SIZE_LABEL@): attaches above zram under memory pressure, detaches when physical RAM frees. F2FS /data only.
```

- [ ] **Step 2: Write `updater-script`**

Create `src/META-INF/com/google/android/updater-script` with exactly one line:
```
#MAGISK
```

- [ ] **Step 3: Fetch the official module installer stub (`update-binary`)**

Run:
```bash
mkdir -p src/META-INF/com/google/android
curl -fsSL -o src/META-INF/com/google/android/update-binary \
  https://raw.githubusercontent.com/topjohnwu/Magisk/master/scripts/module_installer.sh
head -3 src/META-INF/com/google/android/update-binary
```
Expected: a shell script header (`#!/sbin/sh` / `#MAGISK`). This is the standard stub that bootstraps busybox and sources `customize.sh`.

- [ ] **Step 4: Write `build/build.sh`**

```bash
#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
OUT="$ROOT/dist"; mkdir -p "$OUT"

# Compile pinhelper if not already present.
if [ ! -f prebuilt/pinhelper ]; then
  command -v aarch64-linux-android-clang >/dev/null || { echo "need aarch64-linux-android-clang"; exit 1; }
  aarch64-linux-android-clang -O2 -o prebuilt/pinhelper src/pin.c
fi

build_variant() {
  mb=$1; label=$2
  stage=$(mktemp -d)
  cp -a src/. "$stage"/
  cp prebuilt/pinhelper "$stage"/pinhelper
  rm -f "$stage"/pin.c
  mv "$stage"/module.prop.in "$stage"/module.prop
  sed -i "s/@SIZE_MB@/$mb/g" "$stage"/customize.sh
  sed -i "s/@SIZE_LABEL@/$label/g" "$stage"/module.prop
  ( cd "$stage" && zip -qr9 "$OUT/swapfile_magisk-$label.zip" . )
  rm -rf "$stage"
  echo "built dist/swapfile_magisk-$label.zip (SIZE_MB=$mb)"
}

build_variant 2048 2GB
build_variant 4096 4GB
build_variant 8192 8GB
```
Make executable: `chmod +x build/build.sh`.

- [ ] **Step 5: Build and verify all three zips**

Run:
```bash
bash build/build.sh && ls -la dist/ && \
unzip -p dist/swapfile_magisk-4GB.zip customize.sh | grep -m1 'SIZE_MB=' && \
unzip -p dist/swapfile_magisk-4GB.zip module.prop | grep -E '^(id|name)='
```
Expected: three zips listed; `SIZE_MB=4096`; `id=swapfile_magisk`; `name=Swapfile (4GB)`. Confirm `@SIZE_MB@`/`@SIZE_LABEL@` no longer appear (`unzip -p ... customize.sh | grep -c @SIZE` → `0`).

- [ ] **Step 6: Commit**

```bash
git add src/module.prop.in src/META-INF build/build.sh
git commit -m "feat: add module metadata and 3-variant build"
```

---

## Task 10: On-device end-to-end validation

**Files:** none (manual verification; fix earlier tasks if it fails)

- [ ] **Step 1: Clear the legacy swap (migration)**

Remove the dev-swap lines from `~/.bashrc` (the block under `# --- dev swap:`) and run:
```bash
su -c 'swapoff /data/data/com.termux/files/home/.swapfile' 2>/dev/null; su -c 'cat /proc/swaps'
```
Expected: only the `zram0` row remains (no file-backed swap), so the install abort check won't trip.

- [ ] **Step 2: Install the 2 GB variant**

Install `dist/swapfile_magisk-2GB.zip` via the Magisk app (Modules → Install from storage), or, if the active root manager has a module-install CLI, use it. Watch the install log for `- Swapfile ready (2048 MB)`. Do **not** reboot yet.

- [ ] **Step 3: Verify install artifacts**

Run:
```bash
su -c 'ls -la /data/swapfile_magisk.img; stat -c "%s bytes" /data/swapfile_magisk.img; ls -la /data/adb/swapfile_magisk/'
```
Expected: file exists, size `2147483648 bytes` (2048 MB), state dir present (0700). Swap should be **off** (`su -c 'grep magisk /proc/swaps'` → empty).

- [ ] **Step 4: Reboot and confirm the daemon starts**

Reboot the device. After it settles:
```bash
su -c 'cat /data/adb/swapfile_magisk/daemon.log'
```
Expected: a `START prio=9173 ...` line. The daemon is running (`su -c 'pgrep -f swap-daemon'` → a PID).

- [ ] **Step 5: Force memory pressure and observe ATTACH**

Apply pressure (open many apps, or run a memory hog), then poll the log:
```bash
su -c 'tail -f /data/adb/swapfile_magisk/daemon.log'   # watch for ATTACH
su -c 'awk -v sf=/data/swapfile_magisk.img "NR>1 && \$1==sf{print}" /proc/swaps'
```
Expected: within ~60 s of sustained pressure, an `ATTACH` line; `/proc/swaps` shows the file at Priority 9173.

- [ ] **Step 6: Release pressure and observe DETACH**

Close the apps / kill the hog so `MemAvailable` rises well above `file_used`. Within ~60 s expect a `DETACH` line and the file gone from `/proc/swaps`.

- [ ] **Step 7: Test uninstall**

Remove the module in the Magisk app, reboot, then:
```bash
su -c 'ls -la /data/swapfile_magisk.img 2>&1; ls -la /data/adb/swapfile_magisk 2>&1; grep magisk /proc/swaps'
```
Expected: swapfile deleted, state dir gone, no module swap in `/proc/swaps`.

- [ ] **Step 8: Final commit (if any fixes were needed)**

```bash
git add -A && git commit -m "test: on-device end-to-end validation"
```

---

## Self-Review Notes

- **Spec coverage:** install abort checks (T7), F2FS pin + direct swapon (T2/T7), `SWAP_PRIO=9173` smoke test (T7), Task A combined-pressure + zram-saturation gate (T4), Task B `MemAvailable`-based detach (T4), 2-poll hold (T5), backgrounded `timeout` swapoff (T5), `flock` single-instance + state dir (T5), unconditional 30 s poll / no screen gate (T5), rotating log (T5), conditional uninstall (T8), 3 fixed-size variants from one source (T9), F2FS-only abort + recovery guard (T7), migration of legacy `~/.swapfile` (T10). All spec sections map to a task.
- **No placeholders:** every code/test step contains full content; `@SIZE_MB@`/`@SIZE_LABEL@` are intentional build-time tokens, resolved and verified in T9.
- **Type/name consistency:** `read_meminfo`, `read_swaps`, `decide_attach`, `decide_detach`, `swap_is_on`, `SWAPFILE`, `SWAP_PRIO`, `STATEDIR`, `INFLIGHT` used identically across lib, daemon, install, and tests.
