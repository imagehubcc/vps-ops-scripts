# VPS Ops Scripts

用于多台 Linux VPS 的运维脚本集合。新建纯 IPv6 VPS 时，先执行 **01 网络检测与修复**，再执行 **02 WARP IPv4 出口**。第一步确认 IPv6、DNS 和软件源可用，第二步补齐访问 IPv4 站点的能力。完成这两步后，可以按需要执行后续运维脚本。

每项任务有独立目录。以后新增脚本时，将它放在 `scripts/<编号>-<任务名称>/` 下，并在这里补充用途、依赖和验证方式。

| 脚本 | 用途 | 适用环境 |
| --- | --- | --- |
| [01 网络检测与修复](scripts/01-network-check-repair/run.sh) | 检查默认路由、软件源的 IPv6 连通性和 APT，按需修复静态 IPv4 DNS | Ubuntu / Debian；自动修复需要 Netplan、systemd-resolved 和 Python 3 YAML 模块 |
| [02 WARP IPv4 出口](scripts/02-warp-ipv4-egress/install.sh) | 让应用直接访问 IPv4 站点，保留原生 IPv6 和 SSH 路由 | 有原生 IPv6 默认路由的 Linux VPS、systemd、可用的 TUN、x86_64 或 ARM64 |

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
