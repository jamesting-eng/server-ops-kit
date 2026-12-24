#!/bin/bash
# <APP>: dual TLS certificate expiry guard (<DB_HOST> + <SCRAPE_HOST>).
# Emits [ALERT] within 30 days of expiry for EITHER certificate.
# Windows-side verification: always write curl.exe explicitly (PowerShell's curl is
# Invoke-WebRequest and rejects native -w / --resolve / --max-time); confirm the
# expected status code is actually printed before claiming verification passed.
#
# 实测无收益已回滚（保持默认，勿重复尝试）：tcp_fastopen 保持默认 1 不启用 TFO；
# db-pool=10 保持默认（10→20 无收益）；nginx POST 结果缓存与 POST Cache-Control 无效；
# 云函数模块级内存缓存无稳定命中；同机只读副本无意义。
set -euo pipefail
export LC_ALL=C

TLS_PORT="$(awk '/frontend fe_gw/,/default_backend/ {if ($1=="bind") {split($2,a,":"); print a[length(a)]; exit}}' /etc/haproxy/haproxy.cfg 2>/dev/null || echo '<TLS_PORT>')"
WARN_DAYS=30
CERT_DIR="/etc/haproxy/certs"
PRIMARY_HOST="${TLS_HOST:-<DB_HOST>}"
SCRAPE_HOST="${SCRAPE_HOST:-<SCRAPE_HOST>}"

check_cert() {
  local slot="$1" host="$2" pem=""
  # Both PEMs are loaded from the directory; renew BOTH before <CERT_EXPIRY>.
  if [ "${slot}" = "primary" ]; then
    pem="${CERT_DIR}/${PRIMARY_HOST}.pem"
  else
    pem="${CERT_DIR}/${SCRAPE_HOST}.pem"
  fi
  if [ ! -r "${pem}" ]; then
    echo "[ALERT] cert_pem_missing slot=${slot} path=${pem}"
    return 0
  fi
  local enddate end_epoch remain_days
  enddate="$(openssl x509 -in "${pem}" -noout -enddate 2>/dev/null | cut -d= -f2 || true)"
  if [ -z "${enddate}" ]; then
    echo "[ALERT] cert_pem_unreadable slot=${slot} path=${pem}"
    return 0
  fi
  end_epoch="$(date -u -d "${enddate}" +%s)"
  remain_days=$(( (end_epoch - $(date +%s)) / 86400 ))
  if [ "${remain_days}" -le "${WARN_DAYS}" ]; then
    echo "[ALERT] cert_expiring slot=${slot} host=${host} remain_days=${remain_days} warn_days=${WARN_DAYS} end=${enddate}"
  else
    echo "[OK] cert_valid slot=${slot} host=${host} remain_days=${remain_days} end=${enddate}"
  fi
  echo "live_handshake_check: openssl s_client -connect 127.0.0.1:${TLS_PORT} -servername ${host}"
}

check_cert primary "${PRIMARY_HOST}"
check_cert scrape "${SCRAPE_HOST}"
