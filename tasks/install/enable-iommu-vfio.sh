#!/usr/bin/env bash
set -Eeuo pipefail

STATE="${HOMELABV4_STATE:-/opt/homelabv4/state}"
DONE="$STATE/iommu-vfio.done"
MARKER="$STATE/iommu-vfio-reboot.env"
REBOOT_EXIT_CODE=194

say() { printf '%s\n' "$*"; }

need_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    say "ERROR: IOMMU/VFIO setup must run as root."
    exit 1
  fi
}

current_boot_id() {
  cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown
}

backup_file() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  mkdir -p /root/homelab-backups/iommu
  cp -a "$file" "/root/homelab-backups/iommu/$(basename "$file").backup.$(date +%Y%m%d-%H%M%S)" || true
}

cmdline_has_iommu() {
  grep -qw 'intel_iommu=on' /proc/cmdline && grep -qw 'iommu=pt' /proc/cmdline
}

iommu_groups_ready() {
  [[ -d /sys/kernel/iommu_groups ]] || return 1
  find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 -type d 2>/dev/null | grep -q .
}

ensure_param_line() {
  python3 - "$@" <<'PY'
import sys
line = sys.argv[1].strip()
params = sys.argv[2:]
parts = [p for p in line.split() if not p.startswith("intel_iommu=") and not p.startswith("iommu=")]
parts.extend(params)
print(" ".join(parts).strip())
PY
}

configure_systemd_boot() {
  local file="/etc/kernel/cmdline"
  [[ -f "$file" ]] || return 1
  backup_file "$file"
  local old new
  old="$(tr '\n' ' ' < "$file" | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//')"
  new="$(ensure_param_line "$old" "intel_iommu=on" "iommu=pt")"
  if [[ "$new" != "$old" ]]; then
    printf '%s\n' "$new" > "$file"
    say "Updated $file: $new"
    return 2
  fi
  say "$file already contains Intel IOMMU baseline."
  return 0
}

configure_grub() {
  local file="/etc/default/grub"
  [[ -f "$file" ]] || return 1
  backup_file "$file"
  python3 - "$file" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text = path.read_text()
pattern = re.compile(r'^(GRUB_CMDLINE_LINUX_DEFAULT=)(["\'])(.*?)(\2)$', re.M)
match = pattern.search(text)
changed = False

def normalize(value: str) -> str:
    parts = [p for p in value.split() if not p.startswith("intel_iommu=") and not p.startswith("iommu=")]
    parts.extend(["intel_iommu=on", "iommu=pt"])
    return " ".join(parts)

if match:
    old = match.group(3)
    new = normalize(old)
    if new != old:
        text = pattern.sub(lambda m: f'{m.group(1)}{m.group(2)}{new}{m.group(4)}', text, count=1)
        changed = True
else:
    text = text.rstrip() + '\nGRUB_CMDLINE_LINUX_DEFAULT="intel_iommu=on iommu=pt"\n'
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

refresh_bootloader() {
  local mode="$1"
  update-initramfs -u -k all || true
  if [[ "$mode" == "systemd-boot" ]]; then
    proxmox-boot-tool refresh
  else
    update-grub
  fi
}

write_done() {
  mkdir -p "$STATE"
  {
    echo "completedAt=$(date -Iseconds)"
    echo "bootId=$(current_boot_id)"
    echo "kernel=$(uname -r)"
    echo "cmdline=$(cat /proc/cmdline 2>/dev/null || true)"
  } > "$DONE"
}

request_reboot() {
  mkdir -p "$STATE"
  {
    echo "REBOOT_REQUESTED_AT=$(date -Iseconds)"
    echo "REBOOT_REQUESTED_BOOT_ID=$(current_boot_id)"
  } > "$MARKER"
  say
  say "PROXMOX_REBOOT_REQUESTED"
  say "IOMMU/VFIO boot settings changed. Proxmox will reboot in a few seconds."
  say "After the host comes back, reopen the tunnel and run Smart Install or Hizli Kur."
  sync || true
  ( sleep 8; systemctl reboot ) >/tmp/homelabv4-iommu-vfio-reboot.log 2>&1 &
  exit "$REBOOT_EXIT_CODE"
}

need_root
mkdir -p "$STATE"

say "Homelabv4 Enable IOMMU + VFIO baseline"
say "Current kernel: $(uname -r)"
say "Current cmdline: $(cat /proc/cmdline 2>/dev/null || true)"

if [[ -f "$MARKER" ]]; then
  # shellcheck disable=SC1090
  source "$MARKER" || true
  if [[ "${REBOOT_REQUESTED_BOOT_ID:-}" != "$(current_boot_id)" ]]; then
    say "Detected reboot after IOMMU/VFIO setup request."
    rm -f "$MARKER"
    if cmdline_has_iommu && iommu_groups_ready; then
      write_done
      say "IOMMU/VFIO baseline is active."
      exit 0
    fi
    say "ERROR: Reboot happened, but active kernel still does not expose IOMMU groups."
    exit 1
  fi
fi

changed=0
boot_mode="grub"
if [[ -f /etc/kernel/cmdline ]] && command -v proxmox-boot-tool >/dev/null 2>&1 && proxmox-boot-tool status >/dev/null 2>&1; then
  boot_mode="systemd-boot"
  set +e
  configure_systemd_boot
  rc=$?
  set -e
  [[ "$rc" -eq 2 ]] && changed=1
  [[ "$rc" -eq 1 ]] && say "WARNING: /etc/kernel/cmdline not updated."
else
  grub_result="$(configure_grub || true)"
  say "GRUB config: $grub_result"
  [[ "$grub_result" == "changed" ]] && changed=1
fi

set +e
write_modules
module_rc=$?
set -e
[[ "$module_rc" -eq 2 ]] && changed=1

if [[ "$changed" -eq 1 ]]; then
  say "Refreshing bootloader mode: $boot_mode"
  refresh_bootloader "$boot_mode"
  request_reboot
fi

if cmdline_has_iommu && iommu_groups_ready; then
  write_done
  say "IOMMU/VFIO baseline already active."
  exit 0
fi

say "Boot config already contains IOMMU settings, but active kernel has not picked them up yet."
request_reboot
