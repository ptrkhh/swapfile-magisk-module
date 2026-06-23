# Swapfile Magisk Module — Design

**Date:** 2026-06-21 (revised 2026-06-22 after multi-agent design review)
**Status:** Design reviewed & revised; approved, pending implementation plan

> **Revision note (2026-06-22):** This spec was hardened by an evidence-based
> writer/critic/moderator design review, then put through a simplification pass.
> Most consequential correctness change: the original Task B detach condition
> ("swapfile contents fit back into zram") was **provably wrong** — `swapoff` reads
> pages back into **physical RAM**, not zram (kernel.org, *Understanding the Linux
> VM*, Ch.11); detach now gates on free-RAM headroom. The simplification pass then
> dropped screen-gating/`dumpsys`, the ext4 path, and dynamic swap-priority — each
> evidence-backed. See the "Design-review changelog" at the end.

> ## ⇒ FINAL SHIPPED DESIGN (2026-06-23) — authoritative; supersedes everything below
>
> Extensive on-device testing collapsed the design to a **one-shot "lazy offload" monitor**.
> Everything in the original/​reviewed spec below (Task A combined-pressure gate,
> Task B detach, free-RAM logic, periodic daemon, zram-first/overflow) is **superseded**.
> What actually ships:
>
> - **Trigger = memory PSI**, not free-RAM and not combined/zram-saturation. The
>   monitor reads `/proc/pressure/memory` `some avg10` and attaches when it exceeds
>   **`ATTACH_PSI` (default 10)**, sustained **HOLD=2** polls at **POLL=5 s** (~10 s).
>   Rationale: this device's lmkd kills on **thrashing + PSI**
>   (`thrashing_limit=150`, `psi_partial_stall_ms=150`), and it idles at ~18% free,
>   so a MemAvailable% gate is useless but PSI ≈ 0 at idle and spikes only under real
>   pressure.
> - **Offload, not overflow.** The file attaches **above zram** (`SWAP_PRIO=32766`,
>   above any stock zram, below the 32767 max to avoid ties). **Proven on device:**
>   the overflow model (file *below* zram, "zram-first") does **NOT** prevent kills —
>   zram is RAM-backed, so filling it consumes physical RAM and lmkd's thrashing-killer
>   fires *before* the overflow file is ever touched (observed: zram at 2.5 GB, file at
>   0, apps killed). Only flash at high priority frees physical RAM.
> - **No detach. Ever.** All Task-B / detach logic is **removed**. Reason: `swapoff`
>   of a large, highest-priority file can't drain under pressure — it's the top swap
>   target, so it *refills as fast as it drains* (observed it **grow** 1.5→1.86 GB
>   during an uninterrupted swapoff) and pulling ~2 GB back into a tight system OOMs
>   everything. The "reset" is a **reboot** (swap isn't persistent).
> - **One-shot monitor.** Because we never detach, after a successful attach there is
>   nothing left to do: the monitor **exits**. No periodic 15 s loop afterward, no
>   re-attach logic, no battery cost — and the entire runaway-swapoff bug class is
>   structurally impossible.
> - **Wear stays low** despite offload: flash is untouched until the *first* sustained
>   pressure event of a session; calm sessions never write to it. Flash is only
>   *written* under pressure regardless, and UFS endurance (hundreds of TB) dwarfs swap
>   traffic (GB/day).
> - **Single-instance:** atomic `mkdir` lock keyed by **boot_id + PID** (the
>   `flock -n FD` idiom returns EBADF on Android; a TERM signal-trap made the process
>   unkillable). Lock released on the monitor's clean exit.
> - **Files:** `customize.sh` (install: pin + allocate + smoke test), `service.sh`
>   (boot: launch monitor), **`swap-monitor.sh`** (the one-shot), `lib/swap-logic.sh`
>   (`read_psi`, `decide_attach`, `swap_is_on`, `read_meminfo`), `uninstall.sh`
>   (timeout-bounded swapoff), `pinhelper`. No `swap-daemon.sh`.
>
> The sections below are retained for history (design rationale, F2FS pin mechanics,
> install flow, busybox/toybox fixes — all still accurate). Ignore their Task A/B
> trigger and detach details.

## Purpose

> **(Superseded — see FINAL SHIPPED DESIGN banner at top.** Shipped behavior:
> attach above zram on PSI pressure, **never detach**, one-shot monitor. The
> paragraph below describes the original dynamic attach/detach model, kept for
> history.)**

A Magisk module that adds a flash-backed swapfile to an Android device and
attaches/detaches it dynamically based on memory pressure. The swapfile acts as
an offload valve above zram: when combined RAM+zram pressure is high **and zram
is near full**, swap is turned on with higher priority than zram so new pages go
to flash (freeing physical RAM). It is turned off again only when free physical
RAM is comfortably large enough to absorb the swapfile's resident pages, because
`swapoff` reads those pages back into RAM (not into zram) and is synchronous and
expensive.

## Target environment (verified on device)

- Kernel: `4.19.113` (vendor). **Note:** native F2FS swapfile support
  (`f2fs_swap_activate`) is a mainline Linux **5.3** feature; on this 4.19 kernel
  it works only via a vendor backport — see "Install context & portability".
- `/data` filesystem: **F2FS**. The module is **F2FS-only** (see portability).
- zram: active, ~6 GB capacity, priority **-2**.
- `f2fs_io`: **not present** on device.
- Direct `swapon` of a naive file: **fails** (`Invalid argument`) — F2FS requires
  the swapfile to be **pinned** (contiguous, no holes).
- Direct `swapon` of a **pinned** file: **works** (verified), shows as `file`
  type in `/proc/swaps`.
- Pin flag + contiguous allocation **persist across reboots** (confirmed by an
  existing pinned `.swapfile` created by a prior session and re-attached each boot
  via plain `swapon`). Pinned files are excluded from F2FS garbage collection.

## Key decisions

| Topic | Decision | Rationale |
|-------|----------|-----------|
| Packaging | **3 fixed-size variants — 2 / 4 / 8 GB**, built from one source tree with the size baked in as a single constant (`SIZE_MB`) | Deterministic install; no volume-key menu and no `keycheck` binary (volume keys are unreliable in the Magisk app). Scripts are byte-identical across variants, so there is no real code duplication — only one integer differs |
| Swapfile path | `/data/swapfile_magisk.img` | Outside module dir, self-documenting, rooted user can delete manually |
| Filesystem | **F2FS `/data` only**; abort on anything else | The pin-based `swapon` is F2FS-specific; supporting ext4 would mean a separate `dd` allocation path (ext4 `fallocate` yields "swapfile has holes") for devices this module doesn't target |
| Attach mechanism | **F2FS pin + direct `swapon`** | Cleanest runtime: helper binary needed only at install; every boot is plain `swapon`. Loop device rejected (extra lifecycle, indirection) |
| Pin helper | Prebuilt aarch64 **bionic dynamic** binary (`pinhelper`), made executable at install via `set_perm … 0755` | `f2fs_io` absent; static libc unavailable. Links `/system/bin/linker64` + `libc.so`/`libdl.so` — present only in normal boot, not necessarily recovery |
| Swap priority | **Fixed `-p $SWAP_PRIO`, `SWAP_PRIO=9173`** — a constant well above any stock zram, well below the ceiling | Offload model: file used before zram once attached. Stock Android sets zram to a negative auto-priority (−1/−2) or, rarely, a small OEM positive (≤1000), so 9173 is comfortably above it. It deliberately **avoids the 32767 maximum**, where another "set to max" actor could tie — and a tie means round-robin, which breaks the offload guarantee. A *below-zram* model isn't expressible anyway (busybox/kernel `-p` is non-negative, 0–32767). Avoids reading zram's priority at runtime |
| Task A threshold (attach) | `100·(RAM_used+zram_used) > 85·(MemTotal+zram_cap)`, **held ≥2 consecutive polls** | Combined-pressure gate; the zram-saturation sub-gate ensures the file attaches only when zram is the genuine bottleneck (true offload), not on reclaimable-cache noise; 2-poll hold damps flap |
| Task B threshold (detach) | `file_used == 0` **OR** `100·MemAvailable > 130·file_used`, **held ≥2 consecutive polls** | `swapoff` reads pages back into **physical RAM**; gate on free-RAM headroom (≈30% slack over what must be read back), not zram capacity, to avoid OOM-on-detach. Same predicate for the zram and no-zram cases |
| Anti-flap | Each task must hold its condition for **≥2 consecutive polls** (~60 s) before acting | A 2-poll sustained requirement is enough hysteresis to absorb transient spikes and prevent a 30 s flap cycle; no separate dwell timer needed (the 2-poll hold subsumes it) |
| `swapoff` execution | Backgrounded in a subshell with `timeout 60` + a single in-flight flag | `try_to_unuse` is synchronous and "extremely expensive" (kernel.org Ch.11); must never block the poll loop |
| Poll frequency | 30 s, **unconditional** (no screen gate) | The daemon holds no wakelock and sets no alarm, so it can't wake or hold the SoC awake; during suspend the kernel freezes it and its CLOCK_MONOTONIC `sleep` is paused, so it only runs while the device is already awake — a `/proc` poll then is battery-negligible. Dropping the gate also removes the `dumpsys` dependency and the boot-time service-readiness race |
| Single instance | `flock` (or `mkdir`-lock fallback) on a lockfile in the runtime state dir; daemon detached via `setsid` | Module update / re-launch must not spawn racing daemons that flap swap |

## Components

Single source tree (one module, three built variants differing only by `SIZE_MB`):

| File | Role |
|------|------|
| `module.prop` | **Constant `id=swapfile_magisk` across all three variants** (Magisk keys modules by id, so installing one **replaces** another — variants are mutually exclusive and never run two daemons against the same swapfile). `name` bakes the size, e.g. `Swapfile (4 GB)`, so the installed variant is visible in the Magisk app's module list and can be logged at daemon startup; plus version, description. (Zip-filename-based sizing is **not** possible: the Magisk app copies the flashed zip to a fixed `install.zip`, discarding the original name, so `basename "$ZIPFILE"` is useless on the app-install path — verified in `FlashZip.kt`.) |
| `pinhelper` | Prebuilt **aarch64** bionic binary; sets F2FS pin ioctl. Runs only at install. Made +x via `set_perm`, invoked by absolute path |
| `pin.c` + build note | Source for the helper, for rebuild/audit |
| `customize.sh` | Install logic (context guard, perms, abort checks, create pinned file at the baked `SIZE_MB`, verify, smoke test) |
| `service.sh` | Boot (late_start): acquire single-instance lock, launch the daemon detached via `setsid` |
| `swap-daemon.sh` | Periodic Task A / Task B engine + logging |
| `uninstall.sh` | Conditional `swapoff` + delete swapfile + remove state dir |

A small **runtime state directory is required** at `/data/adb/swapfile_magisk/`
(referred to as `$STATEDIR` in the scripts; `service.sh` and `swap-daemon.sh` set
`STATEDIR=/data/adb/swapfile_magisk` before first use), 0700, holding `daemon.lock`
(single-instance guard), `swapoff.inflight` (in-flight flag), and `daemon.log[.1]`
(rotating log). Behavior/thresholds remain fixed in code; this dir holds only
runtime coordination, not configuration.

### `pin.c` (reference)

```c
#include <stdio.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <linux/types.h>
#define F2FS_IOC_SET_PIN_FILE _IOW(0xf5, 13, __u32)
int main(int argc, char **argv){
  if(argc<2){fprintf(stderr,"usage: pin <file>\n");return 2;}
  int fd=open(argv[1],O_RDWR);
  if(fd<0){perror("open");return 1;}
  /* Defensive: pinning must be set on a zero-length file before allocation. */
  if(ftruncate(fd,0)<0){perror("ftruncate");close(fd);return 1;}
  __u32 set=1;
  if(ioctl(fd,F2FS_IOC_SET_PIN_FILE,&set)<0){perror("ioctl pin");close(fd);return 1;}
  printf("pinned ok\n");close(fd);return 0;
}
```

Build (Termux NDK clang): `aarch64-linux-android-clang -O2 -o pinhelper pin.c`

The ioctl macro and the `truncate → pin → fallocate` order are correct (cf. LKML,
Jaegeuk Kim, "f2fs: allocate blocks for pinned file"). **Ordering is load-bearing:**
on these kernels, writing to a pinned f2fs file *without* prior `fallocate` returns
`-EIO`; therefore `mkswap` must run **after** `fallocate` (it overwrites already
allocated, pinned blocks in place and does not extend the file). Do not reorder.

## Install flow (`customize.sh`)

0. **Context guard:** abort unless `[ "$BOOTMODE" = true ]` (install from the
   Magisk app, normal boot) **and** `/system/bin/linker64` exists. The dynamic
   `pinhelper` needs `/system/bin/linker64` + `libc.so`/`libdl.so`, which may be
   absent under TWRP/recovery where `/system` is unmounted.
1. **Permissions:** `set_perm $MODPATH/pinhelper 0 0 0755`. Always invoke it by
   absolute path.
2. **Abort checks:**
   - Parse `/proc/swaps`. If any row's `Filename` is a **non-zram, non-module**
     path → abort ("swap already present"). Match zram rows by the regex
     `^/dev/(block/)?zram[0-9]+`.
   - If `/data/swapfile_magisk.img` already exists (leftover from a prior install,
     a crash, or a **different-size variant**), `swapoff` it first if it is active
     in `/proc/swaps`; if that `swapoff` fails (busy), **abort** — cannot safely
     modify an in-use swap. Then compare its actual size (`stat` `st_size`, rounded
     to MiB) against this variant's `SIZE_MB`:
     - **Match** → **reuse in place**: keep the existing (already pinned, contiguous)
       file and skip allocation in step 6; `ui_print` "reusing existing N GB swapfile".
     - **Mismatch** → a different variant was installed before: `rm` the file and
       **recreate** at `SIZE_MB` via the normal step-6 flow; `ui_print` "resizing
       swapfile A GB → B GB". This is what makes switching variants (e.g. 2 GB →
       4 GB) just work on reflash, since all variants share one module `id` and
       replace each other.
