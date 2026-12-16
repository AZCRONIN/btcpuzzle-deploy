# btcpuzzle Debian/Ubuntu 一键部署工具

这套脚本用于 Debian / Ubuntu Linux（Windows 支持已移除），目标是把下面这件事变成一条命令：

1. 查询 `ilkerccom/btcpuzzle-v2` 的最新正式版；
2. 下载官方 Linux x64 压缩包；
3. 校验 SHA-256（系统装了 `minisign` 时再校验官方签名）；
4. 解压到按版本隔离的目录，复用上一次下载；
5. 用固定的 `pool.conf` 启动客户端，令牌、CPU 线程、Telegram / Webhook 通知都从这份配置读取。

脚本只是官方客户端的启动器，不修改官方二进制，也不把令牌写进脚本。

## 文件说明

| 文件 | 用途 |
|---|---|
| `pool.conf.example` | 官方 v2 配置模板，包含令牌、CPU、Telegram、Webhook、RSA 加密等字段 |
| `btcpuzzle-launcher.sh` | Debian / Ubuntu 一条命令启动器，自动拉取并校验最新版 Linux x64 包 |
| `xmrig-launcher.sh` | XMRig 自动更新启动器：拉取官方最新 Linux static x64、校验 SHA-256、按版本缓存 |
| `xmrig-config.sh` | 从 root-only `xmr.conf` 生成 `/opt/xmrig/config.json`（钱包、代理密码不离开本机） |
| `xmr.conf.example` | XMRig 独立配置模板；不能把 XMR 字段写进 btcpuzzle 的 `pool.conf` |
| `btcpuzzle.service.example` | Debian systemd 服务模板（需要手动安装才会注册为服务） |
| `install-debian.sh` | Debian/Ubuntu 一键安装器：检测 GPU、写配置、拉最新版、注册并启动 systemd 服务 |
| `deploy-preset.sh` / `preset/pool.preset.conf.gpg` | 零填写部署：提示输入一次预设密码，解密预置配置后自动安装 |
| `btcpuzzle-bot.py` / `btcpuzzle-bot.service.example` | 只读 Telegram 状态机器人：查询本机算力、在线状态、任务进度与矿池情况 |
| `btcpuzzle-reporter.sh` | Hub 模式 agent：上报线程数、版本、range 进度，并长轮询执行网页白名单命令；不上传令牌或私钥 |
| `update-agent.sh` | Agent 自更新脚本：原子更新脚本和 systemd 单元，不停止当前 BTC/XMR 挖矿 |
| `hub/` | VPS 中枢：API/Webhook 中转、设备状态网页、HTTP 设备操作、SQLite、强密码登录、Telegram 通知 |
| `keys/user-public.pem` | 随仓库分发的 RSA 公钥，用于加密找到的私钥（不是私钥） |

## VPS 中枢模式

`hub/` 用于把多个矿机的状态集中到一台 VPS：

- 矿机只连接 `https://status.你的域名`，不再直接访问 `btcpuzzle.info` 或 `api.telegram.org`
- 网页显示在线状态、速度、线程、worker、Puzzle、进度/ETA
- 支持在 BTC Puzzle 71 与 XMR（Monero）之间互斥切换，网页可改线程、重启、重命名
- Telegram 只主动推送 `keyFound`，并附带 RSA 加密密文
- `/status`、`/hashrate`、`/online`、`/found` 仍可手动查询
- 不安装 Docker、Redis、Node 或 Python 服务端

完整部署说明见 [`hub/README.md`](hub/README.md)。

Hub 预设中的 `api_url` 和 `api_share_url` 可以使用 `{device_id}`、`{worker}` 占位符，安装器会自动展开。没有配置 Hub 时，`api_url` 默认为官方 `https://btcpuzzle.info/api`，原有部署方式保持兼容。

## XMR（Monero）支持

每个矿机在任意时刻只运行一个矿工：`btcpuzzle.service` 或 `xmrig.service`，不会并行抢 CPU。切换由网页通过 HTTP 长轮询命令下发，矿机仍然不需要开放任何入站端口。

新安装设备只要加密预设中配置了 XMR，首次启动默认使用 XMR；即使 XMRig 下载失败也不会回退启动 BTC，而是保持两台矿工都停止并提示重试。BTC 客户端仍会安装但保持 disabled，方便以后需要时从网页切换。已安装设备已有的 `miner-mode` 会保留，不会因为重新运行安装器或更新 Agent 而被切走。

