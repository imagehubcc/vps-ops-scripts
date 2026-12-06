# VPS Ops Scripts

用于多台 Linux VPS 的运维脚本集合。每项任务有独立目录、适用条件和运行命令，可以按单台服务器的需要使用。以后新增脚本时，将它放在 `scripts/<任务名称>/` 下，并在这里补充用途、依赖和验证方式。

| 脚本 | 用途 | 适用环境 |
| --- | --- | --- |
| [WARP IPv4 出口](scripts/warp-ipv4-egress/install.sh) | 让应用直接访问 IPv4 站点，保留原生 IPv6 和 SSH 路由 | 有原生 IPv6 默认路由的 Linux VPS、systemd、可用的 TUN、x86_64 或 ARM64 |
| [Netplan IPv6 DNS 修复](scripts/netplan-ipv6-dns/repair.sh) | 找到静态 DNS 的配置来源，将 IPv4 DNS 换成 IPv6 DNS，执行 APT 更新验证 | 使用 Netplan、systemd-resolved 和 APT 的纯 IPv6 服务器 |

## WARP IPv4 出口

在目标 VPS 执行。需要 `curl`、`sha256sum`、iproute2、`unzip` 或 Python 3，以及到 Cloudflare 的 IPv6 UDP 443 连通性。普通用户可用 `sudo` 提权。首次安装会注册 WARP 设备并接受 [Cloudflare WARP 服务条款](https://developers.cloudflare.com/warp-client/legal/)。

```bash
(
  script=$(mktemp) || exit 1
  trap 'rm -f -- "$script"' EXIT
  curl -6 -fsSL --connect-timeout 10 --max-time 60 \
    https://raw.githubusercontent.com/imagehubcc/vps-ops-scripts/main/scripts/warp-ipv4-egress/install.sh \
    -o "$script" &&
  bash "$script"
)
```

安装程序会校验固定版本的[独立 WARP 安装器](https://github.com/imagehubcc/warp-ipv4-egress/tree/8c1514370c8c9539ba2f74b7e2dfb5f5e1126260)。验证 IPv4 出口返回 `warp=on` 并核对原生 IPv6 默认路由后，才启用开机自启。重复执行会重新验证。管理员可以用 `systemctl status usque-warp` 查看状态，或用 `systemctl disable --now usque-warp` 关闭 WARP 和开机自启。

## Netplan IPv6 DNS 修复

脚本适用于 IPv6 出站正常、现有上游 DNS 全部是 IPv4 的情况。它会按 Netplan 文件优先级查找 DNS 来源，并将目标网卡的 DNS 改为 Cloudflare 的两个 IPv6 解析器。需要 Python 3 和 `python3-yaml`。

如果 VPS 因当前 DNS 配置而无法解析 GitHub Raw，先在能联网的电脑下载同一脚本，再传到 VPS 执行 `bash repair.sh`。

```bash
(
  script=$(mktemp) || exit 1
  trap 'rm -f -- "$script"' EXIT
  curl -6 -fsSL --connect-timeout 10 --max-time 60 \
    https://raw.githubusercontent.com/imagehubcc/vps-ops-scripts/main/scripts/netplan-ipv6-dns/repair.sh \
    -o "$script" &&
  bash "$script"
)
```

脚本会备份配置并安排回滚。DNS 验证失败时恢复原配置。DNS 生效后，如果 `apt update` 失败，会保留新 DNS 和备份。两项均验证成功后才删除备份。若静态 DNS 来自 `/run/netplan`，脚本会报告该来源并停止，以便修改生成源。