3. **FS check:** read `/proc/mounts` for `/data` fstype. **F2FS only** — if `/data`
   is not `f2fs`, **abort** with a clear message (the pin-based swapon is
   F2FS-specific; other filesystems are out of scope). Relies on the vendor 5.3
   `f2fs_swap_activate` backport — see portability.
4. **Size:** fixed by the variant — the baked `SIZE_MB` constant (one of
   2 / 4 / 8 GB). No interactive selection; `ui_print` the chosen size to the
   install log.
5. **Space check:** `df -k /data`; parse the **Available** column (KB) in `awk`;
   require ≥ `SIZE_MB` + 512 MB margin, else abort.
6. **Create swapfile** (fresh install, or *resize/recreate* from step 2). On a
   *size-match reuse*, skip the allocation sub-steps (`truncate`/pin/`fallocate`
   and the allocation verify) and run only `chmod` → `mkswap` → smoke test →
   state-dir:
   - `truncate -s 0 /data/swapfile_magisk.img`
   - `pinhelper /data/swapfile_magisk.img`, then `fallocate -l <SIZE_MB>
     /data/swapfile_magisk.img` — the pin makes the allocated extents contiguous
     (required for F2FS swapon), so `fallocate` is safe here (unlike on ext4).
   - **Verify allocation:** `stat` the file and confirm its block-backed size
     equals `SIZE_MB` (catches holes / `ENOSPC` short writes). Abort and clean up
     on mismatch — *before* `mkswap`.
   - `chmod 600 /data/swapfile_magisk.img`
   - `mkswap /data/swapfile_magisk.img`
   - **Smoke test (authoritative):** `swapon -p $SWAP_PRIO /data/swapfile_magisk.img`
     (`SWAP_PRIO=9173`); read `/proc/swaps` and confirm the file's row shows
     **Priority 9173** (this
     also functionally proves busybox `swapon` honors `-p` / `FEATURE_SWAPON_PRI`),
     then `swapoff /data/swapfile_magisk.img`. Abort install on any failure — this
     surfaces `EINVAL`/missing-`-p` now, not later in the daemon.
   - Create the state dir `/data/adb/swapfile_magisk/` (0700).
   - Leave swap **off** — the daemon decides when to attach.

