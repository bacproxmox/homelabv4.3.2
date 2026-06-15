#!/usr/bin/env bash
set -Eeuo pipefail
exec "$(dirname "$0")/_docker-compose-update.sh" 106 /opt/homelab/jellyfin
