#!/bin/bash
#
# steamos-nvidia-installer.sh — turn a CLEAN SteamOS OOBE repair image into a
# one-click USB installer with NVIDIA (RTX) driver support baked in.
#
# Installs the CURRENT Arch Linux nvidia-open driver by default (Valve's own
# mirror only pins an older 575.x) — or any branch you name with --driver.
# The version is resolved once at build time, pinned to
# permanent archive.archlinux.org URLs, and the on-device self-heal repatch
# reuses those exact packages, so the installed system stays on one known
# driver even across OS updates. Safety: NVIDIA's userspace
# blobs target ancient glibc, and the Arch-compiled helpers the newer
# drivers need (egl-wayland2) are small — but the build still extracts every
# downloaded package and verifies no binary needs a newer glibc than the
# image ships (frozen SteamOS 3.8 = glibc 2.41; current Arch = 2.43, so
# blind installs of Arch-compiled libs are NOT safe in general).
#
#   sudo ./steamos-nvidia-installer.sh steamdeck-oobe-repair-<ver>.img
#
# Output: <image>-nvidia-usbinstall.img  →  dd to a USB stick, boot it on the
# target machine (UEFI, Secure Boot off), double-click
# "Install SteamOS (NVIDIA) to Hard Drive", pick a disk, done.
# The input image is copied first and never modified.
#
# What it does, in one pass over one copy:
#   1. Builds nvidia-open (DKMS) against the image's exact neptune kernel in
#      a throwaway overlayfs chroot, using Valve's frozen Arch mirror — the
#      toolchain/headers never enter the image. Copies only the driver
#      payload (modules, nvidia-utils, lib32, egl-*, GSP firmware) into the
#      rootfs and registers it in the pacman db.
#   2. Blacklists nouveau + enables nvidia-drm KMS via modprobe.d AND the
#      kernel cmdline (grub.cfg on the efi partition + /etc/default/grub —
#      the latter is what the installed system's regenerated grub uses).
#   3. Makes OS updates SELF-HEALING (default): updating from within Steam
#      works — Valve's updater stages the new OS in the spare A/B slot as
#      usual, then a wrapper around steamos-update rebuilds the NVIDIA
#      driver for the new OS (in a chroot on the new slot, from that
#      version's own repo branch) before the reboot prompt appears. If the
#      rebuild fails, the update is cancelled and the machine keeps booting
#      the current working system. The wrapper sits on whichever file Steam's
#      updater resolves to (steamos-update on 3.8, holo-update on 3.9), and
#      a shutdown guard refuses to switch to a new OS image that has no
#      driver, whatever path the update took. Alternatives: --hold-updates makes Steam
#      always report "up to date" (old behaviour), --no-hold-updates leaves
#      stock update behaviour (an OS update then removes the driver!).
#   4. Adds the one-click installer: Valve's own repair_device.sh (which
#      installs by CLONING the running system, so the driver propagates)
#      patched for generic hardware — target-disk override, /dev/sdX
#      partition-suffix autodetect, NVMe-sanitize skipped on non-NVMe and
#      tolerated when a drive doesn't implement it —
#      plus a zenity disk-picker wrapper, a desktop icon, and NOPASSWD sudo
#      for deck (remove /etc/sudoers.d/zz-deck-nopasswd on the installed
#      system once you set a password).
#
# Options:
#   --driver SPEC      Which NVIDIA driver to install. "latest" (default) =
#                      whatever current Arch ships. Otherwise a branch or
#                      version prefix — 580, 580.105.08, 580.105.08-4 — and
#                      the newest matching build is taken from the Arch
#                      archive. SteamOS itself ships 575.x; nvidia-open
#                      needs Turing (RTX 20xx) or newer whichever you pick.
#   --hold-updates     Hard-hold OS updates instead of self-healing (Steam
#                      always shows "up to date").
#   --no-hold-updates  Stock update behaviour — DANGER: an OS update boots an
#                      unpatched system (A/B fallback saves you, driver lost).
#   --no-installer     Skip step 4 (produce a plain bootable patched OS).
#   --trim-cuda        Drop CUDA/OpenCL/NVVM/OptiX libs (~350 MB smaller).
#   --skip-sigcheck    Disable pacman signature checks in the build chroot.
#   --workdir DIR      Build dir (~3 GB; default: alongside the output).
#                      Kept between runs — caches the driver build.
#   --grow-rootfs      EXPERIMENTAL, not maintainer-tested: moves home's data.
#                      Enlarge rootfs-A/B beyond Valve's stock 5GiB (off by
#                      default: a USB built without this flag behaves
#                      exactly like one built without this feature at all —
#                      PART_SIZE_ROOT stays 5120 and repair_device.sh's
#                      imageroot() is not touched). Implied by
#                      --target-root-mib.
#   --target-root-mib MIB
#                      Size (MiB) rootfs-A/B are grown to when --grow-rootfs
#                      (implied by this flag) is active. Default 8192
#                      (8GiB); Valve ships 5120. Applies to both a fresh
#                      "all" install and an existing install's "system"
#                      repair-time grow.
#
# Host needs: Arch-ish Linux, losetup, btrfs-progs, rsync, curl, kmod, zstd,
# python3, readelf (binutils).
# Notes: nvidia-open = RTX 20xx+ (Turing) only. Target machines need UEFI +
# Secure Boot off. First boot of an installed system lands in the gamescope
# Steam setup; if it black-screens: Ctrl+Alt+F3 → steamos-session-select plasma.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)"

# ---------------------------------------------------------------- helpers
log()  { printf '\e[1;35m[nvidia-usb]\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m[warn]\e[0m %s\n' "$*" >&2; }
die()  { printf '\e[1;31m[fail]\e[0m %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------- args
UPDATE_MODE=selfheal   # selfheal | hold | stock
ADD_INSTALLER=1
TRIM_CUDA=0
SKIP_SIG=0
DRIVER_SPEC=latest     # latest | <branch or version prefix, e.g. 580>
WORKDIR=""
IMG=""
TARGET_ROOT_MIB=8192   # MiB per rootfs-A/B slot; Valve ships 5120
GROW_ROOTFS=0          # off by default -- --target-root-mib implies it

while [[ $# -gt 0 ]]; do
  case "$1" in
    --driver)          DRIVER_SPEC="${2:?--driver needs an argument}"; shift ;;
    --hold-updates)    UPDATE_MODE=hold ;;
    --no-hold-updates) UPDATE_MODE=stock ;;
    --no-installer)    ADD_INSTALLER=0 ;;
    --trim-cuda)       TRIM_CUDA=1 ;;
    --skip-sigcheck)   SKIP_SIG=1 ;;
    --workdir)         WORKDIR="${2:?--workdir needs an argument}"; shift ;;
    --grow-rootfs)     GROW_ROOTFS=1 ;;
    --target-root-mib) TARGET_ROOT_MIB="${2:?--target-root-mib needs an argument}"; GROW_ROOTFS=1; shift ;;
    -h|--help)         sed -n '2,86p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*)                die "Unknown option: $1" ;;
    *)                 IMG="$1" ;;
  esac
  shift
done

[[ $EUID -eq 0 ]] || die "Run as root (sudo)."
[[ "$DRIVER_SPEC" == latest || "$DRIVER_SPEC" =~ ^[0-9]+(\.[0-9]+)*(-[0-9]+)?$ ]] \
  || die "--driver takes 'latest' or a version prefix like 580 / 580.105.08 / 580.105.08-4"
[[ "$TARGET_ROOT_MIB" =~ ^(0|[1-9][0-9]*)$ ]] \
  || die "--target-root-mib takes a plain number of MiB with no leading zero, e.g. 8192, 10240, 12288"
(( TARGET_ROOT_MIB >= 5120 )) \
  || die "--target-root-mib must be at least 5120 (Valve's stock rootfs size) -- got $TARGET_ROOT_MIB"
if [[ -z "$IMG" ]]; then
  # No image given — look for exactly one clean repair image next to the script.
  script_dir="$(dirname "$(realpath "$0")")"
  mapfile -t candidates < <(find "$script_dir" -maxdepth 1 -name '*.img' ! -name '*-nvidia*.img' | sort)
  case ${#candidates[@]} in
    0) die "No image given and no *.img found in $script_dir. Usage: $0 [options] <clean-oobe-repair.img>" ;;
    1) IMG="${candidates[0]}"; log "Auto-detected image: $IMG" ;;
    *) die "Multiple images in $script_dir — pass one explicitly:$(printf '\n  %s' "${candidates[@]}")" ;;
  esac
fi
[[ -f "$IMG" ]] || die "Image not found: $IMG"
for tool in losetup blkid btrfs rsync curl depmod sed awk tar zstd pacman python3 readelf; do
  command -v "$tool" >/dev/null || die "Missing host tool: $tool"
done

IMG="$(realpath "$IMG")"
OUT="${IMG%.img}-nvidia-usbinstall.img"
# match the FILENAME only — the containing dir may itself be called
# "steamos-nvidia-installer" (the repo clone), which must not trip this guard
[[ "$(basename "$IMG")" == *-nvidia*.img ]] && die "Input looks like an already-patched image — start from the clean repair image."
[[ -e "$OUT" ]] && { warn "Removing previous output $OUT"; rm -f "$OUT"; }

[[ -n "$WORKDIR" ]] || WORKDIR="$(dirname "$OUT")/.nvidia-usb-work"
MNT="$WORKDIR/mnt"          # rootfs mount
EFIMNT="$WORKDIR/efi"       # efi-A mount
HOMEMNT="$WORKDIR/home"     # home mount
UPPER="$WORKDIR/upper"      # overlay upper (build residue, cached)
OVLWORK="$WORKDIR/ovlwork"
MERGED="$WORKDIR/merged"
LOOPDEV=""
UDEV_RULE=/run/udev/rules.d/90-steamos-nvidia-installer.rules

# ---------------------------------------------------------------- cleanup
cleanup() {
  set +e
  for m in "$MERGED"/dev/pts "$MERGED"/dev "$MERGED"/sys "$MERGED"/proc \
           "$MERGED" "$EFIMNT" "$HOMEMNT" "$MNT"; do
    if mountpoint -q "$m" 2>/dev/null; then
      umount -R "$m" 2>/dev/null || umount -Rl "$m" 2>/dev/null
    fi
  done
  # sweep any udisks automounts of OUR loop device only
  if [[ -n "$LOOPDEV" ]]; then
    findmnt -rn -o TARGET,SOURCE | awk -v l="$LOOPDEV" '$2 ~ "^"l {print $1}' \
      | tac | while read -r m; do umount "$m" 2>/dev/null; done
    losetup -d "$LOOPDEV" 2>/dev/null
  fi
  if [[ -f "$UDEV_RULE" ]]; then
    rm -f "$UDEV_RULE"
    udevadm control --reload 2>/dev/null
  fi
}
trap cleanup EXIT

in_chroot() { chroot "$MERGED" /bin/bash -c "$*"; }

mkdir -p "$MNT" "$EFIMNT" "$HOMEMNT" "$UPPER" "$OVLWORK" "$MERGED"

# stale mounts from an interrupted previous run
for m in "$MERGED" "$EFIMNT" "$HOMEMNT" "$MNT"; do
  if mountpoint -q "$m" 2>/dev/null; then
    warn "Stale mount from a previous run at $m — unmounting"
    umount -R "$m" 2>/dev/null || umount -Rl "$m"
  fi
done

# keep udisks/desktop automounters away from loop partitions during the run
mkdir -p /run/udev/rules.d
echo 'SUBSYSTEM=="block", KERNEL=="loop*", ENV{UDISKS_IGNORE}="1"' > "$UDEV_RULE"
udevadm control --reload

# ------------------------------------------------------------- copy image
log "Copying image → $OUT (~8 GB)"
cp --reflink=auto "$IMG" "$OUT"

# ------------------------------------------------------------- loop mount
LOOPDEV="$(losetup -f --show -P "$OUT")"
log "Loop device: $LOOPDEV"

ROOTPART="" EFIPART="" HOMEPART=""
for part in "$LOOPDEV"p*; do
  case "$(blkid -p -s PART_ENTRY_NAME -o value "$part" 2>/dev/null)" in
    rootfs-A) ROOTPART="$part" ;;
    efi-A)    EFIPART="$part" ;;
    home)     HOMEPART="$part" ;;
  esac
done
[[ -n "$ROOTPART" && -n "$EFIPART" && -n "$HOMEPART" ]] \
  || die "rootfs-A/efi-A/home partitions not found — is this a SteamOS image?"

FSUUID="$(blkid -p -s UUID -o value "$ROOTPART")"
findmnt -rn -S "UUID=$FSUUID" >/dev/null 2>&1 \
  && die "A filesystem with UUID $FSUUID is already mounted (another copy of this image?). Unmount it first."

log "Mounting rootfs + efi + home"
mount -o compress-force=zstd:3 "$ROOTPART" "$MNT"
mount "$EFIPART" "$EFIMNT"
mount "$HOMEPART" "$HOMEMNT"

if [[ "$(btrfs property get "$MNT" ro)" == "ro=true" ]]; then
  log "Clearing btrfs read-only property"
  btrfs property set "$MNT" ro false
fi

# ------------------------------------------------- discover image details
KVER=""
for d in "$MNT/usr/lib/modules/"*neptune*; do
  [[ -d "$d" ]] && KVER="$(basename "$d")" && break
done
[[ -n "$KVER" ]] || die "No neptune kernel found in image"
log "Image kernel: $KVER"

