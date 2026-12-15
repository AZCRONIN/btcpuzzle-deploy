# btcpuzzle 双平台一键启动器

这套脚本用于 Debian/Linux 和 Windows 10/11，目标是把下面这件事变成一条命令或一次双击：

1. 查询 `ilkerccom/btcpuzzle-v2` 的最新正式版；
2. 按平台下载官方压缩包；
3. 校验 SHA-256（系统装了 `minisign` 时再校验官方签名）；
4. 解压到按版本隔离的目录，复用上一次下载；
5. 用固定的 `pool.conf` 启动客户端，令牌、CPU 线程、Telegram / Webhook 通知都从这份配置读取。

脚本只是官方客户端的启动器，不修改官方二进制，也不把令牌写进脚本。

## 文件说明

| 文件 | 用途 |
|---|---|
| `pool.conf.example` | 官方 v2 配置模板，包含令牌、CPU、Telegram、Webhook、RSA 加密等字段 |
| `btcpuzzle-launcher.sh` | Debian / Ubuntu 一条命令启动器，自动拉取并校验最新版 Linux x64 包 |
| `btcpuzzle-launcher.ps1` | Windows PowerShell 启动器，兼容 Windows PowerShell 5.1 和 PowerShell 7 |
| `btcpuzzle.cmd` | Windows 双击入口，出错时会暂停显示错误 |
| `btcpuzzle.service.example` | Debian systemd 服务模板（需要手动安装才会注册为服务） |
| `install-debian.sh` | Debian/Ubuntu 一键安装器：检测 GPU、写配置、拉最新版、注册并启动 systemd 服务 |
| `install-windows.ps1` / `install-windows.cmd` | Windows 一键安装器：检测 GPU、询问 CPU/GPU、写配置、创建登录自启 |
| `btcpuzzle-bot.py` / `btcpuzzle-bot.service.example` | 只读 Telegram 状态机器人：查询本机算力、在线状态、任务进度与矿池情况 |
| `keys/user-public.pem` | 随仓库分发的 RSA 公钥，用于加密找到的私钥（不是私钥） |

## 私人 Git 仓库与一键部署

本目录可以直接作为私人 Git 仓库的内容。`.gitignore` 已排除 `pool.conf`、`*.pending`、`private.pem`、日志、进度和 winner 文件，避免把令牌或私钥提交进去。

把仓库推送到 GitHub Private、Gitea 或其他私人 Git 后，其他 Debian 机器只需要：

```bash
git clone <你的私人仓库地址> btcpuzzle
cd btcpuzzle
sudo ./install-debian.sh
```

安装器会自动：

1. 检测 NVIDIA/AMD/Intel 真实 GPU（忽略虚拟机虚拟显示适配器）；
2. 如果检测到 GPU，询问选择 CPU、GPU 或 Auto；没有 GPU 则直接用 CPU；
3. 询问矿工令牌、worker 名、Puzzle、CPU 线程、Telegram 等配置；
4. 写入 `/opt/btcpuzzle-data/pool.conf`（权限 600）；
5. 下载并校验最新官方 Linux x64 客户端；
6. 注册、启用并启动 `btcpuzzle.service`。

在同一条命令加 `--with-bot` 可同时安装 Telegram 状态机器人，但**同一个 Bot Token 只应在一台机器上运行机器人**：

```bash
sudo ./install-debian.sh --with-bot
```

已有配置的机器再次运行安装器会保留令牌、Telegram、worker 等设置，只更新脚本和服务；要重新填写配置加 `--reconfigure`。查询 GPU 检测结果但不安装：

```bash
./install-debian.sh --detect-only
```

Windows 上克隆仓库后，双击 `install-windows.cmd` 或运行：

```powershell
.\install-windows.ps1
```

Windows 安装器同样会检测真实 GPU 并询问 CPU/GPU，写入 `%LOCALAPPDATA%\btcpuzzle\pool.conf`，复制启动器，拉取校验最新版，在“启动”文件夹创建自启快捷方式并启动客户端。加 `-NoStart` 可只安装不立即启动；加 `-InstallScheduledTask` 会尝试创建登录时运行的计划任务（后台隐藏窗口）。

无交互批量部署可以设置环境变量，例如：

