#!/usr/bin/env bash
# Offline link-export regression checks; all endpoints are documentation fixtures.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/huajin.sh}"
command -v jq >/dev/null || { echo "SKIP: jq is required." >&2; exit 77; }
TEST_ROOT="$(cd -- "${TMPDIR:-/tmp}" && pwd)"
TEST_DIR="$(mktemp -d "$TEST_ROOT/xray-links-test.XXXXXX")"
cleanup() {
    if [[ "${KEEP_TEST_OUTPUT:-0}" == 1 ]]; then
        printf 'Kept offline fixtures: %s\n' "$TEST_DIR"
        return
    fi
    case "$TEST_DIR" in
        "$TEST_ROOT"/xray-links-test.*) [[ -L "$TEST_DIR" ]] || rm -rf -- "$TEST_DIR" ;;
        *) echo "Refusing unexpected cleanup target." >&2 ;;
    esac
}
trap cleanup EXIT
export UUID=11111111-1111-4111-8111-111111111111 PORT=30000 ARGO_PORT=8080
export HUAJIN_LIBRARY_ONLY=1 XRAY_CF_SKIP_REFRESH=1
curl() { echo "Unexpected network request." >&2; return 90; }
systemctl() { echo "Unexpected service change." >&2; return 91; }
rc-service() { echo "Unexpected service change." >&2; return 92; }
source "$SCRIPT"
work_dir="$TEST_DIR"
config_dir="$work_dir/config.json"
client_dir="$work_dir/url.txt"
XRAY_TUNNEL_SERVICE_FILE="$work_dir/no-live-service"
CFIP=legacy-value-must-not-be-used.invalid CFPORT=443
CFIP4=104.16.0.1 CFIP6=2606:4700::6810:1
NODE_NAME='测试节点'
caddy_config_path="$work_dir/Caddyfile"
cat > "$work_dir/cf-pool.json" <<'POOL'
{"updated_at":"2026-11-27T15:00:00Z","domain":"fixture.trycloudflare.com",
 "ipv4":[{"ip":"104.16.0.1","tls_ms":30}],
 "ipv6":[{"ip":"2606:4700::6810:1","tls_ms":40}]}
POOL
cat > "$work_dir/xray" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' 'Password (PublicKey): AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
MOCK
chmod +x "$work_dir/xray"
cat > "$config_dir" <<'JSON'
{
  "inbounds": [
    {
      "tag": "grpc", "listen": "0.0.0.0", "port": 30001, "protocol": "vless",
      "settings": {"clients": [{"id": "11111111-1111-4111-8111-111111111111"}]},
      "streamSettings": {
        "network": "grpc", "security": "reality",
        "grpcSettings": {"serviceName": "grpc"},
        "realitySettings": {
          "privateKey": "fixture-key", "serverNames": ["www.example.com"],
          "shortIds": [""]
        }
      }
    },
    {
      "tag": "xhttp", "listen": "0.0.0.0", "port": 30002, "protocol": "vless",
      "settings": {"clients": [{"id": "11111111-1111-4111-8111-111111111111"}]},
      "streamSettings": {
        "network": "xhttp", "security": "reality",
        "realitySettings": {
          "privateKey": "fixture-key", "serverNames": ["www.example.com"],
          "shortIds": [""]
        }
      }
    }
  ]
}
JSON
jq '.inbounds += [.inbounds[] | .listen="::" | .tag += "-v6" |
      .streamSettings.sockopt.v6only=true]' "$config_dir" > "$work_dir/dual.json"
mv "$work_dir/dual.json" "$config_dir"
printf '%s\n' 'vless://fixture@www.cloudflare.com:443?security=tls&sni=fixture.trycloudflare.com&type=ws' > "$client_dir"

