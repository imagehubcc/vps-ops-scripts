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
  --swap-gib N                     无现有 swap 时创建指定 GiB 的 swapfile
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

reload_ssh() {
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
  mv -T -- "$state" "${state}.$(date +%s).rolled-back"
  printf '%s\n' '已恢复原有 SSH 和 UFW 配置。'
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
  "$sshd" -t
  local expected effective root_settings
  expected=$(printf '%s\n' "$@" | sort -nu)
  effective=$("$sshd" -T | awk '$1=="port" {print $2}' | sort -nu)
  [[ $expected == "$effective" ]] || die '现有 Include 配置仍声明了其他 SSH 端口。'
  root_settings=$("$sshd" -T -C user=root,host=localhost,addr=127.0.0.1)
  case $(<"$state/root-login") in
    password)
      grep -Fxq 'permitrootlogin yes' <<< "$root_settings" &&
        grep -Fxq 'passwordauthentication yes' <<< "$root_settings" ||
        die '现有 SSH 规则覆盖了 root 密码登录设置。'
      ;;
    key-only)
      grep -Eq '^permitrootlogin (prohibit-password|without-password)$' <<< "$root_settings" &&
        grep -Fxq 'passwordauthentication no' <<< "$root_settings" ||
        die '现有 SSH 规则覆盖了 root 仅密钥登录设置。'
      ;;
  esac
}

configure_root_policy() {
  local policy=$1 temp
  [[ $policy != keep ]] || return 0
  temp=$(mktemp)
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
  rm -f -- "$temp"
}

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
    mv -T -- "$state" "${state}.$(date +%s).confirmed"
    printf 'SSH 切换已确认，当前监听端口 %s。\n' "$port"
    ufw status verbose
    exit
    ;;
esac

port=827
swap_gib=0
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
    --swap-gib) [[ $# -ge 2 ]] || die '需要 GiB 数。'; swap_gib=$2; shift ;;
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
[[ $swap_gib =~ ^(0|[1-9][0-9]?)$ ]] || die 'Swap 大小必须为 0–99 GiB。'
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
DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
if [[ $upgrade == yes ]]; then DEBIAN_FRONTEND=noninteractive apt-get upgrade -y; fi
if [[ $autoremove == yes ]]; then apt-get autoremove -y; fi

timedatectl set-timezone Asia/Shanghai
modprobe tcp_bbr 2>/dev/null || true
if [[ " $(sysctl -n net.ipv4.tcp_available_congestion_control) " == *' bbr '* ]]; then
  sysctl -w net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr
  printf '%s\n' 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' \
    > /etc/sysctl.d/99-vps-init-bbr.conf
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
cat > /etc/systemd/journald.conf.d/zz-vps-init.conf <<JOURNAL
[Journal]
SystemMaxUse=$system_max
RuntimeMaxUse=$runtime_max
ForwardToSyslog=no
JOURNAL
journal_effective=$(systemd-analyze cat-config systemd/journald.conf | awk -F= '
  /^[[:space:]]*(SystemMaxUse|RuntimeMaxUse|ForwardToSyslog)[[:space:]]*=/ {
    key=$1; value=$2; gsub(/[[:space:]]/, "", key); gsub(/[[:space:]]/, "", value); current[key]=value
  }
  END { print current["SystemMaxUse"], current["RuntimeMaxUse"], current["ForwardToSyslog"] }
')
[[ $journal_effective == "$system_max $runtime_max no" ]] ||
  die "journald 设置被其他配置覆盖，当前生效值：$journal_effective"
printf '%s\n' '[Service]' 'Environment=EXTRA_OPTS=' \
  > /etc/systemd/system/cron.service.d/90-vps-init.conf
cron_conf=/etc/rsyslog.d/30-vps-init-cron.conf
if grep -Eq 'imjournal' /etc/rsyslog.conf ||
   grep -El '^[[:space:]]*(module\(load="imjournal"|\$ModLoad[[:space:]]+imjournal)' \
     /etc/rsyslog.d/*.conf 2>/dev/null | grep -Fvx "$cron_conf" | grep -q .; then
  printf '%s\n' 'cron.*    /var/log/cron.log' > "$cron_conf"
else
  cat > "$cron_conf" <<'SYSLOG'
module(load="imjournal" StateFile="vps-init-cron-journal.state" IgnorePreviousMessages="on")
if ($syslogfacility-text == "cron") then {
  action(type="omfile" file="/var/log/cron.log" fileCreateMode="0640")
}
SYSLOG
fi
if ! rsyslogd -N1; then
  mv -- "$cron_conf" "$cron_conf.disabled"
  die 'rsyslog 校验失败。已停用本次 cron 日志配置。'
fi
systemctl daemon-reload
systemctl restart systemd-journald.service rsyslog.service cron.service
if [[ $security_updates == yes ]]; then
  cat > /etc/apt/apt.conf.d/52-vps-init-security <<'APT'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT
  systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
fi
if [[ $fail2ban == yes ]]; then
  cat > /etc/fail2ban/jail.d/99-vps-init-sshd.local <<JAIL
[sshd]
enabled = true
backend = systemd
port = $port
JAIL
  fail2ban-client -t
  systemctl enable fail2ban.service
  systemctl restart fail2ban.service
fi

if (( swap_gib > 0 )); then
  if [[ -n $(swapon --show=NAME --noheadings) ]]; then
    printf '%s\n' '已有活动 swap，跳过创建。'
  else
    swapfile=/var/swap
    [[ ! -e $swapfile && ! -L $swapfile ]] || die "已有 $swapfile，请检查后重试。"
    case $(findmnt -n -o FSTYPE -T /var) in ext4|xfs) ;; *) die '自动创建 swapfile 仅支持 ext4 或 XFS。' ;; esac
    available=$(df -Pm /var | awk 'NR==2 {print $4}')
    (( available >= swap_gib*1024 + 256 )) || die 'Swap 所需磁盘空间不足。'
    swap_tmp=$(mktemp /var/.vps-init-swap.XXXXXXXX)
    if ! dd if=/dev/zero of="$swap_tmp" bs=1M count="$((swap_gib*1024))" status=progress ||
       ! mkswap "$swap_tmp"; then
      rm -f -- "$swap_tmp"
      die 'Swap 文件创建失败。'
    fi
    mv -T -- "$swap_tmp" "$swapfile"
    if ! swapon "$swapfile"; then
      rm -f -- "$swapfile"
      die 'Swap 启用失败。'
    fi
    if ! grep -Eq '^/var/swap[[:space:]]' /etc/fstab &&
       ! printf '%s\n' '/var/swap none swap sw 0 0' >> /etc/fstab; then
      if swapoff "$swapfile"; then rm -f -- "$swapfile"; fi
      die '保存 Swap 开机挂载失败。'
    fi
  fi
fi

install -d -m 700 "$state" "$state/original"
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

systemd-run --quiet --unit="$timer" --on-active=10min --timer-property=AccuracySec=1s \
  /bin/bash "$state/runner.sh" --rollback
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