```bash
sudo BTCPUZZLE_USER_TOKEN='...' \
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

- Debian 默认数据目录：`~/.local/share/btcpuzzle`
- Windows 默认数据目录：`%LOCALAPPDATA%\btcpuzzle`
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

## Windows 用法

把整个 `btcpuzzle-launcher` 文件夹放到例如 `C:\btcpuzzle-launcher`。

首次运行（在文件夹地址栏输入 `cmd` 回车，或直接双击 `btcpuzzle.cmd`）：

```powershell
cd C:\btcpuzzle-launcher
.\btcpuzzle-launcher.ps1
```

第一次会下载校验最新版，并生成 `%LOCALAPPDATA%\btcpuzzle\pool.conf`，然后退出并提示你编辑。打开配置：

```powershell
notepad "$env:LOCALAPPDATA\btcpuzzle\pool.conf"
```

填好 `user_token`、CPU 线程和通知渠道后，直接双击 `btcpuzzle.cmd` 即可；也可以在 PowerShell 里运行：

```powershell
.\btcpuzzle-launcher.ps1
```

常用参数：

```powershell
# 只更新和校验，不启动
.\btcpuzzle-launcher.ps1 -UpdateOnly

# 固定版本
.\btcpuzzle-launcher.ps1 -Tag v2.0.2 -UpdateOnly

# 用纯文本日志启动
.\btcpuzzle-launcher.ps1 --plain

# 自定义数据目录
$env:BTCPUZZLE_HOME = 'D:\btcpuzzle-data'
.\btcpuzzle-launcher.ps1
```

如果系统限制直接运行 `.ps1`，双击或运行 `btcpuzzle.cmd` 即可，它会用当前进程的 `-ExecutionPolicy Bypass` 调起 PowerShell，不修改系统策略。

### Windows 可选：登录后自动启动

按 `Win + R`，输入 `shell:startup`，把 `btcpuzzle.cmd` 的快捷方式放进打开的“启动”文件夹。下次登录会自动检查最新版并启动。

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
- 已经安装过的旧版本会留在 `versions/` 中；需要回退时用 `--tag` / `-Tag` 或环境变量 `BTCPUZZLE_TAG` 固定版本。
- 目前只支持官方提供的平台包：Linux x64、Windows x64、macOS Apple Silicon。
- 脚本没有修改系统权限或自动安装系统服务；需要开机自启时按上面的 systemd / 启动文件夹方式配置。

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

### Windows 代理方式

Windows 官方 exe 同样不识别系统代理或环境变量，推荐：

- 使用 Clash/Mihomo、sing-box、v2rayN 等客户端的 **TUN 模式**，让系统 TCP 流量透明走代理，`btcpuzzle.cmd` 不需要修改；
- 或使用 Proxifier 这类按进程强制代理的工具，把 `btcpuzzle.exe` 指向你的 SOCKS5/HTTP 代理；
- 如果必须让单个 exe 自己读取代理环境变量，只能从源码重新编译启用 `ureq` 的 `proxy-from-env` 和 `socks-proxy` 功能，但那是非官方构建，不推荐用于需要官方签名校验的场景。

## 安全提醒

- `pool.conf` 含有矿工令牌、Telegram bot token 或 webhook 地址，不要提交到 Git、不要发到聊天群。Linux 启动器会尽量把文件权限设为 `600`；Windows 下文件位于当前用户配置目录。
- 没有配置 `public_key` 时，找到的私钥会以明文写入本地 `WINNER_*.txt`，并可能明文发往你配置的 Telegram/Webhook。只在你信任的渠道上这样用。
- 本仓库的 `keys/user-public.pem` 只是 RSA **公钥**；对应的 `private.pem` 必须离线保存，绝不要放进仓库或服务器。
- 官方客户端在 Telegram 请求超时时可能把含 Bot Token 的 URL 写进本地日志，因此 Linux 服务和数据目录都限制为 root 专用（`UMask=0077`、数据目录 `700`）。不要把 `logs/btcpuzzle.log` 发给他人；如果日志可能泄露，请在 `@BotFather` 重置 Bot Token。
- Solo 模式找到私钥后，**不要通过公共 mempool 花费**。花费会暴露公钥，可能被机器人抢跑；使用私有/直连矿工的交易服务。
