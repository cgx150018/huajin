#!/bin/sh
# 华锦 bootstrap; opens the menu and never chooses installation automatically.
set -eu

if [ "$(id -u)" -ne 0 ]; then
    printf '%s\n' '请使用 root 运行华锦安装入口。' >&2
    exit 1
fi

if ! command -v bash >/dev/null 2>&1 ||
   ! command -v curl >/dev/null 2>&1 ||
   [ ! -s /etc/ssl/certs/ca-certificates.crt ]; then
    if command -v apk >/dev/null 2>&1; then
        apk add --no-cache bash curl ca-certificates
    elif command -v apt-get >/dev/null 2>&1; then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends bash curl ca-certificates
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y bash curl ca-certificates
    elif command -v yum >/dev/null 2>&1; then
        yum install -y bash curl ca-certificates
    else
        printf '%s\n' '请先安装 bash、curl 和 ca-certificates，再运行华锦。' >&2
        exit 1
    fi
fi

stage=$(mktemp -d "${TMPDIR:-/tmp}/huajin-install.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 1' HUP INT TERM
curl -fL --connect-timeout 15 --max-time 120 --retry 2 --retry-delay 1 \
    https://raw.githubusercontent.com/cgx150018/huajin/main/huajin.sh \
    -o "$stage/huajin.sh"
bash -n "$stage/huajin.sh"
bash "$stage/huajin.sh" "$@"
