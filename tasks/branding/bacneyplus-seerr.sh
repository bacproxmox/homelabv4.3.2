#!/usr/bin/env bash
set -Eeuo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/core-bridge.sh"
source "$DIR/_simple-branding.sh"

MODE="${1:-status}"
case "$MODE" in apply|status|restore) ;; *) echo "Usage: $0 apply|status|restore"; exit 2 ;; esac

if [[ "$MODE" == "apply" ]]; then
  echo "Bacneyplus / Seerr branding and login repair"
  run_v4_core "config/seerr/full-auto-config.sh"
fi

vm_sudo_bash 102 <<REMOTE
set -Eeuo pipefail
SETTINGS="/opt/homelab/seerr/config/settings.json"
TITLE="Bacneyplus"
if [ "$MODE" = "restore" ]; then TITLE="Seerr"; fi
echo "Bacneyplus / Seerr status: $MODE"
if [ ! -f "\$SETTINGS" ]; then
  echo "Seerr settings not found: \$SETTINGS"
  docker ps --format 'table {{.Names}}\t{{.Status}}' | grep -E 'hb-seerr|NAMES' || true
  exit 0
fi
if [ "$MODE" = "status" ]; then
  jq -r '.main.applicationTitle // empty, .main.localLogin // empty, .main.mediaServerLogin // empty' "\$SETTINGS" || true
  docker ps --format 'table {{.Names}}\t{{.Status}}' | grep -E 'hb-seerr|NAMES' || true
  exit 0
fi
python3 - "\$SETTINGS" "\$TITLE" <<'PY'
import json, sys
path, title = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as handle:
    data = json.load(handle)
data.setdefault("main", {})["applicationTitle"] = title
data["main"]["localLogin"] = True
data["main"]["mediaServerLogin"] = True
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle, ensure_ascii=False, indent=2)
PY
if [ "$MODE" = "apply" ]; then
  C="hb-seerr"
  docker exec "\$C" sh -lc 'set -Eeuo pipefail
BASE=""
for p in /app /usr/src/app; do [ -d "$p" ] && BASE="$p" && break; done
[ -n "$BASE" ] || exit 0
cat > /tmp/homelab-bacneyplus.js <<'"'"'JS'"'"'
/* homelab-bacneyplus-branding */
(function () {
  var BRAND = "Bacneyplus";
  var FROM = /\b(seerr|jellyseerr|overseerr)\b/gi;
  function patchText(node) {
    if (!node || !node.nodeValue || !FROM.test(node.nodeValue)) return;
    node.nodeValue = node.nodeValue.replace(FROM, BRAND);
  }
  function walk(root) {
    try {
      var walker = document.createTreeWalker(root || document.body, NodeFilter.SHOW_TEXT);
      var node;
      while ((node = walker.nextNode())) patchText(node);
    } catch (_) {}
  }
  function patchAttrs() {
    document.querySelectorAll("[title],[alt],[aria-label],[placeholder]").forEach(function (el) {
      ["title", "alt", "aria-label", "placeholder"].forEach(function (attr) {
        var value = el.getAttribute(attr);
        if (value && FROM.test(value)) el.setAttribute(attr, value.replace(FROM, BRAND));
      });
    });
  }
  function patch() {
    if (document.title) document.title = document.title.replace(FROM, BRAND);
    walk(document.body);
    patchAttrs();
  }
  patch();
  new MutationObserver(function () { patch(); }).observe(document.documentElement, { childList: true, subtree: true, characterData: true });
  setInterval(patch, 1200);
})();
JS
for root in "$BASE/.next/static" "$BASE/public" "$BASE"; do
  [ -d "$root" ] || continue
  find "$root" -type f -name "*.js" | while read -r file; do
    grep -q "homelab-bacneyplus-branding" "$file" 2>/dev/null || cat /tmp/homelab-bacneyplus.js >> "$file"
  done
done'
fi
cd /opt/homelab/seerr
docker compose restart seerr >/dev/null || docker restart hb-seerr >/dev/null || true
echo "OK: Seerr title set to \$TITLE"
REMOTE
