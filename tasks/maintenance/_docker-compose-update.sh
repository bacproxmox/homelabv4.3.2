#!/usr/bin/env bash
set -Eeuo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../branding/_simple-branding.sh"

VM_ID="${1:-}"
COMPOSE_DIR="${2:-}"
SERVICE_NAME="${3:-}"
case "$VM_ID" in
  102|103|104|105|106) ;;
  *) echo "Usage: $0 VM_ID COMPOSE_DIR [SERVICE_NAME]"; exit 2 ;;
esac
if [[ -z "$COMPOSE_DIR" ]]; then
  echo "Usage: $0 VM_ID COMPOSE_DIR [SERVICE_NAME]"
  exit 2
fi

echo "Homelabv4 docker compose update: VM$VM_ID $COMPOSE_DIR ${SERVICE_NAME:-all services}"
vm_sudo_bash "$VM_ID" <<REMOTE
set -Eeuo pipefail
COMPOSE_DIR=$(shell_quote "$COMPOSE_DIR")
SERVICE_NAME=$(shell_quote "$SERVICE_NAME")
cd "\$COMPOSE_DIR"
if [ -n "\${SERVICE_NAME:-}" ]; then
  docker compose pull "\$SERVICE_NAME"
  docker compose up -d "\$SERVICE_NAME"
else
  docker compose pull
  docker compose up -d
fi
docker compose ps
REMOTE
