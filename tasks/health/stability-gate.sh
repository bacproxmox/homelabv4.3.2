#!/usr/bin/env bash
set -Eeuo pipefail

STATE="${HOMELABV4_STATE:-/opt/homelabv4/state}"
OUT="$STATE/stability-gate.json"
IOMMU_STATE="$STATE/iommu-preflight.json"
mkdir -p "$STATE"

port_check() {
  local host="$1" port="$2"
  timeout 2 bash -lc ":</dev/tcp/$host/$port" >/dev/null 2>&1 && echo ok || echo failed
}

collect_smart_crc_history() {
  command -v smartctl >/dev/null 2>&1 || return 0
  lsblk -ndo NAME,TYPE 2>/dev/null | awk '$2=="disk"{print "/dev/"$1}' | while read -r dev; do
    [[ "$dev" =~ ^/dev/(sd|hd) ]] || continue
    out="$(smartctl -A "$dev" 2>/dev/null || true)"
    crc="$(awk '/UDMA_CRC_Error_Count|CRC_Error_Count/ && $10 ~ /^[0-9]+$/ {print $10; exit}' <<<"$out")"
    if [[ "${crc:-0}" =~ ^[0-9]+$ && "${crc:-0}" -gt 0 ]]; then
      echo "$dev crc=${crc:-0}"
    fi
  done
}

collect_smart_blockers() {
  command -v smartctl >/dev/null 2>&1 || return 0
  lsblk -ndo NAME,TYPE 2>/dev/null | awk '$2=="disk"{print "/dev/"$1}' | while read -r dev; do
    [[ "$dev" =~ ^/dev/(sd|hd) ]] || continue
    out="$(smartctl -A "$dev" 2>/dev/null || true)"
    pending="$(awk '/Current_Pending_Sector|Offline_Uncorrectable/ && $10 ~ /^[0-9]+$/ {print $10; exit}' <<<"$out")"
    if [[ "${pending:-0}" =~ ^[0-9]+$ && "${pending:-0}" -gt 0 ]]; then
      echo "$dev pending_or_uncorrectable=${pending:-0}"
    fi
  done
}

collect_nvme_media_errors() {
  command -v nvme >/dev/null 2>&1 || return 0
  for dev in /dev/nvme[0-9]; do
    [[ -e "$dev" ]] || continue
    out="$(nvme smart-log "$dev" 2>/dev/null || true)"
    media="$(awk -F: '/media_errors/ {gsub(/[, ]/,"",$2); print $2; exit}' <<<"$out")"
    if [[ "${media:-0}" =~ ^[0-9]+$ && "${media:-0}" -gt 0 ]]; then
      ns="${dev}n1"
      identity="$(lsblk -ndo MODEL,SERIAL "$ns" 2>/dev/null | awk '{$1=$1; print}' || true)"
      echo "$dev ${identity:+$identity }media_errors=$media"
    fi
  done
}

collect_nvme_blockers() {
  command -v nvme >/dev/null 2>&1 || return 0
  for dev in /dev/nvme[0-9]; do
    [[ -e "$dev" ]] || continue
    out="$(nvme smart-log "$dev" 2>/dev/null || true)"
    critical="$(awk -F: '/critical_warning/ {gsub(/[, ]/,"",$2); print $2; exit}' <<<"$out")"
    spare="$(awk -F: '/available_spare[[:space:]]*:/ {gsub(/[% ,]/,"",$2); print $2; exit}' <<<"$out")"
    threshold="$(awk -F: '/available_spare_threshold/ {gsub(/[% ,]/,"",$2); print $2; exit}' <<<"$out")"
    ns="${dev}n1"
    identity="$(lsblk -ndo MODEL,SERIAL "$ns" 2>/dev/null | awk '{$1=$1; print}' || true)"
    if [[ "${critical:-0}" =~ ^[0-9]+$ && "${critical:-0}" -ne 0 ]]; then
      echo "$dev ${identity:+$identity }critical_warning=$critical"
    fi
    if [[ "${spare:-0}" =~ ^[0-9]+$ && "${threshold:-0}" =~ ^[0-9]+$ && "${spare:-0}" -le "${threshold:-0}" ]]; then
      echo "$dev ${identity:+$identity }available_spare=$spare threshold=$threshold"
    fi
  done
}

