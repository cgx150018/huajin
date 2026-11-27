#!/usr/bin/env bash
# The panel must never trigger network calls, service changes or idle animations.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "${TMPDIR:-/tmp}" && pwd)"
TEST_DIR="$(mktemp -d "$ROOT/huajin-panel-test.XXXXXX")"
cleanup() {
    case "$TEST_DIR" in "$ROOT"/huajin-panel-test.*) rm -rf -- "$TEST_DIR" ;; esac
}
trap cleanup EXIT
export HUAJIN_LIBRARY_ONLY=1 UUID=11111111-1111-4111-8111-111111111111 PORT=30000
source "${1:-$HERE/huajin.sh}"
curl() { echo "Unexpected panel network call." >&2; return 90; }
sleep() { echo "Unexpected non-interactive animation." >&2; return 91; }
check_xray=0 check_argo=1 check_caddy=2
NO_COLOR=1 COLUMNS=68 render_main_panel > "$TEST_DIR/plain"
! grep -q $'\033' "$TEST_DIR/plain"
grep -q '运行中' "$TEST_DIR/plain"
grep -q '已停止' "$TEST_DIR/plain"
grep -q '未安装' "$TEST_DIR/plain"
for key in {0..11}; do
    grep -Eq "^  [[:space:]]*$key  " "$TEST_DIR/plain"
done
grep -q '保留 NAT' "$TEST_DIR/plain"
grep -q '未启用' "$TEST_DIR/plain"
grep -q '下次 SSH 登录' "$TEST_DIR/plain"
grep -q ' hj ' "$TEST_DIR/plain"
echo "PASS: all menu keys, service states and disabled tools remain explicit in plain mode."

unset NO_COLOR
TERM=xterm HUAJIN_COLOR=always COLUMNS=40 render_main_panel > "$TEST_DIR/color"
for color in 91 93 92 96 94 95 97; do
    grep -qF $'\033[1;'"${color}m" "$TEST_DIR/color"
done
TERM=dumb HUAJIN_COLOR=always render_main_panel > "$TEST_DIR/dumb"
! grep -q $'\033' "$TEST_DIR/dumb"
TERM=xterm HUAJIN_COLOR=always panel_intro > "$TEST_DIR/intro"
[[ ! -s "$TEST_DIR/intro" ]]
echo "PASS: seven-color title, compact layout and non-interactive animation fallback work."

check_xray() { echo x >> "$TEST_DIR/xray.calls"; return 0; }
check_argo() { echo x >> "$TEST_DIR/argo.calls"; return 1; }
check_caddy() { echo x >> "$TEST_DIR/caddy.calls"; return 2; }
printf '0\n' | NO_COLOR=1 menu > "$TEST_DIR/menu"
for name in xray argo caddy; do
    [[ $(wc -l < "$TEST_DIR/$name.calls") == 1 ]]
done
grep -q 'H U A J I N' "$TEST_DIR/menu"
echo "PASS: opening the menu checks each service once and exits without side effects."
echo "All offline terminal panel tests passed."
