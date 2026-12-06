#!/usr/bin/env bash
set -euo pipefail
runner=()
if (( EUID != 0 )) && [[ ${1:-} != --check ]]; then
  runner=(sudo)
fi
"${runner[@]}" /usr/bin/python3 - "$@" <<'PY'
import argparse
import copy
import fnmatch
import ipaddress
import json
import os
import shlex
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

DNS = ["2606:4700:4700::1111", "2606:4700:4700::1001"]
NETPLAN = Path("/etc/netplan")
CLOUD = Path("/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg")


def run(*args, capture=False, timeout=None):
    return subprocess.run(
        list(map(str, args)), check=True, text=True,
        stdout=subprocess.PIPE if capture else None, timeout=timeout,
    ).stdout


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def resolved_dns(link=None):
    args = ("resolvectl", "dns", link) if link else ("resolvectl", "dns")
    return [word for line in run(*args, capture=True).splitlines()
            for word in line.partition(":")[2].split()]


def ipv4(address):
    try:
        return ipaddress.ip_address(address).version == 4
    except ValueError:
        return False


def verify_dns(iface, hosts, resolv):
    stub_path = Path("/run/systemd/resolve/stub-resolv.conf")
    uses_stub = resolv.resolve() == stub_path
    stub_addresses = {"nameserver 127.0.0.53", "nameserver 127.0.0.54"}
    restarted = False
    for attempt in range(1, 7):
        try:
            if uses_stub and not stub_addresses.intersection(resolv.read_text().splitlines()):
                raise RuntimeError("系统 DNS stub 尚未恢复。")
            if set(resolved_dns(iface)) != set(DNS):
                raise RuntimeError("出口网卡的运行时 DNS 与预期不符。")
            answers = {
                host: run("getent", "ahostsv6", host, capture=True, timeout=5).splitlines()[0]
                for host in hosts
            }
        except (OSError, RuntimeError, IndexError, subprocess.CalledProcessError,
                subprocess.TimeoutExpired) as error:
            print(f"DNS 验证第 {attempt} 次未通过：{error}", flush=True)
            if uses_stub and not restarted:
                print("重启 systemd-resolved，等待网卡和解析服务恢复。", flush=True)
                run("systemctl", "restart", "systemd-resolved", timeout=20)
                restarted = True
            if attempt < 6:
                time.sleep(2)
            continue
        for host, answer in answers.items():
            print(host, answer, flush=True)
        return
    run("resolvectl", "dns")
    run("ip", "-6", "addr", "show", "dev", iface)
    raise SystemExit("DNS 在验证时限内未恢复。")


