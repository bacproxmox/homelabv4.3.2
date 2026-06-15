#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="${HOMELABV4_ROOT:-/opt/homelabv4}"
AGENT="${HOMELABV4_AGENT:-$ROOT/agent}"

find_remote_utils() {
  local candidate
  for candidate in \
    "$ROOT/core/backend/v3.0/utils/remote.sh" \
    "$AGENT/core/backend/v3.0/utils/remote.sh" \
    "$ROOT/core/agent/core/backend/v3.0/utils/remote.sh"
  do
    if [[ -f "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

REMOTE_UTILS="$(find_remote_utils || true)"
[[ -n "$REMOTE_UTILS" ]] || { echo "ERROR: Homelab remote helper not found."; exit 3; }
source "$REMOTE_UTILS"

echo "Homelabv4 Ollama installed model update"
wait_ssh 106

rssh 106 'sudo bash -s' <<'REMOTE'
set -Eeuo pipefail

COMPOSE_ROOT="${OLLAMA_LOCAL_ROOT:-/opt/homelab/ollama}"

validate_model_name() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*(/[A-Za-z0-9][A-Za-z0-9_.-]*)?(:[A-Za-z0-9][A-Za-z0-9_.-]*)?$ ]]
}

if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: docker is not installed in VM106."
  exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -qx 'hb-ollama'; then
  echo "hb-ollama is not running. Trying compose start."
  if [[ -f "$COMPOSE_ROOT/docker-compose.yml" ]]; then
    cd "$COMPOSE_ROOT"
    docker compose up -d ollama
  fi
fi

curl -fsS http://127.0.0.1:11434/api/tags >/dev/null || {
  echo "ERROR: Ollama API is not reachable."
  docker ps --filter name=hb-ollama --format 'container={{.Names}} status={{.Status}}' || true
  docker logs hb-ollama --tail=120 || true
  exit 1
}

mapfile -t models < <(docker exec hb-ollama ollama list 2>/dev/null | awk 'NR>1 {print $1}')
if [[ "${#models[@]}" -eq 0 ]]; then
  echo "No installed Ollama models found."
  exit 0
fi

for model in "${models[@]}"; do
  [[ -n "$model" ]] || continue
  validate_model_name "$model" || { echo "Skipping unexpected model name: $model"; continue; }
  echo
  echo "Updating model: $model"
  docker exec hb-ollama ollama pull "$model"
done

echo
echo "Installed Ollama models after update:"
docker exec hb-ollama ollama list
REMOTE

echo "Ollama installed model update completed."
