#!/usr/bin/env bash
# Offline download/rollback checks; all fetched binaries and services are mocks.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${1:-$HERE/huajin.sh}"
ROOT="$(cd -- "${TMPDIR:-/tmp}" && pwd)"
TEST_DIR="$(mktemp -d "$ROOT/xray-download-test.XXXXXX")"
cleanup() {
    case "$TEST_DIR" in
        "$ROOT"/xray-download-test.*) [[ -L "$TEST_DIR" ]] || rm -rf -- "$TEST_DIR" ;;
        *) echo "Refusing unexpected cleanup target." >&2 ;;
    esac
}
trap cleanup EXIT
export UUID=11111111-1111-4111-8111-111111111111 PORT=30000
export HUAJIN_LIBRARY_ONLY=1
source "$SCRIPT"
work_dir="$TEST_DIR/work"
config_dir="$work_dir/config.json"
mkdir "$work_dir"
printf 'original configuration\n' > "$config_dir"
ARCH=amd64 ARCH_ARG=64 MODE=ok
clear() { :; }
clear_firewall_rules() { echo "FAIL: firewall reached." >&2; return 99; }

reset_originals() {
    local file
    for file in xray argo qrencode; do
        printf 'old-%s\n' "$file" > "$work_dir/$file"
    done
}
assert_originals() {
    local file
    for file in xray argo qrencode; do
        [[ $(cat "$work_dir/$file") == "old-$file" ]]
    done
    [[ $(cat "$config_dir") == 'original configuration' ]]
    [[ -z $(find "$work_dir" -maxdepth 1 -name '.download.*' -print) ]]
}
curl() {
    local out="" url="" args="$*"
    [[ $args == *--noproxy* && $args == *-fL* && $args == *--progress-bar* && $args == *--max-time* &&
       $args == *--connect-timeout* && $args == *--retry* ]] || return 98
    while (($#)); do
        case "$1" in
            -o) out="$2"; shift 2 ;;
            https://*) url="$1"; shift ;;
            *) shift ;;
        esac
    done
    [[ $MODE != download_fail ]] || return 22
    case "$url" in
        *Xray-linux*) printf 'mock zip\n' > "$out" ;;
        *qrencode-linux*)
            if [[ $MODE == qr_bad ]]; then printf '<html>bad</html>' > "$out"
            else printf '\177ELFmock' > "$out"; fi ;;
        *cloudflared-linux*)
            printf '#!/usr/bin/env bash\n' > "$out"
            if [[ $MODE == argo_bad ]]; then printf 'exit 1\n' >> "$out"
            else printf 'echo "cloudflared version test"\n' >> "$out"; fi ;;
        *) return 97 ;;
    esac
}
unzip() {
    [[ $MODE != archive_bad ]] || return 9
    case "$1" in
        -tq) return 0 ;;
        -p)
            printf '#!/usr/bin/env bash\n'
            if [[ $MODE == core_bad ]]; then
                printf 'exit 1\n'
            elif [[ $MODE == key_bad ]]; then
                printf '[[ $1 == version ]] && { echo "Xray test"; exit 0; }; exit 1\n'
            else
                printf 'case "$1" in version) echo "Xray test";; x25519) printf "PrivateKey: private\\nPassword: public\\n";; *) exit 1;; esac\n'
            fi ;;
        *) return 96 ;;
    esac
}
mv() {
    local parent="${3%/*}"
    if [[ $MODE == commit_bad && ${3##*/} == argo && ${parent##*/} == .download.* ]]; then
        return 8
    fi
    command mv "$@"
}

for MODE in download_fail archive_bad core_bad argo_bad key_bad qr_bad commit_bad; do
    reset_originals
    if install_xray_binaries >/dev/null 2>&1; then
        echo "FAIL: $MODE was accepted." >&2
        exit 1
    fi
    assert_originals
    echo "PASS: $MODE leaves all prior binaries/configuration intact."
done

MODE=download_fail
if install_xray >/dev/null 2>&1; then
    echo "FAIL: installation ignored a download failure." >&2
    exit 1
fi
assert_originals
echo "PASS: full installation stops before firewall/configuration mutation."

MODE=ok
install_xray_binaries
[[ $("$work_dir/xray" version) == 'Xray test' ]]
[[ $("$work_dir/argo" --version) == 'cloudflared version test' ]]
[[ $(cat "$config_dir") == 'original configuration' ]]
[[ -z $(find "$work_dir" -maxdepth 1 -name '.download.*' -print) ]]
echo "PASS: all validated binaries replace their prior versions and staging is removed."
MODE=download_fail
install_xray_binaries
echo "PASS: valid installed binaries are reused without network downloads."
if HUAJIN_FORCE_DOWNLOAD=1 install_xray_binaries >/dev/null 2>&1; then
    echo "FAIL: forced download was skipped." >&2
    exit 1
fi
[[ $("$work_dir/xray" version) == 'Xray test' ]]
echo "PASS: forced refresh attempts a download and preserves installed binaries on failure."