## Daemon (`swap-daemon.sh`, launched by `service.sh`)

`service.sh` runs at `late_start` (post `/data` decrypt+mount) and launches the
daemon **single-instance and detached**:

```sh
exec setsid sh "$MODDIR/swap-daemon.sh" </dev/null >>"$STATEDIR/daemon.log" 2>&1 &
```

(`setsid`, `flock`, `timeout`, `nohup` are all verified compiled into Magisk's
busybox; a `mkdir`-lock / watcher / `nohup` fallback is documented in
"Single-instance & runtime state" for robustness against stripped busybox builds.)

The daemon first acquires `flock -n 9` on `$STATEDIR/daemon.lock` and exits if it
is already held (prevents racing daemons after a module update or re-launch).

**No screen gating, no wakelock.** The loop polls `/proc` every 30 s
unconditionally. It holds no wakelock and sets no alarm, so it cannot wake the SoC
or block suspend: when the screen is off and the device suspends, the kernel
freezes the process and its `sleep` (CLOCK_MONOTONIC, which does not advance during
suspend) is paused — the loop only runs opportunistically while the device is
already awake, doing a cheap `/proc` read. This makes a `dumpsys`-based screen gate
unnecessary for battery (verified against kernel suspend/freezer semantics) and
removes the only Android-service dependency, so the daemon is also immune to
`system_server` not being ready at `late_start`.