assert_clash() {
    local expected_count="$1" expected_v6="$2"
    jq -e --argjson count "$expected_count" --argjson v6 "$expected_v6" '
      (.proxies | length) == $count and
      (.ipv6 == $v6) and
      all(.proxies[]; .network != "xhttp" and .server != "legacy-value-must-not-be-used.invalid") and
      all(.proxies[] | select(.network=="ws");
        .["ws-opts"]["max-early-data"] == 2560 and
        .["ws-opts"]["early-data-header-name"] == "Sec-WebSocket-Protocol" and
        (.["ws-opts"].path | contains("?") | not) and
        .servername == "fixture.trycloudflare.com" and
        .["ws-opts"].headers.Host == "fixture.trycloudflare.com") and
      all(.proxies[] | select(.network=="grpc");
        .["reality-opts"]["public-key"] == "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA") and
      (.["proxy-groups"][0].name == "节点选择") and
      (.["proxy-groups"][0].type == "select") and
      (.["proxy-groups"][0].proxies == ["自动选择","CF自动优选","CF手动选择"] + [.proxies[].name]) and
      (.["proxy-groups"][1].name == "自动选择") and
      (.["proxy-groups"][1].type == "url-test") and
      (.["proxy-groups"][1].proxies == ["CF自动优选"] + [.proxies[]|select(.network!="ws")|.name]) and
      (.["proxy-groups"][2].name == "CF自动优选") and
      (.["proxy-groups"][2].type == "url-test") and
      (.["proxy-groups"][2].proxies == [.proxies[]|select(.network=="ws")|.name]) and
      (.["proxy-groups"][3].name == "CF手动选择") and
      (.["proxy-groups"][3].type == "select") and
      (.rules == ["MATCH,节点选择"]) and
      all(.["proxy-groups"][].proxies[]; . != "DIRECT")
    ' "$work_dir/clash.yaml" >/dev/null
}

