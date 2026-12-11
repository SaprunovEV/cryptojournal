#!/usr/bin/env bash
# check-binance-permissions.sh — безопасная проверка API-ключа Binance USDT-M Futures.
#
# Что делает:
#   1. Читает BINANCE_API_KEY / BINANCE_SECRET из .env в корне репозитория
#   2. GET  /fapi/v3/account  → ключ, подпись, Enable Reading + Enable Futures
#   3. POST /fapi/v1/leverage с ТЕКУЩИМ значением → проверка торговых прав.
#      Идемпотентно: ставит плечо в то, что уже стоит. Состояние не меняется.
#   4. Печатает вердикт. Значения ключа/секрета НЕ печатает (только prefix/suffix).
#
# Что НЕ делает (сознательно):
#   - не отправляет /fapi/v1/order (создаёт попытку ордера → бесполезно, -4013)
#   - не трогает /fapi/v1/withdraw (нельзя, но и не нужно)
#   - не проверяет Enable Withdrawals / Transfer / Spot через API — это глазами в UI
#
# Exit codes:
#   0 — чтение работает (независимо от того, разрешена ли торговля)
#   1 — чтение не работает (ключ/права/IP)
#   2 — проблема с .env (нет файла, пусто, битый формат)
#   3 — ошибка окружения (нет curl / openssl)
#
# Usage:
#   bash infra/scripts/check-binance-permissions.sh
#   bash infra/scripts/check-binance-permissions.sh --symbol ETHUSDT

set -u

# ---------- args ----------
SYMBOL="BTCUSDT"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --symbol)  SYMBOL="${2:-}"; shift 2 ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

# ---------- paths & log ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
LOG_DIR="$REPO_ROOT/logs"
LOG_FILE="$LOG_DIR/binance-permissions-$(date +%Y%m%d-%H%M%S).log"
mkdir -p "$LOG_DIR"

# дублируем весь вывод в лог (IDE-runner иногда закрывает окно)
exec > >(tee -a "$LOG_FILE") 2>&1

echo "=== Binance permissions check $(date -u +%FT%TZ) ==="
echo "repo:   $REPO_ROOT"
echo "symbol: $SYMBOL"
echo "log:    $LOG_FILE"
echo

# ---------- environment ----------
command -v curl    >/dev/null 2>&1 || { echo "FATAL: curl not found"; exit 3; }
command -v openssl >/dev/null 2>&1 || { echo "FATAL: openssl not found (install OpenSSL or use Git Bash with OpenSSL)"; exit 3; }

# ---------- load .env ----------
ENV_FILE="$REPO_ROOT/.env"
if [[ ! -f "$ENV_FILE" ]]; then
  echo "FATAL: $ENV_FILE not found"
  echo "       cp .env.example .env  and fill BINANCE_API_KEY / BINANCE_SECRET"
  exit 2
fi

K=$(grep '^BINANCE_API_KEY=' "$ENV_FILE" | head -1 | cut -d= -f2- | tr -d '\r\n')
S=$(grep '^BINANCE_SECRET='  "$ENV_FILE" | head -1 | cut -d= -f2- | tr -d '\r\n')

if [[ -z "${K:-}" || -z "${S:-}" ]]; then
  echo "FATAL: BINANCE_API_KEY or BINANCE_SECRET is empty in .env"
  exit 2
fi
if ! printf '%s' "$K" | LC_ALL=C grep -qE '^[A-Za-z0-9]{64}$'; then
  echo "FATAL: BINANCE_API_KEY is not 64 alnum chars (len=${#K})"
  echo "       Typical cause: CRLF in .env (run: tr -d '\\r' < .env > .env.clean && mv .env.clean .env)"
  exit 2
fi
if ! printf '%s' "$S" | LC_ALL=C grep -qE '^[A-Za-z0-9]{64}$'; then
  echo "FATAL: BINANCE_SECRET is not 64 alnum chars (len=${#S})"
  exit 2
fi

