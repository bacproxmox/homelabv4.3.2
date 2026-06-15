#!/usr/bin/env bash
set -Eeuo pipefail
exec "$(dirname "$0")/bachome-homeassistant.sh" restore
