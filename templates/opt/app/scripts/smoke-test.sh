#!/bin/bash
# <APP>: live gateway smoke test (no-key / valid-key / oversized body / TLS / routes / limits).
# Never echoes the gateway key. Use --noproxy '*' for local targets.
# Windows-side verification: always write curl.exe explicitly (PowerShell's curl is
# Invoke-WebRequest and rejects native -w / --resolve / --max-time); confirm the
# expected status code is actually printed before claiming verification passed.
#
# 实测无收益已回滚（保持默认，勿重复尝试）：tcp_fastopen 保持默认 1 不启用 TFO；
# db-pool=10 保持默认（10→20 无收益）；nginx POST 结果缓存与 POST Cache-Control 无效；
# 云函数模块级内存缓存无稳定命中；同机只读副本无意义。
set -euo pipefail
export LC_ALL=C

GW_CONF="/etc/nginx/conf.d/gateway_key.conf"
KEY_HEADER="X-App-Gateway-Key"
LISTEN_ADDR="$(awk '/listen / {print $2; exit}' /etc/nginx/sites-available/gateway.conf 2>/dev/null || echo '127.0.0.1:<NGINX_PORT>')"
TLS_PORT="$(awk '/frontend fe_gw/,/default_backend/ {if ($1=="bind") {split($2,a,":"); print a[length(a)]; exit}}' /etc/haproxy/haproxy.cfg 2>/dev/null || echo '<TLS_PORT>')"
TLS_HOST="${TLS_HOST:-<DB_HOST>}"
SCRAPE_HOST="${SCRAPE_HOST:-<SCRAPE_HOST>}"
SCRAPE_PORT="${SCRAPE_PORT:-<SCRAPE_PORT>}"
STATS_PORT="${STATS_PORT:-<STATS_PORT>}"
HEALTH_PATH="${HEALTH_PATH:-<HEALTH_PATH>}"
BACKEND_PATH="${BACKEND_PATH:-/rest/v1/}"
RATE_PROBE="${RATE_PROBE:-0}"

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
ss -tlnp | grep -E ":(${TLS_PORT}|${LISTEN_ADDR##*:}|${STATS_PORT}|${SCRAPE_PORT}|<REST_PORT>)\b" || true
echo "nginx_workers:"
pgrep -a nginx | head -n 4 || true
echo "sysctl_live:"
for k in net.ipv4.tcp_max_tw_buckets net.ipv4.ip_local_port_range net.ipv4.tcp_fastopen; do
  echo "  ${k}=$(sysctl -n "${k}" 2>/dev/null || echo UNKNOWN)"
done

for host in "${TLS_HOST}" "${SCRAPE_HOST}"; do
  if [ -n "${host}" ] && [[ "${host}" != '<'* ]]; then
    echo "tls_handshake host=${host}:"
    openssl s_client -connect "127.0.0.1:${TLS_PORT}" -servername "${host}" -alpn h2 </dev/null 2>/dev/null \
      | grep -E 'ALPN protocol:|subject=|notAfter=' || true
    openssl s_client -connect "127.0.0.1:${TLS_PORT}" -servername "${host}" </dev/null 2>/dev/null \
      | openssl x509 -noout -subject -enddate || true
  fi
done

echo "route_checks:"
code_health_loopback=$(curl -sS --noproxy '*' -o /dev/null -w '%{http_code}' \
  --resolve "${SCRAPE_HOST}:${TLS_PORT}:127.0.0.1" \
  "https://${SCRAPE_HOST}:${TLS_PORT}${HEALTH_PATH}" || true)
echo "scrape_health_loopback_status=${code_health_loopback} expected=200_or_404"
echo "scrape_health_external_check=run from a non-loopback client; expected=403 (loopback only)"

if [ "${RATE_PROBE}" = "1" ]; then
  rate_429=0
  for _ in $(seq 1 65); do
    c=$(curl -sS --noproxy '*' -o /dev/null -w '%{http_code}' \
      --resolve "${SCRAPE_HOST}:${TLS_PORT}:127.0.0.1" \
      "https://${SCRAPE_HOST}:${TLS_PORT}/" || true)
    [ "${c}" = "429" ] && rate_429=$((rate_429 + 1))
  done
  echo "scrape_rate_429_count=${rate_429} expected=gt0"
else
  echo "rate_limit_429_probe=skipped (set RATE_PROBE=1; limits: gpc0>20/min, 10s>60, 60s>600, conn_cur>40)"
fi

echo "effective_limits:"
pid="$(pgrep -f haproxy | head -n1 || true)"
[ -n "${pid}" ] && grep -E 'Max open files' "/proc/${pid}/limits" || true

[ "${code_no}" = "403" ] && [ "${code_big}" = "413" ] && echo "SMOKE_OK" || echo "SMOKE_FAIL"