echo "key:    ${K:0:4}…${K: -4} (len=${#K})"
echo "secret: ${S:0:4}…${S: -4} (len=${#S})"
echo

# ---------- helpers ----------
sign() { printf '%s' "$1" | openssl dgst -sha256 -hmac "$S" | awk '{print $2}'; }

# extract leverage for $SYMBOL from /fapi/v3/account JSON
extract_leverage() {
  local body="$1"
  if command -v jq >/dev/null 2>&1; then
    echo "$body" | jq -r --arg sym "$SYMBOL" \
      '.positions[] | select(.symbol==$sym) | .leverage' 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    echo "$body" | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    print(next((p['leverage'] for p in d.get('positions', []) if p['symbol'] == '$SYMBOL'), ''))
except Exception:
    print('')
" 2>/dev/null
  elif command -v python >/dev/null 2>&1; then
    echo "$body" | python -c "
import sys, json
try:
    d = json.load(sys.stdin)
    print(next((p['leverage'] for p in d.get('positions', []) if p['symbol'] == '$SYMBOL'), ''))
except Exception:
    print('')
" 2>/dev/null
  else
    # fallback: fragile regex (works if leverage follows symbol in JSON)
    echo "$body" | grep -o "\"symbol\":\"$SYMBOL\"[^}]*\"leverage\":\"[0-9]*\"" \
      | grep -o '"leverage":"[0-9]*"' | head -1 | grep -o '[0-9]*'
  fi
}

# parse a "<body>\n__HTTP__<code>" blob into two variables
split_resp() {
  local blob="$1" __body __http
  __http=$(printf '%s\n' "$blob" | tail -1 | sed 's/^.*__HTTP__//')
  __body=$(printf '%s\n' "$blob" | sed '$d')
  printf '%s\n%s\n' "$__http" "$__body"
}

# ============================================================================
# Test 1: Read — GET /fapi/v3/account
# ============================================================================
echo "--- Test 1: read permissions (GET /fapi/v3/account) ---"
TS=$(date +%s000)
QS="timestamp=${TS}&recvWindow=5000"
SIG=$(sign "$QS")
ACCOUNT_BLOB=$(curl -sS -w '\n__HTTP__%{http_code}' -H "X-MBX-APIKEY: $K" \
  "https://fapi.binance.com/fapi/v3/account?${QS}&signature=${SIG}")

ACCOUNT_HTTP=$(printf '%s\n' "$ACCOUNT_BLOB" | tail -1 | sed 's/^.*__HTTP__//')
ACCOUNT_BODY=$(printf '%s\n' "$ACCOUNT_BLOB" | sed '$d')

echo "HTTP $ACCOUNT_HTTP"
echo "body: ${ACCOUNT_BODY:0:240}${ACCOUNT_BODY:+…}"
echo

if [[ "$ACCOUNT_HTTP" != "200" ]]; then
  echo "RESULT: FAIL — read is not working"
  case "$ACCOUNT_BODY" in
    *-2014*)
      echo "HINT: -2014 key not recognized. Likely:"
      echo "      a) key/secret swapped in .env → try: TMP=\$K; K=\$S; S=\$TMP; re-run with swapped values"
      echo "      b) old key still in .env → compare K prefix with Binance UI"
      echo "      c) testnet key on mainnet → check where key was created"
      ;;
    *-2015*[Ii][Pp]*|-2015*\"msg\":*IP*)
      echo "HINT: -2015 with IP. egress IP not in whitelist."
      echo "      current egress: $(curl -sS ifconfig.me 2>/dev/null || echo '<unknown>')"
      echo "      action: Binance → API Management → key → Edit restrictions → update whitelist, or disable it"
      ;;
    *-2015*)
      echo "HINT: -2015 key recognized but no permissions."
      echo "      action: Binance → API Management → key → Edit restrictions → ENABLE 'Enable Futures'"
      echo "      (restrictions do NOT carry over when recreating a key — this is the #1 cause)"
      ;;
    *-1022*)
      echo "HINT: -1022 signature invalid. Likely BINANCE_SECRET is not the real secret (swapped with key?)"
      ;;
    *)
      echo "HINT: unexpected response, inspect body above"
      ;;
  esac
  echo
  echo "RESULT: FAIL"
  exit 1
