---
name: server-ops-kit
slug: server-ops-kit
displayName: Server Operations Handbook
version: "1.0.6"
summary: Reusable de-identified Linux server operations kit with full source - reverse proxy, TLS gateway, concurrency and file descriptors, database tuning, backup/restore, monitoring, alerting, runtime-path checks and one-command rollout.
license: CC-BY-NC-4.0
tags:
  - 'linux'
  - 'nginx'
  - 'haproxy'
  - 'postgresql'
  - 'postgrest'
  - 'tls'
  - 'backup'
  - 'monitoring'
  - 'devops'
description: |
  A field-tested, de-identified server operations kit. Every config and script is
  preserved verbatim under templates/, with only identifiers, domains, hosts,
  credentials and secrets replaced by placeholder tokens. All hardware sizes,
  port numbers and retention values are illustrative defaults, not facts about
  any particular server. Fill one config, render with a dry-run-first helper,
  then follow the complete operations runbook and verification matrix.
read_when:
  - 'Setting up a self-hosted HTTPS reverse proxy in front of an HTTP backend'
  - 'Hardening a small Linux host for concurrent connections and file descriptors'
  - 'Adding shared-key gateway authentication, TLS termination and certificate renewal'
  - 'Building full database backup with off-site object storage and rolling cleanup'
  - 'Adding periodic health checks, external alerting and runtime-path drift detection'
  - 'Reusing a proven server configuration on a second product without leaking the first project data'
  - 'Debugging systemd file-descriptor limits, proxy headers/logs or CRLF certificate/key errors'
---

# Server Operations Handbook

> Field-tested on a small Linux host with a TLS-terminating proxy, a loopback reverse proxy, a REST layer and a relational database. Every config and script is kept verbatim in `templates/` — de-identified, with source intact. Hardware sizes, ports and retention days are illustrative defaults. **Local build only, not published.**

Copyright (c) 2026 星智同创（南京）科技有限公司、振南. Licensed under CC BY-NC 4.0 - non-commercial use only, attribution required. See LICENSE and NOTICE.

## 1. Reuse in 3 steps (the actual commands)

```bash
# 1) Copy the example config and fill all placeholders (secrets stay on your own machine)
cp kit-config.example.json my-config.json

# 2) Render dry-run first, then run the redaction gate (must print REDACTION OK)
python scripts/render_kit.py --config my-config.json --out ./rendered
python scripts/verify_redaction.py

# 3) Confirm the file list, then write and roll out in order
python scripts/render_kit.py --config my-config.json --out ./rendered --apply
bash rendered/opt/app/scripts/apply.sh --apply ./rendered
bash rendered/opt/app/scripts/smoke-test.sh
```

Keep `my-config.json` and `rendered/` local only: `templates/.gitignore` lists these paths, and files carrying secrets are written with mode 0600.

`render_kit.py` is dry-run by default: it prints every file it would write and refuses unset placeholders or root/home output directories. `apply.sh` is also dry-run by default: with `--apply` it backs up current config to a timestamped directory, installs in order, restarts services (never a silent no-op reload), and runs `smoke-test.sh`. `verify_redaction.py` is a packaging gate — forbidden traces, long hex literals, non-private IPv4 addresses, and unredacted `stats auth` / `db-uri` / `jwt-secret` lines all fail the build.

