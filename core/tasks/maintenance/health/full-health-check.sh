#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export HOMELAB_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
source "$HOMELAB_ROOT/lib/core/runner.sh"

advisory=0
critical=0
homelab_run "tasks/maintenance/health/nvme-health.sh" || advisory=1
homelab_run "tasks/maintenance/health/disk-smart-health.sh" || advisory=1
homelab_run "tasks/maintenance/health/disk-temperature.sh" || advisory=1
homelab_run "tasks/maintenance/health/kernel-disk-errors.sh" || advisory=1

legacy="$HOMELAB_ROOT/backend/v3.0/maintenance/health/full-health-check.sh"
if [[ -f "$legacy" ]]; then
  bash "$legacy" || critical=1
else
  echo "Uyari: legacy full-health-check bulunamadi: $legacy"
  critical=1
fi

if [[ "$advisory" -ne 0 ]]; then
  echo
  echo "HEALTH_ADVISORY: Disk/NVMe/kernel hardware warnings were detected. Full install will continue; review Support logs."
fi

if [[ "$critical" -ne 0 ]]; then
  echo
  echo "FULL_HEALTH_CRITICAL: Service or VM health check failed."
  exit 1
fi

exit 0
