#!/usr/bin/env bash
set -Eeuo pipefail

STATE="${HOMELABV4_STATE:-/opt/homelabv4/state}"
OUT="$STATE/iommu-preflight.json"
mkdir -p "$STATE"

cmdline="$(cat /proc/cmdline 2>/dev/null || true)"
group_count="$(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
dmar_summary="$(dmesg -T 2>/dev/null | grep -Ei 'DMAR|IOMMU|remapping' | tail -40 || true)"
pci_summary="$(lspci -Dnnk 2>/dev/null | grep -EA4 'VGA compatible controller|Display controller|3D controller|Audio device|SATA controller|AHCI|JMicron|JMB|JMS|NVIDIA|Intel Corporation Raptor Lake-S UHD' || true)"

has_cmdline=false
if grep -qw 'intel_iommu=on' /proc/cmdline && grep -qw 'iommu=pt' /proc/cmdline; then
  has_cmdline=true
fi

has_groups=false
if [[ "${group_count:-0}" =~ ^[0-9]+$ && "$group_count" -gt 0 ]]; then
  has_groups=true
fi

find_group() {
  local pci="$1"
  [[ -n "$pci" ]] || return 0
  local path
  path="$(readlink -f "/sys/bus/pci/devices/$pci/iommu_group" 2>/dev/null || true)"
  [[ -n "$path" ]] && basename "$path"
}

pci_driver() {
  local pci="$1" driver
  [[ -n "$pci" ]] || return 0
  driver="$(readlink -f "/sys/bus/pci/devices/$pci/driver" 2>/dev/null || true)"
  [[ -n "$driver" ]] && basename "$driver" || echo "none"
}

pci_id() {
  local pci="$1"
  [[ -n "$pci" ]] || return 0
  lspci -Dnn -s "$pci" 2>/dev/null | sed -nE 's/.*\[([0-9a-fA-F]{4}:[0-9a-fA-F]{4})\].*/\1/p' | tail -1 | tr 'A-F' 'a-f'
}

group_devices_json() {
  local pci="$1" group
  group="$(readlink -f "/sys/bus/pci/devices/$pci/iommu_group" 2>/dev/null || true)"
  python3 - "$group" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

group = Path(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1] else None
items = []
if group and (group / "devices").is_dir():
    for dev in sorted((group / "devices").iterdir()):
        addr = dev.name
        driver_path = dev / "driver"
        driver = "none"
        try:
            if driver_path.exists():
                driver = driver_path.resolve().name
        except OSError:
            pass
        try:
            desc = subprocess.check_output(["lspci", "-Dnn", "-s", addr], text=True, stderr=subprocess.DEVNULL).strip()
        except Exception:
            desc = ""
        items.append({"pci": addr, "driver": driver, "description": desc})
print(json.dumps(items))
PY
}

