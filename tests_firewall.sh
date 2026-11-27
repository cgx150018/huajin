#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
export HUAJIN_LIBRARY_ONLY=1
export UUID=00000000-0000-4000-8000-000000000001
source ./huajin.sh
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
work_dir="$scratch/install"
log="$scratch/commands.log"
touch "$log"
export HUAJIN_CAP_STATUS="$scratch/cap-status"
printf 'CapEff:\t0000000000001000\n' > "$HUAJIN_CAP_STATUS"

# All firewall commands are mocks; never touch the test machine firewall.
iptables() { printf 'iptables %s\n' "$*" >> "$log"; }
ip6tables() { printf 'ip6tables %s\n' "$*" >> "$log"; }
iptables-save() {
    printf 'backup-v4\n' >> "$log"
    [[ ${FAIL_BACKUP:-0} == 0 ]] || return 1
    printf '*filter\n:INPUT DROP [0:0]\n:FORWARD DROP [0:0]\n:OUTPUT ACCEPT [0:0]\n:USER - [0:0]\nCOMMIT\n*nat\n:PREROUTING ACCEPT [0:0]\nCOMMIT\n'
}
ip6tables-save() {
    printf 'backup-v6\n' >> "$log"
    printf '*filter\n:INPUT DROP [0:0]\n:OUTPUT ACCEPT [0:0]\nCOMMIT\n'
}
nft() {
    if [[ $* == 'list ruleset' ]]; then
        printf 'backup-nft\n' >> "$log"
        printf 'table inet example {}\n'
    elif [[ $* == 'flush ruleset' ]]; then
        printf 'nft flush ruleset\n' >> "$log"
    else
        return 1
    fi
}

XRAY_CLEAR_FIREWALL=0 clear_firewall_rules >/dev/null
[[ ! -s $log ]]
if XRAY_CLEAR_FIREWALL=invalid clear_firewall_rules >/dev/null 2>&1; then
    echo 'FAIL: invalid firewall setting accepted' >&2
    exit 1
fi
[[ ! -s $log ]]
echo 'PASS: explicit skip and invalid settings never call firewall commands.'

unset XRAY_CLEAR_FIREWALL
printf 'CapEff:\t00000000800405fb\n' > "$HUAJIN_CAP_STATUS"
clear_firewall_rules </dev/null >/dev/null
[[ ! -s $log ]]
echo 'PASS: restricted containers continue without touching any firewall rules.'
printf 'CapEff:\t0000000000001000\n' > "$HUAJIN_CAP_STATUS"
clear_firewall_rules </dev/null >/dev/null
[[ $(head -n2 "$log") == $'backup-v4\nbackup-v6' ]]
grep -qx 'iptables -t filter -P INPUT ACCEPT' "$log"
! grep -q -- '-t nat' "$log"
grep -qx 'ip6tables -t filter -F' "$log"
! grep -q nft "$log"
! grep -q -- '-P USER' "$log"
policy_line=$(grep -n 'iptables -t filter -P INPUT ACCEPT' "$log" | cut -d: -f1)
flush_line=$(grep -n 'iptables -t filter -F' "$log" | cut -d: -f1)
((policy_line < flush_line))
backup=$(find "$work_dir/firewall-backups" -name iptables.rules -print -quit)
grep -qx ':INPUT DROP \[0:0\]' "$backup"
echo 'PASS: backups precede mutation; ACCEPT precedes filter flush; NAT and nftables untouched.'
echo 'PASS: default reset completes without reading interactive input.'

: > "$log"
work_dir="$scratch/failing"
if FAIL_BACKUP=1 XRAY_CLEAR_FIREWALL=1 clear_firewall_rules >/dev/null 2>&1; then
    echo 'FAIL: backup failure accepted' >&2
    exit 1
fi
[[ $(cat "$log") == 'backup-v4' ]]
echo 'PASS: backup failure aborts before any firewall mutation.'
: > "$log"
HUAJIN_CAP_STATUS="$scratch/unknown"
if FAIL_BACKUP=1 clear_firewall_rules >/dev/null 2>&1; then
    echo 'FAIL: unknown capabilities bypassed backup failure' >&2
    exit 1
fi
[[ $(cat "$log") == 'backup-v4' ]]
echo 'PASS: unknown capabilities do not bypass actual backup failures.'
echo 'All mocked firewall tests passed.'
