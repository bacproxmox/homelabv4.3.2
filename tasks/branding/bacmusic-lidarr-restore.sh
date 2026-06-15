#!/usr/bin/env bash
set -Eeuo pipefail
exec "$(dirname "$0")/bacmusic-lidarr.sh" restore
