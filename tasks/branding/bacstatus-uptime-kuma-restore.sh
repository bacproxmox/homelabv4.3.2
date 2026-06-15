#!/usr/bin/env bash
set -Eeuo pipefail
exec "$(dirname "$0")/bacstatus-uptime-kuma.sh" restore