fi

LEVERAGE=$(extract_leverage "$ACCOUNT_BODY" | tr -d '\r\n')
if [[ -z "${LEVERAGE:-}" ]]; then
  echo "WARN: could not extract leverage for $SYMBOL; skipping write test"
  echo
  echo "RESULT: PASS (read ok, write test skipped)"
  exit 0
fi

echo "current leverage for $SYMBOL: $LEVERAGE"
echo "RESULT: PASS — read works"
echo

# ============================================================================
# Test 2: Trading rights — POST /fapi/v1/leverage (idempotent)
# ============================================================================
echo "--- Test 2: trading permissions (POST /fapi/v1/leverage=$LEVERAGE, idempotent) ---"
TS=$(date +%s000)
QS="symbol=${SYMBOL}&leverage=${LEVERAGE}&timestamp=${TS}&recvWindow=5000"
SIG=$(sign "$QS")
LEV_BLOB=$(curl -sS -X POST -w '\n__HTTP__%{http_code}' -H "X-MBX-APIKEY: $K" \
  "https://fapi.binance.com/fapi/v1/leverage?${QS}&signature=${SIG}")

LEV_HTTP=$(printf '%s\n' "$LEV_BLOB" | tail -1 | sed 's/^.*__HTTP__//')
LEV_BODY=$(printf '%s\n' "$LEV_BLOB" | sed '$d')

echo "HTTP $LEV_HTTP"
echo "body: $LEV_BODY"
echo

if [[ "$LEV_HTTP" == "200" ]]; then
  echo "RESULT: trading IS permitted on this key"
  echo "HINT:  this is unavoidable for USDT-M Futures (no separate read-only flag exists);"
  echo "       see ADR-008. Compensating measures:"
  echo "         - Enable Withdrawals        = OFF   (critical)"
  echo "       - Permit Universal Transfer = OFF   (critical)"
  echo "       - Enable Spot & Margin      = OFF"
  echo "       - IP Whitelist              = ON if IP is stable, else OFF consciously"
  TRADE_OK=1
elif [[ "$LEV_BODY" == *"-2015"* ]]; then
  echo "RESULT: trading is FORBIDDEN — read-only confirmed by permissions"
  echo "HINT:  best case (read works, trade blocked by Binance)"
  TRADE_OK=0
elif [[ "$LEV_BODY" == *"-1022"* ]]; then
  echo "RESULT: FAIL — signature mismatch on write test (this should not happen after Test 1 passed)"
  exit 1
else
  echo "RESULT: unexpected response, inspect body above"
  exit 1
fi
echo

# ============================================================================
# Summary
# ============================================================================
echo "=== SUMMARY ==="
echo "read:  OK  (GET /fapi/v3/account → 200)"
if [[ "${TRADE_OK:-0}" == "1" ]]; then
  echo "trade: permitted  (expected for USDT-M Futures; see ADR-008)"
else
  echo "trade: forbidden  (best case — read-only by permissions)"
fi
echo
echo "verify in UI (Binance → API Management → Edit restrictions):"
echo "  Enable Reading             ✅"
echo "  Enable Futures             ✅"
echo "  Enable Spot & Margin       ❌"
echo "  Enable Withdrawals         ❌  (critical)"
echo "  Permit Universal Transfer  ❌  (critical)"
echo "  IP Whitelist               ⚠️  ON if IP is stable, else OFF consciously"
echo
echo "log:   $LOG_FILE"
echo "RESULT: PASS"

# IDE-runner иногда закрывает окно — держим только если TTY
# финальная пауза — держим окно даже без TTY (IDE-runner)
echo
echo "=== PRESS CTRL+C OR WAIT 60s TO CLOSE ==="
sleep 60 2>/dev/null || true

exit 0