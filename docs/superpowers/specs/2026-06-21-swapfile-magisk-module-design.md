# Swapfile Magisk Module — Design

**Date:** 2026-06-21
**Status:** Approved design, pending implementation plan

## Purpose

A Magisk module that adds a flash-backed swapfile to an Android device and
attaches/detaches it dynamically based on memory pressure. The swapfile acts as
an offload valve above zram: when combined RAM+zram pressure is high, swap is
turned on with higher priority than zram so new pages go to flash (freeing
physical RAM); when total swap usage drops low enough to fit back into zram, swap
is turned off.

## Target environment (verified on device)

- Kernel: `4.19.113` (vendor).
- `/data` filesystem: **F2FS**.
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
| Packaging | Single module, size chosen at install via volume keys | No code duplication, any size, one artifact |
| Swapfile path | `/data/swapfile_magisk.img` | Outside module dir, self-documenting, rooted user can delete manually |
| Attach mechanism | **F2FS pin + direct `swapon`** | Cleanest runtime: helper binary needed only at install; every boot is plain `swapon`. Loop device rejected (extra lifecycle, indirection) |
| Pin helper | Prebuilt aarch64 **bionic dynamic** binary (`pinhelper`) shipped in zip | `f2fs_io` absent; static libc unavailable. Dynamic binary links `/system/bin/linker64` + `libc.so`/`libdl.so`, all present at boot |
| Swap priority | `-p 1` (above zram's `-2`) — offload model | User spec: swapfile used first once attached; reduces compression CPU/heat under pressure |
| Task A threshold | `(RAM_used + zram_used) > 85% of (MemTotal + zram_cap)` | Wide hysteresis band, low flap risk |
| Task B threshold | `(zram_used + file_used) < 50% of zram_cap` | Guarantees swapfile contents fit back into zram before `swapoff` (no OOM on detach) |
| Poll frequency | 30 s, **screen-on only** | Memory pressure peaks during active use; idle longer when screen off to save battery |

## Components

Single Magisk module:

| File | Role |
|------|------|
| `module.prop` | id `swapfile_magisk`, name, version, description |
| `pinhelper` | Prebuilt aarch64 bionic binary; sets F2FS pin ioctl. Runs only at install |
| `pin.c` + build note | Source for the helper, for rebuild/audit |
| `customize.sh` | Install logic (abort checks, size pick, create pinned file) |
| `service.sh` | Boot (late_start): launch the daemon |
| `swap-daemon.sh` | Periodic Task A / Task B engine + screen gating |
| `uninstall.sh` | `swapoff` + delete swapfile |

No runtime state directory required (path and behavior are fixed).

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
  __u32 set=1;
  if(ioctl(fd,F2FS_IOC_SET_PIN_FILE,&set)<0){perror("ioctl pin");close(fd);return 1;}
  printf("pinned ok\n");close(fd);return 0;
}
```

Build (Termux NDK clang): `aarch64-linux-android-clang -O2 -o pinhelper pin.c`

## Install flow (`customize.sh`)

1. **Abort checks:**
   - If `/proc/swaps` contains any non-zram entry → abort ("swap already present").
   - If `/data/swapfile_magisk.img` already exists → abort.
2. **FS detection:** read `/proc/mounts` for `/data` fstype.
   - `f2fs` → use pin path.
   - `ext4` → skip pin (plain file swapon works); still create + `mkswap`.
3. **Size selection:** volume-key menu — Vol Up cycles 1 / 2 / 4 / 6 / 8 GB,
   Vol Down confirms. Default 4 GB.
4. **Space check:** `df /data` free space ≥ requested size + 512 MB margin, else abort.
5. **Create swapfile:**
   - `truncate -s 0 /data/swapfile_magisk.img`
   - (f2fs only) `pinhelper /data/swapfile_magisk.img`
   - `fallocate -l <size> /data/swapfile_magisk.img`
   - `chmod 600 /data/swapfile_magisk.img`
   - `mkswap /data/swapfile_magisk.img`
   - Leave swap **off** — the daemon decides when to attach.

## Daemon (`swap-daemon.sh`, launched by `service.sh`)

`service.sh` runs at late_start (post `/data` mount) and launches the daemon
detached in the background.

Loop:
1. **Screen gate:** `dumpsys power | grep mWakefulness`. If not `Awake` →
   `sleep 120`, continue (no evaluation; save battery).
2. **Read metrics (KB):**
   - `/proc/meminfo`: `MemTotal`, `MemAvailable` → `RAM_used = MemTotal - MemAvailable`.
   - `/proc/swaps`: zram row (`/dev/block/zram*`) → `zram_cap` (Size), `zram_used` (Used).
     Swapfile row → `file_used` (Used).
3. **Task A — attach** (only if currently off):
   `100 * (RAM_used + zram_used) > 85 * (MemTotal + zram_cap)`
   → `swapon -p 1 /data/swapfile_magisk.img`.
4. **Task B — detach** (only if currently on):
   `2 * (zram_used + file_used) < zram_cap`
   → `swapoff /data/swapfile_magisk.img`. If `swapoff` fails, leave on and
   re-evaluate next cycle; never block.
5. `sleep 30`.

Integer arithmetic via `awk` (avoid shell overflow on large KB values).

**Edge cases:**
- **No zram present:** `zram_cap = 0`. Task A denominator becomes `MemTotal` only
  (fine). Task B cannot divide by `zram_cap` → fallback: detach when
  `RAM_used < 50% of MemTotal`.
- **Tools:** rely on Magisk busybox applets (`swapon`, `swapoff`, `fallocate`,
  `mkswap`) — system context has no Termux PATH. Magisk runs module scripts in
  busybox standalone mode.
- **Reboot while attached:** swap state is not persistent; daemon re-evaluates
  from scratch each boot. Swapfile signature persists in the file.

## Uninstall (`uninstall.sh`)

- `swapoff /data/swapfile_magisk.img` (ignore errors).
- `rm -f /data/swapfile_magisk.img`.

Runs on removal via the Magisk app. A manual module-folder deletion will **not**
trigger it — which is exactly why the swapfile lives at an obvious path with an
obvious name, so a rooted user can delete it manually and reclaim the space.

## Migration note (this device)

An existing `~/.swapfile` (created by a prior session, 2 GB, priority 1) is
currently active and will trip the install abort check in step 1. Before
installing this module, remove the swap lines from `~/.bashrc` and run
`swapoff ~/.swapfile`. The module will not modify `~/.bashrc` automatically.

## Out of scope (YAGNI)

- Multiple fixed-size module variants.
- Config file for thresholds/interval (values fixed in scripts).
- `vm.swappiness` tuning.
- Multi-arch helper binaries (single aarch64 target).
