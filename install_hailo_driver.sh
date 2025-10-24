#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   sudo ./hailo_align_installer.sh [TARGET_VERSION] [DEB_DIR]
# Examples:
#   sudo ./hailo_align_installer.sh
#   sudo ./hailo_align_installer.sh 4.21.0 /path/to/debs
#
# This script aligns Hailo driver/library versions on Ubuntu using local .debs.
# It supports file names like:
#   hailort_4.21.0_amd64.deb
#   hailort_4.23.0_amd64.deb
#   hailort-pcie-driver_4.21.0_all.deb
#   hailort-pcie-driver_4.23.0_all.deb
#
# Notes:
# - For PCIe devices; for USB, change package names accordingly (hailort-usb-driver_*).
# - Rebuilds/cleans DKMS and residuals to avoid 76 (HAILO_INVALID_DRIVER_VERSION).

TARGET_VERSION="${1:-4.21.0}"
DEB_DIR="${2:-.}"

info() { printf "\033[1;34m[INFO]\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m[WARN]\033[0m %s\n" "$*"; }
err()  { printf "\033[1;31m[ERROR]\033[0m %s\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

require_root() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    err "Please run as root. Try: sudo $0 [TARGET_VERSION] [DEB_DIR]"
    exit 1
  fi
}

detect_versions() {
  local drv lib
  drv="$(modinfo hailo_pcie 2>/dev/null | awk '/^version[[:space:]]*:/ {print $2; exit}')"
  lib="$(dpkg-query -W -f='${Version}\n' hailort 2>/dev/null | head -n1 | cut -d- -f1)"
  echo "driver=${drv:-none} library=${lib:-none}"
}

stop_users() {
  # Best-effort: nothing intrusive, user can stop services if needed.
  if lsmod | grep -q '^hailo_pcie'; then
    info "Attempting to unload hailo_pcie module..."
    rmmod hailo_pcie || true
  fi
}

dkms_remove_all() {
  if ! command -v dkms >/dev/null 2>&1; then
    return
  fi
  mapfile -t lines < <(dkms status 2>/dev/null | grep -Ei '^(hailo-?pcie|hailort-?pcie)')
  for l in "${lines[@]:-}"; do
    # format: <name>, <ver>, <kernel>, <arch>: installed
    local name ver
    name="$(awk -F',' '{print $1}' <<<"$l" | awk '{print $1}')"
    ver="$(awk -F',' '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2}' <<<"$l")"
    if [[ -n "$name" && -n "$ver" ]]; then
      info "Removing DKMS ${name}/${ver} ..."
      dkms remove "${name}/${ver}" --all || true
    fi
  done
}

purge_packages() {
  info "Purging installed Hailo packages (if present)..."
  # include both hailort/hailo prefixes to be safe across packaging variants
  mapfile -t pkgs < <(dpkg -l | awk '/^ii/ && $2 ~ /^(hailo|hailort)/ {print $2}')
  if (( ${#pkgs[@]} > 0 )); then
    apt remove --purge -y "${pkgs[@]}" || true
  else
    warn "No hailo*/hailort* packages found via dpkg."
  fi
}

clean_residuals() {
  info "Cleaning residual files..."
  rm -rf /opt/hailo* /usr/share/hailo* /usr/lib/hailo* /usr/local/lib/hailo* || true
  rm -rf "/lib/modules/$(uname -r)/extra/hailo"* || true
  rm -f /dev/hailo* || true

  info "Refreshing module deps and initramfs..."
  depmod -a || true
  update-initramfs -u || true

  info "Autoremoving unused dependencies..."
  apt autoremove -y || true
  apt clean || true
}

install_from_dir() {
  local dir="$1"
  [[ -d "$dir" ]] || die "Directory not found: $dir"

  shopt -s nullglob
  # Exact patterns based on user's filenames:
  local hailort_deb=( "$dir"/hailort_"$TARGET_VERSION"_amd64.deb )
  local pcie_deb=( "$dir"/hailort-pcie-driver_"$TARGET_VERSION"_all.deb )

  # Optional USB variant (if user is on USB device)
  local usb_deb=( "$dir"/hailort-usb-driver_"$TARGET_VERSION"_all.deb )

  if [[ ${#hailort_deb[@]} -eq 0 ]]; then
    die "Missing hailort_${TARGET_VERSION}_amd64.deb in $dir"
  fi

  if [[ ${#pcie_deb[@]} -gt 0 ]]; then
    info "Installing (PCIe): ${hailort_deb[0]}  ${pcie_deb[0]}"
    dpkg -i "${hailort_deb[0]}" "${pcie_deb[0]}" || (apt -f install -y && dpkg -i "${hailort_deb[0]}" "${pcie_deb[0]}")
    modprobe hailo_pcie || true
  elif [[ ${#usb_deb[@]} -gt 0 ]]; then
    info "Installing (USB): ${hailort_deb[0]}  ${usb_deb[0]}"
    dpkg -i "${hailort_deb[0]}" "${usb_deb[0]}" || (apt -f install -y && dpkg -i "${hailort_deb[0]}" "${usb_deb[0]}")
  else
    die "Neither hailort-pcie-driver_${TARGET_VERSION}_all.deb nor hailort-usb-driver_${TARGET_VERSION}_all.deb found in $dir"
  fi
}

verify_alignment() {
  info "Verifying versions with hailortcli..."
  if ! command -v hailortcli >/dev/null 2>&1; then
    die "hailortcli not found after install."
  fi

  local out
  if ! out="$(hailortcli fw-control identify 2>&1)"; then
    echo "$out"
    die "hailortcli returned an error. See above."
  fi

  echo "$out"
  local drv lib
  drv="$(grep -oE 'Driver version \([0-9]+\.[0-9]+\.[0-9]+\)' <<<"$out" | sed -E 's/.*\((.*)\).*/\1/' | head -n1 || true)"
  lib="$(grep -oE 'Library version \([0-9]+\.[0-9]+\.[0-9]+\)' <<<"$out" | sed -E 's/.*\((.*)\).*/\1/' | head -n1 || true)"

  if [[ "$drv" == "$TARGET_VERSION" && "$lib" == "$TARGET_VERSION" ]]; then
    info "Alignment OK: driver=$drv library=$lib"
  else
    warn "Expected $TARGET_VERSION but got driver=$drv library=$lib"
    die "Version mismatch persists."
  fi

  if [[ -e /dev/hailo0 ]]; then
    info "/dev/hailo0 is present."
  else
    warn "/dev/hailo0 not found; if using USB, this can be normal. For PCIe, try: modprobe hailo_pcie"
  fi
}

main() {
  require_root
  info "Target version: $TARGET_VERSION"
  info "Current versions: $(detect_versions)"

  stop_users
  dkms_remove_all
  purge_packages
  clean_residuals

  info "Installing HailoRT $TARGET_VERSION from: $DEB_DIR"
  install_from_dir "$DEB_DIR"

  info "Re-detect after install: $(detect_versions)"

  verify_alignment

  cat <<'EOS'

Next steps:
  1) Restart Frigate:   docker compose restart frigate
  2) Tail logs:         docker logs -f frigate
  3) If kernel was recently updated, re-run this script after reboot to rebuild the module.

Tip: You can switch TARGET_VERSION to 4.23.0 (with matching .debs) if you later move to a Frigate build that uses HailoRT 4.23.
EOS
}

main "$@"
