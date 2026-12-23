#!/usr/bin/env bash
# <APP> runtime manifest consistency check
set -euo pipefail
export LC_ALL=C

LOG_FILE="/var/log/<APP>/runtime-manifest.log"
OP_DIR="/opt/<APP>"
# Set PINNED_SCRIPT / PINNED_SHA to the runtime script that cron actually executes.
# List every required crontab marker in EXPECTED_MARKERS (space-separated).
PINNED_SCRIPT="${OP_DIR}/scripts/periodic-sync.mjs"
PINNED_SHA="<PINNED_SHA256>"
EXPECTED_MARKERS="<APP>:periodic-sync <APP>:db-backup <APP>:health-check"
EXPECTED_MARKER_COUNT=3

mkdir -p "$(dirname "${LOG_FILE}")"
touch "${LOG_FILE}"
chmod 640 "${LOG_FILE}" 2>/dev/null || true

log() { printf '%s\n' "$*" | tee -a "${LOG_FILE}"; }
ok() { log "[OK] $*"; }
alert() { log "[ALERT] $*"; }

log "=== RUN $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="

# 1. Runtime script vs repository truth source (git if present, else pinned baseline)
base_name=$(basename "${PINNED_SCRIPT}")
if [ -d "${OP_DIR}/.git" ] && git -C "${OP_DIR}" rev-parse --verify "HEAD:scripts/${base_name}" >/dev/null 2>&1; then
  repo_sha=$(git -C "${OP_DIR}" show "HEAD:scripts/${base_name}" | sha256sum | awk '{print $1}')
  source_label="git:HEAD:scripts/${base_name}"
else
  repo_sha="${PINNED_SHA}"
  source_label="pinned-baseline"
fi
if [ -f "${PINNED_SCRIPT}" ]; then
  server_sha=$(sha256sum "${PINNED_SCRIPT}" | awk '{print $1}')
  if [ "${server_sha}" = "${repo_sha}" ]; then
    ok "${base_name} match source=${source_label} sha256=${server_sha}"
  else
    alert "${base_name} MISMATCH source=${source_label} server=${server_sha} repo=${repo_sha}"
  fi
else
  alert "${base_name} MISSING"
fi

# 2. crontab <APP> markers
crontab_text=$(crontab -l 2>/dev/null || true)
marker_count=$(printf '%s\n' "${crontab_text}" | grep -c '# <APP>:' || true)
if [ "${marker_count}" -eq "${EXPECTED_MARKER_COUNT}" ]; then
  ok "crontab <APP> markers=${marker_count}"
else
  alert "crontab <APP> markers=${marker_count} expected=${EXPECTED_MARKER_COUNT}"
fi
for marker in ${EXPECTED_MARKERS}; do
  if printf '%s\n' "${crontab_text}" | grep -q "# ${marker}"; then
    ok "crontab marker=${marker}"
  else
    alert "crontab marker MISSING=${marker}"
  fi
done

# 3. Key service config files and syntax checks
for cfg in /etc/nginx/nginx.conf /etc/nginx/sites-available/gateway.conf /etc/haproxy/haproxy.cfg /etc/postgrest/postgrest.conf; do
  if [ -f "${cfg}" ]; then
    ok "config_exists=${cfg}"
  else
    alert "config_missing=${cfg}"
  fi
done
if nginx -t >/dev/null 2>&1; then
  ok "nginx_-t=PASS"
else
  alert "nginx_-t=FAIL"
fi
if haproxy -c -f /etc/haproxy/haproxy.cfg >/dev/null 2>&1; then
  ok "haproxy_-c=PASS"
else
  alert "haproxy_-c=FAIL"
fi

log "=== END $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="
exit 0