**State definition:** swap is **ON** ⇔ `/proc/swaps` has a row with
`Filename == /data/swapfile_magisk.img`. `swapon`/`swapoff` are made idempotent
(ignore "already active" / "not active" / busy errors).

Loop:

1. **Read metrics (KB), in a single `awk` pass:**
   - `/proc/meminfo`: `MemTotal`, `MemAvailable` → `RAM_used = MemTotal − MemAvailable`.
   - `/proc/swaps`: **sum** `Size`/`Used` over all rows whose `Filename` matches
     `^/dev/(block/)?zram[0-9]+` → `zram_cap`, `zram_used`. The row with exact
     `Filename == /data/swapfile_magisk.img` → `file_used`.
2. **Task A — attach** (only if currently OFF). Decision computed entirely in one
   `awk` emitting 0/1:
   ```
   attach = (100*(RAM_used + zram_used) > 85*(MemTotal + zram_cap)) \
            && (zram_cap == 0 ? 1 : 100*zram_used > 90*zram_cap)
   ```
   Require `attach == 1` for **2 consecutive polls** (the only anti-flap guard),
   then `swapon -p $SWAP_PRIO /data/swapfile_magisk.img` (`SWAP_PRIO=9173` — well
   above any stock zram, deliberately not the 32767 max so it can't tie with a
   "set to max" actor); log the transition.
