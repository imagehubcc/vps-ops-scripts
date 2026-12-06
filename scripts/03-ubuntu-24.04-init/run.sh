#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C
umask 077

state=/var/lib/vps-init/ssh-transition
timer=vps-init-ssh-rollback
managed=/etc/ssh/sshd_config.d/00-vps-init.conf
socket_conf=/etc/systemd/system/ssh.socket.d/99-vps-init.conf
main_config=/etc/ssh/sshd_config
sshd=/usr/sbin/sshd
die() { printf '错误：%s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'HELP'
用法：bash ubuntu-24.04-vps-init.sh [选项]
  --ssh-port N                     新 SSH 端口，默认 827
  --allow PORT/tcp|PORT/udp        额外放行端口，可重复
  --swap-gib N                     创建或调整普通 swapfile 到指定 GiB
  --swap-remove                    移除受支持的 swapfile 及其开机挂载
  --swap-keep                      保留当前 Swap，跳过交互选择
  --upgrade                        安装更新，建议在 screen 中运行
  --autoremove                     清理 APT 标记的无用依赖
  --root-login ask|keep|password|key-only  默认在交互终端询问；非交互保留
  --set-root-password               交互式设置或更换 root 密码
  --keep-root-password              密码模式下复用当前可用的 root 密码
  --journal-system-max auto|SIZE    持久日志上限，例 256M，默认所在文件系统的 1%（上限 1G）
  --journal-runtime-max auto|SIZE   运行时日志上限，例 32M，默认所在文件系统的 5%（上限 128M）
  --fail2ban                       启用 SSH 登录失败防护
  --security-updates               启用 unattended-upgrades 的安全更新
  --remove-netfilter-persistent    显式卸载已安装的持久化 iptables 服务
  --confirm                        从新端口的第二个 SSH 会话确认切换
  --rollback                       恢复 SSH 和 UFW 配置
HELP
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then usage; exit 0; fi
if (( EUID != 0 )); then exec sudo --preserve-env=SSH_CONNECTION bash "$0" "$@"; fi
. /etc/os-release
[[ $ID == ubuntu && $VERSION_ID == 24.04 ]] || die '此脚本适用于 Ubuntu 24.04 LTS。'
install -d -m 700 /var/lib/vps-init
exec 9>/run/vps-init.lock
flock -w 30 9 || die '另一个 VPS 初始化进程正在运行。'

backup_path() {
  local path=$1
  if grep -Fxq -- "$path" "$state/files"; then return 0; fi
  if [[ -e $path || -L $path ]]; then
    mkdir -p "$state/original${path%/*}"
    cp -a -- "$path" "$state/original$path"
  fi
  printf '%s\n' "$path" >> "$state/files"
}

ensure_sshd_runtime() {
  install -d -m 755 -o root -g root /run/sshd
}

reload_ssh() {
  ensure_sshd_runtime
  "$sshd" -t
  if [[ $(<"$state/mode") == socket ]]; then
    systemctl daemon-reload
    systemctl stop ssh.service ssh.socket
    systemctl start ssh.socket
  else
    systemctl reload ssh.service
  fi
}

restore_ssh() {
  local path ufw_was_active
  [[ -s $state/files ]] || die '未找到待恢复的 SSH 切换。'
  ufw_was_active=$(<"$state/ufw-active")
  if [[ $ufw_was_active == no ]]; then ufw --force disable; fi
  while IFS= read -r path; do
    if [[ -e $state/original$path || -L $state/original$path ]]; then
      cp -a --remove-destination -- "$state/original$path" "$path"
    else
      rm -f -- "$path"
    fi
  done < "$state/files"
  [[ $ufw_was_active == no ]] || ufw reload
  if [[ $(<"$state/ufw-enabled") == no ]]; then systemctl disable ufw.service; fi
  reload_ssh
  systemctl stop "$timer.timer" >/dev/null 2>&1 || true
  rm -rf -- "$state"
  printf '%s\n' '已恢复原有 SSH 和 UFW 配置，已清理过渡文件。'
}

check_listener() {
  ss -H -ltn "sport = :$1" | grep -q .
}

wait_for_listener() {
  local attempt
  for attempt in {1..10}; do
    if check_listener "$1"; then return 0; fi
    sleep 1
  done
  return 1
}

root_policy_matches() {
  local settings
  [[ $1 != keep ]] || return 0
  settings=$("$sshd" -T -C user=root,host=localhost,addr=127.0.0.1) || return 1
  case $1 in
    password)
      grep -Fxq 'permitrootlogin yes' <<< "$settings" &&
        grep -Fxq 'passwordauthentication yes' <<< "$settings"
      ;;
    key-only)
      grep -Eq '^permitrootlogin (prohibit-password|without-password)$' <<< "$settings" &&
        grep -Fxq 'passwordauthentication no' <<< "$settings"
      ;;
    *) return 1 ;;
  esac
}

