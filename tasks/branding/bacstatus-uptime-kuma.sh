#!/usr/bin/env bash
set -Eeuo pipefail
source "$(dirname "$0")/_simple-branding.sh"

MODE="${1:-status}"
case "$MODE" in apply|status|restore) ;; *) echo "Usage: $0 apply|status|restore"; exit 2 ;; esac

vm_sudo_bash 103 <<REMOTE
set -Eeuo pipefail
DB="/opt/homelab/uptime-kuma/data/kuma.db"
TITLE="BacStatus"
if [ "$MODE" = "restore" ]; then TITLE="Uptime Kuma"; fi
echo "BacStatus / Uptime Kuma branding: $MODE"
if [ ! -f "\$DB" ]; then
  echo "Uptime Kuma database not found: \$DB"
  docker ps --format 'table {{.Names}}\t{{.Status}}' | grep -E 'hb-uptime-kuma|NAMES' || true
  exit 0
fi
if [ "$MODE" = "status" ]; then
  sqlite3 "\$DB" "select key,value from setting where key in ('title','siteName','entryPage');" || true
  docker ps --format 'table {{.Names}}\t{{.Status}}' | grep -E 'hb-uptime-kuma|NAMES' || true
  exit 0
fi
apt-get update >/dev/null 2>&1 || true
apt-get install -y sqlite3 >/dev/null 2>&1 || true
sqlite3 "\$DB" "insert or replace into setting(key,value,type) values('title','\$TITLE','general');"
if [ "$MODE" = "apply" ]; then
  C="hb-uptime-kuma"
  docker exec "\$C" sh -lc 'set -Eeuo pipefail
ROOT=""
for p in /app/dist /app; do [ -d "$p" ] && ROOT="$p" && break; done
[ -n "$ROOT" ] || exit 0
cat > /tmp/homelab-bacstatus.js <<'"'"'JS'"'"'
/* homelab-bacstatus-branding */
(function () {
  var BRAND = "BacStatus";
  var FROM = /Uptime Kuma/gi;
  function replaceTextNode(node) {
    if (!node || !node.nodeValue || !FROM.test(node.nodeValue)) return;
    node.nodeValue = node.nodeValue.replace(FROM, BRAND);
  }
  function walk(root) {
    try {
      var walker = document.createTreeWalker(root || document.body, NodeFilter.SHOW_TEXT);
      var node;
      while ((node = walker.nextNode())) replaceTextNode(node);
    } catch (_) {}
  }
  function patchAttrs() {
    document.querySelectorAll("[title],[alt],[aria-label]").forEach(function (el) {
      ["title", "alt", "aria-label"].forEach(function (attr) {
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
  setInterval(patch, 1500);
})();
JS
find "$ROOT" -type f -name "*.js" | while read -r file; do
  grep -q "homelab-bacstatus-branding" "$file" 2>/dev/null || cat /tmp/homelab-bacstatus.js >> "$file"
done
if [ -f "$ROOT/index.html" ] && ! grep -q "homelab-bacstatus-branding" "$ROOT/index.html"; then
  cp /tmp/homelab-bacstatus.js "$ROOT/homelab-bacstatus.js"
  sed -i "s#</body>#<script src=\"/homelab-bacstatus.js\"></script></body>#I" "$ROOT/index.html" || true
fi'
fi
cd /opt/homelab/uptime-kuma
docker compose restart uptime-kuma >/dev/null || docker restart hb-uptime-kuma >/dev/null || true
echo "OK: Uptime Kuma title set to \$TITLE"
REMOTE
