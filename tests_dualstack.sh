#!/usr/bin/env bash
# Offline regression tests; no service, firewall, or network changes.
set -euo pipefail

HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/huajin.sh}"
command -v jq >/dev/null || {
    printf '%s\n' 'SKIP: jq is required for the offline JSON tests.' >&2
    exit 77
}

TEST_ROOT="$(cd -- "${TMPDIR:-/tmp}" && pwd)"
TEST_DIR="$(mktemp -d "$TEST_ROOT/xray-dualstack-test.XXXXXX")"
cleanup_tests() {
    case "$TEST_DIR" in
        "$TEST_ROOT"/xray-dualstack-test.*)
            [[ ! -L "$TEST_DIR" ]] && rm -rf -- "$TEST_DIR"
            ;;
        *)
            printf '%s\n' 'Refusing to clean unexpected test directory.' >&2
            ;;
    esac
}
trap cleanup_tests EXIT
export UUID="11111111-1111-4111-8111-111111111111"
export PORT=30000 ARGO_PORT=8080
export HUAJIN_LIBRARY_ONLY=1

# Loading a library must not install packages, fetch data, or start a menu.
curl() { printf '%s\n' 'FAIL: curl invoked while sourcing library.' >&2; return 91; }
wget() { printf '%s\n' 'FAIL: wget invoked while sourcing library.' >&2; return 92; }
systemctl() { printf '%s\n' 'FAIL: systemctl invoked by offline test.' >&2; return 93; }
rc-service() { printf '%s\n' 'FAIL: rc-service invoked by offline test.' >&2; return 94; }
# shellcheck source=/dev/null
source "$SCRIPT"
unset -f curl wget

declare -F configure_dualstack_json >/dev/null || {
    printf '%s\n' 'FAIL: configure_dualstack_json is missing.' >&2
    exit 1
}
printf '%s\n' 'PASS: library-only loading performs no installation.'

assert_address() {
    local validator="$1" expected="$2" address="$3"
    if "$validator" "$address"; then
        [[ "$expected" == accept ]] || {
            printf 'FAIL: %s accepted malformed address %s\n' "$validator" "$address" >&2
            exit 1
        }
    else
        [[ "$expected" == reject ]] || {
            printf 'FAIL: %s rejected valid address %s\n' "$validator" "$address" >&2
            exit 1
        }
    fi
}
assert_address valid_ipv4 accept '192.0.2.10'
assert_address valid_ipv4 reject '256.1.2.3'
assert_address valid_ipv4 reject '1.2.3'
assert_address valid_ipv4 reject '1.2.3.4:443'
assert_address valid_ipv6 accept '2001:db8:1234:5678::10'
assert_address valid_ipv6 accept '2606:4700::1111'
assert_address valid_ipv6 reject '2001:::1'
assert_address valid_ipv6 reject '2001:1:1:1:1:1:1:1:1'
assert_address valid_ipv6 reject '2001:db8:1'
assert_address valid_ipv6 reject '[2606:4700::1111]'
assert_address valid_ipv6 reject 'fe80::1'
printf '%s\n' 'PASS: public address validation rejects malformed and link-local addresses.'

declare -F detect_dualstack >/dev/null || {
    printf '%s\n' 'FAIL: detect_dualstack is missing.' >&2
    exit 1
}

