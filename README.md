# VPS Ops Scripts

用于多台 Linux VPS 的运维脚本集合。Ubuntu 24.04 可以直接运行 **03 系统初始化**。纯 IPv6 VPS 若需要修复 DNS 或补齐 IPv4 出口，可先按需执行 **01 网络检测与修复 → 02 WARP IPv4 出口**。

每项任务有独立目录。以后新增脚本时，将它放在 `scripts/<编号>-<任务名称>/` 下，并在这里补充用途、依赖和验证方式。

| 脚本 | 用途 | 适用环境 |
| --- | --- | --- |
| [01 网络检测与修复](scripts/01-network-check-repair/run.sh) | 检查默认路由、软件源的 IPv6 连通性和 APT，按需修复静态 IPv4 DNS | Ubuntu / Debian；自动修复需要 Netplan、systemd-resolved 和 Python 3 YAML 模块 |
| [02 WARP IPv4 出口](scripts/02-warp-ipv4-egress/install.sh) | 让应用直接访问 IPv4 站点，保留原生 IPv6 和 SSH 路由 | 有原生 IPv6 默认路由的 Linux VPS、systemd、可用的 TUN、x86_64 或 ARM64 |
| [03 Ubuntu 24.04 系统初始化](scripts/03-ubuntu-24.04-init/run.sh) | 配置 SSH、UFW、BBR、时区和日志，安装常用工具 | Ubuntu 24.04 LTS，现有 SSH 和 APT 可用 |

## 01 网络检测与修复

显示 IPv4 和 IPv6 默认出口及当前 DNS，通过 IPv6 探测发行版的软件源。网络正常时直接运行严格模式的 `apt update`。探测失败时，脚本只在能识别静态 Netplan DNS、服务器只有 IPv6 出站且上游 DNS 全是 IPv4 的情况下自动修复。需要 `ip`、`curl`、APT 和 Python 3。

下面的命令用 Cloudflare 的 IPv6 地址直接连接 DNS over HTTPS，再解析 GitHub Raw。只要原生 IPv6 能访问这两个服务，即使 VPS 的系统 DNS 故障，也能先下载修复脚本。若 VPS 无法访问它们，可以从另一台电脑下载后传到 VPS，执行 `bash run.sh`。

```bash
(
  script=$(mktemp) || exit 1
  trap 'rm -f -- "$script"' EXIT
  curl -6 -fsSL --noproxy '*' --connect-timeout 10 --max-time 60 \
    --doh-url https://cloudflare-dns.com/dns-query \
    --resolve 'cloudflare-dns.com:443:[2606:4700:4700::1111],[2606:4700:4700::1001]' \
    https://raw.githubusercontent.com/imagehubcc/vps-ops-scripts/main/scripts/01-network-check-repair/run.sh \
    -o "$script" &&
  bash "$script"
)
```

只读检查可用 `bash run.sh --check`，无需 root。若要执行自动修复，需要 `python3-yaml`。脚本会按 Netplan 文件优先级定位 DNS 来源并备份配置。DNS 验证失败时恢复原配置。DNS 生效后，如果 APT 更新失败，会保留新 DNS 和备份。两项均验证成功后才删除备份。若静态 DNS 来自 `/run/netplan`，脚本会报告该来源并停止，以便修改生成源。

## 02 WARP IPv4 出口

### 02.1 安装

