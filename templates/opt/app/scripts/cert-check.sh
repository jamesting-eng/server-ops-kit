#!/bin/bash
# <APP>: TLS certificate expiry guard. Emits [ALERT] within 30 days of expiry.
set -euo pipefail
export LC_ALL=C

PEM="/etc/haproxy/certs/<DB_HOST>.pem"
TLS_PORT="$(awk '/frontend fe_gw/,/default_backend/ {if ($1=="bind") {split($2,a,":"); print a[length(a)]; exit}}' /etc/haproxy/haproxy.cfg 2>/dev/null || echo '8443')"
TLS_HOST="${TLS_HOST:-<DB_HOST>}"
WARN_DAYS=30

if [ ! -r "${PEM}" ]; then
  echo "[ALERT] cert_pem_missing path=${PEM}"
  exit 0
fi
enddate="$(openssl x509 -in "${PEM}" -noout -enddate 2>/dev/null | cut -d= -f2 || true)"
if [ -z "${enddate}" ]; then
  echo "[ALERT] cert_pem_unreadable path=${PEM}"
  exit 0
fi
end_epoch="$(date -u -d "${enddate}" +%s)"
remain_days=$(( (end_epoch - $(date +%s)) / 86400 ))
if [ "${remain_days}" -le "${WARN_DAYS}" ]; then
  echo "[ALERT] cert_expiring host=${TLS_HOST} remain_days=${remain_days} warn_days=${WARN_DAYS} end=${enddate}"
else
  echo "[OK] cert_valid host=${TLS_HOST} remain_days=${remain_days} end=${enddate}"
fi
echo "live_handshake_check: openssl s_client -connect 127.0.0.1:${TLS_PORT} -servername ${TLS_HOST}"