PACDB="$MNT/usr/lib/holo/pacmandb/local"
KPKG_DIR=""
for d in "$PACDB"/linux-neptune-*-[0-9]*; do
  [[ -d "$d" ]] || continue
  case "$(basename "$d")" in
    *-headers-*|*firmware*|*rtw*) continue ;;
  esac
  KPKG_DIR="$d"; break
done
[[ -n "$KPKG_DIR" ]] || die "Could not find installed kernel package in pacman db"
KPKG_FULL="$(basename "$KPKG_DIR")"
KPKG_NAME="${KPKG_FULL%-*-*}"
KPKG_VERREL="${KPKG_FULL#"$KPKG_NAME"-}"
log "Kernel package: $KPKG_NAME $KPKG_VERREL"

JUPITER_REPO="$(awk -F'[][]' '/^\[jupiter-/{print $2; exit}' "$MNT/etc/pacman.conf")"
[[ -n "$JUPITER_REPO" ]] || die "No jupiter repo in image pacman.conf"
MIRROR="$(awk '/^Server/{print $3; exit}' "$MNT/etc/pacman.d/mirrorlist")"
HDR_URL="${MIRROR/\$repo/$JUPITER_REPO}"
HDR_URL="${HDR_URL/\$arch/x86_64}/${KPKG_NAME}-headers-${KPKG_VERREL}-x86_64.pkg.tar.zst"
curl -sfIL "$HDR_URL" -o /dev/null \
  || die "Exact-match headers not found in Valve's pool: $HDR_URL"
log "Headers package: $(basename "$HDR_URL")"

# -------------------------------------------- resolve the driver packages
# The driver set comes from Arch, not Valve's frozen mirror (which pins an
# older 575.x). Default is whatever current Arch ships; --driver <branch>
# takes the newest build of that branch out of the Arch archive instead.
# Either way the resolved URLs are pinned to permanent
# archive.archlinux.org paths (mirror URLs die when Arch bumps the version)
# — the same URLs are recorded in the image for the self-heal repatch.
ARCHIVE_URL=https://archive.archlinux.org/packages

PKG_URLS=""            # pinned URLs, space-separated (also goes in driver.conf)
PKG_URL_ARR=()         # same, indexable alongside PKG_FILES
PKG_FILES=()           # local filenames in $WORKDIR/pkgs
FETCHED=0              # how many of PKG_FILES are already downloaded
DRIVER_VERSION=""      # nvidia-utils pkgver-pkgrel
NV_PKGVER=""           # pkgver only, for cross-package consistency check
PIN_VER=""             # version pin_pkg just resolved