```text
矿机 XMRig ── TLS 8443 ──> VPS xmrig-proxy ── TLS 9000 ──> pool.supportxmr.com:9000
```

- XMRig 不直连 SupportXMR，也不直连 `btcpuzzle.info`；它只连接 `https://btc.118878.xyz` 上的 Hub 和 `btc.118878.xyz:8443` 的 XMRig Proxy。
- 8443 是 `xmrig-proxy` 直接监听的独立原生 TLS 端口，**不需要配置 1Panel/OpenResty 反向代理**；443 继续只给 Puzzle 中心使用。
- 钱包地址、代理访问密码、XMR 线程数都在 root-only `/opt/btcpuzzle-data/xmr.conf` 和加密预设里，网页不能修改钱包和矿池地址。官方 btcpuzzle 客户端会拒绝未知的 `pool.conf` 字段，所以 XMR 配置必须独立保存。
- XMRig 每次服务启动都会检查 GitHub 最新正式版并校验 SHA-256，按版本缓存；下载失败时回退到已安装版本。
- 自动检测 CPU 物理核心/超线程拓扑、内存、MSR 和 HugePages，自动选择线程数、CPU 绑定、RandomX `fast/light` 模式与 1GB 页策略。
- 安装/调优时可自动配置并持久化 2MB HugePages（`/etc/sysctl.d/99-xmrig-hugepages.conf`）；MSR 不可用时自动关闭 `rdmsr/wrmsr`，不再输出无意义警告。
- 网页可切换 `BTC Puzzle` / `XMR`、暂停/启动当前矿工、修改线程数、一键“自动调优”、重启当前矿工、重命名设备。暂停会停止并禁用当前矿工服务，但保留模式、配置和进度；网页显示“已暂停”。
- 网页顶部“更新全部 Agent”会批量下发自更新命令；每台矿机只更新脚本和服务定义，不打断正在运行的矿工，更新回报后由新 agent 自动接管。

旧版 agent 还不认识 `update_agent` 命令时，需要先手动做一次不打断挖矿的 bootstrap；之后即可全部走网页批量更新：

```bash
d=$(mktemp -d /tmp/btcpuzzle-deploy.XXXXXX) \
  && git clone --depth 1 https://github.com/AZCRONIN/btcpuzzle-deploy.git "$d" \
  && "$d/update-agent.sh"
```

这个脚本不需要预设密码、不修改 `pool.conf` / `xmr.conf`、不停止 BTC/XMR 矿工，只更新脚本和 systemd 单元并重启 reporter。
- 网页约每 5 秒通过 HTTP 上报 XMR 算力、shares、HugePages、连接状态；不使用 WebSocket。
- Telegram 不主动通知 XMR payout / 上下线；仅 `keyFound` 主动推送，`/status`、`/hashrate`、`/online` 可手动查看 XMR 状态。

XMR 的加密预设字段：

```ini
xmr_wallet=<Monero 钱包地址>
xmr_proxy_host=btc.118878.xyz
xmr_proxy_port=8443
xmr_proxy_password=<代理访问密码>
xmr_threads=auto
```

实际预设使用域名 `btc.118878.xyz`。`--threads N` 设置 BTC Puzzle 线程数；XMR 默认 `auto`，也可以用 `--xmr-threads N` 单独固定 XMR 线程数。保持 `xmr_threads=auto` 或网页点击“自动调优”时，会按当前拓扑自动选择：`min(物理核心数, 约 75% 逻辑线程)`，并把线程绑定到对应的 CPU。

VPS 上安装/更新 `xmrig-proxy`（已在 VPS 上执行过一次，之后更新可重复运行）：

```bash
cd /tmp/btcpuzzle-deploy/hub/deploy
./install-xmrig-proxy.sh \
  --wallet 86eGDk6xW6Rbgq8qdcqoREh69BN5ZiHFFfgKx6P5Qor8RLVNWREbQw9TTUMZxu33cQE1CjqLe6oo5Qob5zZBs3JYCimiT2B \
  --domain btc.118878.xyz \
  --port 8443
```

