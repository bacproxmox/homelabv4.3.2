#!/usr/bin/env bash
set -Eeuo pipefail
exec "$(dirname "$0")/bacneyplus-seerr.sh" restore