def write_atomic(path, data):
    fd, name = tempfile.mkstemp(prefix=".ipv6-dns-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
        os.replace(name, path)
    finally:
        Path(name).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description="检查 IPv6 网络与 APT，按需修复 Netplan DNS。")
    parser.add_argument("--check", action="store_true", help="只检测，跳过配置变更和 APT 更新")
    args = parser.parse_args()
    for command in ("ip", "curl", "apt"):
        require(shutil.which(command), f"缺少命令：{command}")
    distro = next(
        (line[3:].strip().strip('"') for line in Path("/etc/os-release").read_text().splitlines()
         if line.startswith("ID=")), "",
    )
    apt_hosts = {
        "ubuntu": ("archive.ubuntu.com", "security.ubuntu.com"),
        "debian": ("deb.debian.org", "security.debian.org"),
    }.get(distro)
    require(apt_hosts is not None, "目前支持 Ubuntu 和 Debian。")
    v4_routes = json.loads(run("ip", "-j", "-4", "route", "show", "default", capture=True))
    v6_routes = json.loads(run("ip", "-j", "-6", "route", "show", "default", capture=True))
    links = {route["dev"] for route in v6_routes if route.get("dev")}
    print("IPv4 默认出口：" + (", ".join(route.get("dev", "?") for route in v4_routes)
                               if v4_routes else "无"), flush=True)
    print("IPv6 默认出口：" + (", ".join(sorted(links)) if links else "无"), flush=True)
    if shutil.which("resolvectl") and subprocess.run(
        ["systemctl", "is-active", "--quiet", "systemd-resolved"]
    ).returncode == 0:
        run("resolvectl", "dns")
    require(links, "未检测到 IPv6 默认路由。请先检查 VPS 的 IPv6 地址和网关。")
    failed_hosts = []
    for host in apt_hosts:
        try:
            peer = run("curl", "-6", "-sSI", "--noproxy", "*", "--connect-timeout", "4",
                       "--max-time", "8", "-o", "/dev/null", "-w", "%{remote_ip}",
                       f"https://{host}/", capture=True)
            print(f"{host} IPv6 可达：{peer}", flush=True)
        except subprocess.CalledProcessError:
            failed_hosts.append(host)
            print(f"{host} IPv6 探测失败。", flush=True)
    if not failed_hosts:
        if not args.check:
            run("apt", "-o", "APT::Update::Error-Mode=any", "update")
        print("IPv6 网络检测通过。", flush=True)
        return
    require(not args.check, "IPv6 探测未通过。")

    import fcntl
    lock = open("/run/netplan-ipv6-dns.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise SystemExit("已有另一个网络修复进程在运行。")
    require(shutil.which("netplan") and shutil.which("resolvectl"),
            "自动修复需要 Netplan 和 systemd-resolved。")
    run("systemctl", "is-active", "--quiet", "systemd-resolved")
    try:
        import yaml
    except ModuleNotFoundError:
        raise SystemExit("自动修复需要 python3-yaml。")
    v4_addresses = json.loads(run("ip", "-j", "-4", "addr", "show", "scope", "global", capture=True))
    require(len(links) == 1 and not v4_routes and not any(
        link.get("addr_info") for link in v4_addresses
    ), "需要一个 IPv6 默认出口，且没有非本地 IPv4 地址或 IPv4 默认路由。")
    iface = links.pop()
    mac = Path(f"/sys/class/net/{iface}/address").read_text().strip().lower()

    before = yaml.safe_load(run("netplan", "get", capture=True))
    candidates = []
    for kind in ("ethernets", "bonds", "bridges", "vlans"):
        for key, definition in before["network"].get(kind, {}).items():
            match = definition.get("match", {})
            if definition.get("set-name"):
                matches = definition["set-name"] == iface
            elif match:
                matches = (
                    bool(match.get("name") or match.get("macaddress"))
                    and fnmatch.fnmatchcase(iface, match.get("name", "*"))
                    and match.get("macaddress", mac).lower() == mac
                )
            else:
                matches = key == iface
            if matches:
                candidates.append((kind, key, definition))
    require(len(candidates) == 1, f"无法唯一识别 {iface} 对应的 Netplan 定义。")
    kind, key, definition = candidates[0]
    current = definition.get("nameservers", {}).get("addresses", [])
    live = resolved_dns()
    resolv = Path("/etc/resolv.conf")
    local_stubs = {"127.0.0.53", "127.0.0.54"}
    listed = [parts[1] for line in resolv.read_text().splitlines()
              if len(parts := line.split()) >= 2 and parts[0] == "nameserver"
              and parts[1] not in local_stubs]
    require(current and all(map(ipv4, current + live + listed)),
            "需要目标网卡已有静态 Netplan DNS，且现有上游 DNS 全部是 IPv4。")

    effective = {}
    for directory in (Path("/lib/netplan"), NETPLAN, Path("/run/netplan")):
        for path in directory.glob("*.yaml"):
            effective[path.name] = path

    sources = []
    for path in sorted(effective.values(), key=lambda item: item.name):
        raw = path.read_text()
        document = yaml.safe_load(raw) or {}
        entry = document.get("network", {}).get(kind, {}).get(key, {})
        nameservers = entry.get("nameservers", {})
        if nameservers.get("addresses"):
            require(path.parent != Path("/run/netplan"),
                    f"DNS 来自运行时生成的配置，需修改其生成源：{path}")
            sources.append((path, raw, document, entry))
    require(sources, f"找不到 {iface} 的静态 DNS 来源文件。")

    changes = {}
    cloud_generated = False
    for index, (path, raw, document, entry) in enumerate(sources):
        if index == 0:
            entry["nameservers"]["addresses"] = DNS
        else:
            del entry["nameservers"]["addresses"]
            if not entry["nameservers"]:
                del entry["nameservers"]
        header = []
        for line in raw.splitlines(keepends=True):
            if line.strip() and not line.lstrip().startswith("#"):
                break
            header.append(line)
        cloud_generated |= path.name == "50-cloud-init.yaml" or any(
            "generated from information provided by the datasource" in line for line in header
        )
        changes[NETPLAN / path.name] = (
            "".join(header) + yaml.safe_dump(document, sort_keys=False)
        ).encode()
        print(f"DNS 来源：{path}  →  {NETPLAN / path.name}", flush=True)

    if cloud_generated:
        if os.path.lexists(CLOUD):
            cloud = yaml.safe_load(CLOUD.read_text()) or {}
            require(cloud.get("network", {}).get("config") == "disabled",
                    f"已有 cloud-init 配置，请检查：{CLOUD}")
        else:
            changes[CLOUD] = b"network: {config: disabled}\n"

    expected = copy.deepcopy(before)
    expected["network"][kind][key]["nameservers"]["addresses"] = DNS
    with tempfile.TemporaryDirectory(prefix="netplan-dns-check-") as stage:
        root = Path(stage)
        for path in effective.values():
            dest = root / path.relative_to("/")
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, dest)
            dest.chmod(0o600)
        for path, data in changes.items():
            if path.parent == NETPLAN:
                dest = root / path.relative_to("/")
                dest.parent.mkdir(parents=True, exist_ok=True)
                write_atomic(dest, data)
        staged = yaml.safe_load(run("netplan", "get", "--root-dir", root, capture=True))
        require(staged == expected, "暂存配置合并后与预期不符，已停止。")
        run("netplan", "generate", "--root-dir", root)

    backup = Path(tempfile.mkdtemp(prefix="netplan-ipv6-dns-backup.", dir="/root"))
    rollback = ["set -e"]
    for index, path in enumerate(changes):
        require(not path.is_symlink(), f"配置路径是符号链接，请检查：{path}")
        dest = shlex.quote(str(path))
        if path.exists():
            saved = backup / f"{index}-{path.name}"
            shutil.copy2(path, saved)
            rollback.append(f"cp -a -- {shlex.quote(str(saved))} {dest}")
        else:
            rollback.append(f"rm -f -- {dest}")
    script = backup / "rollback.sh"
    script.write_text("\n".join(rollback + ["netplan apply", ""]))
    print(f"临时备份：{backup}", flush=True)
    unit = "netplan-dns-rollback-" + backup.name.rsplit(".", 1)[-1]
    run("systemd-run", "--quiet", f"--unit={unit}", "--on-active=4min",
        "--timer-property=AccuracySec=1s", "/bin/bash", script)

    try:
        NETPLAN.mkdir(parents=True, exist_ok=True)
        for path, data in changes.items():
            write_atomic(path, data)
        require(yaml.safe_load(run("netplan", "get", capture=True)) == expected,
                "实际配置合并后与预期不符。")
        run("netplan", "apply", timeout=45)
        verify_dns(iface, apt_hosts, resolv)
        run("systemctl", "stop", f"{unit}.timer")
    except (Exception, SystemExit):
        print(f"DNS 验证未通过，正在回滚。备份保留在 {backup}", flush=True)
        run("systemctl", "start", f"{unit}.service")
        run("systemctl", "stop", f"{unit}.timer")
        raise

    try:
        run("apt", "-o", "APT::Update::Error-Mode=any", "update")
    except (Exception, KeyboardInterrupt):
        print(f"APT 验证未通过。DNS 已生效，备份保留在 {backup}", flush=True)
        raise
    shutil.rmtree(backup)
    print("IPv6 DNS 和 APT 验证通过，临时备份已删除。", flush=True)


try:
    main()
except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
    raise SystemExit(str(error))
PY