write_managed_config() {
  local path=$1 mode_bits=$2 temp
  [[ ! -L $path ]] || die "配置文件是符号链接：$path"
  temp=$(mktemp) || die '无法创建配置暂存文件。'
  config_changed=no
  if ! cat > "$temp"; then
    rm -f -- "$temp"
    die "无法读取配置：$path"
  fi
  if ! cmp -s -- "$temp" "$path"; then
    if ! install -m "$mode_bits" -- "$temp" "$path"; then
      rm -f -- "$temp"
      die "无法写入配置：$path"
    fi
    config_changed=yes
  fi
  rm -f -- "$temp"
}

write_ports() {
  local p mode
  mode=$(<"$state/mode")
  {
    for p in "$@"; do printf 'Port %s\n' "$p"; done
  } > "$managed"
  chmod 600 "$managed"
  if [[ $mode == socket ]]; then
    {
      printf '%s\n' '[Socket]' 'ListenStream='
      for p in "$@"; do printf 'ListenStream=%s\n' "$p"; done
    } > "$socket_conf"
    chmod 644 "$socket_conf"
  fi
  ensure_sshd_runtime
  "$sshd" -t
  local expected effective
  expected=$(printf '%s\n' "$@" | sort -nu)
  effective=$("$sshd" -T | awk '$1=="port" {print $2}' | sort -nu)
  [[ $expected == "$effective" ]] || die '现有 Include 配置仍声明了其他 SSH 端口。'
  root_policy_matches "$(<"$state/root-login")" ||
    die '现有 SSH 规则覆盖了所选的 root 登录策略。'
}

configure_root_policy() (
  local policy=$1 temp
  [[ $policy != keep ]] || return 0
  temp=$(mktemp)
  trap 'rm -f -- "$temp"' EXIT
  sed '/^# BEGIN VPS-INIT ROOT$/,/^# END VPS-INIT ROOT$/d' "$main_config" > "$temp"
  {
    printf '\n%s\n' '# BEGIN VPS-INIT ROOT' 'Match User root'
    if [[ $policy == password ]]; then
      printf '%s\n' '    PermitRootLogin yes' '    PasswordAuthentication yes'
    else
      printf '%s\n' '    PermitRootLogin prohibit-password' '    PasswordAuthentication no'
    fi
    printf '%s\n' '# END VPS-INIT ROOT'
  } >> "$temp"
  cat "$temp" > "$main_config"
)

journal_limit() {
  local requested=$1 path=$2 percent=$3 cap=$4 total mib
  if [[ $requested != auto ]]; then printf '%s\n' "$requested"; return; fi
  total=$(df -B1 --output=size -- "$path" | awk 'NR==2 {print $1}')
  [[ $total =~ ^[1-9][0-9]*$ ]] || die "无法计算 $path 的容量。"
  mib=$((total / 1048576 * percent / 100))
  (( mib >= 1 )) || mib=1
  (( mib <= cap )) || mib=$cap
  printf '%sM\n' "$mib"
}

