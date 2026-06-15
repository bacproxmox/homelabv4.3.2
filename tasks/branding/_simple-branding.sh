#!/usr/bin/env bash
set -Eeuo pipefail

source "$(dirname "$0")/_vendor-wrapper.sh"

load_vm_ssh_env
prepare_vm_ssh_client

vm_ip() {
  case "$1" in
    101) printf '%s\n' "${VM101_IP:-192.168.50.101}" ;;
    102) printf '%s\n' "${VM102_IP:-192.168.50.102}" ;;
    103) printf '%s\n' "${VM103_IP:-192.168.50.103}" ;;
    104) printf '%s\n' "${VM104_IP:-192.168.50.104}" ;;
    105) printf '%s\n' "${VM105_IP:-192.168.50.105}" ;;
    106) printf '%s\n' "${VM106_IP:-192.168.50.106}" ;;
    107) printf '%s\n' "${VM107_IP:-192.168.50.107}" ;;
    110) printf '%s\n' "${VM110_IP:-192.168.50.110}" ;;
    *) echo "Unknown VM id: $1" >&2; return 2 ;;
  esac
}

shell_quote() {
  printf '%q' "$1"
}

vm_sudo_bash() {
  local vm="$1"
  local ip tmp remote_cmd
  ip="$(vm_ip "$vm")"
  tmp="$(mktemp)"
  cat > "$tmp"

  if [[ -n "${HOMELAB_ADMIN_PASS:-}" ]]; then
    sshpass -p "$HOMELAB_ADMIN_PASS" scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -q "$tmp" "$HOMELAB_ADMIN_USER@$ip:/tmp/homelab-branding.sh"
    remote_cmd="printf '%s\n' $(shell_quote "$HOMELAB_ADMIN_PASS") | sudo -S -p '' bash /tmp/homelab-branding.sh"
    sshpass -p "$HOMELAB_ADMIN_PASS" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=12 "$HOMELAB_ADMIN_USER@$ip" "$remote_cmd"
  else
    scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -q "$tmp" "$HOMELAB_ADMIN_USER@$ip:/tmp/homelab-branding.sh"
    ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=12 "$HOMELAB_ADMIN_USER@$ip" "sudo bash /tmp/homelab-branding.sh"
  fi

  rm -f "$tmp"
}
