#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/utils/logging.sh"; start_log "full-health-check"
source "$ROOT_DIR/utils/env-loader.sh"; load_all_env
source "$ROOT_DIR/utils/remote.sh"
source "$ROOT_DIR/utils/state.sh"

health_fail=0
CHIA_DB_BOOTSTRAP_PENDING="$(state_get chia_db_bootstrap_pending 2>/dev/null || echo false)"
MIN_CHIA_PLOT_DISKS="${MIN_CHIA_PLOT_DISKS:-4}"
EXPECTED_CHIA_PLOT_DISKS="${EXPECTED_CHIA_PLOT_DISKS:-5}"

echo "Homelab v4.2 full health check"
echo
for vm in 101 102 103 104 105 106 107 110; do
  ip="$(vm_ip "$vm")"
  printf "VM%s %-15s " "$vm" "$ip"
  if ping -c1 -W1 "$ip" >/dev/null 2>&1; then
    echo "OK ping"
  else
    echo "WARN ping missing"
  fi
done

check_http() {
  local name="$1" url="$2"
  if curl -kfsS --max-time 4 "$url" >/dev/null 2>&1; then
    echo "OK $name $url"
  else
    echo "WARN $name no response: $url"
  fi
}

check_http qBittorrent http://192.168.50.102:8080
check_http Sonarr http://192.168.50.102:8989
check_http Radarr http://192.168.50.102:7878
check_http Prowlarr http://192.168.50.102:9696
check_http Bazarr http://192.168.50.102:6767
check_http Seerr http://192.168.50.102:5055
check_http UptimeKuma http://192.168.50.103:3001
check_http Nextcloud http://192.168.50.104:8080/status.php
check_http Jellyfin http://192.168.50.106:8096
check_http Immich http://192.168.50.106:2283
check_http OpenWebUI http://192.168.50.106:3000
check_http HomeAssistant http://192.168.50.105:8123
check_http Lidarr http://192.168.50.106:8686
check_http PBS https://192.168.50.110:8007

for vm in 102 103 104 105 106 107; do
  echo
  echo "VM$vm containers"
  rssh "$vm" "docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || true" || true
done

echo
echo "Nextcloud tank data mount"
rssh 104 'docker exec hb-nextcloud test -f /var/www/html/version.php && echo version.php OK || true; docker exec hb-nextcloud df -h /var/www/html/data 2>/dev/null || true' || true

echo
echo "VM106 /dev/dri/i915"
rssh 106 'ls -lah /dev/dri 2>/dev/null || true; lspci -nnk | grep -A3 -Ei "UHD Graphics|i915" || true' || true
if ! rssh 106 'test -e /dev/dri/renderD128' >/dev/null 2>&1; then
  echo "FAIL VM106 /dev/dri/renderD128 missing; VM106 Intel iGPU is mandatory for Homelabv4 media/AI install."
  echo "REPAIR_HINT repair.vm106_igpu_host_vfio"
  echo "REPAIR_HINT repair.vm106_igpu_driver"
  health_fail=1
fi

echo
echo "VM107 Chia repair preflight"
if [[ -x "$ROOT_DIR/maintenance/repair/repair-chia-plot-disks.sh" ]]; then
  if ! HOMELAB_CHIA_NO_START="$([[ "$CHIA_DB_BOOTSTRAP_PENDING" == "true" ]] && echo 1 || echo 0)" bash "$ROOT_DIR/maintenance/repair/repair-chia-plot-disks.sh"; then
    echo "WARN VM107 Chia plot disk repair returned non-zero; continuing with health diagnostics."
    health_fail=1
  fi
else
  echo "WARN Chia plot disk repair script is missing."
fi

echo
echo "VM107 Chia health"
CHIA_EXPECTED_REMOTE="$EXPECTED_CHIA_PLOT_DISKS"
CHIA_MIN_REMOTE="$MIN_CHIA_PLOT_DISKS"
if [[ "$CHIA_DB_BOOTSTRAP_PENDING" == "true" ]]; then
  echo "WARN Chia DB bootstrap is pending; Chia farmer service and NVIDIA runtime checks are advisory until the DB bootstrap/start button runs."
fi
if ! rssh 107 "EXPECTED_CHIA_PLOT_DISKS='$CHIA_EXPECTED_REMOTE' MIN_CHIA_PLOT_DISKS='$CHIA_MIN_REMOTE' CHIA_DB_BOOTSTRAP_PENDING='$CHIA_DB_BOOTSTRAP_PENDING' bash -s" <<'REMOTECHIA'
set +e
status=0
expected=${EXPECTED_CHIA_PLOT_DISKS:-5}
minimum=${MIN_CHIA_PLOT_DISKS:-4}
pending=${CHIA_DB_BOOTSTRAP_PENDING:-false}

if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
  echo "OK nvidia-smi"