**Windows-side verification:** always write `curl.exe` explicitly (PowerShell 5.1's `curl` is an alias for `Invoke-WebRequest` and rejects native `-w` / `--resolve` / `--max-time`); confirm the expected status code is actually printed before claiming verification passed. Parameter-binding errors or empty stdout are not verification.

**Dual certificate renewal:** HAProxy loads `/etc/haproxy/certs/` by directory; renew BOTH `<DB_HOST>.pem` and `<SCRAPE_HOST>.pem` at least 30 days before `<CERT_EXPIRY>`, checked daily by `cert-check.sh`.

## 2. What is inside (complete source, not just the proxy)

| Area | Templates / scripts |
|---|---|
| Reverse proxy | `etc/nginx/nginx.conf` (keepalive), `sites-available/gateway.conf` (`reuseport` + upstream keepalive), `conf.d/gateway_key.conf` |
| TLS gateway | `etc/haproxy/haproxy.cfg` (ALPN h2, cert dir, Host split, 429 limits, log-format), `etc/rsyslog.d/49-haproxy.conf` (RainerScript, dual logs), `etc/logrotate.d/app-services` (daily 30) |
| Concurrency & limits | `etc/sysctl.d/99-app-concurrency.conf` (`tcp_max_tw_buckets`, `ip_local_port_range`, default TFO), `91-app-swap.conf`, `etc/systemd/.../90-nofile.conf`, `etc/systemd/system/app-loopback.conf` (optional), `etc/security/limits.d/90-app-nofile.conf` |
| Database & REST | `etc/postgresql/17/main/conf.d/90-postgres-tuning.conf`, `91-pg-cron.sql`, `etc/postgrest/postgrest.conf` (`db-pool=10`) |
| Scheduling | `etc/cron.d/app-cron` (marker-tagged), `opt/app/RUNTIME_MANIFEST.md` |
| Backup & restore | `opt/app/scripts/db-backup.sh`, `cos-upload.py`, `restore-drill.sh` |
| Monitoring & alert | `health-check.sh`, `alert-notify.sh`, `runtime-manifest-check.sh`, `cert-check.sh`, `baseline-check.sh` |
| Rollout & verify | `apply.sh`, `smoke-test.sh`, `root/ha-rollback.sh` |
| Runbook | `docs/SERVER_OPERATIONS_RUNBOOK.md` (complete Chinese SOP) |
| Helpers | `scripts/render_kit.py`, `scripts/verify_redaction.py`, `kit-config.example.json` |

## 3. Architecture and invariants

```
Caller
  └── TLS proxy (cert dir, ALPN h2, Host split: <DB_HOST> -> be_gw, <SCRAPE_HOST> -> be_scrape)
        ├── be_gw -> loopback reverse proxy ($gw_ok gate, body-size limit, REST rewrite)
        │             └── upstream keepalive -> REST layer (db-pool=10)
        │                   └── relational database
        └── be_scrape (429 rate limits, <HEALTH_PATH> loopback-only) -> loopback app
```

Budget chain (downstream must never exceed upstream):
`nofile > somaxconn ≈ netdev_max_backlog > tcp_max_syn_backlog > proxy maxconn < proxy workers×connections < db-pool`.

**Never change without a reason:** the `$gw_ok` shared-key gate; the body-size limit (base64 expansion headroom); the `/rest/v1/` rewrite and `Host` / `X-Forwarded-*` headers; stats bound to loopback only; `NOTIFY pgrst, 'reload schema';` after DDL; the first 8 `httplog` fields (`$9` remains status); key length only in logs, never plaintext. Secrets live only in 0600 env/config files and are never echoed or committed. `/etc/sysctl.conf` may override drop-ins via `99-sysctl.conf` — align both and read live kernel values.

## 4. Placeholders (single authoritative set)

`<APP>`, `<DB_HOST>`, `<DB_NAME>`, `<DB_USER>`, `<DB_PASSWORD>`, `<GATEWAY_KEY>`, `<JWT_SECRET>`, `<PEER_IP>`, `<PINNED_SCRIPT>`, `<PINNED_SHA256>`, `<SERVER_ID>`, `<STATS_USER>`, `<STATS_PASSWORD>`, `<CERT_EXPIRY>`, `<SCRAPE_HOST>`, `<SCRAPE_PORT>`, `<TLS_PORT>`, `<NGINX_PORT>`, `<REST_PORT>`, `<STATS_PORT>`, `<HEALTH_PATH>`.

## 5. Full operations SOP

See `docs/SERVER_OPERATIONS_RUNBOOK.md` for the complete step-by-step SOP: host baseline, system limits, proxy and TLS, dual-certificate DNS-01 issuance + PEM build + renewal, COS backup and restore drill, alert channel setup, cron markers and runtime-path manifest, load-test criteria, verification matrix, rollback and disk hygiene.

## 6. Verification matrix

| Layer | Check | Pass criterion |
|---|---|---|
| Gateway | no key / valid key / oversized body | 403 / 200 / 413 |
| TLS | dual handshake + ALPN + expiry | correct CN/SAN for both hosts, not within renewal window |
| Routing | `<DB_HOST>` / `<SCRAPE_HOST>` / `<HEALTH_PATH>` | `be_gw` / `be_scrape`; health loopback-only, 403 from public |
| Rate limit | 429 thresholds (gpc0>20/min, 10s>60, 60s>600, conn_cur>40) | 429 above thresholds, healthy traffic unaffected |
| Logs | `$9` status, dual branches, key_len only | general + `<APP>-scrape.log`; no plaintext key |
| Business | real business endpoint via HTTPS | 200 with real data, not only an introspection root |
| Concurrency | real endpoint; cross-check queue/5xx/logs/CPU | no single-P95-driven rollback |
| System | `/proc/<pid>/limits`, `ss -tlnp`, worker PIDs, live sysctl | effective values match config, no `/etc/sysctl.conf` override |
| Backup | log + local index + restore drill | `status=OK`, no unintended prunes, temp DB dropped |
| Monitoring | health check + manifest check + test alert | all `[OK]`, test alert `errcode=0` |
| Neighbours | other services on the same host | untouched |

## 7. Portability boundary

Built against Tencent Cloud COS V5, WeCom robot webhooks, and a systemd Linux distribution with HAProxy / nginx / PostgreSQL / PostgREST. Other clouds, proxy versions or operating systems are untested — reuse the decisions and the verification matrix, then adapt the templates.

## 8. Rolled back after measuring no gain (keep defaults)

- `tcp_fastopen` stays at distro default 1 — no TFO;
- `db-pool=10` stays default (`10→20` gave no gain);
- nginx POST result caching and POST `Cache-Control` headers produced no cache hits;
- cloud-function module-level memory cache had no stable hits;
- a same-host read replica adds no isolation and is meaningless.

## 9. Related pit ledger

`windows-script-encoding` v9.1.3 entries `[247]`–`[248]`, `[257]`, `[274]`, `[295]`–`[318]` cover the live incidents behind these templates, including `[317]` Windows PowerShell curl-alias false verification and `[318]` piped `psql` LISTEN/NOTIFY buffering that silently stalls event-driven listeners.
