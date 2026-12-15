#!/usr/bin/env bash
# Checks the *installed* panel, not the checkout: `qs -c voipdialer` has to
# load the installed shell.qml with the binary path install.sh baked into it,
# spawn that binary as its dialer child, put a window on screen, and restart
# the child when it dies.
#
#   bash tests/installed_panel_test.sh
#
# It never touches the real PBX: the panel is pointed at a scratch
# XDG_CONFIG_HOME (so the named config under test is a copy) and at a loopback
# config with register = false. Skips, exit 0, when nothing is installed or
# quickshell is missing, like gui_smoke.sh.
set -uo pipefail

pass=0
fail=0
skipped=0

check() {
    local label="$1" condition="$2"
    if [ "$condition" = "0" ]; then
        echo "  PASS  $label"
        pass=$((pass + 1))
    else
        echo "  FAIL  $label"
        fail=$((fail + 1))
    fi
}

skip() {
    echo "  SKIP  $1"
    skipped=$((skipped + 1))
}

gui_dir="${XDG_DATA_HOME:-$HOME/.local/share}/voipdialer/gui"
installed="$gui_dir/shell.qml"
named="${XDG_CONFIG_HOME:-$HOME/.config}/quickshell/voipdialer/shell.qml"
bin="${VOIPDIALER_INSTALLED:-$HOME/.local/bin/voipdialer}"

if ! command -v qs >/dev/null 2>&1; then
    echo "== skipping: quickshell (qs) not installed"
    exit 0
fi
for path in "$installed" "$named" "$bin"; do
    if [ ! -e "$path" ]; then
        echo "== skipping: $path not installed (run ./install.sh first)"
        exit 0
    fi
done

tmp="$(mktemp -d)"
qs_pid=0

cleanup() {
    [ "$qs_pid" -gt 0 ] && kill "$qs_pid" 2>/dev/null
    sleep 0.5
    pgrep -fx "$bin ipc" >/dev/null 2>&1 && pkill -fx "$bin ipc"
    rm -rf "$tmp"
}
trap cleanup EXIT

child() { pgrep -fx "$bin ipc" | head -n 1; }

# Waits for a predicate without a fixed sleep: a slow first frame is a slow
# machine, not a regression.
wait_for() {
    local tries="$1"
    shift
    while [ "$tries" -gt 0 ]; do
        if "$@"; then return 0; fi
        sleep 0.2
        tries=$((tries - 1))
    done
    return 1
}

log_loaded() { grep -q "Configuration Loaded" "$tmp/qs.log" 2>/dev/null; }
layout_line_ready() { [ -n "$(layout_line)" ]; }
log_clean() { ! grep -qiE "error|failed to" "$tmp/qs.log" 2>/dev/null; }
# The panel's own report, as gui_smoke.sh uses it: proof that the items were
# built, not just that the QML parsed.
layout_line() { grep -m1 "voipdialer-panel-layout" "$tmp/qs.log" 2>/dev/null; }
layout_field() {
    local field
    for field in $(layout_line); do
        case "$field" in
            "$1"=*) echo "${field#*=}" && return 0 ;;
        esac
    done
    return 1
}

echo "== a scratch home for the panel =="
mkdir -p "$tmp/config/quickshell/voipdialer" "$tmp/store"
cp "$named" "$tmp/config/quickshell/voipdialer/shell.qml"
cat > "$tmp/dialer.toml" <<EOF
[server]
host = "127.0.0.1"
port = 25060
register = false

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$tmp/store"
EOF
check "the installed panel bakes in the installed binary" \
    "$(grep -qF "packagedBin: \"$bin\"" "$tmp/config/quickshell/voipdialer/shell.qml" &&
       ! grep -qF '@BIN@' "$tmp/config/quickshell/voipdialer/shell.qml"; echo $?)"
check "the panel's dialer config never registers" \
    "$(grep -q "^register = false" "$tmp/dialer.toml"; echo $?)"

echo "== launching qs -c voipdialer =="
XDG_CONFIG_HOME="$tmp/config" VOIPDIALER_CONFIG="$tmp/dialer.toml" \
    VOIPDIALER_PANEL_LAYOUT=1 qs -c voipdialer > "$tmp/qs.log" 2>&1 &
qs_pid=$!
check "the panel loads the installed named config" "$(wait_for 100 log_loaded; echo $?)"
first="$(child)"
check "it spawns the installed binary as the dialer" "$([ -n "$first" ] && echo 0 || echo 1)"

# A layer-shell surface never shows up in sway's tree, so the panel's own
# layout report stands in for "the card was built and placed".
if [ -n "${WAYLAND_DISPLAY:-}" ]; then
    check "the panel reports its layout" "$(wait_for 50 layout_line_ready; echo $?)"
    check "it opens on the dial tab" "$([ "$(layout_field tabname)" = dial ] && echo 0 || echo 1)"
    card="$(layout_field card)"
    card_w="${card#*,}"; card_w="${card_w#*,}"; card_w="${card_w%%,*}"
    check "its card has a size" "$([ -n "$card_w" ] && [ "$card_w" -gt 100 ] && echo 0 || echo 1)"
else
    skip "layout report (no Wayland display)"
fi

echo "== the panel survives its dialer dying =="
kill -9 "$first" 2>/dev/null
restarted=""
tries=100
while [ "$tries" -gt 0 ]; do
    now="$(child)"
    if [ -n "$now" ] && [ "$now" != "$first" ]; then restarted="$now"; break; fi
    sleep 0.2
    tries=$((tries - 1))
done
check "a killed dialer is restarted" "$([ -n "$restarted" ] && echo 0 || echo 1)"
check "the restarted child is a different process" "$([ -n "$restarted" ] && [ "$restarted" != "$first" ] && echo 0 || echo 1)"

echo "== quitting =="
kill "$qs_pid" 2>/dev/null
wait "$qs_pid" 2>/dev/null
qs_pid=0
gone=1
tries=50
while [ "$tries" -gt 0 ]; do
    if [ -z "$(child)" ]; then gone=0; break; fi
    sleep 0.2
    tries=$((tries - 1))
done
check "no dialer is left behind" "$gone"
check "no QML errors in the log" "$(log_clean; echo $?)"

echo
echo "== $pass passed, $fail failed, $skipped skipped"
[ "$fail" -eq 0 ]
