# steamos-nvidia-installer

**Install real SteamOS on any PC with an NVIDIA RTX graphics card.**

[![steamos-nvidia-installer demo](https://img.youtube.com/vi/S3PcLhEXTK4/maxresdefault.jpg)](https://youtu.be/S3PcLhEXTK4)

Valve's SteamOS recovery image only ships drivers for AMD hardware. This
script takes the official recovery image and produces a bootable USB
installer with the NVIDIA driver baked in — including self-healing OS
updates, so updating from inside Steam keeps working afterwards.

Everything is built from the official image on your own machine. Nothing
from Valve is redistributed here.

> Independent hobby project — **not affiliated with or endorsed by Valve or
> NVIDIA.** See [LICENSE](LICENSE).

---

## What you need

**A Linux machine to build the USB image on** (any Arch Linux or Arch-based installation — including minimal `archinstall` setups, EndeavourOS, CachyOS, Manjaro, or the Arch Live ISO):

- ~20 GB free disk space
- root (`sudo`)
- All required host tools (`util-linux`, `btrfs-progs`, `rsync`, `curl`, `kmod`, `zstd`, `bzip2`, `tar`, `sed`, `gawk`, `grep`, `findutils`, `python`, `binutils`, `coreutils`, `pacman`) are **checked automatically at startup** and **auto-installed via `pacman`** if any are missing (e.g., `btrfs-progs` on ext4 Arch installs). Pass `--no-auto-install` to disable automatic installation.

**The target machine** (where SteamOS will be installed):

- NVIDIA **GTX 16 / RTX 20-series or newer** — the open kernel driver only supports
  Turing and later, so GTX 10 series and older will **not** work
- UEFI boot, **Secure Boot disabled**
- A USB stick or external drive of **16 GB or more** to flash the installer to

---

## Step 0 — Get this script

Everything lives in a single self-contained script (`steamos-nvidia-installer.sh`). Clone the repo:

```bash
git clone https://github.com/28allday/steamos-nvidia-installer.git
cd steamos-nvidia-installer
```

Or download just the script directly (all features included — no companion files required):

```bash
curl -O https://raw.githubusercontent.com/28allday/steamos-nvidia-installer/main/steamos-nvidia-installer.sh
chmod +x steamos-nvidia-installer.sh
```

See [CHANGELOG.md](CHANGELOG.md) for recent changes.

## Step 1 — Run the interactive wizard (fully automated!)

Just run the script with **no arguments** (or `--interactive` / `-i`):

```bash
sudo ./steamos-nvidia-installer.sh
```

The interactive wizard handles everything for you:

1. **SteamOS Image (auto-downloaded & cached from Valve)** — queries Valve's live servers and lets you pick:
   - The **latest official SteamOS Recovery/Repair image** *(recommended — full one-click USB SSD installer)*
   - **SteamOS Beta / Preview raw `.img.zst` builds** directly from Valve's `/steamdeck/` index *(direct-boot/flash image)*
   - Or any local `.img` / `.img.bz2` / `.img.zst` / `.img.zip` file or custom URL
2. **NVIDIA Open Driver (with live recommendations)** — queries Arch Linux live and shows `latest` *(recommended)*, recent production fallback branches, `580` (pre-590, no `egl-wayland2`), `575` (Valve reference), or any custom version.
3. **Update Mode & SteamOS Channel (including Preview / Beta / Main)** — choose self-healing updates *(recommended)* and optionally pre-configure the installed system's OS update channel to **`stable`**, **`beta`**, **`preview`**, or **`main`** (applied automatically on first boot of the installed SSD while keeping the full USB SSD installer!).
4. **Optional build settings & direct USB flashing** — uses **8 GiB rootfs-A/B by default** (plenty of room for the full NVIDIA driver including CUDA/OpenCL/OptiX and future SteamOS updates; `--stock-rootfs` keeps 5 GiB), and optionally flashes the finished image straight onto a removable USB stick at the end (using a USB-only safety picker that hides internal drives).

### Non-interactive / fully scripted automation

Everything in the wizard is also available via CLI flags — no manual downloads needed:

```bash
# Download latest stable SteamOS recovery + latest Arch NVIDIA driver (8 GiB rootfs by default):
sudo ./steamos-nvidia-installer.sh --download latest

# Download latest stable recovery + pre-configure SteamOS Preview channel:
sudo ./steamos-nvidia-installer.sh --download stable --steamos-channel preview --driver latest

# Download the newest SteamOS Beta/Preview raw .img.zst build directly:
sudo ./steamos-nvidia-installer.sh --download beta --driver latest

# Or use an already-downloaded local image (.img, .img.bz2, .img.zst, or .img.zip):
sudo ./steamos-nvidia-installer.sh steamdeck-<version>.img
```

This copies the image (**the original is never modified**), resolves the
NVIDIA open driver from Arch Linux (the current one, or the branch you asked
for with `--driver`), pins it to permanent archive URLs, verifies every binary is compatible with the image's glibc, compiles
the kernel module against the image's exact kernel in a throwaway build
chroot, installs the driver, and adds the detailed one-click SSD installer to the desktop.
Takes roughly 10–20 minutes. The result is:

```
steamdeck-<version>-nvidia-usbinstall.img
```

- **NVIDIA `nvidia-powerd` Dynamic Boost** is enabled out of the box (including across self-healing OS updates) so mobile GPUs in laptops and mini PCs unlock their full power limit, paired with a desktop-safe systemd drop-in so desktop GPUs exit cleanly without putting systemd into a degraded state.

### Picking a driver branch

By default you get whatever `nvidia-open` current Arch ships. To pin a
specific branch instead — SteamOS itself ships 575.x — pass `--driver`:

```bash
sudo ./steamos-nvidia-installer.sh --driver 580 steamdeck-<version>.img
```

The argument is `latest` (default) or a version prefix: a branch (`580`), a
release (`580.105.08`), or an exact build (`580.105.08-4`). The newest
matching build is taken from
[Arch's package archive](https://archive.archlinux.org/packages/n/nvidia-utils/),
and the matching `nvidia-open-dkms`, `lib32-nvidia-utils` and any support
package the frozen SteamOS image lacks (e.g. `egl-wayland2`, only a
dependency from 590 on) are pinned to the same release. Turing (RTX
20-series) or newer is required on every branch.

Rebuilding with a different branch in the same `--workdir` is fine — the
build overlay is cleared automatically when the cached version doesn't match
(the downloaded packages are kept).

## Step 3 — Flash it to USB

```bash
sudo dd if=steamdeck-<version>-nvidia-usbinstall.img of=/dev/sdX bs=4M status=progress conv=fsync
```

Replace `/dev/sdX` with your USB stick (check with `lsblk` — **everything on
it will be erased**).

## Step 4 — Boot the USB and install

1. Boot the target machine from the USB stick (UEFI boot menu, Secure Boot off).
2. It boots into a SteamOS desktop. Double-click one of the icons:
   - **Install SteamOS (NVIDIA) to Hard Drive** — fresh install; erases the
     chosen disk completely.
   - **Upgrade SteamOS (NVIDIA) — keeps games & data** — reinstalls only the
     OS partitions on a disk that already has SteamOS, preserving your games,
     saves and Steam login.
3. **Pick the target SSD with full drive details**:
   - Internal SSDs (NVMe, then SATA) are listed first, and the live USB boot stick is automatically excluded.
   - The selection table shows **Device**, **Drive Type** (NVMe SSD / SATA SSD / HDD / USB), **Size** in both decimal and binary units (e.g. `1 TB (931.5 GiB)`), **Model**, **Serial Number** (so identical SSD models cannot be confused), and **Detected Content / Partitions** (Windows, Linux, SteamOS, volume labels, or Empty).
   - After selecting a drive, a **detailed verification screen** displays the full hardware path (PCIe/M.2 slot & link speed or SATA port, `/dev/disk/by-id`, firmware) and every single partition on that SSD, with a **Back — Choose Another Drive** option.
   - In fresh-install mode, erasing a drive that already contains partitions or an OS triggers an extra final safety check.
   - Running Valve's `repair_device.sh` directly without `STEAMOS_TARGET_DISK` also opens this SSD selector (with an automatic terminal fallback if no GUI display is available), so it never silently targets `/dev/nvme0n1`.
4. Confirm and wait a few minutes. The machine powers off when done.
5. Remove the USB stick and boot. First boot lands in the Steam setup
   screen, then it's a normal SteamOS machine — Game Mode, Desktop Mode,
   the lot.

---

## OS updates

Updates from inside Steam **just work** (this is the default). Valve's
updater stages the new OS version as usual, then the driver is
automatically rebuilt for the new version before the reboot prompt appears
(adds 10–20 minutes to an update). If the rebuild fails for any reason,
the update is cancelled and the machine keeps booting the current working
system — it fails safe.

As a second safety net, a small service checks at every shutdown: if the
next boot would switch to an OS version that doesn't have the driver
(an update that went around the rebuild, say), it cancels the switch and
the machine boots the current working system again.

To move to a **different driver** later, rebuild the USB image (each run
re-resolves the driver — latest by default, or whatever `--driver` names)
and reinstall using the **Upgrade** icon. The installed system stays on the
driver it was built with until you do; updates never drift it to another
version.

Alternative update modes at build time:

| Flag | Behaviour |
|---|---|
| *(default)* | Self-healing updates as described above |
| `--hold-updates` | Steam always reports "up to date" — OS is frozen |
| `--no-hold-updates` | Stock updates — **an OS update will remove the driver** |

## 8 GiB rootfs-A/B (enabled by default)

Valve ships rootfs-A/B at 5 GiB, which frequently hits "no space left on device" during NVIDIA driver or SteamOS updates. `steamos-nvidia-installer.sh` enables **8 GiB (8192 MiB) rootfs-A/B by default** (customizable via `--target-root-mib SIZE`, or opt out with `--stock-rootfs`):

- **Fresh install** — "Install SteamOS (NVIDIA) to Hard Drive" creates rootfs-A and rootfs-B at 8 GiB cleanly from the start (costs only 6 GiB total extra space; no data relocation involved), and self-healing updates automatically keep the btrfs filesystem expanded to fill all 8 GiB on every future SteamOS update.
- **Upgrade an existing 5 GiB install** — "Upgrade SteamOS (NVIDIA) — keeps games & data" prompts a dialog asking whether to grow rootfs-A/B in place (**Grow now** vs **Skip**). Note: growing an *already existing* 5 GiB install in place moves `/home` data on disk (checksum-verified, resumable, still considered experimental — back up important data before choosing **Grow now**, or click **Skip** to keep existing sizes). On systems already installed at 8 GiB, nothing is moved.

The extra room is also what makes
[decky-nvidia-update](https://github.com/moi952/decky-nvidia-update) practical — a Decky
Loader plugin that lets you pick and install any driver version straight from the running
system's Quick Access menu, no USB stick, no repair image, no reinstall, no reboot until
you're actually ready for one. Once the system has the extra headroom, install the plugin
and switch driver versions at will, without ever touching a USB stick again.

## All options

```
-i, --interactive       Launch the guided interactive setup wizard (auto-starts
                        when run with no arguments in a terminal).
--download [SPEC]       Auto-download & decompress a SteamOS image from Valve:
                        latest/stable (default), beta, preview, main, a version
                        like 3.8.14 or 3.9.7, or a direct URL.
--download-dir DIR      Cache directory for downloaded SteamOS images.
--steamos-channel CH    Pre-configure OS update channel on the installed SSD:
                        stable (default), beta, preview, or main.
--driver SPEC           Driver to install: latest (default), or a branch/version
                        prefix — 580, 580.105.08, 580.105.08-4.
--hold-updates          Hard-hold OS updates instead of self-healing.
--no-hold-updates       Stock update behaviour (driver lost on update!).
--no-installer          Skip the desktop installer — just a bootable patched OS.
--skip-sigcheck         Disable pacman signature checks in the build chroot.
--no-auto-install       Disable automatic pacman installation of missing Arch
                        host packages (fail immediately with manual command).
--workdir DIR           Build cache location (~3 GB, speeds up reruns).
--target-root-mib MIB   Size of rootfs-A/B in MiB (default 8192 = 8 GiB;
                        Valve ships 5120 = 5 GiB).
--stock-rootfs          Keep Valve's stock 5 GiB rootfs-A/B instead of 8 GiB.
--grow-rootfs           Enlarge rootfs-A/B (default; kept for compatibility).
--flash-usb             Offer an interactive USB-only flasher after building.
-y, --yes               Skip interactive confirmation prompts.
```

## Troubleshooting

**Black screen on first boot of the installed system** — power-cycle once
before digging deeper; SteamOS hides its boot console (it lives on tty4–6),
so a working boot can look black for a while. If it persists, press
`Ctrl+Alt+F3`, log in as `deck`, and run `steamos-session-select plasma`
to get a desktop for diagnosis.

**The build says "No repair_device.sh in image home"** — the `.img` you
fed it isn't the recovery/repair image. Use the recovery image from the
link in Step 1.

**Black screen after an OS update on SteamOS 3.9** — images built before
this fix didn't rebuild the driver for updates applied from Steam on 3.9:
3.9 runs its updater under a new name, so the update went around the
rebuild (#23). To recover, SSH in (or use another TTY) and, as root, set
`image-invalid: 1`, `boot-requested-at: 0` and `boot-attempts: 0` in the
broken slot's `/esp/SteamOS/conf/<A|B>.conf`, then reboot — you're back on
the version that worked. Don't switch the update channel while you're
there: that applies the channel's newest image straight away. Then rebuild
the USB with the current script and reinstall with the **Upgrade** icon
(keeps your games); updates from Steam are covered again from then on.

**pacman signature errors during the build** — rerun with
`--skip-sigcheck` (packages come from Valve's and Arch's own servers over
HTTPS).

**Hybrid graphics laptops (iGPU + RTX)** — desktops with only an RTX card
are the clean path. On hybrids the iGPU may own the boot display; results
vary.

**Screen flickering or artifacts when the cursor is idle** — usually
adaptive sync (VRR). Try, in order: turn off adaptive sync on the
monitor/in display settings; disable VRR for the output
(`kscreen-doctor -o` to find the output ID, then
`kscreen-doctor output.<ID>.vrrpolicy.never` and reboot); set
`KWIN_DRM_NO_DIRECT_SCANOUT=1`; or enable developer settings and toggle
**force composite pipeline**. Lowering Automatic Image Scaling one step
has also worked. (Community fixes from issue #7.)

**Xbox controller pairs but sticks/buttons do nothing** (rumble and
battery status work) — the controller firmware is too old for the kernel's
Bluetooth LE pairing. Connect it to a Windows machine, update its firmware
in the **Xbox Accessories** app, and pair again. (From issue #12.)

**Steam logged out / games gone after a reflash** — images built before
the OOBE steam-wrapper fix wiped Steam's data on every boot of the
installed system until the first OS update. Rebuild with the current
script; the wipe is disabled at build time.

**Games crashing with a SIGSEGV** — MangoHud's 32-bit overlay
(`libMangoHud.so`) has a hard `DT_NEEDED` link on `libxkbcommon.so.0`, but
`lib32-libxkbcommon` isn't in SteamOS's base image or in `lib32-mangohud`'s
own dependencies, so the 32-bit overlay injection fails outright for any
game with a 32-bit component — first diagnosed on Halo MCC, not specific
to it or to anti-cheat. Images built with the current script include
`lib32-libxkbcommon` at build time; on an older install, rebuild or follow
the [full write-up and persistent fix](docs/mangohud-32bit-crash-fix.md).

## Security note

The installed system ships a passwordless-sudo drop-in for the `deck` user
(the desktop installer needs it). Once you've set a password
(`passwd` in Desktop Mode), remove it:

```bash
sudo rm /etc/sudoers.d/zz-deck-nopasswd
```

## Disclaimer

Not affiliated with, authorised by, or endorsed by Valve or NVIDIA. SteamOS
is Valve's; the NVIDIA driver is NVIDIA's. This is an independent hobby
project that wires them together on your own hardware — use at your own
risk. Tested on SteamOS 3.8.10–3.8.14 recovery images with an RTX 5060 Ti
and NVIDIA driver 610.43.03.