脚本会校验官方 SHA-256，写入 `/etc/xmrig-proxy/config.json`（权限 600），注册 `xmrig-proxy.service`，并监听证书文件变化自动重启。打开 VPS 防火墙/云安全组的 TCP 8443 即可；无需改 OpenResty 配置。

## GitHub 公开仓库与一键部署

本目录已推送到 GitHub 公开仓库：

```text
https://github.com/AZCRONIN/btcpuzzle-deploy
```

仓库只包含部署脚本、systemd 模板、Hub 代码和 RSA **公钥**；不包含任何明文矿工令牌、Telegram Bot Token、`chat_id`、`pool.conf`、`private.pem`、日志或 winner 文件。加密预设里只保存受 GPG 密码保护的密文。`.gitignore` 已排除本地敏感文件，安装时令牌只写到目标机的 `/opt/btcpuzzle-data/pool.conf`（权限 `600`）。

任何 Debian/Ubuntu 目标机不需要 GitHub 账号、SSH key 或 PAT，一条命令即可克隆并安装（同时确保已安装 git）：

```bash
apt-get update -qq && apt-get install -y -qq git && git clone --depth 1 https://github.com/AZCRONIN/btcpuzzle-deploy.git /tmp/btcpuzzle-deploy && /tmp/btcpuzzle-deploy/install-debian.sh
```

如果目标机已经安装 git，只需：

```bash
git clone --depth 1 https://github.com/AZCRONIN/btcpuzzle-deploy.git /tmp/btcpuzzle-deploy && /tmp/btcpuzzle-deploy/install-debian.sh
```

也可以分步执行：

```bash
git clone --depth 1 https://github.com/AZCRONIN/btcpuzzle-deploy.git /tmp/btcpuzzle-deploy
cd /tmp/btcpuzzle-deploy
./install-debian.sh
```

说明：`install-debian.sh` 和 `deploy-preset.sh` 会自行判断权限；root 用户直接运行，非 root 且系统有 `sudo` 时自动提权。root 机器没装 `sudo` 不影响。上面的 `apt-get` 示例默认 root；非 root 用户请在 `apt-get` 前加 `sudo`。

### 零填写部署（加密预设）

如果不想在每台机器手动填配置，可以使用仓库里的加密预设 `preset/pool.preset.conf.gpg`。它是用 GPG AES-256 对称加密的预置配置，包含：

- 矿工令牌 `user_token`
- RSA 公钥（找到的私钥先加密再通知）
- Hub 中转和 Webhook 地址 `https://btc.118878.xyz/...`（含 `{device_id}` 占位符）
- `target_puzzle=71`、`backend=ask`、`worker_name=auto`、`cpu_threads=auto`

矿机端的 `telegram_token` 和 `telegram_chat_id` 为空；Telegram Bot Token 只保存在 VPS Hub，不会分发到矿机。

已安装 git 的目标 Debian 一条命令：

```bash
git clone --depth 1 https://github.com/AZCRONIN/btcpuzzle-deploy.git /tmp/btcpuzzle-deploy && /tmp/btcpuzzle-deploy/deploy-preset.sh
```

如果目标机还没装 git：

```bash
apt-get update -qq && apt-get install -y -qq git && git clone --depth 1 https://github.com/AZCRONIN/btcpuzzle-deploy.git /tmp/btcpuzzle-deploy && /tmp/btcpuzzle-deploy/deploy-preset.sh
```

运行后会提示输入一次 `Preset passphrase`（不回显），然后自动完成安装，不再询问令牌或通知配置：

- 没有真实 GPU：直接使用 CPU，默认使用一半逻辑线程（2 核及以上机器至少 2 线程）；
- 检测到真实 GPU：按照预设的 `backend=ask` 询问选择 CPU / GPU / Auto；
- `worker_name=auto`：自动使用本机主机名（只保留字母数字，最多 16 位）；
- 新机器首次安装时，只要 XMR 已配置，默认目标模式为 `xmr`；XMRig 安装成功则启动 `xmrig.service`，下载失败也不会回退启动 BTC。`btcpuzzle.service` 保持禁用；已有 `miner-mode` 的机器不会被重新安装改变当前矿工；
- Hub 预设**不要加 `--with-bot`**。Telegram 通知由 VPS 上的 Hub 统一处理；矿机只运行官方客户端和 Hub reporter。

部署时可手动覆盖线程数，不需要重新加密预设：

