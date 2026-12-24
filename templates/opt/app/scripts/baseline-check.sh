#!/bin/bash
# <APP>: read-only host baseline check (OS, resources, listeners, sysctl, time, SSH).
# Windows-side verification: always write curl.exe explicitly (PowerShell's curl is
# Invoke-WebRequest and rejects native -w / --resolve / --max-time); confirm the
# expected status code is actually printed before claiming verification passed.
#
# 实测无收益已回滚（保持默认，勿重复尝试）：tcp_fastopen 保持默认 1 不启用 TFO；
# db-pool=10 保持默认（10→20 无收益）；nginx POST 结果缓存与 POST Cache-Control 无效；
# 云函数模块级内存缓存无稳定命中；同机只读副本无意义。
set -euo pipefail
export LC_ALL=C

echo "=== BASELINE $(date -u '+%Y-%m-%dT%H:%M:%SZ') ==="
echo "host=$(hostname) os=$(. /etc/os-release; echo "${PRETTY_NAME}") kernel=$(uname -r)"
echo "cpu=$(nproc) mem_total_mb=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)"
echo "disk_root=$(df -P / | awk 'NR==2 {print $5}')"
echo "swap_total_kb=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo) swappiness=$(cat /proc/sys/vm/swappiness)"
echo "listeners:"
ss -tlnp | awk 'NR>1 {print $4, $6}' | sort -u | head -n 20
echo "services:"
for svc in haproxy nginx postgrest postgresql rsyslog; do
  echo "  ${svc}=$(systemctl is-active "${svc}" 2>/dev/null || true)"
done
echo "sysctl_live:"
for k in net.core.somaxconn net.core.netdev_max_backlog net.ipv4.tcp_max_syn_backlog \
         net.ipv4.tcp_fin_timeout net.ipv4.tcp_syncookies net.ipv4.tcp_max_tw_buckets \
         net.ipv4.ip_local_port_range net.ipv4.tcp_fastopen; do
  echo "  ${k}=$(sysctl -n "${k}" 2>/dev/null || echo UNKNOWN)"
done
echo "sysctl_conf_overlap:"
grep -E '^(net\.ipv4\.tcp_max_tw_buckets|net\.ipv4\.ip_local_port_range|net\.ipv4\.tcp_fastopen)\s*=' \
  /etc/sysctl.conf 2>/dev/null || true
echo "cert_pems (dual certificate renewal: <DB_HOST> + <SCRAPE_HOST>):"
ls -l /etc/haproxy/certs/ 2>/dev/null || true
echo "time_sync:"
if command -v chronyc >/dev/null 2>&1; then
  chronyc tracking 2>/dev/null | grep -E 'System time|Leap status' || true
else
  echo "  chrony=not_installed"
fi
echo "ssh_config:"
grep -E '^(PasswordAuthentication|PubkeyAuthentication|PermitRootLogin)' /etc/ssh/sshd_config 2>/dev/null || true
echo "effective_limits:"
for svc in haproxy nginx postgresql; do
  pid="$(pgrep -x "${svc}" | head -n1 || true)"
  [ -n "${pid}" ] && echo "  ${svc}=$(grep -E 'Max open files' "/proc/${pid}/limits" | tr -s ' ')" || true
done
echo "=== END ==="