collect_ata_port_map() {
  local signals="$1"
  [[ -n "$signals" ]] || return 0
  printf '%s\n' "$signals" | grep -Eo 'ata[0-9]+' | sort -u | while read -r ata; do
    [[ -n "$ata" ]] || continue
    local sys blocks block line resolved
    sys="/sys/class/ata_port/$ata/device"
    blocks=""
    if [[ -e "$sys" ]]; then
      blocks="$(find -L "$sys" -path '*/block/*' -printf '%f\n' 2>/dev/null | grep -E '^(sd|hd)[a-z]+$' | sort -u || true)"
    fi
    if [[ -n "$blocks" ]]; then
      while read -r block; do
        [[ -n "$block" ]] || continue
        line="$(lsblk -ndo NAME,SIZE,MODEL,SERIAL,TRAN "/dev/$block" 2>/dev/null || true)"
        echo "$ata -> /dev/$block ${line:-unknown disk}"
      done <<<"$blocks"
    else
      resolved="$(readlink -f "$sys" 2>/dev/null || true)"
      echo "$ata -> unresolved ${resolved:-no sysfs ata_port path}"
    fi
  done
}

cmdline="$(cat /proc/cmdline 2>/dev/null || true)"
iommu_groups="$(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
disk_signals="$(dmesg -T 2>/dev/null | grep -Ei 'ata[0-9]+:.*(hardreset|reset failed|link is slow|limiting SATA)|I/O error|failed command|media and data integrity' | tail -80 || true)"
vfio_signals="$(dmesg -T 2>/dev/null | grep -Ei 'vfio-pci.*(reset|Invalid PCI ROM|VGA decodes)' | tail -80 || true)"
smart_historical="$(collect_smart_crc_history || true)"
smart_blockers="$(collect_smart_blockers || true)"
nvme_signals="$(collect_nvme_media_errors || true)"
nvme_blockers="$(collect_nvme_blockers || true)"
nvme_live_signals="$(dmesg -T 2>/dev/null | grep -Ei 'nvme.*(I/O error|timeout|reset|abort|failed|failure|controller is down|device not ready|media error|read error|write error)' | tail -80 || true)"
ata_port_map="$(collect_ata_port_map "$disk_signals" || true)"
disk_map="$(lsblk -o NAME,SIZE,TYPE,MODEL,SERIAL,TRAN,FSTYPE,MOUNTPOINTS 2>/dev/null || true)"
by_id="$(find /dev/disk/by-id -maxdepth 1 -type l -printf '%f -> %l\n' 2>/dev/null | sort || true)"

ssh_status="$(port_check 127.0.0.1 22)"
pve_status="$(port_check 127.0.0.1 8006)"
agent_status="$(port_check 127.0.0.1 48114)"
agent_api="failed"
if curl -fsS --max-time 2 http://127.0.0.1:48114/api/v1/health >/dev/null 2>&1; then
  agent_api="ok"
fi

reasons=()
if ! grep -qw 'intel_iommu=on' /proc/cmdline || ! grep -qw 'iommu=pt' /proc/cmdline || [[ "${iommu_groups:-0}" -eq 0 ]]; then
  reasons+=("iommu-missing")
fi
if [[ -s "$IOMMU_STATE" ]] && grep -q '"ok": false' "$IOMMU_STATE" 2>/dev/null; then
  reasons+=("iommu-preflight-failed")
fi
if [[ -n "$disk_signals" || -n "$smart_blockers" ]]; then
  reasons+=("storage-link")
