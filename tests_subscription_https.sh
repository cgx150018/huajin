#!/usr/bin/env bash
# Offline checks for the shared Tunnel subscription origin.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "${TMPDIR:-/tmp}" && pwd)"
TEST_DIR="$(mktemp -d "$ROOT/huajin-https-test.XXXXXX")"
cleanup() {
    case "$TEST_DIR" in "$ROOT"/huajin-https-test.*) rm -rf -- "$TEST_DIR" ;; esac
}
trap cleanup EXIT
export HUAJIN_LIBRARY_ONLY=1 UUID=11111111-1111-4111-8111-111111111111 PORT=30000
source "${1:-$HERE/huajin.sh}"
work_dir="$TEST_DIR"
config_dir="$TEST_DIR/config.json"
TEST_TOKEN=NewToken TEST_PORT=38080 FAIL_VALIDATE=0 FAIL_SERVICE=0 FAIL_HTTP=0
cf_tunnel_domain() { printf '%s\n' example.trycloudflare.com; }
read_caddy_subscription() {
    current_sub_token=$TEST_TOKEN current_sub_port=$TEST_PORT
}
service_init_system() { printf 'systemd\n'; }
systemctl() {
    printf '%s\n' "$*" >> "$TEST_DIR/services.log"
    [[ $FAIL_SERVICE == 0 ]]
}
sleep() { :; }
curl() {
    local output=""
    [[ $* == *"--noproxy *"* && $* == *"http://127.0.0.1:18080/$TEST_TOKEN/clash.yaml"* ]] ||
        return 91
    [[ $FAIL_HTTP == 0 ]] || return 7
    while [[ $# -gt 0 ]]; do
        if [[ $1 == --output ]]; then output=$2; shift; fi
        shift
    done
    cp "$work_dir/clash.yaml" "$output"
}
cat > "$work_dir/xray" <<'MOCK'
#!/usr/bin/env bash
[[ ${FAIL_VALIDATE:-0} == 0 ]]
MOCK
chmod +x "$work_dir/xray"
export FAIL_VALIDATE
printf '{"proxies":[]}\n' > "$work_dir/clash.yaml"
cat > "$config_dir" <<'JSON'
{"inbounds":[
 {"listen":"127.0.0.1","port":18080,"protocol":"vless",
  "streamSettings":{"network":"tcp"},
  "settings":{"clients":[{"id":"keep-this-id"}],"fallbacks":[
    {"dest":3001},{"path":"/vless-argo","dest":3002},
    {"path":"/vmess-argo","dest":3003},{"path":"/unrelated","dest":3999}]}},
 {"listen":"0.0.0.0","port":34443,"protocol":"vless",
  "settings":{"clients":[{"id":"keep-reality-id"}]},
  "streamSettings":{"network":"grpc","realitySettings":{"privateKey":"keep-private-key"}}}],
 "outbounds":[{"protocol":"freedom"}]}
JSON
cp "$config_dir" "$TEST_DIR/original"
ensure_tunnel_subscription_routes
jq -e --argjson port "$TEST_PORT" '
 [.inbounds[0].settings.fallbacks[]|select(.path|strings|startswith("/NewToken"))] |
 length==3 and all(.[];.dest==("127.0.0.1:"+($port|tostring)))
' "$config_dir" >/dev/null
jq -e '.inbounds[0].settings.clients[0].id=="keep-this-id" and
 .inbounds[1].streamSettings.realitySettings.privateKey=="keep-private-key" and
 any(.inbounds[0].settings.fallbacks[];.path=="/vless-argo" and .dest==3002) and
 any(.inbounds[0].settings.fallbacks[];.path=="/unrelated" and .dest==3999)' "$config_dir" >/dev/null
[[ $(https_subscription_base NewToken 38080) == https://example.trycloudflare.com/NewToken ]]
if https_subscription_base NewToken 38081 >/dev/null; then exit 1; fi
out=$(publish_subscription_urls 192.0.2.1 38080 NewToken)
[[ $out == *'https://example.trycloudflare.com/NewToken/clash.yaml'* ]]
cp "$config_dir" "$TEST_DIR/once"
cp "$TEST_DIR/services.log" "$TEST_DIR/service-once"
ensure_tunnel_subscription_routes
cmp "$config_dir" "$TEST_DIR/once"
cmp "$TEST_DIR/services.log" "$TEST_DIR/service-once"
echo "PASS: exact secret paths preserve keys, WS fallbacks, other inbounds and idempotency."

TEST_TOKEN=RotatedToken TEST_PORT=38081
ensure_tunnel_subscription_routes NewToken
! grep -q NewToken "$config_dir"
[[ $(https_subscription_base RotatedToken 38081) == https://example.trycloudflare.com/RotatedToken ]]
echo "PASS: token/port rotation removes old routes and publishes HTTPS."
cp "$config_dir" "$TEST_DIR/good"
TEST_TOKEN=FailedToken
for failure in FAIL_VALIDATE FAIL_SERVICE FAIL_HTTP; do
    printf -v "$failure" 1
    if ensure_tunnel_subscription_routes RotatedToken >/dev/null 2>&1; then
        echo "FAIL: $failure was accepted." >&2
        exit 1
    fi
    cmp "$config_dir" "$TEST_DIR/good"
    printf -v "$failure" 0
done
echo "PASS: candidate, service and HTTP readiness failures preserve/restore the original core."
echo "All offline HTTPS subscription tests passed."
