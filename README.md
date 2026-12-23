# 服务器运维配置手册（server-ops-kit v1.0.4）

把实战验证过的服务器配置与操作**原样保留源码、彻底脱敏**沉淀成一个跨项目可复用 skill：反向代理、TLS 网关、并发与文件描述符、数据库与 REST 调优、定时与运行路径清单、异地备份与恢复演练、健康巡检、外部告警、证书到期提醒、一键落地与回滚。换到任何新项目时，填一份配置、渲染、按手册落地，不用重复造轮子。

版权所有 © 2026 星智同创（南京）科技有限公司、振南；许可协议：CC BY-NC 4.0（署名-非商业性使用，禁止商用），详见 LICENSE.txt / NOTICE.txt。

## 3 步开始

1. 复制 `kit-config.example.json` → `my-config.json`，填 14 个占位符（应用名、TLS 域名、DB 账号密码、网关密钥、JWT 密钥、stats 凭据、证书到期日等；密钥只落在你自己的机器上）。
2. 渲染（默认 dry-run，不写盘）并跑脱敏自检：
   ```bash
   python scripts/render_kit.py --config my-config.json --out ./rendered
   python scripts/verify_redaction.py        # 必须 REDACTION OK
   ```
3. 确认文件清单后落盘、按序安装并冒烟：
   ```bash
   python scripts/render_kit.py --config my-config.json --out ./rendered --apply
   bash rendered/opt/app/scripts/apply.sh --apply ./rendered
   bash rendered/opt/app/scripts/smoke-test.sh
   ```

含密钥文件会以 0600 权限落盘；`templates/.gitignore` 已列出 `my-config.json`、`rendered/`、`*.zip`、`__pycache__/` 等本地产物，切勿提交到仓库。

中文 SKILL.md 见 `dist/server-ops-kit/SKILL.md`，完整操作手册见 `docs/SERVER_OPERATIONS_RUNBOOK.md`。

## 脱敏与中性化原则

- 保留：全部源码逻辑、参数值、并发预算链、守卫条件、校验顺序、回滚路径。
- 替换：真实项目名、域名、公网 IP、对象存储桶名/APPID、网关密钥、DB 密码、JWT 密钥、stats 随机凭据、Webhook URL、业务表名、特定业务 cron 名与日期。
- 中性化：硬件规格、具体端口数字、留存天数均作为示例默认值，不代表任何特定服务器；触发词按场景描述，不写具体机器配置。
- 平台名（HAProxy / nginx / PostgreSQL / PostgREST / 腾讯云 COS / 企业微信）作为依赖事实保留，换云需按可移植性边界适配。

## 相关踩坑台账

`~/.workbuddy/skills/windows-script-encoding` v8.2.0 中 [247]–[248]、[257]、[274]、[295]–[308] 覆盖了本配置手册背后全部实战坑。
