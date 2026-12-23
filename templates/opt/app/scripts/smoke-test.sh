#!/bin/bash
# <APP>: live gateway smoke test (no-key / valid-key / oversized body / TLS / backend).
# Never echoes the gateway key. Use --noproxy '*' for local targets.
set -euo pipefail
export LC_ALL=C

GW_CONF="/etc/nginx/conf.d/gateway_key.conf"
KEY_HEADER="X-App-Gateway-Key"
LISTEN_ADDR="$(awk '/listen / {print $2; exit}' /etc/nginx/sites-available/gateway.conf 2>/dev/null || echo '127.0.0.1:8444')"
TLS_PORT="$(awk '/frontend fe_gw/,/default_backend/ {if ($1=="bind") {split($2,a,":"); print a[length(a)]; exit}}' /etc/haproxy/haproxy.cfg 2>/dev/null || echo '8443')"
TLS_HOST="${TLS_HOST:-<DB_HOST>}"
BACKEND_PATH="${BACKEND_PATH:-/rest/v1/}"

KEY="$(awk '/"/ {gsub(/"/,"",$1); print $1; exit}' "${GW_CONF}" | tr -d '\r')"
[ -n "${KEY}" ] || { echo "SMOKE FAIL: gateway key not found"; exit 1; }

echo "=== SMOKE $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="
code_no=$(curl -sS --noproxy '*' -o /dev/null -w '%{http_code}' "http://${LISTEN_ADDR}${BACKEND_PATH}" || true)
echo "no_key_status=${code_no} expected=403"
code_ok=$(curl -sS --noproxy '*' -o /dev/null -w '%{http_code}' -H "${KEY_HEADER}: ${KEY}" "http://${LISTEN_ADDR}${BACKEND_PATH}" || true)
echo "valid_key_status=${code_ok} expected=200_or_404"

oversized="$(mktemp)"
head -c 9437184 /dev/zero | tr '\0' 'a' > "${oversized}"
code_big=$(curl -sS --noproxy '*' -o /dev/null -w '%{http_code}' -H "${KEY_HEADER}: ${KEY}" \
  -H 'Content-Type: application/octet-stream' --data-binary "@${oversized}" \
  "http://${LISTEN_ADDR}${BACKEND_PATH}" || true)
echo "oversized_body_status=${code_big} expected=413"
python3 - "${oversized}" <<'PY'
import os, sys
os.remove(sys.argv[1])
PY

echo "listeners:"
ss -tlnp | grep -E ":(${TLS_PORT}|${LISTEN_ADDR##*:}|8404|3000|5432)\b" || true
echo "nginx_workers:"
pgrep -a nginx | head -n 4 || true

if [ -n "${TLS_HOST}" ] && [[ "${TLS_HOST}" != '<'* ]]; then
  echo "tls_handshake:"
  openssl s_client -connect "127.0.0.1:${TLS_PORT}" -servername "${TLS_HOST}" </dev/null 2>/dev/null \
    | openssl x509 -noout -subject -enddate || true
fi

echo "effective_limits:"
pid="$(pgrep -f haproxy | head -n1 || true)"
[ -n "${pid}" ] && grep -E 'Max open files' "/proc/${pid}/limits" || true

[ "${code_no}" = "403" ] && [ "${code_big}" = "413" ] && echo "SMOKE_OK" || echo "SMOKE_FAIL"