# All addresses here are fixtures. These mocks never access a real interface.
MOCK_V4_AVAILABLE=1
MOCK_V6_ADDRESS=1
MOCK_V6_ROUTE=1
MOCK_V6_HTTPS=1
ip() {
    case "$*" in
        "-4 -o addr show scope global")
            [[ "$MOCK_V4_AVAILABLE" == 1 ]] || return 0
            printf '%s\n' '2: eth0    inet 10.0.0.10/24 brd 10.0.0.255 scope global eth0'
            ;;
        "-6 -o addr show scope global")
            [[ "$MOCK_V6_ADDRESS" == 1 ]] || return 0
            printf '%s\n' '2: eth0    inet6 2001:db8:1234:5678::10/64 scope global'
            ;;
        "-6 route get 2606:4700:4700::1111")
            [[ "$MOCK_V6_ROUTE" == 1 ]] || return 2
            printf '%s\n' '2606:4700:4700::1111 via fe80::1 dev eth0 src 2001:db8:1234:5678::10 metric 1024'
            ;;
        *)
            printf 'FAIL: unexpected mocked ip command: %s\n' "$*" >&2
            return 95
            ;;
    esac
}
curl() {
    case " $* " in
        *" -6 "*)
            [[ "$MOCK_V6_HTTPS" == 1 ]] || return 7
            printf '%s\n' '2001:db8:1234:5678::10'
            ;;
        *" -4 "*)
            [[ "$MOCK_V4_AVAILABLE" == 1 ]] || return 7
            printf '%s\n' '192.0.2.10'
            ;;
        *)
            printf 'FAIL: unexpected mocked curl command: %s\n' "$*" >&2
            return 96
            ;;
    esac
}

assert_state() {
    local expected="$1" name="$2"
    if [[ "${IPV4_OK}:${IPV6_OK}:${XRAY_LISTEN_V6}" == "$expected" ]]; then
        printf 'PASS: %s\n' "$name"
    else
        printf 'FAIL: %s (got %s:%s:%s)\n' \
            "$name" "${IPV4_OK}" "${IPV6_OK}" "${XRAY_LISTEN_V6}" >&2
        exit 1
    fi
}

unset XRAY_PUBLIC_IPV4 XRAY_PUBLIC_IPV6
detect_dualstack
assert_state 1:1:1 'working IPv4 and IPv6 enable dual-stack'
[[ "$PUBLIC_IPV4" == '192.0.2.10' ]]
[[ "$PUBLIC_IPV6" == '2001:db8:1234:5678::10' ]]

MOCK_V6_HTTPS=0
detect_dualstack
assert_state 1:0:0 'IPv6 HTTPS failure falls back to IPv4'
[[ -z "$PUBLIC_IPV6" ]]

MOCK_V6_HTTPS=1 MOCK_V6_ROUTE=0
detect_dualstack
assert_state 1:0:0 'IPv6 route failure falls back to IPv4'

MOCK_V6_ROUTE=1 MOCK_V6_ADDRESS=0
detect_dualstack
assert_state 1:0:0 'missing global IPv6 address falls back to IPv4'

# An operator-provided NAT address must not override failed family detection.
MOCK_V6_ADDRESS=1 MOCK_V6_HTTPS=0
export XRAY_PUBLIC_IPV6='2001:db8:1234:5678::10'
detect_dualstack
assert_state 1:0:0 'IPv6 NAT override cannot force a broken IPv6 link'
[[ -z "$PUBLIC_IPV6" ]]
unset XRAY_PUBLIC_IPV6

MOCK_V4_AVAILABLE=0 MOCK_V6_HTTPS=1
detect_dualstack
assert_state 0:1:1 'IPv6-only hosts retain IPv6 connectivity'
[[ -z "$PUBLIC_IPV4" ]]
[[ -n "$PUBLIC_IPV6" ]]

MOCK_V6_HTTPS=0
if detect_dualstack; then
    printf '%s\n' 'FAIL: completely offline host passed detection.' >&2
    exit 1
fi
assert_state 0:0:0 'both families failing rejects configuration'
[[ -z "$PUBLIC_IPV4" && -z "$PUBLIC_IPV6" ]]
unset -f curl ip

