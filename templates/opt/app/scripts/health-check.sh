#!/usr/bin/env bash
# <APP> health check (local logging + WeCom alert channel)
set -euo pipefail
export LC_ALL=C

LOG_DIR="/var/log/<APP>"
MANIFEST_CHECK="/opt/<APP>/scripts/runtime-manifest-check.sh"
MANIFEST_LOG="${LOG_DIR}/runtime-manifest.log"
BACKUP_LOG="${LOG_DIR}/db-backup.log"
# Point CUSTOM_CRON_LOG / CUSTOM_CRON_REGEX at your own periodic job's log.
CUSTOM_CRON_LOG="${LOG_DIR}/custom-cron.log"
CUSTOM_CRON_REGEX='^\{"rows":[0-9]+\}$'
DISK_THRESHOLD=85
MEM_MIN_MB=200
PG_MAX_CONN=45
BACKUP_MAX_AGE_SEC=93600
CUSTOM_CRON_MAX_AGE_SEC=900

mkdir -p "${LOG_DIR}"
chmod 750 "${LOG_DIR}" 2>/dev/null || true
touch "${LOG_DIR}/health.log"
chmod 640 "${LOG_DIR}/health.log" 2>/dev/null || true

OUTPUT=""
emit() { printf '%s\n' "$*"; OUTPUT="${OUTPUT}$*"$'\n'; }
ok() { emit "[OK] $*"; }
alert() { emit "[ALERT] $*"; }

emit "=== HEALTH-CHECK $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="

# 1. Root filesystem usage
disk_pct=$(df -P / | awk 'NR==2 {gsub(/%/,"",$5); print $5+0}')
if [ "${disk_pct}" -ge "${DISK_THRESHOLD}" ]; then
  alert "disk_root=${disk_pct}% threshold=${DISK_THRESHOLD}%"
else
  ok "disk_root=${disk_pct}% threshold=${DISK_THRESHOLD}%"
fi

# 2. Memory availability and swap usage
mem_avail_mb=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)
if [ "${mem_avail_mb}" -lt "${MEM_MIN_MB}" ]; then
  alert "mem_available_mb=${mem_avail_mb} min=${MEM_MIN_MB}MB"
else
  ok "mem_available_mb=${mem_avail_mb} min=${MEM_MIN_MB}MB"
fi
swap_total_kb=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)
swap_free_kb=$(awk '/^SwapFree:/ {print $2}' /proc/meminfo)
if [ "${swap_total_kb}" -gt 0 ]; then
  swap_used_pct=$(( (swap_total_kb - swap_free_kb) * 100 / swap_total_kb ))
else
  swap_used_pct=0
fi
ok "swap_used_pct=${swap_used_pct}% total_kb=${swap_total_kb} swappiness=$(cat /proc/sys/vm/swappiness)"

# 3. PostgreSQL client backend connections
pg_conn=$(sudo -u postgres psql -d postgres -X -q -t -A -c "select count(*) from pg_stat_activity where backend_type='client backend'" 2>/dev/null || true)
if [ -z "${pg_conn}" ]; then
  alert "pg_connections=UNKNOWN max=60 threshold=${PG_MAX_CONN}"
else
  pg_conn=$((pg_conn + 0))
  if [ "${pg_conn}" -ge "${PG_MAX_CONN}" ]; then
    alert "pg_connections=${pg_conn}/60 threshold=${PG_MAX_CONN}"
  else
    ok "pg_connections=${pg_conn}/60 threshold=${PG_MAX_CONN}"
  fi
fi

# 4. Critical services
for svc in haproxy nginx postgrest postgresql; do
  state=$(systemctl is-active "${svc}" 2>/dev/null || true)
  if [ "${state}" = "active" ]; then
    ok "service_${svc}=${state}"
  else
    alert "service_${svc}=${state:-unknown}"
  fi
done

# 5. 5xx responses in the last 5 minutes (nginx access logs and haproxy log)
minute_prefixes=""
for m in 0 1 2 3 4 5; do
  minute_prefixes="${minute_prefixes} $(date -d "${m} minutes ago" '+%d/%b/%Y:%H:%M')"
done

count_5xx() {
  local file="$1" p n total=0
  for p in ${minute_prefixes}; do
    if [ -r "${file}" ]; then
      n=$(awk -v pfx="[${p}" 'index($0, pfx) > 0 && $9 ~ /^5[0-9][0-9]$/ {c++} END {print c+0}' "${file}")
      total=$((total + n))
    fi
  done
  printf '%s\n' "${total}"
}

ngx_5xx=0
ngx_observable=0
for f in /var/log/nginx/access.log "/var/log/nginx/<APP>-db.access.log"; do
  if [ -r "${f}" ]; then
    ngx_observable=1
    ngx_5xx=$((ngx_5xx + $(count_5xx "${f}")))
  fi
