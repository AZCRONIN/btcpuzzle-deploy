# btcpuzzle-hub

VPS 自部署的 btcpuzzle 设备状态中心、API/Webhook 中转和 Telegram 通知服务。

它不修改官方 btcpuzzle 客户端，使用客户端原生支持的：

- `api_url`：把任务 API 指向 `https://<你的域名>/r/<token>/d/<device>/api`
- `api_share_url`：把 `workerStarted`、`workerExited`、`rangeScanned`、`keyFound` 发到 Hub

Hub 只把 `keyFound` 主动发送到 Telegram，其他事件仅更新网页状态。

## 功能

- 矿机 API 透明反向代理到 `https://btcpuzzle.info/api`
- 通过官方客户端的 120 秒 ping 自动记录速度、Puzzle、GPU/CPU 名称、最后在线时间
- 轻量 reporter 补充 CPU 总逻辑线程数、当前挖矿线程、客户端版本和本地 range 进度/ETA
- 设备在线/离线状态和连续在线时长
- RSA 加密后的密钥密文保存、网页显示和 Telegram 推送
- 网页设备卡片操作：显示名称重命名、CPU 线程数调整、重启挖矿服务
- BTC Puzzle 71 与 XMR（Monero）互斥切换；网页分别显示 keys/s 或 H/s、shares、HugePages、矿池连接状态
- HTTP 命令队列：矿机长轮询领取白名单操作，不需要开放任何入站端口
- 强密码登录、签名 Cookie、登录失败限流
- 单二进制、内嵌网页、SQLite，无需 Node/Python/Docker/Redis/PostgreSQL

## 架构

```text
矿机
  ├─ /r/<token>/d/<device>/api/*  → OpenResty/1Panel → Hub → btcpuzzle.info/api
  ├─ /hook/<token>/d/<device>     → Hub（状态事件、keyFound 密文）
  └─ /agent/<token>/d/<device>/*  → reporter（线程、版本、进度、命令长轮询）

浏览器
  └─ https://<域名>               → OpenResty → Hub（设备状态网页 / SQLite）

Telegram
  └─ Hub 主动发送 keyFound；Bot 手动查询 /status /hashrate /online /found

XMR 矿机
  └─ XMRig ── TLS 8443 ──> VPS xmrig-proxy ── TLS 9000 ──> pool.supportxmr.com
```

`xmrig-proxy` 监听独立的原始 TLS 端口（默认 8443），不经过 443/OpenResty，也不需要 1Panel 反向代理规则。Hub 只通过矿机 agent 上报的 HTTP metrics 展示 XMR 状态，不主动发送 XMR payout 通知。

## 构建与测试

需要 Go 1.25+。Windows PowerShell 交叉编译 Linux 二进制：

```powershell
cd hub
go test ./...
$env:CGO_ENABLED = "0"
$env:GOOS = "linux"
$env:GOARCH = "amd64"
go build -trimpath -ldflags "-s -w -X main.version=1.2.0" -o btcpuzzle-hub-linux-amd64 .
```

服务器上不需要安装 Go 编译环境。

## 服务器准备

推荐使用已有的 Debian 12 公网 VPS，并要求：

1. 一个域名或子域名，A 记录直接指向 VPS，不走 Cloudflare 代理。
2. 能通过现有 OpenResty/1Panel 给该域名签发有效 TLS 证书。
3. `80/443` 由 OpenResty 监听；Hub 只监听 `127.0.0.1:8787`。

服务器需要的基础命令：`systemctl`、`curl`、`openssl`、`install`。不需要 Docker、Nginx、Redis 或数据库服务。

## 安装 Hub 后端

把 `btcpuzzle-hub-linux-amd64` 和 `hub/deploy/` 上传到 VPS 后执行：

```bash
chmod +x install-hub.sh
sudo ./install-hub.sh \
  --binary /tmp/btcpuzzle-hub-linux-amd64 \
  --domain status.example.com
```

安装器会：

