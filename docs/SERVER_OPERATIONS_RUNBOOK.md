# 服务器运维配置手册 · 完整操作手册

> 本手册只讲「怎么把这套模板安全落地并验证」，不含任何真实项目数据、硬件规格或业务标识。
> 模板中的端口、路径、 retention 天数均为示例默认值，按实际环境调整。

## 0. 三步复用（从模板到线上）

```bash
# 1) 复制示例配置，填满全部占位符（密钥只写在本机配置文件，不进仓库）
cp kit-config.example.json my-config.json

# 2) 先渲染 dry-run，并跑脱敏自检（必须 REDACTION OK）
python scripts/render_kit.py --config my-config.json --out ./rendered
python scripts/verify_redaction.py

# 3) 确认清单无误后落盘，按顺序安装模板并做三层冒烟
python scripts/render_kit.py --config my-config.json --out ./rendered --apply
bash rendered/opt/app/scripts/apply.sh --apply ./rendered
bash rendered/opt/app/scripts/smoke-test.sh
```

`apply.sh` 默认 dry-run；加 `--apply` 才备份现有配置、按序安装、重启服务。`smoke-test.sh` 验证无密钥 403 / 有效密钥 200 / 大包 413 / 监听地址 / worker PID / 生效句柄上限 / TLS 握手与到期日。

## 1. 基线核验（动手前）

```bash
bash /opt/<APP>/scripts/baseline-check.sh
```

记录：系统版本、CPU/内存、磁盘、swap、监听端口、服务状态、时钟同步、SSH 配置、进程生效的 `Max open files`。**只读，不改任何东西。**

## 2. 系统层：并发、句柄、swap、时钟、SSH

1. `sysctl --system` 加载 `99-app-concurrency.conf`（backlog / syn backlog / fin timeout）与 `91-app-swap.conf`（swappiness）。
2. `systemd/system.conf.d/90-nofile.conf` 设 `DefaultLimitNOFILE`；三个服务 drop-in 必须以 `[Service]` 开头；代理进程另用 `ulimit-n` 自举。
3. `limits.d/90-app-nofile.conf` 只作用于登录会话，**systemd 不读它**。
4. 证明生效：读运行中进程的 `/proc/<pid>/limits`，而不是读配置文件。
5. swap 保持启用作为 OOM 缓冲；时钟同步用 chrony；SSH 保持 publickey 登录，改认证方式前先开另一个已登录会话防自锁。

**并发预算链**（下游绝不超过上游）：
`nofile > somaxconn ≈ netdev_max_backlog > tcp_max_syn_backlog > proxy maxconn < nginx workers×connections < db-pool`

## 3. 网关层：nginx + HAProxy + 共享密钥

- nginx 退到 loopback 监听，保留 `$gw_ok` 门禁、`client_max_body_size`（给 base64 膨胀留余量）、`rewrite ^/rest/v1/(.*)$ /$1 break;`、`Host` / `X-Forwarded-*` / `X-Real-IP`。
- 共享密钥 map 放在 `conf.d/gateway_key.conf`，密钥值 0600，绝不出机、绝不回显、绝不复制到代理层。
- HAProxy 在公网端口终止 TLS，`maxconn` 与 upstream `maxconn` 对齐；stats 只绑 loopback，随机凭据 0600。
- 代理删响应头用 `del-header`（部分版本不接受 `set-header Server ""`）；defaults 必须有 `log global`，否则日志不落盘。
- 改配置后用 `restart` 而非 `reload`（reload 可能空转、worker PID 不变），再用 `ss -tlnp` 与 worker PID 证明。

## 4. 后端层：数据库与 REST 层

- 数据库调优模板按实际内存调整；REST 层 `db-pool` 与数据库 `max_connections` 保持预算关系。
- 每次执行 DDL 后必须 `NOTIFY pgrst, 'reload schema';` 并对新 RPC 做真实 HTTP 冒烟——`pg_proc` + ACL 通过只证明「函数存在」，不证明「schema cache 可见」。
- pg_cron 调度模板见 `91-pg-cron.sql`；调度器若用 TCP 连接需确认角色密码或 pgpass，手工 psql 走 socket 通过不代表调度作业通过。

## 5. TLS 证书申请、合成与续期（完整步骤）