3. **Task B — detach** (only if currently ON, and no swapoff in-flight). One `awk`
   emitting 0/1:
   ```
   detach = (file_used == 0) || (100*MemAvailable > 130*file_used)
   ```
   (The `file_used == 0` branch is an explicit "empty file is always safe to
   detach" guard.) Require `detach == 1` for **2 consecutive polls**, then run
   swapoff **backgrounded** so the loop never blocks:
   ```sh
   ( : >"$STATEDIR/swapoff.inflight"
     timeout 60 swapoff /data/swapfile_magisk.img
     rm -f "$STATEDIR/swapoff.inflight" ) &
   ```
   If swapoff times out/fails, the in-flight flag clears, the file stays ON, and
   it is re-evaluated next cycle. Log the transition on success.
4. `sleep 30`.

All threshold comparisons happen inside `awk` emitting a 0/1 flag; the shell never
does arithmetic on KB values (avoids 32-bit `$(())` overflow on ≥16 GB devices;
`awk` integers are exact to 2^53).

**Edge cases:**
- **No zram present:** `zram_cap = 0`. Task A's combined-pressure term degenerates
  to `MemTotal` and the zram-saturation sub-gate is skipped. Task B uses the
  **same** `file_used == 0 || 100·MemAvailable > 130·file_used` predicate — there
  is no separate `RAM_used < 50%` fallback (which would have flapped on
  `MemAvailable` noise). Swap priority is still `-p $SWAP_PRIO` (the file is the
  only swap; ordering is moot).
- **Multiple zram devices:** `zram_cap`/`zram_used` are summed across all matching
  rows. Priority is irrelevant to the math — the file is always attached at
  `SWAP_PRIO` (9173), above every zram device.
- **zram priority (any value):** the file attaches at the fixed `-p $SWAP_PRIO`
  (9173), so the offload model (file used before zram) holds regardless of the
  device's zram priority. Stock Android sets zram to a negative auto-priority
  (−1/−2) or, in the rare cases an OEM sets `swapprio`, a small positive (highest
  observed: 1000); 9173 is comfortably above that, and deliberately below the 32767
  maximum so it can't tie with another actor that pins priority to the ceiling — so
  in practice the file is never *below* or *tied with* zram.
- **zram naming:** rows may appear as `/dev/zram0` or `/dev/block/zram0`; the regex
  `^/dev/(block/)?zram[0-9]+` matches both. A genuine no-zram device is recognized
  only when no row matches that regex.
- **Tools:** rely on Magisk busybox applets (`swapon`, `swapoff`, `fallocate`,
  `mkswap`, `truncate`, `flock`, `timeout`, `setsid`, `awk`, `grep`, `df`) in
  standalone mode; the shipped `pinhelper` invoked by absolute path. The daemon
  needs **no Android system binaries** (only `/proc`).
- **Reboot while attached:** swap state is not persistent; the daemon re-evaluates
  from scratch each boot. The swapfile signature persists in the file; the pin flag
  and contiguous allocation persist (verified; excluded from F2FS GC).

## Logging

The daemon writes a **size-capped rotating** log to `$STATEDIR/daemon.log` (cap
~256 KB; rotate to `daemon.log.1`). One line per **state transition** (not every
poll): timestamp, action (`ATTACH` / `DETACH` / `DETACH_TIMEOUT`), the deciding
values (`RAM_used`, `MemAvailable`, `zram_used`, `zram_cap`, `file_used`), and the
`swapon`/`swapoff` exit code. Startup and abort conditions are logged too. This is
the only diagnostic surface for an autonomous swapon/swapoff daemon.

## Single-instance & runtime state

State dir `/data/adb/swapfile_magisk/` (created at install, 0700):
- `daemon.lock` — `flock -n` guard; a second daemon instance exits immediately.
  *Fallback if `flock` is ever unavailable:* atomic `mkdir` lockdir on tmpfs
  holding the owner PID, with `kill -0` stale-lock cleanup.
- `swapoff.inflight` — presence means a backgrounded swapoff is running; Task B is
  skipped while present.
- `daemon.log[.1]` — rotating log.

`service.sh` re-launches the daemon each boot; the lock guard makes repeated or
post-update launches safe. The daemon is detached via `setsid … </dev/null` (or
the `( nohup … & ) &` reparent-to-init fallback) so it survives `SIGHUP` and holds
no dangling controlling-terminal fds. Magisk boot scripts are already run detached
from any tty by `magiskd`, so this is belt-and-suspenders.

## Uninstall (`uninstall.sh`)

- `swapoff /data/swapfile_magisk.img` (idempotent; ignore "not active").
- Re-check `/proc/swaps`: **only if** the file is no longer listed (swapoff
  succeeded) → `rm -f /data/swapfile_magisk.img`. If it is still active (swapoff
  failed), **leave the file in place** and log a warning — deleting an active
  swap's directory entry leaves a pinned, unlinked file the kernel still uses, and
  the space is **not** reclaimed.
- Remove the `/data/adb/swapfile_magisk/` state dir last.

Runs on removal via the Magisk app. A manual module-folder deletion will **not**
trigger it — which is exactly why the swapfile lives at an obvious path with an
obvious name, so a rooted user can `swapoff` and delete it manually and reclaim
the space.

## Install context & portability

- **F2FS native swapon is not a generic 4.19 feature.** `f2fs_swap_activate` /
  `check_swap_activate` (fs/f2fs/data.c) is mainline since **Linux 5.3**. On this
  4.19 device it works only via a **vendor backport** (verified on-device). On a
  4.19 device *without* the backport, the F2FS pin path fails at the install smoke
  test — that is expected and surfaced there.
- **F2FS `/data` only.** The module aborts on any other `/data` filesystem. The
  pin-based swapon is F2FS-specific; ext4 (and others) are out of scope — supporting
  ext4 would require a separate `dd` allocation path because ext4 `fallocate` yields
  "swapfile has holes" on modern kernels.
- **Install must run in normal boot, not recovery.** The dynamic `pinhelper` needs
  `/system/bin/linker64` + `libc.so`/`libdl.so`. `customize.sh` aborts unless
  `BOOTMODE=true` and `linker64` is present.
- **No interactive size selection.** Magisk has no built-in volume-key chooser and
  volume keys are unreliable in the Magisk app, so size is not chosen at install:
  each of the 2 / 4 / 8 GB variants bakes its size as a `SIZE_MB` constant, built
  from one source tree. This removes the `keycheck` binary, `getevent`, and the menu
  entirely.
- **SELinux:** Magisk's runtime domain is effectively permissive, so `swapon` /
  `swapoff` / the pin ioctl are allowed. This is a documented dependency; an
  optional `magiskpolicy` allow-rule may be shipped as a safety net. `chmod 600`
  on the swapfile is adequate (root-only; protects swapped page contents from
  non-root).
- **No Android-service dependency / no wakelock.** The daemon reads only `/proc`
  and holds no wakelock or alarm. So it needs neither `system_server`/`dumpsys`
  (removed with the screen gate) nor any wake source — making it immune to
  `late_start` service-readiness races and adding no screen-off battery cost
  (verified against the kernel freezer + CLOCK_MONOTONIC suspend semantics).
- **Busybox applets:** `flock`, `timeout`, `setsid`, `nohup` are confirmed
  compiled into Magisk's `ndk-busybox` (build `autoconf.h` + `Android.mk`,
  consistent across the 1.34.1 and 1.36.1 branches). The `mkdir`-lock / watcher /
  `nohup` fallbacks above insulate the module against stripped non-Magisk busybox.

