#!/bin/bash
# Rollback HAProxy + nginx hardening (pure ASCII)
set -u
BAK=$(cat /root/ha-bak-current)
systemctl stop haproxy || true
cp -a "$BAK/etc/nginx/." /etc/nginx/
rm -f /etc/sysctl.d/99-<APP>-concurrency.conf
rm -f /etc/systemd/system.conf.d/90-nofile.conf
rm -f /etc/systemd/system/haproxy.service.d/90-nofile.conf
rm -f /etc/systemd/system/nginx.service.d/90-nofile.conf
rm -f /etc/systemd/system/postgresql.service.d/90-nofile.conf
cp -a "$BAK/limits.conf" /etc/security/limits.conf
systemctl daemon-reload || true
sysctl --system >/dev/null 2>&1 || true
nginx -t
systemctl reload nginx || systemctl restart nginx
systemctl disable --now haproxy || true
K=$(awk '/"/ {gsub(/"/,"",$1); print $1; exit}' /etc/nginx/conf.d/gateway_key.conf)
CODE=$(curl -sS --noproxy '*' -o /dev/null -w "%{http_code}" -H "X-App-Gateway-Key: $K" http://127.0.0.1:8443/)
echo "rollback_check_http_code=$CODE"
[ "$CODE" = "200" ]
