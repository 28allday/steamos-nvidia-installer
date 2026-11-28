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
#   -i, --interactive  Launch the guided interactive wizard (downloads SteamOS
#                      Stable Recovery or Beta/Preview images, lets you pick an
#                      NVIDIA driver branch with recommendations, choose update
#                      mode/channel, rootfs size, and optionally flash to USB).
#                      Starts automatically when run with no arguments on a TTY.
#   --download [SPEC]  Automatically download & decompress a SteamOS image from
#                      Valve's servers: "latest"/"stable" (default — newest
#                      official recovery/repair image), "beta"/"preview"/"main"
#                      (newest downloadable .img.zst build for that branch), a
#                      version like "3.8.14" or "3.9.7", or a direct URL.
#   --download-dir DIR Cache directory for downloaded SteamOS images (default:
#                      alongside this script).
#   --steamos-channel CH
#                      Pre-configure the SteamOS OS update channel on the
#                      installed system: stable (default), beta, preview, main.
#                      Applied once on first boot of the installed SSD (keeps
#                      the full USB SSD installer + self-healing NVIDIA updates).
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
#   --skip-sigcheck    Disable pacman signature checks in the build chroot.
#   --no-auto-install  Do not auto-install missing Arch host packages via pacman
#                      (fail immediately and print the pacman command instead).
#   --workdir DIR      Build dir (~3 GB; default: alongside the output).
#                      Kept between runs — caches the driver build.
#   --target-root-mib MIB
#                      Size (MiB) of each rootfs-A/B partition (default: 8192 =
#                      8 GiB; Valve's stock size is 5120 = 5 GiB). On fresh
#                      installs the partitions are created at this size directly;
#                      on existing 5 GiB installs, upgrade mode prompts before
#                      growing in place.
#   --stock-rootfs     Keep Valve's stock 5 GiB rootfs-A/B instead of 8 GiB.
#   --grow-rootfs      Enable enlarged rootfs-A/B (now the default; kept for
#                      compatibility).
#   --flash-usb        After building, interactively pick a removable USB stick
#                      (never internal drives) and flash the image directly.
#   -y, --yes          Skip interactive confirmation prompts.
#
# Host needs: Arch Linux / Arch-based host (pacman). All required host tools
# (util-linux, btrfs-progs, rsync, curl, kmod, zstd, bzip2, tar, sed, gawk,
# grep, findutils, python, binutils, coreutils) are checked upfront and
# auto-installed via pacman if missing (pass --no-auto-install to disable).
# Notes: nvidia-open = RTX 20xx+ (Turing) only. Target machines need UEFI +
# Secure Boot off. First boot of an installed system lands in the gamescope
# Steam setup; if it black-screens: Ctrl+Alt+F3 → steamos-session-select plasma.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$(realpath -- "$0")")" && pwd)"
STEAMOS_RECOVERY_URL="https://steamdeck-images.steamos.cloud/recovery"
STEAMOS_BUILDS_URL="https://steamdeck-images.steamos.cloud/steamdeck"

# ---------------------------------------------------------------- helpers
log()  { printf '\e[1;35m[nvidia-usb]\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m[warn]\e[0m %s\n' "$*" >&2; }
die()  { printf '\e[1;31m[fail]\e[0m %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------- args
ORIG_ARGC=$#
UPDATE_MODE=selfheal   # selfheal | hold | stock
ADD_INSTALLER=1
SKIP_SIG=0
AUTO_INSTALL_TOOLS=1
DRIVER_SPEC=latest     # latest | <branch or version prefix, e.g. 580>
WORKDIR=""
IMG=""
TARGET_ROOT_MIB=8192   # MiB per rootfs-A/B slot (default 8 GiB; Valve ships 5120)
GROW_ROOTFS=1          # 8 GiB rootfs-A/B on by default (--stock-rootfs disables)
INTERACTIVE=0
DOWNLOAD_SPEC=""       # "" | latest | stable | beta | preview | main | <ver> | https://...
DOWNLOAD_DIR=""
STEAMOS_CHANNEL=stable # stable | beta | preview | main
FLASH_USB=0
ASSUME_YES=0
RAW_IMAGE_SELECTED=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -i|--interactive)  INTERACTIVE=1 ;;
    --download)
      if [[ $# -ge 2 && "$2" != -* ]]; then
        DOWNLOAD_SPEC="$2"; shift
      else
        DOWNLOAD_SPEC="latest"
      fi
      ;;
    --download-dir)    DOWNLOAD_DIR="${2:?--download-dir needs an argument}"; shift ;;
    --steamos-channel) STEAMOS_CHANNEL="${2:?--steamos-channel needs an argument}"; shift ;;
    --driver)          DRIVER_SPEC="${2:?--driver needs an argument}"; shift ;;
    --hold-updates)    UPDATE_MODE=hold ;;
    --no-hold-updates) UPDATE_MODE=stock ;;
    --no-installer)    ADD_INSTALLER=0 ;;
    --skip-sigcheck)   SKIP_SIG=1 ;;
    --no-auto-install) AUTO_INSTALL_TOOLS=0 ;;
    --workdir)         WORKDIR="${2:?--workdir needs an argument}"; shift ;;
    --grow-rootfs)     GROW_ROOTFS=1 ;;
    --stock-rootfs)    GROW_ROOTFS=0; TARGET_ROOT_MIB=5120 ;;
    --target-root-mib) TARGET_ROOT_MIB="${2:?--target-root-mib needs an argument}"; GROW_ROOTFS=1; shift ;;
    --flash-usb)       FLASH_USB=1 ;;
    -y|--yes)          ASSUME_YES=1 ;;
    -h|--help)         awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"; exit 0 ;;
    -*)                die "Unknown option: $1" ;;
    *)                 IMG="$1" ;;
  esac
  shift
done

[[ $EUID -eq 0 ]] || die "Run as root (sudo)."

# Auto-launch the interactive wizard when invoked with no arguments on a TTY.
if (( ORIG_ARGC == 0 && INTERACTIVE == 0 )) && [[ -t 0 && -t 1 ]]; then
  INTERACTIVE=1
fi

[[ -n "$DOWNLOAD_DIR" ]] || DOWNLOAD_DIR="$SCRIPT_DIR"

# ---------------------------------- SteamOS / NVIDIA discovery & download
# Query Valve's official /recovery/ index for Steam Deck repair/recovery images.
# Outputs tab-separated lines: version \t kind \t filename \t url
fetch_steamos_recovery_catalog() {
  python3 - "$STEAMOS_RECOVERY_URL" <<'PY' 2>/dev/null || true
import re, sys, urllib.request

base = sys.argv[1].rstrip("/")
req = urllib.request.Request(base + "/", headers={"User-Agent": "steamos-nvidia-installer"})
with urllib.request.urlopen(req, timeout=15) as r:
    html = r.read().decode("utf-8", "ignore")

hrefs = sorted(set(re.findall(r'href="(steamdeck-(?:oobe-)?repair-[^"]+\.img\.bz2)"', html)))
items = []
for fn in hrefs:
    m = re.search(r'-(\d+\.\d+(?:\.\d+)*)\.img\.bz2$', fn)
    ver = m.group(1) if m else "0"
    ver_key = tuple(int(x) for x in ver.split("."))
    m_date = re.search(r'repair-(\d{8}\.\d+)-', fn)
    date_key = m_date.group(1) if m_date else ""
    kind = "OOBE Recovery" if "oobe-repair" in fn else "Recovery"
    items.append((ver_key, date_key, ver, kind, fn, f"{base}/{fn}"))

items.sort(key=lambda x: (x[0], x[1]), reverse=True)
for _, _, ver, kind, fn, url in items:
    print(f"{ver}\t{kind}\t{fn}\t{url}")
PY
}

