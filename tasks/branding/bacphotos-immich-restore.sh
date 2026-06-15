#!/usr/bin/env bash
set -Eeuo pipefail
exec "$(dirname "$0")/bacphotos-immich.sh" restore