```bash
# 2 核机器只想跑 1 线程
/tmp/btcpuzzle-deploy/deploy-preset.sh --threads 1

# 16 核机器想跑 6 或 10 线程
/tmp/btcpuzzle-deploy/deploy-preset.sh --threads 6
/tmp/btcpuzzle-deploy/deploy-preset.sh --threads 10

# 0 表示使用全部逻辑 CPU
/tmp/btcpuzzle-deploy/deploy-preset.sh --threads 0
```

`--threads` 优先于加密预设里的 `cpu_threads=auto`。如果之前已经执行过 `git clone` 且 `/tmp/btcpuzzle-deploy` 已存在，不要重复克隆到同一目录，先更新再运行：

```bash
git -C /tmp/btcpuzzle-deploy pull --ff-only
/tmp/btcpuzzle-deploy/deploy-preset.sh --threads 1
```

已安装机器想修改线程数，不需要重新安装，编辑 `/opt/btcpuzzle-data/pool.conf` 后重启服务即可：

```bash
sed -i 's/^cpu_threads=.*/cpu_threads=6/' /opt/btcpuzzle-data/pool.conf
systemctl restart btcpuzzle.service
journalctl -u btcpuzzle.service -n 20 --no-pager -o cat
```

`cpu_threads` 是工作线程数：例如 2 核设 `1` 或 `2`，16 核设 `6`、`10` 或 `16`；`0` 表示全部逻辑线程。

预设密码不保存在仓库中，请保存在密码管理器里；`deploy-preset.sh` 解密后只在 root-only 临时目录短暂生成明文配置，安装完成即删除。如果需要在自动化脚本里免交互，可通过环境变量 `BTCPUZZLE_PRESET_PASSPHRASE` 传入（不建议写进 shell 历史）。

安全说明：加密预设里包含可用的矿工令牌和 Hub relay token，公开的只是密文；请使用强密码并妥善保管。Telegram Bot Token 只保存在 VPS `/etc/btcpuzzle-hub/hub.env`。任意一台安装过的机器被完全控制都可能泄露预设中的共享令牌；如发生泄露，请重置矿工令牌或用新密码重新加密预设。

安装器会自动：

1. 检测 NVIDIA/AMD/Intel 真实 GPU（忽略虚拟机虚拟显示适配器）；
2. 如果检测到 GPU，询问选择 CPU、GPU 或 Auto；没有 GPU 则直接用 CPU；
3. 询问矿工令牌、worker 名、Puzzle、CPU 线程、Telegram 等配置；
4. 写入 `/opt/btcpuzzle-data/pool.conf`（权限 600）；
5. 下载并校验最新官方 Linux x64 客户端；
6. 注册 BTC 和 XMR 服务；未配置 XMR 时启动 `btcpuzzle.service`，已配置 XMR 的新机器默认启动 `xmrig.service`，另一项保持禁用，之后可在网页切换。

`--with-bot` 是旧版本机 Bot 模式，仅用于没有 Hub 的独立部署；同一个 Bot Token 在任意时刻只能有一个 `getUpdates` 轮询实例。Hub 部署中不要使用该选项。

已有配置的机器再次运行安装器会保留令牌、Telegram、worker 等设置，只更新脚本和服务；要重新填写配置加 `--reconfigure`。查询 GPU 检测结果但不安装：

```bash
./install-debian.sh --detect-only
```

无交互批量部署可以设置环境变量，例如：

```bash
BTCPUZZLE_USER_TOKEN='...' \
  BTCPUZZLE_WORKER_NAME='rig2' \
  BTCPUZZLE_TELEGRAM_TOKEN='...' \
  BTCPUZZLE_TELEGRAM_CHAT_ID='...' \
  BTCPUZZLE_BACKEND='cpu' \
  BTCPUZZLE_THREADS='8' \
  ./install-debian.sh --non-interactive
```

不要把含令牌的命令写进 shell 历史或提交到仓库；交互式安装会更安全。

## 数据目录与配置位置

配置、进度和 winner 文件都不放在版本目录里，所以升级不会丢：

- Debian 默认数据目录：`~/.local/share/btcpuzzle`（`install-debian.sh` 使用 `/opt/btcpuzzle-data`）
- 配置文件：数据目录下的 `pool.conf`
- 版本目录：`versions/v2.x.x/`
- 下载缓存：`cache/v2.x.x/`
- 客户端进度：`ranges/`、`kangaroo/`、`worker.name`
- 找到私钥后的本地文件：`WINNER_*.txt`

