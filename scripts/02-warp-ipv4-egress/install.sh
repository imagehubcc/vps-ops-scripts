#!/usr/bin/env bash
set -euo pipefail

if (( $# != 0 )); then
  printf '用法：bash install.sh\n' >&2
  exit 1
fi

readonly upstream=https://raw.githubusercontent.com/imagehubcc/warp-ipv4-egress
readonly revision=8c1514370c8c9539ba2f74b7e2dfb5f5e1126260
readonly digest=f1e495d567f65f62946b642b64e992f82d017f09d1dcf71341df7f9e70513032
installer=$(mktemp)
trap 'rm -f -- "$installer"' EXIT

curl -6 -fsSL --noproxy '*' --proto '=https' --proto-redir '=https' \
  --connect-timeout 10 --max-time 60 "$upstream/$revision/install.sh" -o "$installer"
printf '%s  %s\n' "$digest" "$installer" | sha256sum -c

if (( EUID == 0 )); then
  bash "$installer"
else
  sudo bash "$installer"
fi