IPV4_OK=1 IPV6_OK=1
PUBLIC_IPV4=192.0.2.10 PUBLIC_IPV6=2001:db8::10
GRPC_PUBLIC_PORT4=40001 GRPC_PUBLIC_PORT6=50001
XHTTP_PUBLIC_PORT4=40002 XHTTP_PUBLIC_PORT6=50002
dualstack_refresh_links >/dev/null
mapfile -t links < <(grep -E '^(vless|vmess)://' "$client_dir")
[[ ${#links[@]} == 8 ]]
[[ ${links[0]} == *'@192.0.2.10:40001?'* ]]
[[ ${links[1]} == *'@192.0.2.10:40002?'* ]]
[[ ${links[2]} == *'@104.16.0.1:443?'*'security=tls'*'type=ws'* ]]
[[ ${links[3]} == vmess://* ]]
[[ ${links[4]} == *'@[2001:db8::10]:50001?'* ]]
[[ ${links[5]} == *'@[2001:db8::10]:50002?'* ]]
[[ ${links[6]} == *'@[2606:4700::6810:1]:443?'*'security=tls'*'type=ws'* ]]
[[ ${links[7]} == vmess://* ]]
printf '%s' "${links[7]#vmess://}" | base64 -d |
    jq -e '.add == "2606:4700::6810:1"' >/dev/null
expected_fragment=$(jq -rn --arg name "${NODE_NAME}-IPv4直连-grpc-Reality" '$name|@uri')
[[ ${links[0]##*#} == "$expected_fragment" ]]
printf '%s\n' 'PASS: dual-stack export keeps CF third and brackets IPv6 with mapped ports.'
assert_clash 6 true
jq -e '[.proxies[] | select(.server|contains(":"))] | length == 3' "$work_dir/clash.yaml" >/dev/null
printf '%s\n' 'PASS: six FlClash-compatible nodes retain WS early-data and Chinese proxy groups.'
cmp "$client_dir" <(base64 -d "$work_dir/sub.txt")
printf '%s\n' 'PASS: base64 subscription contains exactly the exported links.'

IPV6_OK=0
dualstack_refresh_links >/dev/null
[[ $(grep -Ec '^(vless|vmess)://' "$client_dir") == 4 ]]
! grep -qF '[2001:db8::10]' "$client_dir"
! grep -qF '[2606:4700::6810:1]' "$client_dir"
assert_clash 3 false
jq -e 'all(.proxies[]; .server|contains(":")|not)' "$work_dir/clash.yaml" >/dev/null
printf '%s\n' 'PASS: IPv4 fallback exports no stale IPv6 links.'

IPV4_OK=0 IPV6_OK=1
dualstack_refresh_links >/dev/null
[[ $(grep -Ec '^(vless|vmess)://' "$client_dir") == 4 ]]
grep -qF '@[2001:db8::10]:50001?' "$client_dir"
! grep -qF '@192.0.2.10:' "$client_dir"
! grep -qF '@104.16.0.1:' "$client_dir"
assert_clash 3 true
jq -e 'all(.proxies[]; .server|contains(":"))' "$work_dir/clash.yaml" >/dev/null
printf '%s\n' 'PASS: IPv6-only export contains no unusable IPv4 entries.'

jq '.inbounds[0].settings.clients[0].id = "22222222-2222-4222-8222-222222222222" |
    .inbounds[1].settings.clients[0].id = "33333333-3333-4333-8333-333333333333" |
    .inbounds[].streamSettings.realitySettings.shortIds = ["abcd1234"]' \
    "$config_dir" > "$work_dir/updated.json"
mv "$work_dir/updated.json" "$config_dir"
IPV4_OK=1 IPV6_OK=1
dualstack_refresh_links >/dev/null
grep -qE '^vless://22222222-2222-4222-8222-222222222222@192\.0\.2\.10:40001\?' "$client_dir"
grep -qE '^vless://33333333-3333-4333-8333-333333333333@192\.0\.2\.10:40002\?' "$client_dir"
[[ $(grep 'security=reality' "$client_dir" | grep -Ec '[?&]sid=abcd1234(&|#)') == 4 ]]
printf '%s\n' 'PASS: each Reality inbound retains its own UUID and nonempty short ID.'

jq '.inbounds += [
      {protocol: "vless", settings: {clients: [{id: "44444444-4444-4444-8444-444444444444"}]},
       streamSettings: {network: "ws"}},
      {protocol: "vmess", settings: {clients: [{id: "55555555-5555-4555-8555-555555555555"}]},
       streamSettings: {network: "ws"}}
    ]' "$config_dir" > "$work_dir/updated.json"
mv "$work_dir/updated.json" "$config_dir"
dualstack_refresh_links >/dev/null
mapfile -t links < <(grep -E '^(vless|vmess)://' "$client_dir")
[[ ${links[2]} == 'vless://44444444-4444-4444-8444-444444444444@'* ]]
printf '%s' "${links[3]#vmess://}" | base64 -d |
    jq -e '.id == "55555555-5555-4555-8555-555555555555"' >/dev/null
printf '%s\n' 'PASS: CF VLESS and VMess use the UUID from their own WS inbound.'

cp "$client_dir" "$work_dir/last-good.txt"
cp "$work_dir/clash.yaml" "$work_dir/last-good-clash.yaml"
cp "$work_dir/sub.txt" "$work_dir/last-good-sub.txt"
CFPORT=65536
if dualstack_refresh_links >/dev/null 2>&1; then
    echo "FAIL: invalid CF port was accepted." >&2
    exit 1
fi
cmp "$client_dir" "$work_dir/last-good.txt"
cmp "$work_dir/clash.yaml" "$work_dir/last-good-clash.yaml"
cmp "$work_dir/sub.txt" "$work_dir/last-good-sub.txt"
CFPORT=443 GRPC_PUBLIC_PORT6=0
if dualstack_refresh_links >/dev/null 2>&1; then
    echo "FAIL: invalid mapped port was accepted." >&2
    exit 1
fi
cmp "$client_dir" "$work_dir/last-good.txt"
cmp "$work_dir/clash.yaml" "$work_dir/last-good-clash.yaml"
cmp "$work_dir/sub.txt" "$work_dir/last-good-sub.txt"
printf '%s\n' 'PASS: invalid CF and mapped ports are rejected without replacing good links.'

GRPC_PUBLIC_PORT6=50001
cat > "$caddy_config_path" <<'CADDY'
:38080 {
    handle /FixtureSecret {
        root * /etc/xray
        try_files /sub.txt
        file_server
    }
}
CADDY
dualstack_refresh_links >/dev/null
assert_clash 3 true
jq -e '
  .["proxy-providers"]["CF动态池"] as $p |
  $p.type=="http" and
  $p.url=="http://192.0.2.10:38080/FixtureSecret/cf-pool.yaml" and
  $p.interval==3600 and $p.proxy=="DIRECT" and
  .["proxy-groups"][2].use==["CF动态池"] and
  .["proxy-groups"][3].use==["CF动态池"] and
  ([.proxies[]|select(.network=="ws")]|length)==1 and
  all(.proxies[]|select(.network=="ws"); .server==.servername)
' "$work_dir/clash.yaml" >/dev/null
jq -e '(.proxies|length)==4 and all(.proxies[]; .network=="ws" and (.name|startswith("动态-")))' \
    "$work_dir/cf-pool.yaml" >/dev/null
mkdir -p "$work_dir/mihomo-test/providers"
cp "$work_dir/cf-pool.yaml" "$work_dir/mihomo-test/providers/huajin-cf.yaml"
printf '%s\n' 'PASS: one FlClash URL embeds direct/domain fallback nodes and an hourly dynamic CF provider.'

SUB_PUBLIC_PORT=38123
IPV4_OK=0 IPV6_OK=1
dualstack_refresh_links >/dev/null
jq -e '.["proxy-providers"]["CF动态池"].url=="http://[2001:db8::10]:38123/FixtureSecret/cf-pool.yaml"' \
    "$work_dir/clash.yaml" >/dev/null
printf '%s\n' 'PASS: the internal provider respects IPv6 brackets and NAT public subscription ports.'
IPV4_OK=1 IPV6_OK=1
unset SUB_PUBLIC_PORT
dualstack_refresh_links >/dev/null
cp "$work_dir/cf-pool.yaml" "$work_dir/mihomo-test/providers/huajin-cf.yaml"
cp "$work_dir/cf-pool.json" "$work_dir/old-domain-pool.json"
ArgoDomain='changed.trycloudflare.com'
dualstack_refresh_links >/dev/null
jq -e '
  (.proxies|length)==2 and
  all(.proxies[]; .server=="changed.trycloudflare.com" and
      .servername=="changed.trycloudflare.com" and
      .["ws-opts"].headers.Host=="changed.trycloudflare.com")
' "$work_dir/cf-pool.yaml" >/dev/null
! grep -qF '104.16.0.1' "$client_dir"
! grep -qF '2606:4700::6810:1' "$client_dir"
cmp "$work_dir/cf-pool.json" "$work_dir/old-domain-pool.json"
printf '%s\n' 'PASS: a changed Tunnel hostname ignores mismatched cached IPs and uses a domain fallback offline.'
unset ArgoDomain
printf '%s\n' 'vless://fixture@www.cloudflare.com:443?security=tls&sni=fixture.trycloudflare.com&type=ws' > "$client_dir"
dualstack_refresh_links >/dev/null
cp "$work_dir/cf-pool.yaml" "$work_dir/mihomo-test/providers/huajin-cf.yaml"

cp "$config_dir" "$work_dir/original-config.json"
unset GRPC_PUBLIC_PORT4 GRPC_PUBLIC_PORT6 XHTTP_PUBLIC_PORT4 XHTTP_PUBLIC_PORT6
jq '.inbounds |= [.[] | select(.streamSettings.network=="grpc")] |
    .inbounds[0].settings.clients[0].id="66666666-6666-4666-8666-666666666666" |
    .inbounds[1].settings.clients[0].id="77777777-7777-4777-8777-777777777777" |
    .inbounds[1].port=31006 |
    .inbounds[1].streamSettings.grpcSettings.serviceName="grpc-six" |
    .inbounds[1].streamSettings.realitySettings.serverNames=["six.example.com"] |
    .inbounds[1].streamSettings.realitySettings.shortIds=["6666"] |
    .inbounds[1].streamSettings.realitySettings.privateKey="six-key"' \
    "$config_dir" > "$work_dir/families.json"
mv "$work_dir/families.json" "$config_dir"
cat > "$work_dir/xray" <<'MOCK'
#!/usr/bin/env bash
if [[ $3 == six-key ]]; then
    printf '%s\n' 'Password (PublicKey): BAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
else
    printf '%s\n' 'Password (PublicKey): AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
fi
MOCK
cp "$config_dir" "$work_dir/before-export.json"
dualstack_refresh_links >/dev/null
cmp "$config_dir" "$work_dir/before-export.json"
grep -qE '^vless://66666666-6666-4666-8666-666666666666@192\.0\.2\.10:30001\?' "$client_dir"
grep -qE '^vless://77777777-7777-4777-8777-777777777777@\[2001:db8::10\]:31006\?.*sni=six\.example\.com.*sid=6666.*serviceName=grpc-six' "$client_dir"
jq -e 'any(.proxies[]; .server=="2001:db8::10" and .port==31006 and
    .uuid=="77777777-7777-4777-8777-777777777777" and .servername=="six.example.com" and
    .["grpc-opts"]["grpc-service-name"]=="grpc-six" and
    .["reality-opts"]["public-key"]=="BAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")' \
    "$work_dir/clash.yaml" >/dev/null
GRPC_PUBLIC_PORT4=41004 GRPC_PUBLIC_PORT6=41006
dualstack_refresh_links >/dev/null
grep -qF '@192.0.2.10:41004?' "$client_dir"
grep -qF '@[2001:db8::10]:41006?' "$client_dir"
cp "$config_dir" "$work_dir/two-families.json"
jq '.inbounds |= [.[] | select(.listen=="0.0.0.0")]' \
    "$work_dir/two-families.json" > "$config_dir"
dualstack_refresh_links >/dev/null
! grep 'security=reality' "$client_dir" | grep -qF '[2001:db8::10]'
jq '.inbounds |= [.[] | select(.listen=="::")]' \
    "$work_dir/two-families.json" > "$config_dir"
dualstack_refresh_links >/dev/null
! grep 'security=reality' "$client_dir" | grep -qF '@192.0.2.10:'
jq '.inbounds[0].streamSettings.sockopt.v6only=false' \
    "$config_dir" > "$work_dir/shared.json"
mv "$work_dir/shared.json" "$config_dir"
dualstack_refresh_links >/dev/null
[[ $(grep 'security=reality' "$client_dir" | wc -l) == 2 ]]
jq '.inbounds += [input.inbounds[0]]' "$config_dir" "$work_dir/two-families.json" \
    > "$work_dir/shared.json"
mv "$work_dir/shared.json" "$config_dir"
dualstack_refresh_links >/dev/null
grep -qE '^vless://66666666-6666-4666-8666-666666666666@192\.0\.2\.10:' "$client_dir"
jq '.inbounds[0].listen="::1" | .inbounds[1].listen="127.0.0.1"' \
    "$config_dir" > "$work_dir/loopback.json"
mv "$work_dir/loopback.json" "$config_dir"
dualstack_refresh_links >/dev/null
! grep -q 'security=reality' "$client_dir"
printf '%s\n' 'PASS: actual AF listeners control exports, credentials, ports and dedicated-listener priority without modifying config.'
cp "$work_dir/original-config.json" "$config_dir"
GRPC_PUBLIC_PORT4=40001 GRPC_PUBLIC_PORT6=50001
XHTTP_PUBLIC_PORT4=40002 XHTTP_PUBLIC_PORT6=50002

printf '%s\n' 'https://old.trycloudflare.com' 'https://latest.trycloudflare.com' \
    'https://invalid..trycloudflare.com' > "$work_dir/argo.log"
argodomain=stale.trycloudflare.com
[[ $(cf_tunnel_domain) == latest.trycloudflare.com ]]
if cf_pool_refresh >/dev/null 2>&1; then
    echo 'FAIL: offline refresh unexpectedly succeeded for a changed hostname.' >&2
    exit 1
fi
dualstack_refresh_links >/dev/null
jq -e 'all(.proxies[]; .servername=="latest.trycloudflare.com")' "$work_dir/cf-pool.yaml" >/dev/null
cmp "$work_dir/cf-pool.json" "$work_dir/old-domain-pool.json"
cat > "$work_dir/tunnel.yml" <<'YAML'
ingress:
  - hostname: "fixed.example.com" # authoritative named tunnel
YAML
[[ $(cf_tunnel_domain) == fixed.example.com ]]
XRAY_TUNNEL_SERVICE_FILE="$work_dir/tunnel.service"
printf '%s\n' 'ExecStart=/etc/xray/cloudflared tunnel --url http://localhost:8080' > "$XRAY_TUNNEL_SERVICE_FILE"
[[ $(cf_tunnel_domain) == latest.trycloudflare.com ]]
printf '%s\n' 'ExecStart=/etc/xray/cloudflared tunnel run --token fixture' > "$XRAY_TUNNEL_SERVICE_FILE"
ArgoDomain=token.example.com
[[ $(cf_tunnel_domain) == token.example.com ]]
unset ArgoDomain argodomain XRAY_TUNNEL_SERVICE_FILE
rm "$work_dir/argo.log" "$work_dir/tunnel.yml"
printf '%s\n' 'vless://fixture@www.cloudflare.com:443?security=tls&sni=fixture.trycloudflare.com&type=ws' > "$client_dir"
[[ $(cf_tunnel_domain) == fixture.trycloudflare.com ]]
printf '%s\n' 'PASS: fixed-tunnel precedence and current QuickTunnel logs stay consistent with exports without relabeling stale pools.'
dualstack_refresh_links >/dev/null
cp "$work_dir/cf-pool.yaml" "$work_dir/mihomo-test/providers/huajin-cf.yaml"
printf '%s\n' 'All offline link-export tests passed.'