在第一步通过后执行。需要 `curl`、`sha256sum`、iproute2、`unzip` 或 Python 3，以及到 Cloudflare 的 IPv6 UDP 443 连通性。普通用户可用 `sudo` 提权。首次安装会注册 WARP 设备并接受 [Cloudflare WARP 服务条款](https://developers.cloudflare.com/warp-client/legal/)。

```bash
(
  script=$(mktemp) || exit 1
  trap 'rm -f -- "$script"' EXIT
  curl -6 -fsSL --connect-timeout 10 --max-time 60 \
    https://raw.githubusercontent.com/imagehubcc/vps-ops-scripts/main/scripts/02-warp-ipv4-egress/install.sh \
    -o "$script" &&
  bash "$script"
)
```

安装程序会校验固定版本的[独立 WARP 安装器](https://github.com/imagehubcc/warp-ipv4-egress/tree/8c1514370c8c9539ba2f74b7e2dfb5f5e1126260)。验证 IPv4 出口返回 `warp=on` 并核对原生 IPv6 默认路由后，才启用开机自启。重复执行会重新验证。

### 02.2 安装后查看与运维

在已安装 WARP 的 VPS 上执行。使用 root 登录时可省略 `sudo`。

| 操作 | 命令 |
| --- | --- |
| 查看服务状态 | `systemctl status usque-warp --no-pager` |
| 查看最近 50 行日志 | `sudo journalctl -u usque-warp -n 50 --no-pager` |
| 实时查看日志 | `sudo journalctl -u usque-warp -f` |
| 启动服务 | `sudo systemctl start usque-warp` |
| 临时停止服务 | `sudo systemctl stop usque-warp` |
| 重启服务 | `sudo systemctl restart usque-warp` |
| 查看开机自启状态 | `systemctl is-enabled usque-warp` |
| 启动服务并启用开机自启 | `sudo systemctl enable --now usque-warp` |
| 停止服务并关闭开机自启 | `sudo systemctl disable --now usque-warp` |

在纯 IPv6 VPS 上，停止服务会关闭 WARP 提供的 IPv4 出口。启动或重启后，可以用下面的命令复查。输出中的 `ip=` 是当前 IPv4 出口，`warp=on` 表示流量经过 WARP。

```bash
ip -4 route show default
curl -4 -fsS --noproxy '*' --max-time 15 https://www.cloudflare.com/cdn-cgi/trace |
  grep -E '^(ip|warp)='
```

## 03 Ubuntu 24.04 系统初始化

### 03.1 运行

从 Ubuntu 24.04 VPS 的交互式 SSH 终端执行。GitHub Raw 和 APT 可通过 IPv4 或 IPv6 访问即可，已有可用网络时可直接运行 03。若服务商有云防火墙或安全组，先允许新 SSH 端口入站。

```bash
(
  script=$(mktemp) || exit 1
  trap 'rm -f -- "$script"' EXIT
  curl -fsSL --connect-timeout 10 --max-time 60 \
    https://raw.githubusercontent.com/imagehubcc/vps-ops-scripts/main/scripts/03-ubuntu-24.04-init/run.sh \
    -o "$script" &&
  bash "$script"
)
```

无参数运行时，先显示当前 SSH 端口并询问是否修改。主机名是最后一个交互选项。直接回车保留，或输入新名称，例如 `web-01` 或 `web-01.example.com`。长度上限为 64 个字符，英文字母会转为小写。修改后同步更新本机解析，并在有 cloud-init 配置目录时写入主机名保留设置。

结束时会汇总本次软件包变更（含依赖），分列新装、更新和已有的所选工具，并显示时区、日志及 SSH 防护等结果。已安装 Fail2ban 时，选择检查防护会让 APT 检查可用版本，按需启动服务或重新加载变更的配置，再验证 `sshd` 防护是否运行。

看到 `[Y/n]` 直接回车即同意，输入 `n` 可跳过该项。修改 SSH 端口、完整升级、清理无用依赖、安装 Fail2ban 和启用自动安全更新均默认同意。选择修改端口后需手动输入新端口，确认切换后默认清理旧端口的普通 TCP 放行。

使用 `ubuntu` 等具备 sudo 权限的账号登录后，可直接执行上面的命令，也可先运行 `sudo -i` 或 `sudo su -`。脚本会分别检查 root 密码状态和 SSH 对 root 的认证要求。选择启用 root SSH 密码登录后，若密码已锁定或尚未设置，按提示输入两次新密码。已有密码时可选择更换，输入 `n` 保留原密码。

密码登录选项允许 root 单独使用密码认证，包括原先要求密钥的情况。脚本通过 `Match User root` 限定范围，保留普通用户的认证方式。若需要保留现有 root 多因素认证，在启用提示时选 `n`。脚本保留 `AllowUsers`、`DenyUsers`、用户组及 PAM 等独立访问限制。

验证 root 密码登录时，保留原会话，在第二个终端运行以下命令。替换为实际端口和地址，更改端口后按 03.3 确认。

```bash
ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password -p 18227 root@YOUR_VPS_IP
```

Swap 默认保持原样，额外放行端口可留空或用空格分隔，例如 `80/tcp 443/tcp`。卸载持久化 iptables 服务需要明确同意。普通用户通过 `sudo` 提权。

每次运行都会先执行 `apt-get update` 刷新索引。选择完整升级后，脚本用 `apt-get dist-upgrade` 更新当前 Ubuntu 版本的软件包，包括需要新增依赖的内核更新。交互运行时可查看 APT 的升级、新装和移除清单再确认；非交互运行时，如果升级需要移除软件包，APT 会中止。APT 继续遵循软件包锁定和 Ubuntu 分阶段发布规则。系统要求重启时，脚本会提示在初始化和 SSH 确认完成后安排。

脚本还会检查常用工具、按选择清理无用依赖、启用 UFW、配置 BBR、设置时区为 `Asia/Shanghai`，并配置 journald 和 `/var/log/cron.log`。仅当 SSH 监听端口发生变化时，需要按 03.3 从第二个终端确认。保留端口时，脚本会直接验证原监听并完成初始化，即使首次启用 UFW 或调整 root 登录策略也无需二次登录。

选择升级软件包后，脚本会检查 `fwupd.service`。只有服务处于失败状态、且最近一次启动日志明确显示 `libfwupd version … does not match daemon …` 时，才会报告版本冲突并询问是否修复，默认跳过。确认后，脚本从 Ubuntu 官方 `noble-updates` 定向升级 `fwupd` 及所需依赖，禁止 APT 移除软件包，并重启服务验证。非交互运行时只提示手动修复方式。

脚本开始时会列出 Swap 的路径、类型、容量和用量，以及 `/etc/fstab` 中的开机挂载。交互运行时可选择保留、移除或重设大小。当前没有 Swap 时，可以选择创建或保持原样。自动调整适用于 `/etc/fstab` 直接挂载的单个常见 swapfile，创建或重设大小支持 ext4 和 XFS。分区、zram 和多 Swap 布局保留原样。调整大小前会先准备新文件，需要同时容纳新旧文件的磁盘空间。

重复运行时，保留当前 SSH 端口、认证策略和 Swap 即可。如果当前 SSH、认证和 UFW 已符合设置，脚本会跳过 SSH 切换及二次确认。日志和 Fail2ban 配置只有发生变化才会重新加载相应服务。由脚本管理的 Fail2ban SSH 防护会在确认切换后跟随新端口。

### 03.2 常用参数

| 参数 | 用途 |
| --- | --- |
| `--ssh-port 18227` | 设置目标 SSH 端口，可换成 VPS 上未占用的端口。 |
| `--hostname web-01` | 设置主机名，支持短名称或完整域名。传参运行时省略此项即保留当前名称。 |
| `--remove-old-ssh-rules` / `--keep-old-ssh-rules` | 确认切换后移除或保留已有的旧端口普通 TCP 放行。传参时默认清理此前由 03 管理的 SSH 端口对应规则。 |
| `--allow 80/tcp --allow 443/tcp` | 放行已有服务需要的端口，每条规则写一个 `--allow`。 |
| `--root-login ask\|keep\|password\|key-only` | 询问、保留、允许 root 密码登录，或让 root 仅使用密钥；默认交互时询问。 |
| `--set-root-password` / `--keep-root-password` | 交互式设置新密码，或在密码模式下复用现有密码。 |
| `--journal-system-max 256M --journal-runtime-max 32M` | 自定义 journald 的两项上限。默认分别为所在文件系统的 1% 和 5%，上限分别为 1 GiB 和 128 MiB。 |
| `--fail2ban` / `--security-updates` | 启用 SSH 登录失败防护或自动安全更新。 |
| `--swap-gib 2` | 创建 2 GiB Swap，或将支持的现有 swapfile 调整为 2 GiB。 |
| `--swap-remove` / `--swap-keep` | 移除支持的 swapfile 及其开机挂载，或保留当前 Swap；两个选项都跳过交互选择。 |
| `--upgrade` / `--autoremove` | 完整升级当前 Ubuntu 版本（含可用的内核更新），或清理 APT 标记的无用依赖。升级适合在 `screen` 中运行。 |
| `--remove-netfilter-persistent` | 迁移或备份现有防火墙规则后，可显式卸载持久化 iptables 软件包。 |

### 03.3 确认新 SSH 端口或回滚

1. 保留原有会话，在第二个终端用新端口连接。使用实际 VPS 地址和有管理权限的登录账号。

   ```bash
   ssh -p 18227 root@YOUR_VPS_IP
   ```

2. 在新会话中执行确认。下列命令适用于普通管理员；root 可省略 `sudo --preserve-env=SSH_CONNECTION`。

   ```bash
   sudo --preserve-env=SSH_CONNECTION bash /var/lib/vps-init/ssh-transition/runner.sh --confirm
   sudo journalctl -u vps-init-ssh-finalize -n 30 --no-pager
   sudo ufw status
   ```

   新端口确认后，脚本会关闭退役的 SSH 监听。交互选择清理时，会移除旧端口的普通 TCP 放行（IPv4 和 IPv6）。指定来源、端口范围、应用配置和 UDP 等规则会保留。仍需用旧端口承载其他 TCP 服务时，可选择保留规则，或把该端口填入额外放行项。

3. 若新端口连不上，从旧 SSH 会话或服务商控制台执行回滚。超过 10 分钟仍未确认时，也会自动恢复 SSH、UFW 和本次调整的 Fail2ban SSH 配置。软件安装和已经更换的 root 密码会保留。

   ```bash
   sudo bash /var/lib/vps-init/ssh-transition/runner.sh --rollback
   ```

复制命令会自动删除下载的临时脚本。SSH 确认成功或回滚成功后，脚本会清理过渡目录、执行副本和临时备份。切换待确认或回滚失败时，过渡文件保留供恢复。