select_swap() {
  local size_rows active_paths boot_paths choice
  printf '\n当前 Swap：\n'
  size_rows=$(swapon --show=NAME,TYPE,SIZE,USED,PRIO)
  if [[ -n $size_rows ]]; then printf '%s\n' "$size_rows"; else echo '无活动 Swap。'; fi
  active_paths=$(swapon --noheadings --raw --show=NAME)
  boot_paths=$(awk '!/^([[:space:]]*#|[[:space:]]*$)/ && $3 == "swap" {print $1}' /etc/fstab)
  if [[ -n $boot_paths ]]; then printf '开机挂载（/etc/fstab）：\n%s\n' "$boot_paths"; fi

  swapfile=
  if [[ -z $active_paths && -z $boot_paths ]]; then
    swapfile=/var/swap
    if [[ -e $swapfile || -L $swapfile ]]; then swapfile=; fi
  elif [[ -n $boot_paths && $boot_paths != *$'\n'* &&
          ( -z $active_paths || $active_paths == "$boot_paths" ) ]]; then
    case $boot_paths in
      /swapfile|/swap.img|/var/swap)
        if [[ -f $boot_paths && ! -L $boot_paths ]] &&
           [[ $(blkid -p -s TYPE -o value -- "$boot_paths" 2>/dev/null) == swap ]] &&
           [[ $(stat -c '%u:%h' -- "$boot_paths") == 0:1 ]]; then
          swapfile=$boot_paths
        fi
        ;;
    esac
  fi
  if [[ -z $swapfile ]]; then
    [[ $swap_action == ask || $swap_action == keep ]] ||
      die '当前 Swap 布局需要手动管理。'
    echo '当前布局需要手动管理，保持原样。'
    swap_action=keep
    return
  fi

  if [[ $swap_action == ask ]]; then
    swap_action=keep
    if [[ -t 0 ]]; then
      if [[ -f $swapfile ]]; then
        read -r -p 'Swap 操作：[k] 保留（默认），[r] 调整大小，[d] 移除：' choice || choice=
      else
        read -r -p 'Swap 操作：[k] 保持无 Swap（默认），[r] 创建：' choice || choice=
      fi
      case ${choice,,} in
        ''|k) ;;
        r)
          read -r -p '输入新的 Swap 大小（GiB）：' swap_gib
          swap_action=resize
          ;;
        d) [[ -f $swapfile ]] || die '当前没有可移除的 Swap。'; swap_action=remove ;;
        *) die '无法识别此 Swap 操作。' ;;
      esac
    fi
  fi
  if [[ $swap_action == resize ]]; then
    [[ $swap_gib =~ ^[1-9][0-9]?$ ]] || die 'Swap 大小必须为 1–99 GiB。'
  fi
  if [[ $swap_action == remove && ! -f $swapfile ]]; then
    echo '当前没有可移除的 Swap。'
    swap_action=keep
  fi
}