- 创建无登录权限的 `btcpuzzle` 系统用户
- 生成并保存 `/etc/btcpuzzle-hub/hub.env`（权限 600）
- 提示输入管理密码，或从 `HUB_ADMIN_PASSWORD` 读取
- 生成 relay token 和 session secret
- 安装 `/opt/btcpuzzle-hub/btcpuzzle-hub`
- 安装、启用并启动 `btcpuzzle-hub.service`
- 检查 `http://127.0.0.1:8787/healthz`

Telegram 可在首次安装时通过 `--telegram-token`、`--telegram-chat-id` 或对应环境变量传入；不传时先禁用，后续编辑 `/etc/btcpuzzle-hub/hub.env` 后重启服务即可。

### 配置 OpenResty

证书签发后，生成站点配置：

```bash
sudo ./render-openresty-site.sh \
  --domain status.example.com \
  --cert /www/sites/status.example.com/ssl/fullchain.pem \
  --key /www/sites/status.example.com/ssl/privkey.pem \
  --output /opt/1panel/www/conf.d/status.example.com.conf
```

证书路径以实际 1Panel 站点路径为准。生成后在 1Panel 中重载 OpenResty。

敏感路径 `/r/`、`/hook/`、`/agent/` 在站点模板中关闭了访问日志，避免 relay token 落入 Nginx 日志。不要把完整敏感 URL 加回访问日志。

## 矿机配置

新装置使用加密预设时，预设里放模板：

```ini
api_url=https://status.example.com/r/<relay-token>/d/{device_id}/api
api_share_url=https://status.example.com/hook/<relay-token>/d/{device_id}

public_key=<RSA 公钥>
telegram_token=
telegram_chat_id=
save_key=false
```

安装器会把 `{device_id}` 展开为本机主机名（或 `BTCPUZZLE_DEVICE_ID` 指定的值）。官方客户端不接受未知配置项，所以 Hub 自己的地址只放在这两个官方支持的字段里。

Hub 模式下安装器会自动启用 `btcpuzzle-reporter.service`。reporter 只读取：

- `pool.conf` 中的非敏感元数据
- `ranges/*.checkpoint` 中的 `worker`、range、`done`、`savedAt`

它不会上传 `user_token`、`proofKeys` 或任何目标私钥。

## 网页设备操作

网页设备卡片只允许以下白名单操作，不提供终端或任意 shell：

- 重命名：修改网页显示名称，立即生效，不改官方 worker 身份
- 改线程：修改 CPU 挖矿线程数，`0` 表示全部逻辑线程
- 重启挖矿：重启 `btcpuzzle.service`

- 切换矿工：在 `btcpuzzle.service` 与 `xmrig.service` 之间互斥切换
- 线程数：修改当前矿工线程数；BTC 改 `cpu_threads`，XMR 改 `xmr_threads` 并重建 XMRig 配置
- 自动调优（仅 XMR 模式）：重新检测 CPU 拓扑、内存、HugePages、MSR，重新计算线程与 CPU 绑定并重启 XMRig
- 暂停/启动挖矿：停止并禁用当前矿工服务，保留所选模式和进度；网页显示“已暂停”，恢复时重新启用并启动同一个矿工
- 批量更新 Agent：网页顶部一次给全部设备下发 `update_agent`，不停止当前矿工；离线设备上线后自动执行
- 重启挖矿：重启当前矿工服务

命令会记入 SQLite 命令队列。矿机 reporter 使用 HTTP 长轮询
`GET /agent/<token>/d/<device>/commands?wait=20` 主动拉取命令；网页下发后通常数秒内执行。
执行结果通过 `POST /agent/.../commands/<id>/result` 回报，并保存在 SQLite 的 `commands` 记录中。

网页端 `/api/commands` 需要有效登录 Cookie 和 `X-Requested-With: btcpuzzle-hub` 请求标记。
线程数会按 reporter 上报的 `nproc` 逻辑线程总数校验，不能超过设备核心数。

批量更新使用 `POST /api/commands/batch`，请求体：