# pin_pkg <pkg> <spec> — resolve one package and add it to the pinned set.
# spec "latest" = what current Arch has (archive URL when it's there yet,
# else the mirror); anything else = newest archived build whose version
# starts with that prefix ("580", "580.105.08", "580.105.08-4").
pin_pkg() {
  local pkg="$1" spec="$2" repo ver file url
  if [[ "$spec" == latest ]]; then
    read -r ver file repo < <(curl -sfL "https://archlinux.org/packages/search/json/?name=$pkg" \
      | python3 -c 'import json,sys
r=[p for p in json.load(sys.stdin)["results"]
   if p["repo"] in ("core","extra","multilib") and p["arch"] == "x86_64"]
if not r: raise SystemExit(1)
p=r[0]; print(p["pkgver"]+"-"+str(p["pkgrel"]), p["filename"], p["repo"])') \
      || die "Could not resolve $pkg from archlinux.org"
    url="$ARCHIVE_URL/${pkg:0:1}/$pkg/$file"
    if ! curl -sfIL "$url" -o /dev/null; then
      url="https://geo.mirror.pkgbuild.com/$repo/os/x86_64/$file"
      curl -sfIL "$url" -o /dev/null || die "$pkg $ver not on archive.archlinux.org nor the mirror"
      warn "$pkg not yet in the Arch archive — pinning mirror URL (may go stale)"
    fi
  else
    # the archive keeps every build ever released; newest match wins
    file="$(curl -sfL "$ARCHIVE_URL/${pkg:0:1}/$pkg/" \
            | grep -oE "${pkg}-${spec}[.-][^\"<]*-x86_64\.pkg\.tar\.zst" | sort -uV | tail -1 || true)"
    [[ -n "$file" ]] || die "No $pkg build matching '$spec' in the Arch archive (bad --driver value, or no network)"
    ver="${file#"$pkg"-}"; ver="${ver%-x86_64.pkg.tar.zst}"
    url="$ARCHIVE_URL/${pkg:0:1}/$pkg/$file"
  fi
  PKG_URLS+="${PKG_URLS:+ }$url"
  PKG_URL_ARR+=("$url")
  PKG_FILES+=("$file")
  PIN_VER="$ver"
  log "  $pkg $ver"
}

# fetch_pins — download whatever pin_pkg has added since the last call
fetch_pins() {
  mkdir -p "$WORKDIR/pkgs"
  local i f
  for (( i=FETCHED; i<${#PKG_FILES[@]}; i++ )); do
    f="${PKG_FILES[$i]}"
    if [[ -s "$WORKDIR/pkgs/$f" ]]; then
      log "Cached: $f"
    else
      log "Downloading $f"
      curl -sfL "${PKG_URL_ARR[$i]}" -o "$WORKDIR/pkgs/$f.part" \
        || die "download failed: ${PKG_URL_ARR[$i]}"
      mv "$WORKDIR/pkgs/$f.part" "$WORKDIR/pkgs/$f"
    fi
  done
  FETCHED=${#PKG_FILES[@]}
}

log "Resolving NVIDIA driver packages from Arch Linux (--driver $DRIVER_SPEC)"
pin_pkg nvidia-utils "$DRIVER_SPEC"
DRIVER_VERSION="$PIN_VER"; NV_PKGVER="${PIN_VER%-*}"
log "Driver pinned: nvidia-open $DRIVER_VERSION"

# Fetch nvidia-utils first: its own dependency list decides which support
# packages have to come from Arch too — egl-wayland2 only became a
# dependency at 590, so pulling it in for older branches would be wrong.
fetch_pins

# Module source + 32-bit userspace must match nvidia-utils exactly. On
# "latest" they're resolved the same way (a just-bumped package may not be
# in the archive yet); the skew check catches a mirror caught mid-bump.
COMPANION_SPEC="$DRIVER_SPEC"
[[ "$COMPANION_SPEC" == latest ]] || COMPANION_SPEC="$NV_PKGVER"
for pkg in nvidia-open-dkms lib32-nvidia-utils; do
  pin_pkg "$pkg" "$COMPANION_SPEC"
  [[ "$PIN_VER" == "$NV_PKGVER"-* ]] \
    || die "Version skew: $pkg is $PIN_VER but nvidia-utils is $DRIVER_VERSION (mirror mid-update?) — retry in an hour"
done

# ...plus the support packages Valve's frozen repo doesn't carry at all, so
# they can only come from Arch. Every other nvidia-utils dependency
# (libglvnd, egl-wayland, egl-gbm, egl-x11) is resolved inside the build
# chroot from Valve's own mirror, which keeps the image self-consistent —
# don't add them here. egl-wayland2 only became a dependency at branch 590,
# so which of these apply depends on the driver actually chosen.
ARCH_ONLY_DEPS=" egl-wayland2 "
while read -r dep; do
  [[ -n "$dep" && "$ARCH_ONLY_DEPS" == *" $dep "* ]] || continue
  log "  $DRIVER_VERSION also needs $dep, which Valve's repo predates"
  pin_pkg "$dep" latest
done < <(tar -xOf "$WORKDIR/pkgs/${PKG_FILES[0]}" .PKGINFO \
         | awk '$1 == "depend" { print $3 }' | sed 's/[<>=].*//')
fetch_pins

# ---------------------------------------------------- glibc compatibility
# Current Arch compiles against a newer glibc than frozen SteamOS ships.
# NVIDIA's own blobs target ancient glibc so they're fine, but anything
# Arch-compiled (egl-wayland2, and whoever joins the dep list in future
# driver releases) can silently require symbols the image doesn't have.
# Extract everything and refuse to build if any ELF needs more than the
# image's glibc.
IMG_GLIBC="$(basename "$(echo "$PACDB"/glibc-[0-9]*)" | sed -E 's/^glibc-([0-9]+\.[0-9]+).*/\1/')"
[[ "$IMG_GLIBC" =~ ^[0-9]+\.[0-9]+$ ]] || die "Could not determine image glibc version"
log "Checking payload glibc requirements against image glibc $IMG_GLIBC"
SCAN="$WORKDIR/glibc-scan"
rm -rf "$SCAN"; mkdir -p "$SCAN"
for f in "${PKG_FILES[@]}"; do
  mkdir -p "$SCAN/${f%%.pkg.tar.zst}"
  tar -xf "$WORKDIR/pkgs/$f" -C "$SCAN/${f%%.pkg.tar.zst}"
done
# readelf fails on non-ELF executables (scripts) — mustn't kill the pipeline
MAX_GLIBC="$({ find "$SCAN" -type f \( -name '*.so*' -o -perm -111 \) \
  -exec readelf -V {} + 2>/dev/null || true; } | grep -o 'GLIBC_[0-9.]*' \
  | sed 's/^GLIBC_//' | sort -uV | tail -1)"
[[ -n "$MAX_GLIBC" ]] || die "glibc scan found no ELF version references — scan broken?"
if [[ "$(printf '%s\n' "$MAX_GLIBC" "$IMG_GLIBC" | sort -V | tail -1)" != "$IMG_GLIBC" ]]; then
  die "Driver payload needs glibc $MAX_GLIBC but the image only has $IMG_GLIBC — current Arch has drifted too far; this needs the .run-installer approach instead"
fi
log "OK: payload needs at most glibc $MAX_GLIBC (image has $IMG_GLIBC)"
rm -rf "$SCAN"

# --------------------------------------------------------- overlay chroot
# A cached overlay from a previous run of a DIFFERENT driver version has to
# go: pacman would happily downgrade in place, but the old version's stray
# files and modules would ride along into the image. (The package cache in
# $WORKDIR/pkgs is kept — only the build residue is thrown away.)
if compgen -G "$UPPER/usr/lib/holo/pacmandb/local/nvidia-utils-[0-9]*" >/dev/null; then
  CACHED_VER="$(basename "$(echo "$UPPER"/usr/lib/holo/pacmandb/local/nvidia-utils-[0-9]*)")"
  CACHED_VER="${CACHED_VER#nvidia-utils-}"
  if [[ "$CACHED_VER" != "$DRIVER_VERSION" ]]; then
    log "Cached build is nvidia $CACHED_VER but $DRIVER_VERSION is pinned — clearing the build overlay"
    rm -rf "${UPPER:?}" "${OVLWORK:?}"
    mkdir -p "$UPPER" "$OVLWORK"
  fi
fi

log "Setting up overlay build chroot (build residue stays out of the image)"
# index=off: allows reusing the upperdir even if a lazily-unmounted overlay
# from an interrupted previous run still references it (enables resume).
mount -t overlay overlay \
  -o "index=off,lowerdir=$MNT,upperdir=$UPPER,workdir=$OVLWORK" "$MERGED"
mount -t proc proc "$MERGED/proc"
mount --rbind /sys "$MERGED/sys";  mount --make-rslave "$MERGED/sys"
mount --rbind /dev "$MERGED/dev";  mount --make-rslave "$MERGED/dev"
rm -f "$MERGED/etc/resolv.conf"          # whiteout in upper only
cp -L /etc/resolv.conf "$MERGED/etc/resolv.conf"

PACOPTS="--noconfirm --needed"
PACCONF="/etc/pacman.conf"
if [[ $SKIP_SIG -eq 1 ]]; then
  sed 's/^SigLevel.*/SigLevel = Never/' "$MERGED/etc/pacman.conf" \
    > "$MERGED/tmp/pacman-nosig.conf"
  PACCONF="/tmp/pacman-nosig.conf"
  warn "pacman signature verification DISABLED for the build"
fi

if [[ $SKIP_SIG -eq 0 && ! -d "$MERGED/etc/pacman.d/gnupg/private-keys-v1.d" ]]; then
  log "Initialising pacman keyring in chroot"
  in_chroot "pacman-key --init && pacman-key --populate" \
    || die "Keyring init failed — rerun with --skip-sigcheck if you accept unsigned installs"
fi

# Resume: if a previous run already built everything in the overlay for THIS
# driver version, skip the download/compile and go straight to payload
# extraction. (Version check matters: Arch may have bumped since the cached
# build — then the overlay must be brought up to the newly pinned version.)
if compgen -G "$UPPER/usr/lib/modules/$KVER/updates/dkms/nvidia.ko*" >/dev/null \
   && [[ "$(in_chroot "pacman -Q nvidia-utils 2>/dev/null" | awk '{print $2}')" == "$DRIVER_VERSION" ]]; then
  log "Overlay already contains a built nvidia $DRIVER_VERSION module — reusing previous build"
else
  log "Downloading exact-match kernel headers"
  in_chroot "curl -sfL '$HDR_URL' -o /tmp/headers.pkg.tar.zst"

  log "Refreshing pacman databases"
  in_chroot "pacman --config $PACCONF -Sy"

  log "Installing headers + dkms (from Valve's mirror)"
  in_chroot "pacman --config $PACCONF -U $PACOPTS /tmp/headers.pkg.tar.zst"
  in_chroot "pacman --config $PACCONF -S $PACOPTS dkms"

  log "Installing pinned Arch driver packages (compiles the module, takes a few minutes)"
  rm -rf "$MERGED/tmp/nvpkgs"; mkdir -p "$MERGED/tmp/nvpkgs"
  for f in "${PKG_FILES[@]}"; do cp "$WORKDIR/pkgs/$f" "$MERGED/tmp/nvpkgs/"; done
  in_chroot "pacman --config $PACCONF -U $PACOPTS /tmp/nvpkgs/*.pkg.tar.zst" \
    || die "pacman -U failed. If it was a signature/keyring error (frozen image keyring vs current Arch packagers), rerun with --skip-sigcheck — the packages came over HTTPS from Arch infrastructure."

  if ! compgen -G "$MERGED/usr/lib/modules/$KVER/updates/dkms/nvidia.ko*" >/dev/null; then
    log "DKMS hook didn't build for $KVER — forcing"
    in_chroot "dkms autoinstall -k $KVER"
    compgen -G "$MERGED/usr/lib/modules/$KVER/updates/dkms/nvidia.ko*" >/dev/null \
      || die "nvidia module failed to build for $KVER (check output above)"
  fi
fi
NVIDIA_VER="$(in_chroot "pacman -Q nvidia-utils" | awk '{print $2}')"
[[ "$NVIDIA_VER" == "$DRIVER_VERSION" ]] \
  || die "Chroot has nvidia-utils $NVIDIA_VER but $DRIVER_VERSION was pinned — stale overlay? Delete $WORKDIR and rerun."
log "Built nvidia-open $NVIDIA_VER for $KVER"

# SteamOS's lib32-mangohud is missing a dependency: /usr/lib32/libMangoHud.so
# (and libMangoHud_opengl.so) carry a hard DT_NEEDED on libxkbcommon.so.0, but
# the image ships only the 64-bit libxkbcommon. The gamescope session preloads
# the overlay system-wide, so any game with a 32-bit component or anti-cheat
# helper fails the preload — seen as a SIGSEGV a minute or two after launch.
# Taken from the image's OWN frozen mirror (multilib-3.8.1x carries 1.10.0-1,
# matching the 64-bit libxkbcommon already installed), so no current-Arch
# library enters the image. Sits outside the resume branch above so a warm
# --workdir predating this still picks it up; --needed makes it a no-op after
# that. Joins the payload automatically via the pacman -Qq diff below.
log "Installing lib32-libxkbcommon (missing dep of SteamOS's lib32-mangohud)"
in_chroot "pacman --config $PACCONF -Sy" || warn "pacman -Sy failed — trying the cached db"
in_chroot "pacman --config $PACCONF -S $PACOPTS lib32-libxkbcommon" \
  || die "could not install lib32-libxkbcommon from the image's frozen mirror"

# "Before" = the pristine image's own pacman db (read directly, host-side) —
# NOT the chroot's, whose db carries installs cached in the overlay upper
# layer from previous runs and would make the diff come out empty.
pacman -Qq --dbpath "$MNT/usr/lib/holo/pacmandb" | LC_ALL=C sort > "$WORKDIR/pkgs-before.txt"
in_chroot "pacman -Qq" | LC_ALL=C sort > "$WORKDIR/pkgs-after.txt"

# ----------------------------------------------------- compute the payload
# New packages minus build-only toolchain = what ships in the image.
# nvidia-open-dkms is build-only too: it's the module SOURCE (~70 MB); the
# compiled module is copied from /usr/lib/modules separately.
BUILD_ONLY_RE='^(dkms|nvidia-open-dkms|patch|gcc|gcc-libs|make|binutils|libisl|libmpc|mpfr|pahole|python-setuptools|linux-neptune.*-headers|.*-headers)$'
mapfile -t NEW_PKGS < <(LC_ALL=C comm -13 "$WORKDIR/pkgs-before.txt" "$WORKDIR/pkgs-after.txt" \
                        | grep -Ev "$BUILD_ONLY_RE")
[[ ${#NEW_PKGS[@]} -gt 0 ]] || die "Payload package list came out empty — check $WORKDIR/pkgs-*.txt"
log "Payload packages: ${NEW_PKGS[*]}"

FILELIST="$WORKDIR/payload-files.txt"
: > "$FILELIST"
for pkg in "${NEW_PKGS[@]}"; do
  in_chroot "pacman -Qlq $pkg" >> "$FILELIST"
done

if [[ $TRIM_CUDA -eq 1 ]]; then
  log "Trimming CUDA/OpenCL/NVVM/OptiX libraries"
  grep -Ev 'libcuda|libcudadebugger|libnvidia-nvvm|libnvidia-opencl|libnvoptix|nvidia-cuda-mps|OpenCL' \
    "$FILELIST" > "$FILELIST.trim" && mv "$FILELIST.trim" "$FILELIST"
fi
sed 's|^/||' "$FILELIST" > "$FILELIST.rel"

# Space check: pacman -Qlq lists directories too — size only files/symlinks.
PAYLOAD_MB="$(set +o pipefail; cd "$MERGED" && while IFS= read -r p; do
    if [[ -f "$p" || -L "$p" ]]; then printf '%s\0' "$p"; fi
  done < "$FILELIST.rel" | { du -scm --no-dereference --files0-from=- 2>/dev/null || true; } | tail -1 | cut -f1)"
[[ "$PAYLOAD_MB" =~ ^[0-9]+$ ]] || die "Could not size the payload"
MODULES_MB="$(du -sm "$UPPER/usr/lib/modules/$KVER/updates" | cut -f1)"
AVAIL_MB="$(df -m --output=avail "$MNT" | tail -1 | tr -d ' ')"
log "Payload ≈ ${PAYLOAD_MB} MB files + ${MODULES_MB} MB modules (before btrfs zstd); rootfs has ${AVAIL_MB} MB free"
if (( PAYLOAD_MB + MODULES_MB > AVAIL_MB * 2 )); then   # zstd roughly halves it
  die "Not enough space in rootfs. Rerun with --trim-cuda."
fi

# --------------------------------------------------- install into rootfs
log "Copying driver payload into the image rootfs"
rsync -a --files-from="$FILELIST.rel" "$MERGED/" "$MNT/"
rsync -a "$UPPER/usr/lib/modules/$KVER/updates" "$MNT/usr/lib/modules/$KVER/"

log "Registering payload packages in the image's pacman db"
for pkg in "${NEW_PKGS[@]}"; do
  for ENTRY in "$UPPER/usr/lib/holo/pacmandb/local/$pkg"-[0-9]*; do
    [[ -d "$ENTRY" ]] && rsync -a "$ENTRY" "$MNT/usr/lib/holo/pacmandb/local/" && break
  done
done

log "Running depmod + ldconfig in the image"
chroot "$MNT" depmod "$KVER"
chroot "$MNT" ldconfig

log "Writing modprobe config (blacklist nouveau, enable nvidia KMS)"
cat > "$MNT/etc/modprobe.d/99-nvidia-patch.conf" <<'EOF'
# Added by steamos-nvidia-installer
blacklist nouveau
options nouveau modeset=0
options nvidia-drm modeset=1 fbdev=1
options nvidia NVreg_PreserveVideoMemoryAllocations=1
EOF

log "Enabling nvidia suspend/resume services"
chroot "$MNT" systemctl enable nvidia-suspend nvidia-resume nvidia-hibernate 2>/dev/null \
  || warn "Could not enable nvidia power services (non-fatal)"

# ------------------------------------------------- OOBE steam-reset fix
# The recovery image ships an OOBE build of steam-jupiter whose
# /usr/bin/steam wrapper deletes ~/.steam and ~/.local/share/Steam on every
# launch ("always start with a fresh steam per boot"). Installed systems
# are a clone of the running USB, so every boot wiped the user's Steam
# login, settings and installed games until the first OS update swapped in
# the normal wrapper — and any later reflash brought the wipe back
# (issue #6). Neutralise just the delete; the wrapper's bootstrap handling
# is left alone.
# /usr/bin/steam is an ABSOLUTE symlink (to /usr/bin/steam-jupiter on 3.8.14),
# so resolve it inside the image — testing "$MNT/usr/bin/steam" directly
# follows the link on the build host and finds nothing.
STEAM_WRAPPER="$(chroot "$MNT" readlink -f /usr/bin/steam 2>/dev/null || true)"
if [[ -n "$STEAM_WRAPPER" && -f "$MNT$STEAM_WRAPPER" ]] \
   && grep -q 'rm -rf --one-file-system.*STEAM_LINKS' "$MNT$STEAM_WRAPPER"; then
  log "Disabling the OOBE steam wrapper's per-boot Steam data wipe ($STEAM_WRAPPER)"
  sed -i '/rm -rf --one-file-system.*STEAM_LINKS/ s|.*|  : # per-boot Steam data wipe disabled by steamos-nvidia-installer|' \
    "$MNT$STEAM_WRAPPER"
  grep -q 'wipe disabled by steamos-nvidia-installer' "$MNT$STEAM_WRAPPER" \
    || die "steam wrapper patch failed"
else
  warn "OOBE steam wrapper wipe not found — skipping (upstream wrapper may have changed)"
fi

# --------------------------------------------------------- update strategy
# OOBE day-1 auto-migration stays masked in all modes except stock — a
# surprise multi-GB update mid-first-boot is bad UX even when self-healing.
if [[ $UPDATE_MODE != stock ]]; then
  [[ -f "$MNT/usr/lib/systemd/system/steamos-finish-oobe-migration.service" ]] \
    && ln -sf /dev/null "$MNT/etc/systemd/system/steamos-finish-oobe-migration.service"
fi

if [[ $UPDATE_MODE == hold ]]; then
  log "Holding OS updates: masking updater services, stubbing CLIs"
  [[ -f "$MNT/usr/lib/systemd/system/atomupd.service" ]] \
    && ln -sf /dev/null "$MNT/etc/systemd/system/atomupd.service"
  for bin in steamos-update steamos-update-os steamos-atomupd-client; do
    [[ -f "$MNT/usr/bin/$bin" && ! -f "$MNT/usr/bin/$bin.orig" ]] || continue
    mv "$MNT/usr/bin/$bin" "$MNT/usr/bin/$bin.orig"
    cat > "$MNT/usr/bin/$bin" <<'EOF'
#!/bin/bash
# Stubbed by steamos-nvidia-installer: an OS update would replace the rootfs
# and remove the NVIDIA driver. Original saved as $0.orig.
echo "OS updates are held on this system (NVIDIA-patched image)." >&2
# 7 = "no update available" to keep the Steam UI happy
exit 7
EOF
    chmod 755 "$MNT/usr/bin/$bin"
  done
fi

if [[ $UPDATE_MODE == selfheal ]]; then
  log "Installing self-healing update machinery"
  mkdir -p "$MNT/usr/lib/steamos-nvidia"

  # pinned driver record — repatch installs these exact packages (instead of
  # the slot's frozen repo, which is what the valve-driver variant does)
  cat > "$MNT/usr/lib/steamos-nvidia/driver.conf" <<EOF
# Written by steamos-nvidia-installer at image build time.
# repatch.sh installs the driver from these pinned URLs; to move to a newer
# driver later, rebuild the USB image with the latest script and reinstall
# (or update this file by hand with matching-version package URLs).
DRIVER_SPEC="$DRIVER_SPEC"
DRIVER_VERSION="$DRIVER_VERSION"
PKG_URLS="$PKG_URLS"
EOF
  chmod 644 "$MNT/usr/lib/steamos-nvidia/driver.conf"

  # ---- on-device re-patch tool: rebuilds the driver inside the OTHER slot
  cat > "$MNT/usr/lib/steamos-nvidia/repatch.sh" <<'REPATCH'
#!/bin/bash
# steamos-nvidia repatch — rebuild + install the NVIDIA driver into another
# partition set (normally "other", right after an OS update staged there).
# Run as root. Idempotent: exits 0 immediately if the slot already has the
# driver for its kernel. Logs to stdout (the update wrapper redirects).
set -euo pipefail

PARTSET="${1:-other}"
log() { echo "[repatch] $*"; }
die() { echo "[repatch] FAIL: $*" >&2; exit 1; }

ROOTDEV="/dev/disk/by-partsets/$PARTSET/rootfs"
EFIDEV="/dev/disk/by-partsets/$PARTSET/efi"
[[ -b "$ROOTDEV" && -b "$EFIDEV" ]] || die "partset '$PARTSET' not found (single-slot system?)"

NEWROOT="$(mktemp -d /tmp/repatch-root.XXXXXX)"
# SteamOS /home is ext4 with casefold enabled, which overlayfs rejects as an
# upperdir — so the build workspace lives inside a plain ext4 loopback image
# on /home (space for the build, no casefold).
WORKIMG=/home/.steamos-nvidia-work.img
WORK="$(mktemp -d /tmp/repatch-work.XXXXXX)"
UPPER="$WORK/upper"; OVLWORK="$WORK/ovlwork"; MERGED="$WORK/merged"

cleanup() {
  set +e
  for m in "$MERGED"/dev/pts "$MERGED"/dev "$MERGED"/sys "$MERGED"/proc "$MERGED" \
           "$NEWROOT"/efi "$NEWROOT"/dev/pts "$NEWROOT"/dev "$NEWROOT"/sys "$NEWROOT"/proc "$NEWROOT" \
           "$WORK"; do
    mountpoint -q "$m" 2>/dev/null && { umount -R "$m" 2>/dev/null || umount -Rl "$m" 2>/dev/null; }
  done
  rmdir "$NEWROOT" "$WORK" 2>/dev/null
  rm -f "$WORKIMG"
}
trap cleanup EXIT

rm -f "$WORKIMG"
truncate -s 8G "$WORKIMG"
mkfs.ext4 -q -F "$WORKIMG"
mount -o loop "$WORKIMG" "$WORK"
mkdir -p "$UPPER" "$OVLWORK" "$MERGED"

log "Mounting $ROOTDEV"
mount -o compress-force=zstd:3 "$ROOTDEV" "$NEWROOT"
WAS_RO=0
if [[ "$(btrfs property get "$NEWROOT" ro)" == "ro=true" ]]; then
  WAS_RO=1; btrfs property set "$NEWROOT" ro false
fi

# Valve's own updater re-images whichever partition set it lands on from
# its own payload, which resets THAT slot's btrfs filesystem back to its
# original ~5GiB size even when the underlying GPT partition is bigger
# (grown by this installer's --target-root-mib, or by a USB repair).
# Fixing it up here means every future OS update self-heals the size on
# its own -- no separate Decky plugin required just to keep it correct.
# Best-effort: never worth failing the driver rebuild over.
btrfs filesystem resize max "$NEWROOT" \
  || log "WARNING: could not grow $PARTSET's filesystem to fill its partition (continuing anyway)"

KVER=""
for d in "$NEWROOT/usr/lib/modules/"*neptune*; do
  [[ -d "$d" ]] && KVER="$(basename "$d")" && break
done
[[ -n "$KVER" ]] || die "no neptune kernel in $PARTSET rootfs"
log "Target kernel: $KVER"

if compgen -G "$NEWROOT/usr/lib/modules/$KVER/updates/dkms/nvidia.ko*" >/dev/null; then
  log "Driver already present for $KVER — refreshing the update hooks only"
  mkdir -p "$NEWROOT/usr/lib/steamos-nvidia"
  cp -a /usr/lib/steamos-nvidia/. "$NEWROOT/usr/lib/steamos-nvidia/"
  if HOOKS_OUT="$(/usr/lib/steamos-nvidia/install-hooks.sh "$NEWROOT" 2>&1)"; then
    log "$HOOKS_OUT"
  else
    log "WARNING: could not refresh the update hooks in $PARTSET: $HOOKS_OUT"
  fi
  btrfs filesystem sync "$NEWROOT"
  [[ $WAS_RO -eq 1 ]] && btrfs property set "$NEWROOT" ro true
  exit 0
fi

PACDB="$NEWROOT/usr/lib/holo/pacmandb/local"
KPKG_DIR=""
for d in "$PACDB"/linux-neptune-*-[0-9]*; do
  [[ -d "$d" ]] || continue
  case "$(basename "$d")" in *-headers-*|*firmware*|*rtw*) continue ;; esac
  KPKG_DIR="$d"; break
done
[[ -n "$KPKG_DIR" ]] || die "kernel package not found in new slot's pacman db"
KPKG_FULL="$(basename "$KPKG_DIR")"
KPKG_NAME="${KPKG_FULL%-*-*}"
KPKG_VERREL="${KPKG_FULL#"$KPKG_NAME"-}"
JUPITER_REPO="$(awk -F'[][]' '/^\[jupiter-/{print $2; exit}' "$NEWROOT/etc/pacman.conf")"
MIRROR="$(awk '/^Server/{print $3; exit}' "$NEWROOT/etc/pacman.d/mirrorlist")"
HDR_URL="${MIRROR/\$repo/$JUPITER_REPO}"
HDR_URL="${HDR_URL/\$arch/x86_64}/${KPKG_NAME}-headers-${KPKG_VERREL}-x86_64.pkg.tar.zst"
log "Headers: $(basename "$HDR_URL")"
curl -sfIL "$HDR_URL" -o /dev/null || die "matching headers not in Valve's pool: $HDR_URL"

log "Building driver in overlay chroot (this takes 10-20 minutes)"
mount -t overlay overlay -o "index=off,lowerdir=$NEWROOT,upperdir=$UPPER,workdir=$OVLWORK" "$MERGED"
mount -t proc proc "$MERGED/proc"
mount --rbind /sys "$MERGED/sys"; mount --make-rslave "$MERGED/sys"
mount --rbind /dev "$MERGED/dev"; mount --make-rslave "$MERGED/dev"
rm -f "$MERGED/etc/resolv.conf"; cp -L /etc/resolv.conf "$MERGED/etc/resolv.conf"
in_chroot() { chroot "$MERGED" /bin/bash -c "$*"; }

[[ -d "$MERGED/etc/pacman.d/gnupg/private-keys-v1.d" ]] \
  || in_chroot "pacman-key --init && pacman-key --populate"
in_chroot "curl -sfL '$HDR_URL' -o /tmp/headers.pkg.tar.zst"
in_chroot "pacman -Sy"
in_chroot "pacman -Qq" | LC_ALL=C sort > "$WORK/before.txt"
in_chroot "pacman -U --noconfirm --needed /tmp/headers.pkg.tar.zst"
in_chroot "pacman -S --noconfirm --needed dkms"

# Same missing dependency the build side installs: without lib32-libxkbcommon
# the gamescope session's 32-bit MangoHud preload fails in every game with a
# 32-bit component. Non-fatal here — an overlay dependency must never brick an
# OS update. Lands in the payload via the before/after diff below.
in_chroot "pacman -S --noconfirm --needed lib32-libxkbcommon" \
  || log "WARNING: lib32-libxkbcommon install failed — 32-bit MangoHud overlay will not load"

# Driver = the exact pinned Arch packages this image was built with (NOT the
# slot's frozen repo — that only has Valve's older driver).
source /usr/lib/steamos-nvidia/driver.conf
[[ -n "${PKG_URLS:-}" ]] || die "driver.conf has no PKG_URLS"
log "Installing pinned driver $DRIVER_VERSION"
in_chroot "mkdir -p /tmp/nvpkgs"
for u in $PKG_URLS; do
  in_chroot "curl -sfL '$u' -o /tmp/nvpkgs/\$(basename '$u')" || die "download failed: $u"
done
if ! in_chroot "pacman -U --noconfirm --needed /tmp/nvpkgs/*.pkg.tar.zst"; then
  # unattended context: a keyring mismatch (frozen image keyring vs current
  # Arch packager keys) must not brick updates — packages came over HTTPS
  # from Arch infrastructure, so retry unsigned rather than fail the update
  log "WARNING: pacman -U failed (keyring?) — retrying with signature checks off"
  sed 's/^SigLevel.*/SigLevel = Never/' "$MERGED/etc/pacman.conf" > "$MERGED/tmp/pacman-nosig.conf"
  in_chroot "pacman --config /tmp/pacman-nosig.conf -U --noconfirm --needed /tmp/nvpkgs/*.pkg.tar.zst" \
    || die "driver package install failed"
fi
compgen -G "$MERGED/usr/lib/modules/$KVER/updates/dkms/nvidia.ko*" >/dev/null \
  || in_chroot "dkms autoinstall -k $KVER"
compgen -G "$MERGED/usr/lib/modules/$KVER/updates/dkms/nvidia.ko*" >/dev/null \
  || die "driver failed to build for $KVER"
in_chroot "pacman -Qq" | LC_ALL=C sort > "$WORK/after.txt"

BUILD_ONLY_RE='^(dkms|nvidia-open-dkms|patch|gcc|gcc-libs|make|binutils|libisl|libmpc|mpfr|pahole|python-setuptools|linux-neptune.*-headers|.*-headers)$'
mapfile -t NEW_PKGS < <(LC_ALL=C comm -13 "$WORK/before.txt" "$WORK/after.txt" | grep -Ev "$BUILD_ONLY_RE")
[[ ${#NEW_PKGS[@]} -gt 0 ]] || die "payload list empty"
log "Payload: ${NEW_PKGS[*]}"

: > "$WORK/files.txt"
for pkg in "${NEW_PKGS[@]}"; do in_chroot "pacman -Qlq $pkg" >> "$WORK/files.txt"; done
sed 's|^/||' "$WORK/files.txt" > "$WORK/files.rel"

log "Copying driver into $PARTSET rootfs"
rsync -a --files-from="$WORK/files.rel" "$MERGED/" "$NEWROOT/"
rsync -a "$UPPER/usr/lib/modules/$KVER/updates" "$NEWROOT/usr/lib/modules/$KVER/"
for pkg in "${NEW_PKGS[@]}"; do
  for ENTRY in "$UPPER/usr/lib/holo/pacmandb/local/$pkg"-[0-9]*; do
    [[ -d "$ENTRY" ]] && rsync -a "$ENTRY" "$NEWROOT/usr/lib/holo/pacmandb/local/" && break
  done
done
chroot "$NEWROOT" depmod "$KVER"
chroot "$NEWROOT" ldconfig

cat > "$NEWROOT/etc/modprobe.d/99-nvidia-patch.conf" <<'EOF'
# Added by steamos-nvidia repatch
blacklist nouveau
options nouveau modeset=0
options nvidia-drm modeset=1 fbdev=1
options nvidia NVreg_PreserveVideoMemoryAllocations=1
EOF
chroot "$NEWROOT" systemctl enable nvidia-suspend nvidia-resume nvidia-hibernate 2>/dev/null || true

CMDLINE_ADD='rd.driver.blacklist=nouveau modprobe.blacklist=nouveau nvidia-drm.modeset=1 nvidia-drm.fbdev=1'
grep -q 'rd.driver.blacklist=nouveau' "$NEWROOT/etc/default/grub" \
  || sed -i -E "s#^(GRUB_CMDLINE_LINUX_DEFAULT=\")#\1$CMDLINE_ADD #" "$NEWROOT/etc/default/grub"

# propagate the self-healing machinery (repatch.sh + driver.conf) so the
# NEXT update is covered too
mkdir -p "$NEWROOT/usr/lib/steamos-nvidia"
cp -a /usr/lib/steamos-nvidia/. "$NEWROOT/usr/lib/steamos-nvidia/"
HOOKS_OUT="$(/usr/lib/steamos-nvidia/install-hooks.sh "$NEWROOT" 2>&1)" \
  || die "could not install the update hooks into $PARTSET: $HOOKS_OUT"
log "$HOOKS_OUT"
[[ -f "$NEWROOT/usr/lib/systemd/system/steamos-finish-oobe-migration.service" ]] \
  && ln -sf /dev/null "$NEWROOT/etc/systemd/system/steamos-finish-oobe-migration.service"
[[ -f /etc/sudoers.d/zz-deck-nopasswd ]] \
  && install -m 440 /etc/sudoers.d/zz-deck-nopasswd "$NEWROOT/etc/sudoers.d/zz-deck-nopasswd"

# regenerate the new slot's grub.cfg with the nvidia cmdline
log "Regenerating grub config for $PARTSET"
mkdir -p "$NEWROOT/efi"
mount "$EFIDEV" "$NEWROOT/efi"
mount -t proc proc "$NEWROOT/proc"
mount --rbind /sys "$NEWROOT/sys"; mount --make-rslave "$NEWROOT/sys"
mount --rbind /dev "$NEWROOT/dev"; mount --make-rslave "$NEWROOT/dev"
chroot "$NEWROOT" update-grub
grep -q 'rd.driver.blacklist=nouveau' "$NEWROOT/efi/EFI/steamos/grub.cfg" \
  || die "regenerated grub.cfg is missing the nvidia cmdline"

log "Syncing"
btrfs filesystem sync "$NEWROOT"
sync -f "$NEWROOT"
[[ $WAS_RO -eq 1 ]] && btrfs property set "$NEWROOT" ro true
log "OK — $PARTSET is NVIDIA-ready ($KVER)"
REPATCH
  chmod 755 "$MNT/usr/lib/steamos-nvidia/repatch.sh"

  # ---- update wrapper: real update, then repatch the new slot.
  # Kept as a plain file here; install-hooks.sh puts it over the updater
  # Steam actually runs (that moved between SteamOS releases, see there).
  cat > "$MNT/usr/lib/steamos-nvidia/update-wrapper" <<'WRAP'
#!/bin/bash
# steamos-nvidia self-healing update wrapper.
# Sits on the file Steam's updater resolves to — /usr/bin/steamos-update on
# SteamOS 3.8, /usr/bin/holo-update on 3.9 (where steamos-update is only a
# symlink) — with Valve's original beside it as <name>.orig. Runs the real
# update, then rebuilds the NVIDIA driver inside the freshly staged OS slot.
# If that fails, the update is cancelled: the bootloader keeps booting the
# current (working) image.
SELF="$(readlink -f "$0")"
REAL="$SELF.orig"
if [[ ! -x "$REAL" ]]; then
  for REAL in /usr/bin/holo-update.orig /usr/bin/steamos-update.orig; do
    [[ -x "$REAL" ]] && break
  done
fi
[[ -x "$REAL" ]] || { echo "steamos-nvidia: Valve's updater (.orig) is missing" >&2; exit 1; }
REPATCH=/usr/lib/steamos-nvidia/repatch.sh
LOG=/var/log/steamos-nvidia-repatch.log

is_apply=1
for a in "$@"; do
  case "$a" in check|--supports-duplicate-detection) is_apply=0 ;; esac
done

"$REAL" "$@"
rc=$?

this_image() {
  local bootconf self p
  for bootconf in steamos-bootconf holo-bootconf; do
    command -v "$bootconf" >/dev/null && { "$bootconf" this-image 2>/dev/null; return; }
  done
  # no bootconf tool: work the booted slot out from the partition links
  self="$(readlink -f /dev/disk/by-partsets/self/rootfs 2>/dev/null)" || return 1
  for p in /dev/disk/by-partsets/*/rootfs; do
    case "$p" in */self/*|*/other/*) continue ;; esac
    [[ "$(readlink -f "$p")" == "$self" ]] && { basename "$(dirname "$p")"; return; }
  done
  return 1
}

# Edit the boot config of every slot EXCEPT the currently booted one.
# The conf files on the ESP are plain text; editing them directly is the
# only revert that reliably steers steamcl (set-mode booted does NOT undo a
# staged switch, and a zeroed boot-requested-at still gets retried while
# boot-attempts is nonzero — both verified the hard way).
edit_other_confs() {  # args: sed expressions
  local this conf
  this="$(this_image)" || return 0
  [[ -n "$this" ]] || return 0
  for conf in /esp/SteamOS/conf/*.conf; do
    [[ -f "$conf" ]] || continue
    [[ "$(basename "$conf" .conf)" == "$this" ]] && continue
    sed -i "$@" "$conf"
  done
  sync -f /esp/SteamOS/conf 2>/dev/null || sync
}

# Valve's updater only returns 0 once the update service reports the new
# image as written, but check rather than trust it: repatching a slot that
# is still being written would build into a half-made system.
update_staged() {
  local status n=0
  command -v atomupd-manager >/dev/null || return 0
  while :; do
    status="$(atomupd-manager get-update-status 2>/dev/null)" || return 0
    case "$status" in
      successful) return 0 ;;
      in-progress|paused) (( n++ < 720 )) || return 1; sleep 10 ;;
      *) return 1 ;;
    esac
  done
}

if [[ $rc -eq 0 && $is_apply -eq 1 ]]; then
  echo "$(date -Is) [wrapper] $SELF $*: update finished, rc=0" >> "$LOG"
  if ! update_staged; then
    echo "$(date -Is) [wrapper] update status is '$(atomupd-manager get-update-status 2>/dev/null)', not 'successful' — nothing to repatch" >> "$LOG"
    exit $rc
  fi
  echo "Update staged. Building NVIDIA driver for the new OS (10-20 min, do NOT power off)..." >&2
  if "$REPATCH" other >> "$LOG" 2>&1; then
    echo "NVIDIA driver installed into the updated OS. Safe to reboot." >&2
    # make sure the freshly patched slot is bootable (clears an
    # image-invalid left by a previously cancelled update)
    edit_other_confs -e 's/^image-invalid:.*/image-invalid: 0/'
  else
    echo "!! NVIDIA driver rebuild FAILED — cancelling this update." >&2
    echo "!! The system will keep booting the current working version." >&2
    echo "!! Details: $LOG" >&2
    edit_other_confs \
      -e 's/^boot-requested-at:.*/boot-requested-at: 0/' \
      -e 's/^boot-attempts:.*/boot-attempts: 0/' \
      -e 's/^image-invalid:.*/image-invalid: 1/'
    steamos-bootconf set-mode booted 2>/dev/null || holo-bootconf set-mode booted 2>/dev/null
    # set-mode booted leaves this image's boot-other set, which would still
    # switch to the cancelled image on the next boot
    this="$(this_image)" && [[ -f "/esp/SteamOS/conf/$this.conf" ]] \
      && sed -i 's/^boot-other:.*/boot-other: 0/' "/esp/SteamOS/conf/$this.conf"
    sync -f /esp/SteamOS/conf 2>/dev/null || sync
    exit 1
  fi
fi
exit $rc
WRAP

  # ---- shutdown guard: the backstop for any update the wrapper never saw
  # (an updater Steam calls by another name, Steam's newer D-Bus update path,
  # a channel switch). At shutdown, if the next boot would switch to an image
  # without a finished NVIDIA install, it cancels the switch.
  cat > "$MNT/usr/lib/steamos-nvidia/guard.sh" <<'GUARD'
#!/bin/bash
# steamos-nvidia shutdown guard. "hold" keeps /esp and /efi mounted (they are
# idle-timeout automounts, and the check runs at shutdown); "check" refuses a
# switch to an image without the NVIDIA driver.
LOG=/var/log/steamos-nvidia-repatch.log
log() { echo "[guard] $*"; echo "$(date -Is) [guard] $*" >> "$LOG" 2>/dev/null; }

case "${1:-}" in
  hold)
    [[ -d /esp/SteamOS ]] && exec 3</esp
    [[ -d /efi/EFI ]] && exec 4</efi
    exec sleep infinity ;;
  check) ;;
  *) echo "usage: $0 hold|check" >&2; exit 2 ;;
esac

BOOTCONF=""
for b in steamos-bootconf holo-bootconf; do command -v "$b" >/dev/null && { BOOTCONF="$b"; break; }; done
[[ -n "$BOOTCONF" ]] || { log "no bootconf tool — not checking"; exit 0; }
this="$("$BOOTCONF" this-image 2>/dev/null)"
next="$("$BOOTCONF" selected-image 2>/dev/null)"
[[ -n "$this" && -n "$next" ]] || { log "could not read the boot config — not checking"; exit 0; }
[[ "$next" == "$this" ]] && exit 0

# Has $next's rootfs got a finished driver install?
ROOTDEV="/dev/disk/by-partsets/$next/rootfs"
if [[ ! -b "$ROOTDEV" ]]; then
  # e.g. 3.9's empty "dev" entry: no OS image of ours to judge
  log "next boot image '$next' has no partition set — not checking it"
  exit 0
fi
ready=0
M="$(mktemp -d /run/steamos-nvidia-guard.XXXXXX)"
if mount -o ro "$ROOTDEV" "$M" 2>/dev/null; then
  kernels=0; patched=0
  for d in "$M"/usr/lib/modules/*neptune*; do
    [[ -f "$d/vmlinuz" ]] || continue
    kernels=$((kernels+1))
    # the exact file modules.dep names for nvidia.ko must be there
    mod="$(grep -m1 -oE '^[^:]*/nvidia\.ko(\.[a-z0-9]+)?:' "$d/modules.dep" 2>/dev/null)"
    mod="${mod%:}"
    [[ -n "$mod" && -f "$d/$mod" ]] && patched=$((patched+1))
  done
  [[ $kernels -gt 0 && $patched -eq $kernels ]] \
    && grep -qs '^blacklist nouveau' "$M"/etc/modprobe.d/*.conf \
    && ready=1
  umount "$M"
else
  log "could not mount $next's rootfs to check it"
fi
rmdir "$M" 2>/dev/null

if [[ $ready -eq 1 ]]; then
  log "next boot switches $this -> $next, which has the NVIDIA driver: allowed"
  exit 0
fi

log "next boot would switch $this -> $next, which has no NVIDIA driver: cancelled, staying on $this"
conf="/esp/SteamOS/conf/$next.conf"
if [[ -f "$conf" ]]; then
  sed -i -e 's/^boot-requested-at:.*/boot-requested-at: 0/' \
         -e 's/^boot-attempts:.*/boot-attempts: 0/' \
         -e 's/^image-invalid:.*/image-invalid: 1/' "$conf"
fi
"$BOOTCONF" set-mode booted 2>/dev/null
# "boot the other image next time" lives in THIS image's conf as boot-other,
# and set-mode booted leaves it set — the bootloader then switches anyway.
"$BOOTCONF" config --image "$this" --set boot-other 0 2>/dev/null \
  || sed -i 's/^boot-other:.*/boot-other: 0/' "/esp/SteamOS/conf/$this.conf"
sync -f /esp/SteamOS/conf 2>/dev/null || sync
exit 0
GUARD

  # ---- installs the wrapper + guard into a SteamOS root: this image now,
  # and every newly updated slot later (repatch.sh runs it on the new slot).
  cat > "$MNT/usr/lib/steamos-nvidia/install-hooks.sh" <<'HOOKS'
#!/bin/bash
# install-hooks.sh ROOT — put the steamos-nvidia update wrapper and shutdown
# guard into the SteamOS root at ROOT ("/" for the running system), using
# the copies in ROOT/usr/lib/steamos-nvidia.
set -euo pipefail
ROOT="${1:?usage: install-hooks.sh ROOT}"
ROOT="${ROOT%/}"
LIB=/usr/lib/steamos-nvidia
for f in update-wrapper guard.sh; do
  [[ -f "$ROOT$LIB/$f" ]] || { echo "install-hooks: $ROOT$LIB/$f missing" >&2; exit 1; }
done
in_root() { if [[ -z "$ROOT" ]]; then "$@"; else chroot "$ROOT" "$@"; fi; }
is_wrapper() { grep -qs 'steamos-nvidia self-healing' "$1"; }

# Undo the layout older versions left on SteamOS 3.9: the wrapper written
# over the steamos-update SYMLINK, which Steam no longer calls.
U="$ROOT/usr/bin/steamos-update"
if [[ -f "$U" && ! -L "$U" ]] && is_wrapper "$U" && [[ -L "$U.orig" ]]; then
  mv -f "$U.orig" "$U"
fi

# The updater Steam runs: steamos-update itself on 3.8; on 3.9 that name is
# a symlink to holo-update, and Steam's polkit helper execs holo-update.
TARGET="$(in_root readlink -f /usr/bin/steamos-update)"
[[ -n "$TARGET" && -f "$ROOT$TARGET" ]] \
  || { echo "install-hooks: no updater behind /usr/bin/steamos-update" >&2; exit 1; }
if ! is_wrapper "$ROOT$TARGET"; then
  mv "$ROOT$TARGET" "$ROOT$TARGET.orig"
fi
[[ -f "$ROOT$TARGET.orig" ]] || { echo "install-hooks: $TARGET.orig missing" >&2; exit 1; }
install -m 755 "$ROOT$LIB/update-wrapper" "$ROOT$TARGET"
chmod 755 "$ROOT$LIB/guard.sh"

UNIT=steamos-nvidia-guard.service
cat > "$ROOT/usr/lib/systemd/system/$UNIT" <<'EOF'
[Unit]
Description=steamos-nvidia: never boot an OS image without the NVIDIA driver
After=local-fs.target

[Service]
Type=simple
ExecStart=/usr/lib/steamos-nvidia/guard.sh hold
ExecStop=/usr/lib/steamos-nvidia/guard.sh check
TimeoutStopSec=120

[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$ROOT/usr/lib/systemd/system/multi-user.target.wants"
ln -sfn "../$UNIT" "$ROOT/usr/lib/systemd/system/multi-user.target.wants/$UNIT"
echo "install-hooks: wrapper on $TARGET, guard enabled"
HOOKS
  chmod 755 "$MNT/usr/lib/steamos-nvidia/update-wrapper" \
            "$MNT/usr/lib/steamos-nvidia/guard.sh" \
            "$MNT/usr/lib/steamos-nvidia/install-hooks.sh"
  "$MNT/usr/lib/steamos-nvidia/install-hooks.sh" "$MNT"
fi

# ----------------------------------------------------- kernel cmdline
# rd.driver.blacklist keeps the initramfs from loading its bundled nouveau,
# so no initramfs regeneration is needed. /etc/default/grub matters too:
# the installer's update-grub regenerates the target's grub.cfg from it.
CMDLINE_ADD='rd.driver.blacklist=nouveau modprobe.blacklist=nouveau nvidia-drm.modeset=1 nvidia-drm.fbdev=1'
log "Appending to kernel cmdline: $CMDLINE_ADD"
sed -i -E "s#(steamenv_boot[[:space:]]+linux[[:space:]]+/boot/vmlinuz[^\n]*)#\1 $CMDLINE_ADD#" \
  "$EFIMNT/EFI/steamos/grub.cfg"
grep -q 'rd.driver.blacklist=nouveau' "$EFIMNT/EFI/steamos/grub.cfg" \
  || die "grub.cfg edit failed — cmdline pattern not found"
if [[ -f "$MNT/etc/default/grub" ]]; then
  sed -i -E "s#^(GRUB_CMDLINE_LINUX_DEFAULT=\")#\1$CMDLINE_ADD #" "$MNT/etc/default/grub"
fi

# -------------------------------------------------- one-click installer
if [[ $ADD_INSTALLER -eq 1 ]]; then
  TOOLS="$HOMEMNT/deck/tools"
  DESKTOP="$HOMEMNT/deck/Desktop"
  [[ -f "$TOOLS/repair_device.sh" ]] \
    || die "No repair_device.sh in image home — is this the OOBE *repair* image?"

  log "Patching Valve's repair_device.sh for generic hardware"
  cp -a "$TOOLS/repair_device.sh" "$TOOLS/repair_device.sh.stock"
  # shellcheck disable=SC2016  # literal $ wanted in the patched script
  sed -i \
    -e 's@^DISK=/dev/nvme0n1$@if [[ -n "${STEAMOS_TARGET_DISK:-}" ]]; then DISK="$STEAMOS_TARGET_DISK"; elif [[ $# -gt 0 \&\& "${1:-}" != -* \&\& -x "$(dirname "$(readlink -f "$0")")/select_disk.sh" ]]; then DISK="$("$(dirname "$(readlink -f "$0")")/select_disk.sh" "${1:-select}")" || exit 0; else DISK="/dev/nvme0n1"; fi@' \
    -e 's@^DISK_SUFFIX=p$@DISK_SUFFIX=""; [[ "$DISK" =~ [0-9]$ ]] \&\& DISK_SUFFIX="p"@' \
    "$TOOLS/repair_device.sh"
  grep -q 'STEAMOS_TARGET_DISK' "$TOOLS/repair_device.sh" || die "DISK patch failed"
  grep -q 'select_disk.sh' "$TOOLS/repair_device.sh" || die "interactive disk-picker patch failed"
  # skip NVMe sanitize for non-NVMe targets (it error-traps on SATA/virtio),
  # and tolerate NVMe drives that don't implement sanitize — some (e.g. WD
  # Gen3) return "Access Denied ... (0x4286)" and would abort the whole
  # install (issue #8). A failed sanitize just means the old data isn't
  # pre-erased; the install proceeds fine without it.
  # shellcheck disable=SC2016
  sed -i '/^all)$/,/^  ;;$/ s|^  sanitize_all$|  if [[ "$DISK" == /dev/nvme* ]]; then sanitize_all \|\| ewarn "NVMe sanitize failed or unsupported - continuing without it"; else ewarn "Non-NVMe target: skipping NVMe sanitize"; fi|' \
    "$TOOLS/repair_device.sh"
  grep -q 'skipping NVMe sanitize' "$TOOLS/repair_device.sh" || die "sanitize patch failed"
  grep -q 'sanitize failed or unsupported' "$TOOLS/repair_device.sh" || die "sanitize-tolerance patch failed"

  # Enlarge rootfs-A/B — off by default (opt in with --grow-rootfs or
  # --target-root-mib): a USB built without either flag ends up byte-for-
  # byte identical here to one built without this feature at all —
  # PART_SIZE_ROOT stays Valve's stock 5120 and repair_device.sh's
  # imageroot() is never touched. See patch_grow_rootfs.sh for the full
  # rationale (why a physical data relocation is needed, not just
  # resize2fs+sgdisk) and mechanism. Degrades cleanly with a warning if the
  # companion files aren't present (curl-only download of just this one
  # script).
  if (( GROW_ROOTFS )); then
    if [[ -f "$SCRIPT_DIR/patch_grow_rootfs.sh" ]]; then
      source "$SCRIPT_DIR/patch_grow_rootfs.sh"
      patch_grow_rootfs
    else
      warn "patch_grow_rootfs.sh not found next to this script (curl-only download?) — skipping the rootfs enlarge feature"
    fi
  fi
  bash -n "$TOOLS/repair_device.sh" || die "patched repair_device.sh has a syntax error"

  log "Installing detailed SSD/disk-picker + wrapper + desktop icons"
  cat > "$TOOLS/select_disk.sh" <<'DISK_PICKER'
#!/bin/bash
# Interactive target SSD / drive selector for SteamOS (NVIDIA-patched).
# Shows detailed hardware metadata (device, media type & bus, decimal + binary
# size, vendor/model, serial number, PCI/SATA hardware path, disk ID) and
# inspects existing partitions / detected operating systems (Windows, Linux,
# SteamOS, data labels) so you can identify the exact SSD with zero guesswork.
#
# Usage: select_disk.sh [all|system|select]
#   all    — fresh install (wipes the chosen disk completely; extra safeguard
#            when existing partitions/data or an external drive are detected)
#   system — upgrade existing SteamOS install (verifies rootfs-A is present)
#   select — generic disk selection (e.g. direct repair_device.sh invocations)
#
# Prints ONLY the chosen block device path (e.g. /dev/nvme1n1) to stdout.
set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true

MODE="${1:-all}"
case "$MODE" in
  all)
    TITLE="Select Target SSD — Install SteamOS (NVIDIA)"
    PICK_TEXT=$'Select the SSD / drive to install SteamOS onto.\nInternal SSDs are listed first; the live USB boot drive is automatically excluded.\nSelect a drive and click OK to review its full hardware details and partitions before anything is erased.\n\nWARNING: EVERYTHING ON THE CHOSEN DRIVE WILL BE PERMANENTLY ERASED.'
    CONFIRM_LABEL="ERASE AND INSTALL"
    ;;
  system|reinstall)
    MODE="system"
    TITLE="Select Target SSD — Upgrade SteamOS (NVIDIA)"
    PICK_TEXT=$'Select the SSD / drive containing your existing SteamOS installation.\nThe OS partitions will be reinstalled from this USB; your home partition (games, saves, Steam login) is preserved.'
    CONFIRM_LABEL="UPGRADE STEAMOS"
    ;;
  *)
    MODE="select"
    TITLE="Select Target SSD — SteamOS Repair"
    PICK_TEXT=$'Select the target SSD / drive for SteamOS repair.\nInternal SSDs are listed first; the live USB boot drive is automatically excluded.'
    CONFIRM_LABEL="USE THIS DRIVE"
    ;;
esac

USE_GUI=0
if command -v zenity >/dev/null 2>&1 && [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
  USE_GUI=1
fi

escape_pango() {
  local s="$1"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  printf '%s' "$s"
}

show_error() {
  if (( USE_GUI )); then
    zenity --error --no-wrap --title "$TITLE" --text "$(escape_pango "$1")" 2>/dev/null || echo "ERROR: $1" >&2
  else
    printf '\n[ERROR] %s\n' "$1" >&2
  fi
}

err_exit() {
  show_error "$1"
  exit 1
}

# Safely parse one `lsblk -P` line into an associative array without eval.
parse_lsblk_pairs() {
  local line="$1"
  local -n _out="$2"
  _out=()
  local key val
  while [[ "$line" =~ ^[[:space:]]*([A-Z0-9_]+)=\"(([^\"\\]|\\.)*)\"(.*)$ ]]; do
    key="${BASH_REMATCH[1]}"
    val="${BASH_REMATCH[2]}"
    line="${BASH_REMATCH[4]}"
    if [[ "$val" == *'\'* ]]; then
      val="$(printf '%b' "$val" | tr '\r\n\t' '   ')"
    fi
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    _out["$key"]="$val"
  done
}

# Format raw bytes as both decimal (matching SSD box labels: 1 TB, 500 GB)
# and binary (matching Linux tools: 931.5 GiB, 465.8 GiB).
format_size_both() {
  local bytes="${1:-0}"
  awk -v b="$bytes" 'BEGIN {
    if (b + 0 <= 0) { print "Unknown"; exit }
    if (b >= 1099511627776)      bin = sprintf("%.2f TiB", b / 1099511627776)
    else if (b >= 1073741824)    bin = sprintf("%.1f GiB", b / 1073741824)
    else                         bin = sprintf("%.0f MiB", b / 1048576)

    if (b >= 1000000000000) {
      val = b / 1000000000000
      if (val - int(val) < 0.05 || int(val * 10 + 0.5) % 10 == 0)
        dec = sprintf("%d TB", int(val + 0.5))
      else
        dec = sprintf("%.1f TB", val)
    } else if (b >= 1000000000) {
      dec = sprintf("%.0f GB", b / 1000000000)
    } else {
      dec = sprintf("%.0f MB", b / 1000000)
    }
    printf "%s (%s)", dec, bin
  }'
}

# Walk up PKNAME to find the underlying physical disk of a mounted source.
get_parent_disk() {
  local dev="${1%%\[*}" parent
  [[ -b "$dev" ]] || return 1
  while parent="$(lsblk -ndo PKNAME "$dev" 2>/dev/null | head -1)" && [[ -n "$parent" ]]; do
    dev="/dev/$parent"
  done
  basename "$dev"
}

# Detect the live USB boot disk so it can never be offered as a target.
SRC_DISK=""
for mp in / /home /efi /esp; do
  src_part="$(findmnt -no SOURCE "$mp" 2>/dev/null | head -1 || true)"
  if [[ -n "$src_part" ]]; then
    SRC_DISK="$(get_parent_disk "$src_part" 2>/dev/null || true)"
    [[ -n "$SRC_DISK" ]] && break
  fi
done

# Per-disk metadata maps keyed by device path (e.g. /dev/nvme0n1)
declare -A D_TYPE D_SIZE D_BYTES D_MODEL D_SERIAL D_FW D_PATH D_BYID D_LINK
declare -A D_PTTYPE D_SUMMARY D_PARTS D_OS D_WARN D_IS_STEAMOS D_HAS_DATA D_IS_EXT D_IS_HDD D_MOUNTED
SORTED_RECORDS=()

collect_disks() {
  SORTED_RECORDS=()
  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    local -A kv=()
    parse_lsblk_pairs "$line" kv
    local name="${kv[NAME]:-}"
    local btype="${kv[TYPE]:-}"
    [[ "$btype" == "disk" && -n "$name" ]] || continue
    [[ "$name" == "$SRC_DISK" ]] && continue
    [[ "$name" =~ ^(loop|zram|sr|nbd|ram|fd) ]] && continue

    local dev="/dev/$name"
    local bytes="${kv[SIZE]:-0}"
    local size_str; size_str="$(format_size_both "$bytes")"
    local vendor="${kv[VENDOR]:-}"
    local model="${kv[MODEL]:-}"
    local serial="${kv[SERIAL]:-}"
    local tran="${kv[TRAN]:-}"
    local rota="${kv[ROTA]:-0}"
    local rm_flag="${kv[RM]:-0}"
    local pttype="${kv[PTTYPE]:-}"
    local raw_fstype="${kv[FSTYPE]:-}"

    # Supplement with udevadm (read-only; fills gaps for NVMe/USB/SATA slots)
    local udev_model="" udev_serial="" udev_path="" udev_bus="" by_id=""
    if command -v udevadm >/dev/null 2>&1; then
      local uline ukey uval
      while IFS= read -r uline; do
        ukey="${uline%%=*}"
        uval="${uline#*=}"
        case "$ukey" in
          ID_MODEL)        udev_model="${uval//_/ }" ;;
          ID_SERIAL_SHORT) udev_serial="$uval" ;;
          ID_PATH)         udev_path="$uval" ;;
          ID_BUS)          udev_bus="$uval" ;;
          DEVLINKS)
            local link
            for link in $uval; do
              case "$link" in
                /dev/disk/by-id/nvme-*|/dev/disk/by-id/ata-*|/dev/disk/by-id/scsi-*|/dev/disk/by-id/usb-*)
                  [[ "$link" != *-part* && "$link" != */nvme-eui.* ]] && { by_id="${link#/dev/disk/by-id/}"; break; }
                  ;;
              esac
            done
            ;;
        esac
      done < <(udevadm info --query=property --name="$dev" 2>/dev/null || true)
    fi

    [[ -n "$model" ]] || model="$udev_model"
    [[ -n "$serial" ]] || serial="$udev_serial"
    [[ -n "$tran" ]] || tran="$udev_bus"
    if [[ -z "$tran" ]]; then
      case "$name" in
        nvme*)   tran="nvme" ;;
        mmcblk*) tran="mmc" ;;
        vd*)     tran="virtio" ;;
      esac
    fi
    tran="${tran,,}"

    # Clean Vendor + Model without duplicating generic "ATA" or repeated prefixes
    local full_model=""
    if [[ -n "$vendor" && "${vendor^^}" != "ATA" && "${vendor^^}" != "NVME" ]]; then
      if [[ -n "$model" && "${model,,}" == "${vendor,,}"* ]]; then
        full_model="$model"
      elif [[ -n "$model" ]]; then
        full_model="$vendor $model"
      else
        full_model="$vendor"
      fi
    else
      full_model="${model:-Unknown Model}"
    fi
    [[ -n "$serial" ]] || serial="N/A"

    # Firmware & PCIe link speed/width (helpful to tell M.2 slots apart)
    local fw="" link_info=""
    if [[ -r "/sys/block/$name/device/firmware_rev" ]]; then
      fw="$(tr -d '\r\n' < "/sys/block/$name/device/firmware_rev" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
    elif [[ -r "/sys/block/$name/device/rev" ]]; then
      fw="$(tr -d '\r\n' < "/sys/block/$name/device/rev" 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
    fi
    local pcie_dir=""
    if [[ -r "/sys/block/$name/device/device/current_link_speed" ]]; then
      pcie_dir="/sys/block/$name/device/device"
    elif [[ -r "/sys/block/$name/device/current_link_speed" ]]; then
      pcie_dir="/sys/block/$name/device"
    fi
    if [[ -n "$pcie_dir" ]]; then
      local spd wid
      spd="$(tr -d '\r\n' < "$pcie_dir/current_link_speed" 2>/dev/null || true)"
      wid="$(tr -d '\r\n' < "$pcie_dir/current_link_width" 2>/dev/null || true)"
      [[ -n "$spd" && -n "$wid" ]] && link_info="PCIe x${wid} @ ${spd}"
    fi

    # Drive type & sort priority: internal SSDs first!
    local is_ext=0 is_hdd=0 sort_prio=3 drive_type=""
    [[ "$tran" == "usb" || "$rm_flag" == "1" ]] && is_ext=1
    [[ "$rota" == "1" ]] && is_hdd=1

    if (( is_ext )); then
      sort_prio=5
      if (( is_hdd )); then
        drive_type="USB / External HDD"
      else
        drive_type="USB / External SSD"
      fi
    elif [[ "$tran" == "nvme" ]]; then
      sort_prio=1
      drive_type="NVMe SSD"
    elif (( ! is_hdd )); then
      case "$tran" in
        sata|ata) sort_prio=2; drive_type="SATA SSD" ;;
        sas)      sort_prio=2; drive_type="SAS SSD" ;;
        mmc)      sort_prio=3; drive_type="eMMC / Flash" ;;
        virtio)   sort_prio=3; drive_type="Virtual SSD" ;;
        *)        sort_prio=3; drive_type="SSD${tran:+ (${tran^^})}" ;;
      esac
    else
      sort_prio=4
      drive_type="HDD${tran:+ (${tran^^})}"
    fi

    # Inspect partitions on this disk (read-only metadata)
    local part_count=0 has_steamos_root=0 has_steamos_home=0 has_efi=0
    local has_win_msr=0 has_win_rec=0 has_ntfs=0 has_win_label=0
    local has_linux_fs=0 has_luks=0 has_macos=0 has_mounted=0
    local part_lines="" notable_items=()

    local pline
    while IFS= read -r pline; do
      [[ -n "$pline" ]] || continue
      local -A pkv=()
      parse_lsblk_pairs "$pline" pkv
      local pname="${pkv[NAME]:-}"
      local ptype="${pkv[TYPE]:-}"
      [[ "$ptype" == "disk" || -z "$pname" ]] && continue
      (( ++part_count ))

      local psize="${pkv[SIZE]:-?}"
      local pfs="${pkv[FSTYPE]:-}"
      local plabel="${pkv[LABEL]:-}"
      local pplabel="${pkv[PARTLABEL]:-}"
      local pptype="${pkv[PARTTYPE]:-}"
      pptype="${pptype,,}"
      local pmnt="${pkv[MOUNTPOINT]:-}"

      [[ "$pplabel" == "rootfs-A" ]] && has_steamos_root=1
      [[ "$pplabel" == "home" ]] && has_steamos_home=1
      [[ "$pptype" == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" || "${pplabel,,}" == *"efi system"* ]] && has_efi=1
      [[ "$pptype" == "e3c9e316-0b5c-4db8-817d-f92df00215ae" || "${pplabel,,}" == *"microsoft reserved"* ]] && has_win_msr=1
      [[ "$pptype" == "de94bba4-06d1-4d40-a16a-bfd50179d6ac" || "${plabel,,}" == *"recovery"* ]] && has_win_rec=1
      [[ "$pfs" == "ntfs" ]] && has_ntfs=1
      [[ "${plabel,,}" =~ ^(windows|os|win10|win11|system\ reserved)$ ]] && has_win_label=1
      [[ "$pfs" =~ ^(ext2|ext3|ext4|btrfs|xfs|f2fs|zfs_member|LVM2_member)$ ]] && has_linux_fs=1
      [[ "$pfs" == "crypto_LUKS" ]] && has_luks=1
      [[ "$pfs" =~ ^(apfs|hfsplus)$ ]] && has_macos=1
      [[ -n "$pmnt" ]] && has_mounted=1

      # Build detailed monospace partition line for confirmation card
      local desc=""
      [[ -n "$plabel" ]] && desc+="\"$plabel\""
      if [[ -n "$pplabel" && "$pplabel" != "$plabel" ]]; then
        desc+="${desc:+ }[$pplabel]"
      fi
      [[ -n "$pmnt" ]] && desc+="${desc:+ }(MOUNTED: $pmnt)"
      local pfs_disp="${pfs:-unformatted}" pline_fmt=""
      printf -v pline_fmt '  %-14s %8s  %-12s %s' "$pname" "$psize" "$pfs_disp" "$desc"
      part_lines+="${pline_fmt}"$'\n'

      # Collect notable human-readable items for the compact table summary
      if (( ${#notable_items[@]} < 3 )) && [[ "$pptype" != "e3c9e316-0b5c-4db8-817d-f92df00215ae" ]]; then
        local tag=""
        if [[ -n "$plabel" ]]; then
          tag="${pfs:-part} \"$plabel\" ($psize)"
        elif [[ "$pptype" == "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" ]]; then
          tag="EFI ($psize)"
        elif [[ -n "$pplabel" && "$pplabel" != "Basic data partition" ]]; then
          tag="${pfs:-part} [$pplabel] ($psize)"
        elif [[ -n "$pfs" ]]; then
          tag="$pfs ($psize)"
        fi
        [[ -n "$tag" ]] && notable_items+=("$tag")
      fi
    done < <(lsblk -n -P -o NAME,TYPE,SIZE,FSTYPE,LABEL,PARTLABEL,PARTTYPE,MOUNTPOINT "$dev" 2>/dev/null || true)

    local has_data=0 os_label="" summary="" warn_notes=""
    if (( part_count > 0 )) || [[ -n "$raw_fstype" || -n "$pttype" ]]; then
      has_data=1
    fi

    if (( has_steamos_root )); then
      os_label="SteamOS"
      if (( has_steamos_home )); then
        summary="SteamOS (rootfs-A, home — ${part_count} parts)"
      else
        summary="SteamOS (rootfs-A — ${part_count} parts)"
      fi
    elif (( has_win_msr || (has_ntfs && has_efi) || (has_ntfs && has_win_rec) || (has_ntfs && has_win_label) )); then
      os_label="Windows"
      warn_notes="Existing Windows installation detected on this drive!"
    elif (( has_macos )); then
      os_label="macOS"
      warn_notes="Existing macOS installation detected on this drive!"
    elif (( has_luks )); then
      os_label="Encrypted (LUKS)"
      warn_notes="Encrypted (LUKS) partition detected on this drive!"
    elif (( has_linux_fs && has_efi )); then
      os_label="Linux OS"
      warn_notes="Existing Linux OS installation detected on this drive!"
    elif (( part_count > 0 )); then
      os_label="Data (${part_count} $( (( part_count == 1 )) && echo part || echo parts ))"
      warn_notes="Existing data partitions (${part_count}) detected on this drive."
    elif [[ -n "$raw_fstype" ]]; then
      os_label="Raw FS ($raw_fstype)"
      warn_notes="Existing filesystem ($raw_fstype) found directly on raw disk."
    elif [[ -n "$pttype" ]]; then
      os_label="Empty (${pttype^^}, 0 parts)"
    else
      os_label="Empty / Unpartitioned"
    fi

    if [[ -z "$summary" ]]; then
      if (( part_count == 0 )) && [[ -z "$raw_fstype" ]]; then
        summary="$os_label"
      else
        local joined="" item
        for item in "${notable_items[@]}"; do
          joined+="${joined:+, }$item"
        done
        if [[ -n "$joined" ]]; then
          if [[ "$os_label" =~ ^(Windows|macOS|Linux\ OS|Encrypted) ]]; then
            summary="[!] ${os_label}: ${joined}"
          else
            summary="${os_label}: ${joined}"
          fi
        else
          summary="$os_label"
        fi
        (( part_count > 3 )) && summary+=" (+$((part_count - 3)) more)"
      fi
    fi
    (( has_mounted )) && summary+=" [MOUNTED]"

    if (( is_ext )); then
      warn_notes+="${warn_notes:+$'\n'}This appears to be a removable / USB drive (not an internal SSD)."
    fi
    if (( is_hdd )); then
      warn_notes+="${warn_notes:+$'\n'}This is a spinning HDD (not an SSD) — SteamOS performance will be slower."
    fi
    if (( bytes > 0 && bytes < 32000000000 )); then
      warn_notes+="${warn_notes:+$'\n'}Drive is smaller than 32 GB — SteamOS may not have enough space."
    fi
    if (( has_mounted )); then
      warn_notes+="${warn_notes:+$'\n'}One or more partitions on this drive are currently mounted."
    fi

    D_TYPE["$dev"]="$drive_type"
    D_SIZE["$dev"]="$size_str"
    D_BYTES["$dev"]="$bytes"
    D_MODEL["$dev"]="$full_model"
    D_SERIAL["$dev"]="$serial"
    D_FW["$dev"]="${fw:-N/A}"
    D_PATH["$dev"]="${udev_path:-N/A}"
    D_BYID["$dev"]="${by_id:-N/A}"
    D_LINK["$dev"]="$link_info"
    D_PTTYPE["$dev"]="${pttype:-none}"
    D_SUMMARY["$dev"]="$summary"
    D_PARTS["$dev"]="$part_lines"
    D_OS["$dev"]="$os_label"
    D_WARN["$dev"]="$warn_notes"
    D_IS_STEAMOS["$dev"]="$has_steamos_root"
    D_HAS_DATA["$dev"]="$has_data"
    D_IS_EXT["$dev"]="$is_ext"
    D_IS_HDD["$dev"]="$is_hdd"
    D_MOUNTED["$dev"]="$has_mounted"

    SORTED_RECORDS+=("${sort_prio}|${dev}")
  done < <(lsblk -d -b -n -P -o NAME,SIZE,MODEL,VENDOR,SERIAL,TRAN,ROTA,RM,PTTYPE,FSTYPE,TYPE 2>/dev/null)

  if (( ${#SORTED_RECORDS[@]} > 0 )); then
    mapfile -t SORTED_RECORDS < <(printf '%s\n' "${SORTED_RECORDS[@]}" | sort -t'|' -k1,1n -k2,2V)
  fi
}

build_detail_text_pango() {
  local dev="$1"
  local e_dev e_model e_size e_type e_serial e_fw e_path e_byid e_pt e_os e_parts
  e_dev="$(escape_pango "$dev")"
  e_model="$(escape_pango "${D_MODEL[$dev]}")"
  e_size="$(escape_pango "${D_SIZE[$dev]}")"
  e_type="$(escape_pango "${D_TYPE[$dev]}")"
  e_serial="$(escape_pango "${D_SERIAL[$dev]}")"
  e_fw="$(escape_pango "${D_FW[$dev]}")"
  e_path="$(escape_pango "${D_PATH[$dev]}")"
  [[ -n "${D_LINK[$dev]}" ]] && e_path+=" ($(escape_pango "${D_LINK[$dev]}"))"
  e_byid="$(escape_pango "${D_BYID[$dev]}")"
  e_pt="$(escape_pango "${D_PTTYPE[$dev]}")"
  e_os="$(escape_pango "${D_OS[$dev]}")"

  local header_line="" action_footer=""
  case "$MODE" in
    all)
      header_line="<b>Verify the exact target drive before erasing:</b>"
      action_footer=$'\n'"<b><span foreground=\"#d32f2f\">WARNING: EVERYTHING ON ${e_dev} WILL BE PERMANENTLY DESTROYED!</span></b>"$'\n'"The install takes several minutes. When done, the machine powers off:"$'\n'"remove the USB stick and boot from <b>${e_dev}</b>."
      ;;
    system)
      header_line="<b>Verify the SteamOS drive to upgrade:</b>"
      action_footer=$'\n'"Games and user data in /home on <b>${e_dev}</b> will be preserved."$'\n'"OS customisations outside /home will be overwritten."$'\n'"The machine powers off when done: remove the USB stick and boot."
      ;;
    *)
      header_line="<b>Verify the selected target drive:</b>"
      action_footer=$'\n'"Confirm to proceed with SteamOS repair on <b>${e_dev}</b>."
      ;;
  esac

  local warn_block=""
  if [[ -n "${D_WARN[$dev]}" ]]; then
    warn_block=$'\n'"<b><span foreground=\"#c62828\">Notice / Warnings:</span></b>"$'\n'"$(escape_pango "${D_WARN[$dev]}")"$'\n'
  fi

  local parts_block=""
  if [[ -n "${D_PARTS[$dev]}" ]]; then
    e_parts="$(escape_pango "${D_PARTS[$dev]%$'\n'}")"
    if [[ "$MODE" == "all" ]]; then
      parts_block=$'\n\n'"<b>Current partitions on ${e_dev} (WILL BE DELETED):</b>"$'\n'"<tt>${e_parts}</tt>"$'\n'
    else
      parts_block=$'\n\n'"<b>Current partitions on ${e_dev}:</b>"$'\n'"<tt>${e_parts}</tt>"$'\n'
    fi
  else
    parts_block=$'\n\n'"<b>Current partitions on ${e_dev}:</b>"$'\n'"<tt>  (No partitions — drive appears empty)</tt>"$'\n'
  fi

  printf '%s\n\n<tt>  Device:           %s\n  Model:            %s\n  Capacity:         %s\n  Drive Type:       %s\n  Serial Number:    %s\n  Firmware:         %s\n  Hardware Path:    %s\n  Disk ID:          %s\n  Partition Table:  %s\n  Detected Content: %s</tt>%s%s%s' \
    "$header_line" "$e_dev" "$e_model" "$e_size" "$e_type" "$e_serial" "$e_fw" "$e_path" "$e_byid" "$e_pt" "$e_os" \
    "$parts_block" "$warn_block" "$action_footer"
}

build_detail_text_plain() {
  local dev="$1"
  local path_disp="${D_PATH[$dev]}"
  [[ -n "${D_LINK[$dev]}" ]] && path_disp+=" (${D_LINK[$dev]})"
  printf '  Device:           %s\n' "$dev"
  printf '  Model:            %s\n' "${D_MODEL[$dev]}"
  printf '  Capacity:         %s\n' "${D_SIZE[$dev]}"
  printf '  Drive Type:       %s\n' "${D_TYPE[$dev]}"
  printf '  Serial Number:    %s\n' "${D_SERIAL[$dev]}"
  printf '  Firmware:         %s\n' "${D_FW[$dev]}"
  printf '  Hardware Path:    %s\n' "$path_disp"
  printf '  Disk ID:          %s\n' "${D_BYID[$dev]}"
  printf '  Partition Table:  %s\n' "${D_PTTYPE[$dev]}"
  printf '  Detected Content: %s\n' "${D_OS[$dev]}"
  printf '\n  Current partitions on %s:\n' "$dev"
  if [[ -n "${D_PARTS[$dev]}" ]]; then
    printf '%s' "${D_PARTS[$dev]}"
  else
    printf '    (No partitions — drive appears empty)\n'
  fi
  if [[ -n "${D_WARN[$dev]}" ]]; then
    printf '\n  WARNINGS:\n'
    while IFS= read -r w; do
      printf '    ! %s\n' "$w"
    done <<< "${D_WARN[$dev]}"
  fi
}

collect_disks
if (( ${#SORTED_RECORDS[@]} == 0 )); then
  err_exit "No target SSD or hard drive found.\nThis machine appears to have no other drive besides the live USB (${SRC_DISK:+/dev/$SRC_DISK})."
fi

# ------------------------------------------------------------------ GUI flow
if (( USE_GUI )); then
  while true; do
    ROWS=()
    for rec in "${SORTED_RECORDS[@]}"; do
      dev="${rec#*|}"
      ROWS+=(FALSE "$dev" "${D_TYPE[$dev]}" "${D_SIZE[$dev]}" "${D_MODEL[$dev]}" "${D_SERIAL[$dev]}" "${D_SUMMARY[$dev]}")
    done

    PICK_HEADER="$PICK_TEXT"
    [[ -n "$SRC_DISK" ]] && PICK_HEADER="${PICK_HEADER}"$'\n'"(Live USB boot disk /dev/${SRC_DISK} is hidden.)"

    TARGET="$(zenity --list --radiolist \
      --title "$TITLE" \
      --text "$PICK_HEADER" \
      --column "" \
      --column "Device" \
      --column "Drive Type" \
      --column "Size" \
      --column "Model" \
      --column "Serial Number" \
      --column "Detected Content / Partitions" \
      --width 1120 --height 460 \
      "${ROWS[@]}")" || exit 1

    if [[ -z "$TARGET" || ! -b "$TARGET" ]]; then
      zenity --warning --no-wrap --title "$TITLE" \
        --text "No drive was selected. Click the radio button next to a drive first." 2>/dev/null || true
      continue
    fi

    if [[ "$MODE" == "system" && "${D_IS_STEAMOS[$TARGET]:-0}" != "1" ]]; then
      show_error "No existing SteamOS installation (rootfs-A) was found on:\n\n  $TARGET — ${D_MODEL[$TARGET]} (${D_SIZE[$TARGET]})\n\nPlease choose the drive that already has SteamOS installed, or use \"Install SteamOS (NVIDIA) to Hard Drive\" for a fresh install."
      continue
    fi

    DETAIL_MARKUP="$(build_detail_text_pango "$TARGET")"
    if ! zenity --question --no-wrap --default-cancel \
      --title "Verify Target SSD — $TARGET" \
      --ok-label "$CONFIRM_LABEL" \
      --cancel-label "Back — Choose Another Drive" \
      --text "$DETAIL_MARKUP"; then
      continue
    fi

    # Extra safeguard in destructive mode when the disk has existing data/OS or is external
    if [[ "$MODE" == "all" && ( "${D_HAS_DATA[$TARGET]:-0}" == "1" || "${D_IS_EXT[$TARGET]:-0}" == "1" ) ]]; then
      e_t="$(escape_pango "$TARGET")"
      e_m="$(escape_pango "${D_MODEL[$TARGET]}")"
      e_s="$(escape_pango "${D_SIZE[$TARGET]}")"
      e_sn="$(escape_pango "${D_SERIAL[$TARGET]}")"
      e_os="$(escape_pango "${D_OS[$TARGET]}")"
      EXTRA_WARN="<b><span foreground=\"#d32f2f\">FINAL SAFETY CHECK — EXISTING DATA WILL BE LOST</span></b>"$'\n\n'"You are about to PERMANENTLY WIPE:"$'\n\n'"<tt>  Device:  ${e_t}"$'\n'"  Model:   ${e_m}"$'\n'"  Size:    ${e_s}"$'\n'"  Serial:  ${e_sn}"$'\n'"  Content: ${e_os}</tt>"$'\n\n'"Are you 100% certain this is the exact SSD you want to erase?"
      if ! zenity --question --no-wrap --default-cancel \
        --title "FINAL WARNING — Wipe $TARGET?" \
        --ok-label "YES, PERMANENTLY WIPE $TARGET" \
        --cancel-label "Back — Choose Another Drive" \
        --text "$EXTRA_WARN"; then
        continue
      fi
    fi

    printf '%s\n' "$TARGET"
    exit 0
  done
fi

# ----------------------------------------------------------- Terminal fallback
# Used if DISPLAY/WAYLAND_DISPLAY or zenity is unavailable (e.g. TTY / SSH).
TTY_IN=/dev/tty
[[ -r "$TTY_IN" ]] || TTY_IN=/dev/stdin

while true; do
  printf '\n=== %s ===\n' "$TITLE" >&2
  [[ -n "$SRC_DISK" ]] && printf '(Live USB boot drive /dev/%s is hidden.)\n\n' "$SRC_DISK" >&2
  printf '%-3s %-14s %-18s %-18s %-28s %-18s %s\n' "#" "Device" "Type" "Size" "Model" "Serial" "Content" >&2
  printf '%-3s %-14s %-18s %-18s %-28s %-18s %s\n' "---" "--------------" "------------------" "------------------" "----------------------------" "------------------" "-------------------------" >&2

  DEVS=()
  idx=0
  for rec in "${SORTED_RECORDS[@]}"; do
    dev="${rec#*|}"
    DEVS+=("$dev")
    (( ++idx ))
    printf '%-3d %-14s %-18s %-18s %-28.28s %-18.18s %s\n' \
      "$idx" "$dev" "${D_TYPE[$dev]}" "${D_SIZE[$dev]}" "${D_MODEL[$dev]}" "${D_SERIAL[$dev]}" "${D_SUMMARY[$dev]}" >&2
  done

  printf '\nEnter drive number (1-%d), or q to cancel: ' "${#DEVS[@]}" >&2
  read -r choice < "$TTY_IN" || exit 1
  [[ "$choice" == "q" || "$choice" == "Q" ]] && exit 1
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#DEVS[@]} )); then
    printf 'Invalid selection.\n' >&2
    continue
  fi

  TARGET="${DEVS[$((choice - 1))]}"
  if [[ "$MODE" == "system" && "${D_IS_STEAMOS[$TARGET]:-0}" != "1" ]]; then
    printf '\n[ERROR] No existing SteamOS installation (rootfs-A) found on %s.\n' "$TARGET" >&2
    continue
  fi

  printf '\n--- Selected Drive Details ---\n' >&2
  build_detail_text_plain "$TARGET" >&2
  printf '\n' >&2

  if [[ "$MODE" == "all" ]]; then
    printf 'WARNING: EVERYTHING ON %s WILL BE PERMANENTLY ERASED!\n' "$TARGET" >&2
    printf 'Type the device name (%s) to confirm, or press Enter to go back: ' "$(basename "$TARGET")" >&2
    read -r confirm < "$TTY_IN" || exit 1
    [[ "$confirm" == "$(basename "$TARGET")" ]] || continue
  else
    printf 'Proceed on %s? [y/N]: ' "$TARGET" >&2
    read -r confirm < "$TTY_IN" || exit 1
    [[ "$confirm" == "y" || "$confirm" == "Y" ]] || continue
  fi

  printf '%s\n' "$TARGET"
  exit 0
done
DISK_PICKER
  chmod 755 "$TOOLS/select_disk.sh"

  cat > "$TOOLS/install_to_hd.sh" <<'WRAPPER'
#!/bin/bash
# One-click SteamOS (NVIDIA-patched) installer/upgrader. Launches the detailed
# SSD/disk selector, then runs Valve's repair_device.sh which clones the
# running USB system onto the chosen drive.
#   $1 = all    → full install: wipes the disk (default)
#   $1 = system → upgrade: reimages the OS partitions, KEEPS games & data
set -euo pipefail

MODE="${1:-all}"
case "$MODE" in
  all|system) ;;
  *) echo "Usage: $0 [all|system]" >&2; exit 1 ;;
esac

SELF_DIR="$(dirname "$(readlink -f "$0")")"
TARGET="$("$SELF_DIR/select_disk.sh" "$MODE")" || exit 0
if [[ -z "$TARGET" || ! -b "$TARGET" ]]; then
  zenity --error --no-wrap --text "No valid disk selected." 2>/dev/null || echo "ERROR: No valid disk selected." >&2
  exit 1
fi

# POWEROFF=1: end with a shutdown prompt so the user can pull the USB
exec sudo env STEAMOS_TARGET_DISK="$TARGET" POWEROFF=1 \
  "$SELF_DIR/repair_device.sh" "$MODE"
WRAPPER
  chmod 755 "$TOOLS/install_to_hd.sh"
  bash -n "$TOOLS/select_disk.sh" || die "select_disk.sh has a syntax error"
  bash -n "$TOOLS/install_to_hd.sh" || die "install_to_hd.sh has a syntax error"

  cat > "$DESKTOP/Install SteamOS NVIDIA.desktop" <<'ICON'
[Desktop Entry]
Name=Install SteamOS (NVIDIA) to Hard Drive
GenericName=Install SteamOS (NVIDIA) to Hard Drive
Comment=Erase an internal disk and install this NVIDIA-patched SteamOS onto it
Exec=/home/deck/tools/install_to_hd.sh all
Icon=drive-harddisk
Path=/home/deck
Terminal=true
Type=Application
StartupNotify=true
ICON
  chmod 755 "$DESKTOP/Install SteamOS NVIDIA.desktop"

  cat > "$DESKTOP/Upgrade SteamOS NVIDIA.desktop" <<'ICON'
[Desktop Entry]
Name=Upgrade SteamOS (NVIDIA) — keeps games & data
GenericName=Upgrade SteamOS (NVIDIA) — keeps games & data
Comment=Reinstall the OS partitions from this USB while preserving the home partition
Exec=/home/deck/tools/install_to_hd.sh system
Icon=system-software-update
Path=/home/deck
Terminal=true
Type=Application
StartupNotify=true
ICON
  chmod 755 "$DESKTOP/Upgrade SteamOS NVIDIA.desktop"

  chown -R 1000:1000 "$TOOLS/select_disk.sh" "$TOOLS/install_to_hd.sh" "$TOOLS/repair_device.sh" \
    "$TOOLS/repair_device.sh.stock" "$DESKTOP/Install SteamOS NVIDIA.desktop" \
    "$DESKTOP/Upgrade SteamOS NVIDIA.desktop"

  log "Adding NOPASSWD sudoers drop-in for deck (needed by the install icon)"
  echo 'deck ALL=(ALL) NOPASSWD: ALL' > "$MNT/etc/sudoers.d/zz-deck-nopasswd"
  chmod 440 "$MNT/etc/sudoers.d/zz-deck-nopasswd"
fi

# ----------------------------------------------------------- sanity check
log "Sanity checks"
compgen -G "$MNT/usr/lib/modules/$KVER/updates/dkms/nvidia.ko*" >/dev/null || die "nvidia.ko missing from image"
grep -q 'blacklist nouveau' "$MNT/etc/modprobe.d/99-nvidia-patch.conf" || die "modprobe conf is empty/missing"
if [[ $UPDATE_MODE == selfheal ]]; then
  UPD="$(chroot "$MNT" readlink -f /usr/bin/steamos-update)"
  grep -q 'steamos-nvidia self-healing' "$MNT$UPD" || die "update wrapper missing from $UPD"
  [[ -f "$MNT$UPD.orig" ]] || die "Valve's updater not preserved as $UPD.orig"
  [[ -L "$MNT/usr/lib/systemd/system/multi-user.target.wants/steamos-nvidia-guard.service" ]] \
    || die "shutdown guard not enabled"
  grep -q 'repatch' "$MNT/usr/lib/steamos-nvidia/repatch.sh" || die "repatch tool missing"
  grep -q "^DRIVER_VERSION=\"$DRIVER_VERSION\"" "$MNT/usr/lib/steamos-nvidia/driver.conf" || die "driver.conf missing/wrong"
  [[ -L "$MNT/etc/systemd/system/atomupd.service" ]] && die "atomupd must NOT be masked in selfheal mode"
fi
compgen -G "$MNT/usr/lib/firmware/nvidia/*/gsp_*.bin" >/dev/null || warn "GSP firmware not found — nvidia-open needs it"
[[ -f "$MNT/usr/share/vulkan/icd.d/nvidia_icd.json" ]] || warn "Vulkan ICD json missing"
AVAIL_AFTER="$(df -m --output=avail "$MNT" | tail -1 | tr -d ' ')"
log "Rootfs free space after install: ${AVAIL_AFTER} MB"

# Flush all pending writes BEFORE flipping the subvolume read-only —
# flipping with delalloc data still queued can silently produce 0-byte files.
log "Syncing filesystems"
btrfs filesystem sync "$MNT"
sync -f "$MNT"; sync -f "$HOMEMNT"; sync -f "$EFIMNT"

log "Restoring btrfs read-only property"
btrfs property set "$MNT" ro true

log "Unmounting"
cleanup
trap - EXIT

log "DONE — $OUT"
cat <<EOF

  Driver:  nvidia-open (DKMS) $NVIDIA_VER for kernel $KVER
           (latest Arch at build time, pinned — Valve's mirror only has 575.x)
$( case $UPDATE_MODE in
     selfheal) echo "  Updates: SELF-HEALING — updating from within Steam works; the SAME
           pinned driver is rebuilt for each new OS version automatically
           (adds 10-20 min per update; failed rebuilds cancel the update,
           system stays working). For a NEWER driver later: rerun this
           script and reinstall from the fresh USB image." ;;
     hold)     echo "  Updates: OS updates HELD (atomupd + OOBE migration masked, CLIs stubbed)." ;;
     stock)    echo "  Updates: STOCK behaviour — an OS update will REMOVE the NVIDIA driver!" ;;
   esac )
$( [[ $ADD_INSTALLER -eq 1 ]] && echo "  Install: boot the USB → double-click \"Install SteamOS (NVIDIA) to
           Hard Drive\" → pick disk → machine powers off → remove USB, boot." )

  Flash:   sudo dd if="$OUT" of=/dev/sdX bs=4M status=progress conv=fsync
  Needs:   UEFI + Secure Boot off; RTX 20xx or newer (nvidia-open = Turing+).
  Cache:   $WORKDIR (speeds up reruns; safe to delete)
EOF
