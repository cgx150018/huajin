#!/usr/bin/env bash
# Offline routing checks. Caddy and service commands are mocked.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/huajin.sh}"
ROOT="$(cd -- "${TMPDIR:-/tmp}" && pwd)"
TEST_DIR="$(mktemp -d "$ROOT/xray-caddy-test.XXXXXX")"
cleanup() {
    case "$TEST_DIR" in
        "$ROOT"/xray-caddy-test.*) [[ -L "$TEST_DIR" ]] || rm -rf -- "$TEST_DIR" ;;
        *) echo "Refusing unexpected cleanup target." >&2 ;;
    esac
}
trap cleanup EXIT
export UUID=11111111-1111-4111-8111-111111111111 PORT=30000
export HUAJIN_LIBRARY_ONLY=1 XRAY_CADDY_CONFIG="$TEST_DIR/Caddyfile"
source "$SCRIPT"
work_dir="$TEST_DIR"
config_dir="$TEST_DIR/config.json"
client_dir="$TEST_DIR/url.txt"
FAIL_VALIDATE=0 FAIL_RELOAD=0 FAIL_RESTART=0 FAIL_ACTIVE=0 RESTART_CALLS=0
FAIL_HTTP=0
caddy() {
    case "$1" in
        validate) [[ $FAIL_VALIDATE == 0 ]] ;;
        reload) [[ $FAIL_RELOAD == 0 ]] ;;
        *) echo "Unexpected Caddy operation." >&2; return 90 ;;
    esac
}
curl() {
    [[ $* == *"--noproxy *"* && $* == *http://127.0.0.1:* &&
       $* == */clash.yaml ]] || { echo "Unexpected network operation." >&2; return 91; }
    [[ $FAIL_HTTP == 0 ]] || return 7
    printf 200
}
sleep() { :; }
systemctl() {
    case "$*" in
        'restart caddy')
            RESTART_CALLS=$((RESTART_CALLS + 1))
            [[ $FAIL_RESTART == 0 ]] ;;
        'is-active --quiet caddy') [[ $FAIL_ACTIVE == 0 ]] ;;
        *) echo "Unexpected service operation: $*" >&2; return 92 ;;
    esac
}
rc-service() {
    case "$*" in
        'caddy restart')
            RESTART_CALLS=$((RESTART_CALLS + 1))
            [[ $FAIL_RESTART == 0 ]] ;;
        'caddy status') [[ $FAIL_ACTIVE == 0 ]] ;;
        *) echo "Unexpected service operation: $*" >&2; return 93 ;;
    esac
}
cat > "$caddy_config_path" <<'CONFIG'
{
    auto_https off
}
:38080 {
    log {
        output file /var/log/caddy/caddy.log
    }
    handle /OriginalToken {
        root * /etc/xray
        try_files /sub.txt
        file_server browse
        header Content-Type "text/plain; charset=utf-8"
    }
    handle /other {
        reverse_proxy 127.0.0.1:9000
    }
    handle {
        respond "404 Not Found" 404
    }
}
CONFIG
read_caddy_subscription
[[ $current_sub_port == 38080 && $current_sub_token == OriginalToken ]]
echo "PASS: subscription parser ignores unrelated routes and log settings."
ensure_clash_subscription_route
[[ $(grep -c 'handle /OriginalToken/clash.yaml {' "$caddy_config_path") == 1 ]]
[[ $(grep -c 'handle /OriginalToken/cf-pool.yaml {' "$caddy_config_path") == 1 ]]
grep -qF 'try_files /sub.txt' "$caddy_config_path"
grep -qF 'try_files /clash.yaml' "$caddy_config_path"
grep -qF 'try_files /cf-pool.yaml' "$caddy_config_path"
! grep -qF 'file_server browse' "$caddy_config_path"
grep -qF 'reverse_proxy 127.0.0.1:9000' "$caddy_config_path"
cp "$caddy_config_path" "$TEST_DIR/once"
ensure_clash_subscription_route
cmp "$caddy_config_path" "$TEST_DIR/once"
sed '/handle \/OriginalToken\/cf-pool.yaml {/,/^[[:space:]]*}/d' \
    "$caddy_config_path" > "$TEST_DIR/without-pool"
cp "$TEST_DIR/without-pool" "$caddy_config_path"
ensure_clash_subscription_route
[[ $(grep -c 'handle /OriginalToken/clash.yaml {' "$caddy_config_path") == 1 ]]
[[ $(grep -c 'handle /OriginalToken/cf-pool.yaml {' "$caddy_config_path") == 1 ]]
echo "PASS: migration adds exact secret YAML route once without directory browsing."

update_caddy_subscription RotatedToken 38081
grep -qF ':38081 {' "$caddy_config_path"
grep -qF 'handle /RotatedToken {' "$caddy_config_path"
grep -qF 'handle /RotatedToken/clash.yaml {' "$caddy_config_path"
grep -qF 'handle /RotatedToken/cf-pool.yaml {' "$caddy_config_path"
grep -qF 'root * /etc/xray' "$caddy_config_path"
grep -qF 'try_files /sub.txt' "$caddy_config_path"
grep -qF 'try_files /clash.yaml' "$caddy_config_path"
grep -qF 'output file /var/log/caddy/caddy.log' "$caddy_config_path"
grep -qF 'reverse_proxy 127.0.0.1:9000' "$caddy_config_path"
! grep -qF OriginalToken "$caddy_config_path"
echo "PASS: token and port changes leave filesystem and upstream paths untouched."

