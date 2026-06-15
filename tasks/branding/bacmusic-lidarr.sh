#!/usr/bin/env bash
set -Eeuo pipefail
source "$(dirname "$0")/_simple-branding.sh"

MODE="${1:-status}"
case "$MODE" in apply|status|restore) ;; *) echo "Usage: $0 apply|status|restore"; exit 2 ;; esac

vm_sudo_bash 106 <<REMOTE
set -Eeuo pipefail
CONFIG="/opt/homelab/lidarr/config/lidarr/config.xml"
NAME="BacMusic"
if [ "$MODE" = "restore" ]; then NAME="Lidarr"; fi
echo "BacMusic / Lidarr branding: $MODE"
if [ ! -f "\$CONFIG" ]; then
  echo "Lidarr config not found: \$CONFIG"
  docker ps --format 'table {{.Names}}\t{{.Status}}' | grep -E 'hb-lidarr|NAMES' || true
  exit 0
fi
if [ "$MODE" = "status" ]; then
  grep -nE '<InstanceName>|<ApplicationUrl>' "\$CONFIG" || true
  docker ps --format 'table {{.Names}}\t{{.Status}}' | grep -E 'hb-lidarr|NAMES' || true
  exit 0
fi
python3 - "\$CONFIG" "\$NAME" <<'PY'
import re, sys
path, name = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8", errors="replace").read()
if re.search(r"<InstanceName>.*?</InstanceName>", text, flags=re.S):
    text = re.sub(r"<InstanceName>.*?</InstanceName>", f"<InstanceName>{name}</InstanceName>", text, count=1, flags=re.S)
else:
    text = text.replace("</Config>", f"  <InstanceName>{name}</InstanceName>\n</Config>")
open(path, "w", encoding="utf-8").write(text)
PY
cd /opt/homelab/lidarr
docker compose restart lidarr >/dev/null || docker restart hb-lidarr >/dev/null || true
echo "OK: Lidarr instance name set to \$NAME"
REMOTE