# Query Valve's /steamdeck/ build index for recent Beta/Preview/Main builds
# that ship a downloadable .img.zst (or .img.bz2) disk image.
# Outputs tab-separated lines: version \t branch \t buildid \t filename \t url
fetch_steamos_preview_catalog() {
  python3 - "$STEAMOS_BUILDS_URL" <<'PY' 2>/dev/null || true
import concurrent.futures, json, re, sys, urllib.request

base = sys.argv[1].rstrip("/")
def get_text(url, timeout=10):
    req = urllib.request.Request(url, headers={"User-Agent": "steamos-nvidia-installer"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode("utf-8", "ignore")

html = get_text(base + "/", timeout=15)
dirs = sorted(set(re.findall(r'href="(\d{8}\.\d+)/"', html)), reverse=True)[:24]

def inspect_dir(d):
    try:
        sub = get_text(f"{base}/{d}/", timeout=8)
    except Exception:
        return None
    imgs = re.findall(r'href="(steamdeck-[^"]+\.img\.(?:zst|bz2))"', sub)
    if not imgs:
        return None
    fn = sorted(set(imgs))[0]
    branch = "preview"
    ver = ""
    buildid = d
    mans = re.findall(r'href="([^"]+\.manifest\.json)"', sub)
    if mans:
        try:
            m = json.loads(get_text(f"{base}/{d}/{mans[0]}", timeout=8))
            branch = str(m.get("branch") or branch)
            ver = str(m.get("version") or "")
            buildid = str(m.get("buildid") or d)
        except Exception:
            pass
    if not ver:
        mv = re.search(r'-(\d+\.\d+(?:\.\d+)*)\.img\.', fn)
        ver = mv.group(1) if mv else d
    ver_key = tuple(int(x) for x in re.findall(r'\d+', ver))
    return (d, ver_key, ver, branch, buildid, fn, f"{base}/{d}/{fn}")

results = []
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    for res in ex.map(inspect_dir, dirs):
        if res:
            results.append(res)

results.sort(key=lambda x: (x[0], x[1]), reverse=True)
for _, _, ver, branch, buildid, fn, url in results[:8]:
    print(f"{ver}\t{branch}\t{buildid}\t{fn}\t{url}")
PY
}

# Query Arch Linux for live latest nvidia-open version and recent archived major branches.
# Outputs lines:
#   LATEST \t <pkgver-pkgrel>
#   BRANCH \t <major> \t <newest_pkgver-pkgrel>
fetch_nvidia_driver_catalog() {
  python3 - <<'PY' 2>/dev/null || true
import json, re, urllib.request

def get_text(url, timeout=12):
    req = urllib.request.Request(url, headers={"User-Agent": "steamos-nvidia-installer"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode("utf-8", "ignore")

latest = ""
try:
    data = json.loads(get_text("https://archlinux.org/packages/search/json/?name=nvidia-utils"))
    res = [p for p in data.get("results", []) if p.get("repo") in ("core", "extra", "multilib") and p.get("arch") == "x86_64"]
    if res:
        latest = f"{res[0]['pkgver']}-{res[0]['pkgrel']}"
except Exception:
    pass

if latest:
    print(f"LATEST\t{latest}")

try:
    html = get_text("https://archive.archlinux.org/packages/n/nvidia-utils/", timeout=15)
    pkgs = set(re.findall(r'nvidia-utils-(\d+\.\d+(?:\.\d+)*-\d+)-x86_64\.pkg\.tar\.zst', html))
    by_major = {}
    for ver in pkgs:
        major = int(ver.split(".", 1)[0])
        if major < 570:
            continue
        nums = tuple(int(x) for x in re.findall(r'\d+', ver))
        if major not in by_major or nums > by_major[major][0]:
            by_major[major] = (nums, ver)
    for major in sorted(by_major.keys(), reverse=True):
        print(f"BRANCH\t{major}\t{by_major[major][1]}")
except Exception:
    pass
PY
}

# Extract a compressed SteamOS image (.bz2, .zst, .zip) into an uncompressed .img
# beside it, caching the result atomically. Prints the final .img path to stdout.
extract_image_if_needed() {
  local src="$1"
  local out_img=""
  case "$src" in
    *.img)
      printf '%s\n' "$src"
      return 0
      ;;
    *.img.bz2)
      out_img="${src%.bz2}"
      if [[ -s "$out_img" ]]; then
        log "Using already-extracted image: $out_img" >&2
        printf '%s\n' "$out_img"
        return 0
      fi
      log "Decompressing $(basename "$src") → $(basename "$out_img") (this may take a minute)" >&2
      rm -f "$out_img.extract.part"
      if command -v pbzip2 >/dev/null 2>&1; then
        pbzip2 -dc "$src" > "$out_img.extract.part"
      elif command -v bzip2 >/dev/null 2>&1; then
        bzip2 -dc "$src" > "$out_img.extract.part"
      else
        python3 -c 'import bz2, shutil, sys
with bz2.open(sys.argv[1], "rb") as s, open(sys.argv[2], "wb") as d:
    shutil.copyfileobj(s, d, 1024 * 1024)' "$src" "$out_img.extract.part"
      fi
      mv "$out_img.extract.part" "$out_img"
      printf '%s\n' "$out_img"
      ;;
    *.img.zst)
      out_img="${src%.zst}"
      if [[ -s "$out_img" ]]; then
        log "Using already-extracted image: $out_img" >&2
        printf '%s\n' "$out_img"
        return 0
      fi
      log "Decompressing $(basename "$src") → $(basename "$out_img")" >&2
      rm -f "$out_img.extract.part"
      zstd -dc "$src" > "$out_img.extract.part"
      mv "$out_img.extract.part" "$out_img"
      printf '%s\n' "$out_img"
      ;;
    *.img.zip|*.zip)
      out_img="${src%.zip}"
      [[ "$out_img" == *.img ]] || out_img="${out_img}.img"
      if [[ -s "$out_img" ]]; then
        log "Using already-extracted image: $out_img" >&2
        printf '%s\n' "$out_img"
        return 0
      fi
      log "Extracting $(basename "$src") → $(basename "$out_img")" >&2
      rm -f "$out_img.extract.part"
      python3 -c 'import shutil, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    imgs = [n for n in zf.namelist() if n.endswith(".img")]
    if not imgs: raise SystemExit("No .img file inside zip archive")
    with zf.open(imgs[0]) as s, open(sys.argv[2], "wb") as d:
        shutil.copyfileobj(s, d, 1024 * 1024)' "$src" "$out_img.extract.part"
      mv "$out_img.extract.part" "$out_img"
      printf '%s\n' "$out_img"
      ;;
    *)
      die "Unsupported image format: $src (expected .img, .img.bz2, .img.zst, or .img.zip)"
      ;;
  esac
}

# Download a SteamOS image URL into $DOWNLOAD_DIR (resumable, cached) and
# decompress it to .img. Prints the final .img path to stdout.
download_steamos_url() {
  local url="$1"
  mkdir -p "$DOWNLOAD_DIR"
  local fname="${url##*/}"
  fname="${fname%%\?*}"
  [[ -n "$fname" ]] || die "Could not determine filename from URL: $url"

  local target_img="$DOWNLOAD_DIR/$fname"
  case "$fname" in
    *.img.bz2) target_img="$DOWNLOAD_DIR/${fname%.bz2}" ;;
    *.img.zst) target_img="$DOWNLOAD_DIR/${fname%.zst}" ;;
    *.img.zip) target_img="$DOWNLOAD_DIR/${fname%.zip}" ;;
  esac
  if [[ -s "$target_img" ]]; then
    log "Image already cached locally: $target_img" >&2
    printf '%s\n' "$target_img"
    return 0
  fi

  local archive="$DOWNLOAD_DIR/$fname"
  if [[ -s "$archive" ]]; then
    log "Archive already downloaded: $archive" >&2
  else
    log "Downloading $fname (~3.3 GB) from Valve..." >&2
    log "  URL: $url" >&2
    curl -fL --progress-bar -C - "$url" -o "$archive.part" \
      || die "Download failed: $url"
    mv "$archive.part" "$archive"
  fi
  extract_image_if_needed "$archive"
}

