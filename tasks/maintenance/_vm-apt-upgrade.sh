#!/usr/bin/env bash
set -Eeuo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../branding/_simple-branding.sh"

VM_ID="${1:-}"
case "$VM_ID" in
  102|103|104|105|106|107|110) ;;
  *) echo "Usage: $0 102|103|104|105|106|107|110"; exit 2 ;;
esac

echo "Homelabv4 VM$VM_ID apt package update"
vm_sudo_bash "$VM_ID" <<'REMOTE'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
echo "==> OS"
. /etc/os-release 2>/dev/null || true
echo "${PRETTY_NAME:-unknown}"
echo "==> apt update"
apt-get update
echo "==> apt upgrade"
apt-get -y upgrade
if [ -f /var/run/reboot-required ]; then
  echo "WARN: reboot required after package update."
fi
REMOTE
