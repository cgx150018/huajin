#!/usr/bin/env bash
# Offline Cloudflare candidate maintenance tests; never opens a network socket.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/huajin.sh}"
command -v jq >/dev/null || { echo "SKIP: jq is required." >&2; exit 77; }
TEST_ROOT="$(cd -- "${TMPDIR:-/tmp}" && pwd)"
TEST_DIR="$(mktemp -d "$TEST_ROOT/xray-cf-pool-test.XXXXXX")"
cleanup() {
    if [[ "${KEEP_TEST_OUTPUT:-0}" == 1 ]]; then
        printf 'Kept offline fixtures: %s\n' "$TEST_DIR"
        return
    fi
    case "$TEST_DIR" in
        "$TEST_ROOT"/xray-cf-pool-test.*) [[ -L "$TEST_DIR" ]] || rm -rf -- "$TEST_DIR" ;;
        *) echo "Refusing unexpected cleanup target." >&2 ;;
    esac
}
trap cleanup EXIT
export UUID=11111111-1111-4111-8111-111111111111 PORT=30000 ARGO_PORT=8080
export HUAJIN_LIBRARY_ONLY=1
curl() { echo "Unexpected request while sourcing library." >&2; return 90; }
systemctl() { echo "Unexpected service change." >&2; return 91; }
rc-service() { echo "Unexpected service change." >&2; return 92; }
source "$SCRIPT"
declare -F cf_pool_refresh >/dev/null
work_dir="$TEST_DIR"
config_dir="$work_dir/config.json"
client_dir="$work_dir/url.txt"
CFPORT=443 IPV4_OK=1 IPV6_OK=1
printf '%s\n' 'vless://fixture@104.16.0.1:443?security=tls&sni=fixture.trycloudflare.com&type=ws' > "$client_dir"
TEST_MODE=success
: > "$TEST_DIR/requests.log"
: > "$TEST_DIR/probes.log"
: > "$TEST_DIR/commits.log"

# Command substitutions run in subshells, so observations use files.
curl() {
    local url="" resolve="" next="" argument family type address i
    printf '%s\n' "$*" >> "$TEST_DIR/requests.log"
    [[ " $* " == *" --noproxy * "* ]] || return 93
    for argument in "$@"; do
        if [[ "$next" == resolve ]]; then resolve="$argument"; next=""; continue; fi
        [[ "$argument" != --resolve ]] || { next=resolve; continue; }
        [[ "$argument" != https://* ]] || url="$argument"
    done
    case "$url" in
        https://www.cloudflare.com/ips-v4)
            [[ "$TEST_MODE" != ranges-fail ]] || return 7
            printf '%s\n' '104.16.0.0/13'
            ;;
        https://www.cloudflare.com/ips-v6)
            [[ "$TEST_MODE" != ranges-fail ]] || return 7
            printf '%s\n' '2606:4700::/32'
            ;;
        https://cloudflare-dns.com/dns-query\?*)
            if [[ "$url" == *'type=AAAA' ]]; then family=6; type=28
            else family=4; type=1; fi
            if [[ "$TEST_MODE" == diversity ]]; then
                jq -nc --argjson family "$family" --argjson type "$type" '
                  {Answer: [(if $family==4 then
                    ["104.16.0.1","104.16.0.2","104.16.0.3","104.16.0.4",
                     "104.16.1.1","104.16.2.1","104.16.3.1","104.16.4.1"]
                    else
                    ["2606:4700::1","2606:4700:0:1::1","2606:4700:0000:2::1",
                     "2606:4700:1::1","2606:4700:0001:0:0:0:0:2",
                     "2606:4700:2::1","2606:4700:3::1","2606:4700:4::1"]
                    end)[] | {type:$type,data:.}]}'
                return
            fi
            jq -nc --argjson family "$family" --argjson type "$type" '
              {Answer:(
                [{type:$type,data:(if $family==4 then "203.0.113.99" else "2001:db8::99" end)},
                 {type:5,data:"not-an-address.example"}] +
                [range(1;13) as $n |
                  {type:$type,data:(if $family==4 then "104.16.0."+($n|tostring)
                    else "2606:4700::"+($n|tostring) end)}])}'
            ;;
        https://fixture.trycloudflare.com:443/vless-argo)
            [[ -n "$resolve" ]] || return 94
            [[ " $* " == *" Upgrade: websocket "* ]] || return 95
            [[ " $* " == *" Connection: Upgrade "* ]] || return 96
            [[ " $* " == *" Sec-WebSocket-Version: 13 "* ]] || return 97
            address="${resolve#fixture.trycloudflare.com:443:}"
            if [[ "$address" == \[*\] ]]; then
                family=6
                address="${address#[}"; address="${address%]}"
            else family=4; fi
            printf '%s %s\n' "$family" "$address" >> "$TEST_DIR/probes.log"
            if [[ "$TEST_MODE" == all-fail ||
                  "$TEST_MODE" == v6-fail && "$family" == 6 ]]; then
                printf '%s\n' '403 0.001'
                return 0
            fi
            if [[ "$TEST_MODE" == diversity ]]; then
                case "$address" in
                    104.16.0.1|2606:4700::1) printf '%s\n' '101 0.010' ;;
                    104.16.0.2|2606:4700:0:1::1) printf '%s\n' '101 0.020' ;;
                    104.16.0.3|2606:4700:0000:2::1) printf '%s\n' '101 0.030' ;;
                    104.16.0.4) printf '%s\n' '101 0.040' ;;
                    104.16.1.1|2606:4700:1::1) printf '%s\n' '101 0.050' ;;
                    2606:4700:0001:0:0:0:0:2) printf '%s\n' '101 0.055' ;;
                    104.16.2.1|2606:4700:2::1) printf '%s\n' '101 0.060' ;;
                    *) printf '%s\n' '101 0.070' ;;
                esac
                return 28
            fi
            case "$address" in
                104.16.0.2|2606:4700::2) printf '%s\n' '101 0.020' ;;
                104.16.0.3|2606:4700::3) printf '%s\n' '101 0.030' ;;
                *) printf '%s\n' '101 0.050' ;;
            esac
            # Real curl often times out after a successful websocket upgrade.
            return 28
            ;;
        *) printf 'FAIL: unexpected mocked URL: %s\n' "$url" >&2; return 98 ;;
    esac
}