## Migration note (this device)

An existing `~/.swapfile` (created by a prior session, 2 GB, priority 1) is
currently active and will trip the install abort check. Before installing this
module, remove the swap lines from `~/.bashrc` and run `swapoff ~/.swapfile`. The
module will not modify `~/.bashrc` automatically.

## Out of scope (YAGNI)

- Non-F2FS `/data` (ext4 etc.) — the module aborts; pin-based F2FS swapon only.
- Config file for thresholds/interval (values fixed in scripts; size is set by the
  chosen 2 / 4 / 8 GB variant, baked at build time — not a runtime knob).
- `vm.swappiness` tuning. **Consequence:** we cannot bias the kernel away from the
  flash swapfile, so under sustained pressure the offload model writes to flash
  aggressively — see "Tradeoffs" in the changelog.
- Multi-arch builds of **`pinhelper`** (single aarch64 target).
- Below-zram "overflow" priority model (not expressible — `swapon -p` and the
  kernel take only non-negative priorities 0–32767).

## Design-review changelog (2026-06-22)

Evidence-based writer/critic/moderator review, then a simplification pass. All
findings were resolved on verified evidence; none were rejected.

**Resolved — high severity:**
- **Detach OOM bug:** old Task B ("fits back into zram") was wrong — `swapoff`
  reads pages into physical RAM (kernel.org Ch.11). Detach now gates on
  `MemAvailable`.
