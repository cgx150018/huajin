#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
export HUAJIN_LIBRARY_ONLY=1 UUID=00000000-0000-4000-8000-000000000001
source ./huajin.sh
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
log="$scratch/packages"
dpkg-query() {
    [[ ${*: -1} == installed ]] || return 1
    printf 'install ok installed'
}
apt-get() {
    printf '%s\n' "$*" >> "$log"
    [[ ${FAIL_APT:-0} == 0 ]]
}
manage_packages install installed >/dev/null
[[ ! -e $log ]]
manage_packages install installed jq unzip >/dev/null
manage_packages install openssl >/dev/null
[[ $(grep -cx update "$log") == 1 ]]
grep -qx 'install -y --no-install-recommends jq unzip' "$log"
grep -qx 'install -y --no-install-recommends openssl' "$log"
! grep -q installed "$log"
echo 'PASS: installed dependencies skip; missing dependencies batch; apt updates once.'
unset HUAJIN_APT_UPDATED
: > "$log"
if FAIL_APT=1 manage_packages install jq >/dev/null; then
    echo 'FAIL: failed apt update was ignored' >&2
    exit 1
fi
[[ $(cat "$log") == update ]]
echo 'PASS: package update failure propagates without attempting installation.'
