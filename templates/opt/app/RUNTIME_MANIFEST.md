# Runtime Path Manifest - <APP>

> Purpose: pin the sha256 of the scripts that cron ACTUALLY executes and the config files that
> are live on disk. Code-fixed does not mean path-fixed. Update this file whenever a live
> script or config changes, and run runtime-manifest-check.sh after every cron cycle.
>
> Windows-side verification: always write `curl.exe` explicitly (PowerShell's `curl` is
> `Invoke-WebRequest` and rejects native `-w` / `--resolve` / `--max-time`); confirm the
> expected status code is actually printed before claiming verification passed.

## 1. Runtime scripts (sha256 baseline)

| Path | sha256 |
|---|---|
| `/opt/<APP>/scripts/<PINNED_SCRIPT>` | `<PINNED_SHA256>` |

## 2. Crontab markers

Every scheduled line must carry `# <APP>:<name>` so runtime-manifest-check.sh can count and
verify them. Expected markers: `<APP>:health-check`, `<APP>:db-backup`, `<APP>:cert-check`.

## 3. Service configuration files (paths only, no secrets)

- `/etc/nginx/nginx.conf`, `/etc/nginx/sites-available/gateway.conf`, `/etc/nginx/conf.d/gateway_key.conf`
- `/etc/haproxy/haproxy.cfg`, `/etc/rsyslog.d/49-haproxy.conf`, `/etc/logrotate.d/app-services`
- `/etc/sysctl.d/99-app-concurrency.conf`, `/etc/sysctl.d/91-app-swap.conf`
- `/etc/systemd/system.conf.d/90-nofile.conf`, `/etc/systemd/system/*.service.d/90-nofile.conf`
- Optional loopback drop-in: `/etc/systemd/system/<APP>-loopback.conf` (`HOST=127.0.0.1`)
- `/etc/postgresql/17/main/conf.d/90-postgres-tuning.conf`, `/etc/postgrest/postgrest.conf`
- Secrets (paths only, never read or logged): `/etc/<APP>/backup.env`, `/etc/<APP>/alert.env`

## 4. Logs and state (local only, mode 640)

- `/var/log/<APP>/`: `health.log`, `db-backup.log`, `cos-backup-index.tsv`, `runtime-manifest.log`, `alert.log`, `alert-state.json`, `cert.log`
- `/var/log/nginx/`, `/var/log/haproxy.log`, `/var/log/<APP>-scrape.log`

## 5. Dual certificate renewal

Short-lived free DV certificates do not auto-renew. HAProxy loads the whole `/etc/haproxy/certs/`
directory; renew **both** `<DB_HOST>.pem` and `<SCRAPE_HOST>.pem` at least 30 days before
`<CERT_EXPIRY>`, then run `cert-check.sh` and an external TLS handshake for each Host.

## 6. 实测无收益已回滚（保持默认，勿重复尝试）

- `tcp_fastopen` 保持默认 1，不启用 TFO；
- `db-pool=10` 保持默认（`10→20` 无收益）；
- nginx POST 结果缓存、POST `Cache-Control` 均无缓存命中；
- 云函数模块级内存缓存无稳定命中；
- 同机只读副本无隔离收益，无意义。
