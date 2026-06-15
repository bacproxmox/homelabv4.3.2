#!/usr/bin/env bash
set -Eeuo pipefail
source "$(dirname "$0")/_simple-branding.sh"

MODE="${1:-status}"
case "$MODE" in apply|status|restore) ;; *) echo "Usage: $0 apply|status|restore"; exit 2 ;; esac

vm_sudo_bash 105 <<REMOTE
set -Eeuo pipefail
CONFIG="/opt/homelab/homeassistant/config/configuration.yaml"
NAME="BacHome"
if [ "$MODE" = "restore" ]; then NAME="Home Assistant"; fi
echo "BacHome / Home Assistant branding: $MODE"
mkdir -p "\$(dirname "\$CONFIG")"
touch "\$CONFIG"
if [ "$MODE" = "status" ]; then
  grep -nE '^(homeassistant:|[[:space:]]+name:)' "\$CONFIG" || true
  docker ps --format 'table {{.Names}}\t{{.Status}}' | grep -E 'hb-homeassistant|NAMES' || true
  exit 0
fi
python3 - "\$CONFIG" "\$NAME" <<'PY'
import sys
path, name = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8", errors="replace").read()
lines = text.splitlines()
out = []
in_home = False
name_written = False
home_seen = False
for line in lines:
    stripped = line.strip()
    top_level = line and not line[0].isspace() and stripped.endswith(":")
    if stripped == "homeassistant:":
        home_seen = True
        in_home = True
        out.append(line)
        continue
    if in_home and top_level:
        if not name_written:
            out.append(f"  name: {name}")
            name_written = True
        in_home = False
    if in_home and stripped.startswith("name:"):
        if not name_written:
            out.append(f"  name: {name}")
            name_written = True
        continue
    out.append(line)
if in_home and not name_written:
    out.append(f"  name: {name}")
if not home_seen:
    if out and out[-1].strip():
        out.append("")
    out.extend(["homeassistant:", f"  name: {name}"])
open(path, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
cd /opt/homelab/homeassistant
docker compose restart homeassistant >/dev/null || docker restart hb-homeassistant >/dev/null || true
echo "OK: Home Assistant name set to \$NAME"
REMOTE