想改数据目录，设置环境变量 `BTCPUZZLE_HOME`；想用别处的配置文件，设置 `BTCPUZZLE_CONFIG`。

## 先填一次配置

把 `pool.conf.example` 复制为数据目录下的 `pool.conf`，然后至少修改：

```ini
user_token=你的矿工令牌
worker_name=rig1
target_puzzle=71
backend=cpu
cpu_threads=8
```

说明：

- `user_token` 从 btcpuzzle.info 账户设置里复制，不要和钱包地址混淆。
- `backend=cpu` 强制使用 CPU；改成 `auto` 会自动探测 GPU，没有可用 GPU 时回退 CPU。
- `cpu_threads=0` 表示使用全部逻辑 CPU 线程；填 `8` 表示限制为 8 个线程。
- `pool.conf` 里没有钱包地址字段。Solo 模式下私钥在本机生成并保存在本机，奖励由你导入私钥后转到自己的任意钱包；账户钱包地址是在网站账户设置里填的。

不填配置直接运行也可以：启动器会先下载校验最新版、生成一份 `pool.conf` 模板，然后提示你编辑；填好再运行即可。

## Debian / Ubuntu 用法

把整个 `btcpuzzle-launcher` 目录复制到服务器，例如 `~/btcpuzzle-launcher`：

```bash
cd ~/btcpuzzle-launcher
chmod +x btcpuzzle-launcher.sh

# 第一次运行：拉取最新版，并在 ~/.local/share/btcpuzzle/pool.conf 生成模板
./btcpuzzle-launcher.sh

# 编辑配置：填 user_token 和通知渠道
nano ~/.local/share/btcpuzzle/pool.conf

# 之后每次只需这一条命令：检查最新版并启动
./btcpuzzle-launcher.sh
```

常用参数：

```bash
# 只更新和校验，不启动客户端
./btcpuzzle-launcher.sh --update-only

# 固定某个版本，不自动追最新
./btcpuzzle-launcher.sh --tag v2.0.2

# 用纯文本日志输出（不显示彩色实时面板）
./btcpuzzle-launcher.sh --plain

# 临时覆盖配置，例如限制 4 线程
./btcpuzzle-launcher.sh --threads 4

# 测试 CPU 速度和正确性
./btcpuzzle-launcher.sh benchmark --backend cpu --threads 8 --seconds 15
./btcpuzzle-launcher.sh selftest --backend cpu --threads 8 --bits 28
```

注意：直接运行 `btcpuzzle-launcher.sh` 只是在当前终端前台启动，**不会自动注册为系统服务**。常驻运行可以放到 `tmux` / `screen`，或者按下面方式注册 systemd 服务。

### Debian 注册为 systemd 服务

仓库里已带一份模板 `btcpuzzle.service.example`，把它复制到 systemd 目录并按实际路径修改：

```ini
# /etc/systemd/system/btcpuzzle.service
[Unit]
Description=btcpuzzle.info pool client
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=BTCPUZZLE_HOME=/opt/btcpuzzle-data
# 可选：让下载和客户端都走本地代理（需要 apt install proxychains4）
# Environment=BTCPUZZLE_PROXY=socks5h://127.0.0.1:1080
ExecStart=/bin/bash /opt/btcpuzzle-launcher/btcpuzzle-launcher.sh --plain
Restart=always
RestartSec=15

[Install]
WantedBy=multi-user.target
```

```bash
sudo mkdir -p /opt/btcpuzzle-launcher /opt/btcpuzzle-data
# 将启动器文件和 pool.conf 放到对应目录后：
sudo cp btcpuzzle.service.example /etc/systemd/system/btcpuzzle.service
sudo systemctl daemon-reload
sudo systemctl enable --now btcpuzzle.service
```

说明：

- 如果脚本不在 `/opt/btcpuzzle-launcher` 或数据目录不是 `/opt/btcpuzzle-data`，请同步修改 `ExecStart` 和 `BTCPUZZLE_HOME`。
- `User=root` 时可访问 `/opt/btcpuzzle-data`；如果改用普通用户，请确保该用户对数据目录有读写权限，并相应调整路径。
- 8.22 这台服务器已经按上述方式安装并启用了 `btcpuzzle.service`，无需重复注册。