cp "$caddy_config_path" "$TEST_DIR/good"
FAIL_VALIDATE=1
if update_caddy_subscription BrokenToken 38082 >/dev/null 2>&1; then
    echo "FAIL: invalid Caddy candidate was committed." >&2
    exit 1
fi
cmp "$caddy_config_path" "$TEST_DIR/good"
FAIL_VALIDATE=0
sed '/handle \/RotatedToken\/clash.yaml {/,/^[[:space:]]*}/d' \
    "$caddy_config_path" > "$TEST_DIR/old-route"
cp "$TEST_DIR/old-route" "$caddy_config_path"
cp "$caddy_config_path" "$TEST_DIR/pre-reload"
FAIL_RELOAD=1
if ensure_clash_subscription_route >/dev/null 2>&1; then
    echo "FAIL: failed Caddy reload was reported as successful." >&2
    exit 1
fi
cmp "$caddy_config_path" "$TEST_DIR/pre-reload"
echo "PASS: validation and reload failures preserve or restore the original configuration."
FAIL_RELOAD=0
FAIL_RESTART=1
if restart_caddy >/dev/null 2>&1; then
    echo "FAIL: restart error was swallowed." >&2
    exit 1
fi
cp "$caddy_config_path" "$TEST_DIR/pre-restart"
if update_caddy_subscription FailedRestartToken 38083 > "$TEST_DIR/restart-output" 2>&1; then
    echo "FAIL: failed subscription restart was reported as successful." >&2
    exit 1
fi
cmp "$caddy_config_path" "$TEST_DIR/pre-restart"
! grep -qF 'handle /RotatedToken/clash.yaml {' "$caddy_config_path"
! grep -qF '已成功重启' "$TEST_DIR/restart-output"
FAIL_RESTART=0
FAIL_ACTIVE=1
if update_caddy_subscription InactiveToken 38084 >/dev/null 2>&1; then
    echo "FAIL: inactive service was reported as successful." >&2
    exit 1
fi
cmp "$caddy_config_path" "$TEST_DIR/pre-restart"
FAIL_ACTIVE=0
FAIL_HTTP=1
if update_caddy_subscription DeadAfterStart 38084 >/dev/null 2>&1; then
    echo "FAIL: running status without a working HTTP listener was accepted." >&2
    exit 1
fi
cmp "$caddy_config_path" "$TEST_DIR/pre-restart"
FAIL_HTTP=0
update_caddy_subscription RecoveryToken 38085 >/dev/null
grep -qF 'handle /RecoveryToken/clash.yaml {' "$caddy_config_path"
grep -qF 'handle /RecoveryToken/cf-pool.yaml {' "$caddy_config_path"
echo "PASS: restart/status failures propagate and restore the full original routing configuration."
echo "PASS: a service that exits after startup fails the local subscription HTTP check."

cp "$caddy_config_path" "$TEST_DIR/pre-install"
password=InstallToken PORT=38086 FAIL_RESTART=1
if add_caddy_conf >/dev/null 2>&1; then
    echo "FAIL: installation accepted a failed subscription service." >&2
    exit 1
fi
cmp "$caddy_config_path" "$TEST_DIR/pre-install"
rm -f -- "$caddy_config_path"
if add_caddy_conf >/dev/null 2>&1; then
    echo "FAIL: fresh installation accepted a failed subscription service." >&2
    exit 1
fi
[[ ! -f "$caddy_config_path" ]]
FAIL_RESTART=0
echo "PASS: installation failures restore an existing config or remove a failed new config."
add_caddy_conf >/dev/null
grep -qF 'output stderr' "$caddy_config_path"
! grep -qF '/var/log/caddy/caddy.log' "$caddy_config_path"
echo "PASS: new configurations do not create root-owned Caddy log files during validation."

out="$(publish_subscription_urls '[2001:db8::10]' 38080 FixtureToken)"
[[ $out == *'http://[2001:db8::10]:38080/FixtureToken'* ]]
[[ $out == *'http://[2001:db8::10]:38080/FixtureToken/clash.yaml'* ]]
[[ $out != *'[['* ]]
out="$(publish_subscription_urls 192.0.2.10 80 FixtureToken)"
[[ $out == *'http://192.0.2.10/FixtureToken'* && $out != *':80/'* ]]
SUB_PUBLIC_PORT=38123
out="$(publish_subscription_urls 192.0.2.10 80 FixtureToken)"
[[ $out == *'http://192.0.2.10:38123/FixtureToken/clash.yaml'* ]]
unset SUB_PUBLIC_PORT
echo "PASS: both subscription URLs use correct IPv6 brackets and default-port formatting."
echo "All offline Caddy subscription tests passed."