change_swap() (
  local dir before_live used mem available
  [[ -f /etc/fstab && ! -L /etc/fstab ]] || die '请先检查 /etc/fstab。'
  dir=${swapfile%/*}
  [[ -n $dir ]] || dir=/
  before_live=$(swapon --noheadings --raw --show=NAME,USED --bytes)
  used=$(awk -v path="$swapfile" '$1 == path {print $2}' <<< "$before_live")
  if [[ -n $used ]]; then
    mem=$(awk '$1 == "MemAvailable:" {print $2 * 1024}' /proc/meminfo)
    awk -v used="$used" -v free="$mem" 'BEGIN {exit !(used <= free)}' ||
      die '可用内存不足以停用当前 Swap，请先降低内存负载。'
  fi

  stage=$(mktemp -d "${dir%/}/.vps-init-swap.XXXXXXXX")
  fstab_tmp=
  old_off=no
  new_installed=no
  new_active=no
  fstab_changed=no
  done_ok=no
  swap_cleanup() {
    local result=$?
    if [[ $done_ok == no ]]; then
      if [[ $new_active == yes ]] && ! swapoff "$swapfile"; then
        printf '无法停用新 Swap，保留当前文件和备份：%s\n' "$stage" >&2
        return "$result"
      fi
      if [[ $new_installed == yes ]]; then
        if [[ -e $stage/old ]]; then mv -T -- "$stage/old" "$swapfile" || return 1
        else rm -f -- "$swapfile" || return 1
        fi
      fi
      if [[ $fstab_changed == yes ]]; then
        install -T -m "$(stat -c '%a' /etc/fstab)" "$stage/fstab" /etc/fstab || return 1
      fi
      if [[ $old_off == yes ]]; then swapon "$swapfile" || return 1; fi
    fi
    [[ -z $fstab_tmp ]] || rm -f -- "$fstab_tmp"
    rm -rf -- "$stage"
    return "$result"
  }
  trap swap_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  if [[ $swap_action == resize ]]; then
    case $(findmnt -n -o FSTYPE -T "$dir") in
      ext4|xfs) ;;
      *) die '自动创建 swapfile 仅支持 ext4 或 XFS。' ;;
    esac
    if [[ -f $swapfile && $(stat -c '%s' -- "$swapfile") -eq $((swap_gib * 1073741824)) ]]; then
      [[ -n $used ]] || swapon "$swapfile"
      done_ok=yes
      printf '现有 Swap 已是 %s GiB。\n' "$swap_gib"
      exit
    fi
    available=$(df -Pm "$dir" | awk 'NR == 2 {print $4}')
    (( available >= swap_gib * 1024 )) || die '磁盘空间不足，无法在保留旧 Swap 的同时准备新文件。'
    dd if=/dev/zero of="$stage/new" bs=1M count="$((swap_gib * 1024))" status=progress
    chmod 600 "$stage/new"
    mkswap "$stage/new"
  fi

  if [[ $swap_action == remove || ! -f $swapfile ]]; then
    cp -a -- /etc/fstab "$stage/fstab"
    fstab_tmp=$(mktemp /etc/.vps-init-fstab.XXXXXXXX)
    chmod --reference=/etc/fstab "$fstab_tmp"
    chown --reference=/etc/fstab "$fstab_tmp"
    awk -v path="$swapfile" '$1 != path || $3 != "swap"' /etc/fstab > "$fstab_tmp"
    if [[ $swap_action == resize ]]; then
      printf '%s none swap sw 0 0\n' "$swapfile" >> "$fstab_tmp"
    fi
  fi
  if [[ -n $used ]]; then swapoff "$swapfile"; old_off=yes; fi
  if [[ $swap_action == resize ]]; then
    if [[ -f $swapfile ]]; then ln -- "$swapfile" "$stage/old"; fi
    mv -T -- "$stage/new" "$swapfile"
    new_installed=yes
    swapon "$swapfile"
    new_active=yes
  fi
  if [[ -n $fstab_tmp ]]; then
    mv -T -- "$fstab_tmp" /etc/fstab
    fstab_changed=yes
    systemctl daemon-reload
  fi
  if [[ $swap_action == remove ]]; then
    mv -T -- "$swapfile" "$stage/old"
    new_installed=yes
  fi
  done_ok=yes
  printf '\nSwap 操作完成，当前状态：\n'
  swapon --show=NAME,TYPE,SIZE,USED,PRIO
)

case ${1:-} in
  --rollback) [[ $# -eq 1 ]] || die '参数有误。'; restore_ssh; exit ;;
  --apply-staged)
    [[ $# -eq 1 && -f $state/ready ]] || die '未找到待应用的 SSH 切换。'
    reload_ssh
    wait_for_listener "$(<"$state/port")" || die '新 SSH 端口未开始监听，等待定时恢复。'
    exit
    ;;
  --confirm)
    [[ $# -eq 1 && -f $state/ready ]] || die '没有待确认的 SSH 切换。'
    port=$(<"$state/port")
    read -r _ _ _ current_port <<< "${SSH_CONNECTION:-}"
    [[ $current_port == "$port" && ${SSH_CONNECTION:-} != "$(<"$state/session")" ]] ||
      die "请在通过端口 $port 新登录的 SSH 会话中运行确认命令。"
    systemd-run --quiet --collect --unit=vps-init-ssh-finalize \
      /bin/bash "$state/runner.sh" --finalize
    printf '%s\n' '已提交切换。可用 journalctl -u vps-init-ssh-finalize -n 30 查看结果。'
    exit
    ;;
  --finalize)
    [[ $# -eq 1 && -f $state/ready && ${INVOCATION_ID:-} ]] || die '未发现待完成的切换。'
    port=$(<"$state/port")
    write_ports "$port"
    reload_ssh
    wait_for_listener "$port" || die '新端口不可用，等待定时恢复。'
    while IFS= read -r old_port; do
      if [[ $old_port != "$port" ]] && check_listener "$old_port"; then
        die "旧端口 $old_port 仍在监听，等待定时恢复。"
      fi
    done < "$state/old-ports"
    while IFS= read -r old_port; do
      [[ -z $old_port ]] || ufw --force delete allow "$old_port/tcp"
    done < "$state/transient-rules"
    systemctl stop "$timer.timer"
    rm -rf -- "$state"
    printf 'SSH 切换已确认，当前监听端口 %s。已清理过渡文件。\n' "$port"
    ufw status verbose
    exit
    ;;
esac

port=827
swap_gib=
swap_action=ask
upgrade=no
autoremove=no
root_login=ask
password_action=ask
system_max=auto
runtime_max=auto
fail2ban=no
security_updates=no
remove_persistent=no
extra_rules=()
while (( $# )); do
  case $1 in
    --ssh-port) [[ $# -ge 2 ]] || die '需要端口号。'; port=$2; shift ;;
    --swap-gib) [[ $# -ge 2 ]] || die '需要 GiB 数。'; swap_gib=$2; swap_action=resize; shift ;;
    --swap-remove) swap_action=remove ;;
    --swap-keep) swap_action=keep ;;
    --allow) [[ $# -ge 2 ]] || die '需要 PORT/tcp 或 PORT/udp。'; extra_rules+=("$2"); shift ;;
    --upgrade) upgrade=yes ;;
    --autoremove) autoremove=yes ;;
    --root-login) [[ $# -ge 2 ]] || die '需要 root 登录模式。'; root_login=$2; shift ;;
    --set-root-password) password_action=set ;;
    --keep-root-password) password_action=keep ;;
    --journal-system-max) [[ $# -ge 2 ]] || die '需要日志上限。'; system_max=$2; shift ;;
    --journal-runtime-max) [[ $# -ge 2 ]] || die '需要运行时日志上限。'; runtime_max=$2; shift ;;
    --fail2ban) fail2ban=yes ;;
    --security-updates) security_updates=yes ;;
    --remove-netfilter-persistent) remove_persistent=yes ;;
    *) die "未知选项：$1" ;;
  esac
  shift
done
valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
valid_port "$port" || die 'SSH 端口必须为 1–65535。'
[[ -z $swap_gib || $swap_gib =~ ^[1-9][0-9]?$ ]] || die 'Swap 大小必须为 1–99 GiB。'
[[ $root_login =~ ^(ask|keep|password|key-only)$ ]] || die '无效的 root 登录模式。'
for size in "$system_max" "$runtime_max"; do
  [[ $size == auto || $size =~ ^[1-9][0-9]{0,5}[KMG]$ ]] || die "无效的日志上限：$size（示例 256M）。"
done
for entry in "${extra_rules[@]}"; do
  [[ $entry =~ ^([0-9]+)/(tcp|udp)$ ]] && valid_port "${BASH_REMATCH[1]}" ||
    die "无效的防火墙规则：$entry"
done
[[ ! -e $state ]] || die "已有待确认的 SSH 切换。请运行 $state/runner.sh --confirm 或 --rollback。"
[[ ! -L $managed && ! -L $socket_conf && ! -L $main_config ]] ||
  die '发现 SSH 配置符号链接。'
[[ -x $sshd ]] || die '请先安装 openssh-server，并确认现有 SSH 可用。'
ensure_sshd_runtime
"$sshd" -t
if systemctl is-active --quiet ssh.socket; then
  mode=socket
elif systemctl is-active --quiet ssh.service; then
  mode=service
else
  die '未发现正在运行的 ssh.socket 或 ssh.service。'
fi

mapfile -t old_ports < <("$sshd" -T | awk '$1=="port" {print $2}' | sort -nu)
read -r _ _ _ connection_port <<< "${SSH_CONNECTION:-}"
if [[ -n $connection_port ]] && ! printf '%s\n' "${old_ports[@]}" | grep -Fxq "$connection_port"; then
  die '当前连接端口与 sshd 配置不一致，请先检查 ssh.socket 或 SSH 转发配置。'
fi
for p in "${old_ports[@]}"; do
  check_listener "$p" || die "现有 SSH 端口 $p 与运行时监听不一致。"
done
if ! printf '%s\n' "${old_ports[@]}" | grep -Fxq "$port" && check_listener "$port"; then
  die "目标端口 $port 已被占用。"
fi
if "$sshd" -T | awk '$1=="listenaddress" && $2 !~ /^(0\.0\.0\.0:|\[::\]:)/ {specific=1} END {exit !specific}'; then
  die '发现为特定地址绑定的 SSH，请先核对 ListenAddress 再迁移。'
fi
if [[ $mode == socket ]] &&
   systemctl cat ssh.socket | awk -v own="$socket_conf" '
     /^# \// { path=substr($0,3) }
     /^ListenStream=/ && path !~ /^\/(usr\/)?lib\/systemd\/system\/ssh\.socket$/ &&
       path !~ /^\/run\/systemd\/generator/ && path != own {custom=1}
     END {exit !custom}'; then
  die '发现自定义 ssh.socket 监听配置，请先核对其绑定地址和端口。'
fi

installed_persistent=()
for pkg in iptables-persistent netfilter-persistent; do
  if [[ $(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null || true) == installed ]]; then
    installed_persistent+=("$pkg")
  fi
done
if (( ${#installed_persistent[@]} )) && [[ $remove_persistent == no ]]; then
  die '发现持久化 iptables 规则。确认规则已迁移后，可加 --remove-netfilter-persistent。'
fi
select_swap
root_status=$(passwd -S root | awk '{print $2}')
printf 'root 密码状态：%s（P 有密码，L 锁定，NP 无密码）\n' "$root_status"
"$sshd" -T -C user=root,host=localhost,addr=127.0.0.1 |
  awk '$1 ~ /^(permitrootlogin|passwordauthentication|authenticationmethods)$/'
if [[ $root_login == ask ]]; then
  root_login=keep
  if [[ -t 0 ]]; then
    read -r -p '启用 root SSH 密码登录？[y/N] ' answer
    if [[ ${answer,,} == y || ${answer,,} == yes ]]; then root_login=password; fi
  fi
fi
if [[ $root_login == password && $password_action == ask ]]; then
  if [[ $root_status != P ]]; then
    password_action=set
  elif [[ -t 0 ]]; then
    read -r -p 'root 已有密码，是否更换？[y/N] ' answer
    if [[ ${answer,,} == y || ${answer,,} == yes ]]; then password_action=set; fi
  fi
fi
if [[ $password_action == set ]]; then
  [[ -t 0 ]] || die '设置 root 密码需要交互式终端。'
  passwd root
  root_status=$(passwd -S root | awk '{print $2}')
fi
[[ $root_login != password || $root_status == P ]] || die 'root 没有可用密码。'

apt-get -o APT::Update::Error-Mode=any update
if (( ${#installed_persistent[@]} )); then
  install -d -m 700 /var/lib/vps-init
  if [[ -d /etc/iptables ]]; then
    cp -a -- /etc/iptables "/var/lib/vps-init/iptables.$(date +%s)"
  fi
  apt-get remove -y "${installed_persistent[@]}"
fi
packages=(screen ufw vim curl git unzip wget speedtest-cli vnstat net-tools cron rsyslog)
[[ $fail2ban == no ]] || packages+=(fail2ban)
[[ $security_updates == no ]] || packages+=(unattended-upgrades)
if [[ $upgrade == yes ]]; then DEBIAN_FRONTEND=noninteractive apt-get upgrade -y; fi
DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
if [[ $autoremove == yes ]]; then DEBIAN_FRONTEND=noninteractive apt-get autoremove -y; fi

if [[ $(timedatectl show -p Timezone --value) != Asia/Shanghai ]]; then
  timedatectl set-timezone Asia/Shanghai
fi
modprobe tcp_bbr 2>/dev/null || true
if [[ " $(sysctl -n net.ipv4.tcp_available_congestion_control) " == *' bbr '* ]]; then
  if [[ $(sysctl -n net.core.default_qdisc) != fq ||
        $(sysctl -n net.ipv4.tcp_congestion_control) != bbr ]]; then
    sysctl -w net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr
  fi
  printf '%s\n' 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' \
    | write_managed_config /etc/sysctl.d/99-vps-init-bbr.conf 644
  [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]] || die 'BBR 验证失败。'
else
  printf '%s\n' '当前内核未提供 BBR，本次跳过。' >&2
fi

install -d -m 755 /etc/systemd/journald.conf.d /etc/systemd/system/cron.service.d
system_path=/var/log
runtime_path=/run
[[ ! -d /var/log/journal ]] || system_path=/var/log/journal
[[ ! -d /run/log/journal ]] || runtime_path=/run/log/journal
system_max=$(journal_limit "$system_max" "$system_path" 1 1024)
runtime_max=$(journal_limit "$runtime_max" "$runtime_path" 5 128)
printf 'journald 上限：持久 %s，运行时 %s\n' "$system_max" "$runtime_max"
write_managed_config /etc/systemd/journald.conf.d/zz-vps-init.conf 644 <<JOURNAL
[Journal]
SystemMaxUse=$system_max
RuntimeMaxUse=$runtime_max
ForwardToSyslog=no
JOURNAL
journal_changed=$config_changed
journal_effective=$(systemd-analyze cat-config systemd/journald.conf | awk -F= '
  /^[[:space:]]*(SystemMaxUse|RuntimeMaxUse|ForwardToSyslog)[[:space:]]*=/ {
    key=$1; value=$2; gsub(/[[:space:]]/, "", key); gsub(/[[:space:]]/, "", value); current[key]=value
  }
  END { print current["SystemMaxUse"], current["RuntimeMaxUse"], current["ForwardToSyslog"] }
')
[[ $journal_effective == "$system_max $runtime_max no" ]] ||
  die "journald 设置被其他配置覆盖，当前生效值：$journal_effective"
write_managed_config /etc/systemd/system/cron.service.d/90-vps-init.conf 644 <<'CRON'
[Service]
Environment=EXTRA_OPTS=
CRON
cron_changed=$config_changed
cron_conf=/etc/rsyslog.d/30-vps-init-cron.conf
if grep -Eq 'imjournal' /etc/rsyslog.conf ||
   grep -El '^[[:space:]]*(module\(load="imjournal"|\$ModLoad[[:space:]]+imjournal)' \
     /etc/rsyslog.d/*.conf 2>/dev/null | grep -Fvx "$cron_conf" | grep -q .; then
  write_managed_config "$cron_conf" 644 <<< 'cron.*    /var/log/cron.log'
else
  write_managed_config "$cron_conf" 644 <<'SYSLOG'
module(load="imjournal" StateFile="vps-init-cron-journal.state" IgnorePreviousMessages="on")
if ($syslogfacility-text == "cron") then {
  action(type="omfile" file="/var/log/cron.log" fileCreateMode="0640")
}
SYSLOG
fi
rsyslog_changed=$config_changed
if [[ $rsyslog_changed == yes ]] && ! rsyslogd -N1; then
  mv -- "$cron_conf" "$cron_conf.disabled"
  die 'rsyslog 校验失败。已停用本次 cron 日志配置。'
fi
if [[ $cron_changed == yes ]]; then systemctl daemon-reload; fi
if [[ $journal_changed == yes ]]; then systemctl restart systemd-journald.service; fi
if [[ $rsyslog_changed == yes || $journal_changed == yes ]]; then
  systemctl restart rsyslog.service
else
  systemctl start rsyslog.service
fi
if [[ $cron_changed == yes ]]; then systemctl restart cron.service
else systemctl start cron.service
fi
if [[ $security_updates == yes ]]; then
  write_managed_config /etc/apt/apt.conf.d/52-vps-init-security 644 <<'APT'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
fi
if [[ $fail2ban == yes ]]; then
  write_managed_config /etc/fail2ban/jail.d/99-vps-init-sshd.local 644 <<JAIL
[sshd]
enabled = true
backend = systemd
port = $port
JAIL
  if [[ $config_changed == yes ]]; then fail2ban-client -t; fi
  systemctl enable --now fail2ban.service
  if [[ $config_changed == yes ]]; then systemctl reload-or-restart fail2ban.service; fi
fi

if [[ $swap_action != keep ]]; then
  requested_swapfile=$swapfile
  requested_swap_action=$swap_action
  select_swap
  [[ $swapfile == "$requested_swapfile" && $swap_action == "$requested_swap_action" ]] ||
    die 'Swap 布局在初始化期间发生变化，请重新检查。'
  change_swap
fi

ensure_sshd_runtime
"$sshd" -t
current_ports=$("$sshd" -T | awk '$1=="port" {print $2}' | sort -nu)
current_rules=$(ufw show added)
if [[ $current_ports == "$port" ]] && check_listener "$port" &&
   root_policy_matches "$root_login" &&
   ufw status | grep -Fxq 'Status: active' &&
   grep -Fxq IPV6=yes /etc/default/ufw &&
   grep -Eq "^ufw allow $port/tcp([[:space:]]|$)" <<< "$current_rules"; then
  for entry in "${extra_rules[@]}"; do ufw allow "$entry"; done
  systemctl enable ufw.service
  printf 'SSH 端口 %s、root 登录策略和 UFW 已生效，无需重新确认。\n' "$port"
  ufw status verbose
  if [[ -r /proc/mdstat ]]; then cat /proc/mdstat; fi
  exit 0
fi

install -d -m 700 "$state" "$state/original"
transition_armed=no
trap 'if [[ $transition_armed == no ]]; then rm -rf -- "$state"; fi' EXIT
install -m 700 -- "$0" "$state/runner.sh"
printf '%s\n' "$mode" > "$state/mode"
printf '%s\n' "$port" > "$state/port"
printf '%s\n' "$root_login" > "$state/root-login"
printf '%s\n' "${old_ports[@]}" > "$state/old-ports"
printf '%s\n' "${SSH_CONNECTION:-}" > "$state/session"
: > "$state/files"
: > "$state/transient-rules"
if ufw status | grep -Fxq 'Status: active'; then
  echo yes > "$state/ufw-active"
else
  echo no > "$state/ufw-active"
fi
if systemctl is-enabled --quiet ufw.service; then
  echo yes > "$state/ufw-enabled"
else
  echo no > "$state/ufw-enabled"
fi
mkdir -p /etc/ssh/sshd_config.d
[[ $mode != socket ]] || mkdir -p /etc/systemd/system/ssh.socket.d
backup_path "$managed"
[[ $root_login == keep ]] || backup_path "$main_config"
[[ $mode != socket ]] || backup_path "$socket_conf"
for path in /etc/default/ufw /etc/ufw/ufw.conf /etc/ufw/user.rules /etc/ufw/user6.rules; do
  backup_path "$path"
done
files=(/etc/ssh/sshd_config)
shopt -s nullglob
files+=(/etc/ssh/sshd_config.d/*.conf)
for path in "${files[@]}"; do
  if [[ $path != "$managed" ]] && grep -qiE '^[[:space:]]*port[[:space:]=]' "$path"; then
    [[ ! -L $path ]] || die "发现 SSH 配置符号链接：$path"
    backup_path "$path"
  fi
done

systemd-run --quiet --collect --unit="$timer" --on-active=10min --timer-property=AccuracySec=1s \
  /bin/bash "$state/runner.sh" --rollback
transition_armed=yes
trap 'rc=$?; printf "SSH 切换失败。自动回滚已安排，也可以在控制台执行：bash %s/runner.sh --rollback\n" "$state" >&2; exit "$rc"' ERR

for path in "${files[@]}"; do
  if [[ $path != "$managed" ]] && grep -Fxq "$path" "$state/files" &&
     grep -qiE '^[[:space:]]*port[[:space:]=]' "$path"; then
    sed -i -E 's/^([[:space:]]*port[[:space:]=].*)$/# vps-init: \1/I' "$path"
  fi
done
configure_root_policy "$root_login"
mapfile -t staged_ports < <(printf '%s\n' "${old_ports[@]}" "$port" | sort -nu)
write_ports "${staged_ports[@]}"
sed -i -E 's/^[[:space:]]*IPV6=.*/IPV6=yes/' /etc/default/ufw
grep -Fxq IPV6=yes /etc/default/ufw || printf '\nIPV6=yes\n' >> /etc/default/ufw
existing_rules=$(ufw show added)
for p in "${staged_ports[@]}"; do
  if ! grep -Eq "^ufw allow $p/tcp([[:space:]]|$)" <<< "$existing_rules"; then
    ufw allow "$p/tcp"
    if [[ $p != "$port" ]] && ! printf '%s\n' "${extra_rules[@]}" | grep -Fxq "$p/tcp"; then
      printf '%s\n' "$p" >> "$state/transient-rules"
    fi
  fi
done
for entry in "${extra_rules[@]}"; do ufw allow "$entry"; done
ufw --force enable
systemctl enable ufw.service
touch "$state/ready"
printf '\n请保留当前 SSH 会话。十分钟内用第二个终端登录新端口 %s。\n' "$port"
printf '新会话中执行：bash %s/runner.sh --confirm\n' "$state"
printf '需要立即回滚时执行：bash %s/runner.sh --rollback\n' "$state"
if [[ -r /proc/mdstat ]]; then cat /proc/mdstat; fi
systemd-run --quiet --collect --unit=vps-init-ssh-apply \
  /bin/bash "$state/runner.sh" --apply-staged