1. 申请免费 DV 证书，DNS-01 验证，域名 A 记录指向本机公网 IP。
2. 下载证书 zip 与私钥；**私钥若为 CRLF 且无尾换行，必须规范成 LF**，并在 `END CERTIFICATE` 与 `BEGIN ... PRIVATE KEY` 之间保证显式换行，否则代理配置检查报 `bad end line`。
3. 合成单文件 PEM：`chmod 600`，`haproxy -c -f /etc/haproxy/haproxy.cfg` 校验。
4. 零中断重载：`haproxy -f /etc/haproxy/haproxy.cfg -sf $(pidof haproxy)`。
5. 外部握手核验：`openssl s_client -connect <PEER_IP>:<port> -servername <DB_HOST>`，确认 CN/SAN、签发者与到期日。
6. 代码中的后端地址与部署平台的环境变量**一起改**，改完回读平台 env 并经真实云函数发一次端到端请求，不能只直连源站 curl。
7. 短期 DV 证书不可自动续期：到期前 30 天重申请并重做步骤 2–5；`cert-check.sh` 每天巡检，剩余 ≤30 天输出 `[ALERT]` 并进入告警通道。

## 6. 备份、异地存储与恢复演练

- **最小权限子账号**：CAM 策略仅授予自有前缀下的对象级 Put/Get/Delete，不开版本控制、不绑自定义域名、私有读写 + 服务端加密。
- **密钥落点**：仅存 `/etc/<APP>/backup.env`（600），不回显、不进代码/仓库/工作区。
- **备份脚本**：`db-backup.sh` 做全库 `pg_dump -Fc | gzip -6` + `.sha256`，本机滚动；`cos-upload.py put` 上传（纯标准库签名，无 HeadObject 权限时自动降级 Range GET 校验）。
- **30 天滚动清理不依赖列桶权限**：`cos-upload.py record` 把上传的 key 记入本地索引，`prune --days 30` 硬过滤只删本应用时间戳备份且超 30 天的对象，逐条打印跳过理由；**先 `--dry-run` 再实删**。
- **恢复演练**：`bash restore-drill.sh` 先 dry-run，再 `--apply` 从 COS 下载真实备份、`pg_restore` 到临时库、断言表数与关键业务列，最后删临时库与下载文件。

## 7. 告警通道

- Webhook 仅存 `/etc/<APP>/alert.env`（600，键 `WECOM_WEBHOOK`），绝不回显或写日志。
- `health-check.sh` 每 5 分钟输出 `[OK]`/`[ALERT]`；`alert-notify.sh` 只转发 `[ALERT]` 行，同签名 30 分钟冷却、恢复正常清签名。
- 接入验收：`bash /opt/<APP>/scripts/alert-notify.sh --test`，确认返回 errcode=0，且普通巡检不发消息。

## 8. 定时任务与运行路径清单

- `etc/cron.d/app-cron` 每条任务带 `# <APP>:<name>` 标记。
- `RUNTIME_MANIFEST.md` 钉死 cron 真正执行的脚本 sha256、crontab 标记、配置文件路径与证书续期日。
- `runtime-manifest-check.sh` 由 `health-check.sh` 调用；替换线上脚本后必须**跨至少一个真实 cron 周期**复验真值。代码修好 ≠ 运行路径修好。

## 9. 并发压测判据（别被伪指标带偏）

- 压测必须打**真实业务端点**，不要打自省/ OpenAPI 根路径（每次序列化大 schema 会把小机器 CPU 打满，产生与业务无关的 P95）。
- 容量判定不只看 P95：交叉看代理队列、5xx、错误日志增量、CPU 余量、句柄耗尽、内存平稳。
- 单一 P95 超阈值不足以判故障或触发回滚；先证伪测量路径，再谈扩容与调池。

## 10. 验证矩阵与回滚

| 层 | 检查 | 通过标准 |
|---|---|---|
| 网关 | 无密钥 / 有效密钥 / 大包 | 403 / 200 / 413 |
| TLS | 握手 + 到期日 | CN/SAN 正确，未临期 |
| 业务 | 经 HTTPS 调真实业务端点 | 200 且返回真实数据 |
| 系统 | `/proc/<pid>/limits`、`ss -tlnp`、worker PID | 生效值与配置一致 |
| 备份 | 日志 + 本地索引 + 恢复演练 | `status=OK`、无误删、临时库已清 |
| 监控 | 健康巡检 + 清单检查 + 测试告警 | 全 `[OK]`、测试 `errcode=0` |
| 邻站 | 同机其他站点/服务 | 状态与产物未波及 |

回滚：`root/ha-rollback.sh` 从 `apply.sh` 生成的带时间戳备份目录恢复配置并重启；执行前先确认备份目录存在。

## 11. 磁盘与日志卫生

- logrotate 管理代理与业务日志；只按精确白名单清理历史临时文件，保留回滚/备份/清单；删除前逐条记录，删后复验 cron 标记与健康巡检。

版权所有 © 2026 星智同创（南京）科技有限公司、振南；许可协议：CC BY-NC 4.0（署名-非商业性使用，禁止商用），详见 LICENSE.txt / NOTICE.txt。