常用状态与日志命令：

```bash
systemctl status btcpuzzle.service --no-pager
systemctl is-active btcpuzzle.service
systemctl is-enabled btcpuzzle.service
journalctl -u btcpuzzle.service -n 50 --no-pager
journalctl -u btcpuzzle.service -f
```

启停与重启：

```bash
systemctl restart btcpuzzle.service
systemctl stop btcpuzzle.service
systemctl start btcpuzzle.service
systemctl disable --now btcpuzzle.service
```

因为每次启动都会调用启动器，所以服务启动或重启时会自动检查最新版。服务已经在运行时不会热替换二进制；想定期换到新版，可以在低峰时段让 systemd 重启该服务，启动器会校验并切换到最新版，进度会从上次保存处续跑。

## 通知渠道怎么配

直接在 `pool.conf` 里设置，启动器只负责把配置传给客户端：

### Telegram

```ini
telegram_token=123456789:AAxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
telegram_chat_id=123456789
```

`telegram_token` 和 `telegram_chat_id` 必须同时填写才会启用。Token 从 `@BotFather` 创建机器人获得；`chat_id` 可以先给机器人发一条消息，再访问 `https://api.telegram.org/bot<你的TOKEN>/getUpdates` 查看 `message.chat.id`。群组 ID 通常是负数。

### Webhook

```ini
api_share_url=https://你的域名/btcpuzzle-hook
```

客户端会发送空 body 的 POST 请求，事件数据放在请求头里，例如 `Status`、`Targetpuzzle`、`Workername`、`Customrange`、`Securityhash`；找到私钥时还会有 `HEX`、`PrivateKey`、`Address`、`Encrypted`。你的接口返回 `true` 或 `1` 表示成功。

`api_share_url` 必须以 `https://` 开头（本机测试才允许 `http://localhost` / `http://127.0.0.1`）。Telegram 和 Webhook 可以同时启用，客户端会两边都发。

### 建议同时配置 RSA 公钥

如果机器不是完全由你独占，或者私钥通知要经过公网，建议配置 `public_key`，这样找到的私钥在显示、写文件和发送通知之前会先用 RSA 公钥加密：

```bash
openssl genrsa -out private.pem 4096
openssl rsa -in private.pem -pubout -out public.pem
```

把 `public.pem` 的所有换行替换成 `|`，填到 `pool.conf` 的 `public_key=` 一行。`private.pem` 只保存在你自己的离线安全位置，不要放到挖矿机器上。

如果还想把加密后的私钥副本存到 btcpuzzle.info 账户的“已找到的密钥”页面，再设置：

```ini
save_key=true
```

`save_key=true` 必须同时配置 `public_key`，否则客户端会拒绝启动。

## 测试通知渠道

第一次启动客户端并连上矿池后，会发送 `workerStarted` 通知。正式跑 Puzzle 71 前，可以先把 `target_puzzle=71` 临时改为 `38`（官方测试池），确认启动通知、扫描通知和更新都正常，再改回 `71`。

## Telegram 状态与算力机器人

`btcpuzzle-bot.py` 是一个只读的 Telegram 命令机器人，使用 Python 标准库，不需要额外 pip 包。它复用 `pool.conf` 里的 `telegram_token` 和 `telegram_chat_id`（只响应该 chat_id），不会改动挖矿配置，也不会在日志里打印 Token。

已安装时可以直接在 Telegram 给机器人发送：

```text
/status    本机服务状态、实时算力、当前任务/进度、矿池在线与总速度
/hashrate  本机实时算力 + 矿池总速度
/online    本机 systemd 状态 + 配置的 worker 在矿池的在线情况
/help      帮助
```

数据来源：

- 本机实时算力、范围进度、运行时长：读取 `btcpuzzle.service` 的 `--plain` 状态输出（约每 30 秒更新一次）；
- 配置的 worker 是否在线：矿池公开 API `GET /puzzle/{puzzle}/workers`，代表近 30 分钟内有 ping；
- 矿池总速度和活跃 worker 数：矿池公开 API `GET /puzzle/{puzzle}/speed`。

多节点部署时，只在其中一台机器运行机器人服务（例如 8.22），把其他机器的 worker 名加入 `/opt/btcpuzzle-data/bot-workers.txt`（逗号或换行分隔），或在 `btcpuzzle-bot.service` 中设置：

