#!/usr/bin/env bash
set -Eeuo pipefail
exec "$(dirname "$0")/bacmastersai-openwebui.sh" restore