mv() {
    local target="${!#}" source=""
    if [[ "$target" == "$work_dir/cf-pool.json" ]]; then
        [[ "$#" -ge 2 ]] || return 99
        for source in "$@"; do
            [[ "$source" == -* ]] && continue
            break
        done
        jq -e '.domain == "fixture.trycloudflare.com" and
          (.ipv4 | type=="array") and (.ipv6 | type=="array")' "$source" >/dev/null
        [[ ! -f "$TEST_DIR/before-refresh.json" ]] ||
            cmp "$TEST_DIR/before-refresh.json" "$work_dir/cf-pool.json"
        printf 'commit\n' >> "$TEST_DIR/commits.log"
    fi
    command mv "$@"
}

cf_pool_refresh >/dev/null
jq -e '
  .domain=="fixture.trycloudflare.com" and
  (.updated_at|type=="string") and
  (.ipv4|length)==3 and (.ipv6|length)==3 and
  (.ipv4[0].ip=="104.16.0.2") and (.ipv6[0].ip=="2606:4700::2") and
  ([.ipv4[].tls_ms]==[20,30,50]) and ([.ipv6[].tls_ms]==[20,30,50])
' "$work_dir/cf-pool.json" >/dev/null
[[ $(awk '$1==4 {n++} END {print n+0}' "$TEST_DIR/probes.log") == 8 ]]
[[ $(awk '$1==6 {n++} END {print n+0}' "$TEST_DIR/probes.log") == 8 ]]
! grep -qE '203\.0\.113|2001:db8|not-an-address' "$TEST_DIR/probes.log"
[[ $(wc -l < "$TEST_DIR/commits.log") == 1 ]]
printf '%s\n' 'PASS: only official-range candidates are probed, at most eight per family, retaining three validated candidates.'
printf '%s\n' 'PASS: genuine websocket 101 survives curl timeout and pool replacement uses one validated atomic rename.'

cp "$work_dir/cf-pool.json" "$TEST_DIR/before-refresh.json"
TEST_MODE=all-fail
: > "$TEST_DIR/commits.log"
if cf_pool_refresh >/dev/null 2>&1; then
    echo 'FAIL: all-failed probes replaced last-good pool.' >&2
    exit 1
fi
cmp "$TEST_DIR/before-refresh.json" "$work_dir/cf-pool.json"
[[ ! -s "$TEST_DIR/commits.log" ]]
printf '%s\n' 'PASS: complete probe failure preserves the last-good file byte for byte.'

TEST_MODE=v6-fail
cf_pool_refresh >/dev/null
diff -u <(jq -S '.ipv6' "$TEST_DIR/before-refresh.json") \
    <(jq -S '.ipv6' "$work_dir/cf-pool.json")
[[ $(wc -l < "$TEST_DIR/commits.log") == 1 ]]
printf '%s\n' 'PASS: one-family failure retains that family while updating the working family.'

cp "$work_dir/cf-pool.json" "$TEST_DIR/before-refresh.json"
TEST_MODE=diversity
: > "$TEST_DIR/probes.log"
cf_pool_refresh >/dev/null
jq -e '
  ([.ipv4[].ip]==["104.16.0.1","104.16.1.1","104.16.2.1"]) and
  ([.ipv6[].ip]==["2606:4700::1","2606:4700:1::1","2606:4700:2::1"]) and
  ([.ipv4[].tls_ms]==[10,50,60]) and ([.ipv6[].tls_ms]==[10,50,60])
' "$work_dir/cf-pool.json" >/dev/null
[[ $(awk '$1==4 {n++} END {print n+0}' "$TEST_DIR/probes.log") == 8 ]]
[[ $(awk '$1==6 {n++} END {print n+0}' "$TEST_DIR/probes.log") == 8 ]]
printf '%s\n' 'PASS: distinct /24 and normalized IPv6 /48 prefixes survive faster same-prefix entries, with no extra probes.'

cp "$work_dir/cf-pool.json" "$TEST_DIR/before-refresh.json"
TEST_MODE=ranges-fail
: > "$TEST_DIR/probes.log"
: > "$TEST_DIR/commits.log"
if cf_pool_refresh >/dev/null 2>&1; then
    echo 'FAIL: missing official ranges did not reject refresh.' >&2
    exit 1
fi
cmp "$TEST_DIR/before-refresh.json" "$work_dir/cf-pool.json"
[[ ! -s "$TEST_DIR/probes.log" && ! -s "$TEST_DIR/commits.log" ]]
printf '%s\n' 'PASS: unavailable official ranges cause no candidate probing or cache replacement.'

: > "$client_dir"
: > "$TEST_DIR/requests.log"
if cf_pool_refresh >/dev/null 2>&1; then
    echo 'FAIL: missing tunnel hostname did not reject refresh.' >&2
    exit 1
fi
[[ ! -s "$TEST_DIR/requests.log" ]]
cmp "$TEST_DIR/before-refresh.json" "$work_dir/cf-pool.json"
printf '%s\n' 'PASS: missing Tunnel hostname performs no networking and leaves the cache unchanged.'
printf '%s\n' 'All offline Cloudflare candidate-pool tests passed.'
