#!/bin/bash
# 华锦 - IPv4 / IPv6 节点与订阅管理
# SPDX-License-Identifier: MIT
# Copyright (c) 2024 eooce
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

# 定义颜色
re="\033[0m"
red="\033[1;91m"
green="\e[1;32m"
yellow="\e[1;33m"
purple="\e[1;35m"
skyblue="\e[1;36m"
red() { echo -e "\e[1;91m$1\033[0m"; }
green() { echo -e "\e[1;32m$1\033[0m"; }
yellow() { echo -e "\e[1;33m$1\033[0m"; }
purple() { echo -e "\e[1;35m$1\033[0m"; }
skyblue() { echo -e "\e[1;36m$1\033[0m"; }
reading() { read -p "$(red "$1")" "$2"; }

# 定义常量
server_name="xray"
work_dir="/etc/xray"
config_dir="${work_dir}/config.json"
client_dir="${work_dir}/url.txt"
caddy_config_path="${XRAY_CADDY_CONFIG:-/etc/caddy/Caddyfile}"
cfport_was_set="${CFPORT+x}"
# 定义环境变量
export UUID=${UUID:-$(cat /proc/sys/kernel/random/uuid)}
export PORT=${PORT:-$(shuf -i 1000-60000 -n 1)}
export ARGO_PORT=${ARGO_PORT:-'8080'}
export CFIP=${CFIP:-'cdns.doon.eu.org'} 
export CFPORT=${CFPORT:-'443'}   

# 检查是否为root下运行
if [[ ${HUAJIN_LIBRARY_ONLY:-0} != 1 && $EUID -ne 0 ]]; then
    red "请在root用户下运行脚本"
    exit 1
fi

# Probe the host, not the CF edge. An override changes the advertised NAT
# entrance only; it must never bypass a failed IPv6 connectivity probe.
detect_dualstack() {
    IPV4_OK=0 IPV6_OK=0 XRAY_LISTEN_V6=0
    PUBLIC_IPV4="" PUBLIC_IPV6="" LOCAL_IPV6=""
    local value endpoint address
    for endpoint in https://api4.ipify.org https://ipv4.icanhazip.com; do
        value=$(curl --noproxy '*' -4 -fsS --connect-timeout 2 --max-time 4 "$endpoint" 2>/dev/null) || continue
        if valid_ipv4 "$value"; then
            IPV4_OK=1
            PUBLIC_IPV4="$value"
            break
        fi
    done
    if [[ -n ${XRAY_PUBLIC_IPV4:-} ]]; then
        valid_ipv4 "$XRAY_PUBLIC_IPV4" || { red "Invalid XRAY_PUBLIC_IPV4" >&2; return 1; }
        [[ $IPV4_OK == 1 ]] && PUBLIC_IPV4="$XRAY_PUBLIC_IPV4"
    fi
    if command -v ip >/dev/null 2>&1; then
        address=$(ip -6 -o addr show scope global 2>/dev/null |
            awk '$0 !~ /tentative|deprecated|dadfailed/ {split($4,a,"/"); if (a[1] ~ /^[23]/) {print a[1]; exit}}')
        if [[ -n $address ]] && ip -6 route get 2606:4700:4700::1111 >/dev/null 2>&1; then
            LOCAL_IPV6="$address"
            for endpoint in https://api6.ipify.org https://ipv6.icanhazip.com; do
                value=$(curl --noproxy '*' -6 -fsS --interface "$LOCAL_IPV6" \
                    --connect-timeout 2 --max-time 4 "$endpoint" 2>/dev/null) || continue
                if valid_ipv6 "$value"; then
                    IPV6_OK=1 XRAY_LISTEN_V6=1
                    PUBLIC_IPV6="$LOCAL_IPV6"
                    break
                fi
            done
        fi
    fi
    if [[ -n ${XRAY_PUBLIC_IPV6:-} ]]; then
        valid_ipv6 "$XRAY_PUBLIC_IPV6" || { red "Invalid XRAY_PUBLIC_IPV6 (do not include brackets)" >&2; return 1; }
        [[ $IPV6_OK == 1 ]] && PUBLIC_IPV6="$XRAY_PUBLIC_IPV6"
    fi
    if [[ $IPV4_OK != 1 && $IPV6_OK != 1 ]]; then
        red "Neither IPv4 nor IPv6 passed HTTPS connectivity checks; no config changed." >&2
        return 1
    fi
    printf 'Network detection: IPv4=%s IPv6=%s\n' "$IPV4_OK" "$IPV6_OK" >&2
    if [[ $IPV6_OK != 1 ]]; then
        yellow "IPv6 unavailable: using IPv4 only." >&2
    fi
    return 0
}

