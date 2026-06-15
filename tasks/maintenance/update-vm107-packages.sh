#!/usr/bin/env bash
set -Eeuo pipefail
exec "$(dirname "$0")/_vm-apt-upgrade.sh" 107
