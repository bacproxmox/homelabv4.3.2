#!/usr/bin/env bash
set -Eeuo pipefail
exec "$(dirname "$0")/_docker-compose-update.sh" 103 /opt/homelab/uptime-kuma