```json
{"action":"update_agent","device_ids":[]}
```

`device_ids` 为空表示全部设备。Hub 会跳过已有待执行更新或待执行命令已满的设备，并在响应中返回 `queued` 和 `skipped`。

## 环境变量

配置文件示例见 `deploy/btcpuzzle-hub.env.example`。关键项：

| 变量 | 说明 |
|---|---|
| `HUB_RELAY_TOKEN` | 矿机中转/Webhook/Agent 路径中的共享 token |
| `HUB_ADMIN_PASSWORD_HASH` | 网页密码的 PBKDF2 哈希 |
| `HUB_SESSION_SECRET` | 网页会话 Cookie 签名密钥，64 位十六进制 |
| `HUB_TELEGRAM_TOKEN` | Telegram Bot Token，仅保存在 VPS 上 |
| `HUB_TELEGRAM_CHAT_ID` | 允许查询的 Telegram chat id |
| `HUB_OFFLINE_AFTER_SECONDS` | 超过多少秒无心跳判离线，默认 360 |
| `HUB_UPSTREAM_API` | 上游 API，默认 `https://btcpuzzle.info/api` |

生成辅助值：

```bash
btcpuzzle-hub gen-token
openssl rand -hex 32
printf '%s\n' '你的强密码' | btcpuzzle-hub hash-password
```

## Telegram 命令

- `/status`：总览、在线数量、总速度、设备列表
- `/hashrate`、`/speed`：各在线设备速度
- `/online`、`/workers`：在线/离线列表
- `/found`、`/keys`：最近找到的密钥与密文
- `/help`、`/start`：帮助

Bot 只响应 `HUB_TELEGRAM_CHAT_ID` 指定的 chat。上线、下线、扫完范围和 XMR payout 都不会主动推送 Telegram；XMR 算力只在手动查询和网页显示。

## XMR 代理部署

在 VPS 上运行：

```bash
cd /tmp/btcpuzzle-deploy/hub/deploy
sudo ./install-xmrig-proxy.sh \
  --wallet <Monero 钱包地址> \
  --domain btc.118878.xyz \
  --port 8443
```

脚本会下载并校验官方 `xmrig-proxy` 静态包，生成 `/etc/xmrig-proxy/proxy.env` 和 `config.json`（权限 600），注册 `xmrig-proxy.service`；证书文件变化时由 systemd path 自动重启。

矿机的 `/opt/btcpuzzle-data/xmr.conf`（权限 600，独立于官方客户端解析的 `pool.conf`）中保存：

```ini
xmr_wallet=<Monero 钱包>
xmr_proxy_host=btc.118878.xyz
xmr_proxy_port=8443
xmr_proxy_password=<代理访问密码>
xmr_threads=8
xmr_api_port=18080
xmr_api_token=<每台矿机随机本地令牌>
```

这些字段只存在于 root-only 配置和 GPG 加密预设中，不能从网页修改。

## 数据与备份

```text
/etc/btcpuzzle-hub/hub.env      # 服务配置和秘密，root-only 600
/var/lib/btcpuzzle-hub/hub.db   # SQLite 数据
/opt/btcpuzzle-hub/btcpuzzle-hub
```

备份数据库：

```bash
sqlite3 /var/lib/btcpuzzle-hub/hub.db \
  ".backup '/var/backups/btcpuzzle-hub-$(date +%F-%H%M).db'"
```

恢复时先停止 `btcpuzzle-hub.service`，替换 `hub.db`，再启动服务。

## 安全注意

- 网页密码和 relay token 分开，均不要写进 Git 仓库。
- Hub 不保存矿机的 btcpuzzle `UserToken`，也不把它写入日志。
- 只有 `Encrypted=true` 的 `keyFound` 会被接受并保存；明文 private key 会被拒绝。
- RSA 私钥永远不要上传到 VPS。
- 换机器或泄露 relay token 时，重新生成 `HUB_RELAY_TOKEN`，并同步更新矿机预设。
