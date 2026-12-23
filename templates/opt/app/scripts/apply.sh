#!/bin/bash
# <APP>: install rendered templates in order, with backup and smoke verification.
# Dry-run by default; pass --apply to write files and restart services.
set -euo pipefail

APPLY=0
[ "${1:-}" = "--apply" ] && APPLY=1
SRC="${2:-$(cd "$(dirname "$0")/.." && pwd)}"
STAMP="$(date +%Y%m%d-%H%M%S)"
BAK="/root/<APP>-bak-${STAMP}"

# Each pair is "source_under_templates|destination_path".
PAIRS="
etc/nginx/nginx.conf|/etc/nginx/nginx.conf
etc/nginx/sites-available/gateway.conf|/etc/nginx/sites-available/gateway.conf
etc/nginx/conf.d/gateway_key.conf|/etc/nginx/conf.d/gateway_key.conf
etc/haproxy/haproxy.cfg|/etc/haproxy/haproxy.cfg
etc/rsyslog.d/49-haproxy.conf|/etc/rsyslog.d/49-haproxy.conf
etc/sysctl.d/99-app-concurrency.conf|/etc/sysctl.d/99-app-concurrency.conf
etc/sysctl.d/91-app-swap.conf|/etc/sysctl.d/91-app-swap.conf
etc/systemd/system.conf.d/90-nofile.conf|/etc/systemd/system.conf.d/90-nofile.conf
etc/systemd/system/haproxy.service.d/90-nofile.conf|/etc/systemd/system/haproxy.service.d/90-nofile.conf
etc/systemd/system/nginx.service.d/90-nofile.conf|/etc/systemd/system/nginx.service.d/90-nofile.conf
etc/systemd/system/postgresql.service.d/90-nofile.conf|/etc/systemd/system/postgresql.service.d/90-nofile.conf
etc/postgresql/17/main/conf.d/90-postgres-tuning.conf|/etc/postgresql/17/main/conf.d/90-postgres-tuning.conf
etc/postgrest/postgrest.conf|/etc/postgrest/postgrest.conf
etc/logrotate.d/app-services|/etc/logrotate.d/app-services
etc/cron.d/app-cron|/etc/cron.d/app-cron
etc/security/limits.d/90-app-nofile.conf|/etc/security/limits.d/90-app-nofile.conf
"

if [ "${APPLY}" -eq 0 ]; then
  echo "=== DRY RUN - no files written, no services restarted ==="
  echo "$PAIRS" | while IFS='|' read -r rel dst; do
    [ -n "${rel}" ] || continue
    src="${SRC}/${rel}"
    if [ -f "${src}" ]; then
      echo "WOULD_INSTALL ${rel} -> ${dst} ($(stat -c %s "${src}") bytes)"
    else
      echo "MISSING_TEMPLATE ${rel}"
    fi
  done
  echo "PASS --apply to back up current files to ${BAK} and install."
  exit 0
fi

install -d -m 700 "${BAK}"
echo "$PAIRS" | while IFS='|' read -r rel dst; do
  [ -n "${rel}" ] || continue
  src="${SRC}/${rel}"
  [ -f "${src}" ] || { echo "MISSING_TEMPLATE ${rel}" >&2; exit 1; }
  mkdir -p "$(dirname "${dst}")"
  # Preserve the original directory tree under the backup root.
  bak_path="${BAK}${dst}"
  mkdir -p "$(dirname "${bak_path}")"
  if [ -e "${dst}" ]; then
    cp -a "${dst}" "${bak_path}"
    echo "BACKUP ${dst} -> ${bak_path}"
  fi
  cp "${src}" "${dst}"
  # Secret-bearing configs must stay 0600; detect via quiet grep without echoing values.
  # Markers are config key names so they survive template rendering.
  if grep -qE 'stats auth|db-uri|jwt-secret|http_x_app_gateway_key' "${src}"; then
    chmod 600 "${dst}"
  fi
  echo "INSTALLED ${dst}"
done

# Effective limits first: systemd reads its own config, not limits.conf.
systemctl daemon-reload
sysctl --system >/dev/null 2>&1 || true
nginx -t
haproxy -c -f /etc/haproxy/haproxy.cfg
# Use restart, not reload: a reload can silently no-op on some versions.
systemctl restart nginx
systemctl restart haproxy
systemctl restart postgrest
echo "APPLY_OK backup=${BAK}"
echo "Run smoke-test.sh to verify live state."
