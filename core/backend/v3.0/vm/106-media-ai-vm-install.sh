#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$REPO_ROOT/utils/logging.sh"
start_log "vm-106-docker-media"
source "$REPO_ROOT/lib/vm-cloudinit-common.sh"
source "$REPO_ROOT/utils/remote.sh"

MEDIA_VM_STORAGE="${MEDIA_VM_STORAGE:-nvme-vm-two}"
VM106_DISK_SIZE="${VM106_DISK_SIZE:-512G}"
VM106_RAM_MB="${VM106_RAM_MB:-65536}"
VM106_BALLOON_MB="${VM106_BALLOON_MB:-32768}"
VM106_ZRAM_MB="${VM106_ZRAM_MB:-8192}"
VM106_CORES="${VM106_CORES:-8}"
REBOOT_EXIT_CODE="${REBOOT_EXIT_CODE:-194}"
export VM106_BALLOON_MB VM106_ZRAM_MB

if ! pvesm status 2>/dev/null | awk '{print $1}' | grep -qx "$MEDIA_VM_STORAGE"; then
  echo "ERROR: VM106 storage not found: $MEDIA_VM_STORAGE"
  echo "Expected Homelab storage: nvme-vm-two."
  echo "Run storage normalize before VM106 install."
  exit 1
fi
VM_STORAGE="$MEDIA_VM_STORAGE"
export VM_STORAGE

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

manual_emergency_hint() {
  cat <<'EOF'

Manual emergency recovery, not applied automatically:
  qm stop 106 || true
  qm set 106 --delete hostpci0
  qm start 106

This bypasses the mandatory VM106 GPU gate and should only be used if you explicitly decide to continue without Intel iGPU passthrough.
EOF
}

attach_igpu_to_vm106() {
  local pci short
  pci="$(find_intel_igpu || true)"
  if [[ -z "$pci" ]]; then
    echo "VM106_IGPU_NOT_FOUND: Intel iGPU was not detected on the Proxmox host."
    echo "VM106_IGPU_BLOCKED"
    manual_emergency_hint
    return 1
  fi

  print_iommu_group "$pci"
  if ! igpu_vfio_ready "$pci"; then
    echo "VM106_IGPU_HOST_VFIO_NOT_READY: $pci driver=$(pci_driver "$pci")"
    echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
    return 1
  fi

  short="${pci#0000:}"
  echo "Attaching mandatory VM106 Intel iGPU passthrough: $short"
  qm set 106 --hostpci0 "$short,pcie=1,rombar=0,x-vga=0"
}

try_start_vm106_with_gpu() {
  local start_log
  start_log="$(mktemp /tmp/homelabv4-vm106-start.XXXXXX.log)"
  if qm status 106 2>/dev/null | grep -q running; then
    echo "Stopping VM106 before mandatory iGPU start test."
    qm shutdown 106 --timeout 60 || qm stop 106 || true
  fi

  attach_igpu_to_vm106 || return 1

  echo "Starting VM106 with mandatory Intel iGPU passthrough."
  if qm start 106 >"$start_log" 2>&1; then
    cat "$start_log"
    rm -f "$start_log"
    echo "VM106_IGPU_ATTACHED: QEMU start succeeded with hostpci0."
    return 0
  fi

  cat "$start_log"
  rm -f "$start_log"
  echo "VM106_IGPU_QEMU_START_FAILED"
  echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
  return 1
}

run_host_vfio_repair() {
  local repair="$REPO_ROOT/maintenance/repair/repair-vm106-igpu-host-vfio.sh" rc
  if [[ ! -x "$repair" ]]; then
    echo "ERROR: repair script not found or not executable: $repair"
    return 1
  fi

  echo "VM106_IGPU_REPAIR_REQUIRED: running host VFIO repair before retry."
  set +e
  bash "$repair"
  rc=$?
  set -e
  if [[ "$rc" -eq "$REBOOT_EXIT_CODE" ]]; then
    echo "VM106_IGPU_REBOOT_REQUIRED: host VFIO repair requested Proxmox reboot."
    exit "$REBOOT_EXIT_CODE"
  fi
  if [[ "$rc" -ne 0 ]]; then
    echo "VM106_IGPU_HOST_REPAIR_FAILED: repair.vm106_igpu_host_vfio exited with $rc."
    return "$rc"
  fi
  echo "VM106_IGPU_HOST_REPAIR_DONE: retrying QEMU passthrough start."
}

validate_vm106_boot_ready() {
  echo "VM106 GPU-attached boot validation starting."
  wait_for_agent 106 90 || true
  wait_ssh 106 || {
    echo "VM106_IGPU_BLOCKED: VM106 started with iGPU, but SSH did not become ready."
    return 1
  }
  rssh 106 'lspci -nnk | grep -EA6 "VGA|Display|3D|Intel|Raptor Lake|UHD|i915|xe" || true; ls -lah /dev/dri 2>/dev/null || true' || true
  echo "VM106_IGPU_ATTACHED: guest booted with Intel iGPU visible enough for driver repair."
}

AUTO_START=0
create_ubuntu_vm 106 "docker-media" "192.168.50.106/24" "$VM106_RAM_MB" "$VM106_CORES" "$VM106_DISK_SIZE" "yes" "media,tankphotos,privatephotos,ollama"

if ! try_start_vm106_with_gpu; then
  run_host_vfio_repair || {
    echo "VM106_IGPU_BLOCKED: host VFIO repair failed."
    manual_emergency_hint
    exit 1
  }
  if ! try_start_vm106_with_gpu; then
    echo "VM106_IGPU_BLOCKED: QEMU still cannot start VM106 with Intel iGPU passthrough after host repair."
    manual_emergency_hint
    exit 1
  fi
fi

validate_vm106_boot_ready
echo "VM106 mandatory iGPU passthrough gate passed. Next step must verify guest /dev/dri/renderD128."