valid_ipv4() {
    local a b c d n
    [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    IFS=. read -r a b c d <<< "$1"
    for n in "$a" "$b" "$c" "$d"; do
        [[ ${#n} -le 3 && $((10#$n)) -le 255 ]] || return 1
    done
}

valid_ipv6() {
    local address="$1" plain part count=0
    local -a parts
    [[ $address =~ ^[23][0-9a-fA-F:]+$ && $address != *:::* ]] || return 1
    if [[ $address == *::* ]]; then
        plain=${address/::/:}
        [[ $plain != *::* ]] || return 1
    else
        [[ $address != :* && $address != *: ]] || return 1
        plain="$address"
    fi
    IFS=: read -r -a parts <<< "$plain"
    for part in "${parts[@]}"; do
        [[ -z $part ]] && continue
        [[ $part =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
        count=$((count + 1))
    done
    if [[ $address == *::* ]]; then [[ $count -lt 8 ]]; else [[ $count -eq 8 ]]; fi
}

valid_port() {
    [[ $1 =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}

configure_dualstack_json() {
    local input="$1" output="$2"
    jq -e --argjson v4 "${IPV4_OK:-0}" --argjson v6 "${IPV6_OK:-0}" '
      .inbounds as $all |
      .inbounds = [
        $all[] |
        . as $entry |
        select(
          ((.listen == "::") and ((.tag // "") | endswith("-v6")) and
           any($all[]; .tag == (($entry.tag // "") | rtrimstr("-v6")))) | not
        ) |
        if .listen == "::" and .streamSettings.sockopt.v6only == true and
           ((.tag // "") | endswith("-v6"))
        then .tag |= rtrimstr("-v6") else . end
      ] |
      .inbounds = [
        .inbounds | to_entries[] |
        .key as $index | .value |
        if .streamSettings.security == "reality" and
           ((.listen // "::") == "::" or (.listen // "") == "0.0.0.0")
        then
          .tag = (.tag // ("dualstack-" + ($index | tostring))) |
          (if $v4 == 1 then
             .listen = "0.0.0.0" | del(.streamSettings.sockopt.v6only)
           else empty end),
          (if $v6 == 1 then
             .listen = "::" | .tag += "-v6" |
             .streamSettings.sockopt.v6only = true
           else empty end)
        else . end
      ] |
      if (.inbounds | length) > 0 then . else error("No inbounds") end
    ' "$input" > "$output"
}

apply_dualstack_config() {
    local stage candidate backup
    stage=$(mktemp -d "${config_dir}.dual.XXXXXX") || return 1
    candidate="$stage/config.json"
    if ! configure_dualstack_json "$config_dir" "$candidate" ||
       ! "$work_dir/xray" run -test -format json -config "$candidate"; then
        rm -f -- "$candidate"
        rmdir -- "$stage"
        red "Dual-stack config validation failed; original config preserved." >&2
        return 1
    fi
    backup="${config_dir}.before-dualstack-$(date +%Y%m%d-%H%M%S)"
    if ! cp -p -- "$config_dir" "$backup" ||
       ! chmod 600 "$candidate" "$backup" ||
       ! mv -f -- "$candidate" "$config_dir"; then
        rm -f -- "$candidate"
        rmdir -- "$stage"
        return 1
    fi
    rmdir -- "$stage"
    DUALSTACK_BACKUP="$backup"
}

subscription_add_proxy() {
    local file="$1" proxy="$2"
    jq --argjson proxy "$proxy" '. + [$proxy]' "$file" > "$file.next" &&
        mv -f -- "$file.next" "$file"
}

valid_tunnel_hostname() {
    local domain="${1:-}"
    [[ ${#domain} -le 253 && $domain == *.* && $domain != *..* &&
       $domain =~ ^[A-Za-z0-9][A-Za-z0-9.-]*[A-Za-z0-9]$ ]]
}

cf_tunnel_domain() {
    local domain="" candidate service_file="${XRAY_TUNNEL_SERVICE_FILE:-}" mode="" command_line=""
    if [[ -z $service_file ]]; then
        if [[ -f /etc/alpine-release && -f /etc/init.d/tunnel ]]; then
            service_file=/etc/init.d/tunnel
        elif [[ -f /etc/systemd/system/tunnel.service ]]; then
            service_file=/etc/systemd/system/tunnel.service
        fi
    fi
    if [[ -n $service_file && -f $service_file ]]; then
        command_line=$(sed -n '/^ExecStart=/p; /^command_args=/p' "$service_file")
        if [[ $command_line == *"--url "* || $command_line == *"--url="* ]]; then
            mode=quick
        elif [[ $command_line == *"--token "* || $command_line == *"--token="* ]]; then
            mode=token
        elif [[ $command_line == *"--config "* || $command_line == *"--config="* ]]; then
            mode=config
        fi
    fi
    # A leftover named-tunnel file must not override an active QuickTunnel/token.
    if [[ $mode != quick && $mode != token && -f "$work_dir/tunnel.yml" ]]; then
        domain=$(awk '
          /^[[:space:]]*-[[:space:]]*hostname:[[:space:]]*/ {
            sub(/^[[:space:]]*-[[:space:]]*hostname:[[:space:]]*/, "")
            sub(/[[:space:]]+#.*/, ""); gsub(/["\047]/, "")
            sub(/[[:space:]]*$/, ""); print; exit
          }
        ' "$work_dir/tunnel.yml")
        if valid_tunnel_hostname "$domain"; then printf '%s\n' "$domain"; return 0; fi
    fi
    if [[ $mode != quick ]]; then
        for candidate in "${ArgoDomain:-}" "${argodomain:-}"; do
            if [[ $candidate != *.trycloudflare.com ]] && valid_tunnel_hostname "$candidate"; then
                printf '%s\n' "$candidate"
                return 0
            fi
        done
    fi
    if [[ $mode != token && $mode != config && -f "$work_dir/argo.log" ]]; then
        domain=""
        while IFS= read -r candidate; do
            if valid_tunnel_hostname "$candidate"; then domain="$candidate"; fi
        done < <(sed -n 's|.*https://\([^/[:space:]]*trycloudflare\.com\).*|\1|p' "$work_dir/argo.log")
        if valid_tunnel_hostname "$domain"; then printf '%s\n' "$domain"; return 0; fi
    fi
    for candidate in "${ArgoDomain:-}" "${argodomain:-}"; do
        if valid_tunnel_hostname "$candidate"; then printf '%s\n' "$candidate"; return 0; fi
    done
    if [[ -f "$client_dir" ]]; then
        domain=$(sed -n 's/.*security=tls.*sni=\([^&]*\).*/\1/p' "$client_dir" | head -n1)
        if valid_tunnel_hostname "$domain"; then printf '%s\n' "$domain"; return 0; fi
    fi
    return 1
}

reality_inbound_for_family() {
    local type="$1" family="$2"
    jq -c --arg type "$type" --argjson family "$family" '
      def ipv6_loopback:
        ascii_downcase | split("::") as $halves |
        ($halves[0]|split(":")|map(select(length>0))) as $left |
        (if ($halves|length)==2 then
           ($halves[1]|split(":")|map(select(length>0))) as $right |
           $left + [range(0;8-($left|length)-($right|length))|"0"] + $right
         else $left end) |
        map(sub("^0+";"") | if .=="" then "0" else . end) ==
        ["0","0","0","0","0","0","0","1"];
      [.inbounds[] |
       select(.protocol=="vless" and .streamSettings.security=="reality" and
              .streamSettings.network==$type) |
       (.listen // "0.0.0.0") as $listen |
       select(if $family==4 then
         ($listen=="::" and .streamSettings.sockopt.v6only!=true) or
         (($listen | test("^([0-9]{1,3}\\.){3}[0-9]{1,3}$")) and
          ($listen | startswith("127.") | not) and
          ($listen | split(".") | all(.[]; tonumber<=255)))
       else
         ($listen | contains(":")) and ($listen | ipv6_loopback | not) and
         ($listen | test("^[0-9a-fA-F:]+$"))
       end) |
       {inbound:., rank:(if $family==4 then
          (if $listen=="::" then 1 else 0 end)
         else
          (if $listen=="::" and .streamSettings.sockopt.v6only!=true then 1 else 0 end)
         end)}] |
       sort_by(.rank) | .[0].inbound // empty
    ' "$config_dir"
}

# Only test a small set within Cloudflare's published ranges, never scan ranges.
cf_filter_candidates() {
    local family="$1" ranges="$2" candidates="$3"
    awk -v family="$family" '
      function hex(s, n,i,c) {
        s=tolower(s); n=0
        for(i=1;i<=length(s);i++) {
          c=index("0123456789abcdef",substr(s,i,1))-1
          if(c<0)return -1
          n=n*16+c
        }
        return n
      }
      function value(s, a) {
        if(family==4) {split(s,a,"."); return ((a[1]*256+a[2])*256+a[3])*256+a[4]}
        split(s,a,":"); return hex(a[1])*65536+hex(a[2])
      }
      NR==FNR {
        split($0,a,"/"); p=a[2]+0
        if(a[2]!="" && p>0 && p<=32) {
          size=2^(32-p); n++; blocks[n]=size; bases[n]=int(value(a[1])/size)
        }
        next
      }
      {
        ip=$0
        if(family==4 && ip !~ /^[0-9.]+$/)next
        if(family==6 && ip !~ /^[0-9a-fA-F:]+$/)next
        v=value(ip)
        for(i=1;i<=n;i++)if(int(v/blocks[i])==bases[i]) {if(!seen[ip]++) print ip; break}
      }
    ' "$ranges" "$candidates"
}

cf_pool_refresh() {
    local domain stage family address metrics code seconds authority dnsname seed total
    domain=$(cf_tunnel_domain) || {
        yellow "没有CF Tunnel域名，跳过CF候选池维护。" >&2
        return 1
    }
    valid_port "$CFPORT" || return 1
    stage=$(mktemp -d "$work_dir/cf-pool.XXXXXX") || return 1
    chmod 700 "$stage"
    printf '[]\n' > "$stage/results.json"
    for family in 4 6; do
        if [[ $family == 4 ]]; then
            [[ ${IPV4_OK:-0} == 1 ]] || continue
        else
            [[ ${IPV6_OK:-0} == 1 ]] || continue
        fi
        if ! curl --noproxy '*' -fsS --connect-timeout 3 --max-time 8 \
            "https://www.cloudflare.com/ips-v$family" > "$stage/ranges-$family" 2>/dev/null ||
           [[ ! -s "$stage/ranges-$family" ]]; then
            yellow "无法读取CF IPv$family官方地址范围，保留已有候选。" >&2
            continue
        fi
        : > "$stage/candidates-$family"
        for dnsname in "$domain" www.cloudflare.com speed.cloudflare.com; do
            curl --noproxy '*' -fsS --connect-timeout 2 --max-time 4 \
                -H 'Accept: application/dns-json' \
                "https://cloudflare-dns.com/dns-query?name=$dnsname&type=$(if [[ $family == 4 ]]; then echo A; else echo AAAA; fi)" \
                2>/dev/null |
                jq -r --argjson type "$(if [[ $family == 4 ]]; then echo 1; else echo 28; fi)" \
                    '.Answer[]? | select(.type==$type) | .data' >> "$stage/candidates-$family" || true
        done
        if [[ $family == 4 ]]; then
            seed="$(date +%s)$RANDOM"
            awk -v seed="$seed" '
              BEGIN{srand(seed)}
              /^[0-9.]+\/[0-9]+$/ {
                split($0,a,"/"); split(a[1],b,".")
                p=a[2]+0; if(p<8 || p>30)next
                size=2^(32-p); v=((b[1]*256+b[2])*256+b[3])*256+b[4]
                n=int(v/size)*size+1+int(rand()*(size-2))
                d=n%256; n=int(n/256); c=n%256; n=int(n/256)
                b2=n%256; n=int(n/256)
                printf "%d.%d.%d.%d\n",n,b2,c,d
              }
            ' "$stage/ranges-$family" | shuf -n 4 >> "$stage/candidates-$family"
        fi
        if [[ -f "$work_dir/cf-pool.json" ]]; then
            jq -r --arg key "ipv$family" '.[$key][]?.ip' "$work_dir/cf-pool.json" \
                >> "$stage/candidates-$family" 2>/dev/null || true
        fi
        cf_filter_candidates "$family" "$stage/ranges-$family" "$stage/candidates-$family" |
            head -n 8 > "$stage/probe-$family"
        while IFS= read -r address; do
            if [[ $family == 4 ]]; then valid_ipv4 "$address" || continue
            else valid_ipv6 "$address" || continue; fi
            authority="$address"
            [[ $family == 4 ]] || authority="[$address]"
            # A 101 confirms the real SNI, Tunnel and WebSocket path, without
            # transmitting UUIDs or assuming a fast server edge is fast in China.
            metrics=$(curl --noproxy '*' --http1.1 --silent --show-error \
                --connect-timeout 2 --max-time 3 --resolve "$domain:$CFPORT:$authority" \
                -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
                -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' \
                --output /dev/null --write-out '%{http_code} %{time_appconnect}' \
                "https://$domain:$CFPORT/vless-argo" 2>/dev/null) || true
            read -r code seconds <<< "$metrics"
            if [[ $code == 101 && $seconds =~ ^[0-9]+([.][0-9]+)?$ ]]; then
                jq --arg ip "$address" --argjson family "$family" --argjson seconds "$seconds" \
                    '. + [{ip:$ip,family:$family,tls_ms:($seconds*1000)}]' \
                    "$stage/results.json" > "$stage/next.json" &&
                    mv -f "$stage/next.json" "$stage/results.json"
            fi
        done < "$stage/probe-$family"
    done
    total=$(jq 'length' "$stage/results.json")
    if [[ $total == 0 ]]; then
        rm -rf -- "$stage"
        yellow "本轮没有通过真实Tunnel检查的CF入口，保留上次候选池。" >&2
        return 1
    fi
    if ! jq -e --arg domain "$domain" 'select(type=="object" and .domain==$domain)' \
        "$work_dir/cf-pool.json" > "$stage/old.json" 2>/dev/null; then
        printf '{}\n' > "$stage/old.json"
    fi
    jq --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg domain "$domain" \
        --slurpfile old "$stage/old.json" \
        --argjson v4 "${IPV4_OK:-0}" --argjson v6 "${IPV6_OK:-0}" '
         # Normalize compressed IPv6 before comparing its first three hextets.
         def hextet: ascii_downcase | sub("^0+";"") | if .=="" then "0" else . end;
         def edge_prefix:
           if .family==4 then .ip|split(".")|.[0:3]|join(".")
           else
             (.ip|ascii_downcase|split("::")) as $halves |
             ($halves[0]|split(":")|map(select(length>0))) as $left |
             (if ($halves|length)==2 then
                ($halves[1]|split(":")|map(select(length>0))) as $right |
                $left + [range(0;8-($left|length)-($right|length))|"0"] + $right
              else $left end) | .[0:3]|map(hextet)|join(":")
           end;
         # Prefer distinct /24 or /48 networks without adding any probes.
         def shortlist:
           sort_by(.tls_ms) as $ranked |
           (reduce $ranked[] as $edge ({chosen:[],seen:{}};
             ($edge|edge_prefix) as $prefix |
             if .seen[$prefix] then .
             else .chosen += [$edge] | .seen[$prefix]=true end)) |
           .chosen[0:3] as $diverse |
           ($diverse + [$ranked[] |
             select(.ip as $ip | all($diverse[];.ip!=$ip))]) |
           .[0:3] | sort_by(.tls_ms);
        . as $new |
        {updated_at:$date,domain:$domain,
         ipv4:(if $v4==0 then [] elif any($new[];.family==4)
            then [$new[]|select(.family==4)]|shortlist
           else ($old[0].ipv4 // []) end),
         ipv6:(if $v6==0 then [] elif any($new[];.family==6)
            then [$new[]|select(.family==6)]|shortlist
           else ($old[0].ipv6 // []) end)}
    ' "$stage/results.json" > "$stage/pool.json" || { rm -rf -- "$stage"; return 1; }
    chmod 600 "$stage/pool.json"
    mv -f -- "$stage/pool.json" "$work_dir/cf-pool.json"
    rm -rf -- "$stage"
    green "CF动态候选池已更新；国内客户端将从本地检测选择，不使用固定预设IP。" >&2
}

dualstack_refresh_links() {
    local lines stage temp tail proxies type port id key keys output sni service path sid
    local cfid vmessid family host target name fragment proxy cfport transport index edges pool_provider_url=""
    local label="${NODE_NAME:-VPS}" domain=""
    [[ -f "$config_dir" ]] || return 1
    domain=$(cf_tunnel_domain) || domain=""
    id=$(jq -r '.inbounds[] | select(.protocol=="vless") | .settings.clients[0].id // empty' "$config_dir" | head -n1)
    [[ -n $id ]] || { red "No VLESS UUID found." >&2; return 1; }
    cfid=$(jq -r '[.inbounds[] | select(.protocol=="vless" and .streamSettings.network=="ws") | .settings.clients[0].id][0] // empty' "$config_dir")
    vmessid=$(jq -r '[.inbounds[] | select(.protocol=="vmess" and .streamSettings.network=="ws") | .settings.clients[0].id][0] // empty' "$config_dir")
    cfid="${cfid:-$id}" vmessid="${vmessid:-$id}"
    valid_port "$CFPORT" || { red "Invalid CFPORT" >&2; return 1; }
    if [[ -n $domain && ${XRAY_CF_SKIP_REFRESH:-0} != 1 ]]; then
        if ! jq -e --arg domain "$domain" '.domain==$domain' "$work_dir/cf-pool.json" >/dev/null 2>&1; then
            cf_pool_refresh || true
        fi
    fi
    stage=$(mktemp -d "$work_dir/subscription.XXXXXX") || return 1
    chmod 700 "$stage"
    temp="$stage/url.txt" tail="$stage/ipv6.txt" proxies="$stage/proxies.json"
    : > "$temp"
    : > "$tail"
    printf '[]\n' > "$proxies"
    keys=""
    # Keep the first four protocol positions; append IPv6 variants for dual-stack.
    for type in grpc xhttp; do
        for family in 4 6; do
            if [[ $family == 4 ]]; then
                [[ ${IPV4_OK:-0} == 1 ]] || continue
            else
                [[ ${IPV6_OK:-0} == 1 ]] || continue
            fi
            lines=$(reality_inbound_for_family "$type" "$family") || { rm -rf -- "$stage"; return 1; }
            [[ -n $lines ]] || continue
            id=$(jq -r '.settings.clients[0].id' <<< "$lines")
            port=$(jq -r '.port' <<< "$lines")
            key=$(jq -r '.streamSettings.realitySettings.privateKey' <<< "$lines")
            output=$("$work_dir/xray" x25519 -i "$key") || { rm -rf -- "$stage"; return 1; }
            keys=$(awk '/Password \(PublicKey\):/ {print $3} /^Public[ Kk]ey:/ {print $NF} /^Password:/ {print $2}' <<< "$output" | head -n1)
            [[ -n $keys ]] || { rm -rf -- "$stage"; red "Cannot derive Reality public key." >&2; return 1; }
            sni=$(jq -r '.streamSettings.realitySettings.serverNames[0]' <<< "$lines")
            service=$(jq -r '.streamSettings.grpcSettings.serviceName // "grpc"' <<< "$lines")
            sid=$(jq -r '.streamSettings.realitySettings.shortIds[0] // ""' <<< "$lines")
            if [[ $type == grpc ]]; then
                if [[ $family == 4 ]]; then port="${GRPC_PUBLIC_PORT4:-$port}"
                else port="${GRPC_PUBLIC_PORT6:-$port}"; fi
                path="&type=grpc&serviceName=$service&mode=gun"
            else
                if [[ $family == 4 ]]; then port="${XHTTP_PUBLIC_PORT4:-$port}"
                else port="${XHTTP_PUBLIC_PORT6:-$port}"; fi
                path="&type=xhttp&mode=auto"
            fi
            if ! valid_port "$port"; then
                rm -rf -- "$stage"
                red "Invalid public port mapping for $type IPv$family" >&2
                return 1
            fi
            path="&sid=$sid$path"
            if [[ $family == 4 ]]; then
                host="${PUBLIC_IPV4:-}" target="$temp"
                valid_ipv4 "$host" || { rm -rf -- "$stage"; return 1; }
            else
                host="${PUBLIC_IPV6:-}" target="$temp"
                valid_ipv6 "$host" || { rm -rf -- "$stage"; return 1; }
                [[ ${IPV4_OK:-0} == 1 ]] && target="$tail"
            fi
            name="${label}-IPv${family}直连-${type}-Reality"
            fragment=$(jq -rn --arg name "$name" '$name | @uri')
            transport="$host"
            [[ $family == 6 ]] && transport="[$host]"
            printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s%s#%s\n\n' \
                "$id" "$transport" "$port" "$sni" "$keys" "$path" "$fragment" >> "$target"
            # Mihomo does not support this script's Xray XHTTP transport.
            if [[ $type == grpc ]]; then
                proxy=$(jq -nc --arg name "$name" --arg host "$host" --argjson port "$port" \
                    --arg id "$id" --arg sni "$sni" --arg key "$keys" --arg sid "$sid" --arg service "$service" \
                    '{name:$name,type:"vless",server:$host,port:$port,uuid:$id,tls:true,udp:true,
                      network:"grpc",servername:$sni,"client-fingerprint":"chrome",
                      "reality-opts":{"public-key":$key,"short-id":$sid},
                      "grpc-opts":{"grpc-service-name":$service}}')
                subscription_add_proxy "$proxies" "$proxy" || { rm -rf -- "$stage"; return 1; }
            fi
        done
    done
    if [[ -n $domain ]]; then
        for family in 4 6; do
            target="$temp"
            if [[ $family == 4 ]]; then
                [[ ${IPV4_OK:-0} == 1 ]] || continue
                edges=$(jq -r --arg domain "$domain" 'select(.domain==$domain)|.ipv4[]?.ip' \
                    "$work_dir/cf-pool.json" 2>/dev/null) || edges=""
            else
                [[ ${IPV6_OK:-0} == 1 ]] || continue
                edges=$(jq -r --arg domain "$domain" 'select(.domain==$domain)|.ipv6[]?.ip' \
                    "$work_dir/cf-pool.json" 2>/dev/null) || edges=""
                [[ ${IPV4_OK:-0} == 1 ]] && target="$tail"
            fi
            if [[ -z $edges ]]; then
                # A hostname is a DNS fallback, never advertised as optimized.
                [[ $family == 4 || ${IPV4_OK:-0} != 1 ]] || continue
                edges="$domain"
            fi
            index=0
            while IFS= read -r host; do
            if [[ $host != "$domain" ]]; then
                if [[ $family == 4 ]]; then valid_ipv4 "$host" || continue
                else valid_ipv6 "$host" || continue; fi
            fi
            index=$((index + 1))
            [[ $index -le 3 ]] || break
            transport="$host"
            [[ $host != *:* ]] || transport="[$host]"
            name="${label}-IPv${family}-CF动态候选${index}-VLESS"
            [[ $host != "$domain" ]] || name="${label}-CF域名兜底-VLESS"
            fragment=$(jq -rn --arg name "$name" '$name | @uri')
            printf 'vless://%s@%s:%s?encryption=none&security=tls&sni=%s&fp=chrome&type=ws&host=%s&path=%%2Fvless-argo%%3Fed%%3D2560#%s\n\n' \
                "$cfid" "$transport" "$CFPORT" "$domain" "$domain" "$fragment" >> "$target"
            proxy=$(jq -nc --arg name "$name" --arg host "$host" --argjson port "$CFPORT" \
                --arg id "$cfid" --arg domain "$domain" \
                '{name:$name,type:"vless",server:$host,port:$port,uuid:$id,tls:true,udp:true,network:"ws",
                  servername:$domain,"client-fingerprint":"chrome",
                  "ws-opts":{path:"/vless-argo",headers:{Host:$domain},
                    "max-early-data":2560,"early-data-header-name":"Sec-WebSocket-Protocol"}}')
            subscription_add_proxy "$proxies" "$proxy" || { rm -rf -- "$stage"; return 1; }
            name="${label}-IPv${family}-CF动态候选${index}-VMess兼容"
            [[ $host != "$domain" ]] || name="${label}-CF域名兜底-VMess兼容"
            output=$(jq -nc --arg id "$vmessid" --arg host "$host" --arg port "$CFPORT" --arg domain "$domain" --arg name "$name" \
                '{v:"2",ps:$name,add:$host,port:$port,id:$id,aid:"0",scy:"none",net:"ws",type:"none",host:$domain,path:"/vmess-argo?ed=2560",tls:"tls",sni:$domain,fp:"chrome"}')
            printf 'vmess://%s\n\n' "$(printf '%s' "$output" | base64 | tr -d '\n')" >> "$target"
            proxy=$(jq -nc --arg name "$name" --arg host "$host" --argjson port "$CFPORT" \
                --arg id "$vmessid" --arg domain "$domain" \
                '{name:$name,type:"vmess",server:$host,port:$port,uuid:$id,alterId:0,cipher:"none",
                  tls:true,udp:true,network:"ws",servername:$domain,"client-fingerprint":"chrome",
                  "ws-opts":{path:"/vmess-argo",headers:{Host:$domain},
                    "max-early-data":2560,"early-data-header-name":"Sec-WebSocket-Protocol"}}')
            subscription_add_proxy "$proxies" "$proxy" || { rm -rf -- "$stage"; return 1; }
            done <<< "$edges"
        done
    else
        yellow "CF tunnel hostname not found; CF links were not fabricated." >&2
    fi
    cat "$tail" >> "$temp"
    base64 "$temp" | tr -d '\n' > "$stage/sub.txt"
    # The client downloads fresh candidates independently of full-config updates.
    if [[ -n $domain ]] && declare -F read_caddy_subscription >/dev/null &&
       read_caddy_subscription 2>/dev/null; then
        host=$(get_realip) || host=""
        if [[ -n $host ]]; then
            host="${host#\[}" host="${host%\]}"
            [[ $host != *:* ]] || host="[$host]"
            cfport="${SUB_PUBLIC_PORT:-$current_sub_port}"
            valid_port "$cfport" || { rm -rf -- "$stage"; return 1; }
            pool_provider_url="http://$host:$cfport/$current_sub_token/cf-pool.yaml"
            local https_base
            https_base=$(https_subscription_base "$current_sub_token" "$current_sub_port") || https_base=""
            [[ -z $https_base ]] || pool_provider_url="$https_base/cf-pool.yaml"
        fi
    fi
    jq '{proxies:[.[] | select(.network=="ws") | .name=("动态-"+.name)]}' \
        "$proxies" > "$stage/cf-pool.yaml" || { rm -rf -- "$stage"; return 1; }
    if ! jq -e --argjson ipv6 "${IPV6_OK:-0}" --arg provider "$pool_provider_url" '
      if length==0 then error("No FlClash-compatible nodes") else . end |
      (if $provider!="" then
        [.[]|select(.network!="ws")] +
        ([.[]|select(.network=="ws" and .type=="vless")][0:1] |
          map(.server=.servername |
            .name |= sub("IPv[46]-CF动态候选[0-9]+-VLESS$";"CF域名兜底-VLESS")))
       else . end) as $nodes |
      {"mixed-port":7890,"allow-lan":false,mode:"rule","log-level":"info",ipv6:($ipv6==1),
       profile:{"store-selected":true},proxies:$nodes,
       "proxy-groups":[{name:"节点选择",type:"select",proxies:(["自动选择","CF自动优选","CF手动选择"]+[$nodes[].name])},
         {name:"自动选择",type:"url-test",proxies:(["CF自动优选"]+[$nodes[]|select(.network!="ws")|.name]),
          url:"https://www.gstatic.com/generate_204",interval:300,tolerance:50,lazy:false},
         ({name:"CF自动优选",type:"url-test",proxies:[$nodes[]|select(.network=="ws")|.name],
          url:"https://www.gstatic.com/generate_204",interval:300,tolerance:50,lazy:false}
          + if $provider!="" then {use:["CF动态池"]} else {} end),
         ({name:"CF手动选择",type:"select",proxies:[$nodes[]|select(.network=="ws")|.name]}
          + if $provider!="" then {use:["CF动态池"]} else {} end)],
       rules:["MATCH,节点选择"]} |
       if $provider!="" then .["proxy-providers"]={
         "CF动态池":{type:"http",url:$provider,path:"./providers/huajin-cf.yaml",
           interval:3600,proxy:"DIRECT",
           "health-check":{enable:true,url:"https://www.gstatic.com/generate_204",interval:300,lazy:false}}}
       else . end |
       if ([$nodes[]|select(.network=="ws")]|length)==0
       then .["proxy-groups"] |= map(select(.name!="CF自动优选" and .name!="CF手动选择") |
         .proxies-= ["CF自动优选","CF手动选择"])
       else . end
    ' "$proxies" > "$stage/clash.yaml"; then
        rm -rf -- "$stage"
        return 1
    fi
    chmod 644 "$temp" "$stage/sub.txt" "$stage/clash.yaml" "$stage/cf-pool.yaml"
    mv -f -- "$temp" "$client_dir"
    mv -f -- "$stage/sub.txt" "$work_dir/sub.txt"
    mv -f -- "$stage/clash.yaml" "$work_dir/clash.yaml"
    mv -f -- "$stage/cf-pool.yaml" "$work_dir/cf-pool.yaml"
    rm -rf -- "$stage"
    green "订阅已同步生成：IPv4=$IPV4_OK，IPv6=$IPV6_OK；通用订阅和 FlClash 订阅都包含可用地址族。"
    yellow "直连=客户端直接连接VPS；CF动态候选=定期维护入口，由客户端本地优选，不代表服务器知道你家的最快线路。"
    yellow "IPv6节点需要客户端也有IPv6；CF的IPv6只代表客户端到CF，不保证Tunnel全程IPv6。"
    yellow "FlClash订阅省略不支持的XHTTP，保留gRPC Reality和CF WS节点。"
    yellow "NAT: public entry and port mappings must match provider settings. Detection does not prove inbound reachability."
}

# Match upstream's filter-only reset; never flush NAT or the nftables ruleset.
clear_firewall_rules() {
    local answer="${XRAY_CLEAR_FIREWALL:-1}" backup tool chain
    local -a tools=()
    if [[ $answer == 0 ]]; then
        yellow "Firewall reset skipped."
        return 0
    fi
    if [[ $answer != 1 ]]; then
        red "XRAY_CLEAR_FIREWALL 仅支持 1（清理）或 0（跳过），尚未修改规则。" >&2
        return 1
    fi
    local capabilities
    capabilities=$(awk '$1=="CapEff:" {print $2; exit}' \
        "${HUAJIN_CAP_STATUS:-/proc/self/status}" 2>/dev/null) || capabilities=""
    if [[ $capabilities =~ ^[0-9a-fA-F]{8,16}$ ]] &&
       (( (16#${capabilities: -8} & 4096) == 0 )); then
        yellow "容器未授予 CAP_NET_ADMIN，无法清理防火墙；不修改任何规则，继续安装。"
        yellow "入站端口请在服务商控制台放行/映射，脚本无法绕过宿主机限制。"
        return 0
    fi
    yellow "自动备份并清理本机 IPv4/IPv6 防火墙过滤规则，默认策略设为 ACCEPT。"
    yellow "保留 NAT 和服务商端口映射；原先被拦截的服务可能对外开放。"
    for tool in iptables ip6tables; do
        if command -v "$tool" >/dev/null 2>&1; then
            command -v "${tool}-save" >/dev/null 2>&1 || {
                red "Missing ${tool}-save; nothing cleared." >&2; return 1;
            }
            tools+=("$tool")
        fi
    done
    if [[ ${#tools[@]} -eq 0 ]]; then
        red "No iptables/ip6tables tools found; nothing cleared." >&2
        return 1
    fi
    backup="${work_dir}/firewall-backups/$(date +%Y%m%d-%H%M%S)-$$"
    (umask 077; mkdir -p "$backup") || return 1
    chmod 700 "$backup" || return 1
    for tool in "${tools[@]}"; do
        if ! (umask 077; "${tool}-save" > "$backup/$tool.rules"); then
            red "Cannot back up $tool; nothing cleared. Check container permissions." >&2
            return 1
        fi
    done
    green "Firewall backups: $backup"
    for tool in "${tools[@]}"; do
        # ACCEPT first avoids locking out SSH while filter rules are removed.
        for chain in INPUT FORWARD OUTPUT; do
            if ! "$tool" -t filter -P "$chain" ACCEPT; then
                red "Reset stopped; restore from $backup" >&2; return 1
            fi
        done
        if ! "$tool" -t filter -F; then
            red "Reset stopped; restore from $backup" >&2; return 1
        fi
    done
    green "IPv4/IPv6 filter rules cleared. Backups: $backup"
    yellow "Native nftables rules outside iptables compatibility are unchanged."
    yellow "This is a runtime reset only; firewall managers may reapply persistent rules."
}

dualstack_existing() {
    local state=0 subscription_host
    command -v jq >/dev/null || { red "Please install jq and iproute2 first."; return 1; }
    [[ -x "$work_dir/xray" && -f "$config_dir" ]] || { red "Install 华锦 first."; return 1; }
    detect_dualstack || return 1
    apply_dualstack_config || return 1
    if [[ -f /etc/alpine-release ]]; then
        rc-service xray restart || state=$?
    else
        systemctl restart xray || state=$?
    fi
    if [[ $state != 0 ]]; then
        cp -p -- "$DUALSTACK_BACKUP" "$config_dir"
        if [[ -f /etc/alpine-release ]]; then rc-service xray restart; else systemctl restart xray; fi
        red "Restart failed; original configuration restored."
        return 1
    fi
    if [[ -f "$caddy_config_path" ]]; then
        repair_subscription_transport || return 1
    fi
    dualstack_refresh_links || return 1
    if [[ -f "$caddy_config_path" ]]; then
        read_caddy_subscription || return 1
        subscription_host=$(get_realip)
        publish_subscription_urls "$subscription_host" "$current_sub_port" "$current_sub_token"
    fi
    enable_cf_maintenance || return 1
    return 0
}

# Only public entry addresses and port mappings survive into unattended jobs.
cf_maintenance_settings_path() {
    printf '%s\n' "${XRAY_CF_SETTINGS_PATH:-$work_dir/cf-maintenance-settings.json}"
}

load_cf_maintenance_settings() {
    local file key value
    file=$(cf_maintenance_settings_path)
    [[ -f "$file" ]] || return 0
    jq -e '.version == 1 and (.settings | type == "object")' "$file" >/dev/null || return 1
    for key in XRAY_PUBLIC_IPV4 XRAY_PUBLIC_IPV6 GRPC_PUBLIC_PORT4 GRPC_PUBLIC_PORT6 XHTTP_PUBLIC_PORT4 XHTTP_PUBLIC_PORT6 CFPORT SUB_PUBLIC_PORT NODE_NAME; do
        value=$(jq -r --arg key "$key" '.settings[$key] // empty' "$file") || return 1
        [[ -n $value ]] || continue
        case "$key" in
            XRAY_PUBLIC_IPV4) valid_ipv4 "$value" || return 1 ;;
            XRAY_PUBLIC_IPV6) valid_ipv6 "$value" || return 1 ;;
            NODE_NAME) [[ $value != *[[:cntrl:]]* ]] || return 1 ;;
            *) valid_port "$value" || return 1 ;;
        esac
        if [[ $key == CFPORT ]]; then
            [[ ${cfport_was_set:-} == x ]] || printf -v "$key" '%s' "$value"
        elif [[ -z ${!key+x} ]]; then
            printf -v "$key" '%s' "$value"
        fi
    done
}

save_cf_maintenance_settings() {
    local file candidate key value content='{}' old_umask
    file=$(cf_maintenance_settings_path)
    for key in XRAY_PUBLIC_IPV4 XRAY_PUBLIC_IPV6 GRPC_PUBLIC_PORT4 GRPC_PUBLIC_PORT6 XHTTP_PUBLIC_PORT4 XHTTP_PUBLIC_PORT6 CFPORT SUB_PUBLIC_PORT NODE_NAME; do
        value="${!key-}"
        [[ -n $value ]] || continue
        case "$key" in
            XRAY_PUBLIC_IPV4) valid_ipv4 "$value" || return 1 ;;
            XRAY_PUBLIC_IPV6) valid_ipv6 "$value" || return 1 ;;
            NODE_NAME) [[ $value != *[[:cntrl:]]* ]] || return 1 ;;
            *) valid_port "$value" || return 1 ;;
        esac
        content=$(jq -cn --argjson existing "$content" --arg key "$key" --arg value "$value" \
            '$existing + {($key): $value}') || return 1
    done
    old_umask=$(umask)
    umask 077
    candidate=$(mktemp "${file}.XXXXXX") || { umask "$old_umask"; return 1; }
    umask "$old_umask"
    if ! jq -n --argjson settings "$content" '{version:1,settings:$settings}' > "$candidate"; then
        rm -f -- "$candidate"
        return 1
    fi
    chmod 600 "$candidate"
    mv -f -- "$candidate" "$file"
}

service_init_system() {
    if command -v systemctl >/dev/null 2>&1 &&
       systemctl show-environment >/dev/null 2>&1; then
        printf '%s\n' systemd
    elif [[ -d /run/openrc ]] && command -v rc-service >/dev/null 2>&1 &&
         command -v rc-update >/dev/null 2>&1; then
        printf '%s\n' openrc
    else
        return 1
    fi
}

cf_cron_available() {
    [[ -d "${XRAY_CF_CRON_D_DIR:-/etc/cron.d}" ]] || return 1
    command -v pgrep >/dev/null 2>&1 || return 1
    # Debian cron reads /etc/cron.d; BusyBox crond does not necessarily do so.
    pgrep -x cron >/dev/null 2>&1
}

record_cf_maintenance_status() {
    local phase="$1" result="$2" file="$work_dir/cf-maintenance-status.json" candidate
    candidate=$(mktemp "${file}.XXXXXX") || return 1
    if jq -n --arg time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg phase "$phase" --argjson result "$result" \
        '{time_utc:$time,phase:$phase,success:($result==0),exit_code:$result}' > "$candidate" &&
       chmod 600 "$candidate" && mv -f -- "$candidate" "$file"; then
        return 0
    fi
    rm -f -- "$candidate"
    return 1
}

show_cf_maintenance_status() {
    local file="$work_dir/cf-maintenance-status.json"
    if [[ -f "$file" ]]; then
        jq '{time_utc,phase,success,exit_code}' "$file" || return 1
    else
        yellow "尚无 CF 自动维护执行记录。"
    fi
    if [[ -f "$work_dir/cf-pool.json" ]]; then
        jq '{pool_updated_at:.updated_at,ipv4_candidates:(.ipv4|length),ipv6_candidates:(.ipv6|length)}' \
            "$work_dir/cf-pool.json" || return 1
    fi
}

maintain_cf_subscription() (
    local lock="$work_dir/.cf-maintain.lock" pid phase=settings
    [[ -x "$work_dir/xray" && -f "$config_dir" ]] || return 1
    if ! mkdir "$lock" 2>/dev/null; then
        pid=$(cat "$lock/pid" 2>/dev/null) || {
            red "CF 维护锁缺少 PID。请稍后重试；若持续出现，先确认没有维护进程，再移除 $lock 后重试。" >&2
            return 1
        }
        if [[ $pid =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
        rm -f -- "$lock/pid"
        rmdir "$lock" 2>/dev/null && mkdir "$lock" 2>/dev/null || return 1
    fi
    printf '%s\n' "$BASHPID" > "$lock/pid"
    trap 'result=$?; record_cf_maintenance_status "$phase" "$result" || true; rm -f -- "$lock/pid"; rmdir "$lock" 2>/dev/null || true' EXIT
    load_cf_maintenance_settings || return 1
    phase=network
    detect_dualstack || return 1
    phase=pool
    cf_pool_refresh || return 1
    phase=subscription
    dualstack_refresh_links || return 1
    phase=complete
)

enable_cf_maintenance() {
    local systemd_dir="${XRAY_CF_SYSTEMD_DIR:-/etc/systemd/system}"
    local cron_file="${XRAY_CF_CRON_FILE:-/etc/periodic/hourly/huajin-cf-maintain}"
    local cron_d="${XRAY_CF_CRON_D_DIR:-/etc/cron.d}/huajin-cf-maintain"
    local init="${XRAY_CF_INIT_SYSTEM:-}"
    [[ -n $init ]] || init=$(service_init_system) || init=cron
    save_cf_maintenance_settings || return 1
    create_shortcut || return 1
    if [[ $init == systemd ]]; then
        [[ -d "$systemd_dir" ]] || return 1
        cat > "$systemd_dir/huajin-cf-maintain.service" <<EOF
[Unit]
Description=华锦 Cloudflare edge pool maintenance
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $work_dir/huajin.sh --maintain-cf
Nice=10
TimeoutStartSec=300
EOF
        cat > "$systemd_dir/huajin-cf-maintain.timer" <<'EOF'
[Unit]
Description=Refresh 华锦 Cloudflare edge pool every six hours

[Timer]
OnBootSec=10min
OnUnitActiveSec=6h
RandomizedDelaySec=5min
Persistent=true
Unit=huajin-cf-maintain.service

[Install]
WantedBy=timers.target
EOF
        systemctl daemon-reload &&
            systemctl enable --now huajin-cf-maintain.timer || return 1
    elif [[ $init == openrc ]]; then
        [[ -d "$(dirname "$cron_file")" ]] || return 1
        cat > "$cron_file" <<EOF
#!/bin/sh
case "\$(date +%H)" in
    00|06|12|18) exec /bin/bash "$work_dir/huajin.sh" --maintain-cf ;;
esac
EOF
        chmod 700 "$cron_file" || return 1
        rc-update add crond default &&
            rc-service crond start || return 1
    elif [[ $init == cron ]] && cf_cron_available; then
        # Never edit a user's crontab or spawn an unmanaged daemon in a container.
        printf 'SHELL=/bin/sh\nPATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n0 */6 * * * root /bin/bash "%s/huajin.sh" --maintain-cf\n' "$work_dir" > "$cron_d" || return 1
        chmod 644 "$cron_d" || return 1
    else
        red "未发现可用的 systemd/OpenRC 或正在运行的 Debian cron；未启用自动维护，可手动执行 --maintain-cf。" >&2
        return 1
    fi
    dualstack_refresh_links || return 1
    green "CF 地址池已启用每 6 小时维护；不会修改代理核心或新增端口。"
}

remove_cf_maintenance() {
    local systemd_dir="${XRAY_CF_SYSTEMD_DIR:-/etc/systemd/system}"
    local cron_file="${XRAY_CF_CRON_FILE:-/etc/periodic/hourly/huajin-cf-maintain}"
    local cron_d="${XRAY_CF_CRON_D_DIR:-/etc/cron.d}/huajin-cf-maintain"
    if [[ -f "$systemd_dir/huajin-cf-maintain.timer" || -f "$systemd_dir/huajin-cf-maintain.service" ]]; then
        if command -v systemctl >/dev/null; then
            systemctl disable --now huajin-cf-maintain.timer >/dev/null 2>&1 || true
            systemctl stop huajin-cf-maintain.service >/dev/null 2>&1 || true
        fi
        rm -f -- "$systemd_dir/huajin-cf-maintain.timer" "$systemd_dir/huajin-cf-maintain.service"
        command -v systemctl >/dev/null && systemctl daemon-reload || true
    fi
    rm -f -- "$cron_file" "$cron_d"
}

# 检查 xray 是否已安装
check_xray() {
if [ -f "${work_dir}/${server_name}" ]; then
    if [ -f /etc/alpine-release ]; then
        rc-service xray status | grep -q "started" && green "running" && return 0 || yellow "not running" && return 1
    else 
        [ "$(systemctl is-active xray)" = "active" ] && green "running" && return 0 || yellow "not running" && return 1
    fi
else
    red "not installed"
    return 2
fi
}

# 检查 argo 是否已安装
check_argo() {
if [ -f "${work_dir}/argo" ]; then
    if [ -f /etc/alpine-release ]; then
        rc-service tunnel status | grep -q "started" && green "running" && return 0 || yellow "not running" && return 1
    else 
        [ "$(systemctl is-active tunnel)" = "active" ] && green "running" && return 0 || yellow "not running" && return 1
    fi
else
    red "not installed"
    return 2
fi
}

# 检查 caddy 是否已安装
check_caddy() {
if command -v caddy &>/dev/null; then
    if [ -f /etc/alpine-release ]; then
        rc-service caddy status | grep -q "started" && green "running" && return 0 || yellow "not running" && return 1
    else 
        [ "$(systemctl is-active caddy)" = "active" ] && green "running" && return 0 || yellow "not running" && return 1
    fi
else
    red "not installed"
    return 2
fi
}

#根据系统类型安装、卸载依赖
manage_packages() {
    if [ $# -lt 2 ]; then
        red "Unspecified package name or action" 
        return 1
    fi

    local action="$1" package status
    local -a pending=()
    shift
    case "$action" in install|uninstall) ;; *) red "Unknown action: $action"; return 1 ;; esac
    for package in "$@"; do
        status=missing
        if command -v dpkg-query >/dev/null 2>&1; then
            [[ $(dpkg-query -W -f='${Status}' "$package" 2>/dev/null) != 'install ok installed' ]] ||
                status=installed
        elif command -v apk >/dev/null 2>&1; then
            apk info -e "$package" >/dev/null 2>&1 && status=installed
        elif command -v rpm >/dev/null 2>&1; then
            rpm -q "$package" >/dev/null 2>&1 && status=installed
        elif command -v "$package" >/dev/null 2>&1; then
            status=installed
        fi
        if [[ $action == install && $status == installed ]]; then
            green "${package} 已安装，跳过。"
        elif [[ $action == uninstall && $status == missing ]]; then
            yellow "${package} 未安装，跳过。"
        else
            pending+=("$package")
        fi
    done
    [[ ${#pending[@]} -gt 0 ]] || return 0
    yellow "依赖批量处理：${pending[*]}"
    if command -v apt-get >/dev/null 2>&1; then
        if [[ $action == install ]]; then
            if [[ ${HUAJIN_APT_UPDATED:-0} != 1 ]]; then
                apt-get update || return 1
                HUAJIN_APT_UPDATED=1
            fi
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${pending[@]}"
        else
            DEBIAN_FRONTEND=noninteractive apt-get remove -y "${pending[@]}"
        fi
    elif command -v apk >/dev/null 2>&1; then
        if [[ $action == install ]]; then apk add --no-cache "${pending[@]}"
        else apk del "${pending[@]}"; fi
    elif command -v dnf >/dev/null 2>&1; then
        if [[ $action == install ]]; then dnf install -y "${pending[@]}"
        else dnf remove -y "${pending[@]}"; fi
    elif command -v yum >/dev/null 2>&1; then
        if [[ $action == install ]]; then yum install -y "${pending[@]}"
        else yum remove -y "${pending[@]}"; fi
    else
        red "Unknown system!"
        return 1
    fi
}

# 获取ip
get_realip() {
    if [[ -z ${IPV4_OK+x} || -z ${IPV6_OK+x} ]]; then
        detect_dualstack >/dev/null || return 1
    fi
    if [[ ${IPV4_OK:-0} == 1 ]]; then
        printf '%s\n' "$PUBLIC_IPV4"
    elif [[ ${IPV6_OK:-0} == 1 ]]; then
        printf '[%s]\n' "$PUBLIC_IPV6"
    else
        return 1
    fi
}

# Stage and validate every download before replacing any installed executable.
installed_xray_binaries_ready() {
    local output private public
    [[ -x "$work_dir/$server_name" && -x "$work_dir/argo" &&
       -s "$work_dir/qrencode" ]] || return 1
    output=$("$work_dir/$server_name" version 2>/dev/null) || return 1
    [[ $output == *Xray* ]] || return 1
    output=$("$work_dir/argo" --version 2>/dev/null) || return 1
    [[ $output == *cloudflared* ]] || return 1
    [[ $(od -An -tx1 -N4 "$work_dir/qrencode" | tr -d ' \r\n') == 7f454c46 ]] || return 1
    output=$("$work_dir/$server_name" x25519 2>/dev/null) || return 1
    private=$(awk '/^PrivateKey:/ {print $2; exit}' <<< "$output")
    public=$(awk '/^Password \(PublicKey\):/ {print $3; exit} /^Public[ Kk]ey:/ {print $NF; exit} /^Password:/ {print $2; exit}' <<< "$output")
    [[ -n $private && -n $public ]]
}

install_xray_binaries() (
    local stage="" file output key_output private public committed=0
    local -a installed=()
    cleanup_downloads() {
        local item
        if [[ $committed != 1 ]]; then
            for item in "${installed[@]}"; do
                if [[ -e "$stage/backup/$item" ]]; then
                    mv -f -- "$stage/backup/$item" "$work_dir/$item" ||
                        red "Cannot restore $item; backup retained in $stage" >&2
                else
                    rm -f -- "$work_dir/$item"
                fi
            done
        fi
        if [[ -n $stage && -d "$stage" ]]; then
            # Retain a backup if a rollback could not restore it.
            if [[ $committed == 1 ]] || ! find "$stage/backup" -type f -print -quit 2>/dev/null | grep -q .; then
                rm -rf -- "$stage"
            fi
        fi
    }
    if [[ ${HUAJIN_FORCE_DOWNLOAD:-0} != 1 ]] && installed_xray_binaries_ready; then
        green "已下载的 Xray、隧道和二维码程序检查通过，直接复用，不重复下载。"
        return 0
    fi
    mkdir -p -- "$work_dir" && chmod 755 "$work_dir" || return 1
    stage=$(mktemp -d "$work_dir/.download.XXXXXX") || return 1
    trap cleanup_downloads EXIT
    trap 'exit 1' HUP INT TERM
    mkdir "$stage/backup" || return 1
    yellow "[下载 1/3] Xray 核心（显示下载进度）..."
    if ! curl --noproxy '*' -fL --progress-bar --show-error --connect-timeout 10 --max-time 120 --retry 1 --retry-delay 1 \
            -o "$stage/xray.zip" "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${ARCH_ARG}.zip" ||
       ! { yellow "[下载 2/3] 二维码程序...";
           curl --noproxy '*' -fL --progress-bar --show-error --connect-timeout 10 --max-time 120 --retry 1 --retry-delay 1 \
            -o "$stage/qrencode" "https://github.com/eooce/test/releases/download/${ARCH}/qrencode-linux-${ARCH}"; } ||
       ! { yellow "[下载 3/3] Cloudflare 隧道程序...";
           curl --noproxy '*' -fL --progress-bar --show-error --connect-timeout 10 --max-time 120 --retry 1 --retry-delay 1 \
            -o "$stage/argo" "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${ARCH}"; }; then
        red "Download failed; existing binaries and firewall were not changed." >&2
        return 1
    fi
    # Extract only the expected file, never arbitrary paths from the archive.
    if ! unzip -tq "$stage/xray.zip" >/dev/null 2>&1 ||
       ! unzip -p "$stage/xray.zip" xray > "$stage/$server_name" ||
       [[ ! -s "$stage/$server_name" || ! -s "$stage/argo" || ! -s "$stage/qrencode" ]] ||
       ! chmod 755 "$stage/$server_name" "$stage/argo" "$stage/qrencode"; then
        red "Invalid or incomplete download; installation aborted." >&2
        return 1
    fi
    output=$("$stage/$server_name" version 2>/dev/null) || return 1
    [[ $output == *Xray* ]] || { red "Xray version validation failed." >&2; return 1; }
    output=$("$stage/argo" --version 2>/dev/null) || return 1
    [[ $output == *cloudflared* ]] || { red "Cloudflared version validation failed." >&2; return 1; }
    [[ $(od -An -tx1 -N4 "$stage/qrencode" | tr -d ' \r\n') == 7f454c46 ]] ||
        { red "QR executable is not a Linux ELF binary." >&2; return 1; }
    key_output=$("$stage/$server_name" x25519 2>/dev/null) || return 1
    private=$(awk '/^PrivateKey:/ {print $2; exit}' <<< "$key_output")
    public=$(awk '/^Password \(PublicKey\):/ {print $3; exit} /^Public[ Kk]ey:/ {print $NF; exit} /^Password:/ {print $2; exit}' <<< "$key_output")
    [[ -n $private && -n $public ]] ||
        { red "Xray key generation validation failed." >&2; return 1; }
    for file in "$server_name" argo qrencode; do
        if [[ -e "$work_dir/$file" ]]; then
            cp -p -- "$work_dir/$file" "$stage/backup/$file" || return 1
        fi
        installed+=("$file")
        mv -f -- "$stage/$file" "$work_dir/$file" || return 1
    done
    committed=1
)

# 下载并安装 xray,cloudflared
install_xray() {
    clear
    purple "[2/5] 准备华锦核心，首次下载会显示进度..."
    ARCH_RAW=$(uname -m)
    case "${ARCH_RAW}" in
        'x86_64') ARCH='amd64'; ARCH_ARG='64' ;;
        'x86' | 'i686' | 'i386') ARCH='386'; ARCH_ARG='32' ;;
        'aarch64' | 'arm64') ARCH='arm64'; ARCH_ARG='arm64-v8a' ;;
        'armv7l') ARCH='armv7'; ARCH_ARG='arm32-v7a' ;;
        's390x') ARCH='s390x'; ARCH_ARG='s390x' ;;
        *) red "不支持的架构: ${ARCH_RAW}"; exit 1 ;;
    esac

    install_xray_binaries || return 1

   # 生成随机UUID和密码
    password=$(openssl rand -hex 12) || return 1
    [[ $password =~ ^[0-9a-f]{24}$ ]] || return 1
    GRPC_PORT=$(($PORT + 1))
    XHTTP_PORT=$(($PORT + 2))

    output=$("$work_dir/$server_name" x25519) || return 1
    private_key=$(awk '/^PrivateKey:/ {print $2; exit}' <<< "$output")
    public_key=$(awk '/^Password \(PublicKey\):/ {print $3; exit} /^Public[ Kk]ey:/ {print $NF; exit} /^Password:/ {print $2; exit}' <<< "$output")
    [[ -n $private_key && -n $public_key ]] || { red "Reality key generation failed." >&2; return 1; }

    yellow "[3/5] 自动处理防火墙并生成配置..."
    clear_firewall_rules || return 1

   # 生成配置文件
cat > "${config_dir}" << EOF
{
  "log": { "access": "/dev/null", "error": "/dev/null", "loglevel": "none" },
  "inbounds": [
    {
      "listen": "127.0.0.1", "port": $ARGO_PORT,
      "protocol": "vless",
      "settings": {
        "clients": [{ "id": "$UUID", "flow": "xtls-rprx-vision" }],
        "decryption": "none",
        "fallbacks": [
          { "dest": 3001 }, { "path": "/vless-argo", "dest": 3002 },
          { "path": "/vmess-argo", "dest": 3003 }
        ]
      },
      "streamSettings": { "network": "tcp" }
    },
    {
      "port": 3001, "listen": "127.0.0.1", "protocol": "vless",
      "settings": { "clients": [{ "id": "$UUID" }], "decryption": "none" },
      "streamSettings": { "network": "tcp", "security": "none" }
    },
    {
      "port": 3002, "listen": "127.0.0.1", "protocol": "vless",
      "settings": { "clients": [{ "id": "$UUID", "level": 0 }], "decryption": "none" },
      "streamSettings": { "network": "ws", "security": "none", "wsSettings": { "path": "/vless-argo" } },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"], "metadataOnly": false }
    },
    {
      "port": 3003, "listen": "127.0.0.1", "protocol": "vmess",
      "settings": { "clients": [{ "id": "$UUID", "alterId": 0 }] },
      "streamSettings": { "network": "ws", "wsSettings": { "path": "/vmess-argo" } },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"], "metadataOnly": false }
    },
    {
      "listen":"::","port": $XHTTP_PORT, "protocol": "vless","settings": {"clients": [{"id": "$UUID"}],"decryption": "none"},
      "streamSettings": {"network": "xhttp","security": "reality","realitySettings": {"target": "www.nazhumi.com:443","xver": 0,"serverNames": 
      ["www.nazhumi.com"],"privateKey": "$private_key","shortIds": [""]}},"sniffing": {"enabled": true,"destOverride": ["http","tls","quic"]}
    },
    {
      "listen":"::","port":$GRPC_PORT,"protocol":"vless","settings":{"clients":[{"id":"$UUID"}],"decryption":"none"},
      "streamSettings":{"network":"grpc","security":"reality","realitySettings":{"dest":"www.iij.ad.jp:443","serverNames":["www.iij.ad.jp"],
      "privateKey":"$private_key","shortIds":[""]},"grpcSettings":{"serviceName":"grpc"}},"sniffing":{"enabled":true,"destOverride":["http","tls","quic"]}
    }
  ],
  "dns": { "servers": ["https+local://8.8.8.8/dns-query"] },
   "outbounds": [
        {
            "protocol": "freedom",
            "tag": "direct"
        },
        {
            "protocol": "blackhole",
            "tag": "block"
        }
    ]
}
EOF
    chmod 600 "$config_dir"
    apply_dualstack_config || return 1
}
# Resume an interrupted install without changing existing node credentials.
resume_xray_install() {
    "$work_dir/xray" run -test -format json -config "$config_dir" >/dev/null 2>&1 || return 1
    UUID=$(jq -er '[.inbounds[]|select(.protocol=="vless")][0].settings.clients[0].id' "$config_dir") || return 1
    GRPC_PORT=$(jq -er '[.inbounds[]|select(.streamSettings.network=="grpc")][0].port' "$config_dir") || return 1
    XHTTP_PORT=$(jq -er '[.inbounds[]|select(.streamSettings.network=="xhttp")][0].port' "$config_dir") || return 1
    ARGO_PORT=$(jq -er '[.inbounds[]|select(.streamSettings.network=="tcp" and .settings.fallbacks!=null)][0].port' "$config_dir") || return 1
    private_key=$(jq -er '[.inbounds[]|select(.streamSettings.network=="grpc")][0].streamSettings.realitySettings.privateKey' "$config_dir") || return 1
    output=$("$work_dir/xray" x25519 -i "$private_key") || return 1
    public_key=$(awk '/^Password \(PublicKey\):/ {print $3; exit} /^Public[ Kk]ey:/ {print $NF; exit} /^Password:/ {print $2; exit}' <<< "$output")
    [[ -n $public_key ]] || return 1
    if read_caddy_subscription; then
        PORT=$current_sub_port password=$current_sub_token
    else
        PORT=$((GRPC_PORT - 1))
        password=$(openssl rand -hex 12) || return 1
    fi
    green "发现上次未完成的安装，保留原节点密钥，继续完成服务与订阅。"
}

# debian/ubuntu/centos 守护进程
main_systemd_services() {
    cat > /etc/systemd/system/xray.service << EOF
[Unit]
Description=Xray Service
Documentation=https://github.com/XTLS/Xray-core
After=network.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
NoNewPrivileges=yes
ExecStart=$work_dir/xray -c $config_dir
Restart=on-failure
RestartPreventExitStatus=23

[Install]
WantedBy=multi-user.target
EOF

    cat > /etc/systemd/system/tunnel.service << EOF
[Unit]
Description=Cloudflare Tunnel
After=network.target

[Service]
Type=simple
NoNewPrivileges=yes
TimeoutStartSec=0
ExecStart=/etc/xray/argo tunnel --url http://localhost:$ARGO_PORT --no-autoupdate --edge-ip-version auto --protocol http2
StandardOutput=append:/etc/xray/argo.log
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target

EOF
    if [ -f /etc/centos-release ]; then
        yum install -y chrony
        systemctl start chronyd
        systemctl enable chronyd
        chronyc -a makestep
        yum update -y ca-certificates
        bash -c 'echo "0 0" > /proc/sys/net/ipv4/ping_group_range'
    fi
    (echo "0 0" > /proc/sys/net/ipv4/ping_group_range) 2>/dev/null || true
    systemctl daemon-reload || return 1
    systemctl enable xray tunnel || return 1
    systemctl restart xray tunnel || return 1
    systemctl is-active --quiet xray &&
        systemctl is-active --quiet tunnel
}
# 适配alpine 守护进程
alpine_openrc_services() {
    cat > /etc/init.d/xray << 'EOF'
#!/sbin/openrc-run

description="Xray service"
command="/etc/xray/xray"
command_args="-c /etc/xray/config.json"
command_background=true
pidfile="/var/run/xray.pid"
EOF

    cat > /etc/init.d/tunnel << 'EOF'
#!/sbin/openrc-run

description="Cloudflare Tunnel"
command="/bin/sh"
command_args="-c '/etc/xray/argo tunnel --url http://localhost:8080 --no-autoupdate --edge-ip-version auto --protocol http2 > /etc/xray/argo.log 2>&1'"
command_background=true
pidfile="/var/run/tunnel.pid"
EOF

    chmod +x /etc/init.d/xray
    chmod +x /etc/init.d/tunnel

    rc-update add xray default
    rc-update add tunnel default

}


get_info() {  
  yellow "正在获取隧道地址并生成订阅，CF 候选检查需要一些时间..."
  IP=$(get_realip)

  isp=$(curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://api.ip.sb/geoip" | tr -d '\n' | awk -F\" '{c="";i="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="isp")i=$(x+2)};if(c&&i)print c"-"i}' | sed 's/ /_/g' || curl -sm 3 -H "User-Agent: Mozilla/5.0" "https://ipapi.co/json" | tr -d '\n' | awk -F\" '{c="";o="";for(x=1;x<=NF;x++){if($x=="country_code")c=$(x+2);if($x=="org")o=$(x+2)};if(c&&o)print c"-"o}' | sed 's/ /_/g' || echo "vps")

  if [ -f "${work_dir}/argo.log" ]; then
      for i in {1..5}; do
          purple "第 $i 次尝试获取ArgoDoamin中..."
          argodomain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' "${work_dir}/argo.log")
          [ -n "$argodomain" ] && break
          sleep 2
      done
  else
      restart_argo
      sleep 6
      argodomain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' "${work_dir}/argo.log")
  fi

  green "\nArgoDomain：${purple}$argodomain${re}\n"

  cat > ${work_dir}/url.txt <<EOF
vless://${UUID}@${IP}:${GRPC_PORT}?encryption=none&security=reality&sni=www.iij.ad.jp&fp=chrome&pbk=${public_key}&type=grpc&authority=www.iij.ad.jp&serviceName=grpc&mode=gun#${isp}

vless://${UUID}@${IP}:${XHTTP_PORT}?encryption=none&security=reality&sni=www.nazhumi.com&fp=chrome&pbk=${public_key}&allowInsecure=1&type=xhttp&mode=auto#${isp}

vless://${UUID}@${CFIP}:${CFPORT}?encryption=none&security=tls&sni=${argodomain}&fp=chrome&type=ws&host=${argodomain}&path=%2Fvless-argo%3Fed%3D2560#${isp}

vmess://$(echo "{ \"v\": \"2\", \"ps\": \"${isp}\", \"add\": \"${CFIP}\", \"port\": \"${CFPORT}\", \"id\": \"${UUID}\", \"aid\": \"0\", \"scy\": \"none\", \"net\": \"ws\", \"type\": \"none\", \"host\": \"${argodomain}\", \"path\": \"/vmess-argo?ed=2560\", \"tls\": \"tls\", \"sni\": \"${argodomain}\", \"alpn\": \"\", \"fp\": \"chrome\"}" | base64 -w0)

EOF
dualstack_refresh_links || return 1
echo ""
while IFS= read -r line; do echo -e "${purple}$line"; done < ${work_dir}/url.txt
yellow "\nNAT 主机的 Reality 直连仍需端口映射；订阅服务启用后将显示可用入口。\n"
echo ""
}

# 处理ubuntu系统中没有caddy源的问题
install_caddy () {
if command -v caddy >/dev/null 2>&1; then
    green "caddy 已安装，跳过。"
    return 0
fi
if [ -f /etc/os-release ] && (grep -q "Ubuntu" /etc/os-release || grep -q "Debian GNU/Linux 11" /etc/os-release); then
    purple "安装依赖中...\n"
    apt install -y debian-keyring debian-archive-keyring apt-transport-https
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | tee /etc/apt/trusted.gpg.d/caddy-stable.asc
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list
    rm /etc/apt/trusted.gpg.d/caddy-stable.asc /usr/share/keyrings/caddy-archive-keyring.gpg 2>/dev/null
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor -o /usr/share/keyrings/caddy-archive-keyring.gpg
    echo "deb [signed-by=/usr/share/keyrings/caddy-archive-keyring.gpg] https://dl.cloudsmith.io/public/caddy/stable/deb/debian any-version main" | tee /etc/apt/sources.list.d/caddy-stable.list
    DEBIAN_FRONTEND=noninteractive apt update -y && manage_packages install caddy
else
    manage_packages install caddy 
fi
}

# Only exact, secret-prefixed subscription paths are published.
https_subscription_base() {
    local token="$1" port="$2" domain
    [[ $token =~ ^[A-Za-z0-9_-]+$ ]] && valid_port "$port" || return 1
    domain=$(cf_tunnel_domain) || return 1
    jq -e --arg path "/$token/clash.yaml" --argjson port "$port" '
      any(.inbounds[]; .listen=="127.0.0.1" and
        .protocol=="vless" and .streamSettings.network=="tcp" and
        any(.settings.fallbacks[]?; .path==$path and .dest==("127.0.0.1:"+($port|tostring))))
    ' "$config_dir" >/dev/null 2>&1 || return 1
    printf 'https://%s/%s\n' "$domain" "$token"
}

# Share the existing Tunnel HTTP origin with exact secret subscription paths.
ensure_tunnel_subscription_routes() (
    local token port old_token="${1:-}" stage candidate init changed=0 origin_port attempt
    read_caddy_subscription || return 1
    token=$current_sub_token port=$current_sub_port
    [[ -z $old_token || $old_token =~ ^[A-Za-z0-9_-]+$ ]] || return 1
    stage=$(mktemp -d "$work_dir/.subscription-route.XXXXXX") || return 1
    trap 'rm -rf -- "$stage"' EXIT
    candidate="$stage/config.json"
    jq --arg token "$token" --arg old "$old_token" --argjson port "$port" '
      def paths($t): ["/"+$t,"/"+$t+"/clash.yaml","/"+$t+"/cf-pool.yaml"];
      if any(.inbounds[]; .listen=="127.0.0.1" and .protocol=="vless" and
          .streamSettings.network=="tcp" and (.settings.fallbacks|type)=="array")
      then .inbounds |= map(
        if .listen=="127.0.0.1" and .protocol=="vless" and
          .streamSettings.network=="tcp" and (.settings.fallbacks|type)=="array"
        then .settings.fallbacks |= (
          map(select(.path as $p |
            ((paths($token)+(if $old!="" then paths($old) else [] end))|index($p))==null)) +
          [paths($token)[] | {path:.,dest:("127.0.0.1:"+($port|tostring))}])
        else . end)
      else error("No compatible local Tunnel fallback inbound") end
    ' "$config_dir" > "$candidate" || return 1
    "$work_dir/xray" run -test -format json -config "$candidate" >/dev/null 2>&1 || {
        red "HTTPS 订阅路由未通过核心校验，原配置未修改。" >&2
        return 1
    }
    origin_port=$(jq -er '[.inbounds[] | select(.listen=="127.0.0.1" and
      .protocol=="vless" and .streamSettings.network=="tcp" and
      (.settings.fallbacks|type)=="array")][0].port' "$candidate") || return 1
    valid_port "$origin_port" || return 1
    # Do not restart the core when the effective configuration is unchanged.
    if diff -q <(jq -S . "$config_dir") <(jq -S . "$candidate") >/dev/null; then return 0; fi
    cp -p -- "$config_dir" "$config_dir.before-subscription" || return 1
    chmod 600 "$candidate" && mv -f -- "$candidate" "$config_dir" || return 1
    init=$(service_init_system) || init=""
    if [[ $init == systemd ]]; then
        systemctl restart xray && systemctl is-active --quiet xray && changed=1
    elif [[ $init == openrc ]]; then
        rc-service xray restart && rc-service xray status >/dev/null 2>&1 && changed=1
    fi
    if [[ $changed == 1 ]]; then
        changed=0
        for attempt in 1 2 3 4 5; do
            if curl --noproxy '*' --silent --fail --connect-timeout 1 --max-time 2 \
                --output "$stage/origin.yaml" \
                "http://127.0.0.1:$origin_port/$token/clash.yaml" &&
                cmp -s "$stage/origin.yaml" "$work_dir/clash.yaml"; then
                changed=1
                break
            fi
            [[ $attempt == 5 ]] || sleep 1
        done
    fi
    if [[ $changed != 1 ]]; then
        cp -p -- "$config_dir.before-subscription" "$config_dir"
        if [[ $init == systemd ]]; then systemctl restart xray
        elif [[ $init == openrc ]]; then rc-service xray restart; fi
        red "HTTPS 订阅路由启用失败，已恢复核心配置。" >&2
        return 1
    fi
    green "HTTPS 订阅已接入现有 CF 隧道，不新增公网端口。"
)

repair_subscription_transport() {
    ensure_clash_subscription_route || return 1
    if cf_tunnel_domain >/dev/null 2>&1; then
        ensure_tunnel_subscription_routes "${1:-}" || return 1
    else
        yellow "未找到 CF 隧道域名，保留 HTTP 订阅；需放行/映射订阅端口。" >&2
    fi
}

publish_subscription_urls() {
    local host="${1:-}" port="${2:-80}" token="${3:-}" authority https_base internal_port="${2:-80}"
    port="${SUB_PUBLIC_PORT:-$port}"
    [[ -n $host && $token =~ ^[A-Za-z0-9_-]+$ ]] || return 1
    host="${host#\[}" host="${host%\]}"
    if [[ $host == *:* ]]; then authority="[$host]"; else authority="$host"; fi
    if [[ -n $port && $port != 80 ]]; then
        valid_port "$port" || return 1
        authority="$authority:$port"
    fi
    https_base=$(https_subscription_base "$token" "$internal_port") || https_base=""
    if [[ -n $https_base ]]; then
        green "通用订阅（HTTPS，推荐）：$https_base"
        green "FlClash / Clash Meta 订阅（HTTPS，推荐）：$https_base/clash.yaml"
        yellow "临时 CF 隧道域名重建后可能变化，请通过 hj 查看新地址。"
    fi
    yellow "以下 HTTP 直连订阅仅在公网订阅端口已放行/映射时可用："
    green "通用订阅（HTTP）：http://$authority/$token"
    green "FlClash / Clash Meta 订阅（HTTP）：http://$authority/$token/clash.yaml"
}

read_caddy_subscription() {
    local result
    [[ -f "$caddy_config_path" ]] || return 1
    result=$(awk '
      /^:[0-9]+[[:space:]]*\{/ {
        port=$0; sub(/^:/,"",port); sub(/[[:space:]]*\{.*/,"",port)
      }
      /^[[:space:]]*handle \/[A-Za-z0-9_-]+[[:space:]]*\{/ {
        token=$0; sub(/^[[:space:]]*handle \//,"",token)
        sub(/[[:space:]]*\{.*/,"",token); in_handle=1; is_sub=0
      }
      in_handle && /^[[:space:]]*try_files[[:space:]]+\/sub\.txt[[:space:]]*$/ {is_sub=1}
      in_handle && /^[[:space:]]*\}[[:space:]]*$/ {
        if (is_sub && port != "") {print port,token; exit}
        in_handle=0
      }
    ' "$caddy_config_path")
    read -r current_sub_port current_sub_token <<< "$result"
    valid_port "${current_sub_port:-}" &&
        [[ ${current_sub_token:-} =~ ^[A-Za-z0-9_-]+$ ]]
}

caddy_subscription_ready() {
    local attempt code
    read_caddy_subscription || return 1
    for attempt in 1 2 3 4 5; do
        code=$(curl --noproxy '*' --silent --connect-timeout 1 --max-time 2 \
            --output /dev/null --write-out '%{http_code}' \
            "http://127.0.0.1:$current_sub_port/$current_sub_token/clash.yaml") || code=""
        [[ $code == 200 ]] && return 0
        [[ $attempt == 5 ]] || sleep 1
    done
    red "Caddy 订阅 HTTP 检查失败；服务可能已退出或订阅文件无法读取。" >&2
    return 1
}

commit_caddy_subscription() {
    local candidate="$1" action="${2:-reload}" backup="${caddy_config_path}.before-clash" had_config=0 applied=0
    case "$action" in reload|restart|write) ;; *) rm -f -- "$candidate"; return 1 ;; esac
    if ! caddy validate --config "$candidate" --adapter caddyfile >/dev/null 2>&1; then
        rm -f -- "$candidate"
        red "Caddy 配置验证失败，原配置未改变。" >&2
        return 1
    fi
    if [[ -f "$caddy_config_path" ]]; then
        cp -p -- "$caddy_config_path" "$backup" || { rm -f -- "$candidate"; return 1; }
        had_config=1
    fi
    chmod 644 "$candidate" && mv -f -- "$candidate" "$caddy_config_path" || {
        rm -f -- "$candidate"; return 1;
    }
    case "$action" in
        write) return 0 ;;
        reload) caddy reload --config "$caddy_config_path" --adapter caddyfile >/dev/null 2>&1 &&
                    caddy_subscription_ready && applied=1 ;;
        restart) restart_caddy && applied=1 ;;
    esac
    if [[ $applied != 1 ]]; then
        if [[ $had_config == 1 ]]; then
            if ! cp -p -- "$backup" "$caddy_config_path"; then
                red "Caddy 启用失败，恢复配置失败；请检查备份 $backup。" >&2
                return 1
            fi
            if [[ $action == reload ]]; then
                caddy reload --config "$caddy_config_path" --adapter caddyfile >/dev/null 2>&1 ||
                    red "原配置已恢复，但 Caddy 尚未恢复运行，请检查服务日志。" >&2
            else
                restart_caddy >/dev/null 2>&1 ||
                    red "原配置已恢复，但 Caddy 尚未恢复运行，请检查服务日志。" >&2
            fi
        else
            rm -f -- "$caddy_config_path"
        fi
        red "Caddy 启用失败，配置变更已回滚，未更新订阅地址。" >&2
        return 1
    fi
    return 0
}

ensure_clash_subscription_route() {
    local candidate action="${1:-reload}" output="${2:-}" add_clash=1 add_pool=1
    read_caddy_subscription || {
        red "未识别现有 Caddy 订阅路由，未自动修改用户配置。" >&2
        return 1
    }
    if grep -Eq "^[[:space:]]*handle /${current_sub_token}/clash[.]yaml[[:space:]]*\\{" "$caddy_config_path"; then
        add_clash=0
    fi
    if grep -Eq "^[[:space:]]*handle /${current_sub_token}/cf-pool[.]yaml[[:space:]]*\\{" "$caddy_config_path"; then
        add_pool=0
    fi
    if [[ $add_clash != 1 && $add_pool != 1 ]]; then
        [[ -z $output ]] || cp -p -- "$caddy_config_path" "$output" || return 1
        return 0
    fi
    if [[ -n $output ]]; then
        candidate="$output"
    else
        candidate=$(mktemp "${caddy_config_path}.clash.XXXXXX") || return 1
    fi
    awk -v token="$current_sub_token" -v root="$work_dir" -v add_clash="$add_clash" -v add_pool="$add_pool" '
      $0 ~ "^[[:space:]]*handle /" token "[[:space:]]*\\{" {
        in_subscription=1
        if (add_clash == 1) {
          print "    handle /" token "/clash.yaml {"
          print "        root * " root
          print "        try_files /clash.yaml"
          print "        file_server"
          print "        header Content-Type \"application/yaml; charset=utf-8\""
          print "    }"
        }
        if (add_pool == 1) {
          print "    handle /" token "/cf-pool.yaml {"
          print "        root * " root
          print "        try_files /cf-pool.yaml"
          print "        file_server"
          print "        header Content-Type \"application/yaml; charset=utf-8\""
          print "    }"
        }
        print ""
      }
      in_subscription && /^[[:space:]]*file_server[[:space:]]+browse[[:space:]]*$/ {
        sub(/file_server[[:space:]]+browse/, "file_server")
      }
      {print}
      in_subscription && /^[[:space:]]*\}[[:space:]]*$/ {in_subscription=0}
    ' "$caddy_config_path" > "$candidate" || { rm -f -- "$candidate"; return 1; }
    [[ -z $output ]] || return 0
    commit_caddy_subscription "$candidate" "$action"
}

update_caddy_subscription() {
    local token="$1" port="$2" candidate staged old_token old_port
    [[ $token =~ ^[A-Za-z0-9_-]+$ ]] && valid_port "$port" || return 1
    read_caddy_subscription || return 1
    old_token="$current_sub_token" old_port="$current_sub_port"
    staged=$(mktemp "${caddy_config_path}.routes.XXXXXX") || return 1
    ensure_clash_subscription_route write "$staged" || { rm -f -- "$staged"; return 1; }
    candidate=$(mktemp "${caddy_config_path}.update.XXXXXX") || { rm -f -- "$staged"; return 1; }
    awk -v old="$old_token" -v new="$token" -v oldport="$old_port" -v newport="$port" '
      $0 ~ "^:" oldport "[[:space:]]*\\{" {sub("^:" oldport, ":" newport)}
      $0 ~ "^[[:space:]]*handle /" old "([[:space:]]*\\{|/(clash|cf-pool)[.]yaml[[:space:]]*\\{)" {
        sub("handle /" old, "handle /" new)
      }
      {print}
    ' "$staged" > "$candidate" || { rm -f -- "$staged" "$candidate"; return 1; }
    rm -f -- "$staged"
    commit_caddy_subscription "$candidate" restart || return 1
    if [[ -s "$config_dir" ]] && cf_tunnel_domain >/dev/null 2>&1; then
        if ! ensure_tunnel_subscription_routes "$old_token"; then
            cp -p -- "${caddy_config_path}.before-clash" "$caddy_config_path" &&
                restart_caddy || red "订阅入口回滚失败，请检查 Caddy 服务。" >&2
            return 1
        fi
    fi
}

# caddy订阅配置
add_caddy_conf() {
local candidate
candidate=$(mktemp "${caddy_config_path}.install.XXXXXX") || return 1
    cat > "$candidate" << EOF
{
    auto_https off
    log {
        output stderr
    }
}

:$PORT {
    handle /$password/cf-pool.yaml {
        root * /etc/xray
        try_files /cf-pool.yaml
        file_server
        header Content-Type "application/yaml; charset=utf-8"
    }

    handle /$password/clash.yaml {
        root * /etc/xray
        try_files /clash.yaml
        file_server
        header Content-Type "application/yaml; charset=utf-8"
    }

    handle /$password {
        root * /etc/xray
        try_files /sub.txt
        file_server
        header Content-Type "text/plain; charset=utf-8"
    }

    handle {
        respond "404 Not Found" 404
    }
}
EOF

commit_caddy_subscription "$candidate" restart
}


# 启动 xray
start_xray() {
if [ ${check_xray} -eq 1 ]; then
    yellow "\n正在启动 ${server_name} 服务\n" 
    if [ -f /etc/alpine-release ]; then
        rc-service xray start
    else
        systemctl daemon-reload
        systemctl start "${server_name}"
    fi
   if [ $? -eq 0 ]; then
       green "${server_name} 服务已成功启动\n"
   else
       red "${server_name} 服务启动失败\n"
   fi
elif [ ${check_xray} -eq 0 ]; then
    yellow "xray 正在运行\n"
    sleep 1
    menu
else
    yellow "xray 尚未安装!\n"
    sleep 1
    menu
fi
}

# 停止 xray
stop_xray() {
if [ ${check_xray} -eq 0 ]; then
   yellow "\n正在停止 ${server_name} 服务\n"
    if [ -f /etc/alpine-release ]; then
        rc-service xray stop
    else
        systemctl stop "${server_name}"
    fi
   if [ $? -eq 0 ]; then
       green "${server_name} 服务已成功停止\n"
   else
       red "${server_name} 服务停止失败\n"
   fi

elif [ ${check_xray} -eq 1 ]; then
    yellow "xray 未运行\n"
    sleep 1
    menu
else
    yellow "xray 尚未安装！\n"
    sleep 1
    menu
fi
}

# 重启 xray
restart_xray() {
if [ ${check_xray} -eq 0 ]; then
   yellow "\n正在重启 ${server_name} 服务\n"
    if [ -f /etc/alpine-release ]; then
        rc-service ${server_name} restart
    else
        systemctl daemon-reload
        systemctl restart "${server_name}"
    fi
    if [ $? -eq 0 ]; then
        green "${server_name} 服务已成功重启\n"
    else
        red "${server_name} 服务重启失败\n"
    fi
elif [ ${check_xray} -eq 1 ]; then
    yellow "xray 未运行\n"
    sleep 1
    menu
else
    yellow "xray 尚未安装！\n"
    sleep 1
    menu
fi
}

# 启动 argo
start_argo() {
if [ ${check_argo} -eq 1 ]; then
    yellow "\n正在启动 Argo 服务\n"
    if [ -f /etc/alpine-release ]; then
        rc-service tunnel start
    else
        systemctl daemon-reload
        systemctl start tunnel
    fi
    if [ $? -eq 0 ]; then
        green "Argo 服务已成功重启\n"
    else
        red "Argo 服务重启失败\n"
    fi
elif [ ${check_argo} -eq 0 ]; then
    green "Argo 服务正在运行\n"
    sleep 1
    menu
else
    yellow "Argo 尚未安装！\n"
    sleep 1
    menu
fi
}

# 停止 argo
stop_argo() {
if [ ${check_argo} -eq 0 ]; then
    yellow "\n正在停止 Argo 服务\n"
    if [ -f /etc/alpine-release ]; then
        rc-service stop start
    else
        systemctl daemon-reload
        systemctl stop tunnel
    fi
    if [ $? -eq 0 ]; then
        green "Argo 服务已成功停止\n"
    else
        red "Argo 服务停止失败\n"
    fi
elif [ ${check_argo} -eq 1 ]; then
    yellow "Argo 服务未运行\n"
    sleep 1
    menu
else
    yellow "Argo 尚未安装！\n"
    sleep 1
    menu
fi
}

# 重启 argo
restart_argo() {
if [ ${check_argo} -eq 0 ]; then
    yellow "\n正在重启 Argo 服务\n"
    rm /etc/xray/argo.log 2>/dev/null
    if [ -f /etc/alpine-release ]; then
        rc-service tunnel restart
    else
        systemctl daemon-reload
        systemctl restart tunnel
    fi
    if [ $? -eq 0 ]; then
        green "Argo 服务已成功重启\n"
    else
        red "Argo 服务重启失败\n"
    fi
elif [ ${check_argo} -eq 1 ]; then
    yellow "Argo 服务未运行\n"
    sleep 1
    menu
else
    yellow "Argo 尚未安装！\n"
    sleep 1
    menu
fi
}

# 启动 caddy
start_caddy() {
if command -v caddy &>/dev/null; then
    yellow "\n正在启动 caddy 服务\n"
    if [ -f /etc/alpine-release ]; then
        rc-service caddy start
    else
        systemctl daemon-reload
        systemctl start caddy
    fi
    if [ $? -eq 0 ]; then
        green "caddy 服务已成功启动\n"
    else
        red "caddy 启动失败\n"
    fi
else
    yellow "caddy 尚未安装！\n"
    sleep 1
    menu
fi
}

# 重启 caddy
restart_caddy() {
if command -v caddy &>/dev/null; then
    yellow "\n正在重启 caddy 服务\n"
    if [ -f /etc/alpine-release ]; then
        rc-service caddy restart && rc-service caddy status >/dev/null 2>&1
    else
        systemctl restart caddy && systemctl is-active --quiet caddy
    fi
    if [ $? -eq 0 ] && caddy_subscription_ready; then
        green "caddy 服务已成功重启\n"
    else
        red "caddy 重启失败\n"
        return 1
    fi
else
    yellow "caddy 尚未安装！\n"
    return 1
fi
return 0
}

# 卸载 xray
uninstall_xray() {
   reading "确定要卸载 华锦 吗? (y/n): " choice
   case "${choice}" in
       y|Y)
           yellow "正在卸载 xray"
           remove_cf_maintenance
           if [ -f /etc/alpine-release ]; then
                rc-service xray stop
                rc-service tunnel stop
                rm /etc/init.d/xray /etc/init.d/tunnel
                rc-update del xray default
                rc-update del tunnel default
           else
                # 停止 xray和 argo 服务
                systemctl stop "${server_name}"
                systemctl stop tunnel
                # 禁用 xray 服务
                systemctl disable "${server_name}"
                systemctl disable tunnel

                # 重新加载 systemd
                systemctl daemon-reload || true
            fi
           # 删除配置文件和日志
           local shortcut
           for shortcut in /usr/bin/hj /usr/bin/huajin; do
               if [[ -L "$shortcut" && $(readlink -- "$shortcut") == "$work_dir/huajin.sh" ]]; then
                   rm -f -- "$shortcut"
               fi
           done
           rm -rf "${work_dir}" || true
	       rm -rf /etc/systemd/system/xray.service /etc/systemd/system/tunnel.service 2>/dev/null	
           
           # 卸载caddy
           reading "\n是否卸载 caddy？${green}(卸载请输入 ${yellow}y${re} ${green}回车将跳过卸载caddy) (y/n): ${re}" choice
            case "${choice}" in
                y|Y)
                    manage_packages uninstall caddy
                    ;;
                 *)
                    yellow "取消卸载caddy\n"
                    ;;
            esac

            green "\n华锦 卸载成功\n"
           ;;
       *)
           purple "已取消卸载操作\n"
           ;;
   esac
}

# 创建快捷指令
create_shortcut() {
  local source_script
  source_script=$(readlink -f -- "${BASH_SOURCE[0]}")
  if [[ ! -f "$source_script" || $source_script == /dev/* ]]; then
      red "Run this modified script from a saved file; upstream shortcut not installed."
      return 1
  fi
  if [[ "$source_script" != "$work_dir/huajin.sh" ]]; then
      cp -- "$source_script" "$work_dir/huajin.sh" || return 1
  fi
  chmod 700 "$work_dir/huajin.sh" || return 1
  ln -sf "$work_dir/huajin.sh" /usr/bin/huajin || return 1
  ln -sf "$work_dir/huajin.sh" /usr/bin/hj || return 1
  if [[ -s /usr/bin/huajin && -s /usr/bin/hj ]]; then
    green "\n快捷指令 hj 创建成功，下次 SSH 登录后输入 hj 打开华锦菜单（huajin 仍可用）。\n"
  else
    red "\n快捷指令创建失败\n"
    return 1
  fi
}

# 适配alpine运行argo报错用户组和dns的问题
change_hosts() {
    sh -c 'echo "0 0" > /proc/sys/net/ipv4/ping_group_range'
    sed -i '1s/.*/127.0.0.1   localhost/' /etc/hosts
    sed -i '2s/.*/::1         localhost/' /etc/hosts
}

# 变更配置
change_config() {
clear
echo ""
green "1. 修改UUID"
skyblue "------------"
green "2. 修改grpc-reality端口"
skyblue "------------"
green "3. 修改xhttp-reality端口"
skyblue "------------"
green "4. 修改reality节点伪装域名"
skyblue "------------"
purple "${purple}0. 返回主菜单"
skyblue "------------"
reading "请输入选择: " choice
case "${choice}" in
    1)
        reading "\n请输入新的UUID: " new_uuid
        [ -z "$new_uuid" ] && new_uuid=$(cat /proc/sys/kernel/random/uuid) && green "\n生成的UUID为：$new_uuid"
        sed -i "s/[a-fA-F0-9]\{8\}-[a-fA-F0-9]\{4\}-[a-fA-F0-9]\{4\}-[a-fA-F0-9]\{4\}-[a-fA-F0-9]\{12\}/$new_uuid/g" $config_dir
        restart_xray
        sed -i "s/[a-fA-F0-9]\{8\}-[a-fA-F0-9]\{4\}-[a-fA-F0-9]\{4\}-[a-fA-F0-9]\{4\}-[a-fA-F0-9]\{12\}/$new_uuid/g" $client_dir
        content=$(cat "$client_dir")
        vmess_urls=$(grep -o 'vmess://[^ ]*' "$client_dir")
        vmess_prefix="vmess://"
        for vmess_url in $vmess_urls; do
            encoded_vmess="${vmess_url#"$vmess_prefix"}"
            decoded_vmess=$(echo "$encoded_vmess" | base64 --decode)
            updated_vmess=$(echo "$decoded_vmess" | jq --arg new_uuid "$new_uuid" '.id = $new_uuid')
            encoded_updated_vmess=$(echo "$updated_vmess" | base64 | tr -d '\n')
            new_vmess_url="$vmess_prefix$encoded_updated_vmess"
            content=$(echo "$content" | sed "s|$vmess_url|$new_vmess_url|")
        done
        echo "$content" > "$client_dir"
        base64 -w0 $client_dir > /etc/xray/sub.txt
        while IFS= read -r line; do yellow "$line"; done < $client_dir
        green "\nUUID已修改为：${purple}${new_uuid}${re} ${green}请更新订阅或手动更改所有节点的UUID${re}\n"
        ;;
    2)
        reading "\n请输入grpc-reality端口 (回车跳过将使用随机端口): " new_port
        [ -z "$new_port" ] && new_port=$(shuf -i 2000-65000 -n 1)
        until [[ -z $(lsof -iTCP:$new_port -sTCP:LISTEN 2>/dev/null) ]]; do
            if [[ -n $(lsof -iTCP:$new_port -sTCP:LISTEN 2>/dev/null) ]]; then
                echo -e "${red}${new_port}端口已经被其他程序占用，请更换端口重试${re}"
                reading "请输入新的订阅端口(1-65535):" new_port
                [[ -z $new_port ]] && new_port=$(shuf -i 2000-65000 -n 1)
            fi
        done
        jq --argjson port "$new_port" '(.inbounds[] | select(.streamSettings.network=="grpc" and .streamSettings.security=="reality") | .port)=$port' "$config_dir" > "$config_dir.tmp" &&
            chmod 600 "$config_dir.tmp" && mv "$config_dir.tmp" "$config_dir"
        restart_xray
        sed -i '1s/\(vless:\/\/[^@]*@[^:]*:\)[0-9]\{1,\}/\1'"$new_port"'/' $client_dir
        base64 -w0 $client_dir > /etc/xray/sub.txt
        while IFS= read -r line; do yellow "$line"; done < ${work_dir}/url.txt
        green "\nGRPC-reality端口已修改成：${purple}$new_port${re} ${green}请更新订阅或手动更改grpc-reality节点端口${re}\n"
        ;;
    3)
        reading "\n请输入xhttp-reality端口 (回车跳过将使用随机端口): " new_port
        [ -z "$new_port" ] && new_port=$(shuf -i 2000-65000 -n 1)
        until [[ -z $(lsof -iTCP:$new_port -sTCP:LISTEN 2>/dev/null) ]]; do
            if [[ -n $(lsof -iTCP:$new_port -sTCP:LISTEN 2>/dev/null) ]]; then
                echo -e "${red}${new_port}端口已经被其他程序占用，请更换端口重试${re}"
                reading "请输入新的订阅端口(1-65535):" new_port
                [[ -z $new_port ]] && new_port=$(shuf -i 2000-65000 -n 1)
            fi
        done
        jq --argjson port "$new_port" '(.inbounds[] | select(.streamSettings.network=="xhttp" and .streamSettings.security=="reality") | .port)=$port' "$config_dir" > "$config_dir.tmp" &&
            chmod 600 "$config_dir.tmp" && mv "$config_dir.tmp" "$config_dir"
        restart_xray
        sed -i '3s/\(vless:\/\/[^@]*@[^:]*:\)[0-9]\{1,\}/\1'"$new_port"'/' $client_dir
        base64 -w0 $client_dir > /etc/xray/sub.txt
        while IFS= read -r line; do yellow "$line"; done < ${work_dir}/url.txt
        green "\nxhttp-reality端口已修改成：${purple}$new_port${re} ${green}请更新订阅或手动更改xhttp-reality节点端口${re}\n"
        ;;
    4)  
        clear
        green "\n1. bgk.jp\n\n2. www.joom.com\n\n3. www.stengg.com\n\n4. www.nazhumi.com\n"  
        reading "\n请输入新的Reality伪装域名(可自定义输入,回车留空将使用默认1): " new_sni
            if [ -z "$new_sni" ]; then    
                new_sni="bgk.jp"
            elif [[ "$new_sni" == "1" ]]; then
                new_sni="bgk.jp"
            elif [[ "$new_sni" == "2" ]]; then
                new_sni="www.joom.com"
            elif [[ "$new_sni" == "3" ]]; then
                new_sni="www.stengg.com"
            elif [[ "$new_sni" == "4" ]]; then
                new_sni="www.nazhumi.com"
            else
                new_sni="$new_sni"
            fi
            jq --arg new_sni "$new_sni" '(.inbounds[] | select(.streamSettings.network=="grpc" and .streamSettings.security=="reality") | .streamSettings.realitySettings) |= (.dest=($new_sni+":443") | .serverNames=[$new_sni])' "$config_dir" > "$config_dir.tmp" &&
                chmod 600 "$config_dir.tmp" && mv "$config_dir.tmp" "$config_dir"
            restart_xray 
            sed -i "1s/\(vless:\/\/[^\?]*\?\([^\&]*\&\)*sni=\)[^&]*/\1$new_sni/" $client_dir
            sed -i "1s/\(vless:\/\/[^\?]*\?\([^\&]*\&\)*authority=\)[^&]*/\1$new_sni/" $client_dir
            base64 -w0 $client_dir > /etc/xray/sub.txt
            while IFS= read -r line; do yellow "$line"; done < ${work_dir}/url.txt
            echo ""
            green "\nReality sni已修改为：${purple}${new_sni}${re} ${green}请更新订阅或手动更改reality节点的sni域名${re}\n"
        ;; 
    0)  menu ;;
    *)  read "无效的选项！" ;; 
esac
detect_dualstack && dualstack_refresh_links
}

disable_open_sub() {
if [ ${check_xray} -eq 0 ]; then
    clear
    echo ""
    green "1. 关闭节点订阅"
    skyblue "------------"
    green "2. 开启节点订阅"
    skyblue "------------"
    green "3. 更换订阅端口"
    skyblue "------------"
    purple "4. 返回主菜单"
    skyblue "------------"
    reading "请输入选择: " choice
    case "${choice}" in
        1)
            if command -v caddy &>/dev/null; then
                if [ -f /etc/alpine-release ]; then
                    rc-service caddy status | grep -q "started" && rc-service caddy stop || red "caddy not running"
                else 
                    [ "$(systemctl is-active caddy)" = "active" ] && systemctl stop caddy || red "ngixn not running"
                fi
            else
                yellow "caddy is not installed"
            fi

            green "\n已关闭节点订阅\n"     
            ;; 
        2)
            server_ip=$(get_realip)
            password=$(openssl rand -hex 16) || return 1
            [[ $password =~ ^[0-9a-f]{32}$ ]] || return 1
            read_caddy_subscription || return 1
            sub_port="$current_sub_port"
            update_caddy_subscription "$password" "$sub_port" || return 1
            detect_dualstack && dualstack_refresh_links || return 1
            green "\n已开启节点订阅\n"
            publish_subscription_urls "$server_ip" "$sub_port" "$password"
            ;; 

        3)
            reading "请输入新的订阅端口(1-65535):" sub_port
            [ -z "$sub_port" ] && sub_port=$(shuf -i 2000-65000 -n 1)
            valid_port "$sub_port" || { red "无效订阅端口"; return 1; }
            until [[ -z $(lsof -iTCP:$sub_port -sTCP:LISTEN 2>/dev/null) ]]; do
                if [[ -n $(lsof -iTCP:$sub_port -sTCP:LISTEN 2>/dev/null) ]]; then
                    echo -e "${red}${new_port}端口已经被其他程序占用，请更换端口重试${re}"
                    reading "请输入新的订阅端口(1-65535):" sub_port
                    [[ -z $sub_port ]] && sub_port=$(shuf -i 2000-65000 -n 1)
                fi
            done
            read_caddy_subscription || return 1
            path="$current_sub_token"
            update_caddy_subscription "$path" "$sub_port" || return 1
            server_ip=$(get_realip)
            detect_dualstack && dualstack_refresh_links || return 1
            green "\n订阅端口更换成功\n"
            publish_subscription_urls "$server_ip" "$sub_port" "$path"
            ;; 
        4)  menu ;; 
        *)  red "无效的选项！" ;;
    esac
else
    yellow "华锦 尚未安装！"
    sleep 1
    menu
fi
}

# xray 管理
manage_xray() {
    green "1. 启动xray服务"
    skyblue "-------------------"
    green "2. 停止xray服务"
    skyblue "-------------------"
    green "3. 重启xray服务"
    skyblue "-------------------"
    purple "4. 返回主菜单"
    skyblue "------------"
    reading "\n请输入选择: " choice
    case "${choice}" in
        1) start_xray ;;  
        2) stop_xray ;;
        3) restart_xray ;;
        4) menu ;;
        *) red "无效的选项！" ;;
    esac
}

# Argo 管理
manage_argo() {
if [ ${check_argo} -eq 2 ]; then
    yellow "Argo 尚未安装！"
    sleep 1
    menu
else
    clear
    echo ""
    green "1. 启动Argo服务"
    skyblue "------------"
    green "2. 停止Argo服务"
    skyblue "------------"
    green "3. 添加Argo固定隧道"
    skyblue "----------------"
    green "4. 切换回Argo临时隧道"
    skyblue "------------------"
    green "5. 重新获取Argo临时域名"
    skyblue "-------------------"
    purple "6. 返回主菜单"
    skyblue "-----------"
    reading "\n请输入选择: " choice
    case "${choice}" in
        1)  start_argo ;;
        2)  stop_argo ;; 
        3)
            clear
            yellow "\n固定隧道可为json或token，固定隧道端口为8080，自行在cf后台设置\n\njson在f佬维护的站点里获取，获取地址：${purple}https://fscarmen.cloudflare.now.cc${re}\n"
            reading "\n请输入你的argo域名: " argo_domain
            green "你的Argo域名为：$argo_domain"
            ArgoDomain=$argo_domain
            reading "\n请输入你的argo密钥(token或json): " argo_auth
            if [[ $argo_auth =~ TunnelSecret ]]; then
                echo $argo_auth > ${work_dir}/tunnel.json
                cat > ${work_dir}/tunnel.yml << EOF
tunnel: $(cut -d\" -f12 <<< "$argo_auth")
credentials-file: ${work_dir}/tunnel.json
protocol: http2
                                           
ingress:
  - hostname: $ArgoDomain
    service: http://localhost:8080
    originRequest:
      noTLSVerify: true
  - service: http_status:404
EOF
                if [ -f /etc/alpine-release ]; then
                    sed -i '/^command_args=/c\command_args="-c '\''/etc/xray/argo tunnel --edge-ip-version auto --config /etc/xray/tunnel.yml run 2>&1'\''"' /etc/init.d/tunnel
                else
                    sed -i '/^ExecStart=/c ExecStart=/bin/sh -c "/etc/xray/argo tunnel --edge-ip-version auto --config /etc/xray/tunnel.yml run 2>&1"' /etc/systemd/system/tunnel.service
                fi
                restart_argo
                change_argo_domain
            elif [[ $argo_auth =~ ^[A-Z0-9a-z=]{120,250}$ ]]; then
                if [ -f /etc/alpine-release ]; then
                    sed -i "/^command_args=/c\command_args=\"-c '/etc/xray/argo tunnel --edge-ip-version auto --no-autoupdate --protocol http2 run --token $argo_auth 2>&1'\"" /etc/init.d/tunnel
                else

                    sed -i '/^ExecStart=/c ExecStart=/bin/sh -c "/etc/xray/argo tunnel --edge-ip-version auto --no-autoupdate --protocol http2 run --token '$argo_auth' 2>&1"' /etc/systemd/system/tunnel.service
                fi
                restart_argo
                change_argo_domain
            else
                yellow "你输入的argo域名或token不匹配，请重新输入"
                manage_argo            
            fi
            ;; 
        4)
            clear
            if [ -f /etc/alpine-release ]; then
                alpine_openrc_services
            else
                main_systemd_services
            fi
            get_quick_tunnel
            change_argo_domain 
            ;; 

        5)  
            if [ -f /etc/alpine-release ]; then
                if grep -Fq -- '--url http://localhost:8080' /etc/init.d/tunnel; then
                    get_quick_tunnel
                    change_argo_domain 
                else
                    yellow "当前使用固定隧道，无法获取临时隧道"
                    sleep 2
                    menu
                fi
            else
                if grep -q 'ExecStart=.*--url http://localhost:8080' /etc/systemd/system/tunnel.service; then
                    get_quick_tunnel
                    change_argo_domain 
                else
                    yellow "当前使用固定隧道，无法获取临时隧道"
                    sleep 2
                    menu
                fi
            fi 
            ;; 
        6)  menu ;; 
        *)  red "无效的选项！" ;;
    esac
