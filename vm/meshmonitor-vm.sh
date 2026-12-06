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

vm_start_script "Use Default Settings?\n\nDefaults:\n• Debian 13 (Trixie)\n• 2 CPU Cores\n• 2 GB RAM\n• 10 GB Disk" 14 58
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
  "Web Interface=http://${VM_IP:-<VM-IP>}:3001" \
  "Setup Unit=meshmonitor-setup.service" \
  "Setup Marker=${MESHMONITOR_SETUP_MARKER}"

if [[ "$MESHMONITOR_READY" == "yes" ]]; then
  vm_next_steps \
    "Open http://${VM_IP}:3001 (default login: admin / changeme)." \
    "Set a root password in the VM console before exposing it on your network." \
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
