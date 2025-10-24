#!/usr/bin/env bash
# check_hailo_status_v2.sh
set -euo pipefail

# -------- colors (disable if not a tty) --------
if [[ -t 1 ]] && command -v tput >/dev/null 2>&1; then
  nc=$(tput sgr0 || true)
  green=$(tput setaf 2 || true); red=$(tput setaf 1 || true); yellow=$(tput setaf 3 || true); blue=$(tput setaf 4 || true)
else
  nc=""; green=""; red=""; yellow=""; blue=""
fi

ok()   { printf "%s[OK]%s   %s\n"   "$green" "$nc" "$*"; }
warn() { printf "%s[WARN]%s %s\n"  "$yellow" "$nc" "$*"; }
err()  { printf "%s[FAIL]%s %s\n"  "$red" "$nc" "$*"; }
info() { printf "%s[INFO]%s %s\n"  "$blue" "$nc" "$*"; }

# -------- 1) /dev nodes on host --------
info "Checking Hailo device nodes (host)..."
if compgen -G "/dev/hailo*" > /dev/null; then
  ls -l /dev/hailo* || true
  ok "/dev/hailo* present on host"
else
  warn "No /dev/hailo* on host"
fi

# -------- 2) kernel module & versions (host) --------
info "Checking kernel module & versions (host)..."
mod_loaded=$(lsmod | awk '$1 ~ /^hailo_(pcie|pci)$/ {print $1}' || true)
if [[ -n "${mod_loaded:-}" ]]; then
  ok "Loaded module: ${mod_loaded}"
else
  warn "No loaded hailo_* kernel module detected."
fi

driver_ver=""
for mod in hailo_pci hailo_pcie; do
  if modinfo "$mod" &>/dev/null; then
    v=$(modinfo "$mod" | awk -F': *' '/^version:/ {print $2; exit}')
    f=$(modinfo "$mod" | awk -F': *' '/^filename:/ {print $2; exit}')
    [[ -z "$driver_ver" ]] && driver_ver="$v"
    ok "Found module $mod (version $v) at $f"
  fi
done
[[ -z "$driver_ver" ]] && warn "Could not determine driver version via modinfo."

# library version from dpkg
lib_ver=$(dpkg-query -W -f='${Version}\n' hailort 2>/dev/null | head -n1 | cut -d- -f1 || true)
if [[ -n "$lib_ver" ]]; then
  ok "hailort (library) version via dpkg: $lib_ver"
else
  warn "hailort package not found via dpkg-query."
fi

if [[ -n "$driver_ver" && -n "$lib_ver" ]]; then
  if [[ "$driver_ver" == "$lib_ver" ]]; then
    ok "Driver/Library aligned ($driver_ver)"
  else
    err "Driver/Library mismatch: driver=$driver_ver library=$lib_ver"
  fi
fi

# -------- 3) PCIe binding (host) --------
info "Checking PCIe device binding (host)..."
if command -v lspci >/dev/null 2>&1; then
  # Show Hailo devices; some distros don't have vendor name, so also grep vendor id 1e60
  if lspci -nn | grep -Ei 'Hailo|1e60:' >/dev/null 2>&1; then
    lspci -nn | grep -Ei 'Hailo|1e60:' | sed 's/^/  /'
    # For each matching device, show kernel driver in use
    while read -r slot _; do
      [[ -z "$slot" ]] && continue
      echo "  --- $slot details ---"
      lspci -nn -s "$slot"
      lspci -k  -s "$slot" | sed 's/^/    /'
    done < <(lspci -Dn | grep -Ei 'Hailo|1e60:' | awk '{print $1" "$0}')
  else
    warn "No Hailo PCIe device detected by lspci."
  fi
else
  warn "lspci not installed."
fi

# -------- 4) hailortcli identify (optional pretty print) --------
if command -v hailortcli >/dev/null 2>&1; then
  info "hailortcli fw-control identify (host)..."
  hailortcli fw-control identify 2>&1 | sed 's/^/    /' || true
else
  warn "hailortcli not installed."
fi

# -------- 5) Inside Frigate container --------
info "Checking inside Frigate container..."
if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' | grep -qx 'frigate'; then
  # /dev mapping
  if docker exec frigate bash -lc 'ls -l /dev/hailo*' >/dev/null 2>&1; then
    ok "/dev/hailo* present inside container"
    docker exec frigate bash -lc 'ls -l /dev/hailo*' | sed 's/^/    /'
  else
    warn "No /dev/hailo* inside container. Ensure devices: mapping in docker-compose."
  fi

  # detector logs
  logs="$(docker logs --tail 400 frigate 2>&1 || true)"
  echo "---- Frigate detector-related lines ----"
  grep -Ein 'hailo|detector|HAILO_' <<<"$logs" || true
  echo "----------------------------------------"

  if grep -Ei 'Starting detector: *hailo|plugins\.hailo8l|Connected to Hailo|Using hailo device' <<<"$logs" >/dev/null; then
    if grep -Ei 'Falling back to|HAILO_INVALID_DRIVER_VERSION|Cannot open hailo device' <<<"$logs" >/dev/null; then
      warn "Frigate mentions Hailo but also shows errors/fallbacks."
    else
      ok "Frigate appears to be using Hailo."
    fi
  else
    warn "No clear evidence that Frigate is using Hailo. Check detectors config."
  fi
else
  warn "Frigate container not running or Docker not available."
fi

# -------- Summary --------
echo
echo "Summary:"
if [[ -n "$driver_ver" && -n "$lib_ver" ]]; then
  if [[ "$driver_ver" == "$lib_ver" ]]; then
    ok "Aligned: driver=$driver_ver library=$lib_ver"
  else
    err "Mismatch: driver=$driver_ver library=$lib_ver"
  fi
else
  warn "Could not compute alignment from modinfo/dpkg."
fi
if compgen -G "/dev/hailo*" > /dev/null; then ok "/dev/hailo* present (host)"; else warn "No /dev/hailo* (host)"; fi
if [[ -n "${mod_loaded:-}" ]]; then ok "Kernel module loaded ($mod_loaded)"; else warn "Kernel module not loaded"; fi

echo
info "If you just updated the kernel, rebuild DKMS and re-run Frigate."
