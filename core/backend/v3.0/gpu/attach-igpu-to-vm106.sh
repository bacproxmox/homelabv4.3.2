#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SCRIPT_DIR/utils/logging.sh"
start_log "attach-igpu-vm106"
source "$SCRIPT_DIR/lib/vm-cloudinit-common.sh"

require_root
VMID=106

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

GPU="$(find_pci_by_regex 'VGA compatible controller.*Intel|Display controller.*Intel|Raptor Lake.*Graphics|UHD Graphics')"
[[ -n "$GPU" ]] || { echo "ERROR: Intel iGPU not found."; lspci -nn | grep -Ei 'vga|display|3d'; exit 1; }

if ! igpu_vfio_ready "$GPU"; then
  echo "VM106_IGPU_HOST_VFIO_NOT_READY: $GPU driver=$(pci_driver "$GPU")"
  echo "Run repair.vm106_igpu_host_vfio first. VM106 mandatory GPU install remains blocked."
  echo "Manual emergency bypass, not applied automatically: qm stop 106 || true; qm set 106 --delete hostpci0"
  exit 1
fi

GPU_SHORT="$(pci_short "$GPU")"
echo "VM106 iGPU passthrough: $GPU_SHORT"
qm set "$VMID" --hostpci0 "$GPU_SHORT,pcie=1,rombar=0,x-vga=0"
echo "VM106 iGPU attached."
