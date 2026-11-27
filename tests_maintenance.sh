#!/usr/bin/env bash
# Offline scheduling and settings checks; no real init or network calls.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/huajin.sh}"
command -v jq >/dev/null || { echo "SKIP: jq is required." >&2; exit 77; }
ROOT="$(cd -- "${TMPDIR:-/tmp}" && pwd)"
TEST_DIR="$(mktemp -d "$ROOT/xray-maintenance-test.XXXXXX")"
cleanup() {
    case "$TEST_DIR" in
        "$ROOT"/xray-maintenance-test.*) [[ -L "$TEST_DIR" ]] || rm -rf -- "$TEST_DIR" ;;
        *) echo "Refusing unexpected cleanup target." >&2 ;;
    esac
}
trap cleanup EXIT
export UUID=11111111-1111-4111-8111-111111111111 PORT=30000
export HUAJIN_LIBRARY_ONLY=1 XRAY_CF_SKIP_REFRESH=1
source "$SCRIPT"
work_dir="$TEST_DIR"
config_dir="$work_dir/config.json"
client_dir="$work_dir/url.txt"
export XRAY_CF_SETTINGS_PATH="$TEST_DIR/settings.json"
export XRAY_CF_SYSTEMD_DIR="$TEST_DIR/systemd"
export XRAY_CF_CRON_FILE="$TEST_DIR/hourly/huajin-cf-maintain"
export XRAY_CF_CRON_D_DIR="$TEST_DIR/cron.d"
mkdir "$XRAY_CF_SYSTEMD_DIR" "$TEST_DIR/hourly" "$XRAY_CF_CRON_D_DIR"
CALLS="$TEST_DIR/calls"
curl() { echo "Unexpected network call." >&2; return 90; }
SYSTEMD_AVAILABLE=1 CRON_AVAILABLE=0
systemctl() {
    if [[ ${1:-} == show-environment ]]; then [[ $SYSTEMD_AVAILABLE == 1 ]]; return; fi
    printf 'systemctl %s\n' "$*" >> "$CALLS"
}
pgrep() { [[ ${1:-} == -x && ${2:-} == cron && $CRON_AVAILABLE == 1 ]]; }
rc-service() { printf 'rc-service %s\n' "$*" >> "$CALLS"; }
rc-update() { printf 'rc-update %s\n' "$*" >> "$CALLS"; }
create_shortcut() { printf '#!/bin/bash\n' > "$work_dir/huajin.sh"; chmod 700 "$work_dir/huajin.sh"; }
dualstack_refresh_links() { printf '%s\n' export >> "$CALLS"; }

XRAY_PUBLIC_IPV4=192.0.2.10 XRAY_PUBLIC_IPV6=2001:db8::10
GRPC_PUBLIC_PORT4=40001 GRPC_PUBLIC_PORT6=50001
XHTTP_PUBLIC_PORT4=40002 XHTTP_PUBLIC_PORT6=50002 CFPORT=8443
NODE_NAME='新加坡'
SUB_PUBLIC_PORT=38123
save_cf_maintenance_settings
jq -e '.version==1 and (.settings | length==9) and .settings.CFPORT=="8443" and .settings.NODE_NAME=="新加坡" and .settings.SUB_PUBLIC_PORT=="38123"' \
    "$XRAY_CF_SETTINGS_PATH" >/dev/null
! grep -Ei 'uuid|private|password|token' "$XRAY_CF_SETTINGS_PATH"
case "$(uname)" in
    MINGW*|MSYS*) ;;
    *) [[ $(stat -c '%a' "$XRAY_CF_SETTINGS_PATH") == 600 ]] ;;
esac
unset XRAY_PUBLIC_IPV4 XRAY_PUBLIC_IPV6 GRPC_PUBLIC_PORT4 GRPC_PUBLIC_PORT6 XHTTP_PUBLIC_PORT4 XHTTP_PUBLIC_PORT6
unset NODE_NAME
unset SUB_PUBLIC_PORT
CFPORT=443 cfport_was_set=''
load_cf_maintenance_settings
[[ $XRAY_PUBLIC_IPV4 == 192.0.2.10 && $GRPC_PUBLIC_PORT6 == 50001 && $CFPORT == 8443 ]]
[[ $NODE_NAME == '新加坡' ]]
[[ $SUB_PUBLIC_PORT == 38123 ]]
XRAY_PUBLIC_IPV4=192.0.2.20 CFPORT=9443 cfport_was_set=x
load_cf_maintenance_settings
[[ $XRAY_PUBLIC_IPV4 == 192.0.2.20 && $CFPORT == 9443 ]]
echo "PASS: nonsecret settings persist NAT mappings and respect explicit overrides."
cp "$XRAY_CF_SETTINGS_PATH" "$TEST_DIR/good-settings.json"
NODE_NAME=$'bad\nname'
if save_cf_maintenance_settings; then
    echo "FAIL: a control character in NODE_NAME was accepted." >&2
    exit 1
fi
cmp "$XRAY_CF_SETTINGS_PATH" "$TEST_DIR/good-settings.json"
NODE_NAME='新加坡'
echo "PASS: invalid node labels do not replace the saved maintenance settings."

