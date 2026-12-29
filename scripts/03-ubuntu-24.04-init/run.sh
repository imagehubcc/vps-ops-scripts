#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C
umask 077

state=/var/lib/vps-init/ssh-transition
timer=vps-init-ssh-rollback
managed=/etc/ssh/sshd_config.d/00-vps-init.conf
socket_conf=/etc/systemd/system/ssh.socket.d/99-vps-init.conf
main_config=/etc/ssh/sshd_config
root_config=/etc/ssh/vps-init-root.conf
fail2ban_config=/etc/fail2ban/jail.d/99-vps-init-sshd.local
sshd=/usr/sbin/sshd
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
note() { printf '\n%s\n' "$*"; }

ask_yes() {
  local answer suffix='[y/N]'
  [[ $2 != yes ]] || suffix='[Y/n]'
  while true; do
    read -r -p "$1 $suffix " answer || die '交互输入已结束。'
    case ${answer,,} in
      y|yes) return 0 ;;
      n|no) return 1 ;;
      '') [[ $2 == yes ]]; return $? ;;
      *) printf '%s\n' '请输入 y 或 n，也可以回车使用默认值。' ;;
    esac
  done
}

contains_port() {
  local target=$1 candidate
  shift
  for candidate in "$@"; do [[ $candidate != "$target" ]] || return 0; done
  return 1
}