else
  if [[ "$pending" == "true" ]]; then
    echo "WARN nvidia-smi missing or NVIDIA driver is not ready; Chia DB bootstrap is pending"
  else
    echo "FAIL nvidia-smi missing or NVIDIA driver is not ready"
    status=1
  fi
fi

if [[ -x /opt/chia-blockchain/venv/bin/chia ]]; then
  echo "OK Chia binary: /opt/chia-blockchain/venv/bin/chia"
elif command -v chia >/dev/null 2>&1; then
  echo "OK Chia binary: $(command -v chia)"
else
  echo "FAIL Chia binary missing: /opt/chia-blockchain/venv/bin/chia"
  status=1
fi

if systemctl is-active --quiet chia-farmer.service; then
  echo "OK chia-farmer.service active"
else
  if [[ "$pending" == "true" ]]; then
    echo "WARN chia-farmer.service is intentionally stopped until DB bootstrap/start"
  else
    echo "WARN chia-farmer.service is not active"
  fi
fi

mounted=$(findmnt -rn -o TARGET | grep -E '^/mnt/chia-plots/disk[0-9]+$' | sort -V | wc -l)
echo "mounted plot disks=${mounted} / expected=${expected} / minimum=${minimum}"
if [ "$mounted" -lt "$minimum" ]; then
  echo "FAIL expected at least ${minimum} plot disks; mounted ${mounted}"
  status=1
  echo "--- fstab chia entries ---"
  grep -E '/mnt/chia-plots/disk[0-9]+' /etc/fstab || true
  echo "--- mounted chia targets ---"
  findmnt -rn -o SOURCE,TARGET,FSTYPE,OPTIONS | grep -E '/mnt/chia-plots/disk[0-9]+' || true
  echo "--- candidate block devices ---"
  lsblk -o NAME,SIZE,MODEL,SERIAL,FSTYPE,LABEL,MOUNTPOINT | grep -Ei 'TOSHIBA|chia|/mnt/chia-plots|disk' || true
  echo "--- disk serial map ---"
  find /dev/disk/by-id -maxdepth 1 -type l | grep -Ei 'TOSHIBA_HDWG|HDWG180|HDWG480' | sort || true
  echo "--- recent VM107 SATA/JMicron disk errors ---"
  dmesg -T 2>/dev/null | grep -Ei 'ata|reset|I/O error|failed command|TOSHIBA|JMicron|JMB|JMS' | tail -80 || true
else
  if [ "$mounted" -lt "$expected" ]; then
    echo "OK Chia plot mounts meet minimum; expected ${expected}, mounted ${mounted}"
  elif [ "$mounted" -gt "$expected" ]; then
    echo "OK Chia plot mounts exceed expected; expected ${expected}, mounted ${mounted}"
  else
    echo "OK Chia plot mounts"
  fi
  findmnt -rn -o SOURCE,TARGET,FSTYPE,OPTIONS | grep -E '/mnt/chia-plots/disk[0-9]+' || true
fi

df -h | grep /mnt/chia-plots || true
grep -R "parallel_decompressor_count" ~/.chia/mainnet/config/config.yaml 2>/dev/null || true
ss -ltnp | grep 55400 || true
exit "$status"
REMOTECHIA
then
  health_fail=1
fi

if [[ "$health_fail" -ne 0 ]]; then
  echo
  echo "FULL_HEALTH_NEEDS_ATTENTION: VM107 Chia hardware/service checks need attention."
  exit 1
fi

echo
echo "Kernel passthrough/storage signals"
echo "--- VFIO reset events ---"
dmesg -T 2>/dev/null | grep -Ei 'vfio-pci.*(reset|Invalid PCI ROM|VGA decodes)' | tail -40 || true
echo "--- SATA/JMicron link reset events ---"
dmesg -T 2>/dev/null | grep -Ei 'ata[0-9]+:.*(hardreset|reset failed|link is slow|limiting SATA|SATA link)|JMicron|JMB|JMS' | tail -60 || true
echo "--- NVMe media error summary ---"
if command -v nvme >/dev/null 2>&1; then
  for dev in /dev/nvme[0-9]; do
    [[ -e "$dev" ]] || continue
    echo "NVMe $dev"
    nvme smart-log "$dev" 2>/dev/null | grep -Ei 'critical_warning|temperature|media_errors|num_err_log_entries|percentage_used' || true
  done
else
  echo "nvme CLI missing"
fi
echo "--- SATA SMART CRC/sector summary ---"
if command -v smartctl >/dev/null 2>&1; then
  lsblk -ndo NAME,TYPE | awk '$2=="disk"{print "/dev/"$1}' | while read -r dev; do
    [[ -b "$dev" ]] || continue
    echo "SMART $dev"
    smartctl -A "$dev" 2>/dev/null | grep -Ei 'Reallocated_Sector|Current_Pending|Offline_Uncorrectable|UDMA_CRC|CRC_Error|Temperature' || true
  done
else
  echo "smartctl missing"
fi

echo
echo "Full health check completed."