fi
}

# 获取argo临时隧道
get_quick_tunnel() {
restart_argo
yellow "获取临时argo域名中，请稍等...\n"
sleep 3
if [ -f /etc/xray/argo.log ]; then
  for i in {1..5}; do
      get_argodomain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' /etc/xray/argo.log)
      [ -n "$get_argodomain" ] && break
      sleep 2
  done
else
  restart_argo
  sleep 6
  get_argodomain=$(sed -n 's|.*https://\([^/]*trycloudflare\.com\).*|\1|p' /etc/xray/argo.log)
fi
green "ArgoDomain：${purple}$get_argodomain${re}\n"
ArgoDomain=$get_argodomain
}

# 更新Argo域名到订阅
change_argo_domain() {
    detect_dualstack || return 1
    dualstack_refresh_links || return 1
    while IFS= read -r line; do echo -e "${purple}$line"; done < "$client_dir"
    green "\nCF域名已同步到全部IPv4/IPv6节点、通用订阅及FlClash订阅，请更新客户端订阅。\n"
}

# 查看节点信息和订阅链接
check_nodes() {
if [ ${check_xray} -eq 0 ]; then
    repair_subscription_transport || return 1
    detect_dualstack && dualstack_refresh_links || return 1
    while IFS= read -r line; do purple "${purple}$line"; done < ${work_dir}/url.txt
    server_ip=$(get_realip)
    read_caddy_subscription || return 1
    publish_subscription_urls "$server_ip" "$current_sub_port" "$current_sub_token"
else 
    yellow "华锦 尚未安装或未运行,请先安装或启动华锦"
    sleep 1
    menu
fi
}