- **Stuck-on bug:** offload priority + no cross-device page migration made the
  zram-based detach unreachable. Fixed by the RAM-headroom predicate.
- **Priority model fork:** a below-zram overflow model is impossible (busybox/kernel
  priorities are non-negative); offload retained on correct grounds.
- **`pinhelper` never executable:** added `set_perm … 0755`.
- **F2FS-swapon portability:** documented as a vendor backport of a 5.3 feature.
- **ext4 `fallocate` holes → ext4 path removed:** rather than work around the ext4
  `fallocate` "swapfile has holes" bug, the module is now **F2FS-only** and aborts
  on any other `/data` filesystem (simplification pass).
- **Volume-key menu unimplementable as written:** initially mitigated with a
  `keycheck` binary + timeout; **superseded** by 3 fixed-size variants (2 / 4 / 8 GB)
  built from one source.
- **Daemon lifecycle:** added `setsid` detach, `flock` single-instance guard, and
  backgrounded `timeout`-bounded swapoff.

**Resolved — med/low:** install context guard (`BOOTMODE`/`linker64`), `df -k` +
`stat` verification, robust zram-row regex + multi-device summation, exact-path
file-row match, idempotent swap state machine, single-`awk` overflow-safe math,
rotating logging, conditional uninstall, SELinux note. (The earlier
`dumpsys`-not-ready handling was dropped along with screen-gating — see
simplification pass.)

**Assumptions (not independently proven; flagged for implementation testing):**
- The detach margin `MemAvailable > 1.30·file_used` is a heuristic, not a proof.
  It is a strict improvement over the previous (wrong) condition and `swapoff`
  failure is handled non-fatally, but the `1.30` factor needs on-device validation
  under pressure. Tracked as an open tunable (`MARGIN_PCT`, default 130).
- `MemAvailable` is a kernel estimate (includes reclaimable cache); the margin can
  under-deliver if that cache is dirty/non-reclaimable at swapoff time.
- The vendor `check_swap_activate` backport is assumed to map all extents of a
  contiguous pinned file correctly; the `stat` allocation check is the on-device
  safeguard.

**Tradeoffs accepted:**
- **Flash wear:** offload-first + no `swappiness` tuning writes to flash
  aggressively under pressure (deliberate: CPU/heat relief over wear).
- **Sticky detach:** a large swapfile filled during a spike stays attached until
  substantial RAM frees (correct — prevents OOM — but lingers longer than the old
  broken condition implied).
- **Latency:** the ≥2-poll hold adds ~60 s before a transition.
- **Runtime state dir** (reverses the original "no state directory" claim).
- **3 build artifacts** (2 / 4 / 8 GB) instead of one — generated from a single
  source with the size as one baked constant, so no script duplication or drift.
- **F2FS-only:** no ext4/other-FS device support (deliberate scope cut).

**Open decisions (tunable, non-blocking):**
1. `MARGIN_PCT` detach slack — default **130**.
2. Keep aggressive offload (accept flash wear) — recommended **yes**.
3. Block install on smoke-test failure — recommended **yes**.

**Unresolved:** none at high severity. All residual items above are
implementation-time validations of documented heuristics, not design defects.

**Follow-up hardening (2026-06-22): device-variability of zram.**
- **No zram present:** handled — `zram_cap = 0` skips Task A's saturation sub-gate
  and Task B is zram-independent.
- **zram priority (any value):** rather than read zram's priority and compute
  `max(1, zram_pri+1)`, the file attaches at a fixed `SWAP_PRIO=9173`. Verified that
  stock Android zram is a negative auto-priority (−1/−2) or, rarely, a small OEM
  positive (≤1000) — so 9173 is reliably above it (AOSP `fs_mgr`: an unset
  `swapprio` → kernel auto-assigns a negative priority). 9173 deliberately avoids
  the 32767 maximum so it can't tie with a "set to max" actor (a tie → round-robin,
  breaking the offload guarantee). This removes the runtime Priority-column read
  entirely.

**Follow-up packaging decision (2026-06-22): fixed-size variants.**
Replaced the unreliable install-time volume-key size menu (finding C1) with **3
fixed-size variants — 2 / 4 / 8 GB — built from one source tree** with the size
baked as a single `SIZE_MB` constant. This deletes the per-ABI `keycheck` binary,
the `getevent` dependency, the menu/timeout logic, and the `size_gb` override file;
installs become fully deterministic. Tradeoff: 3 build artifacts instead of 1, but
with byte-identical scripts (only one integer differs) so there is no duplication
or drift. Reverses the earlier "Multiple fixed-size variants" YAGNI exclusion —
justified by the C1 unreliability evidence.