group_clean_for_vfio() {
  local pci="$1" group dev addr driver blockers=0
  [[ -n "$pci" ]] || return 1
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

intel_igpu="$(lspci -Dnn 2>/dev/null | awk '/VGA compatible controller|Display controller|3D controller/ && /Intel/ && /UHD Graphics|Raptor Lake|Alder Lake|Integrated Graphics/ {print $1; exit}')"
nvidia_gpu="$(lspci -Dnn 2>/dev/null | awk '/VGA compatible controller|3D controller/ && /NVIDIA/ {print $1; exit}')"
nvidia_audio=""
if [[ -n "$nvidia_gpu" ]]; then
  base="${nvidia_gpu%.*}"
  candidate="${base}.1"
  if lspci -Dnn -s "$candidate" 2>/dev/null | grep -qi 'NVIDIA.*Audio'; then
    nvidia_audio="$candidate"
  fi
fi
mapfile -t jmicron < <(lspci -Dnn 2>/dev/null | awk 'BEGIN{IGNORECASE=1} /SATA controller|AHCI/ && /JMicron|JMB|JMS|JMB58|JMS58|JMB585|JMB582/ {print $1}' | sort -u)

reasons=()
warnings=()
if [[ "$has_cmdline" != "true" ]]; then
  reasons+=("iommu-cmdline-missing")
fi
if [[ "$has_groups" != "true" ]]; then
  reasons+=("iommu-groups-missing")
fi
if [[ -z "$intel_igpu" ]]; then
  reasons+=("vm106-igpu-not-found")
else
  if [[ "$(pci_driver "$intel_igpu")" != "vfio-pci" ]]; then
    warnings+=("vm106-igpu-not-vfio")
  elif ! group_clean_for_vfio "$intel_igpu"; then
    warnings+=("vm106-igpu-group-not-clean")
  fi
fi
if [[ -z "$nvidia_gpu" ]]; then
  reasons+=("vm107-nvidia-not-found")
fi
if [[ "${#jmicron[@]}" -eq 0 ]]; then
  reasons+=("vm107-jmicron-not-found")
fi

status="ok"
if [[ "${#reasons[@]}" -gt 0 ]]; then
  status="failed"
fi

intel_group_devices="[]"
if [[ -n "$intel_igpu" ]]; then
  intel_group_devices="$(group_devices_json "$intel_igpu")"
fi

python3 - "$OUT" "$status" "$has_cmdline" "$has_groups" "$group_count" "$intel_igpu" "$(find_group "$intel_igpu")" "$(pci_driver "$intel_igpu")" "$(pci_id "$intel_igpu")" "$intel_group_devices" "$nvidia_gpu" "$(find_group "$nvidia_gpu")" "$(pci_driver "$nvidia_gpu")" "$nvidia_audio" "$(find_group "$nvidia_audio")" "$(pci_driver "$nvidia_audio")" "$cmdline" "$dmar_summary" "$pci_summary" "--reasons" "${reasons[@]}" "--warnings" "${warnings[@]}" <<'PY'
import json
import sys
from pathlib import Path

out = Path(sys.argv[1])
status = sys.argv[2]
has_cmdline = sys.argv[3] == "true"
has_groups = sys.argv[4] == "true"
group_count = int(sys.argv[5] or 0)
intel, intel_group, intel_driver, intel_id = sys.argv[6:10]
try:
    intel_group_devices = json.loads(sys.argv[10] or "[]")
except json.JSONDecodeError:
    intel_group_devices = []
nvidia, nvidia_group, nvidia_driver, audio, audio_group, audio_driver = sys.argv[11:17]
cmdline, dmar, pci = sys.argv[17:20]
tail = sys.argv[20:]
reasons = []
warnings = []
target = None
for item in tail:
    if item == "--reasons":
        target = reasons
        continue
    if item == "--warnings":
        target = warnings
        continue
    if target is not None:
        target.append(item)

data = {
    "status": status,
    "ok": status == "ok",
    "reasons": reasons,
    "warnings": warnings,
    "cmdlineHasIntelIommu": has_cmdline,
    "iommuGroupsReady": has_groups,
    "iommuGroupCount": group_count,
    "devices": {
        "vm106IntelIgpu": {
            "pci": intel,
            "pciId": intel_id,
            "driver": intel_driver,
            "iommuGroup": intel_group,
            "iommuGroupDevices": intel_group_devices,
            "vfioReady": bool(intel and intel_driver == "vfio-pci" and not any(
                d.get("driver") not in ("none", "vfio-pci") for d in intel_group_devices
            )),
        },
        "vm107NvidiaGpu": {"pci": nvidia, "driver": nvidia_driver, "iommuGroup": nvidia_group},
        "vm107NvidiaAudio": {"pci": audio, "driver": audio_driver, "iommuGroup": audio_group},
    },
    "cmdline": cmdline,
    "dmarSummary": dmar,
    "pciSummary": pci,
}
out.write_text(json.dumps(data, indent=2) + "\n")
print(json.dumps(data, indent=2))
PY

echo
echo "IOMMU preflight state: $OUT"

if [[ "$status" != "ok" ]]; then
  echo "IOMMU_SETUP_REQUIRED: $(IFS=,; echo "${reasons[*]}")"
  echo "Run Enable IOMMU + VFIO baseline, reboot, then resume Smart Install or Hizli Kur."
  exit 1
fi

if [[ "${#warnings[@]}" -gt 0 ]]; then
  echo "IOMMU_PREFLIGHT_WARNINGS: $(IFS=,; echo "${warnings[*]}")"
  echo "VM106 iGPU is mandatory; run repair.vm106_igpu_host_vfio before VM106 media/AI install."
fi

echo "Passthrough/IOMMU preflight passed."
