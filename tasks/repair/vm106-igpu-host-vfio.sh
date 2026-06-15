#!/usr/bin/env bash
set -Eeuo pipefail

source "$(dirname "$0")/../lib/core-bridge.sh"
run_v4_core "repair/vm106-igpu-host-vfio.sh"
