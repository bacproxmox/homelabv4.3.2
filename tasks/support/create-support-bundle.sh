#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="${HOMELABV4_ROOT:-/opt/homelabv4}"
OUT="/root/homelabv4-support-$(date +%Y%m%d-%H%M%S).tar.gz"
TMP="$(mktemp -d /tmp/homelabv4-support.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP"
cp -a "$ROOT/state" "$TMP/state" 2>/dev/null || true
cp -a "$ROOT/logs" "$TMP/logs" 2>/dev/null || true
mkdir -p "$TMP/qemu-server" "$TMP/root-homelab-logs"
cp -a /etc/pve/qemu-server/*.conf "$TMP/qemu-server/" 2>/dev/null || true
if [[ -d /root/homelab-logs ]]; then
  for log in /root/homelab-logs/*.log; do
    [[ -f "$log" ]] || continue
    sed -E \
      -e 's/((PASS|PASSWORD|TOKEN|SECRET|MNEMONIC|API_KEY|CLIENT_SECRET|APP_PASS|KEY)[A-Z0-9_]*=).*/\1***REDACTED***/Ig' \
      -e 's/(sshpass[[:space:]]+-p[[:space:]]+)[^[:space:]]+/\1***REDACTED***/Ig' \
      "$log" > "$TMP/root-homelab-logs/$(basename "$log")" 2>/dev/null || true
  done
fi
lsblk -o NAME,SIZE,TYPE,MODEL,SERIAL,TRAN,FSTYPE,MOUNTPOINTS > "$TMP/lsblk.txt" 2>&1 || true
pvesm status > "$TMP/pvesm-status.txt" 2>&1 || true
find /dev/disk/by-id -maxdepth 1 -type l -printf '%f -> %l\n' > "$TMP/disk-by-id.txt" 2>&1 || true
dmesg -T | grep -Ei 'error|failed|reset|I/O|nvme|ata|vfio|nvidia' | tail -300 > "$TMP/dmesg-interesting.txt" 2>&1 || true
cat /proc/cmdline > "$TMP/proc-cmdline.txt" 2>&1 || true
find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 2 -type l -printf '%p -> %l\n' > "$TMP/iommu-groups.txt" 2>&1 || true
lspci -Dnnk | grep -EA4 'VGA compatible controller|Display controller|3D controller|Audio device|SATA controller|AHCI|JMicron|JMB|JMS|NVIDIA|Intel Corporation Raptor Lake-S UHD' > "$TMP/pci-passthrough-kernels.txt" 2>&1 || true

{
  echo "Homelabv4 storage stability summary"
  echo "Collected: $(date -Is)"
  echo
  echo "NVMe media errors:"
  if command -v nvme >/dev/null 2>&1; then
    for dev in /dev/nvme[0-9]; do
      [[ -e "$dev" ]] || continue
      nvme smart-log "$dev" 2>/dev/null | awk -v dev="$dev" -F: '/media_errors|num_err_log_entries|critical_warning|temperature/ {gsub(/^[ \t]+|[ \t]+$/,"",$2); print dev " " $1 ": " $2}' || true
    done
  else
    echo "nvme command not installed."
  fi
  echo
  echo "SATA SMART CRC/pending signals:"
  if command -v smartctl >/dev/null 2>&1; then
    lsblk -ndo NAME,TYPE 2>/dev/null | awk '$2=="disk"{print "/dev/"$1}' | while read -r dev; do
      [[ "$dev" =~ ^/dev/(sd|hd) ]] || continue
      smartctl -A "$dev" 2>/dev/null | awk -v dev="$dev" '/UDMA_CRC_Error_Count|CRC_Error_Count|Current_Pending_Sector|Offline_Uncorrectable/ {print dev " " $0}' || true
    done
  else
    echo "smartctl command not installed."
  fi
  echo
  echo "Recent hardreset/link/vfio signals:"
  dmesg -T 2>/dev/null | grep -Ei 'ata[0-9]+:.*(hardreset|reset failed|link is slow|limiting SATA)|UDMA|CRC|I/O error|vfio-pci.*(reset|Invalid PCI ROM)|media and data integrity' | tail -160 || true
} > "$TMP/storage-stability-summary.txt" 2>&1 || true

curl -fsS --max-time 25 http://127.0.0.1:48114/api/v1/ai/ollama/status > "$TMP/ai-ollama-status.json" 2>/dev/null || true

tar -C "$TMP" -czf "$OUT" .
echo "Support bundle: $OUT"
