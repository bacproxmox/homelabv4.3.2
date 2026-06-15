#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/utils/logging.sh"
start_log "repair-vm106-igpu-host-vfio"

STATE="${HOMELABV4_STATE:-/opt/homelabv4/state}"
DONE="$STATE/vm106-igpu-host-vfio.done"
MARKER="$STATE/vm106-igpu-host-vfio-reboot.env"
REBOOT_EXIT_CODE=194

say() { printf '%s\n' "$*"; }

need_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    say "ERROR: VM106 iGPU host VFIO repair must run as root."
    exit 1
  fi
}

current_boot_id() {
  cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown
}

backup_file() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  mkdir -p /root/homelab-backups/vm106-igpu-vfio
  cp -a "$file" "/root/homelab-backups/vm106-igpu-vfio/$(basename "$file").backup.$(date +%Y%m%d-%H%M%S)" || true
}

find_intel_igpu() {
  lspci -Dnn | awk '/VGA compatible controller|Display controller|3D controller/ && /Intel/ && /UHD Graphics|Raptor Lake|Alder Lake|Integrated Graphics/ {print $1; exit}'
}

pci_driver() {
  local pci="$1" driver
  driver="$(readlink -f "/sys/bus/pci/devices/$pci/driver" 2>/dev/null || true)"
  [[ -n "$driver" ]] && basename "$driver" || echo "none"
}

pci_id() {
  local pci="$1"
  lspci -Dnn -s "$pci" 2>/dev/null | sed -nE 's/.*\[([0-9a-fA-F]{4}:[0-9a-fA-F]{4})\].*/\1/p' | tail -1 | tr 'A-F' 'a-f'
}