usage() {
  cat <<'HELP'
用法：bash ubuntu-24.04-vps-init.sh [选项]
  无参数时，在交互终端选择 SSH、APT、Fail2ban 和 Swap 操作。
  --ssh-port N                     新 SSH 端口；省略时保留当前端口
  --hostname NAME                  设置主机名，例如 web-01 或 web-01.example.com
  --remove-old-ssh-rules           确认后移除旧 SSH 端口的普通 TCP 放行
  --keep-old-ssh-rules             保留已有的旧端口放行规则
  --allow PORT/tcp|PORT/udp        额外放行端口，可重复
  --swap-gib N                     创建或调整普通 swapfile 到指定 GiB
  --swap-remove                    移除受支持的 swapfile 及其开机挂载
  --swap-keep                      保留当前 Swap，跳过交互选择
  --upgrade                        完整升级当前 Ubuntu 版本的软件包（含内核）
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
if [[ $# -eq 0 && ! -t 0 ]]; then
  die '无参数运行需要交互终端，请先下载脚本，再用 bash 执行脚本文件。'
fi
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
  if [[ -f $state/keep-ports ]]; then
    if grep -Fxq -- "$main_config" "$state/files" && systemctl is-active --quiet ssh.service; then
      systemctl reload ssh.service
    fi
  elif [[ $(<"$state/mode") == socket ]]; then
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
  if grep -Fxq "$fail2ban_config" "$state/files" &&
     systemctl is-active --quiet fail2ban.service; then
    systemctl reload-or-restart fail2ban.service
  fi
  systemctl stop "$timer.timer" >/dev/null 2>&1 || true
  local restored_ports
  restored_ports=$(paste -sd ' ' "$state/old-ports")
  rm -rf -- "$state"
  note "已回滚 SSH 和 UFW，恢复端口 $restored_ports。"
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

check_fwupd_after_upgrade() {
  local pid started journal mismatch
  systemctl is-failed --quiet fwupd.service || return 0
  pid=$(systemctl show --property=ExecMainPID --value fwupd.service) || return 0
  started=$(TZ=UTC systemctl show --property=ExecMainStartTimestamp --value fwupd.service) || return 0
  [[ $pid =~ ^[1-9][0-9]*$ && -n $started ]] || return 0

  # Match only the last daemon process, in case the journal has older failures.
  journal=$(journalctl --boot --since="$started" --no-pager --output=cat \
    _SYSTEMD_UNIT=fwupd.service "_PID=$pid") || return 0
  mismatch=$(grep -m1 -E 'libfwupd version [^[:space:]]+ does not match daemon [^[:space:]]+' <<< "$journal") ||
    return 0

  fwupd_result='fwupd 版本冲突待处理'
  note "检测到 fwupd 版本不匹配。$mismatch"
  if [[ ! -t 0 ]]; then
    note '可在终端运行 sudo apt-get --no-remove install fwupd/noble-updates，然后重启 fwupd.service。'
    return 0
  fi
  if ! ask_yes '是否从 Ubuntu 官方 noble-updates 定向升级 fwupd 并验证服务？' no; then
    note '已跳过 fwupd 修复。'
    return 0
  fi
  if DEBIAN_FRONTEND=noninteractive apt-get -y --no-remove install fwupd/noble-updates &&
     systemctl restart fwupd.service && systemctl is-active --quiet fwupd.service; then
    fwupd_result='已修复 fwupd 版本冲突'
    note 'fwupd 修复成功，服务已运行。'
  else
    printf '%s\n' 'fwupd 修复未通过。可运行 journalctl -u fwupd.service -n 40 --no-pager 查看日志。' >&2
  fi
}

# A login shell started by sudo or su can drop SSH_CONNECTION.
find_ssh_connection() {
  local pid=$PPID connection=${SSH_CONNECTION:-}
  while [[ -z $connection && $pid -gt 1 && -r /proc/$pid/environ ]]; do
    connection=$(awk -v RS='\0' '/^SSH_CONNECTION=/ {sub(/^SSH_CONNECTION=/,""); print; exit}' "/proc/$pid/environ") || break
    pid=$(awk '/^PPid:/ {print $2}' "/proc/$pid/status") || break
  done
  printf '%s' "$connection"
}

root_ssh_settings() {
  local remote local_addr context=user=root
  read -r remote _ local_addr _ <<< "${SSH_CONNECTION:-}"
  if [[ -n $remote ]]; then
    context+=",host=$remote,addr=$remote,laddr=$local_addr"
  fi
  context+=",lport=$1"
  "$sshd" -T -C "$context"
}

password_allowed() {
  grep -Fxq 'permitrootlogin yes' <<< "$1" &&
    grep -Fxq 'passwordauthentication yes' <<< "$1" &&
    grep -Eq '^authenticationmethods (any|([^ ]+ )*password( |$))' <<< "$1"
}

root_policy_matches() {
  local settings target
  [[ $1 != keep ]] || return 0
  for target in "${final_ports[@]}"; do
    settings=$(root_ssh_settings "$target") || return 1
    case $1 in
      password)
        password_allowed "$settings" || return 1
        ;;
      key-only)
        grep -Eq '^permitrootlogin (prohibit-password|without-password)$' <<< "$settings" || return 1
        grep -Fxq 'passwordauthentication no' <<< "$settings" || return 1
        ;;
      *) return 1 ;;
    esac
  done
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

valid_hostname() {
  local label
  local -a labels
  [[ ${#1} -le 64 && $1 =~ ^[a-z0-9.-]+$ && $1 != *. && $1 != *..* ]] || return 1
  [[ $1 != localhost && $1 != localhost.* && ! $1 =~ ^[0-9.]+$ ]] || return 1
  IFS=. read -ra labels <<< "$1"
  for label in "${labels[@]}"; do
    [[ $label =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || return 1
  done
}

set_vps_hostname() (
  local name=$1 short=${1%%.*} backup path
  local cloud_conf=/etc/cloud/cloud.cfg.d/99-vps-init-hostname.cfg
  local -a files=(/etc/hosts /etc/hostname)
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then files+=("$cloud_conf"); fi
  for path in "${files[@]}"; do
    [[ ! -L $path && ( ! -e $path || -f $path ) ]] || die "无法安全修改 $path"
  done
  backup=$(mktemp -d)
  trap 'rm -rf -- "$backup"' EXIT
  for path in "${files[@]}"; do
    if [[ -f $path ]]; then cp -a -- "$path" "$backup/${path##*/}"; fi
  done
  restore_hostname() {
    local failed=no
    for path in "${files[@]}"; do
      if [[ -f $backup/${path##*/} ]]; then
        cp -a -- "$backup/${path##*/}" "$path" || failed=yes
      else
        rm -f -- "$path" || failed=yes
      fi
    done
    hostname "$old_hostname" || failed=yes
    if [[ $failed == yes ]]; then
      printf '主机名回滚未完成，备份保留在 %s\n' "$backup" >&2
    else
      rm -rf -- "$backup"
    fi
  }
  trap 'restore_hostname' EXIT
  awk -v name="$name" -v short="$short" '
    $1 == "127.0.1.1" && /# vps-init-hostname$/ { next }
    { print }
    END {
      printf "127.0.1.1\t%s", name
      if (short != name) printf " %s", short
      print " # vps-init-hostname"
    }' /etc/hosts > "$backup/new-hosts"
  cat "$backup/new-hosts" > /etc/hosts
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    printf 'preserve_hostname: true\nhostname: "%s"\nfqdn: "%s"\n' "$short" "$name" |
      write_managed_config "$cloud_conf" 644
  fi
  hostnamectl --static --transient set-hostname "$name"
  [[ $(hostname) == "$name" && $(hostnamectl --static) == "$name" ]] ||
    die '主机名验证失败，正在恢复原配置。'
  getent hosts "$name" >/dev/null || die '主机名解析失败，正在恢复原配置。'
  trap 'rm -rf -- "$backup"' EXIT
  note "主机名已更新为 $name。"
)

configure_fail2ban() {
  local ports attempt
  ports=$(IFS=,; printf '%s' "$*")
  write_managed_config "$fail2ban_config" 644 <<JAIL
[sshd]
enabled = true
backend = systemd
port = $ports
JAIL
  if [[ $config_changed == yes ]]; then fail2ban-client -t; fi
  systemctl is-enabled --quiet fail2ban.service || systemctl --quiet enable fail2ban.service
  if ! systemctl is-active --quiet fail2ban.service; then
    systemctl start fail2ban.service
    fail2ban_result='已启动'
  elif [[ $config_changed == yes ]]; then
    systemctl reload-or-restart fail2ban.service
    fail2ban_result='配置已更新'
  else
    fail2ban_result='配置未变'
  fi
  for attempt in {1..10}; do
    if fail2ban-client status sshd >/dev/null 2>&1; then
      fail2ban_result+="，sshd 防护已运行"
      return 0
    fi
    sleep 1
  done
  die 'Fail2ban 的 sshd 防护未就绪，请检查 fail2ban-client status sshd。'
}

package_versions() {
  local arch
  arch=$(dpkg --print-architecture) || return 1
  dpkg-query -W -f='${db:Status-Status}\t${Package}\t${Architecture}\t${Version}\n' |
    awk -F '\t' -v native="$arch" '$1 == "installed" {
      name = $2
      if ($3 != native && $3 != "all") name = name ":" $3
      print name, $4
    }'
}

summarize_packages() {
  local pkg version
  local -A before=() after=()
  local added=0 updated=0 removed=0
  while read -r pkg version; do
    [[ -z $pkg ]] || before[$pkg]=$version
  done <<< "$packages_before"
  while read -r pkg version; do
    [[ -n $pkg ]] || continue
    after[$pkg]=$version
    if [[ -z ${before[$pkg]:-} ]]; then
      added=$((added + 1))
    elif [[ ${before[$pkg]} != "$version" ]]; then
      updated=$((updated + 1))
    fi
  done <<< "$packages_after"
  for pkg in "${!before[@]}"; do
    if [[ -z ${after[$pkg]:-} ]]; then removed=$((removed + 1)); fi
  done
  package_totals="新装 $added，更新 $updated，移除 $removed（含依赖）"
  new_tools=()
  updated_tools=()
  existing_tools=()
  for pkg in "${packages[@]}"; do
    [[ -n ${after[$pkg]:-} ]] || die "软件包未安装完成：$pkg"
    if [[ -z ${before[$pkg]:-} ]]; then
      new_tools+=("$pkg")
    elif [[ ${before[$pkg]} != "${after[$pkg]}" ]]; then
      updated_tools+=("$pkg")
    else
      existing_tools+=("$pkg")
    fi
  done
}

print_package_list() {
  local label=$1 line
  shift
  (( $# )) || return 0
  while IFS= read -r line; do
    printf '  %s  %s\n' "$label" "$line"
    label='        '
  done < <(printf '%s\n' "$*" | fmt -w 62)
}

print_init_summary() {
  local apt_result='已刷新索引'
  local firewall='UFW 已启用'
  [[ $upgrade == no ]] || apt_result+='，已执行完整升级'
  [[ $autoremove == no ]] || apt_result+='，已执行依赖清理'
  if [[ $ports_changed == yes ]]; then
    note '初始化进度'
  else
    note '初始化完成'
  fi
  printf '%s\n' '────────────────────────────────────────────────────────'
  printf '  软件管理  %s\n' "$apt_result"
  printf '  包变更    %s\n' "$package_totals"
  print_package_list '新装工具' "${new_tools[@]}"
  print_package_list '更新工具' "${updated_tools[@]}"
  print_package_list '已有工具' "${existing_tools[@]}"
  if [[ $security_updates == yes ]]; then printf '  安全更新  已启用自动更新\n'; fi
  if (( ${#installed_persistent[@]} )); then
    printf '  已卸载    %s\n' "${installed_persistent[*]}"
  fi
  if [[ -n ${fwupd_result:-} ]]; then printf '  固件服务  %s\n' "$fwupd_result"; fi
  printf '\n  时区      %s\n' "$timezone_result"
  printf '  网络      %s\n' "$bbr_result"
  printf '  日志      journald 磁盘上限 %s，运行时上限 %s\n' "$system_max" "$runtime_max"
  printf '  Cron      /var/log/cron.log\n'
  printf '  Swap      %s\n' "$swap_result"
  if [[ $password_action == set ]]; then printf '  root      密码已更新\n'; fi
  if [[ $root_login != keep ]]; then
    if [[ $root_login == password ]]; then
      printf '  root      SSH 允许密码登录\n'
    else
      printf '  root      SSH 仅允许密钥登录\n'
    fi
  fi
  if (( ${#extra_rules[@]} )); then firewall+="，额外放行 ${extra_rules[*]}"; fi
  printf '\n  防火墙    %s\n' "$firewall"
  if [[ $ports_changed == yes ]]; then
    printf '  SSH       %s → %s（待确认）\n' "${old_ports[*]}" "$port"
    if [[ $fail2ban == yes ]]; then printf '  Fail2ban  确认后配置 SSH 防护\n'; fi
  else
    printf '  SSH       端口 %s\n' "${final_ports[*]}"
    if [[ $fail2ban == yes ]]; then printf '  Fail2ban  %s\n' "$fail2ban_result"; fi
  fi
  if [[ -n $new_hostname && $new_hostname != "$old_hostname" ]]; then
    printf '  主机名    %s → %s\n' "$old_hostname" "$new_hostname"
  fi
  if [[ -f /run/reboot-required ]]; then
    if [[ $ports_changed == yes ]]; then
      printf '  待办      确认 SSH 切换后重启系统\n'
    else
      printf '  待办      系统需要重启\n'
    fi
  fi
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
  # Include the root-only Match before provider Match blocks. The separate
  # file keeps subsequent global directives in sshd_config in global scope.
  {
    printf '%s\n' 'Match User root'
    if [[ $policy == password ]]; then
      printf '%s\n' '    PermitRootLogin yes' '    PasswordAuthentication yes' '    AuthenticationMethods any'
    else
      printf '%s\n' '    PermitRootLogin prohibit-password' '    PasswordAuthentication no'
    fi
  } | write_managed_config "$root_config" 600
  {
    printf '%s\n' '# BEGIN VPS-INIT ROOT' "Include $root_config" '# END VPS-INIT ROOT'
    sed '/^# BEGIN VPS-INIT ROOT$/,/^# END VPS-INIT ROOT$/d' "$main_config"
  } > "$temp"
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
  if [[ $swap_action == remove ]]; then
    note "已移除 Swap 文件及其开机挂载：$swapfile。"
  else
    note "已启用 ${swap_gib} GiB Swap，开机自动挂载：$swapfile。"
  fi
  swapon --show=NAME,TYPE,SIZE,USED,PRIO
)

SSH_CONNECTION=$(find_ssh_connection)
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
    printf '已提交 SSH 端口 %s 的切换请求。查看结果：journalctl -u vps-init-ssh-finalize -n 15 --no-pager\n' "$port"
    exit
    ;;
  --finalize)
    [[ $# -eq 1 && -f $state/ready && ${INVOCATION_ID:-} ]] || die '未发现待完成的切换。'
    SSH_CONNECTION=$(<"$state/session")
    mapfile -t final_ports < "$state/final-ports"
    write_ports "${final_ports[@]}"
    reload_ssh
    for final_port in "${final_ports[@]}"; do
      wait_for_listener "$final_port" || die "SSH 端口 $final_port 不可用，等待定时恢复。"
    done
    while IFS= read -r old_port; do
      if ! contains_port "$old_port" "${final_ports[@]}" && check_listener "$old_port"; then
        die "旧端口 $old_port 仍在监听，等待定时恢复。"
      fi
    done < "$state/old-ports"
    while IFS= read -r old_port; do
      [[ -n $old_port ]] || continue
      ufw --force delete allow "$old_port/tcp"
      updated_rules=$(ufw show added)
      if grep -Eq "^ufw allow $old_port/tcp([[:space:]]|$)" <<< "$updated_rules"; then
        die "旧端口 $old_port 的 TCP 放行未清理，等待定时恢复。"
      fi
      note "已移除旧 SSH 端口 $old_port/tcp 的 UFW 放行。"
    done < "$state/retire-rules"
    if [[ -f $state/update-fail2ban ]]; then
      configure_fail2ban "${final_ports[@]}"
      note "Fail2ban $fail2ban_result，端口 ${final_ports[*]}。"
    fi
    systemctl stop "$timer.timer"
    rm -rf -- "$state"
    note "SSH 切换完成，当前端口 ${final_ports[*]}。"
    exit
    ;;
esac

interactive_setup=no
if [[ $# -eq 0 ]]; then interactive_setup=yes; fi
port=
new_hostname=
retire_old_rules=auto
swap_gib=
swap_action=ask
swap_result=
fwupd_result=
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
    --hostname)
      [[ $# -ge 2 ]] || die '需要主机名。'
      new_hostname=${2,,}
      valid_hostname "$new_hostname" || die '主机名无效，请使用合法的短主机名或完整域名。'
      shift
      ;;
    --remove-old-ssh-rules) retire_old_rules=yes ;;
    --keep-old-ssh-rules) retire_old_rules=no ;;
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
[[ -z $port ]] || valid_port "$port" || die 'SSH 端口必须为 1–65535。'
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
[[ ! -L $managed && ! -L $socket_conf && ! -L $main_config && ! -L $root_config ]] ||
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
(( ${#old_ports[@]} )) || die '无法识别当前 SSH 端口。'
read -r _ _ _ connection_port <<< "${SSH_CONNECTION:-}"
if [[ -n $connection_port ]] && ! printf '%s\n' "${old_ports[@]}" | grep -Fxq "$connection_port"; then
  die '当前连接端口与 sshd 配置不一致，请先检查 ssh.socket 或 SSH 转发配置。'
fi
for p in "${old_ports[@]}"; do
  check_listener "$p" || die "现有 SSH 端口 $p 与运行时监听不一致。"
done
note "检测到 SSH 当前端口：${old_ports[*]}（$mode 模式）。"
if [[ $interactive_setup == yes ]]; then
  if ask_yes '是否修改 SSH 端口？' yes; then
    read -r -p '输入新 SSH 端口（1–65535）：' port
    valid_port "$port" || die 'SSH 端口必须为 1–65535。'
    retire_old_rules=no
    if ask_yes '确认新端口后，是否移除退役 SSH 端口的普通 UFW TCP 放行？' yes; then
      retire_old_rules=yes
    fi
  fi
  if ask_yes '是否完整升级软件包（含可用的内核更新）？' yes; then upgrade=yes; fi
  if ask_yes '是否清理 APT 标记的无用依赖？' yes; then autoremove=yes; fi
  fail2ban_prompt='是否安装并启用 Fail2ban？'
  if [[ $(dpkg-query -W -f='${db:Status-Status}' fail2ban 2>/dev/null || true) == installed ]]; then
    fail2ban_prompt='已安装 Fail2ban，是否检查并启用 SSH 防护？'
  fi
  if ask_yes "$fail2ban_prompt" yes; then fail2ban=yes; fi
  if ask_yes '是否启用自动安全更新？' yes; then security_updates=yes; fi
  read -r -a extra_rules -p '需要额外放行的端口（例如 80/tcp 443/tcp，回车跳过）：' || extra_rules=()
  for entry in "${extra_rules[@]}"; do
    [[ $entry =~ ^([0-9]+)/(tcp|udp)$ ]] && valid_port "${BASH_REMATCH[1]}" ||
      die "无效的防火墙规则：$entry"
  done
fi
if [[ -z $port ]]; then
  final_ports=("${old_ports[@]}")
  port=${connection_port:-${old_ports[0]}}
else
  final_ports=("$port")
fi
ports_changed=no
if [[ ${old_ports[*]} != "${final_ports[*]}" ]]; then ports_changed=yes; fi
managed_old_ports=()
if [[ -f $managed && ! -L $managed ]]; then
  mapfile -t managed_old_ports < <(awk 'tolower($1)=="port" {print $2}' "$managed")
fi
if ! printf '%s\n' "${old_ports[@]}" | grep -Fxq "$port" && check_listener "$port"; then
  die "目标端口 $port 已被占用。"
fi
if [[ $ports_changed == yes ]] &&
   "$sshd" -T | awk '$1=="listenaddress" && $2 !~ /^(0\.0\.0\.0:|\[::\]:)/ {specific=1} END {exit !specific}'; then
  die '发现为特定地址绑定的 SSH，请先核对 ListenAddress 再迁移。'
fi
if [[ $ports_changed == yes && $mode == socket ]] &&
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
  if [[ $interactive_setup == yes ]] &&
     ask_yes '检测到持久化 iptables。确认规则已迁移，是否备份并卸载其服务？' no; then
    remove_persistent=yes
  else
    die '发现持久化 iptables 规则。确认规则已迁移后，可加 --remove-netfilter-persistent。'
  fi
fi
select_swap
root_status=$(passwd -S root | awk '{print $2}')
case $root_status in
  P) note 'root 已设置密码。' ;;
  L) note 'root 密码已锁定。' ;;
  *) note 'root 没有可用密码。' ;;
esac
current_settings=$(root_ssh_settings "${connection_port:-${old_ports[0]}}")
if password_allowed "$current_settings"; then
  printf '%s\n' 'SSH 配置允许 root 使用密码登录。'
else
  printf '%s\n' 'SSH 配置未允许 root 单独使用密码登录。'
  awk '$1 ~ /^(permitrootlogin|passwordauthentication|authenticationmethods)$/' <<< "$current_settings"
fi
if [[ $root_login == ask ]]; then
  root_login=keep
  if [[ -t 0 ]] && ask_yes '启用 root SSH 密码登录？' yes; then
    root_login=password
  fi
fi
if [[ $root_login == password && $password_action == ask ]]; then
  if [[ $root_status != P ]]; then
    password_action=set
  elif [[ -t 0 ]] && ask_yes 'root 已有密码，是否更换？' yes; then
    password_action=set
  fi
fi
if [[ $password_action == set ]]; then
  [[ -t 0 ]] || die '设置 root 密码需要交互式终端。'
  note '请为 root 设置新密码，连续输入两次。'
  passwd root
  root_status=$(passwd -S root | awk '{print $2}')
  note 'root 密码已更新。'
fi
[[ $root_login != password || $root_status == P ]] || die 'root 没有可用密码。'

packages_before=$(package_versions)
note '正在刷新 APT 软件包索引。'
apt-get -o APT::Update::Error-Mode=any update
note 'APT 软件包索引已刷新。'
if (( ${#installed_persistent[@]} )); then
  install -d -m 700 /var/lib/vps-init
  if [[ -d /etc/iptables ]]; then
    cp -a -- /etc/iptables "/var/lib/vps-init/iptables.$(date +%s)"
  fi
  apt-get remove -y "${installed_persistent[@]}"
  note '旧的 iptables 持久化软件包已卸载。'
fi
packages=(screen ufw vim curl git unzip wget speedtest-cli vnstat net-tools cron rsyslog)
[[ $fail2ban == no ]] || packages+=(fail2ban)
[[ $security_updates == no ]] || packages+=(unattended-upgrades)
if [[ $upgrade == yes ]]; then
  note '正在完整升级当前 Ubuntu 版本的软件包，包括可用的内核更新。'
  upgrade_options=()
  if [[ ! -t 0 ]]; then upgrade_options=(-y --no-remove); fi
  DEBIAN_FRONTEND=noninteractive apt-get "${upgrade_options[@]}" dist-upgrade
  note 'APT 完整升级已结束，请查看上方 APT 输出中仍被保留的软件包。'
else
  note '已跳过软件包升级。'
fi
DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
if [[ $autoremove == yes ]]; then
  DEBIAN_FRONTEND=noninteractive apt-get autoremove -y
  note 'APT 无用依赖清理完成。'
else
  note '已跳过 APT 无用依赖清理。'
fi
if [[ $upgrade == yes ]]; then
  check_fwupd_after_upgrade
fi

packages_after=$(package_versions)
summarize_packages
old_timezone=$(timedatectl show -p Timezone --value)
if [[ $old_timezone != Asia/Shanghai ]]; then
  timedatectl set-timezone Asia/Shanghai
  [[ $(timedatectl show -p Timezone --value) == Asia/Shanghai ]] || die '时区校验失败。'
  timezone_result="${old_timezone:-未设置} → Asia/Shanghai"
else
  timezone_result='Asia/Shanghai（保持原设置）'
fi
note "时区 $timezone_result。"
modprobe tcp_bbr 2>/dev/null || true
if [[ " $(sysctl -n net.ipv4.tcp_available_congestion_control) " == *' bbr '* ]]; then
  if [[ $(sysctl -n net.core.default_qdisc) != fq ||
        $(sysctl -n net.ipv4.tcp_congestion_control) != bbr ]]; then
    sysctl -w net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr
  fi
  printf '%s\n' 'net.core.default_qdisc = fq' 'net.ipv4.tcp_congestion_control = bbr' \
    | write_managed_config /etc/sysctl.d/99-vps-init-bbr.conf 644
  [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]] || die 'BBR 验证失败。'
  bbr_result='BBR 和 fq 已启用'
  note 'BBR 与 fq 已启用，配置已持久化。'
else
  bbr_result='内核不支持 BBR，已跳过'
  printf '%s\n' '当前内核未提供 BBR，本次跳过。' >&2
fi

install -d -m 755 /etc/systemd/journald.conf.d /etc/systemd/system/cron.service.d
system_path=/var/log
runtime_path=/run
[[ ! -d /var/log/journal ]] || system_path=/var/log/journal
[[ ! -d /run/log/journal ]] || runtime_path=/run/log/journal
system_max=$(journal_limit "$system_max" "$system_path" 1 1024)
runtime_max=$(journal_limit "$runtime_max" "$runtime_path" 5 128)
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
note "日志配置已应用。journald 持久上限 $system_max，运行时上限 $runtime_max；Cron 日志写入 /var/log/cron.log。"
if [[ $security_updates == yes ]]; then
  write_managed_config /etc/apt/apt.conf.d/52-vps-init-security 644 <<'APT'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT
  systemctl --quiet enable --now apt-daily.timer apt-daily-upgrade.timer
  note 'APT 自动安全更新已启用。'
fi
if [[ -f $fail2ban_config ]] &&
   ! printf '%s\n' "${final_ports[@]}" | cmp -s - <(printf '%s\n' "${old_ports[@]}"); then
  fail2ban=yes
fi

if [[ $swap_action != keep ]]; then
  requested_swapfile=$swapfile
  requested_swap_action=$swap_action
  select_swap
  [[ $swapfile == "$requested_swapfile" && $swap_action == "$requested_swap_action" ]] ||
    die 'Swap 布局在初始化期间发生变化，请重新检查。'
  if [[ $swap_action == remove ]]; then
    swap_result="已移除 $swapfile 及开机挂载"
  elif [[ -f $swapfile ]]; then
    swap_result="已调整为 $swap_gib GiB（$swapfile）"
  else
    swap_result="已创建 $swap_gib GiB（$swapfile），开机自动挂载"
  fi
  change_swap
else
  swap_result='保留原配置'
  note '已保留当前 Swap 配置。'
fi

old_hostname=$(hostname)
if [[ $interactive_setup == yes ]]; then
  while true; do
    read -r -p "新主机名（当前 $old_hostname，回车保留）：" new_hostname || die '交互输入已结束。'
    new_hostname=${new_hostname,,}
    if [[ -z $new_hostname ]] || valid_hostname "$new_hostname"; then break; fi
    printf '%s\n' '请输入有效的主机名，例如 web-01 或 web-01.example.com，最长 64 个字符。'
  done
fi
if [[ -n $new_hostname && $new_hostname != "$old_hostname" ]]; then
  set_vps_hostname "$new_hostname"
fi

ensure_sshd_runtime
"$sshd" -t
current_ports=$("$sshd" -T | awk '$1=="port" {print $2}' | sort -nu)
expected_ports=$(printf '%s\n' "${final_ports[@]}")
if [[ $ports_changed == no && $current_ports != "$expected_ports" ]]; then
  die '初始化期间检测到 SSH 端口配置变化，请核对后重试。'
fi
current_rules=$(ufw show added)
update_root_policy=no
if ! root_policy_matches "$root_login"; then update_root_policy=yes; fi
all_final_ready=yes
for p in "${final_ports[@]}"; do
  if ! check_listener "$p" || ! grep -Eq "^ufw allow $p/tcp([[:space:]]|$)" <<< "$current_rules"; then
    all_final_ready=no
  fi
done
if [[ $ports_changed == no && $all_final_ready == yes && $update_root_policy == no ]] &&
   ufw status | grep -Fxq 'Status: active' &&
   grep -Fxq IPV6=yes /etc/default/ufw; then
  for entry in "${extra_rules[@]}"; do ufw allow "$entry"; done
  systemctl is-enabled --quiet ufw.service || systemctl --quiet enable ufw.service
  if [[ $fail2ban == yes ]]; then configure_fail2ban "${final_ports[@]}"; fi
  print_init_summary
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
printf '%s\n' "${final_ports[@]}" > "$state/final-ports"
printf '%s\n' "${SSH_CONNECTION:-}" > "$state/session"
: > "$state/files"
: > "$state/retire-rules"
if [[ $ports_changed == no ]]; then touch "$state/keep-ports"; fi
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
if [[ $fail2ban == yes ]]; then
  backup_path "$fail2ban_config"
  touch "$state/update-fail2ban"
fi
if [[ $update_root_policy == yes ]]; then
  backup_path "$main_config"
  backup_path "$root_config"
fi
for path in /etc/default/ufw /etc/ufw/ufw.conf /etc/ufw/user.rules /etc/ufw/user6.rules; do
  backup_path "$path"
done
if [[ $ports_changed == yes ]]; then
  mkdir -p /etc/ssh/sshd_config.d
  [[ $mode != socket ]] || mkdir -p /etc/systemd/system/ssh.socket.d
  backup_path "$managed"
  [[ $mode != socket ]] || backup_path "$socket_conf"
  files=("$main_config")
  shopt -s nullglob
  files+=(/etc/ssh/sshd_config.d/*.conf)
  for path in "${files[@]}"; do
    if [[ $path != "$managed" ]] && grep -qiE '^[[:space:]]*port[[:space:]=]' "$path"; then
      [[ ! -L $path ]] || die "发现 SSH 配置符号链接：$path"
      backup_path "$path"
    fi
  done
fi

systemd-run --quiet --collect --unit="$timer" --on-active=10min --timer-property=AccuracySec=1s \
  /bin/bash "$state/runner.sh" --rollback
transition_armed=yes
trap 'rc=$?; printf "SSH 切换失败。自动回滚已安排，也可以在控制台执行：bash %s/runner.sh --rollback\n" "$state" >&2; exit "$rc"' ERR

if [[ $update_root_policy == yes ]]; then configure_root_policy "$root_login"; fi
staged_ports=("${final_ports[@]}")
if [[ $ports_changed == yes ]]; then
  for path in "${files[@]}"; do
    if [[ $path != "$managed" ]] && grep -Fxq "$path" "$state/files" &&
       grep -qiE '^[[:space:]]*port[[:space:]=]' "$path"; then
      sed -i -E 's/^([[:space:]]*port[[:space:]=].*)$/# vps-init: \1/I' "$path"
    fi
  done
  mapfile -t staged_ports < <(printf '%s\n' "${old_ports[@]}" "${final_ports[@]}" | sort -nu)
  write_ports "${staged_ports[@]}"
fi
sed -i -E 's/^[[:space:]]*IPV6=.*/IPV6=yes/' /etc/default/ufw
grep -Fxq IPV6=yes /etc/default/ufw || printf '\nIPV6=yes\n' >> /etc/default/ufw
existing_rules=$(ufw show added)
for p in "${staged_ports[@]}"; do
  known_rule=no
  if grep -Eq "^ufw allow $p/tcp([[:space:]]|$)" <<< "$existing_rules"; then
    known_rule=yes
  fi
  if [[ $ports_changed == no || $known_rule == no ]]; then ufw allow "$p/tcp"; fi
  if ! contains_port "$p" "${final_ports[@]}" &&
     ! printf '%s\n' "${extra_rules[@]}" | grep -Fxq "$p/tcp" &&
     { [[ $known_rule == no || $retire_old_rules == yes ]] ||
       { [[ $retire_old_rules == auto ]] && contains_port "$p" "${managed_old_ports[@]}"; }; }; then
    printf '%s\n' "$p" >> "$state/retire-rules"
  fi
done
for entry in "${extra_rules[@]}"; do ufw allow "$entry"; done
ufw --force enable
systemctl is-enabled --quiet ufw.service || systemctl --quiet enable ufw.service
if [[ $ports_changed == no ]]; then
  reload_ssh
  root_policy_matches "$root_login" || die '现有 SSH 规则覆盖了所选的 root 登录策略。'
  for p in "${final_ports[@]}"; do
    wait_for_listener "$p" || die "原 SSH 端口 $p 不可用，等待定时恢复。"
  done
  ufw status | grep -Fxq 'Status: active' || die 'UFW 未启用，等待定时恢复。'
  if [[ $fail2ban == yes ]]; then configure_fail2ban "${final_ports[@]}"; fi
  systemctl stop "$timer.timer"
  rm -rf -- "$state"
  print_init_summary
  exit 0
fi
touch "$state/ready"
print_init_summary
printf '\n请保留当前 SSH 会话。十分钟内用第二个终端登录新端口 %s。\n' "$port"
printf '新会话中执行：bash %s/runner.sh --confirm\n' "$state"
printf '需要立即回滚时执行：bash %s/runner.sh --rollback\n' "$state"
systemd-run --quiet --collect --unit=vps-init-ssh-apply \
  /bin/bash "$state/runner.sh" --apply-staged
