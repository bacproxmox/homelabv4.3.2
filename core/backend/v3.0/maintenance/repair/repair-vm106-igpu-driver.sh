#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/utils/logging.sh"
start_log "repair-vm106-igpu-driver"
source "$ROOT_DIR/utils/env-loader.sh"
load_all_env
source "$ROOT_DIR/utils/remote.sh"
source "$ROOT_DIR/lib/vm-cloudinit-common.sh"

find_intel_igpu() {
  lspci -Dnn | awk '/VGA compatible controller|Display controller|3D controller/ && /Intel/ && /UHD Graphics|Raptor Lake|Alder Lake|Integrated Graphics/ {print $1; exit}'
}

pci_driver() {
  local pci="$1" driver
  driver="$(readlink -f "/sys/bus/pci/devices/$pci/driver" 2>/dev/null || true)"
  [[ -n "$driver" ]] && basename "$driver" || echo "none"
}

print_iommu_group() {
  local pci="$1" group dev addr driver
  group="$(readlink -f "/sys/bus/pci/devices/$pci/iommu_group" 2>/dev/null || true)"
  if [[ -z "$group" || ! -d "$group/devices" ]]; then
    echo "VM106 iGPU IOMMU group: missing"
    return 0
  fi
  echo "VM106 iGPU IOMMU group: $(basename "$group")"
  for dev in "$group"/devices/*; do
    [[ -e "$dev" ]] || continue
    addr="$(basename "$dev")"
    driver="$(pci_driver "$addr")"
    echo "  - $addr driver=$driver $(lspci -Dnn -s "$addr" 2>/dev/null || true)"
  done
}

igpu_vfio_ready() {
  local pci="$1" group dev addr driver blockers=0
  [[ "$(pci_driver "$pci")" == "vfio-pci" ]] || return 1
  group="$(readlink -f "/sys/bus/pci/devices/$pci/iommu_group" 2>/dev/null || true)"
  [[ -n "$group" && -d "$group/devices" ]] || return 1
  for dev in "$group"/devices/*; do
    [[ -e "$dev" ]] || continue
    addr="$(basename "$dev")"
    driver="$(pci_driver "$addr")"
    if [[ "$driver" != "none" && "$driver" != "vfio-pci" ]]; then
      blockers=$((blockers + 1))
    fi
  done
  [[ "$blockers" -eq 0 ]]
}

stop_if_running() {
  if qm status 106 2>/dev/null | grep -q running; then
    qm shutdown 106 --timeout 60 || qm stop 106 || true
  fi
}

ensure_vm106_hostpci() {
  local pci short
  pci="$(find_intel_igpu || true)"
  if [[ -z "$pci" ]]; then
    echo "VM106_IGPU_NOT_FOUND: Intel iGPU not found on host."
    exit 1
  fi

  print_iommu_group "$pci"
  if ! igpu_vfio_ready "$pci"; then
    echo "VM106_IGPU_HOST_VFIO_NOT_READY: $pci driver=$(pci_driver "$pci")"
    echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
    exit 1
  fi

  short="${pci#0000:}"
  if qm config 106 2>/dev/null | grep -q "^hostpci0:.*${short}"; then
    echo "VM106 hostpci0 already configured:"
    qm config 106 | grep '^hostpci0:' || true
    return 0
  fi

  echo "Attaching mandatory Intel iGPU to VM106: $short"
  stop_if_running
  qm set 106 --hostpci0 "$short,pcie=1,rombar=0,x-vga=0"
}

ensure_vm106_running() {
  local start_log
  if qm status 106 2>/dev/null | grep -q running; then
    return 0
  fi

  echo "Starting VM106 for mandatory guest iGPU driver repair."
  start_log="$(mktemp /tmp/homelabv4-vm106-driver-start.XXXXXX.log)"
  if qm start 106 >"$start_log" 2>&1; then
    cat "$start_log"
    rm -f "$start_log"
  else
    cat "$start_log"
    rm -f "$start_log"
    echo "VM106_IGPU_QEMU_START_FAILED"
    echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
    exit 1
  fi
  wait_for_agent 106 90 || true
  wait_ssh 106
}

wait_guest_package_system() {
  echo "Waiting for VM106 cloud-init and apt/dpkg locks before Intel GPU driver repair."
  rssh 106 'sudo bash -lc '"'"'
set -Eeuo pipefail

if command -v cloud-init >/dev/null 2>&1; then
  deadline=$((SECONDS + 1800))
  while true; do
    status="$(cloud-init status 2>/dev/null || true)"
    echo "cloud-init: ${status:-unknown}"
    if echo "$status" | grep -q "status: done"; then
      break
    fi
    if echo "$status" | grep -q "status: error"; then
      echo "cloud-init reported error; showing details and continuing to apt diagnostics."
      cloud-init status --long || true
      journalctl -u cloud-final --no-pager -n 120 || true
      break
    fi
    if (( SECONDS >= deadline )); then
      echo "VM106_CLOUD_INIT_TIMEOUT: cloud-init did not finish before Intel GPU driver repair timeout."
      cloud-init status --long || true
      journalctl -u cloud-final --no-pager -n 160 || true
      exit 1
    fi
    echo "Waiting 15s for VM106 cloud-init to finish before apt driver work."
    sleep 15
  done
fi

deadline=$((SECONDS + 900))
while true; do
  if command -v fuser >/dev/null 2>&1 && fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/cache/apt/archives/lock /var/lib/apt/lists/lock >/dev/null 2>&1; then
    busy=1
  elif pgrep -x apt >/dev/null 2>&1 || pgrep -x apt-get >/dev/null 2>&1 || pgrep -x dpkg >/dev/null 2>&1 || pgrep -x unattended-upgrade >/dev/null 2>&1; then
    busy=1
  else
    busy=0
  fi

  if [[ "$busy" == "0" ]]; then
    break
  fi
  if (( SECONDS >= deadline )); then
    echo "VM106_APT_LOCK_TIMEOUT: apt/dpkg stayed busy too long."
    ps -eo pid,ppid,stat,comm,args | grep -E "apt|apt-get|dpkg|unattended" | grep -v grep || true
    exit 1
  fi
  echo "Waiting 10s for VM106 apt/dpkg lock to clear."
  ps -eo pid,ppid,stat,comm,args | grep -E "apt|apt-get|dpkg|unattended" | grep -v grep || true
  sleep 10
done

dpkg --configure -a
'"'"''
}

install_guest_driver_stack() {
  echo "Installing/checking mandatory VM106 Intel iGPU guest driver stack."
  rssh 106 'sudo bash -lc '"'"'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "== VM106 kernel and GPU before repair =="
uname -a
cat /etc/os-release 2>/dev/null | sed -n "1,6p" || true
lspci -nnk | grep -EA8 "VGA|Display|3D|Intel|Raptor Lake|UHD|i915|xe" || true
echo
echo "modinfo i915: $(modinfo i915 >/dev/null 2>&1 && echo available || echo missing)"
echo "modinfo xe: $(modinfo xe >/dev/null 2>&1 && echo available || echo missing)"
lsmod | grep -E "(^i915|^xe|drm)" || true
ls -lah /dev/dri 2>/dev/null || true
dmesg -T 2>/dev/null | grep -Ei "i915|xe|drm|firmware|guc|huc|renderD128" | tail -120 || true

apt_install() {
  echo
  echo "APT install: $*"
  timeout "${HOMELABV4_APT_INSTALL_TIMEOUT:-1800}" apt-get -o DPkg::Lock::Timeout=900 install -y "$@"
}

apt_install_optional() {
  echo
  echo "APT optional install: $*"
  timeout "${HOMELABV4_APT_INSTALL_TIMEOUT:-1800}" apt-get -o DPkg::Lock::Timeout=900 install -y "$@" || true
}

echo
echo "== VM106 Intel GPU apt repair =="
apt-get update
apt_install pciutils kmod linux-firmware vainfo intel-gpu-tools
apt_install linux-generic
current_extra="linux-modules-extra-$(uname -r)"
if apt-cache show "$current_extra" >/dev/null 2>&1; then
  apt_install_optional "$current_extra"
else
  echo "Current kernel extra modules package is not available: $current_extra"
  echo "linux-generic installed/kept the newest compatible kernel; VM106 will reboot before retest if /dev/dri is still missing."
fi
if apt-cache show intel-media-va-driver-non-free >/dev/null 2>&1; then
  apt_install_optional intel-media-va-driver-non-free
else
  apt_install_optional intel-media-va-driver
fi
apt_install_optional va-driver-all mesa-va-drivers

modprobe i915 || true
modprobe xe || true

echo
echo "== VM106 GPU after package repair =="
lspci -nnk | grep -EA8 "VGA|Display|3D|Intel|Raptor Lake|UHD|i915|xe" || true
echo "modinfo i915: $(modinfo i915 >/dev/null 2>&1 && echo available || echo missing)"
echo "modinfo xe: $(modinfo xe >/dev/null 2>&1 && echo available || echo missing)"
lsmod | grep -E "(^i915|^xe|drm)" || true
ls -lah /dev/dri 2>/dev/null || true
dmesg -T 2>/dev/null | grep -Ei "i915|xe|drm|firmware|guc|huc|renderD128" | tail -160 || true
'"'"''
}

ensure_gpu_compose_overrides() {
  echo "Ensuring VM106 Docker GPU overrides where media services already exist."
  rssh 106 'sudo bash -lc '"'"'
set -Eeuo pipefail
if [[ ! -e /dev/dri/renderD128 ]]; then
  echo "Skipping Docker GPU overrides because /dev/dri/renderD128 is missing."
  exit 0
fi

VIDEO_GID="$(getent group video | cut -d: -f3 || true)"
RENDER_GID="$(getent group render | cut -d: -f3 || true)"
VIDEO_GID="${VIDEO_GID:-44}"
RENDER_GID="${RENDER_GID:-109}"
echo "VM106 GPU groups: video=$VIDEO_GID render=$RENDER_GID"

if id bacmaster >/dev/null 2>&1; then
  usermod -aG video,render bacmaster || true
fi

if [[ -d /opt/homelab/jellyfin ]]; then
  cat >/opt/homelab/jellyfin/docker-compose.override.yml <<EOF
services:
  jellyfin:
    devices:
      - /dev/dri:/dev/dri
    group_add:
      - "$VIDEO_GID"
      - "$RENDER_GID"
EOF
  echo "Jellyfin GPU override written."
  if [[ -f /opt/homelab/jellyfin/docker-compose.yml ]] && command -v docker >/dev/null 2>&1; then
    (cd /opt/homelab/jellyfin && docker compose up -d --force-recreate) || true
  fi
fi

if [[ -d /opt/homelab/immich ]]; then
  cat >/opt/homelab/immich/docker-compose.override.yml <<EOF
services:
  immich-server:
    devices:
      - /dev/dri:/dev/dri
    group_add:
      - "$VIDEO_GID"
      - "$RENDER_GID"
EOF
  echo "Immich GPU override written."
  if [[ -f /opt/homelab/immich/docker-compose.yml ]] && command -v docker >/dev/null 2>&1; then
    (cd /opt/homelab/immich && docker compose up -d --force-recreate immich-server) || true
  fi
fi

if [[ -d /opt/homelab/ollama ]]; then
  cat >/opt/homelab/ollama/docker-compose.override.yml <<EOF
services:
  ollama:
    devices:
      - /dev/dri:/dev/dri
    group_add:
      - "$VIDEO_GID"
      - "$RENDER_GID"
EOF
  echo "Ollama GPU override written."
  if [[ -f /opt/homelab/ollama/docker-compose.yml ]] && command -v docker >/dev/null 2>&1; then
    (cd /opt/homelab/ollama && docker compose up -d --force-recreate ollama) || true
  fi
fi
'"'"''
}

reboot_and_retest_if_needed() {
  if rssh 106 'test -e /dev/dri/renderD128' >/dev/null 2>&1; then
    return 0
  fi

  echo "VM106 /dev/dri/renderD128 is missing; rebooting VM106 once after driver/kernel package install."
  qm reboot 106 || qm reset 106
  wait_for_agent 106 120 || true
  wait_ssh 106
  rssh 106 'sudo bash -lc '"'"'
modprobe i915 || true
modprobe xe || true
echo "Kernel after reboot: $(uname -r)"
lspci -nnk | grep -EA8 "VGA|Display|3D|Intel|Raptor Lake|UHD|i915|xe" || true
lsmod | grep -E "(^i915|^xe|drm)" || true
ls -lah /dev/dri 2>/dev/null || true
dmesg -T 2>/dev/null | grep -Ei "i915|xe|drm|firmware|guc|huc|renderD128" | tail -160 || true
'"'"''
}

echo "Starting mandatory VM106 iGPU guest driver repair."
ensure_vm106_hostpci
ensure_vm106_running
wait_guest_package_system
install_guest_driver_stack
reboot_and_retest_if_needed

if rssh 106 'test -e /dev/dri/renderD128' >/dev/null 2>&1; then
  echo "VM106_GPU_READY: /dev/dri/renderD128 is available."
  rssh 106 'vainfo --display drm --device /dev/dri/renderD128 || true'
  ensure_gpu_compose_overrides
  echo "VM106_GUEST_DRIVER_READY"
else
  echo "VM106_GPU_REPAIR_NEEDED: /dev/dri/renderD128 is still missing after mandatory repair."
  echo "Media/AI service installation is blocked until VM106 Intel iGPU guest drivers are ready."
  echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
  echo "REPAIR_HINT repair.vm106_igpu_driver"
  exit 1
fi
