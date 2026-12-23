#!/bin/bash
# <APP>: read-only host baseline check (OS, resources, listeners, time, SSH).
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
for svc in haproxy nginx postgrest postgresql; do
  echo "  ${svc}=$(systemctl is-active "${svc}" 2>/dev/null || true)"
done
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
