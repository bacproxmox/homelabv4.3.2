#!/usr/bin/env bash
set -Eeuo pipefail

REQUEST_JSON="${1:-}"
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

[[ -f "$REQUEST_JSON" ]] || { echo "ERROR: request json is missing: $REQUEST_JSON"; exit 2; }

validate_model_name() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*(/[A-Za-z0-9][A-Za-z0-9_.-]*)?(:[A-Za-z0-9][A-Za-z0-9_.-]*)?$ ]]
}

mapfile -t MODELS < <(python3 - "$REQUEST_JSON" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text() or "{}")
for model in data.get("models") or []:
    print(str(model).strip())
PY
)

PACK_ID="$(python3 - "$REQUEST_JSON" <<'PY'
import json, sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text() or "{}")
print(data.get("packId") or "custom")
PY
)"

if [[ "${#MODELS[@]}" -eq 0 ]]; then
  echo "No models requested; nothing to pull."
  exit 0
fi

echo "Homelabv4 Ollama model pull"
echo "Pack: $PACK_ID"
printf 'Requested models:\n'
for model in "${MODELS[@]}"; do
  validate_model_name "$model" || { echo "ERROR: invalid model name rejected: $model"; exit 2; }
  echo "- $model"
done
echo

wait_ssh 106

payload="$(mktemp)"
printf '%s\n' "${MODELS[@]}" > "$payload"
rscp "$payload" 106 /tmp/homelabv4-ollama-models.txt
rm -f "$payload"

rssh 106 'sudo bash -s' <<'REMOTE'
set -Eeuo pipefail

MODEL_FILE="/tmp/homelabv4-ollama-models.txt"
COMPOSE_ROOT="${OLLAMA_LOCAL_ROOT:-/opt/homelab/ollama}"

validate_model_name() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*(/[A-Za-z0-9][A-Za-z0-9_.-]*)?(:[A-Za-z0-9][A-Za-z0-9_.-]*)?$ ]]
}

echo "VM106 Ollama pull worker"
echo "Compose root: $COMPOSE_ROOT"

if ! command -v docker >/dev/null 2>&1; then
  echo "ERROR: docker is not installed in VM106."
  exit 1
fi

if [[ ! -f "$MODEL_FILE" ]]; then
  echo "ERROR: model request file not found on VM106."
  exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -qx 'hb-ollama'; then
  echo "hb-ollama is not running. Trying compose start."
  if [[ -f "$COMPOSE_ROOT/docker-compose.yml" ]]; then
    cd "$COMPOSE_ROOT"
    docker compose up -d ollama
  fi
fi

echo "Waiting for Ollama API."
for attempt in $(seq 1 90); do
  if curl -fsS http://127.0.0.1:11434/api/tags >/dev/null 2>&1; then
    break
  fi
  if (( attempt % 10 == 0 )); then
    echo "Still waiting for Ollama API ($attempt/90)."
    docker ps --filter name=hb-ollama --format 'container={{.Names}} status={{.Status}}' || true
    docker logs hb-ollama --tail=20 || true
  fi
  sleep 2
done

curl -fsS http://127.0.0.1:11434/api/tags >/dev/null || {
  echo "ERROR: Ollama API is not reachable."
  docker ps --filter name=hb-ollama --format 'container={{.Names}} status={{.Status}}' || true
  docker logs hb-ollama --tail=120 || true
  exit 1
}

installed_models() {
  docker exec hb-ollama ollama list 2>/dev/null | awk 'NR>1 {print $1}'
}

while IFS= read -r model; do
  [[ -n "$model" ]] || continue
  validate_model_name "$model" || { echo "ERROR: invalid model name rejected inside VM106: $model"; exit 2; }
  if installed_models | grep -Fxq "$model"; then
    echo "Already installed: $model"
    continue
  fi
  echo
  echo "Pulling model: $model"
  docker exec hb-ollama ollama pull "$model"
  echo "Pulled model: $model"
done < "$MODEL_FILE"

echo
echo "Installed Ollama models:"
docker exec hb-ollama ollama list
REMOTE

echo "Ollama model pull run completed."