```ini
Environment=BTCPUZZLE_BOT_WORKERS=wubantu22,rig2,win1
```

目前机器人能显示**本机精确算力**以及**所有配置 worker 的矿池在线状态**；矿池公开 API 不提供每个远端 worker 的独立实时速度。如果以后需要每台机器的精确算力，可以再加轻量级状态上报或 SSH 采集。

网络提示：如果部署机器对 `api.telegram.org` 的 DNS 被污染（例如解析到 `31.13.91.33` 或出现 `SSL: UNEXPECTED_EOF_WHILE_READING`），可在 `/etc/hosts` 增加：

```text
149.154.167.220 api.telegram.org
```

8.22 曾遇到该问题，加入此映射后本人客户端通知和状态机器人都恢复正常。若所在网络无法直连 Telegram，则需要配合代理/TUN 使用。

## 自动更新行为说明

- 默认每次启动都通过 GitHub `releases/latest` 查询最新正式版。
- 已安装最新版时不会重复下载，直接启动本地缓存版本。
- 查询 GitHub 失败但本地已有上次安装的版本时，会回退使用本地版本。
- 已经安装过的旧版本会留在 `versions/` 中；需要回退时用 `--tag` 或环境变量 `BTCPUZZLE_TAG` 固定版本。
- 本仓库当前只面向 Debian/Ubuntu Linux x64；`install-debian.sh` 会自动注册并启用 `btcpuzzle.service`。
- 每次服务启动或重启时都会调用启动器检查最新版；运行中的进程不会热替换二进制。

## 代理支持说明

官方 btcpuzzle v2.0.2 客户端本身没有代理配置项，也不读取 `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` 环境变量。原因是它使用的 `ureq` 编译时没有启用 `proxy-from-env` 和 `socks-proxy` 功能。

### Debian / Linux 快捷代理方式

Linux 启动器已加入可选 `BTCPUZZLE_PROXY` 支持，通过 `proxychains4` 透明包装官方动态链接二进制，同时让 `curl` 的更新/下载也走同一代理：

```bash
sudo apt-get update
sudo apt-get install -y proxychains4

# HTTP 代理
BTCPUZZLE_PROXY='http://127.0.0.1:8080' ./btcpuzzle-launcher.sh --plain

# SOCKS5 代理（带认证时用 user:pass@host:port）
BTCPUZZLE_PROXY='socks5h://127.0.0.1:1080' ./btcpuzzle-launcher.sh --plain
BTCPUZZLE_PROXY='socks5://user:password@127.0.0.1:1080' ./btcpuzzle-launcher.sh --plain
```

支持 `http://`、`socks5://`、`socks5h://`、`socks://`（后三者均按 SOCKS5 处理），代理主机支持 IPv4 或域名。`https://`（到代理本身使用 TLS）不在 proxychains4 支持范围内，这种情况请用 TUN 模式。

用于 systemd 时，在 service 文件里加一行：

```ini
Environment=BTCPUZZLE_PROXY=socks5h://127.0.0.1:1080
```

然后执行 `systemctl daemon-reload && systemctl restart btcpuzzle.service`。启动器会把代理配置写入数据目录中权限为 `600` 的 `proxychains.conf`。

## 安全提醒

- `pool.conf` 含有矿工令牌、Telegram bot token 或 webhook 地址，不要提交到 Git、不要发到聊天群。Linux 启动器会尽量把文件权限设为 `600`。
- 没有配置 `public_key` 时，找到的私钥会以明文写入本地 `WINNER_*.txt`，并可能明文发往你配置的 Telegram/Webhook。只在你信任的渠道上这样用。
- 本仓库的 `keys/user-public.pem` 只是 RSA **公钥**；对应的 `private.pem` 必须离线保存，绝不要放进仓库或服务器。
- 官方客户端在 Telegram 请求超时时可能把含 Bot Token 的 URL 写进本地日志，因此 Linux 服务和数据目录都限制为 root 专用（`UMask=0077`、数据目录 `700`）。不要把 `logs/btcpuzzle.log` 发给他人；如果日志可能泄露，请在 `@BotFather` 重置 Bot Token。
- Solo 模式找到私钥后，**不要通过公共 mempool 花费**。花费会暴露公钥，可能被机器人抢跑；使用私有/直连矿工的交易服务。