cat > "$TEST_DIR/input.json" <<'JSON'
{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {
      "tag": "grpc",
      "listen": "0.0.0.0",
      "port": 30001,
      "protocol": "vless",
      "settings": {"clients": [{"id": "test-id"}], "decryption": "none"},
      "streamSettings": {
        "network": "grpc",
        "security": "reality",
        "sockopt": {"tcpFastOpen": true},
        "realitySettings": {"privateKey": "unchanged-private-key"}
      }
    },
    {
      "tag": "xhttp",
      "listen": "::",
      "port": 30002,
      "protocol": "vless",
      "settings": {"clients": [{"id": "test-id"}], "decryption": "none"},
      "streamSettings": {
        "network": "xhttp",
        "security": "reality",
        "realitySettings": {"privateKey": "unchanged-private-key"}
      }
    },
    {
      "tag": "argo-ws",
      "listen": "127.0.0.1",
      "port": 3002,
      "protocol": "vless",
      "streamSettings": {"network": "ws", "security": "none"}
    }
  ],
  "outbounds": [{"tag": "direct", "protocol": "freedom"}]
}
JSON

assert_json() {
    local expression="$1" file="$2" name="$3"
    if jq -e "$expression" "$file" >/dev/null; then
        printf 'PASS: %s\n' "$name"
    else
        printf 'FAIL: %s\n' "$name" >&2
        exit 1
    fi
}

IPV4_OK=1 IPV6_OK=0 XRAY_LISTEN_V6=0
configure_dualstack_json "$TEST_DIR/input.json" "$TEST_DIR/v4.json"
assert_json '.inbounds | length == 3' "$TEST_DIR/v4.json" 'IPv4-only creates no extra listeners'
assert_json '[.inbounds[] | select(.tag != "argo-ws") | .listen] == ["0.0.0.0", "0.0.0.0"]' \
    "$TEST_DIR/v4.json" 'IPv4 fallback replaces IPv6 wildcard listeners'
assert_json '.inbounds[] | select(.tag == "argo-ws") | .listen == "127.0.0.1"' \
    "$TEST_DIR/v4.json" 'loopback WebSocket listener stays private'
assert_json '.outbounds == [{"tag":"direct","protocol":"freedom"}]' \
    "$TEST_DIR/v4.json" 'unrelated outbound configuration is preserved'

IPV4_OK=1 IPV6_OK=1 XRAY_LISTEN_V6=1
configure_dualstack_json "$TEST_DIR/input.json" "$TEST_DIR/dual.json"
assert_json '.inbounds | length == 5' "$TEST_DIR/dual.json" 'dual-stack adds exactly two IPv6 listeners'
assert_json '[.inbounds[] | select(.listen == "::")] | length == 2' \
    "$TEST_DIR/dual.json" 'each public Reality inbound gets an IPv6 listener'
assert_json 'all(.inbounds[] | select(.listen == "::"); .streamSettings.sockopt.v6only == true)' \
    "$TEST_DIR/dual.json" 'IPv6-only sockets avoid IPv4 port collisions'
assert_json 'all(.inbounds[] | select(.listen == "::"); .tag | endswith("-v6"))' \
    "$TEST_DIR/dual.json" 'IPv6 listener tags are distinct'
assert_json '[.inbounds[].tag] | length == (unique | length)' \
    "$TEST_DIR/dual.json" 'all generated inbound tags are unique'
assert_json '.inbounds[] | select(.tag == "grpc-v6") | .streamSettings.sockopt.tcpFastOpen == true' \
    "$TEST_DIR/dual.json" 'existing socket options survive IPv6 cloning'
assert_json 'all(.inbounds[] | select(.streamSettings.security == "reality"); .settings.clients[0].id == "test-id" and .streamSettings.realitySettings.privateKey == "unchanged-private-key")' \
    "$TEST_DIR/dual.json" 'UUIDs and Reality private keys are never regenerated'
assert_json '[.inbounds[] | select(.tag == "argo-ws")] | length == 1' \
    "$TEST_DIR/dual.json" 'loopback inbound is not duplicated'

