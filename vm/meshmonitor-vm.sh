#!/usr/bin/env bash

# Copyright (c) 2021-2026 community-scripts ORG
# License: MIT | https://github.com/community-scripts/ProxmoxVE/raw/main/LICENSE
# Source: https://github.com/Yeraze/meshmonitor

# ==============================================================================
# MeshMonitor VM - Creates a Debian 13 Virtual Machine running MeshMonitor
#                  natively (no Docker) and supports in-VM updates.
# ==============================================================================

# ------------------------------------------------------------------------------
# IN-VM UPDATE MODE
# When run inside an existing MeshMonitor VM (no Proxmox VE host tools present),
# delegate directly to MeshMonitor's built-in in-place updater.
# ------------------------------------------------------------------------------
function update_script() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Please run this update as root (or with sudo)." >&2
    exit 1
  fi

  if [[ -x /usr/local/bin/meshmonitor-update ]]; then
    exec /usr/local/bin/meshmonitor-update "$@"
  fi

  if [[ -f /opt/meshmonitor/lxc/meshmonitor-update ]]; then
    local rc=0
    bash /opt/meshmonitor/lxc/meshmonitor-update "$@" || rc=$?
    if [[ ! -d /opt/apprise-venv && -f /etc/systemd/system/meshmonitor-apprise.service ]]; then
      systemctl disable --now meshmonitor-apprise.service 2>/dev/null || true
      rm -f /etc/systemd/system/meshmonitor-apprise.service
      systemctl daemon-reload
    fi
    exit "$rc"
  fi

  echo "MeshMonitor installation not found in /opt/meshmonitor." >&2
  exit 1
}

if ! command -v pveversion &>/dev/null; then
  if [[ -d /opt/meshmonitor ]]; then
    update_script "$@"
  fi
  echo "This script must be run on a Proxmox VE host (to create the VM) or inside an existing MeshMonitor VM (to update it)." >&2
  exit 1
fi

# ------------------------------------------------------------------------------
# PROXMOX VE HOST - COMMUNITY-SCRIPTS VM ENGINE
# ------------------------------------------------------------------------------
COMMUNITY_SCRIPTS_URL="${COMMUNITY_SCRIPTS_URL:-https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main}"
# shellcheck source=/dev/null
source <(curl -fsSL "${COMMUNITY_SCRIPTS_CORE_URL:-https://raw.githubusercontent.com/community-scripts/core/main}/pve/vm-core.func")
if ! declare -f load_functions >/dev/null 2>&1; then
  echo "Failed to load vm-core.func from community-scripts/core." >&2
  exit 1
fi
load_functions

APP="MeshMonitor"
APP_TYPE="vm"
NSAPP="meshmonitor-vm"
var_os="debian"
var_version="13"
var_arm64="yes"

GEN_MAC=02:$(openssl rand -hex 5 | awk '{print toupper($0)}' | sed 's/\(..\)/\1:/g; s/.$//')
RANDOM_UUID="$(cat /proc/sys/kernel/random/uuid)"
METHOD=""
USE_CLOUD_INIT="no"
OS_TYPE="debian"
OS_VERSION="13"
OS_CODENAME="trixie"
OS_DISPLAY="Debian 13 (Trixie)"
THIN="discard=on,ssd=1,"
USB_DEVICE=""

header_info
echo -e "\n Loading..."

set -Eeo pipefail
shopt -s inherit_errexit
trap 'error_handler $LINENO "$BASH_COMMAND"' ERR
trap cleanup EXIT
trap 'post_update_to_api "failed" "130"; exit 130' SIGINT
trap 'post_update_to_api "failed" "143"; exit 143' SIGTERM
trap 'post_update_to_api "failed" "129"; exit 129' SIGHUP

TEMP_DIR=$(mktemp -d)
pushd "$TEMP_DIR" >/dev/null

vm_preflight
vm_require_tools virt-customize virt-resize jq

function get_image_url() {
  local arch
  arch=$(vm_arch_resolve amd64 arm64)
  echo "https://cloud.debian.org/images/cloud/${OS_CODENAME}/latest/debian-${OS_VERSION}-nocloud-${arch}.qcow2"
}

function default_settings() {
  vm_apply_machine_type "q35"
  VMID=$(get_valid_nextid)
  DISK_SIZE="10G"
  DISK_CACHE=""
  HN="meshmonitor"
  if [[ "$(vm_arch)" == "arm64" ]]; then
    CPU_TYPE=""
  else
    CPU_TYPE=" -cpu host"
  fi
  CORE_COUNT="2"
  RAM_SIZE="2048"
  BRG="vmbr0"
  MAC="$GEN_MAC"
  VLAN=""
  MTU=""
  START_VM="yes"
  METHOD="default"
  vm_echo_default_settings
}

function advanced_settings() {
  METHOD="advanced"
  vm_prompt_vmid "${VMID:-$(get_valid_nextid)}"
  vm_prompt_machine_type "q35"
  vm_prompt_disk_size "10G"
  vm_prompt_disk_cache "none"
  vm_prompt_hostname "meshmonitor"
  vm_prompt_cpu_model "host"
  vm_prompt_cpu_cores "2"
  vm_prompt_ram "2048"
  vm_prompt_bridge "vmbr0"
  vm_prompt_mac "$GEN_MAC"
  vm_prompt_vlan
  vm_prompt_mtu
  vm_prompt_keyboard
  vm_prompt_verbose "no"
  vm_prompt_start_vm "yes"

  if vm_confirm_advanced_settings "Ready to create a MeshMonitor VM?"; then
    echo -e "${CREATING}${BOLD}${DGN}Creating a MeshMonitor VM using the above advanced settings${CL}"
  else
    header_info
    echo -e "${ADVANCED}${BOLD}${RD}Using Advanced Settings${CL}"
    advanced_settings
  fi
}

