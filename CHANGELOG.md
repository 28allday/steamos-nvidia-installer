# Changelog

All notable changes to `steamos-nvidia-installer` are documented in this file.

## [Unreleased]

### Added
- **Upfront host dependency checker & Arch Linux auto-installer (`ensure_host_tools`):**
  - Verifies all required host tools upfront (before starting the interactive wizard or downloading multi-GB SteamOS images) instead of failing mid-run after extraction: `pacman`, `util-linux` (`losetup`, `blkid`, `lsblk`, `findmnt`, `mount`, `umount`, `mountpoint`), `btrfs-progs` (`btrfs`), `rsync`, `curl`, `kmod` (`depmod`, `modprobe`), `zstd`, `bzip2`, `tar`, `sed`, `gawk` (`awk`), `grep`, `findutils` (`find`), `python` (`python3`), `binutils` (`readelf`), and `coreutils` (`chroot`).
  - Automatically installs missing packages via `pacman` on any Arch Linux / Arch-based host (handling both synced systems, stale sync databases, and fresh Arch Live ISOs where `/var/lib/pacman/sync` is not yet initialized), then re-verifies every required binary.
  - Added `--no-auto-install` to opt out of automatic package installation and print the exact manual `pacman` command instead.
  - Proactively loads and checks required kernel modules (`loop`, `btrfs`, `overlay`) with a clear diagnostic if an Arch kernel upgrade requires a reboot before modules can load.
- **Interactive setup wizard (`-i` / `--interactive`, auto-starts with no arguments on a TTY):**
  - Live discovery and automatic resumable download/decompression (`.img.bz2`, `.img.zst`, `.img.zip`) of official SteamOS Recovery/Repair images from `steamdeck-images.steamos.cloud/recovery/` (with the latest OOBE recovery image highlighted as recommended) as well as recent SteamOS Beta/Preview raw `.img.zst` builds from `steamdeck-images.steamos.cloud/steamdeck/`.
  - Live Arch Linux & Arch Archive lookup of `nvidia-open` driver branches (`latest`, previous production fallback branches, `580`, `575`, or custom version prefix) with clear recommendations.
  - Optional pre-configuration of the SteamOS OS update channel (`--steamos-channel stable|beta|preview|main`), applied once on first boot of the installed SSD via `atomupd-manager switch-branch` (or `steamos-select-branch`), allowing Preview/Beta/Main tracking while keeping the full one-click USB SSD installer and self-healing NVIDIA driver updates.
  - Non-interactive CLI automation flags: `--download [SPEC]`, `--download-dir DIR`, `--steamos-channel CH`, `--flash-usb`, `-y`/`--yes`.
- **Detailed, confusion-proof target SSD selector (`select_disk.sh`):**
  - Replaces the minimal single-column disk list with a wide multi-column `zenity --list --radiolist` showing **Device**, **Drive Type** (NVMe SSD / SATA SSD / HDD / USB External), **Size** in both decimal and binary units (e.g. `2 TB (1.82 TiB)`), **Model**, **Serial Number** (preventing confusion between identical SSD models), and **Detected Content / Partitions** (Windows, Linux OS, SteamOS, LUKS, volume labels, `[MOUNTED]`, or Empty).
  - Sorts internal SSDs first (NVMe → SATA → other SSD → HDD → USB/External) and robustly excludes the live USB boot disk (resolving btrfs subvolume paths and parent block devices).
  - Adds a detailed **verification screen** with full hardware metadata (PCIe/M.2 slot path & link speed/width, SATA path, `/dev/disk/by-id`, firmware, partition table) and a complete per-partition listing, with `--default-cancel` and a **Back — Choose Another Drive** loop.
  - Adds an extra **Final Safety Check** confirmation dialog in fresh-install (`all`) mode whenever the chosen drive contains existing partitions/OS data or is an external/USB drive.
  - Hooks into `repair_device.sh` when `STEAMOS_TARGET_DISK` is unset so direct invocations (e.g. via Valve's stock recovery icons or terminal) also launch the SSD selector instead of silently defaulting to `/dev/nvme0n1`.
  - Includes an interactive terminal fallback when no GUI display (`zenity`) is available.
- **Dynamic Boost support for mobile & mini-PC GPUs (integrates [#22](https://github.com/28allday/steamos-nvidia-installer/pull/22) by @owenqyzhang):**
  - Enables `nvidia-powerd` at initial image build time and during post-update self-healing `repatch.sh` so laptop-class GPUs (including mobile chips in AC-only mini PCs like ROG NUC) unlock full Dynamic Boost power limits.
  - Adds `/etc/systemd/system/nvidia-powerd.service.d/10-desktop-safe.conf` (`Type=simple`, `BusName=`, `SuccessExitStatus=1`, `Restart=no`) so desktop GPUs (where `nvidia-powerd` immediately exits with status 1) stay cleanly `running` instead of marking systemd `degraded`.
- **Optional USB-only flasher (`--flash-usb`):**
  - After building the output image, interactively lists only removable/USB drives (hiding internal drives and the host OS disk) with size, model, serial number, and current partitions, requiring exact device-name confirmation before unmounting and writing with `dd`.
- **Early non-repair image check:**
  - Fails fast (or automatically switches to `--no-installer` for selected raw Beta/Preview `.img.zst` builds) right after mounting the image instead of after 15–20 minutes of DKMS compilation.

### Changed
- **Single self-contained script:** Consolidated `patch_grow_rootfs.sh` and `grow_rootfs.fn.sh` directly into `steamos-nvidia-installer.sh` so single-file `curl` downloads include 100% of features (including both fresh-install and in-place upgrade rootfs resizing) with no missing companion-file warnings.
- **8 GiB `rootfs-A/B` enabled by default:** Sets `GROW_ROOTFS=1` and `TARGET_ROOT_MIB=8192` out of the box so fresh NVIDIA SteamOS installations avoid running out of space during driver and OS updates (added `--stock-rootfs` to opt back into Valve's stock 5 GiB layout).
- **Updated `README.md`** to document the single-script setup, interactive wizard, automatic SteamOS/Preview downloads, detailed SSD picker, 8 GiB default rootfs, and USB flasher.

### Fixed
- Guarded host `udevadm control --reload` so minimal Arch installations or chroot/container environments without a running `systemd-udevd` do not abort the build.
- Restored truncated trailing `r` characters in embedded `grow_rootfs` (`_resume_state_clear`, `self_dir`), `flash_output_to_usb` (`par`), comments, and `README.md`.

### Removed
- Removed `patch_grow_rootfs.sh` and `grow_rootfs.fn.sh` (merged into `steamos-nvidia-installer.sh`).
- Removed `--trim-cuda` so the full NVIDIA driver payload (including CUDA, OpenCL, NVVM, and OptiX) is always installed.
