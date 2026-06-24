# Swapfile Magisk Module

A Magisk module that adds a **flash-backed swapfile** to an Android device and brings it online **only when memory pressure demands it** — to stop the low-memory killer (lmkd / Samsung Chimera) from killing your background apps.

> **Why not just rely on zram?** zram is RAM-backed: compressing pages doesn't free *physical* RAM. Under real pressure the kernel thrashes and lmkd starts killing apps **even with zram "free"**. Only a real swap on flash frees physical RAM. This module supplies that flash valve, but keeps it idle until it's actually needed so zram (fast, no wear) does the everyday work.

## What it does

- On boot, a tiny **one-shot monitor** watches memory.
- When **zram fills to ~80%** (or memory PSI spikes), it attaches a pinned swapfile **above zram** (offload priority) so new pages go to flash and physical RAM is freed → lmkd stops killing apps.
- Then the monitor **exits**. It never detaches (a **reboot** is the reset), so there's no polling loop, no battery cost, and no risk of a runaway `swapoff`.

The swapfile lives at **`/data/swapfile_magisk.img`** — obvious name, easy to delete by hand if you ever need to.

## Requirements

- **Magisk** (installs from the Magisk app, in normal boot — *not* recovery)
- **F2FS `/data`** (the module aborts on other filesystems)
- **arm64** device
- Kernel with F2FS swapfile support (mainline ≥ 5.3, or a vendor backport — the installer smoke-tests this and aborts if missing)

## Install

1. Download a size from the [latest release](https://github.com/ptrkhh/swapfile-magisk-module/releases/latest):
   - `swapfile_magisk-2GB.zip`
   - `swapfile_magisk-4GB.zip`
   - `swapfile_magisk-8GB.zip`
2. Magisk app → **Modules → Install from storage** → pick the zip.
3. **Reboot.**

The installer pins + allocates the file, runs a `swapon` smoke test, and leaves swap **off** — the monitor brings it online on demand. Installing a different size later just replaces the current one.

## How it works

| Piece | Role |
|------|------|
| `pinhelper` (arm64) | Sets the F2FS pin ioctl so the file is contiguous and `swapon`-able. Runs once at install. |
| `customize.sh` | Install: abort checks (foreign swap / non-F2FS), pin + `fallocate` + `mkswap`, `swapon -p` smoke test. |
| `service.sh` | Boot (`late_start`): launches the monitor detached. |
| `swap-monitor.sh` | One-shot: polls every 5 s; when the trigger holds for 2 polls, `swapon -p 153` the file, log, **exit**. |
| `lib/swap-logic.sh` | Pure decision/parse helpers (unit-tested, no root). |
| `uninstall.sh` | Best-effort `swapoff` (timeout-bounded) + delete file + state dir. |

**Attach trigger** (whichever trips first, sustained 2 polls):

```
PSI 'some avg10' > ATTACH_PSI        # burst gate (rarely reached by design)
OR  zram used ≥ ZRAM_PCT % of cap    # capacity gate (the real workhorse)
OR  RAM used ≥ RAM_PCT %             # capacity gate when no zram exists
```

The swapfile attaches at **priority 153** — above zram's default `-2` — so once on, flash takes new pages (offload), freeing physical RAM. Note: with offload priority, zram can only drain after the file attaches, so the zram-% at attach is roughly the most zram you'll use — hence the 80% default (let zram do most of the work first).

## Tuning

Defaults are baked into [`src/lib/swap-logic.sh`](src/lib/swap-logic.sh). To change them on an installed module, edit `/data/adb/modules/swapfile_magisk/lib/swap-logic.sh` and reboot.

| Var | Default | Meaning |
|-----|---------|---------|
| `ZRAM_PCT` | `80` | Attach once zram is this % full. Higher = more zram use, less margin before kills. |
| `RAM_PCT` | `80` | Same, for devices with no zram. |
| `ATTACH_PSI` | `60` | Attach if PSI `some avg10` exceeds this. Set high so the zram gate is the de-facto trigger; lower it to react to sudden bursts. |
| `SWAP_PRIO` | `153` | Swapfile priority (above zram → offload). |
| `POLL` / `HOLD` | `5` / `2` | Poll every 5 s; trigger must hold 2 polls (~10 s) before attaching. |

## Logs

```
/data/adb/swapfile_magisk/monitor.log
```
One line at startup and one at attach, e.g.:
```
monitor start: attach at PSI>60 OR zram>=80% (poll 5s, hold 2), prio 153
ATTACH psi=6.96 zram=2584648/3145724 ram_used=4771640/5784264 prio=153 — monitor exiting (no detach by design)
```

## Uninstall

Remove the module in the Magisk app. `uninstall.sh` runs a timeout-bounded `swapoff` and deletes the file + state dir. If `swapoff` can't finish (large active swap), it leaves the file and tells you to reboot then delete `/data/swapfile_magisk.img` manually.

## Notes & limitations

- **F2FS `/data` only.** The pin-based `swapon` is F2FS-specific.
- **No dynamic detach.** Once attached it stays for the session; reboot to reset. This is deliberate — swapoff of a large, highest-priority file can't drain under pressure and risks OOM.
- **Bursts have a hard limit.** Opening ~15 heavy apps at once can outrun swap-out bandwidth (a physical-RAM watermark breach), which no swap config fully prevents. Realistic use (a few apps at a time) is the target.
- **Flash wear is negligible** in practice: flash is only *written* under pressure, and UFS endurance (hundreds of TB) dwarfs swap traffic.

## Build from source

Requires the Android NDK clang (`aarch64-linux-android-clang`) to compile `pinhelper`, plus `zip`:

```sh
bash build/build.sh      # → dist/swapfile_magisk-{2,4,8}GB.zip
bash tests/run.sh        # unit tests for the decision logic (no root needed)
```

## Design docs

Full design rationale and the on-device tuning history are in [`docs/superpowers/specs/`](docs/superpowers/specs/) and [`docs/superpowers/plans/`](docs/superpowers/plans/).

## License

MIT