XRAY_CF_INIT_SYSTEM=systemd
enable_cf_maintenance >/dev/null
grep -qF 'OnUnitActiveSec=6h' "$XRAY_CF_SYSTEMD_DIR/huajin-cf-maintain.timer"
grep -qF "ExecStart=/bin/bash $work_dir/huajin.sh --maintain-cf" "$XRAY_CF_SYSTEMD_DIR/huajin-cf-maintain.service"
grep -qF 'systemctl enable --now huajin-cf-maintain.timer' "$CALLS"
echo "PASS: systemd maintenance uses only its own timer and the local modified script."

XRAY_CF_INIT_SYSTEM=openrc
enable_cf_maintenance >/dev/null
grep -qF '00|06|12|18)' "$XRAY_CF_CRON_FILE"
grep -qF 'rc-update add crond default' "$CALLS"
grep -qF 'rc-service crond start' "$CALLS"
touch "$XRAY_CF_SYSTEMD_DIR/unrelated.service" "$TEST_DIR/hourly/unrelated-job"
remove_cf_maintenance
[[ ! -f "$XRAY_CF_SYSTEMD_DIR/huajin-cf-maintain.timer" && ! -f "$XRAY_CF_CRON_FILE" ]]
[[ -f "$XRAY_CF_SYSTEMD_DIR/unrelated.service" && -f "$TEST_DIR/hourly/unrelated-job" ]]
echo "PASS: OpenRC uses a separate six-hour job; removal preserves unrelated jobs."

SYSTEMD_AVAILABLE=0 CRON_AVAILABLE=1
XRAY_CF_INIT_SYSTEM=cron
enable_cf_maintenance >/dev/null
grep -qF '0 */6 * * * root /bin/bash' "$XRAY_CF_CRON_D_DIR/huajin-cf-maintain"
touch "$XRAY_CF_CRON_D_DIR/unrelated-job"
remove_cf_maintenance
[[ ! -f "$XRAY_CF_CRON_D_DIR/huajin-cf-maintain" ]]
[[ -f "$XRAY_CF_CRON_D_DIR/unrelated-job" ]]
CRON_AVAILABLE=0
if enable_cf_maintenance >/dev/null 2>&1; then
    echo "FAIL: maintenance accepted a stopped cron daemon." >&2
    exit 1
fi
unset XRAY_CF_INIT_SYSTEM
if [[ ! -d /run/openrc ]]; then
    if service_init_system; then
        echo "FAIL: a nonfunctional systemctl was mistaken for systemd." >&2
        exit 1
    fi
fi
SYSTEMD_AVAILABLE=1
[[ $(service_init_system) == systemd ]]
echo "PASS: inactive systemctl is rejected; cron fallback requires a running supported daemon."

printf '#!/bin/bash\nexit 0\n' > "$work_dir/xray"
chmod 700 "$work_dir/xray"
printf '{}\n' > "$config_dir"
detect_dualstack() { printf '%s\n' detect >> "$CALLS"; IPV4_OK=1 IPV6_OK=1; }
CF_FAIL=0
cf_pool_refresh() { printf '%s\n' pool >> "$CALLS"; [[ $CF_FAIL == 0 ]]; }
: > "$CALLS"
maintain_cf_subscription
[[ $(cat "$CALLS") == $'detect\npool\nexport' ]]
[[ ! -d "$work_dir/.cf-maintain.lock" ]]
jq -e '.success==true and .phase=="complete" and .exit_code==0' "$work_dir/cf-maintenance-status.json" >/dev/null
! grep -Ei 'uuid|password|token|private' "$work_dir/cf-maintenance-status.json"
mkdir "$work_dir/.cf-maintain.lock"
printf '%s\n' "$$" > "$work_dir/.cf-maintain.lock/pid"
: > "$CALLS"
maintain_cf_subscription
[[ ! -s "$CALLS" ]]
rm -f "$work_dir/.cf-maintain.lock/pid"
: > "$CALLS"
if maintain_cf_subscription > "$TEST_DIR/lock-warning" 2>&1; then
    echo "FAIL: a lock without an owner was silently ignored." >&2
    exit 1
fi
grep -q 'PID' "$TEST_DIR/lock-warning"
[[ -d "$work_dir/.cf-maintain.lock" && ! -s "$CALLS" ]]
rmdir "$work_dir/.cf-maintain.lock"
CF_FAIL=1
: > "$CALLS"
if maintain_cf_subscription; then
    echo "FAIL: failed CF pool refresh was reported as successful." >&2
    exit 1
fi
[[ $(cat "$CALLS") == $'detect\npool' ]]
[[ ! -d "$work_dir/.cf-maintain.lock" ]]
jq -e '.success==false and .phase=="pool" and .exit_code!=0' "$work_dir/cf-maintenance-status.json" >/dev/null
show_cf_maintenance_status | jq -e '.success==false and .phase=="pool"' >/dev/null
echo "PASS: unattended maintenance exports only after a successful pool check and releases its lock."
echo "All offline maintenance tests passed."