fi
if [[ -n "$nvme_blockers" || -n "$nvme_live_signals" ]]; then
  reasons+=("nvme-warning")
fi
if [[ -n "$vfio_signals" ]]; then
  reasons+=("vfio-reset")
fi
if [[ "$ssh_status" != "ok" || "$pve_status" != "ok" || "$agent_status" != "ok" || "$agent_api" != "ok" ]]; then
  reasons+=("local-service-reachability")
fi

deduped_reasons="$(printf '%s\n' "${reasons[@]}" | awk 'NF && !seen[$0]++' | paste -sd, -)"
parallel="true"
cause="stable"
if [[ -n "$deduped_reasons" ]]; then
  parallel="false"
  cause="${deduped_reasons%%,*}"
fi

python3 - "$OUT" "$parallel" "$cause" "$deduped_reasons" "$ssh_status" "$pve_status" "$agent_status" "$agent_api" "$iommu_groups" "$cmdline" "$disk_signals" "$vfio_signals" "$smart_blockers" "$smart_historical" "$nvme_signals" "$ata_port_map" "$disk_map" "$by_id" "$nvme_blockers" "$nvme_live_signals" <<'PY'
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

out = Path(sys.argv[1])
reasons = [r for r in sys.argv[4].split(",") if r]
data = {
    "checkedAt": datetime.now(timezone.utc).isoformat(),
    "parallelEligible": sys.argv[2] == "true",
    "cause": sys.argv[3],
    "reasons": reasons,
    "maxParallel": 2 if not reasons else 0,
    "reachability": {
        "ssh22": sys.argv[5],
        "proxmox8006": sys.argv[6],
        "agentPort48114": sys.argv[7],
        "agentApi": sys.argv[8],
    },
    "iommuGroupCount": int(sys.argv[9] or 0),
    "cmdline": sys.argv[10],
    "signals": {
        "storage": sys.argv[11],
        "storageLive": sys.argv[11],
        "vfio": sys.argv[12],
        "smart": sys.argv[13],
        "smartBlockers": sys.argv[13],
        "smartHistorical": sys.argv[14],
        "nvme": sys.argv[15],
        "nvmeHistorical": sys.argv[15],
        "ataPortMap": sys.argv[16],
        "nvmeBlockers": sys.argv[19],
        "nvmeLive": sys.argv[20],
    },
    "diskMap": sys.argv[17],
    "diskById": sys.argv[18],
}
out.write_text(json.dumps(data, indent=2) + "\n")
print(json.dumps(data, indent=2))
PY

echo
if [[ "$parallel" == "true" ]]; then
  echo "STABILITY_GATE_OK: parallel install is eligible with maxParallel=2."
else
  echo "STABILITY_GATE_BLOCKED: parallel install disabled: $deduped_reasons"
  if [[ -n "$smart_historical" && -z "$smart_blockers" ]]; then
    echo "SMART_CRC_HISTORICAL_ONLY: CRC counters are warnings only and do not block parallel install."
  fi
  if [[ -n "$nvme_signals" && -z "$nvme_blockers" && -z "$nvme_live_signals" ]]; then
    echo "NVME_MEDIA_ERRORS_IGNORED: Historical NVMe media_errors are warnings only and do not block parallel install."
  fi
  if [[ -n "$nvme_blockers$nvme_live_signals" ]]; then
    echo "NVME_WARNING_BLOCKING: Active NVMe warning is blocking parallel install."
  fi
  if [[ -n "$ata_port_map" ]]; then
    echo
    echo "ATA port map:"
    echo "$ata_port_map"
  fi
fi
if [[ "$parallel" == "true" && -n "$nvme_signals" ]]; then
  echo "NVME_MEDIA_ERRORS_IGNORED: Historical NVMe media_errors are warnings only and do not block parallel install."
fi
echo "Stability gate state: $OUT"