# 捕获 Ctrl+C 信号
trap 'red "已取消操作"; exit' INT

# Terminal-only decoration: no background jobs or network probes.
panel_style() {
    HJ_RESET="" HJ_BOLD="" HJ_DIM="" HJ_CYAN="" HJ_GREEN="" HJ_AMBER="" HJ_RED="" HJ_BLUE="" HJ_COMMAND=""
    HJ_COLOR=0
    if [[ -z ${NO_COLOR+x} && ${TERM:-dumb} != dumb ]] &&
       { [[ -t 1 ]] || [[ ${HUAJIN_COLOR:-auto} == always ]]; }; then
        HJ_COLOR=1
        HJ_RESET=$'\033[0m' HJ_BOLD=$'\033[1m' HJ_DIM=$'\033[2m'
        HJ_CYAN=$'\033[96m' HJ_GREEN=$'\033[92m' HJ_AMBER=$'\033[93m'
        HJ_RED=$'\033[91m' HJ_BLUE=$'\033[94m'
        HJ_COMMAND=$'\033[1;30;106m'
    fi
    HJ_WIDTH="${COLUMNS:-68}"
    [[ $HJ_WIDTH =~ ^[0-9]{1,3}$ ]] || HJ_WIDTH=68
    (( HJ_WIDTH <= 68 )) || HJ_WIDTH=68
    (( HJ_WIDTH >= 28 )) || HJ_WIDTH=28
}