configure_dualstack_json "$TEST_DIR/dual.json" "$TEST_DIR/dual-again.json"
if diff -u <(jq -S . "$TEST_DIR/dual.json") <(jq -S . "$TEST_DIR/dual-again.json"); then
    printf '%s\n' 'PASS: repeated dual-stack configuration is idempotent.'
else
    printf '%s\n' 'FAIL: repeated configuration changes or duplicates listeners.' >&2
    exit 1
fi

IPV4_OK=0 IPV6_OK=1 XRAY_LISTEN_V6=1
configure_dualstack_json "$TEST_DIR/input.json" "$TEST_DIR/v6-only.json"
assert_json '.inbounds | length == 3' "$TEST_DIR/v6-only.json" 'IPv6-only creates one listener per public inbound'
assert_json 'all(.inbounds[] | select(.streamSettings.security == "reality"); .listen == "::" and .streamSettings.sockopt.v6only == true)' \
    "$TEST_DIR/v6-only.json" 'IPv6-only leaves no public IPv4 sockets'
configure_dualstack_json "$TEST_DIR/v6-only.json" "$TEST_DIR/v6-only-again.json"
if diff -u <(jq -S . "$TEST_DIR/v6-only.json") <(jq -S . "$TEST_DIR/v6-only-again.json"); then
    printf '%s\n' 'PASS: repeated IPv6-only configuration is idempotent.'
else
    printf '%s\n' 'FAIL: repeated IPv6-only configuration changes listener tags.' >&2
    exit 1
fi

IPV4_OK=1 IPV6_OK=0 XRAY_LISTEN_V6=0
configure_dualstack_json "$TEST_DIR/dual.json" "$TEST_DIR/fallback.json"
assert_json '.inbounds | length == 3' "$TEST_DIR/fallback.json" 'failed IPv6 detection removes generated IPv6 listeners'
assert_json 'all(.inbounds[]; .listen != "::")' \
    "$TEST_DIR/fallback.json" 'fallback leaves no public IPv6 listeners'

printf '%s\n' 'not valid json' > "$TEST_DIR/invalid.json"
if configure_dualstack_json "$TEST_DIR/invalid.json" "$TEST_DIR/invalid-output.json" 2>/dev/null; then
    printf '%s\n' 'FAIL: malformed source JSON was accepted.' >&2
    exit 1
fi
printf '%s\n' 'PASS: malformed JSON is rejected.'

# Xray cannot infer JSON from mktemp's random filename suffix.
work_dir="$TEST_DIR/core-check"
mkdir "$work_dir"
config_dir="$work_dir/config.json"
cp "$TEST_DIR/input.json" "$config_dir"
cat > "$work_dir/xray" <<'SH'
#!/usr/bin/env bash
[[ $1 == run && $2 == -test && $3 == -format &&
   $4 == json && $5 == -config && $6 == *.json && -s $6 ]] || exit 23
[[ ${MOCK_REJECT_CONFIG:-0} != 1 ]] || exit 23
SH
chmod +x "$work_dir/xray"
IPV4_OK=1 IPV6_OK=1 XRAY_LISTEN_V6=1
apply_dualstack_config
[[ -s $DUALSTACK_BACKUP ]]
assert_json '.inbounds | length == 5' "$config_dir" \
    'temporary candidate has a .json suffix and explicit JSON format before committing'
[[ -z $(find "$work_dir" -maxdepth 1 -name '*.dual.*' -print) ]]
cp "$config_dir" "$TEST_DIR/before-rejected.json"
if MOCK_REJECT_CONFIG=1 apply_dualstack_config >/dev/null 2>&1; then
    printf '%s\n' 'FAIL: rejected core configuration was committed.' >&2
    exit 1
fi
cmp "$config_dir" "$TEST_DIR/before-rejected.json"
[[ -z $(find "$work_dir" -maxdepth 1 -name '*.dual.*' -print) ]]
printf '%s\n' 'PASS: failed core validation preserves the existing configuration.'
printf '%s\n' 'All offline dual-stack JSON tests passed.'