# Resolve a --download SPEC non-interactively and download+extract the image.
resolve_and_download_spec() {
  local spec="$1"
  if [[ "$spec" =~ ^https?:// ]]; then
    [[ "$spec" == *"/steamdeck/"* && "$spec" != *"repair"* ]] && RAW_IMAGE_SELECTED=1
    download_steamos_url "$spec"
    return 0
  fi

  local rec_lines=() prev_lines=()
  log "Querying Valve's SteamOS image catalog..." >&2
  mapfile -t rec_lines < <(fetch_steamos_recovery_catalog)
  case "$spec" in
    latest|stable)
      [[ ${#rec_lines[@]} -gt 0 ]] || die "Could not fetch recovery catalog from $STEAMOS_RECOVERY_URL"
      IFS=$'\t' read -r ver kind fn url <<< "${rec_lines[0]}"
      log "Selected latest official SteamOS $ver ($kind): $fn" >&2
      download_steamos_url "$url"
      return 0
      ;;
    beta|preview|main)
      mapfile -t prev_lines < <(fetch_steamos_preview_catalog)
      local line ver br bid fn url matched_url="" matched_desc=""
      for line in "${prev_lines[@]}"; do
        IFS=$'\t' read -r ver br bid fn url <<< "$line"
        if [[ "${br,,}" == "${spec,,}" ]]; then
          matched_url="$url"; matched_desc="SteamOS $ver [$br] ($fn)"; break
        fi
      done
      if [[ -z "$matched_url" && ${#prev_lines[@]} -gt 0 ]]; then
        IFS=$'\t' read -r ver br bid fn url <<< "${prev_lines[0]}"
        warn "Valve does not currently publish a standalone .img.zst for branch '$spec' — newest available pre-release disk image is SteamOS $ver [$br]." >&2
        warn "Tip: To track '$spec' WITH the full USB SSD installer, use '--download stable --steamos-channel $spec' instead!" >&2
        matched_url="$url"; matched_desc="SteamOS $ver [$br] ($fn)"
      fi
      [[ -n "$matched_url" ]] || die "No downloadable SteamOS $spec image found on $STEAMOS_BUILDS_URL"
      log "Selected pre-release raw image: $matched_desc" >&2
      RAW_IMAGE_SELECTED=1
      ADD_INSTALLER=0
      download_steamos_url "$matched_url"
      return 0
      ;;
    *)
      # Match specific version in recovery catalog first, then preview catalog
      local line ver kind br bid fn url
      for line in "${rec_lines[@]}"; do
        IFS=$'\t' read -r ver kind fn url <<< "$line"
        if [[ "$ver" == "$spec"* || "$fn" == *"$spec"* ]]; then
          log "Matched official SteamOS $ver ($kind): $fn" >&2
          download_steamos_url "$url"
          return 0
        fi
      done
      mapfile -t prev_lines < <(fetch_steamos_preview_catalog)
      for line in "${prev_lines[@]}"; do
        IFS=$'\t' read -r ver br bid fn url <<< "$line"
        if [[ "$ver" == "$spec"* || "$fn" == *"$spec"* ]]; then
          log "Matched SteamOS $ver [$br] raw image: $fn" >&2
          RAW_IMAGE_SELECTED=1
          ADD_INSTALLER=0
          download_steamos_url "$url"
          return 0
        fi
      done
      die "No SteamOS image matching '$spec' found on Valve's servers."
      ;;
  esac
}

# Interactive guided setup wizard (SteamOS + Preview + NVIDIA driver + options)
run_interactive_wizard() {
  local B='\e[1m' C='\e[1;36m' G='\e[1;32m' Y='\e[1;33m' D='\e[2m' R='\e[0m'
  printf '\n%b========================================================================%b\n' "$C" "$R"
  printf '%b  SteamOS NVIDIA USB Installer Builder — Interactive Setup Wizard%b\n' "$B" "$R"
  printf '%b========================================================================%b\n' "$C" "$R"
  printf '%b  Builds a bootable SteamOS USB installer with NVIDIA open drivers%b\n' "$D" "$R"
  printf '%b  (RTX 20-series / GTX 16-series and newer) and a detailed SSD picker.%b\n\n' "$D" "$R"

  # ---- Step 1: SteamOS image selection
  printf '%b[Step 1/4] SteamOS Image Selection%b\n' "$C" "$R"
  printf '%bFetching live SteamOS Recovery & Preview catalogs from Valve...%b\n' "$D" "$R"

  local -a local_imgs=() rec_lines=() prev_lines=()
  mapfile -t local_imgs < <(find "$DOWNLOAD_DIR" -maxdepth 1 \
    \( -name '*.img' -o -name '*.img.bz2' -o -name '*.img.zst' -o -name '*.img.zip' \) \
    ! -name '*-nvidia*.img*' 2>/dev/null | sort -r)
  mapfile -t rec_lines  < <(fetch_steamos_recovery_catalog)
  mapfile -t prev_lines < <(fetch_steamos_preview_catalog)

  local -a opt_kind=() opt_val=() opt_label=()
  local idx=0 line ver kind br bid fn url f

  # Option group A: Official Stable Recovery Images (Recommended)
  if (( ${#rec_lines[@]} > 0 )); then
    printf '\n  %bOfficial SteamOS Recovery Images (Full USB SSD Installer):%b\n' "$B" "$R"
    local r_shown=0
    for line in "${rec_lines[@]}"; do
      IFS=$'\t' read -r ver kind fn url <<< "$line"
      (( ++idx ))
      opt_kind+=("recovery")
      opt_val+=("$url")
      local tag=""
      if (( r_shown == 0 )); then
        tag="  ${G}[RECOMMENDED — latest stable recovery + USB SSD installer]${R}"
      else
        tag="  ${D}(older ${kind})${R}"
      fi
      opt_label+=("SteamOS ${ver} (${kind})")
      printf '   %b[%d]%b SteamOS %-7s (%-13s)%b\n' "$B" "$idx" "$R" "$ver" "$kind" "$tag"
      (( ++r_shown ))
      (( r_shown >= 4 )) && break
    done
  fi

  # Option group B: Already downloaded local images
  if (( ${#local_imgs[@]} > 0 )); then
    printf '\n  %bLocal Images Found in %s:%b\n' "$B" "$DOWNLOAD_DIR" "$R"
    for f in "${local_imgs[@]}"; do
      (( ++idx ))
      opt_kind+=("local")
      opt_val+=("$f")
      opt_label+=("Local: $(basename "$f")")
      printf '   %b[%d]%b %s  %b(local file)%b\n' "$B" "$idx" "$R" "$(basename "$f")" "$D" "$R"
    done
  fi

  # Option group C: SteamOS Beta / Preview raw .img.zst builds
  if (( ${#prev_lines[@]} > 0 )); then
    printf '\n  %bSteamOS Beta / Preview Raw Images (direct boot/flash, no USB repair desktop):%b\n' "$B" "$R"
    printf '  %bTip: Want Preview/Beta WITH the USB SSD installer? Pick [1] above and select%b\n' "$D" "$R"
    printf '  %b     the Beta/Preview update channel in Step 3!%b\n' "$D" "$R"
    local p_shown=0
    for line in "${prev_lines[@]}"; do
      IFS=$'\t' read -r ver br bid fn url <<< "$line"
      (( ++idx ))
      opt_kind+=("preview_raw")
      opt_val+=("$url")
      opt_label+=("SteamOS ${ver} [${br} raw .img.zst]")
      printf '   %b[%d]%b SteamOS %-7s [%s] (%s)  %b(direct boot / --no-installer)%b\n' \
        "$B" "$idx" "$R" "$ver" "${br^^}" "$bid" "$Y" "$R"
      (( ++p_shown ))
      (( p_shown >= 4 )) && break
    done
  fi

  # Custom URL / Path option
  (( ++idx ))
  opt_kind+=("custom")
  opt_val+=("")
  opt_label+=("Custom path or URL")
  printf '\n   %b[%d]%b Enter custom local file path or direct download URL\n' "$B" "$idx" "$R"

  local chosen_img_kind="" chosen_img_val="" chosen_img_desc="" choice=""
  while true; do
    printf '\nSelect SteamOS image [1-%d] (default 1): ' "$idx"
    read -r choice || exit 1
    [[ -n "$choice" ]] || choice=1
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= idx )); then
      chosen_img_kind="${opt_kind[$((choice - 1))]}"
      chosen_img_val="${opt_val[$((choice - 1))]}"
      chosen_img_desc="${opt_label[$((choice - 1))]}"
      if [[ "$chosen_img_kind" == "custom" ]]; then
        printf 'Enter local path (.img/.bz2/.zst/.zip) or https:// URL: '
        read -r chosen_img_val || exit 1
        [[ -n "$chosen_img_val" ]] || { warn "Path/URL cannot be empty."; continue; }
        chosen_img_desc="$chosen_img_val"
      fi
      break
    fi
    warn "Please enter a number between 1 and $idx."
  done

  if [[ "$chosen_img_kind" == "preview_raw" ]]; then
    RAW_IMAGE_SELECTED=1
    ADD_INSTALLER=0
    printf '%b  → Note: Raw Beta/Preview image selected — building as direct-boot/flash image (--no-installer).%b\n' "$Y" "$R"
  fi

  # ---- Step 2: NVIDIA Open Driver selection with recommendations
  printf '\n%b[Step 2/4] NVIDIA Open Driver Selection (Turing / GTX 16xx / RTX 20xx+ required)%b\n' "$C" "$R"
  printf '%bFetching live NVIDIA driver versions from Arch Linux...%b\n' "$D" "$R"

  local nv_latest=""
  local -a nv_majors=() nv_vers=()
  local nv_line nv_tag nv_a nv_b
  while IFS=$'\t' read -r nv_tag nv_a nv_b; do
    case "$nv_tag" in
      LATEST) nv_latest="$nv_a" ;;
      BRANCH) nv_majors+=("$nv_a"); nv_vers+=("$nv_b") ;;
    esac
  done < <(fetch_nvidia_driver_catalog)

  local -a drv_specs=() drv_descs=()
  local d_idx=0
  local latest_major="${nv_latest%%.*}"

  # 1) Latest (always recommended)
  (( ++d_idx ))
  drv_specs+=("latest")
  drv_descs+=("latest${nv_latest:+ ($nv_latest)}")
  printf '\n   %b[%d]%b latest %-14s %b[RECOMMENDED — newest Arch nvidia-open; best for RTX 50/40/30/20]%b\n' \
    "$B" "$d_idx" "$R" "${nv_latest:+($nv_latest)}" "$G" "$R"

  # 2) Up to 2 recent previous major branches (excluding latest_major, 580, 575 which get dedicated hints)
  local prev_added=0 i maj mv
  for (( i=0; i<${#nv_majors[@]}; i++ )); do
    maj="${nv_majors[$i]}"; mv="${nv_vers[$i]}"
    [[ "$maj" == "$latest_major" || "$maj" == "580" || "$maj" == "575" ]] && continue
    (( ++d_idx ))
    drv_specs+=("$maj")
    drv_descs+=("$maj ($mv)")
    if (( prev_added == 0 )); then
      printf '   %b[%d]%b %-21s %b(Previous production branch — good fallback if latest has regressions)%b\n' \
        "$B" "$d_idx" "$R" "$maj ($mv)" "$D" "$R"
    else
      printf '   %b[%d]%b %-21s %b(Mature recent branch)%b\n' \
        "$B" "$d_idx" "$R" "$maj ($mv)" "$D" "$R"
    fi
    (( ++prev_added ))
    (( prev_added >= 2 )) && break
  done

  # 3) Always show 580 (pre-590, no egl-wayland2) and 575 (Valve reference)
  local v580="" v575=""
  for (( i=0; i<${#nv_majors[@]}; i++ )); do
    [[ "${nv_majors[$i]}" == "580" ]] && v580="${nv_vers[$i]}"
    [[ "${nv_majors[$i]}" == "575" ]] && v575="${nv_vers[$i]}"
  done
  (( ++d_idx ))
  drv_specs+=("580")
  drv_descs+=("580${v580:+ ($v580)}")
  printf '   %b[%d]%b %-21s %b(Pre-590 branch — no egl-wayland2 dep; highest glibc compatibility)%b\n' \
    "$B" "$d_idx" "$R" "580${v580:+ ($v580)}" "$D" "$R"

  (( ++d_idx ))
  drv_specs+=("575")
  drv_descs+=("575${v575:+ ($v575)}")
  printf '   %b[%d]%b %-21s %b(Valve reference branch — matches SteamOS built-in repo series)%b\n' \
    "$B" "$d_idx" "$R" "575${v575:+ ($v575)}" "$D" "$R"

  (( ++d_idx ))
  drv_specs+=("custom")
  drv_descs+=("Custom")
  printf '   %b[%d]%b Custom branch / version (e.g. 595, 580.105.08, 580.105.08-4)\n' "$B" "$d_idx" "$R"

  while true; do
    printf '\nSelect NVIDIA driver [1-%d] (default 1 = latest): ' "$d_idx"
    read -r choice || exit 1
    [[ -n "$choice" ]] || choice=1
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= d_idx )); then
      DRIVER_SPEC="${drv_specs[$((choice - 1))]}"
      if [[ "$DRIVER_SPEC" == "custom" ]]; then
        printf 'Enter driver branch or version prefix (e.g. 595 or 580.105.08): '
        read -r DRIVER_SPEC || exit 1
        if [[ "$DRIVER_SPEC" != latest && ! "$DRIVER_SPEC" =~ ^[0-9]+(\.[0-9]+)*(-[0-9]+)?$ ]]; then
          warn "Invalid driver spec: '$DRIVER_SPEC'. Expected 'latest' or e.g. 580 / 580.105.08."
          continue
        fi
      fi
      break
    fi
    warn "Please enter a number between 1 and $d_idx."
  done

  # ---- Step 3: OS Update Mode & SteamOS Update Channel (Stable / Beta / Preview / Main)
  printf '\n%b[Step 3/4] SteamOS Updates & Release Channel%b\n' "$C" "$R"
  printf '\n   %b[1]%b Self-healing updates  %b[RECOMMENDED — Steam updates rebuild NVIDIA driver automatically]%b\n' "$B" "$R" "$G" "$R"
  printf '   %b[2]%b Hold OS updates       %b(OS stays frozen; update manually via USB later)%b\n' "$B" "$R" "$D" "$R"
  printf '   %b[3]%b Stock updates         %b(NOT recommended — an OS update will remove the NVIDIA driver!)%b\n' "$B" "$R" "$Y" "$R"
  while true; do
    printf '\nSelect update mode [1-3] (default 1): '
    read -r choice || exit 1
    [[ -n "$choice" ]] || choice=1
    case "$choice" in
      1) UPDATE_MODE=selfheal; break ;;
      2) UPDATE_MODE=hold; break ;;
      3) UPDATE_MODE=stock; break ;;
      *) warn "Please enter 1, 2, or 3." ;;
    esac
  done

  if [[ "$UPDATE_MODE" == "selfheal" && "$RAW_IMAGE_SELECTED" -eq 0 ]]; then
    printf '\n  %bPre-configure SteamOS OS Update Channel (applied on first boot of installed SSD):%b\n' "$B" "$R"
    printf '   %b[1]%b stable   %b[RECOMMENDED — Official stable SteamOS releases]%b\n' "$B" "$R" "$G" "$R"
    printf '   %b[2]%b beta     %b(Early access to upcoming SteamOS releases, e.g. 3.9 Beta)%b\n' "$B" "$R" "$D" "$R"
    printf '   %b[3]%b preview  %b(SteamOS Preview channel — newest features & kernels)%b\n' "$B" "$R" "$D" "$R"
    printf '   %b[4]%b main     %b(Bleeding-edge Valve developer branch — experimental!)%b\n' "$B" "$R" "$Y" "$R"
    while true; do
      printf '\nSelect SteamOS update channel [1-4] (default 1 = stable): '
      read -r choice || exit 1
      [[ -n "$choice" ]] || choice=1
      case "$choice" in
        1) STEAMOS_CHANNEL=stable; break ;;
        2) STEAMOS_CHANNEL=beta; break ;;
        3) STEAMOS_CHANNEL=preview; break ;;
        4) STEAMOS_CHANNEL=main; break ;;
        *) warn "Please enter 1, 2, 3, or 4." ;;
      esac
    done
  fi

  # ---- Step 4: Additional Build Options
  printf '\n%b[Step 4/4] Additional Build Options%b\n' "$C" "$R"
  if (( ADD_INSTALLER )); then
    printf '\n  %bRootfs-A/B partition size (for NVIDIA drivers & future SteamOS updates):%b\n' "$B" "$R"
    printf '   %b[1]%b 8 GiB (8192 MiB)        %b[RECOMMENDED — plenty of room for NVIDIA & SteamOS updates]%b\n' "$B" "$R" "$G" "$R"
    printf '   %b[2]%b Custom size in MiB      %b(e.g. 10240 = 10 GiB)%b\n' "$B" "$R" "$D" "$R"
    printf '   %b[3]%b Stock 5 GiB (5120 MiB)  %b(Valve default — tighter headroom for future driver updates)%b\n' "$B" "$R" "$D" "$R"
    while true; do
      printf '\nSelect rootfs size [1-3] (default 1 = 8 GiB): '
      read -r choice || exit 1
      [[ -n "$choice" ]] || choice=1
      case "$choice" in
        1) GROW_ROOTFS=1; TARGET_ROOT_MIB=8192; break ;;
        2)
          printf 'Enter rootfs size in MiB (minimum 5120, e.g. 10240): '
          read -r TARGET_ROOT_MIB || exit 1
          if [[ "$TARGET_ROOT_MIB" =~ ^[1-9][0-9]*$ ]] && (( TARGET_ROOT_MIB >= 5120 )); then
            GROW_ROOTFS=1; break
          fi
          warn "Must be a plain integer >= 5120."
          ;;
        3) GROW_ROOTFS=0; TARGET_ROOT_MIB=5120; break ;;
        *) warn "Please enter 1, 2, or 3." ;;
      esac
    done
  fi

  printf '\nDisable pacman signature checks inside chroot? [y/N] (Recommended: N): '
  read -r choice || exit 1
  [[ "${choice,,}" == "y" || "${choice,,}" == "yes" ]] && SKIP_SIG=1 || SKIP_SIG=0

  printf 'Offer to flash the finished image directly to a USB stick at the end? [Y/n]: '
  read -r choice || exit 1
  [[ "${choice,,}" == "n" || "${choice,,}" == "no" ]] && FLASH_USB=0 || FLASH_USB=1

  # ---- Build Summary & Confirmation
  printf '\n%b========================================================================%b\n' "$C" "$R"
  printf '%b  Build Summary%b\n' "$B" "$R"
  printf '%b========================================================================%b\n' "$C" "$R"
  printf '  SteamOS Image:    %s\n' "$chosen_img_desc"
  printf '  NVIDIA Driver:    %s (full driver incl. CUDA/OpenCL/OptiX)\n' "$DRIVER_SPEC"
  printf '  Update Mode:      %s\n' "$UPDATE_MODE"
  printf '  SteamOS Channel:  %s\n' "$STEAMOS_CHANNEL"
  printf '  USB SSD Picker:   %s\n' "$( (( ADD_INSTALLER )) && echo "Enabled (detailed SSD selector)" || echo "Disabled (--no-installer)" )"
  printf '  Rootfs-A/B Size:  %s\n' "$( (( GROW_ROOTFS )) && echo "${TARGET_ROOT_MIB} MiB (8 GiB+ enlarged)" || echo "Stock 5120 MiB (5 GiB)" )"
  printf '  Skip Sigcheck:    %s\n' "$( (( SKIP_SIG )) && echo "Yes" || echo "No" )"
  printf '  Flash USB After:  %s\n' "$( (( FLASH_USB )) && echo "Yes (interactive USB-only picker)" || echo "No" )"
  printf '%b========================================================================%b\n\n' "$C" "$R"

  if (( ! ASSUME_YES )); then
    printf 'Start download and build now? [Y/n]: '
    read -r choice || exit 1
    if [[ "${choice,,}" == "n" || "${choice,,}" == "no" ]]; then
      log "Cancelled by user."
      exit 0
    fi
  fi

  case "$chosen_img_kind" in
    recovery|preview_raw)
      IMG="$(download_steamos_url "$chosen_img_val")"
      ;;
    local)
      IMG="$(extract_image_if_needed "$chosen_img_val")"
      ;;
    custom)
      if [[ "$chosen_img_val" =~ ^https?:// ]]; then
        IMG="$(download_steamos_url "$chosen_img_val")"
      else
        [[ -f "$chosen_img_val" ]] || die "File not found: $chosen_img_val"
        IMG="$(extract_image_if_needed "$chosen_img_val")"
      fi
      ;;
  esac
}

# -------------------------------------------- host tool check & Arch auto-install
# Verify every host binary needed across the wizard, downloads, extraction,
# loop/btrfs/overlay mounting, glibc scan, chroot build, and USB flashing.
# On Arch Linux / Arch-based systems (pacman available), missing packages are
# installed automatically unless --no-auto-install was passed.
ensure_host_tools() {
  # Format: "command:arch_package"
  local -a required_tools=(
    "pacman:pacman"
    "losetup:util-linux"
    "blkid:util-linux"
    "lsblk:util-linux"
    "findmnt:util-linux"
    "mount:util-linux"
    "umount:util-linux"
    "mountpoint:util-linux"
    "btrfs:btrfs-progs"
    "rsync:rsync"
    "curl:curl"
    "depmod:kmod"
    "modprobe:kmod"
    "zstd:zstd"
    "bzip2:bzip2"
    "tar:tar"
    "sed:sed"
    "awk:gawk"
    "grep:grep"
    "find:findutils"
    "python3:python"
    "readelf:binutils"
    "chroot:coreutils"
  )

  local -a missing_cmds=() missing_pkgs=()
  local -A seen_pkgs=()
  local entry cmd pkg
  for entry in "${required_tools[@]}"; do
    cmd="${entry%%:*}"
    pkg="${entry#*:}"
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing_cmds+=("$cmd")
      if [[ -z "${seen_pkgs[$pkg]:-}" ]]; then
        seen_pkgs["$pkg"]=1
        missing_pkgs+=("$pkg")
      fi
    fi
  done

  if (( ${#missing_cmds[@]} > 0 )); then
    warn "Missing required host tool(s): ${missing_cmds[*]}"

    if ! command -v pacman >/dev/null 2>&1; then
      die "Missing host tool(s): ${missing_cmds[*]}. This script requires Arch Linux (or an Arch-based distro with pacman). Needed packages: ${missing_pkgs[*]}"
    fi

    if (( ! AUTO_INSTALL_TOOLS )); then
      die "Missing host tool(s): ${missing_cmds[*]}. Auto-install disabled (--no-auto-install); install manually with: sudo pacman -S --needed ${missing_pkgs[*]}"
    fi

    if [[ ! -w /usr ]]; then
      warn "/usr is not writable (read-only rootfs, e.g. SteamOS with steamos-readonly enabled?)."
    fi

    log "Auto-installing missing Arch host package(s): ${missing_pkgs[*]}"
    local install_ok=0
    if compgen -G "/var/lib/pacman/sync/*.db" >/dev/null; then
      if pacman -S --needed --noconfirm "${missing_pkgs[@]}"; then
        install_ok=1
      else
        warn "pacman -S failed (local package database may be stale) — refreshing sync databases and retrying..."
        pacman -Sy --needed --noconfirm "${missing_pkgs[@]}" && install_ok=1 || true
      fi
    else
      log "Local pacman sync database not initialized — running pacman -Sy..."
      pacman -Sy --needed --noconfirm "${missing_pkgs[@]}" && install_ok=1 || true
    fi

    if (( ! install_ok )); then
      if command -v steamos-readonly >/dev/null 2>&1; then
        warn "Running on SteamOS? Try 'sudo steamos-readonly disable' before rerunning."
      fi
      die "Failed to auto-install required Arch host package(s): ${missing_pkgs[*]}. Install them manually with: sudo pacman -Syu --needed ${missing_pkgs[*]}"
    fi

    hash -r
    local -a still_missing=()
    for entry in "${required_tools[@]}"; do
      cmd="${entry%%:*}"
      command -v "$cmd" >/dev/null 2>&1 || still_missing+=("$cmd")
    done
    if (( ${#still_missing[@]} > 0 )); then
      die "Host tool(s) still missing after pacman install: ${still_missing[*]}"
    fi
    log "All required host tools are now installed and ready."
  fi

  # Best-effort load required kernel modules (minimal Arch installs may not
  # have loop, btrfs, or overlay loaded yet).
  [[ -e /dev/loop-control ]] || modprobe loop 2>/dev/null || true
  grep -qw btrfs /proc/filesystems 2>/dev/null || modprobe btrfs 2>/dev/null || true
  grep -qw overlay /proc/filesystems 2>/dev/null || modprobe overlay 2>/dev/null || true

  local -a missing_mods=()
  [[ -e /dev/loop-control ]] || missing_mods+=(loop)
  grep -qw btrfs /proc/filesystems 2>/dev/null || missing_mods+=(btrfs)
  grep -qw overlay /proc/filesystems 2>/dev/null || missing_mods+=(overlay)
  if (( ${#missing_mods[@]} > 0 )); then
    if [[ -d /usr/lib/modules && ! -d "/usr/lib/modules/$(uname -r)" ]]; then
      die "Required kernel module(s) unavailable (${missing_mods[*]}): your running kernel ($(uname -r)) was upgraded by pacman without a reboot. Reboot into the new kernel and rerun."
    else
      warn "Host kernel did not report support for: ${missing_mods[*]} (continuing — mounting the SteamOS image may fail if unsupported)."
    fi
  fi
}

# Check (and on Arch, auto-install) all required host tools upfront before
# starting the wizard or downloading multi-GB images.
ensure_host_tools

if (( INTERACTIVE )); then
  run_interactive_wizard
elif [[ -n "$DOWNLOAD_SPEC" ]]; then
  IMG="$(resolve_and_download_spec "$DOWNLOAD_SPEC")"
fi

[[ "$DRIVER_SPEC" == latest || "$DRIVER_SPEC" =~ ^[0-9]+(\.[0-9]+)*(-[0-9]+)?$ ]] \
  || die "--driver takes 'latest' or a version prefix like 580 / 580.105.08 / 580.105.08-4"
[[ "$STEAMOS_CHANNEL" =~ ^(stable|beta|preview|main)$ ]] \
  || die "--steamos-channel must be one of: stable, beta, preview, main"
[[ "$TARGET_ROOT_MIB" =~ ^(0|[1-9][0-9]*)$ ]] \
  || die "--target-root-mib takes a plain number of MiB with no leading zero, e.g. 8192, 10240, 12288"
(( TARGET_ROOT_MIB >= 5120 )) \
  || die "--target-root-mib must be at least 5120 (Valve's stock rootfs size) -- got $TARGET_ROOT_MIB"
if [[ -z "$IMG" ]]; then
  # No image given (non-interactive) — look for a single clean image next to the script.
  script_dir="$(dirname "$(realpath "$0")")"
  mapfile -t candidates < <(find "$script_dir" -maxdepth 1 \
    \( -name '*.img' -o -name '*.img.bz2' -o -name '*.img.zst' -o -name '*.img.zip' \) \
    ! -name '*-nvidia*.img*' | sort)
  case ${#candidates[@]} in
    0) die "No image given and no *.img found in $script_dir. Run with --interactive or --download latest, or pass <clean-oobe-repair.img>." ;;
    1) IMG="${candidates[0]}"; log "Auto-detected image: $IMG" ;;
    *) die "Multiple images in $script_dir — pass one explicitly or run with --interactive:$(printf '\n  %s' "${candidates[@]}")" ;;
  esac
fi
[[ -f "$IMG" ]] || die "Image not found: $IMG"
IMG="$(extract_image_if_needed "$IMG")"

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
if command -v udevadm >/dev/null 2>&1; then
  mkdir -p /run/udev/rules.d
  echo 'SUBSYSTEM=="block", KERNEL=="loop*", ENV{UDISKS_IGNORE}="1"' > "$UDEV_RULE"
  udevadm control --reload 2>/dev/null || true
fi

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

# Fail fast if the user requested the one-click USB installer on a non-repair image
# (instead of discovering it 15-20 minutes later after compiling the NVIDIA driver).
if [[ $ADD_INSTALLER -eq 1 && ! -f "$HOMEMNT/deck/tools/repair_device.sh" ]]; then
  if (( RAW_IMAGE_SELECTED )); then
    warn "No repair_device.sh in this pre-release image — switching to --no-installer (direct boot/flash image)."
    ADD_INSTALLER=0
  else
    die "No repair_device.sh in image home — this is not a SteamOS recovery/repair image. Use '--download stable' for the one-click USB SSD installer, or pass '--no-installer' for a direct-boot patched image."
  fi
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
  die "Not enough free space in the recovery image's rootfs (${AVAIL_MB} MB free) for the NVIDIA driver payload."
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

# Dynamic Boost (PR #22 by @owenqyzhang): mobile GPUs (laptops and mini PCs
# like ROG NUC) stay pinned at their base power limit without nvidia-powerd.
# On desktop GPUs (no Dynamic Boost), nvidia-powerd exits immediately with
# status 1 ("No matching GPU found"); the drop-in treats status 1 as a clean
# exit so desktop boots stay healthy (not systemd "degraded") without harming
# AC-only mini PCs that have no battery.
log "Enabling nvidia-powerd (Dynamic Boost, desktop-GPU-safe)"
mkdir -p "$MNT/etc/systemd/system/nvidia-powerd.service.d"
cat > "$MNT/etc/systemd/system/nvidia-powerd.service.d/10-desktop-safe.conf" <<'EOF'
# Added by steamos-nvidia-installer (integrates PR #22 with desktop-GPU safety)
[Service]
Type=simple
BusName=
SuccessExitStatus=1
Restart=no
EOF
chroot "$MNT" systemctl enable nvidia-powerd 2>/dev/null \
  || warn "Could not enable nvidia-powerd (non-fatal)"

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
mkdir -p "$NEWROOT/etc/systemd/system/nvidia-powerd.service.d"
cat > "$NEWROOT/etc/systemd/system/nvidia-powerd.service.d/10-desktop-safe.conf" <<'EOF'
# Added by steamos-nvidia repatch (integrates PR #22 with desktop-GPU safety)
[Service]
Type=simple
BusName=
SuccessExitStatus=1
Restart=no
EOF
chroot "$NEWROOT" systemctl enable nvidia-powerd 2>/dev/null || true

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
  # Kept as a plain file here; install-hooks.sh puts it over the update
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

  # Enlarge rootfs-A/B to 8 GiB (8192 MiB) by default — Valve's stock 5 GiB
  # often runs out of space on NVIDIA driver/OS updates. Pass --stock-rootfs
  # to leave PART_SIZE_ROOT at 5120 untouched. Both fresh-install sizing AND
  # the in-place "system" upgrade relocation helper (previously in separate
  # patch_grow_rootfs.sh + grow_rootfs.fn.sh files) are embedded inline so a
  # single-file download has 100% of all features.
  patch_grow_rootfs() {
    log "Patching repair_device.sh for ${TARGET_ROOT_MIB} MiB rootfs-A/B"
    sed -i -e "s|^PART_SIZE_ROOT=\"5120\"|PART_SIZE_ROOT=\"${TARGET_ROOT_MIB}\"|" "$TOOLS/repair_device.sh"
    grep -q "PART_SIZE_ROOT=\"${TARGET_ROOT_MIB}\"" "$TOOLS/repair_device.sh" || die "rootfs partition-size patch failed"

    # btrfs doesn't auto-grow into a larger block device after a raw dd clone
    # (the filesystem stays the source's original size) — grow it to fill
    # rootfs-A/B now that the partition itself is bigger.
    # mktemp -d -p /run rather than the bare (/tmp-default) form: this runs
    # between Valve's fsfreeze -f / and its matching unfreeze, and /run is a
    # tmpfs regardless of what /tmp happens to be mounted as on a given image.
    sed -i -e '/^imageroot()$/,/^}$/{s|^  cmd btrfs check "$newroot"$|&\n  local mnt; mnt="$(mktemp -d -p /run)"\n  cmd mount "$newroot" "$mnt"\n  cmd btrfs filesystem resize max "$mnt"\n  cmd umount "$mnt"\n  rmdir -- "$mnt"|}' \
      "$TOOLS/repair_device.sh"
    grep -q 'btrfs filesystem resize max' "$TOOLS/repair_device.sh" || die "rootfs grow patch failed"

    # Also offer the grow on a "system" repair (existing 5 GiB install,
    # games/home preserved) — physically relocates home's data forward with
    # per-chunk SHA-256 verification and resume state (prompts Grow now/Skip).
    cat > "$TOOLS/.grow_rootfs.fn" <<'GROW_ROOTFS_FN'
# Grow rootfs-A/B on an existing installation by physically relocating the
# home partition's data forward, then reclaiming the space it vacates.
# Runs from the live USB, before the OS is imaged, against the target
# disk's UNMOUNTED partitions only.
#
# Why a physical relocation at all: resize2fs only ever changes a
# filesystem's END — it never moves its START. So shrinking home and then
# just rewriting the partition table to say home "starts later" does NOT
# make that true; the real data stays exactly where it physically was, and
# the table would point at empty space while var-A/B/rootfs-B's new,
# bigger ranges silently overlap home's real (untouched) data. Growing
# rootfs-A/B safely therefore requires physically relocating home's data
# forward, byte for byte — the same thing GParted does internally for a
# "move" (not just "resize"). This does that:
#   1. benchmark a real read off this disk and use it to give the user an
#      actual time estimate before asking for confirmation
#   2. verify the current partition layout matches what the eventual table
#      rewrite assumes (rootfs-A/B, var-A/B, home contiguous, in that
#      order, 1MiB-aligned) — refuse before touching anything if not
#   3. shrink+fsck home (offline resize2fs, verified against its actual
#      minimum size so real files can't be truncated)
#   4. physically copy the shrunk range forward by the exact shift amount,
#      in chunks equal to that shift, HIGH-TO-LOW — the only order that's
#      memmove-safe on overlapping ranges without needing anything fancier
#      than dd
#   5. checksum every chunk immediately before/after moving it — abort
#      before ever touching the partition table on any mismatch
#   6. fsck the relocated filesystem at its new physical offset,
#      independent of the (still old, still correct) partition table
#   7. only now rewrite the partition table, read it back to confirm home
#      actually landed where the relocated data was written, then fsck
#      once more through the normal device path to confirm table and data
#      agree
_grow_root_slot()
{
  local slot_dev="$1" slot_mnt part_bytes fs_bytes
  slot_mnt="$(mktemp -d)"
  if ! cmd mount "$slot_dev" "$slot_mnt"; then
    ewarn "Could not mount $slot_dev to grow its filesystem -- skipping (best-effort enlargement, not worth aborting the repair over)"
    rmdir -- "$slot_mnt"
    return 0
  fi
  if ! cmd btrfs filesystem resize max "$slot_mnt"; then
    ewarn "btrfs resize failed on $slot_dev -- skipping (best-effort enlargement, not worth aborting the repair over)"
    cmd umount "$slot_mnt"
    rmdir -- "$slot_mnt"
    return 0
  fi
  part_bytes="$(blockdev --getsize64 "$slot_dev")"
  fs_bytes="$(df -B1 --output=size "$slot_mnt" | tail -1 | tr -d ' ')"
  if (( fs_bytes < part_bytes - 16777216 )); then
    ewarn "btrfs on $slot_dev is only ${fs_bytes} bytes after resize, but its partition is ${part_bytes} bytes -- the grow did not fully take effect (continuing anyway; retry from the running system with 'btrfs filesystem resize max /' once booted into this slot)"
  fi
  cmd umount "$slot_mnt"
  rmdir -- "$slot_mnt"
}

_assert_relocation_layout()
{
  local ss="$1" cur_root_mib="$2" target_mib="$3" var_mib="$4" home_start_mib="$5" shift_mib="$6"
  (( ss > 0 && 1048576 % ss == 0 )) \
    || die "Disk sector size ($ss) does not evenly divide 1MiB -- refusing to verify partition layout"
  local mib_sectors=$(( 1048576 / ss ))

  local -a partnums=("$FS_ROOT_A" "$FS_ROOT_B" "$FS_VAR_A" "$FS_VAR_B" "$FS_HOME")
  local -a expect_mib=("$cur_root_mib" "$cur_root_mib" "$var_mib" "$var_mib")
  local idx=0 partnum info first last start_mib end_mib prev_end_mib="" root_a_start_mib="" home_start_mib_read=""
  for partnum in "${partnums[@]}"; do
    info="$(sgdisk -i "$partnum" "$DISK")"
    first="$(awk '/^First sector:/{print $3}' <<<"$info")"
    last="$(awk '/^Last sector:/{print $3}' <<<"$info")"
    [[ "$first" =~ ^[0-9]+$ && "$last" =~ ^[0-9]+$ ]] \
      || die "Could not read partition $partnum's sectors -- refusing to grow rootfs (unexpected disk layout)"
    (( first % mib_sectors == 0 )) \
      || die "Partition $partnum does not start on a 1MiB boundary -- refusing to grow rootfs (unexpected disk layout)"
    start_mib=$(( first / mib_sectors ))
    if (( idx == 0 )); then
      root_a_start_mib=$start_mib
    else
      (( start_mib == prev_end_mib )) \
        || die "Partition $partnum does not immediately follow the previous partition (expected rootfs-A, rootfs-B, var-A, var-B, home contiguous in that order) -- refusing to grow rootfs (unexpected disk layout)"
    fi
    if (( idx == 4 )); then
      home_start_mib_read=$start_mib
    else
      (( (last + 1) % mib_sectors == 0 )) \
        || die "Partition $partnum does not end on a 1MiB boundary -- refusing to grow rootfs (unexpected disk layout)"
      end_mib=$(( (last + 1) / mib_sectors ))
      (( end_mib - start_mib == expect_mib[idx] )) \
        || die "Partition $partnum is $(( end_mib - start_mib ))MiB, expected ${expect_mib[idx]}MiB -- refusing to grow rootfs (unexpected disk layout)"
      prev_end_mib=$end_mib
    fi
    (( ++idx ))
  done

  (( home_start_mib_read == home_start_mib )) \
    || die "Current home start (${home_start_mib_read}MiB) does not match what was read earlier (${home_start_mib}MiB) -- refusing to grow rootfs (disk changed mid-run?)"

  local expected_new_home_start_mib=$(( root_a_start_mib + 2 * target_mib + 2 * var_mib ))
  (( expected_new_home_start_mib == home_start_mib + shift_mib )) \
    || die "Post-resize home offset would be ${expected_new_home_start_mib}MiB, but the relocated data is being placed at $(( home_start_mib + shift_mib ))MiB -- refusing to rewrite the partition table (unexpected disk layout)"
}

_resume_state_file()
{
  local self_dir
  self_dir="$(dirname "$(readlink -f "$0")")"
  echo "$self_dir/.grow_rootfs.resume"
}

_resume_state_read()
{
  local disk_guid="$1" home_start_mib="$2" shift_mib="$3" n_chunks="$4"
  local f; f="$(_resume_state_file)"
  [[ -f "$f" ]] || return 0

  local DISK_GUID="" HOME_START_MIB="" SHIFT_MIB="" N_CHUNKS="" NEXT_I=""
  # shellcheck disable=SC1090
  source "$f"

  if [[ "$DISK_GUID" != "$disk_guid" || "$HOME_START_MIB" != "$home_start_mib" \
        || "$SHIFT_MIB" != "$shift_mib" || "$N_CHUNKS" != "$n_chunks" ]]; then
    die "Found a rootfs-grow resume record ($f) that doesn't match this disk/geometry -- refusing to guess (recorded: disk ${DISK_GUID:-?}, home_start ${HOME_START_MIB:-?}MiB, shift ${SHIFT_MIB:-?}MiB, chunks ${N_CHUNKS:-?}; current: disk $disk_guid, home_start ${home_start_mib}MiB, shift ${shift_mib}MiB, chunks $n_chunks). Remove it manually only if you are certain no relocation from a previous run is in progress on this disk."
  fi
  [[ "$NEXT_I" =~ ^-?[0-9]+$ ]] \
    || die "Resume record $f has a corrupt NEXT_I value -- refusing to guess. Remove it manually only if certain no relocation is in progress on this disk."
  echo "$NEXT_I"
}

_resume_state_write()
{
  local disk_guid="$1" home_start_mib="$2" shift_mib="$3" n_chunks="$4" next_i="$5"
  local f; f="$(_resume_state_file)"
  {
    printf 'DISK_GUID=%q\n' "$disk_guid"
    printf 'HOME_START_MIB=%q\n' "$home_start_mib"
    printf 'SHIFT_MIB=%q\n' "$shift_mib"
    printf 'N_CHUNKS=%q\n' "$n_chunks"
    printf 'NEXT_I=%q\n' "$next_i"
  } > "$f.tmp"
  sync -- "$f.tmp" 2>/dev/null || sync
  mv -f "$f.tmp" "$f"
  sync -- "$(dirname "$f")" 2>/dev/null || sync
}

_resume_state_clear()
{
  local f; f="$(_resume_state_file)"
  rm -f -- "$f" "$f.tmp"
}

maybe_grow_rootfs()
{
  local target_mib=8192
  local var_mib="$PART_SIZE_VAR"
  local root_a root_b home_dev cur_root_mib delta_mib shift_mib
  root_a="$(diskpart "$FS_ROOT_A")"
  root_b="$(diskpart "$FS_ROOT_B")"
  home_dev="$(diskpart "$FS_HOME")"

  local slot_dev
  for slot_dev in "$root_a" "$root_b"; do
    _grow_root_slot "$slot_dev"
  done

  cur_root_mib=$(( $(blockdev --getsize64 "$root_a") / 1048576 ))
  if (( cur_root_mib >= target_mib )); then
    _resume_state_clear
    return 0
  fi
  delta_mib=$(( target_mib - cur_root_mib ))
  shift_mib=$(( delta_mib * 2 ))

  local disk_sector_size home_start_sector home_start_mib home_part_mib new_home_mib
  disk_sector_size="$(blockdev --getss "$DISK")"
  home_start_sector="$(sgdisk -i "$FS_HOME" "$DISK" | awk '/^First sector:/{print $3}')"
  [[ -n "$home_start_sector" ]] || die "Could not read home partition's current start sector -- aborting resize for safety"
  home_start_mib=$(( home_start_sector * disk_sector_size / 1048576 ))
  home_part_mib=$(( $(blockdev --getsize64 "$home_dev") / 1048576 ))
  new_home_mib=$(( home_part_mib - shift_mib ))

  local chunk_mib=$shift_mib n_chunks
  n_chunks=$(( (new_home_mib + chunk_mib - 1) / chunk_mib ))

  local disk_guid
  disk_guid="$(sgdisk -p "$DISK" | awk '/^Disk identifier/{print $4}')"
  [[ -n "$disk_guid" ]] || die "Could not read this disk's GUID -- aborting resize for safety"

  _assert_relocation_layout "$disk_sector_size" "$cur_root_mib" "$target_mib" "$var_mib" "$home_start_mib" "$shift_mib"

  local resume_i=""
  resume_i="$(_resume_state_read "$disk_guid" "$home_start_mib" "$shift_mib" "$n_chunks")" \
    || die "Aborting: rootfs-grow resume record check failed (see message above) -- a die() inside a command substitution only kills that subshell, so this second die is what actually stops the run."

  local start_i
  if [[ -n "$resume_i" ]]; then
    start_i=$resume_i
    if (( start_i >= 0 )); then
      estat "Resuming an interrupted rootfs grow at chunk $(( n_chunks - start_i ))/$n_chunks"
    else
      estat "Resuming an interrupted rootfs grow (data copy already completed; verifying before committing the partition table)"
    fi
  else
    local bench_mib=512 bench_start bench_end bench_secs read_mib_s eta_secs eta_txt
    (( bench_mib > new_home_mib )) && bench_mib=$new_home_mib
    (( bench_mib < 8 )) && bench_mib=8
    bench_start="$(date +%s.%N)"
    dd if="$DISK" bs=1M skip="$home_start_mib" count="$bench_mib" of=/dev/null status=none 2>/dev/null
    bench_end="$(date +%s.%N)"
    bench_secs="$(awk -v a="$bench_start" -v b="$bench_end" 'BEGIN{d=b-a; if (d<0.05) d=0.05; print d}')"
    read_mib_s="$(awk -v m="$bench_mib" -v s="$bench_secs" 'BEGIN{printf "%.0f", m/s}')"
    (( read_mib_s > 0 )) || read_mib_s=50
    eta_secs=$(( new_home_mib * 4 / read_mib_s ))
    eta_txt="$(awk -v s="$eta_secs" 'BEGIN{ if (s<90) printf "~%d seconds", s; else printf "~%d minutes", int((s+30)/60) }')"

    if ! zenity --title "Enlarge system partitions?" --question --no-wrap --ok-label "Grow now" --cancel-label "Skip" --text "Your SteamOS system partitions are ${cur_root_mib}MiB (Valve's stock size).\nThis is often too small for NVIDIA driver updates (\"No space left on device\").\n\nThis repair can grow them to ${target_mib}MiB each by physically relocating ${new_home_mib}MiB of your home partition's data. This copies and checksum-verifies real data.\n\nEstimated time: ${eta_txt} (measured against this disk just now -- actual time may vary). Nothing else changes unless every chunk verifies correctly.\n\nChoose \"Grow now\" to do this, or \"Skip\" to repair with the current sizes."; then
      ewarn "Skipping partition resize; repairing with existing partition sizes."
      return 0
    fi

    estat "Verifying home partition location before any changes"
    cmd blkid -o value -s TYPE "$home_dev" | grep -qx ext4 || die "home partition is not ext4 where expected -- aborting resize for safety"

    estat "Checking home partition before resize"
    cmd e2fsck -f -y "$home_dev" || die "home partition failed fsck -- aborting resize for safety"

    local block_size min_blocks min_mib
    block_size="$(dumpe2fs -h "$home_dev" 2>/dev/null | awk -F: '/Block size/{gsub(/ /,"",$2); print $2}')"
    [[ "$block_size" =~ ^[0-9]+$ ]] \
      || die "Could not determine home's block size (unexpected dumpe2fs -h output) -- aborting resize for safety"
    min_blocks="$(resize2fs -P "$home_dev" 2>&1 | tail -1 | grep -oE '[0-9]+$' || true)"
    [[ "$min_blocks" =~ ^[0-9]+$ ]] \
      || die "Could not determine home's minimum resize2fs size (unexpected resize2fs -P output) -- aborting resize for safety"
    min_mib=$(( min_blocks * block_size / 1048576 ))
    if (( new_home_mib < min_mib + 2048 )); then
      eerr "Not enough free space on home to grow system partitions safely -- skipping resize."
      return 0
    fi

    estat "Shrinking home filesystem to make room (${new_home_mib}MiB)"
    cmd resize2fs "$home_dev" "${new_home_mib}M" || die "home filesystem resize failed -- aborting"
    cmd e2fsck -f -y "$home_dev" || die "home partition failed fsck after shrink -- aborting"

    start_i=$(( n_chunks - 1 ))
  fi

  _resume_state_write "$disk_guid" "$home_start_mib" "$shift_mib" "$n_chunks" "$start_i"

  estat "Relocating home data ${shift_mib}MiB forward (copies ${new_home_mib}MiB, this takes a while)"
  local i this_start this_size src_off dst_off src_sum dst_sum
  for (( i = start_i; i >= 0; i-- )); do
    this_start=$(( i * chunk_mib ))
    this_size=$(( new_home_mib - this_start )); (( this_size > chunk_mib )) && this_size=$chunk_mib
    src_off=$(( home_start_mib + this_start ))
    dst_off=$(( home_start_mib + shift_mib + this_start ))
    estat "  relocating chunk $(( n_chunks - i ))/$n_chunks (${this_size}MiB)"
    src_sum="$(dd if="$DISK" bs=1M skip="$src_off" count="$this_size" status=none | sha256sum | awk '{print $1}')"
    cmd dd if="$DISK" of="$DISK" bs=1M skip="$src_off" seek="$dst_off" count="$this_size" conv=notrunc,fsync status=none \
      || die "Data relocation failed on chunk $(( n_chunks - i ))/$n_chunks -- aborting before touching the partition table. Re-run this repair to resume safely from this chunk (nothing before it will be redone; do NOT retry by any other means, a blind top-of-loop retry is not safe past the first chunk)."
    dst_sum="$(dd if="$DISK" bs=1M skip="$dst_off" count="$this_size" status=none | sha256sum | awk '{print $1}')"
    [[ "$src_sum" == "$dst_sum" ]] \
      || die "Checksum mismatch after relocating chunk $(( n_chunks - i ))/$n_chunks -- aborting before touching the partition table. Re-run this repair to resume safely from this chunk (nothing before it will be redone; do NOT retry by any other means, a blind top-of-loop retry is not safe past the first chunk)."
    _resume_state_write "$disk_guid" "$home_start_mib" "$shift_mib" "$n_chunks" "$(( i - 1 ))"
  done

  estat "Verifying relocated home filesystem before committing the new partition table"
  local new_home_ld relocated_ok=1
  new_home_ld="$(losetup -f --show --read-only --offset $(( (home_start_mib + shift_mib) * 1048576 )) --sizelimit $(( new_home_mib * 1048576 )) "$DISK")" \
    || die "Could not set up a loop device to verify the relocated home filesystem -- aborting before touching the partition table (the relocated data itself is unaffected; re-run this repair to retry)"
  blkid -o value -s TYPE "$new_home_ld" | grep -qx ext4 || relocated_ok=0
  e2fsck -f -n "$new_home_ld" >/dev/null 2>&1 || relocated_ok=0
  cmd losetup -d "$new_home_ld"
  [[ $relocated_ok = 1 ]] || die "Relocated home filesystem failed verification -- refusing to rewrite the partition table (the relocated data itself is unaffected; investigate before re-running)"

  estat "Rewriting partition table: growing rootfs-A/B, repositioning var-A/B and home to match the relocated data"
  cmd sgdisk --delete=$FS_ROOT_A --delete=$FS_ROOT_B --delete=$FS_VAR_A --delete=$FS_VAR_B --delete=$FS_HOME "$DISK"
  cmd sgdisk --new=$FS_ROOT_A:0:+${target_mib}MiB --typecode=$FS_ROOT_A:4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709 --change-name=$FS_ROOT_A:rootfs-A --new=$FS_ROOT_B:0:+${target_mib}MiB --typecode=$FS_ROOT_B:4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709 --change-name=$FS_ROOT_B:rootfs-B --new=$FS_VAR_A:0:+${var_mib}MiB --typecode=$FS_VAR_A:4D21B016-B534-45C2-A9FB-5C16E091FD2D --change-name=$FS_VAR_A:var-A --new=$FS_VAR_B:0:+${var_mib}MiB --typecode=$FS_VAR_B:4D21B016-B534-45C2-A9FB-5C16E091FD2D --change-name=$FS_VAR_B:var-B --new=$FS_HOME:0:0 --typecode=$FS_HOME:933AC7E1-2EB4-4F13-B844-0E14E2AEF915 --change-name=$FS_HOME:home "$DISK"
  cmd partprobe "$DISK" || cmd blockdev --rereadpt "$DISK"

  estat "Confirming the kernel picked up the rewritten table"
  (( $(blockdev --getsize64 "$root_a") == target_mib * 1048576 )) \
    || die "Kernel still reports the old partition size after partprobe -- refusing to continue (reboot and re-run this repair)"

  estat "Confirming the rewritten table landed where expected"
  local new_home_start_sector new_home_start_mib
  new_home_start_sector="$(sgdisk -i "$FS_HOME" "$DISK" | awk '/^First sector:/{print $3}')"
  [[ "$new_home_start_sector" =~ ^[0-9]+$ ]] \
    || die "Could not read home partition's start sector after the table rewrite -- system is in an inconsistent state, do not proceed, seek manual recovery"
  new_home_start_mib=$(( new_home_start_sector * disk_sector_size / 1048576 ))
  (( new_home_start_mib == home_start_mib + shift_mib )) \
    || die "Home now starts at ${new_home_start_mib}MiB, expected $(( home_start_mib + shift_mib ))MiB -- the rewritten table does not match where the relocated data actually is; system is in an inconsistent state, do not proceed, seek manual recovery"

  _resume_state_clear

  estat "Final verification of home through the updated partition table"
  cmd e2fsck -f -y "$home_dev" || die "home failed final verification after the partition table update -- system is in an inconsistent state, do not proceed, seek manual recovery"

  estat "Growing home filesystem to fill its (still large) partition"
  cmd resize2fs "$home_dev"
}
GROW_ROOTFS_FN

    sed -i -e "s|^  local target_mib=8192\$|  local target_mib=${TARGET_ROOT_MIB}|" "$TOOLS/.grow_rootfs.fn"
    grep -q "local target_mib=${TARGET_ROOT_MIB}\$" "$TOOLS/.grow_rootfs.fn" || die "rootfs grow target-size patch failed"
    sed -i '/^  rmdir -- "$mnt"$/,/^}$/{
/^}$/r '"$TOOLS"'/.grow_rootfs.fn
}' "$TOOLS/repair_device.sh"
    rm -f "$TOOLS/.grow_rootfs.fn"
    grep -q '^maybe_grow_rootfs()$' "$TOOLS/repair_device.sh" || die "rootfs grow-function patch failed"

    sed -i 's|^    verifypart "$(diskpart $FS_HOME)" ext4 home$|&\n  if [[ $writeOS = 1 ]]; then\n    maybe_grow_rootfs\n  fi|' \
      "$TOOLS/repair_device.sh"
    grep -q 'maybe_grow_rootfs$' "$TOOLS/repair_device.sh" || die "rootfs grow call-site patch failed"
  }

  if (( GROW_ROOTFS )); then
    patch_grow_rootfs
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

# ------------------------------------------------ SteamOS update channel
if [[ "$STEAMOS_CHANNEL" != "stable" ]]; then
  if [[ "$UPDATE_MODE" != "selfheal" ]]; then
    warn "--steamos-channel $STEAMOS_CHANNEL requested with UPDATE_MODE=$UPDATE_MODE (without self-healing updates, switching channels can remove the NVIDIA driver!)"
  fi
  log "Pre-configuring SteamOS OS update channel: $STEAMOS_CHANNEL (applied once on first boot of installed SSD)"
  mkdir -p "$MNT/usr/lib/steamos-nvidia"
  cat > "$MNT/usr/lib/steamos-nvidia/apply-channel.sh" <<CHEOF
#!/bin/bash
# One-shot first-boot hook installed by steamos-nvidia-installer.
# Switches the installed SteamOS system's OS update channel to "$STEAMOS_CHANNEL".
set -euo pipefail
STAMP=/var/lib/steamos-nvidia-channel-applied
LOG=/var/log/steamos-nvidia-channel.log
CHANNEL="$STEAMOS_CHANNEL"

# Never switch channel while booted from the live recovery USB itself.
[[ -f /home/deck/tools/repair_device.sh ]] && exit 0
[[ -f "\$STAMP" ]] && exit 0

{
  echo "\$(date -Is) [channel] Configuring SteamOS OS update channel: \$CHANNEL"
  if command -v atomupd-manager >/dev/null 2>&1; then
    atomupd-manager switch-branch "\$CHANNEL"
  elif command -v steamos-select-branch >/dev/null 2>&1; then
    steamos-select-branch "\$CHANNEL"
  else
    echo "\$(date -Is) [channel] Neither atomupd-manager nor steamos-select-branch found"
    exit 1
  fi
  mkdir -p "\$(dirname "\$STAMP")"
  printf '%s\n' "\$CHANNEL" > "\$STAMP"
  echo "\$(date -Is) [channel] Channel switched to \$CHANNEL successfully"
} >> "\$LOG" 2>&1
CHEOF
  chmod 755 "$MNT/usr/lib/steamos-nvidia/apply-channel.sh"

  cat > "$MNT/etc/systemd/system/steamos-nvidia-channel.service" <<'UNITEOF'
[Unit]
Description=steamos-nvidia: apply pre-configured SteamOS update channel once
After=network-online.target atomupd.service
Wants=network-online.target
ConditionPathExists=!/var/lib/steamos-nvidia-channel-applied

[Service]
Type=oneshot
ExecStart=/usr/lib/steamos-nvidia/apply-channel.sh

[Install]
WantedBy=multi-user.target
UNITEOF
  mkdir -p "$MNT/etc/systemd/system/multi-user.target.wants"
  ln -sfn "../steamos-nvidia-channel.service" \
    "$MNT/etc/systemd/system/multi-user.target.wants/steamos-nvidia-channel.service"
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
$( [[ "$STEAMOS_CHANNEL" != "stable" ]] && echo "  Channel: Pre-configured for SteamOS '$STEAMOS_CHANNEL' (applied on first boot of installed SSD)." )
$( [[ $ADD_INSTALLER -eq 1 ]] && echo "  Install: boot the USB → double-click \"Install SteamOS (NVIDIA) to
           Hard Drive\" → pick disk → machine powers off → remove USB, boot." )

  Flash:   sudo dd if="$OUT" of=/dev/sdX bs=4M status=progress conv=fsync
  Needs:   UEFI + Secure Boot off; RTX 20xx or newer (nvidia-open = Turing+).
  Cache:   $WORKDIR (speeds up reruns; safe to delete)
EOF

# ------------------------------------------------- optional USB flashing
flash_output_to_usb() {
  local img_file="$1"
  local host_src host_disk
  host_src="$(findmnt -no SOURCE / 2>/dev/null | head -1 || true)"
  host_src="${host_src%%\[*}"
  host_disk=""
  if [[ -b "$host_src" ]]; then
    local cur="$host_src" par
    while par="$(lsblk -ndo PKNAME "$cur" 2>/dev/null | head -1)" && [[ -n "$par" ]]; do
      cur="/dev/$par"
    done
    host_disk="$(basename "$cur")"
  fi

  local -a usb_devs=() usb_lines=()
  mapfile -t usb_lines < <(python3 - "$host_disk" <<'PY' 2>/dev/null || true
import json, subprocess, sys

host_disk = sys.argv[1]
raw = subprocess.check_output(
    ["lsblk", "-J", "-b", "-o", "NAME,SIZE,MODEL,VENDOR,SERIAL,TRAN,RM,TYPE,FSTYPE,LABEL,MOUNTPOINT"],
    text=True
)
data = json.loads(raw)

def fmt_size(b):
    b = int(b or 0)
    if b <= 0: return "?"
    bin_s = f"{b/1099511627776:.2f} TiB" if b >= 1099511627776 else f"{b/1073741824:.1f} GiB"
    dec_s = f"{b/1000000000000:.1f} TB" if b >= 1000000000000 else f"{b/1000000000:.0f} GB"
    return f"{dec_s} ({bin_s})"

for d in data.get("blockdevices", []):
    if d.get("type") != "disk":
        continue
    name = d.get("name") or ""
    if not name or name == host_disk:
        continue
    tran = (d.get("tran") or "").lower()
    rm = str(d.get("rm") or "").lower() in ("1", "true")
    if tran != "usb" and not rm:
        continue
    vendor = (d.get("vendor") or "").strip()
    model = (d.get("model") or "").strip()
    full_model = model if (not vendor or model.lower().startswith(vendor.lower())) else f"{vendor} {model}"
    serial = (d.get("serial") or "N/A").strip() or "N/A"
    parts = []
    for c in d.get("children", []) or []:
        lbl = f'"{c["label"]}"' if c.get("label") else ""
        fs = c.get("fstype") or "part"
        mnt = f" [MOUNTED:{c['mountpoint']}]" if c.get("mountpoint") else ""
        parts.append(f"{c.get('name','')}:{fs}{(' ' + lbl) if lbl else ''}{mnt}")
    part_str = ", ".join(parts) if parts else "Empty / Unpartitioned"
    print(f"/dev/{name}\t{fmt_size(d.get('size', 0))}\t{full_model or 'Unknown USB'}\t{serial}\t{part_str}")
PY
  )

  printf '\n'
  log "USB Flasher (only removable / USB drives are shown — internal SSDs are protected)"
  if (( ${#usb_lines[@]} == 0 )); then
    warn "No removable USB drives detected. Plug in a 16 GB+ USB stick and flash manually with:"
    printf '  sudo dd if=%q of=/dev/sdX bs=4M status=progress conv=fsync\n' "$img_file"
    return 0
  fi

  printf '\n  %-3s %-12s %-19s %-26s %-18s %s\n' "#" "Device" "Size" "Model" "Serial" "Current Partitions"
  printf '  %-3s %-12s %-19s %-26s %-18s %s\n' "---" "------------" "-------------------" "--------------------------" "------------------" "-------------------------"
  local idx=0 line dev sz mdl ser pts
  for line in "${usb_lines[@]}"; do
    IFS=$'\t' read -r dev sz mdl ser pts <<< "$line"
    (( ++idx ))
    usb_devs+=("$dev")
    printf '  %-3d %-12s %-19s %-26.26s %-18.18s %s\n' "$idx" "$dev" "$sz" "$mdl" "$ser" "$pts"
  done

  local choice="" target_dev="" confirm=""
  printf '\nEnter USB drive number [1-%d] to flash, or press Enter to skip: ' "$idx"
  read -r choice || return 0
  [[ -n "$choice" ]] || { log "Skipping USB flash."; return 0; }
  if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > idx )); then
    warn "Invalid selection — skipping USB flash."
    return 0
  fi

  target_dev="${usb_devs[$((choice - 1))]}"
  IFS=$'\t' read -r dev sz mdl ser pts <<< "${usb_lines[$((choice - 1))]}"
  printf '\n  Target USB:  %s — %s — %s — S/N: %s\n' "$dev" "$mdl" "$sz" "$ser"
  printf '  Partitions:  %s\n' "$pts"
  printf '  WARNING: EVERYTHING ON %s WILL BE PERMANENTLY ERASED!\n' "$target_dev"
  printf '  Type the device name (%s) to start flashing, or Enter to cancel: ' "$(basename "$target_dev")"
  read -r confirm || return 0
  if [[ "$confirm" != "$(basename "$target_dev")" ]]; then
    log "USB flash cancelled."
    return 0
  fi

  log "Unmounting any mounted partitions on $target_dev"
  findmnt -rn -o TARGET,SOURCE | awk -v d="$target_dev" '$2 ~ "^"d {print $1}' \
    | tac | while read -r mp; do umount "$mp" 2>/dev/null || true; done

  log "Flashing $(basename "$img_file") → $target_dev (do NOT unplug)..."
  dd if="$img_file" of="$target_dev" bs=4M status=progress conv=fsync
  sync
  log "USB stick $target_dev is ready! You can safely unplug it and boot your target PC."
}

if (( FLASH_USB )) && [[ -t 0 && -t 1 ]]; then
  flash_output_to_usb "$OUT"
fi