**Follow-up simplification pass (2026-06-22).** Four reductions, each
evidence-backed:
1. **Dropped screen-gating + `dumpsys`.** The daemon now polls `/proc`
   unconditionally every 30 s. A no-wakelock process cannot block suspend (kernel
   freezer) and does not execute during suspend-to-RAM (non-boot CPUs offline); its
   `sleep` uses CLOCK_MONOTONIC, which "does not count time that the system is
   suspended" (man clock_gettime / nanosleep). So the loop runs only while the
   device is already awake and is battery-negligible. Deletes the `dumpsys`
   dependency and the boot-time service-readiness race (old findings C4/C5).
2. **Fixed `-p $SWAP_PRIO` (9173) swap priority** instead of dynamic `max(1, zram_pri+1)` —
   above any stock zram by construction (see zram follow-up); removes the
   Priority-column read.
3. **F2FS-only** — dropped the ext4 `dd` branch; abort on non-F2FS `/data`.
4. **Single anti-flap guard** — kept the ≥2-poll hold, dropped the redundant 60 s
   min-dwell (the 2-poll sustained requirement already prevents the flap it
   guarded against).

## On-device test pivot (2026-06-23)

Implementation + live validation on the target device forced several corrections.
This section is authoritative where it conflicts with the pre-test design above.

**Trigger redesign (the big one).** The combined-pressure + zram-saturation attach
gate never fired even while lmkd was actively killing apps. Measured at the kill:
combined pressure 79.4% (< 85% gate), zram 75.7% full (< 90% sub-gate). The device's
lmkd kills on **thrashing + PSI** — verified config `ro.lmk.thrashing_limit=150`,
`psi_partial_stall_ms=150`, `psi_complete_stall_ms=900`, `swap_free_low_percentage=1`;
kill reason `min2x watermark breached even after kill`. And it idles at ~18%
`MemAvailable`, so no MemAvailable% gate can distinguish idle from pressure.
- **Task A (attach):** `read_psi` parses `/proc/pressure/memory` `some avg10`;
  attach when `> ATTACH_PSI` (default 10). Idle-safe: PSI ≈ 0 at idle despite low
  MemAvailable. Verified live (forced low threshold → ATTACH at `swapon -p 153`).
- **Task B (detach):** detach when `some avg10 < DETACH_PSI` (default 1) **and**
  (`file_used==0` or `MemAvailable·100 > 130·file_used`). The PSI band
  [1, 10] is the hysteresis; it fixed a real flap (attach-on-low-RAM then
  immediate detach-on-empty-file) observed with an interim MemAvailable% trigger.
  Verified live (DETACH once PSI cleared).
- A free-RAM% trigger was tried and rejected: this device's ~18% idle baseline
  would keep swap on almost always.

**Poll cadence:** 5 s, hold 2 (~10 s reaction), replacing 30 s. Realistic load
(2–3 apps/min) raises PSI gradually, so swap attaches with margin; a 5 s poll
cannot beat lmkd's 150 ms on a synthetic 10-app burst — accepted (value is
sustained relief, not instantaneous spike-catching).

**Single-instance lock rewrite:** `flock -n FD` returned `EBADF` on Android's
toybox/busybox flock (fd-mode unsupported), so the daemon false-exited before its
loop. Replaced with an atomic `mkdir` lock keyed by **boot_id + PID** (reclaim if
boot_id differs — survived reboot, PID may be reused — or PID dead). **No signal
trap:** an earlier `trap … TERM` made the daemon unkillable (handler ran, loop
resumed) and spawned duplicates; removed.

**Install-path bugs fixed (busybox vs toybox):**
- `df` Available parsing: Magisk's busybox `df` wraps the long
  `/dev/block/...by-name/userdata` path onto its own line → fixed-column parse read
  empty → false "0 MB free" abort. Fixed with `df -k /data | awk 'END{print $(NF-2)}'`.
- `swapon -p`: Magisk's busybox `swapon` lacks `FEATURE_SWAPON_PRI` (no `-p`).
  Bare `swapon` resolves to it in module scripts. Use `/system/bin/swapon` (toybox)
  by absolute path in both installer and daemon.

**Priority:** `SWAP_PRIO=153` (was 9173) — still well above stock zram (−2), so the
offload order holds; lowered for readability.

**Verified on device:** install (pin + 2 GB alloc + smoke test), module activation
on reboot, daemon single-instance startup, ATTACH under PSI, DETACH on clear,
idle-safety (no attach at PSI 0.58 with default threshold). **Not yet re-verified
after the final code:** cold-boot launch via `service.sh` of the PSI daemon, and
the uninstall path — pending a reboot.