function select_usb_device() {
  if [[ "${VM_UNATTENDED:-0}" == "1" ]]; then
    if [[ -n "${VM_USB_DEVICE:-}" ]]; then
      if [[ ! "$VM_USB_DEVICE" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]]; then
        msg_error "Invalid VM_USB_DEVICE '${VM_USB_DEVICE}' (expected vendor:product, e.g. 0a12:0001)"
        exit 1
      fi
      USB_DEVICE="${VM_USB_DEVICE,,}"
      echo -e "${INFO}${BOLD}${DGN}USB Passthrough: ${BGN}${USB_DEVICE}${CL}"
    fi
    return 0
  fi

  command -v lsusb >/dev/null 2>&1 || return 0

  if ! vm_dialog yesno "USB BLUETOOTH DONGLE" \
    "Pass through a USB Bluetooth dongle to the VM now?\n\n(You can also attach it later in Proxmox Hardware settings.)" \
    --defaultno 11 66; then
    return 0
  fi

  local -a usb_ids=() usb_descs=() usb_items=() seen_ids=()
  local line usb_id usb_desc default_idx=-1 i state
  while IFS= read -r line; do
    [[ "$line" == *"root hub"* ]] && continue
    if [[ "$line" =~ ID[[:space:]]+([0-9a-fA-F]{4}:[0-9a-fA-F]{4})[[:space:]]*(.*) ]]; then
      usb_id="${BASH_REMATCH[1],,}"
      usb_desc="${BASH_REMATCH[2]:-USB Device}"
      usb_desc="${usb_desc:0:48}"
      [[ " ${seen_ids[*]:-} " == *" ${usb_id} "* ]] && continue
      seen_ids+=("$usb_id")
      usb_ids+=("$usb_id")
      usb_descs+=("$usb_desc")
      if ((default_idx < 0)) && [[ "${usb_desc,,}" == *bluetooth* || "${usb_desc,,}" == *" bt "* ]]; then
        default_idx=$((${#usb_ids[@]} - 1))
      fi
    fi
  done < <(lsusb 2>/dev/null || true)

  if ((${#usb_ids[@]} == 0)); then
    msg_warn "No USB devices found on this host; skipping USB passthrough."
    return 0
  fi

  ((default_idx < 0)) && default_idx=0
  for i in "${!usb_ids[@]}"; do
    state="OFF"
    ((i == default_idx)) && state="ON"
    usb_items+=("${usb_ids[$i]}" "${usb_descs[$i]}" "$state")
  done

  local count=${#usb_ids[@]}
  local menu_height=$((count > 10 ? 10 : count))
  local box_height=$((menu_height + 8))

  if vm_dialog radiolist "SELECT USB DEVICE" \
    "Select the USB Bluetooth dongle to pass through.\nUse Space to select, Enter to confirm." \
    "$box_height" 74 "$menu_height" "${usb_items[@]}"; then
    if [[ -n "$VM_DIALOG_RESULT" ]]; then
      USB_DEVICE="$VM_DIALOG_RESULT"
      echo -e "${INFO}${BOLD}${DGN}USB Passthrough: ${BGN}${USB_DEVICE}${CL}"
    fi
  fi
}

vm_start_script "Use Default Settings?\n\nDefaults:\n• Debian 13 (Trixie)\n• 2 CPU Cores\n• 2 GB RAM\n• 10 GB Disk" 14 58
select_usb_device
post_to_api_vm

vm_select_storage "$HN"
vm_define_disk_references 2

# ==============================================================================
# IMAGE DOWNLOAD & PREPARATION
# ==============================================================================
msg_info "Retrieving the URL for the ${OS_DISPLAY} Disk Image"
URL=$(get_image_url)
CACHE_FILE="$(vm_image_cache_path "$URL")"
msg_ok "${CL}${BL}${URL}${CL}"

MIN_IMAGE_BYTES=$((100 * 1024 * 1024))
vm_fetch_image "$URL" "$CACHE_FILE" --cache --min-bytes "$MIN_IMAGE_BYTES" || exit 115

WORK_FILE="$TEMP_DIR/meshmonitor.qcow2"
cp "$CACHE_FILE" "$WORK_FILE"

msg_info "Expanding the root filesystem to ${DISK_SIZE}"
vm_expand_image "$WORK_FILE" "$DISK_SIZE" || true

export LIBGUESTFS_BACKEND_SETTINGS=dns=8.8.8.8,1.1.1.1

vm_prepare_cloud_image "$WORK_FILE" "$HN" || true

# ==============================================================================
# FIRST-BOOT MESHMONITOR INSTALLER (NO DOCKER)
# ==============================================================================
FIRSTBOOT_SCRIPT="$TEMP_DIR/meshmonitor-setup.sh"
cat >"$FIRSTBOOT_SCRIPT" <<'FBEOF'
#!/usr/bin/env bash
set -Eeuo pipefail

LOG="/var/log/meshmonitor-setup.log"
exec > >(tee -a "$LOG") 2>&1
trap 'echo "[$(date)] ERROR: MeshMonitor setup failed at line $LINENO"' ERR

echo "[$(date)] Starting MeshMonitor first-boot installation..."

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

# Wait for network and DNS readiness
for _ in {1..30}; do
  if getent hosts deb.debian.org >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

# Configure 2 GB swapfile (helps during Node.js builds and meshmonitor-update)
if [[ ! -f /swapfile ]]; then
  echo "[$(date)] Creating 2 GB swapfile..."
  rm -f /swapfile.tmp
  fallocate -l 2G /swapfile.tmp || dd if=/dev/zero of=/swapfile.tmp bs=1M count=2048 status=none
  chmod 600 /swapfile.tmp
  mkswap /swapfile.tmp
  mv /swapfile.tmp /swapfile
fi
if ! swapon --show=NAME --noheadings | grep -Fxq /swapfile; then
  swapon /swapfile
fi
if ! grep -q '^/swapfile ' /etc/fstab; then
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# Enable non-free-firmware for USB Bluetooth dongle firmware packages
if [[ -f /etc/apt/sources.list.d/debian.sources ]]; then
  sed -i '/^Components:/{/non-free-firmware/!s/$/ non-free-firmware/}' /etc/apt/sources.list.d/debian.sources
elif [[ -f /etc/apt/sources.list ]]; then
  sed -i '/^deb /{/non-free-firmware/!s/$/ non-free-firmware/}' /etc/apt/sources.list
fi

# Install system dependencies
echo "[$(date)] Installing system packages..."
for attempt in 1 2 3; do
  if apt-get update -qq; then
    break
  fi
  if [[ "$attempt" -eq 3 ]]; then
    echo "[$(date)] ERROR: apt-get update failed after 3 attempts"
    exit 1
  fi
  sleep 10
done

apt-get install -y -qq --no-install-recommends \
  ca-certificates \
  curl \
  gnupg \
  git \
  sudo \
  openssl \
  build-essential \
  python3 \
  python3-dev \
  python3-venv \
  libsqlite3-dev \
  dbus \
  bluez \
  qemu-guest-agent

# Install common USB Bluetooth dongle firmware (best-effort)
apt-get install -y -qq --no-install-recommends \
  bluez-firmware \
  firmware-realtek \
  firmware-brcm80211 \
  firmware-iwlwifi || true

systemctl enable --now qemu-guest-agent || true

# Reload btusb and D-Bus so a USB Bluetooth dongle attached at boot loads newly
# installed firmware and BlueZ D-Bus policy immediately without a reboot.
systemctl stop bluetooth.service 2>/dev/null || true
modprobe -r btusb 2>/dev/null || true
modprobe btusb 2>/dev/null || true
udevadm trigger --subsystem-match=usb --action=add 2>/dev/null || true
udevadm settle --timeout=5 2>/dev/null || true
rfkill unblock bluetooth 2>/dev/null || true
systemctl reload dbus.service 2>/dev/null || true
systemctl enable --now bluetooth.service || true

# Install Node.js 24 from NodeSource
if ! command -v node >/dev/null 2>&1 || [[ "$(node -v | sed 's/^v//' | cut -d. -f1)" -lt 24 ]]; then
  echo "[$(date)] Installing Node.js 24..."
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_24.x nodistro main" > /etc/apt/sources.list.d/nodesource.list
  apt-get update -qq
  apt-get install -y -qq nodejs
fi
echo "[$(date)] Node.js $(node -v), npm $(npm -v)"

# Create meshmonitor user and runtime directories
if ! id -u meshmonitor >/dev/null 2>&1; then
  useradd -m -s /bin/bash meshmonitor
fi
usermod -aG dialout meshmonitor || true

mkdir -p /data/apprise-config /data/logs /data/scripts /etc/meshmonitor /var/backups/meshmonitor

# Allow root git operations on /opt/meshmonitor across retries after chown
if ! git config --system --get-all safe.directory 2>/dev/null | grep -Fxq /opt/meshmonitor; then
  git config --system --add safe.directory /opt/meshmonitor
fi

# Resolve latest stable release tag (without hitting GitHub REST API rate limits)
LATEST_TAG="$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 20 https://github.com/Yeraze/meshmonitor/releases/latest 2>/dev/null | sed -n 's#.*/tag/##p' || true)"
if [[ ! "$LATEST_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.]+)?$ ]]; then
  LATEST_TAG=""
fi
CLONE_REF="${LATEST_TAG:-main}"

# Clone MeshMonitor (git-native sparse checkout for meshmonitor-update compatibility)
if ! git -C /opt/meshmonitor rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "[$(date)] Cloning Yeraze/meshmonitor (${CLONE_REF})..."
  rm -rf /opt/meshmonitor
  git clone \
    --branch "$CLONE_REF" \
    --depth 1 \
    --filter=blob:none \
    --sparse \
    --no-single-branch \
    https://github.com/Yeraze/meshmonitor.git \
    /opt/meshmonitor
fi

git -C /opt/meshmonitor sparse-checkout set lxc
cone_dirs=()
if [[ -f /opt/meshmonitor/lxc/sparse-cone.txt ]]; then
  mapfile -t cone_dirs < <(tr -d '\r' < /opt/meshmonitor/lxc/sparse-cone.txt | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^#' | grep -v '^$' || true)
fi
if ((${#cone_dirs[@]} == 0)); then
  cone_dirs=(src public docker scripts lxc)
fi
git -C /opt/meshmonitor sparse-checkout set "${cone_dirs[@]}"
git -C /opt/meshmonitor submodule update --init --recursive

# Try installing the pre-built release runtime (fast, low memory); fall back to
# building from source if no compatible runtime tarball is available.
RUNTIME_INSTALLED=0
if [[ -n "$LATEST_TAG" ]]; then
  case "$(uname -m)" in
    x86_64)        RUNTIME_ARCH="amd64" ;;
    aarch64|arm64) RUNTIME_ARCH="arm64" ;;
    armv7l)        RUNTIME_ARCH="armv7" ;;
    *)             RUNTIME_ARCH="$(uname -m)" ;;
  esac
  LDD_OUT="$(ldd --version 2>&1 || true)"
  if [[ "$LDD_OUT" == *[Mm]usl* ]]; then HOST_LIBC="musl"; else HOST_LIBC="glibc"; fi
  HOST_ABI="$(node -p 'process.versions.modules' 2>/dev/null || true)"
  HEAD_COMMIT="$(git -C /opt/meshmonitor rev-parse HEAD 2>/dev/null || true)"
  PKG_VERSION="$(grep -oE '"version"[[:space:]]*:[[:space:]]*"[^"]+"' /opt/meshmonitor/package.json | head -n1 | sed 's/.*"\([^"]*\)"$/\1/' || true)"
  RUNTIME_VER="${LATEST_TAG#v}"
  RUNTIME_NAME="meshmonitor-runtime-${RUNTIME_VER}-${RUNTIME_ARCH}.tar.gz"
  RUNTIME_BASE="https://github.com/Yeraze/meshmonitor/releases/download/${LATEST_TAG}"
  RUNTIME_TMP="$(mktemp -d)"

  echo "[$(date)] Checking for pre-built runtime ${RUNTIME_NAME}..."
  if curl -fsSL --max-time 600 -o "${RUNTIME_TMP}/${RUNTIME_NAME}" "${RUNTIME_BASE}/${RUNTIME_NAME}" \
     && curl -fsSL --max-time 60 -o "${RUNTIME_TMP}/${RUNTIME_NAME}.sha256" "${RUNTIME_BASE}/${RUNTIME_NAME}.sha256" \
     && (cd "$RUNTIME_TMP" && sha256sum -c --status "${RUNTIME_NAME}.sha256"); then
    MANIFEST="$(tar -xzOf "${RUNTIME_TMP}/${RUNTIME_NAME}" manifest.json 2>/dev/null || true)"
    manifest_val() {
      { grep -oE "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" <<<"$MANIFEST" || true; } | head -n1 | sed -E 's/.*"([^"]*)"$/\1/'
    }
    M_VER="$(manifest_val version)"
    M_COMMIT="$(manifest_val commit)"
    M_ARCH="$(manifest_val arch)"
    M_LIBC="$(manifest_val libc)"
    M_ABI="$(manifest_val nodeAbi)"

    if [[ -n "$MANIFEST" && "$M_VER" == "$PKG_VERSION" && "$M_COMMIT" == "$HEAD_COMMIT" \
          && "$M_ARCH" == "$RUNTIME_ARCH" && "$M_LIBC" == "$HOST_LIBC" && "$M_ABI" == "$HOST_ABI" ]]; then
      echo "[$(date)] Pre-built runtime verified (${M_VER}, ${M_ARCH}, ${M_LIBC}, Node ABI ${M_ABI}). Extracting..."
      rm -rf /opt/meshmonitor/dist /opt/meshmonitor/node_modules
      tar -xzf "${RUNTIME_TMP}/${RUNTIME_NAME}" -C /opt/meshmonitor dist node_modules
      RUNTIME_INSTALLED=1
      if [[ ! -f /etc/meshmonitor/update-config ]]; then
        printf 'UPDATE_MODE=release\nUPDATE_CHANNEL=stable\n' > /etc/meshmonitor/update-config
      fi
    else
      echo "[$(date)] Pre-built runtime manifest did not match host (ver=${M_VER}/${PKG_VERSION}, arch=${M_ARCH}/${RUNTIME_ARCH}, libc=${M_LIBC}/${HOST_LIBC}, abi=${M_ABI}/${HOST_ABI}); falling back to source build."
    fi
  else
    echo "[$(date)] Pre-built runtime not available or checksum failed; falling back to source build."
  fi
  rm -rf "$RUNTIME_TMP"
fi

if [[ "$RUNTIME_INSTALLED" -eq 0 ]]; then
  # Build MeshMonitor natively (lean build to stay within 2 GB RAM + swap)
  echo "[$(date)] Installing npm dependencies and building MeshMonitor from source..."
  cd /opt/meshmonitor
  export PUPPETEER_SKIP_DOWNLOAD=true
  export NODE_OPTIONS="--max-old-space-size=1536"
  npm ci --legacy-peer-deps --audit false

  if grep -qE '"build"[[:space:]]*:[[:space:]]*"tsc && vite build"' package.json; then
    ./node_modules/.bin/vite build
  else
    NODE_OPTIONS="--max-old-space-size=2048" npm run build
  fi
  npm run build:server

  # Prune dev dependencies and caches to keep disk usage small
  npm prune --omit=dev --legacy-peer-deps
  rm -rf node_modules/.cache node_modules/.vite
  npm cache clean --force || true
fi

# Configure environment file
if [[ -f /opt/meshmonitor/.env.example ]]; then
  cp /opt/meshmonitor/.env.example /etc/meshmonitor/meshmonitor.env.example
fi

if [[ ! -s /etc/meshmonitor/meshmonitor.env ]]; then
  VM_IP="$(hostname -I | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)"
  if [[ -z "$VM_IP" ]]; then
    VM_IP6="$(hostname -I | awk '{print $1}')"
    if [[ -n "$VM_IP6" ]]; then
      ORIGIN_HOST="[${VM_IP6}]"
    else
      ORIGIN_HOST="localhost"
    fi
  else
    ORIGIN_HOST="$VM_IP"
  fi
  SESSION_SECRET="$(openssl rand -hex 32)"
  cat > /etc/meshmonitor/meshmonitor.env <<ENVEOF
NODE_ENV=production
PORT=3001
DATABASE_PATH=/data/meshmonitor.db
SESSION_SECRET=${SESSION_SECRET}
COOKIE_SECURE=false
ALLOWED_ORIGINS=http://${ORIGIN_HOST}:3001
ENVEOF
  chmod 600 /etc/meshmonitor/meshmonitor.env
fi

chown -R meshmonitor:meshmonitor /opt/meshmonitor /data /etc/meshmonitor

# Install and start systemd service (core MeshMonitor only)
cp /opt/meshmonitor/lxc/systemd/meshmonitor.service /etc/systemd/system/meshmonitor.service

# Stage native meshtastic-ble-bridge (disabled until USB dongle + BLE MAC are configured)
echo "[$(date)] Staging Yeraze/meshtastic-ble-bridge..."
if ! git -C /opt/meshtastic-ble-bridge rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  rm -rf /opt/meshtastic-ble-bridge
  git clone --depth 1 https://github.com/Yeraze/meshtastic-ble-bridge.git /opt/meshtastic-ble-bridge
fi

if [[ ! -x /opt/meshtastic-ble-bridge/.venv/bin/python ]]; then
  python3 -m venv /opt/meshtastic-ble-bridge/.venv
fi
/opt/meshtastic-ble-bridge/.venv/bin/pip install --no-cache-dir -r /opt/meshtastic-ble-bridge/src/requirements.txt \
  || /opt/meshtastic-ble-bridge/.venv/bin/pip install --no-cache-dir 'meshtastic>=2.3.12' 'bleak>=0.21.1'

cat > /usr/local/bin/meshtastic-ble-bridge <<'BLECLIEOF'
#!/usr/bin/env bash
set -euo pipefail
cd /opt/meshtastic-ble-bridge/src
exec /opt/meshtastic-ble-bridge/.venv/bin/python -m cli.main "$@"
BLECLIEOF
chmod 0755 /usr/local/bin/meshtastic-ble-bridge

cat > /usr/local/sbin/meshtastic-ble-bridge-service <<'BLERUNEOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -z "${BLE_ADDRESS:-}" ]]; then
  echo "Set BLE_ADDRESS in /etc/meshmonitor/ble-bridge.env first" >&2
  exit 1
fi
read -r -a extra <<< "${BLE_EXTRA_ARGS:-}"
cd /opt/meshtastic-ble-bridge/src
exec /opt/meshtastic-ble-bridge/.venv/bin/python -m cli.main "$BLE_ADDRESS" --port "${BLE_PORT:-4403}" "${extra[@]}"
BLERUNEOF
chmod 0755 /usr/local/sbin/meshtastic-ble-bridge-service

# Stage native MeshCore BLE-to-TCP bridge (Nordic UART Service <-> MeshCore TCP framing on port 5000)
install -d -m 0755 /usr/local/lib
cat > /usr/local/lib/meshcore-ble-bridge.py <<'MCBRIDGEEOF'
#!/usr/bin/env python3
"""MeshCore BLE (Nordic UART Service) to TCP bridge for MeshMonitor."""
import argparse
import asyncio
import logging
import signal
import struct
import sys
from typing import Set

from bleak import BleakClient, BleakScanner

NUS_SERVICE_UUID = "6e400001-b5a3-f393-e0a9-e50e24dcca9e"
NUS_RX_UUID = "6e400002-b5a3-f393-e0a9-e50e24dcca9e"  # app -> radio
NUS_TX_UUID = "6e400003-b5a3-f393-e0a9-e50e24dcca9e"  # radio -> app
MESHTASTIC_SERVICE_UUID = "6ba1b218-15a8-461f-9fa8-5dcae273eafd"

FRAME_INCOMING = 0x3E  # '>' radio -> app
FRAME_OUTGOING = 0x3C  # '<' app -> radio
MAX_FRAME_LEN = 4096

logger = logging.getLogger("meshcore-ble-bridge")


async def scan_devices(include_meshtastic: bool = False, timeout: float = 8.0) -> None:
    discovered = await BleakScanner.discover(timeout=timeout, return_adv=True)
    matches = []
    for addr, (dev, adv) in discovered.items():
        name = (adv.local_name or dev.name or "").strip()
        uuids = {u.lower() for u in (adv.service_uuids or [])}
        rssi = adv.rssi if adv.rssi is not None else -999
        proto = None
        if NUS_SERVICE_UUID in uuids or "meshcore" in name.lower():
            proto = "MeshCore"
        elif include_meshtastic and (
            MESHTASTIC_SERVICE_UUID in uuids or "meshtastic" in name.lower()
        ):
            proto = "Meshtastic"
        if proto:
            matches.append((rssi, proto, name or "Unknown", addr.upper()))

    matches.sort(key=lambda item: item[0], reverse=True)
    if not matches:
        print("No compatible BLE devices found")
        return

    for rssi, proto, name, addr in matches:
        rssi_str = f" ({rssi} dBm)" if rssi > -999 else ""
        print(f"[{proto}] {name} - {addr}{rssi_str}")


async def pair_device(address: str, pin: str | None = None) -> int:
    from dbus_fast import BusType, DBusError, Variant
    from dbus_fast.aio import MessageBus
    from dbus_fast.service import ServiceInterface
    try:
        from dbus_fast.service import dbus_method as _dbus_method
    except ImportError:
        from dbus_fast.service import method as _dbus_method

    target_addr = address.upper()
    agent_path = "/org/meshmonitor/ble_agent"

    class BlueZPairingAgent(ServiceInterface):
        def __init__(self, preset_pin: str | None):
            super().__init__("org.bluez.Agent1")
            self.preset_pin = preset_pin

        async def _get_pin_str(self) -> str:
            if self.preset_pin is not None:
                print(f"Supplying BLE PIN to device {target_addr}...")
                return self.preset_pin
            entered = await asyncio.to_thread(
                input, f"Enter 6-digit BLE PIN shown on {target_addr}: "
            )
            entered = entered.strip()
            if not entered:
                raise DBusError("org.bluez.Error.Canceled", "No PIN entered")
            return entered

        @_dbus_method()
        def Release(self):
            pass

        @_dbus_method()
        def Cancel(self):
            logger.warning("Pairing canceled by BlueZ")

        @_dbus_method()
        async def RequestPinCode(self, device: "o") -> "s":
            return await self._get_pin_str()

        @_dbus_method()
        async def RequestPasskey(self, device: "o") -> "u":
            pin_str = await self._get_pin_str()
            if not pin_str.isdigit():
                raise DBusError("org.bluez.Error.Rejected", "Passkey must be numeric")
            return int(pin_str)

        @_dbus_method()
        def DisplayPinCode(self, device: "o", pincode: "s"):
            print(f"Device PIN code: {pincode}")

        @_dbus_method()
        def DisplayPasskey(self, device: "o", passkey: "u", entered: "q"):
            print(f"Device passkey: {passkey:06d} (entered: {entered})")

        @_dbus_method()
        def RequestConfirmation(self, device: "o", passkey: "u"):
            print(f"Confirming passkey {passkey:06d} for {target_addr}")

        @_dbus_method()
        def RequestAuthorization(self, device: "o"):
            pass

        @_dbus_method()
        def AuthorizeService(self, device: "o", uuid: "s"):
            pass

    print(f"Discovering {target_addr} before pairing...")
    dev = await BleakScanner.find_device_by_address(target_addr, timeout=12.0)
    dev_path = None
    if dev is not None and isinstance(getattr(dev, "details", None), dict):
        dev_path = dev.details.get("path")

    bus = MessageBus(bus_type=BusType.SYSTEM)
    await bus.connect()
    agent = BlueZPairingAgent(pin)
    bus.export(agent_path, agent)
    agent_mgr = None
    registered = False

    try:
        bluez_intro = await bus.introspect("org.bluez", "/org/bluez")
        bluez_obj = bus.get_proxy_object("org.bluez", "/org/bluez", bluez_intro)
        agent_mgr = bluez_obj.get_interface("org.bluez.AgentManager1")
        await agent_mgr.call_register_agent(agent_path, "KeyboardDisplay")
        registered = True
        await agent_mgr.call_request_default_agent(agent_path)

        if not dev_path:
            root_intro = await bus.introspect("org.bluez", "/")
            root_obj = bus.get_proxy_object("org.bluez", "/", root_intro)
            obj_mgr = root_obj.get_interface("org.freedesktop.DBus.ObjectManager")
            managed = await obj_mgr.call_get_managed_objects()
            for path, ifaces in managed.items():
                dprops = ifaces.get("org.bluez.Device1")
                if dprops and "Address" in dprops:
                    val = dprops["Address"].value
                    if isinstance(val, str) and val.upper() == target_addr:
                        dev_path = path
                        break

        if not dev_path:
            print(f"Device {target_addr} not found by BlueZ. Make sure it is powered on and nearby.", file=sys.stderr)
            return 1

        dev_intro = await bus.introspect("org.bluez", dev_path)
        dev_obj = bus.get_proxy_object("org.bluez", dev_path, dev_intro)
        dev_iface = dev_obj.get_interface("org.bluez.Device1")
        props_iface = dev_obj.get_interface("org.freedesktop.DBus.Properties")

        paired_var = await props_iface.call_get("org.bluez.Device1", "Paired")
        if bool(paired_var.value):
            print(f"Device {target_addr} is already paired.")
        else:
            print(f"Pairing with {target_addr}...")
            try:
                await dev_iface.call_pair()
                print(f"Paired successfully with {target_addr}.")
            except DBusError as exc:
                if "AlreadyExists" in str(exc):
                    print(f"Device {target_addr} is already paired.")
                else:
                    print(f"Pairing failed: {exc}", file=sys.stderr)
                    return 1

        try:
            await props_iface.call_set("org.bluez.Device1", "Trusted", Variant("b", True))
        except Exception as exc:
            logger.warning("Could not mark device trusted: %s", exc)
        try:
            await dev_iface.call_disconnect()
        except Exception:
            pass
        return 0
    finally:
        if registered and agent_mgr is not None:
            try:
                await agent_mgr.call_unregister_agent(agent_path)
            except Exception:
                pass
        bus.disconnect()


class MeshCoreBLEBridge:
    def __init__(self, address: str, host: str = "0.0.0.0", port: int = 5000):
        self.address = address
        self.host = host
        self.port = port
        self.clients: Set[asyncio.StreamWriter] = set()
        self.ble_client: BleakClient | None = None
        self.write_lock = asyncio.Lock()
        self.stop_event = asyncio.Event()
        self.disconnect_event = asyncio.Event()

    def _on_ble_notify(self, _sender, data: bytearray) -> None:
        if not data:
            return
        frame = struct.pack("<BH", FRAME_INCOMING, len(data)) + bytes(data)
        dead = []
        for writer in list(self.clients):
            try:
                writer.write(frame)
            except Exception:
                dead.append(writer)
        for writer in dead:
            self.clients.discard(writer)
            try:
                writer.close()
            except Exception:
                pass

    def _on_ble_disconnect(self, _client: BleakClient) -> None:
        logger.warning("BLE device %s disconnected", self.address)
        self.disconnect_event.set()

    async def _send_ble_frame(self, payload: bytes) -> None:
        async with self.write_lock:
            client = self.ble_client
            if not client or not client.is_connected:
                logger.warning("Dropping %d-byte TCP frame: BLE not connected", len(payload))
                return
            await client.write_gatt_char(NUS_RX_UUID, payload)

    async def _handle_tcp_client(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        peer = writer.get_extra_info("peername")
        logger.info("TCP client connected: %s", peer)
        self.clients.add(writer)
        buf = bytearray()
        try:
            while not self.stop_event.is_set():
                chunk = await reader.read(4096)
                if not chunk:
                    break
                buf.extend(chunk)
                while len(buf) >= 3:
                    frame_type = buf[0]
                    if frame_type not in (FRAME_OUTGOING, FRAME_INCOMING):
                        del buf[0]
                        continue
                    frame_len = struct.unpack_from("<H", buf, 1)[0]
                    if frame_len == 0 or frame_len > MAX_FRAME_LEN:
                        del buf[0]
                        continue
                    if len(buf) < 3 + frame_len:
                        break
                    payload = bytes(buf[3 : 3 + frame_len])
                    del buf[: 3 + frame_len]
                    await self._send_ble_frame(payload)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            logger.warning("TCP client %s error: %s", peer, exc)
        finally:
            self.clients.discard(writer)
            try:
                writer.close()
                await writer.wait_closed()
            except Exception:
                pass
            logger.info("TCP client disconnected: %s", peer)

    async def run(self) -> int:
        server = await asyncio.start_server(self._handle_tcp_client, self.host, self.port)
        logger.info("Listening on %s:%d for MeshCore TCP clients", self.host, self.port)

        attempts = 0
        max_attempts = 5
        exit_code = 0

        try:
            while not self.stop_event.is_set():
                self.disconnect_event.clear()
                try:
                    logger.info("Connecting to MeshCore BLE device %s...", self.address)
                    target = await BleakScanner.find_device_by_address(self.address, timeout=10.0)
                    ble_target = target if target is not None else self.address
                    client = BleakClient(
                        ble_target,
                        disconnected_callback=self._on_ble_disconnect,
                        timeout=20.0,
                    )
                    await client.connect()
                    self.ble_client = client
                    await client.start_notify(NUS_TX_UUID, self._on_ble_notify)
                    attempts = 0
                    logger.info("Connected to MeshCore BLE device %s", self.address)

                    stop_task = asyncio.create_task(self.stop_event.wait())
                    disc_task = asyncio.create_task(self.disconnect_event.wait())
                    done, pending = await asyncio.wait(
                        {stop_task, disc_task}, return_when=asyncio.FIRST_COMPLETED
                    )
                    for task in pending:
                        task.cancel()
                    if pending:
                        await asyncio.gather(*pending, return_exceptions=True)

                    try:
                        if client.is_connected:
                            await client.stop_notify(NUS_TX_UUID)
                            await client.disconnect()
                    except Exception:
                        pass
                    self.ble_client = None

                    if self.stop_event.is_set():
                        break
                except Exception as exc:
                    self.ble_client = None
                    attempts += 1
                    logger.warning(
                        "BLE connection attempt %d/%d failed: %s", attempts, max_attempts, exc
                    )
                    if attempts >= max_attempts:
                        logger.error("Failed to connect after %d attempts; exiting", max_attempts)
                        exit_code = 1
                        break
                    delay = min(2 ** attempts, 30)
                    try:
                        await asyncio.wait_for(self.stop_event.wait(), timeout=delay)
                    except asyncio.TimeoutError:
                        pass
        finally:
            server.close()
            for writer in list(self.clients):
                try:
                    writer.close()
                except Exception:
                    pass
            await server.wait_closed()

        return exit_code


def main() -> None:
    parser = argparse.ArgumentParser(description="MeshCore BLE-to-TCP Bridge")
    parser.add_argument("address", nargs="?", help="MeshCore BLE MAC address")
    parser.add_argument("--host", default="0.0.0.0", help="TCP bind host (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=5000, help="TCP port (default: 5000)")
    parser.add_argument("--scan", action="store_true", help="Scan for MeshCore BLE devices")
    parser.add_argument(
        "--scan-all",
        action="store_true",
        help="Scan for both MeshCore and Meshtastic BLE devices",
    )
    parser.add_argument(
        "--pair",
        action="store_true",
        help="Pair and trust the BLE device (handles PIN/passkey prompts via BlueZ Agent1)",
    )
    parser.add_argument(
        "--pin",
        default=None,
        help="Optional 6-digit BLE pairing PIN for --pair (omit to prompt interactively)",
    )
    parser.add_argument("--verbose", action="store_true", help="Enable debug logging")
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s - %(name)s - %(levelname)s - %(message)s",
    )

    if args.scan or args.scan_all:
        asyncio.run(scan_devices(include_meshtastic=args.scan_all))
        return

    if not args.address:
        parser.error("BLE address required (or use --scan / --scan-all)")

    if args.pair:
        sys.exit(asyncio.run(pair_device(args.address, pin=args.pin)))

    bridge = MeshCoreBLEBridge(args.address, host=args.host, port=args.port)

    async def runner() -> int:
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            loop.add_signal_handler(sig, bridge.stop_event.set)
        return await bridge.run()

    sys.exit(asyncio.run(runner()))


if __name__ == "__main__":
    main()
MCBRIDGEEOF
chmod 0755 /usr/local/lib/meshcore-ble-bridge.py

cat > /usr/local/bin/meshcore-ble-bridge <<'MCCLIEOF'
#!/usr/bin/env bash
set -euo pipefail
exec /opt/meshtastic-ble-bridge/.venv/bin/python /usr/local/lib/meshcore-ble-bridge.py "$@"
MCCLIEOF
chmod 0755 /usr/local/bin/meshcore-ble-bridge

cat > /usr/local/sbin/meshcore-ble-bridge-service <<'MCRUNEOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ -z "${BLE_ADDRESS:-}" ]]; then
  echo "Set BLE_ADDRESS in /etc/meshmonitor/meshcore-ble-bridge.env first" >&2
  exit 1
fi
read -r -a extra <<< "${BLE_EXTRA_ARGS:-}"
exec /opt/meshtastic-ble-bridge/.venv/bin/python /usr/local/lib/meshcore-ble-bridge.py "$BLE_ADDRESS" --port "${BLE_PORT:-5000}" "${extra[@]}"
MCRUNEOF
chmod 0755 /usr/local/sbin/meshcore-ble-bridge-service

if [[ ! -f /etc/meshmonitor/meshcore-ble-bridge.env ]]; then
  cat > /etc/meshmonitor/meshcore-ble-bridge.env <<'MCENVEOF'
# MeshCore BLE-to-TCP Bridge configuration
# Run 'meshmonitor-ble-setup' to configure automatically, or set BLE_ADDRESS
# below and run: systemctl enable --now meshcore-ble-bridge
BLE_ADDRESS=
BLE_PORT=5000
# Optional extra flags, e.g. --verbose
BLE_EXTRA_ARGS=
MCENVEOF
  chmod 600 /etc/meshmonitor/meshcore-ble-bridge.env
fi

cat > /etc/systemd/system/meshcore-ble-bridge.service <<'MCSVCEOF'
[Unit]
Description=MeshCore BLE-to-TCP Bridge
After=network.target bluetooth.service dbus.service
Wants=bluetooth.service

[Service]
Type=simple
EnvironmentFile=/etc/meshmonitor/meshcore-ble-bridge.env
ExecStart=/usr/local/sbin/meshcore-ble-bridge-service
Restart=on-failure
RestartSec=10
StandardOutput=journal
StandardError=journal
SyslogIdentifier=meshcore-ble-bridge

[Install]
WantedBy=multi-user.target
MCSVCEOF

cat > /usr/local/bin/meshmonitor-ble-setup <<'BLESETUPEOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Please run meshmonitor-ble-setup as root (or with sudo)." >&2
  exit 1
fi

systemctl start bluetooth.service >/dev/null 2>&1 || true

if [[ -z "$(bluetoothctl list 2>/dev/null || true)" ]]; then
  echo "Bluetooth adapter not ready yet; reloading btusb and restarting bluetooth.service..."
  systemctl stop bluetooth.service 2>/dev/null || true
  modprobe -r btusb 2>/dev/null || true
  modprobe btusb 2>/dev/null || true
  udevadm trigger --subsystem-match=usb --action=add 2>/dev/null || true
  udevadm settle --timeout=5 2>/dev/null || true
  rfkill unblock bluetooth 2>/dev/null || true
  systemctl reload dbus.service 2>/dev/null || true
  systemctl start bluetooth.service 2>/dev/null || true
  for _ in 1 2 3 4 5; do
    [[ -n "$(bluetoothctl list 2>/dev/null || true)" ]] && break
    sleep 1
  done
fi

if [[ -z "$(bluetoothctl list 2>/dev/null || true)" ]]; then
  echo "No Bluetooth adapter found in this VM." >&2
  echo "Attach your USB Bluetooth dongle in Proxmox (Hardware -> Add -> USB Device), reboot the VM, and run 'meshmonitor-ble-setup' again." >&2
  exit 1
fi

bluetoothctl power on >/dev/null 2>&1 || true

BLE_MAC=""
BLE_PROTO=""
while [[ -z "$BLE_MAC" ]]; do
  echo ""
  echo "Scanning for nearby MeshCore and Meshtastic BLE devices (8s)..."
  SCAN_OUT="$(meshcore-ble-bridge --scan-all 2>&1 || true)"

  declare -a FOUND_MACS=() FOUND_PROTOS=() FOUND_LABELS=()
  while IFS= read -r line; do
    if [[ "$line" =~ ^\[(MeshCore|Meshtastic)\].*([0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}:[0-9A-Fa-f]{2}) ]]; then
      proto="${BASH_REMATCH[1]}"
      mac="${BASH_REMATCH[2]^^}"
      label="$(printf '%s' "$line" | sed 's/^[[:space:]]*//')"
      FOUND_PROTOS+=("$proto")
      FOUND_MACS+=("$mac")
      FOUND_LABELS+=("$label")
    fi
  done <<<"$SCAN_OUT"

  echo ""
  if ((${#FOUND_MACS[@]} > 0)); then
    echo "Discovered BLE devices:"
    for i in "${!FOUND_MACS[@]}"; do
      printf '  %d) %s\n' "$((i + 1))" "${FOUND_LABELS[$i]}"
    done
    echo "  r) Rescan"
    echo "  m) Enter MAC address manually"
    echo ""
    read -r -p "Select a device [1-${#FOUND_MACS[@]}, r, m]: " choice
    if [[ "$choice" == "r" || "$choice" == "R" ]]; then
      continue
    elif [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#FOUND_MACS[@]})); then
      BLE_MAC="${FOUND_MACS[$((choice - 1))]}"
      BLE_PROTO="${FOUND_PROTOS[$((choice - 1))]}"
    elif [[ "$choice" == "m" || "$choice" == "M" ]]; then
      read -r -p "Enter BLE MAC address (e.g. AA:BB:CC:DD:EE:FF): " BLE_MAC
      BLE_PROTO=""
    else
      echo "Invalid selection."
      continue
    fi
  else
    echo "No MeshCore or Meshtastic BLE devices found."
    read -r -p "Press [r] to rescan, or enter BLE MAC address manually (empty to quit): " choice
    if [[ -z "$choice" ]]; then
      exit 0
    elif [[ "$choice" == "r" || "$choice" == "R" ]]; then
      continue
    else
      BLE_MAC="$choice"
      BLE_PROTO=""
    fi
  fi

  BLE_MAC="${BLE_MAC^^}"
  if [[ ! "$BLE_MAC" =~ ^([0-9A-F]{2}:){5}[0-9A-F]{2}$ ]]; then
    echo "Invalid MAC address: ${BLE_MAC}"
    BLE_MAC=""
    BLE_PROTO=""
  fi
done

if [[ -z "$BLE_PROTO" ]]; then
  echo ""
  echo "Select protocol for ${BLE_MAC}:"
  echo "  1) MeshCore   (BLE -> TCP port 5000)"
  echo "  2) Meshtastic (BLE -> TCP port 4403)"
  read -r -p "Choice [1-2, default=1]: " pchoice
  case "${pchoice:-1}" in
    2) BLE_PROTO="Meshtastic" ;;
    *) BLE_PROTO="MeshCore" ;;
  esac
fi

if [[ "$BLE_PROTO" == "MeshCore" ]]; then
  ENV_FILE="/etc/meshmonitor/meshcore-ble-bridge.env"
  SVC_NAME="meshcore-ble-bridge.service"
  DEFAULT_PORT="5000"
else
  ENV_FILE="/etc/meshmonitor/ble-bridge.env"
  SVC_NAME="meshtastic-ble-bridge.service"
  DEFAULT_PORT="4403"
fi

echo ""
echo "Selected ${BLE_PROTO} device: ${BLE_MAC}"

if ! bluetoothctl info "$BLE_MAC" 2>/dev/null | grep -q "Paired: yes"; then
  # Clear any stale unpaired BlueZ cache entry from a previous failed attempt
  if bluetoothctl info "$BLE_MAC" >/dev/null 2>&1; then
    bluetoothctl remove "$BLE_MAC" >/dev/null 2>&1 || true
  fi
  echo ""
  read -r -p "Enter 6-digit BLE pairing PIN for ${BLE_MAC} [123456] (type 'ask' for on-screen PIN): " pin_input
  pin_input="${pin_input:-123456}"
  PAIR_ARGS=(--pair "$BLE_MAC")
  if [[ "${pin_input,,}" != "ask" && "$pin_input" != "-" ]]; then
    PAIR_ARGS+=(--pin "$pin_input")
  fi
  if ! meshcore-ble-bridge "${PAIR_ARGS[@]}"; then
    echo "Warning: automatic pairing did not complete." >&2
    read -r -p "Continue configuring the bridge anyway? [y/N]: " cont
    if [[ ! "${cont:-n}" =~ ^[Yy]$ ]]; then
      echo "Retry with 'meshmonitor-ble-setup' or pair manually using 'bluetoothctl'."
      exit 1
    fi
  fi
else
  echo "Device is already paired."
fi

bluetoothctl trust "$BLE_MAC" >/dev/null 2>&1 || true
# Disconnect bluetoothctl so the BLE bridge can claim the BLE connection cleanly
bluetoothctl disconnect "$BLE_MAC" >/dev/null 2>&1 || true

mkdir -p "$(dirname "$ENV_FILE")"
if [[ -f "$ENV_FILE" ]] && grep -q '^#*BLE_ADDRESS=' "$ENV_FILE"; then
  sed -i "s|^#*BLE_ADDRESS=.*|BLE_ADDRESS=${BLE_MAC}|" "$ENV_FILE"
else
  printf 'BLE_ADDRESS=%s\nBLE_PORT=%s\nBLE_EXTRA_ARGS=\n' "$BLE_MAC" "$DEFAULT_PORT" > "$ENV_FILE"
fi
chmod 600 "$ENV_FILE"

BLE_PORT="$(grep -E '^BLE_PORT=' "$ENV_FILE" | head -n1 | cut -d= -f2 || true)"
BLE_PORT="${BLE_PORT:-$DEFAULT_PORT}"

echo "Enabling and starting ${SVC_NAME}..."
systemctl enable "$SVC_NAME" >/dev/null
systemctl restart "$SVC_NAME"

sleep 3
if systemctl is-active --quiet "$SVC_NAME"; then
  echo ""
  echo "${BLE_PROTO} BLE bridge is running for ${BLE_MAC} on TCP port ${BLE_PORT}."
  echo "Next step in MeshMonitor web UI:"
  echo "  Dashboard -> Sources (+) -> ${BLE_PROTO} (TCP) -> Host: 127.0.0.1, Port: ${BLE_PORT}"
  echo ""
  echo "View bridge logs: journalctl -u ${SVC_NAME} -f"
else
  echo "${SVC_NAME} failed to start. Check logs:" >&2
  echo "  journalctl -u ${SVC_NAME} -n 30 --no-pager" >&2
  exit 1
fi
BLESETUPEOF
chmod 0755 /usr/local/bin/meshmonitor-ble-setup

if [[ ! -f /etc/meshmonitor/ble-bridge.env ]]; then
  cat > /etc/meshmonitor/ble-bridge.env <<'BLEENVEOF'
# Meshtastic BLE-to-TCP Bridge configuration
# 1. Attach your USB Bluetooth dongle to this VM in Proxmox and reboot.
# 2. Scan and pair your Meshtastic node:
#      meshtastic-ble-bridge --scan
#      bluetoothctl   (then: pair <MAC>, trust <MAC>, exit)
# 3. Set BLE_ADDRESS below, then enable the service:
#      systemctl enable --now meshtastic-ble-bridge
BLE_ADDRESS=
BLE_PORT=4403
# Optional extra flags, e.g. --cache-nodes --verbose
BLE_EXTRA_ARGS=
BLEENVEOF
  chmod 600 /etc/meshmonitor/ble-bridge.env
fi

cat > /etc/systemd/system/meshtastic-ble-bridge.service <<'BLESVCEOF'
[Unit]
Description=Meshtastic BLE-to-TCP Bridge
Documentation=https://github.com/Yeraze/meshtastic-ble-bridge
After=network.target bluetooth.service dbus.service
Wants=bluetooth.service

[Service]
Type=simple
WorkingDirectory=/opt/meshtastic-ble-bridge/src
EnvironmentFile=/etc/meshmonitor/ble-bridge.env
ExecStart=/usr/local/sbin/meshtastic-ble-bridge-service
Restart=on-failure
RestartSec=10
StandardOutput=journal
StandardError=journal
SyslogIdentifier=meshtastic-ble-bridge

[Install]
WantedBy=multi-user.target
BLESVCEOF

systemctl daemon-reload
systemctl enable --now meshmonitor.service

# Install meshmonitor-update wrapper pointing to the repo copy so the updater
# stays up to date and does not leave an unused Apprise unit behind.
cat > /usr/local/bin/meshmonitor-update <<'UPDATEEOF'
#!/usr/bin/env bash
set -euo pipefail
rc=0
/opt/meshmonitor/lxc/meshmonitor-update "$@" || rc=$?
if [[ ! -d /opt/apprise-venv && -f /etc/systemd/system/meshmonitor-apprise.service ]]; then
  systemctl disable --now meshmonitor-apprise.service 2>/dev/null || true
  rm -f /etc/systemd/system/meshmonitor-apprise.service
  systemctl daemon-reload
fi
exit "$rc"
UPDATEEOF
chmod 0755 /usr/local/bin/meshmonitor-update

cat > /etc/profile.d/meshmonitor-path.sh <<'PATHEOF'
case ":$PATH:" in
  *:/usr/local/bin:*) ;;
  *) export PATH="/usr/local/bin:$PATH" ;;
esac
PATHEOF
if ! grep -q '/usr/local/bin' /root/.bashrc 2>/dev/null; then
  echo 'export PATH="/usr/local/bin:$PATH"' >> /root/.bashrc
fi

echo "[$(date)] MeshMonitor installation completed."
FBEOF

vm_firstboot_unit "$WORK_FILE" "meshmonitor-setup" "$FIRSTBOOT_SCRIPT" \
  --description "MeshMonitor initial setup" \
  --cloud-init no || exit 1
MESHMONITOR_SETUP_MARKER="$VM_FIRSTBOOT_MARKER"

# ==============================================================================
# VM CREATION & DISK IMPORT
# ==============================================================================
vm_claim_vmid
msg_info "Creating MeshMonitor VM shell"
qm create "$VMID" -agent 1${MACHINE} -tablet 0 -bios ovmf${CPU_TYPE} -cores "$CORE_COUNT" -memory "$RAM_SIZE" \
  -name "$HN" -tags community-script -net0 "virtio,bridge=$BRG,macaddr=$MAC$VLAN$MTU" -onboot 1 -ostype l26 -scsihw virtio-scsi-pci >/dev/null
vm_mark_created
msg_ok "Created VM shell"

vm_alloc_efi_disk "$DISK0"
vm_import_disk "$VMID" "$WORK_FILE" "$STORAGE"

DISK_OPTIONS=""
[[ -n "${DISK_CACHE:-}" ]] && DISK_OPTIONS="${DISK_CACHE%,}"
if [[ -n "${THIN:-}" ]]; then
  DISK_OPTIONS="${DISK_OPTIONS:+${DISK_OPTIONS},}${THIN%,}"
fi
ROOT_DISK="$VM_IMPORTED_DISK"
[[ -n "$DISK_OPTIONS" ]] && ROOT_DISK="${ROOT_DISK},${DISK_OPTIONS}"

msg_info "Attaching EFI and root disk"
qm set "$VMID" \
  --efidisk0 "${DISK0_REF}${FORMAT:-}" \
  --scsi0 "$ROOT_DISK" \
  --boot order=scsi0 \
  --serial0 socket >/dev/null
msg_ok "Attached EFI and root disk"

vm_resize_disk "scsi0" "$DISK_SIZE"
if [[ -n "${USB_DEVICE:-}" ]]; then
  msg_info "Attaching USB device ${USB_DEVICE}"
  qm set "$VMID" --usb0 "host=${USB_DEVICE}" >/dev/null
  msg_ok "Attached USB device ${USB_DEVICE}"
fi
set_description

# ==============================================================================
# START, WAIT FOR FIRST-BOOT INSTALL & SUMMARY
# ==============================================================================
vm_start_vm "MeshMonitor VM"
vm_wait_for_ip 180 || true

SETUP_DONE=""
SETUP_FAILED=""
MESHMONITOR_READY=""
if [[ "${START_VM:-yes}" == "yes" ]]; then
  if vm_wait_guest_agent "$VMID" 120; then
    msg_info "Waiting for MeshMonitor first-boot installation (this takes 1-5 minutes)"
    SETUP_DEADLINE=$((SECONDS + 900))
    while ((SECONDS < SETUP_DEADLINE)); do
      if vm_guest_exec "$VMID" 10 test -f "$MESHMONITOR_SETUP_MARKER" >/dev/null 2>&1; then
        SETUP_DONE="yes"
        break
      fi
      SVC_STATE=""
      if SVC_STATE="$(vm_guest_exec "$VMID" 10 systemctl show -p ActiveState --value meshmonitor-setup.service 2>/dev/null)"; then
        SVC_STATE="${SVC_STATE//$'\r'/}"
        if [[ "$SVC_STATE" == "failed" ]]; then
          SETUP_FAILED="yes"
          break
        fi
      fi
      sleep 5
    done

    if [[ "$SETUP_DONE" == "yes" ]]; then
      msg_ok "MeshMonitor first-boot installation completed"
    elif [[ "$SETUP_FAILED" == "yes" ]]; then
      msg_error "MeshMonitor first-boot installation failed (see /var/log/meshmonitor-setup.log inside the VM)"
    else
      msg_warn "MeshMonitor installation is still running after 15 minutes (see /var/log/meshmonitor-setup.log inside the VM)"
    fi
  else
    msg_warn "QEMU guest agent did not respond; cannot monitor first-boot installation progress"
  fi

  if [[ "$SETUP_DONE" == "yes" && -z "${VM_IP:-}" ]]; then
    vm_wait_for_ip 60 || true
  fi

  if [[ "$SETUP_DONE" == "yes" && -n "${VM_IP:-}" ]]; then
    msg_info "Waiting for MeshMonitor web UI at http://${VM_IP}:3001"
    if vm_wait_http "http://${VM_IP}:3001" 60; then
      MESHMONITOR_READY="yes"
      msg_ok "MeshMonitor is up at http://${VM_IP}:3001"
    else
      msg_warn "MeshMonitor did not respond on http://${VM_IP}:3001 yet (check: journalctl -u meshmonitor -f)"
    fi
  fi
fi

msg_warn "Debian nocloud console login: root (no password). Set a root password before exposing the VM."

vm_print_summary \
  "OS=${OS_DISPLAY}" \
  "USB Device=${USB_DEVICE}" \
  "Web Interface=http://${VM_IP:-<VM-IP>}:3001" \
  "Setup Unit=meshmonitor-setup.service" \
  "Setup Marker=${MESHMONITOR_SETUP_MARKER}"

if [[ "$MESHMONITOR_READY" == "yes" ]]; then
  vm_next_steps \
    "Open http://${VM_IP}:3001 (default login: admin / changeme)." \
    "Set a root password in the VM console before exposing it on your network." \
    "To pair a Bluetooth MeshCore or Meshtastic node, run 'meshmonitor-ble-setup' inside the VM." \
    "To update MeshMonitor later, run 'meshmonitor-update' (or re-run this script) inside the VM."
  vm_finish "MeshMonitor VM is ready at http://${VM_IP}:3001."
elif [[ "$SETUP_FAILED" == "yes" ]]; then
  vm_next_steps \
    "Inspect the setup log inside the VM: cat /var/log/meshmonitor-setup.log" \
    "After fixing the cause, retry setup: systemctl restart meshmonitor-setup.service"
  declare -f post_update_to_api >/dev/null 2>&1 && post_update_to_api "failed" "1"
  echo
  msg_error "VM created, but MeshMonitor first-boot setup failed. Check /var/log/meshmonitor-setup.log inside the VM.\n"
else
  vm_next_steps \
    "Monitor first-boot progress in the VM: tail -f /var/log/meshmonitor-setup.log" \
    "Open http://${VM_IP:-<VM-IP>}:3001 once setup finishes (default login: admin / changeme)." \
    "To update MeshMonitor later, run 'meshmonitor-update' (or re-run this script) inside the VM."
  vm_finish "VM created. MeshMonitor setup may still be finishing in the VM."
fi