done
if [ "${ngx_observable}" -eq 0 ]; then
  alert "nginx_5xx_5m=NOT_OBSERVABLE (no readable access log)"
elif [ "${ngx_5xx}" -gt 0 ]; then
  alert "nginx_5xx_5m=${ngx_5xx}"
else
  ok "nginx_5xx_5m=${ngx_5xx}"
fi
if [ -r /var/log/haproxy.log ]; then
  haproxy_5xx=$(count_5xx /var/log/haproxy.log)
  if [ "${haproxy_5xx}" -gt 0 ]; then
    alert "haproxy_5xx_5m=${haproxy_5xx}"
  else
    ok "haproxy_5xx_5m=${haproxy_5xx}"
  fi
else
  alert "haproxy_5xx_5m=NOT_OBSERVABLE (no readable haproxy log)"
fi

# 6. Backup freshness: last status=OK within 26 hours
backup_age="UNKNOWN"
if [ -r "${BACKUP_LOG}" ]; then
  last_ok_ts=$(grep 'status=OK' "${BACKUP_LOG}" | tail -n 1 | awk '{print $1" "$2}' || true)
  if [ -n "${last_ok_ts}" ]; then
    last_ok_epoch=$(date -d "${last_ok_ts}" +%s 2>/dev/null || true)
    if [ -n "${last_ok_epoch}" ]; then
      backup_age=$(( $(date +%s) - last_ok_epoch ))
    fi
  fi
fi
if [ "${backup_age}" = "UNKNOWN" ]; then
  alert "backup_last_ok=UNKNOWN threshold=26h"
elif [ "${backup_age}" -gt "${BACKUP_MAX_AGE_SEC}" ] || [ "${backup_age}" -lt 0 ]; then
  alert "backup_age_sec=${backup_age} threshold=${BACKUP_MAX_AGE_SEC}"
else
  ok "backup_age_sec=${backup_age} threshold=${BACKUP_MAX_AGE_SEC}"
fi

# 7. Custom periodic job freshness, last line shape and recent errors
cron_age="UNKNOWN"
if [ -r "${CUSTOM_CRON_LOG}" ]; then
  cron_mtime=$(stat -c %Y "${CUSTOM_CRON_LOG}")
  cron_age=$(( $(date +%s) - cron_mtime ))
fi
last_line=$(grep -v '^[[:space:]]*$' "${CUSTOM_CRON_LOG}" 2>/dev/null | tail -n 1 || true)
recent_err=$(tail -n 10 "${CUSTOM_CRON_LOG}" 2>/dev/null | grep -ciE 'error|exception|traceback|failed|fail' || true)
if [ "${cron_age}" = "UNKNOWN" ]; then
  alert "custom_cron=UNKNOWN (log missing) path=${CUSTOM_CRON_LOG}"
elif ! printf '%s' "${last_line}" | grep -qE "${CUSTOM_CRON_REGEX}"; then
  alert "custom_cron_last_line=UNEXPECTED age_sec=${cron_age}"
elif [ "${recent_err}" -gt 0 ]; then
  alert "custom_cron_recent_errors=${recent_err} age_sec=${cron_age}"
elif [ "${cron_age}" -gt "${CUSTOM_CRON_MAX_AGE_SEC}" ]; then
  alert "custom_cron_stale_age_sec=${cron_age} threshold=${CUSTOM_CRON_MAX_AGE_SEC}"
else
  ok "custom_cron=${last_line} age_sec=${cron_age} recent_errors=0"
fi

# 8. Runtime manifest check is invoked here (no extra cron line needed)
if [ -x "${MANIFEST_CHECK}" ]; then
  "${MANIFEST_CHECK}" >/dev/null 2>&1 || true
  if [ -r "${MANIFEST_LOG}" ]; then
    last_alerts=$(awk '/^=== RUN / {n=0; next} /^\[ALERT\]/ {n++} END {print n+0}' "${MANIFEST_LOG}")
    if [ "${last_alerts}" -gt 0 ]; then
      alert "runtime_manifest_alerts=${last_alerts} see=${MANIFEST_LOG}"
    else
      ok "runtime_manifest=clean log=${MANIFEST_LOG}"
    fi
  else
    alert "runtime_manifest_log=MISSING"
  fi
else
  alert "runtime_manifest_check=MISSING"
fi

emit "=== END $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="

# 9. WeCom alert notification: send only [ALERT] lines; normal run clears cooldown state
alerts=$(printf '%s' "${OUTPUT}" | grep '^\[ALERT\]' || true)
printf '%s' "${alerts}" | /opt/<APP>/scripts/alert-notify.sh || true
exit 0