print_iommu_group() {
  local pci="$1" group dev addr driver
  group="$(readlink -f "/sys/bus/pci/devices/$pci/iommu_group" 2>/dev/null || true)"
  if [[ -z "$group" || ! -d "$group/devices" ]]; then
    say "VM106 iGPU IOMMU group: missing"
    return 0
  fi
  say "VM106 iGPU IOMMU group: $(basename "$group")"
  for dev in "$group"/devices/*; do
    [[ -e "$dev" ]] || continue
    addr="$(basename "$dev")"
    driver="$(pci_driver "$addr")"
    say "  - $addr driver=$driver $(lspci -Dnn -s "$addr" 2>/dev/null || true)"
  done
}

group_blockers() {
  local pci="$1" group dev addr driver
  group="$(readlink -f "/sys/bus/pci/devices/$pci/iommu_group" 2>/dev/null || true)"
  [[ -n "$group" && -d "$group/devices" ]] || {
    say "iommu-group-missing"
    return 0
  }
  for dev in "$group"/devices/*; do
    [[ -e "$dev" ]] || continue
    addr="$(basename "$dev")"
    [[ "$addr" == "$pci" ]] && continue
    driver="$(pci_driver "$addr")"
    if [[ "$driver" != "none" && "$driver" != "vfio-pci" ]]; then
      say "$addr driver=$driver $(lspci -Dnn -s "$addr" 2>/dev/null || true)"
    fi
  done
}

vfio_group_ready() {
  local pci="$1" blockers
  [[ "$(pci_driver "$pci")" == "vfio-pci" ]] || return 1
  blockers="$(group_blockers "$pci" || true)"
  [[ -z "$blockers" ]]
}

normalize_cmdline() {
  python3 - "$1" "$2" <<'PY'
import sys

line = sys.argv[1].strip()
igpu_id = sys.argv[2].lower()
ids = []
init_blacklist = []
module_blacklist = []
out = []

def add_unique(items, value):
    if value and value not in items:
        items.append(value)

for part in line.split():
    if part.startswith("intel_iommu=") or part.startswith("iommu="):
        continue
    if part.startswith("vfio-pci.ids="):
        for item in [x.strip().lower() for x in part.split("=", 1)[1].split(",") if x.strip()]:
            add_unique(ids, item)
        continue
    if part.startswith("initcall_blacklist="):
        for item in [x.strip() for x in part.split("=", 1)[1].split(",") if x.strip()]:
            add_unique(init_blacklist, item)
        continue
    if part.startswith("modprobe.blacklist="):
        for item in [x.strip() for x in part.split("=", 1)[1].split(",") if x.strip()]:
            add_unique(module_blacklist, item)
        continue
    if part in {"video=efifb:off", "video=simplefb:off", "video=vesafb:off"}:
        continue
    out.append(part)

for required_id in [igpu_id]:
    add_unique(ids, required_id)

add_unique(init_blacklist, "sysfb_init")
for module in ["i915", "xe"]:
    add_unique(module_blacklist, module)

out.extend(["intel_iommu=on", "iommu=pt"])
if ids:
    out.append("vfio-pci.ids=" + ",".join(ids))
if module_blacklist:
    out.append("modprobe.blacklist=" + ",".join(module_blacklist))
if init_blacklist:
    out.append("initcall_blacklist=" + ",".join(init_blacklist))
out.extend(["video=efifb:off", "video=simplefb:off", "video=vesafb:off"])
print(" ".join(out).strip())
PY
}

configure_systemd_boot() {
  local id="$1" file="/etc/kernel/cmdline" old new
  [[ -f "$file" ]] || return 1
  backup_file "$file"
  old="$(tr '\n' ' ' < "$file" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"
  new="$(normalize_cmdline "$old" "$id")"
  if [[ "$new" != "$old" ]]; then
    printf '%s\n' "$new" > "$file"
    say "Updated $file for VM106 iGPU VFIO binding."
    return 2
  fi
  say "$file already contains VM106 iGPU VFIO binding."
  return 0
}

configure_grub() {
  local id="$1" file="/etc/default/grub"
  [[ -f "$file" ]] || return 1
  backup_file "$file"
  python3 - "$file" "$id" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
igpu_id = sys.argv[2].lower()
text = path.read_text()
pattern = re.compile(r'^(GRUB_CMDLINE_LINUX_DEFAULT=)(["\'])(.*?)(\2)$', re.M)
match = pattern.search(text)

def normalize(line: str) -> str:
    ids = []
    init_blacklist = []
    module_blacklist = []
    out = []
    def add_unique(items, value):
        if value and value not in items:
            items.append(value)

    for part in line.split():
        if part.startswith("intel_iommu=") or part.startswith("iommu="):
            continue
        if part.startswith("vfio-pci.ids="):
            for item in [x.strip().lower() for x in part.split("=", 1)[1].split(",") if x.strip()]:
                add_unique(ids, item)
            continue
        if part.startswith("initcall_blacklist="):
            for item in [x.strip() for x in part.split("=", 1)[1].split(",") if x.strip()]:
                add_unique(init_blacklist, item)
            continue
        if part.startswith("modprobe.blacklist="):
            for item in [x.strip() for x in part.split("=", 1)[1].split(",") if x.strip()]:
                add_unique(module_blacklist, item)
            continue
        if part in {"video=efifb:off", "video=simplefb:off", "video=vesafb:off"}:
            continue
        out.append(part)
    add_unique(ids, igpu_id)
    add_unique(init_blacklist, "sysfb_init")
    for module in ["i915", "xe"]:
        add_unique(module_blacklist, module)
    out.extend(["intel_iommu=on", "iommu=pt"])
    if ids:
        out.append("vfio-pci.ids=" + ",".join(ids))
    if module_blacklist:
        out.append("modprobe.blacklist=" + ",".join(module_blacklist))
    if init_blacklist:
        out.append("initcall_blacklist=" + ",".join(init_blacklist))
    out.extend(["video=efifb:off", "video=simplefb:off", "video=vesafb:off"])
    return " ".join(out)

changed = False
if match:
    old = match.group(3)
    new = normalize(old)
    if new != old:
        text = pattern.sub(lambda m: f'{m.group(1)}{m.group(2)}{new}{m.group(4)}', text, count=1)
        changed = True
else:
    text = text.rstrip() + f'\nGRUB_CMDLINE_LINUX_DEFAULT="{normalize("")}"\n'
    changed = True

if changed:
    path.write_text(text)
print("changed" if changed else "unchanged")
PY
}

write_modules() {
  local file="/etc/modules-load.d/homelab-vfio.conf"
  local desired=$'vfio\nvfio_iommu_type1\nvfio_pci\n'
  if [[ -f "$file" ]] && [[ "$(cat "$file")"$'\n' == "$desired" ]]; then
    say "$file already contains VFIO modules."
    return 0
  fi
  backup_file "$file"
  printf '%s' "$desired" > "$file"
  say "Wrote $file."
  return 2
}

write_modprobe() {
  local id="$1" file="/etc/modprobe.d/homelab-vm106-igpu-vfio.conf"
  local desired
  desired=$(cat <<EOF
options vfio-pci ids=$id disable_vga=1
blacklist i915
blacklist xe
softdep i915 pre: vfio-pci
softdep xe pre: vfio-pci
EOF
)
  if [[ -f "$file" ]] && [[ "$(cat "$file")" == "$desired" ]]; then
    say "$file already contains VM106 iGPU VFIO binding."
    return 0
  fi
  backup_file "$file"
  printf '%s\n' "$desired" > "$file"
  say "Wrote $file."
  return 2
}

refresh_bootloader() {
  local mode="$1"
  update-initramfs -u -k all || true
  if [[ "$mode" == "systemd-boot" ]]; then
    proxmox-boot-tool refresh
  else
    update-grub
  fi
}

stop_vm106_if_running() {
  if qm status 106 2>/dev/null | grep -q running; then
    say "Stopping VM106 before host iGPU VFIO bind."
    qm shutdown 106 --timeout 60 || qm stop 106 || true
  fi
}

try_runtime_bind() {
  local pci="$1" id="$2" vendor device driver
  vendor="${id%%:*}"
  device="${id##*:}"
  driver="$(pci_driver "$pci")"
  if [[ "$driver" == "vfio-pci" ]]; then
    return 0
  fi

  stop_vm106_if_running
  modprobe vfio-pci || true
  if [[ "$driver" != "none" ]]; then
    say "Unbinding $pci from host driver $driver."
    printf '%s' "$pci" > "/sys/bus/pci/devices/$pci/driver/unbind" 2>/dev/null || true
  fi
  printf '%s %s' "$vendor" "$device" > /sys/bus/pci/drivers/vfio-pci/new_id 2>/dev/null || true
  printf '%s' "$pci" > /sys/bus/pci/drivers/vfio-pci/bind 2>/dev/null || true
  sleep 1
  [[ "$(pci_driver "$pci")" == "vfio-pci" ]]
}

write_done() {
  mkdir -p "$STATE"
  {
    echo "completedAt=$(date -Iseconds)"
    echo "bootId=$(current_boot_id)"
    echo "kernel=$(uname -r)"
    echo "cmdline=$(cat /proc/cmdline 2>/dev/null || true)"
    echo "igpuPci=${IGPU_PCI:-}"
    echo "igpuId=${IGPU_ID:-}"
    echo "igpuDriver=$(pci_driver "${IGPU_PCI:-}" 2>/dev/null || true)"
  } > "$DONE"
}

request_reboot() {
  mkdir -p "$STATE"
  {
    echo "REBOOT_REQUESTED_AT=$(date -Iseconds)"
    echo "REBOOT_REQUESTED_BOOT_ID=$(current_boot_id)"
    echo "IGPU_PCI=${IGPU_PCI:-}"
    echo "IGPU_ID=${IGPU_ID:-}"
  } > "$MARKER"
  say
  say "PROXMOX_REBOOT_REQUESTED"
  say "VM106 iGPU VFIO host binding needs a Proxmox reboot."
  say "After the host comes back, reopen the tunnel and resume Smart Install or Hizli Kur."
  sync || true
  ( sleep 8; systemctl reboot ) >/tmp/homelabv4-vm106-igpu-vfio-reboot.log 2>&1 &
  exit "$REBOOT_EXIT_CODE"
}

need_root
mkdir -p "$STATE"

IGPU_PCI="$(find_intel_igpu || true)"
if [[ -z "$IGPU_PCI" ]]; then
  say "VM106_IGPU_NOT_FOUND: Intel iGPU not detected on host."
  exit 1
fi
IGPU_ID="$(pci_id "$IGPU_PCI")"
if [[ -z "$IGPU_ID" ]]; then
  say "VM106_IGPU_ID_NOT_FOUND: could not parse PCI id for $IGPU_PCI."
  lspci -Dnn -s "$IGPU_PCI" || true
  exit 1
fi
export IGPU_PCI IGPU_ID

say "Homelabv4 VM106 iGPU host VFIO repair"
say "Current kernel: $(uname -r)"
say "Current cmdline: $(cat /proc/cmdline 2>/dev/null || true)"
say "Intel iGPU: $IGPU_PCI id=$IGPU_ID driver=$(pci_driver "$IGPU_PCI")"
print_iommu_group "$IGPU_PCI"

if [[ -f "$MARKER" ]]; then
  # shellcheck disable=SC1090
  source "$MARKER" || true
  if [[ "${REBOOT_REQUESTED_BOOT_ID:-}" != "$(current_boot_id)" ]]; then
    say "Detected reboot after VM106 iGPU VFIO setup request."
    rm -f "$MARKER"
    if vfio_group_ready "$IGPU_PCI"; then
      write_done
      say "VM106_IGPU_HOST_VFIO_READY: $IGPU_PCI is bound to vfio-pci."
      exit 0
    fi
    say "ERROR: reboot happened, but VM106 iGPU is still not VFIO-ready."
    print_iommu_group "$IGPU_PCI"
    exit 1
  fi
fi

blockers="$(group_blockers "$IGPU_PCI" || true)"
if [[ -n "$blockers" ]]; then
  say "VM106_IGPU_GROUP_NOT_CLEAN: another device in the same IOMMU group is still owned by the host."
  say "$blockers"
  say "VM106 mandatory GPU install is blocked until this IOMMU group is clean."
  say "Manual emergency bypass, not applied automatically: qm stop 106 || true; qm set 106 --delete hostpci0"
  exit 1
fi

changed=0
boot_mode="grub"
if [[ -f /etc/kernel/cmdline ]] && command -v proxmox-boot-tool >/dev/null 2>&1 && proxmox-boot-tool status >/dev/null 2>&1; then
  boot_mode="systemd-boot"
  set +e
  configure_systemd_boot "$IGPU_ID"
  rc=$?
  set -e
  [[ "$rc" -eq 2 ]] && changed=1
else
  grub_result="$(configure_grub "$IGPU_ID" || true)"
  say "GRUB config: $grub_result"
  [[ "$grub_result" == "changed" ]] && changed=1
fi

set +e
write_modules
module_rc=$?
write_modprobe "$IGPU_ID"
modprobe_rc=$?
set -e
[[ "$module_rc" -eq 2 || "$modprobe_rc" -eq 2 ]] && changed=1

if [[ "$changed" -eq 1 ]]; then
  say "Refreshing bootloader mode: $boot_mode"
  refresh_bootloader "$boot_mode"
  request_reboot
fi

if try_runtime_bind "$IGPU_PCI" "$IGPU_ID" && vfio_group_ready "$IGPU_PCI"; then
  say "VM106_IGPU_HOST_VFIO_READY: $IGPU_PCI is bound to vfio-pci."
  say "QEMU start remains the authority; VM106 install will attach hostpci0 and test it."
  write_done
  exit 0
fi

say "VM106_IGPU_HOST_VFIO_REBOOT_NEEDED: runtime bind did not succeed."
if [[ "$changed" -eq 1 ]]; then
  request_reboot
fi

say "ERROR: VM106 iGPU is still busy and no new boot config change was made."
say "Current driver: $(pci_driver "$IGPU_PCI")"
say "Try rebooting Proxmox, then run this repair again."
exit 1
