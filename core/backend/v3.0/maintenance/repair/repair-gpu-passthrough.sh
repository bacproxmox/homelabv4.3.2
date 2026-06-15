#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/utils/logging.sh"; start_log "repair-gpu-passthrough"
source "$ROOT_DIR/utils/env-loader.sh"; load_all_env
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

find_nvidia_gpu() {
  lspci -Dnn | awk '/VGA compatible controller|3D controller/ && /NVIDIA/ {print $1; exit}'
}

find_nvidia_audio() {
  local gpu="$1" base audio
  base="${gpu%.*}"
  audio="${base}.1"
  lspci -Dnn -s "$audio" | grep -qi 'NVIDIA.*Audio' && echo "$audio" || true
}

find_jmicron_sata() {
  lspci -Dnn | awk 'BEGIN{IGNORECASE=1} /SATA controller|AHCI/ && /JMicron|JMB|JMS|JMB58|JMS58|JMB585|JMB582/ {print $1}' | sort -u
}

stop_if_running() {
  local vm="$1"
  if qm status "$vm" 2>/dev/null | grep -q running; then
    qm shutdown "$vm" --timeout 60 || qm stop "$vm" || true
  fi
}

start_and_wait() {
  local vm="$1"
  qm start "$vm"
  wait_for_agent "$vm" 80 || true
  wait_ssh "$vm"
}

attach_vm106() {
  local pci short repair rc start_log
  pci="$(find_intel_igpu || true)"
  [[ -n "$pci" ]] || { echo "Intel iGPU not found."; return 1; }
  if ! igpu_vfio_ready "$pci"; then
    echo "VM106_IGPU_HOST_VFIO_NOT_READY: $pci driver=$(pci_driver "$pci")"
    echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
    repair="$ROOT_DIR/maintenance/repair/repair-vm106-igpu-host-vfio.sh"
    set +e
    bash "$repair"
    rc=$?
    set -e
    [[ "$rc" -eq 194 ]] && exit 194
    [[ "$rc" -eq 0 ]] || return "$rc"
    igpu_vfio_ready "$pci" || {
      echo "VM106_IGPU_BLOCKED: host VFIO repair completed, but iGPU is still not ready."
      return 1
    }
  fi
  short="${pci#0000:}"
  echo "VM106 mandatory iGPU attach: $short"
  stop_if_running 106
  qm set 106 --hostpci0 "$short,pcie=1,rombar=0,x-vga=0"
  start_log="$(mktemp /tmp/homelabv4-gpu-repair-vm106-start.XXXXXX.log)"
  if qm start 106 >"$start_log" 2>&1; then
    cat "$start_log"
    rm -f "$start_log"
  else
    cat "$start_log"
    rm -f "$start_log"
    echo "VM106_IGPU_QEMU_START_FAILED"
    echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
    return 1
  fi
  wait_for_agent 106 90 || true
  wait_ssh 106
}

fix_vm106_driver() {
  echo "Running mandatory VM106 Intel iGPU guest driver repair."
  bash "$ROOT_DIR/maintenance/repair/repair-vm106-igpu-driver.sh"
}

attach_vm107_hardware() {
  local gpu audio short audio_short idx=2 pci count=0
  gpu="$(find_nvidia_gpu || true)"
  if [[ -n "$gpu" ]]; then
    short="${gpu#0000:}"
    echo "VM107 NVIDIA attach: $short"
    qm set 107 --hostpci0 "$short,pcie=1" || true
    audio="$(find_nvidia_audio "$gpu" || true)"
    if [[ -n "$audio" ]]; then
      audio_short="${audio#0000:}"
      qm set 107 --hostpci1 "$audio_short,pcie=1" || echo "NVIDIA audio attach skipped or failed."
    fi
  else
    echo "NVIDIA GPU not found."
  fi

  while read -r pci; do
    [[ -n "$pci" ]] || continue
    short="${pci#0000:}"
    echo "VM107 JMicron/JMB/JMS SATA attach hostpci${idx}: $short"
    qm set 107 --hostpci${idx} "$short,pcie=1" || true
    idx=$((idx + 1))
    count=$((count + 1))
  done < <(find_jmicron_sata)

  [[ "$count" -gt 0 ]] && echo "VM107 JMicron controller count: $count" || echo "JMicron/JMB/JMS SATA controller not found."
}

fix_vm107_driver_and_disks() {
  echo "Checking VM107 NVIDIA/JMicron/Chia disks."
  wait_ssh 107
  rssh 107 'lspci -nn | grep -Ei "nvidia|jmicron|jmb|jms|sata|ahci|vga|3d" || true; nvidia-smi || true; find /dev/disk/by-id -maxdepth 1 -type l | grep -Ei "TOSHIBA_HDWG|HDWG180|HDWG480" | sort || true; lsblk -o NAME,SIZE,MODEL,SERIAL,TYPE,TRAN,MOUNTPOINTS || true'
  bash "$ROOT_DIR/maintenance/repair/repair-chia-plot-disks.sh" || true
}

echo "Starting GPU + Chia hardware passthrough repair."
attach_vm106
fix_vm106_driver
stop_if_running 107
attach_vm107_hardware || true
start_and_wait 107
fix_vm107_driver_and_disks || true

echo "GPU/Chia passthrough repair completed."