panel_rainbow() {
    local text="$1" offset="${2:-0}" i index
    local -a colors=(91 93 92 96 94 95 97)
    if [[ $HJ_COLOR != 1 ]]; then printf '%s' "$text"; return 0; fi
    for ((i=0; i<${#text}; i++)); do
        index=$(((i + offset) % ${#colors[@]}))
        printf '\033[1;%sm%s' "${colors[index]}" "${text:i:1}"
    done
    printf '%s' "$HJ_RESET"
}

panel_rule() {
    local i
    printf '  %s' "$HJ_DIM"
    for ((i=0; i<HJ_WIDTH-4; i++)); do printf '─'; done
    printf '%s\n' "$HJ_RESET"
}

panel_intro() {
    panel_style
    [[ $HJ_COLOR == 1 && -t 0 && -t 1 && ${HUAJIN_ANIMATION:-1} != 0 ]] || return 0
    local frame
    # A bounded shimmer finishes before the input prompt is shown.
    for ((frame=0; frame<10; frame++)); do
        printf '\r  '
        panel_rainbow 'H U A J I N   /   华 锦' "$frame"
        sleep 0.045
    done
    printf '\r\033[2K'
}

panel_service() {
    local label="$1" state="$2" text tone
    case "$state" in
        0) text="运行中"; tone="$HJ_GREEN" ;;
        1) text="已停止"; tone="$HJ_AMBER" ;;
        *) text="未安装"; tone="$HJ_DIM" ;;
    esac
    printf '%s%s%s %s● %s%s' "$HJ_DIM" "$label" "$HJ_RESET" "$tone" "$text" "$HJ_RESET"
}

panel_item() {
    local key="$1" label="$2" tone="${3:-$HJ_CYAN}" suffix="${4:-}"
    printf '  %s%2s%s  %s%s%s' "$tone" "$key" "$HJ_RESET" "$HJ_BOLD" "$label" "$HJ_RESET"
    [[ -z $suffix ]] || printf '  %s%s%s' "$HJ_DIM" "$suffix" "$HJ_RESET"
    printf '\n'
}

render_main_panel() {
    panel_style
    printf '\n'
    panel_rule
    printf '  '; panel_rainbow 'H U A J I N'; printf '\n'
    if (( HJ_WIDTH >= 58 )); then
        printf '  %s%s华 锦%s  %s/ IPv4 · IPv6 双栈控制台%s\n' \
            "$HJ_BOLD" "$HJ_CYAN" "$HJ_RESET" "$HJ_DIM" "$HJ_RESET"
    else
        printf '  %s%s华 锦%s\n  %sIPv4 / IPv6 双栈控制台%s\n' \
            "$HJ_BOLD" "$HJ_CYAN" "$HJ_RESET" "$HJ_DIM" "$HJ_RESET"
    fi
    panel_rule
    printf '  '; panel_service Xray "${check_xray:-2}"
    if (( HJ_WIDTH >= 58 )); then printf '    '; else printf '\n  '; fi
    panel_service Argo "${check_argo:-2}"
    if (( HJ_WIDTH >= 58 )); then printf '    '; else printf '\n  '; fi
    panel_service 订阅 "${check_caddy:-2}"
    printf '\n'
    panel_rule
    printf '  %s01 / 部署与服务%s\n' "$HJ_DIM" "$HJ_RESET"
    panel_item 1 '安装华锦' "$HJ_GREEN"
    panel_item 3 '华锦服务管理'
    panel_item 4 'Argo 隧道管理'
    printf '\n  %s02 / 节点与订阅%s\n' "$HJ_DIM" "$HJ_RESET"
    panel_item 5 '查看节点与订阅'
    panel_item 6 '修改节点配置'
    panel_item 7 '管理节点订阅'
    panel_item 10 'IPv4 / IPv6 自动检测'
    printf '\n  %s03 / 维护与工具%s\n' "$HJ_DIM" "$HJ_RESET"
    panel_item 11 '清理防火墙 · 保留 NAT' "$HJ_AMBER"
    if (( HJ_WIDTH >= 58 )); then
        panel_item 8 'SSH 综合工具箱' "$HJ_DIM" '未启用'
        panel_item 9 'Sing-box 四合一' "$HJ_DIM" '未启用'
    else
        panel_item 8 'SSH 工具箱（未启用）' "$HJ_DIM"
        panel_item 9 'Sing-box（未启用）' "$HJ_DIM"
    fi
    panel_item 2 '卸载华锦' "$HJ_RED"
    panel_rule
    panel_item 0 '退出面板' "$HJ_BLUE"
    panel_rule
    if (( HJ_WIDTH >= 58 )); then
        printf '  %s下次 SSH 登录%s  →  %s hj %s  %s打开华锦面板%s\n\n' \
            "$HJ_AMBER" "$HJ_RESET" "$HJ_COMMAND" "$HJ_RESET" "$HJ_DIM" "$HJ_RESET"
    else
        printf '  %s下次 SSH 登录%s\n  输入 %s hj %s 打开华锦面板\n\n' \
            "$HJ_AMBER" "$HJ_RESET" "$HJ_COMMAND" "$HJ_RESET"
    fi
    printf '  %s选择%s %s>%s ' "$HJ_BOLD" "$HJ_RESET" "$HJ_CYAN" "$HJ_RESET"
}

# 主菜单
menu() {
panel_intro
while true; do
   check_xray=0; check_xray &>/dev/null || check_xray=$?
   check_caddy=0; check_caddy &>/dev/null || check_caddy=$?
   check_argo=0; check_argo &>/dev/null || check_argo=$?
   if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then clear; fi
   render_main_panel
   read -r choice || return 0
   echo ""
   case "${choice}" in
        1)  
            if [ ${check_xray} -eq 0 ] && [[ -s "$work_dir/clash.yaml" ]] &&
               read_caddy_subscription && caddy_subscription_ready; then
                repair_subscription_transport &&
                    detect_dualstack && dualstack_refresh_links || {
                    red "订阅修复失败，节点密钥未更换，请查看上方错误。"
                    continue
                }
                create_shortcut || continue
                server_ip=$(get_realip)
                publish_subscription_urls "$server_ip" "$current_sub_port" "$current_sub_token"
                yellow "华锦 已经安装，已检查并修复订阅入口。"
            else
                install_init=$(service_init_system) || {
                    red "未发现可用的 systemd/OpenRC，停止安装，尚未修改防火墙。"
                    continue
                }
                yellow "[1/5] 检查安装依赖，已安装的直接跳过..."
                install_caddy &&
                    manage_packages install jq unzip iptables openssl coreutils lsof iproute2 || {
                    red "依赖安装失败，请检查上方包管理器错误后重试。"
                    continue
                }
                yellow "正在检测 IPv4/IPv6..."
                detect_dualstack || continue
                if [[ -s "$config_dir" ]]; then
                    resume_xray_install || {
                        red "现有配置无法恢复，已保留原文件，请检查核心配置。"
                        continue
                    }
                else
                    install_xray || {
                    red "华锦安装未完成：核心下载、配置或防火墙步骤失败，尚未进入服务创建；请查看上方错误。"
                    continue
                    }
                fi

                yellow "[4/5] 启动华锦与隧道服务..."
                if [[ $install_init == systemd ]]; then
                    main_systemd_services || {
                        red "服务启动失败：请查看 journalctl -u xray -u tunnel -n 30。"
                        continue
                    }
                elif [[ $install_init == openrc ]]; then
                    alpine_openrc_services || continue
                    change_hosts
                    rc-service xray restart && rc-service tunnel restart || {
                        red "华锦或隧道服务启动失败，请查看上方错误。"
                        continue
                    }
                else
                    echo "Unsupported init system"
                    exit 1 
                fi

                sleep 3
                yellow "[5/5] 生成节点与订阅..."
                get_info || { red "节点订阅生成失败，未继续发布。"; continue; }
                add_caddy_conf || { red "订阅服务启用失败，未启动自动维护。"; continue; }
                repair_subscription_transport && dualstack_refresh_links || {
                    red "订阅入口启用失败，节点已保留，请重试菜单 1。"
                    continue
                }
                read_caddy_subscription &&
                    publish_subscription_urls "$IP" "$current_sub_port" "$current_sub_token"
                if [[ $install_init == systemd ]]; then
                    systemctl enable caddy || yellow "订阅服务已启动，但设置开机启动失败。"
                else
                    rc-update add caddy default || yellow "订阅服务已启动，但设置开机启动失败。"
                fi
                create_shortcut || continue
                enable_cf_maintenance || red "节点已安装，但自动维护未启用，请检查初始化环境。"
                green "华锦安装完成。"
            fi
           ;;
        2) uninstall_xray ;;
        3) manage_xray ;;
        4) manage_argo ;;
        5) check_nodes ;;
        6) change_config ;;
        7) disable_open_sub ;;
        8) yellow "此版本未启用外部 SSH 工具箱。" ;;
        9) yellow "此版本未启用外部四合一安装，请单独安装其他代理核心。" ;;
        10) dualstack_existing ;;
        11) clear_firewall_rules ;;
        0) exit 0 ;;
        *) red "无效的选项，请输入 0 到 11" ;; 
   esac
   read -n 1 -s -r -p $'\033[1;91m按任意键继续...\033[0m' || return 0
done
}
if [[ ${HUAJIN_LIBRARY_ONLY:-0} != 1 ]]; then
    load_cf_maintenance_settings || { red "CF 维护配置无效，未继续执行。"; exit 1; }
    if [[ ${1:-} == --cf-status ]]; then
        show_cf_maintenance_status
        exit $?
    elif [[ ${1:-} == --maintain-cf ]]; then
        maintain_cf_subscription
        exit $?
    fi
    menu
fi
