#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="${HOMELABV4_ROOT:-/opt/homelabv4}"
CORE="$ROOT/core/backend/v3.0"

if [[ ! -f "$CORE/utils/remote.sh" ]]; then
  echo "Missing core remote helper: $CORE/utils/remote.sh"
  exit 1
fi

source "$CORE/utils/remote.sh"

echo "Homelabv4 VM107 Chia service diagnose/start"
echo "Target: bacmaster@192.168.50.107"

wait_ssh 107

rssh 107 'bash -s' <<'REMOTE'
set -u

CHIA_ROOT="${CHIA_ROOT:-$HOME/.chia/mainnet}"
DAEMON_PORT="${DAEMON_PORT:-55400}"
export CHIA_ROOT

info(){ printf '[INFO] %s\n' "$*"; }
ok(){ printf '[OK] %s\n' "$*"; }
warn(){ printf '[WARN] %s\n' "$*"; }
bad(){ printf '[ERROR] %s\n' "$*"; }

info "Locating Chia binary and environment..."
CHIA_BIN=""
if [[ -f /opt/chia-blockchain/activate ]]; then
  cd /opt/chia-blockchain || true
  # shellcheck disable=SC1091
  . /opt/chia-blockchain/activate
  CHIA_BIN="chia"
  ok "Loaded /opt/chia-blockchain/activate."
elif [[ -f "$HOME/chia-blockchain/activate" ]]; then
  cd "$HOME/chia-blockchain" || true
  # shellcheck disable=SC1091
  . "$HOME/chia-blockchain/activate"
  CHIA_BIN="chia"
  ok "Loaded $HOME/chia-blockchain/activate."
elif [[ -x /opt/chia-blockchain/venv/bin/chia ]]; then
  CHIA_BIN="/opt/chia-blockchain/venv/bin/chia"
  warn "Using direct venv chia binary."
elif command -v chia >/dev/null 2>&1; then
  CHIA_BIN="$(command -v chia)"
  warn "Using chia from PATH: $CHIA_BIN"
else
  bad "Chia binary not found."
  exit 10
fi

info "CHIA_ROOT=$CHIA_ROOT"
info "Chia version: $($CHIA_BIN version 2>/dev/null || echo unknown)"

info "Stopping existing Chia services..."
$CHIA_BIN stop all -d || true
sleep 5

info "Starting farmer-no-wallet..."
$CHIA_BIN start farmer-no-wallet -r
FNW_RC=$?
if [[ "$FNW_RC" -eq 0 ]]; then
  ok "farmer-no-wallet start command returned success."
else
  bad "farmer-no-wallet failed. rc=$FNW_RC"
fi

sleep 8
info "Starting wallet..."
$CHIA_BIN start wallet
WALLET_RC=$?
if [[ "$WALLET_RC" -eq 0 ]]; then
  ok "wallet start command returned success."
else
  bad "wallet failed. rc=$WALLET_RC"
fi

sleep 8
info "Listening ports:"
if command -v ss >/dev/null 2>&1; then
  ss -ltnp 2>/dev/null | grep -E ":(${DAEMON_PORT}|8444|8447|8448|8555|9256)\b" || warn "Expected Chia ports are not visible yet."
elif command -v netstat >/dev/null 2>&1; then
  netstat -ltnp 2>/dev/null | grep -E ":(${DAEMON_PORT}|8444|8447|8448|8555|9256)\b" || warn "Expected Chia ports are not visible yet."
else
  warn "ss/netstat not available."
fi

info "chia show -s:"
$CHIA_BIN show -s || true

info "chia farm summary:"
$CHIA_BIN farm summary || true

LOG="$CHIA_ROOT/log/debug.log"
info "Recent Chia errors from $LOG:"
if [[ -f "$LOG" ]]; then
  grep -iE "ERROR|CRITICAL|Traceback|Exception|failed|Address already in use|Permission denied|database is locked|No keys|keyring|passphrase|Invalid" "$LOG" | tail -n 140 || true
else
  warn "debug.log not found."
fi

info "Diagnosis hints:"
if [[ -f "$LOG" ]] && grep -qiE "Permission denied|Errno 13" "$LOG"; then
  bad "Permission denied appears in logs. Check ownership under ~/.chia and ~/.chia_keys."
  echo "Suggested command: sudo chown -R $(whoami):$(id -gn) ~/.chia ~/.chia_keys"
fi
if [[ -f "$LOG" ]] && grep -qiE "Address already in use" "$LOG"; then
  bad "Address already in use appears in logs. Reboot VM107 if stale processes hold ports."
fi
if [[ -f "$LOG" ]] && grep -qiE "database is locked" "$LOG"; then
  bad "database is locked appears in logs. Reboot VM107 and retry."
fi
if [[ -f "$LOG" ]] && grep -qiE "No keys|keyring|passphrase|Unlock Keyring" "$LOG"; then
  bad "Keyring/keys issue appears in logs. Run: $CHIA_BIN keys show"
fi

if [[ "$FNW_RC" -eq 0 && "$WALLET_RC" -eq 0 ]]; then
  ok "Chia start commands succeeded. Close and reopen Windows Chia GUI after GUI config is applied."
else
  bad "At least one Chia service start command failed."
  exit 11
fi
REMOTE
