#!/usr/bin/env bash
# GUI smoke test: drives the panel with real pointer and keyboard events.
#
#   bash tests/gui_smoke.sh
#
# Needs a sway (or sway-derived) session and the injection tools described in
# NOTES.md ("Local test tooling"): qs, swaymsg, grim, wtype, ydotool, with
# ydotoold running (systemctl --user start ydotoold). Without them the test
# prints SKIP lines and exits 0, so it stays usable on a headless box.
#
# Nothing here sleeps a fixed time and hopes: every interaction is retried
# until the panel reacts, so a slow first frame is not reported as a
# regression.
set -uo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
zig="$here/.toolchain/zig/zig"
# CI installs Zig on PATH instead of shipping .toolchain/.
[ -x "$zig" ] || zig="zig"
bin="$here/zig-out/bin/voipdialer"
qml="$here/gui/shell.qml"
tmp="/tmp/voipdialer-gui-smoke"

# The panel starts at 24,24 (its saved position lives elsewhere, so the test
# pins the state directory) and is 380x600; the header × and the "+ new
# message" row are at fixed offsets inside it.
PX=24
PY=24
PW=380
PH=600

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

for tool in qs swaymsg grim wtype ydotool; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "== skipping: $tool not installed (see NOTES.md, Local test tooling)"
        exit 0
    fi
done

if [ -z "${SWAYSOCK:-}" ] || [ -z "${WAYLAND_DISPLAY:-}" ]; then
    echo "== skipping: not inside a sway/Wayland session"
    exit 0
fi

# 0x00 is a no-op click that still has to reach the daemon.
if ! ydotool click 0x00 >/dev/null 2>&1; then
    echo "== skipping: ydotoold not reachable (systemctl --user start ydotoold)"
    exit 0
fi

echo "== building =="
(cd "$here" && "$zig" build) || { echo "build failed"; exit 1; }

rm -rf "$tmp"
mkdir -p "$tmp/store"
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

panel_pid=0

# sway moves the cursor; ydotool only presses the button. `ydotool mousemove
# --absolute` does not speak screen pixels here, so it is not used.
at() {
    swaymsg "seat - cursor set $1 $2" >/dev/null 2>&1
    sleep 0.3
}

shot() {
    grim -g "$PX,$PY ${PW}x${PH}" "$1" 2>/dev/null
}

# The panel background is translucent, so the desktop shows through its edges
# and a byte comparison there is never stable. This slice sits inside the
# compose button's opaque fill, left of the centred label that moves by a pixel
# when the layout flips: blank while collapsed, placeholder text when open.
row() {
    grim -g "$((PX + 40)),$((PY + 84)) 110x18" "$1" 2>/dev/null
}

# Run CONDITION every 100 ms until it succeeds, at most TRIES times.
wait_until() {
    local tries="$1"
    shift
    local i
    for ((i = 0; i < tries; i++)); do
        "$@" && return 0
        sleep 0.1
    done
    return 1
}

# True once PID is gone. It never kills anything: the caller decides whether to
# retry or to give up, and finish() does the cleaning.
wait_exit() {
    local pid="$1" tries="${2:-30}"
    local i
    for ((i = 0; i < tries; i++)); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 0.1
    done
    return 1
}

log_has() {
    [ -f "$2" ] && grep -q "$1" "$2"
}

# Two identical captures 150 ms apart: the frame has been drawn.
settle() {
    local i
    for ((i = 0; i < 40; i++)); do
        if shot "$tmp/settle-a.png" && sleep 0.15 && shot "$tmp/settle-b.png" &&
            cmp -s "$tmp/settle-a.png" "$tmp/settle-b.png"; then
            return 0
        fi
        sleep 0.1
    done
    return 1
}

row_differs() {
    row "$tmp/probe-row.png" && ! cmp -s "$1" "$tmp/probe-row.png"
}

row_matches() {
    row "$tmp/probe-row.png" && cmp -s "$1" "$tmp/probe-row.png"
}

start_panel() {
    local tag="$1"
    : > "$tmp/panel-$tag.log"
    VOIPDIALER_BIN="$bin" VOIPDIALER_CONFIG="$tmp/dialer.toml" \
        XDG_STATE_HOME="$tmp/state" \
        qs -p "$qml" >> "$tmp/panel-$tag.log" 2>&1 &
    panel_pid=$!
    # Load the QML, then wait for a drawn frame: the first click only lands on
    # a surface that already exists.
    wait_until 100 log_has 'Configuration Loaded' "$tmp/panel-$tag.log"
    settle
}

# Click "+ new message" until the compose field appears. If nothing happens the
# Msgs tab click was probably lost to the panel still drawing, so it is redone.
open_compose() {
    local i
    for ((i = 0; i < 4; i++)); do
        at $((PX + 190)) $((PY + 95))
        ydotool click 0xC0 >/dev/null 2>&1
        wait_until 20 row_differs "$tmp/row-base.png" && return 0

        at $((PX + 190)) $((PY + 48))
        ydotool click 0xC0 >/dev/null 2>&1
        sleep 0.3
        row "$tmp/row-base.png"
    done
    return 1
}

# Escape is resent until the row is blank again.
collapse_compose() {
    local i
    for ((i = 0; i < 4; i++)); do
        wtype -k Escape
        wait_until 10 row_matches "$tmp/row-base.png" && return 0
    done
    return 1
}

close_panel() {
    local i
    for ((i = 0; i < 3; i++)); do
        at $((PX + 361)) $((PY + 19))
        ydotool click 0xC0 >/dev/null 2>&1
        wait_exit "$panel_pid" 20 && return 0
        kill -0 "$panel_pid" 2>/dev/null || return 0
    done
    return 1
}

# The key only arrives after a click gives the layer surface keyboard focus, so
# the click is repeated when the panel is still there.
quit_with_key() {
    local i
    for ((i = 0; i < 3; i++)); do
        wtype -M ctrl -k q -m ctrl
        wait_exit "$panel_pid" 20 && return 0
        kill -0 "$panel_pid" 2>/dev/null || return 0
        at $((PX + 190)) $((PY + 300))
        ydotool click 0xC0 >/dev/null 2>&1
        sleep 0.3
    done
    return 1
}

finish() {
    at 960 540 2>/dev/null
    if [ "$panel_pid" -gt 0 ] && kill -0 "$panel_pid" 2>/dev/null; then
        kill "$panel_pid" 2>/dev/null
        sleep 0.3
        kill -9 "$panel_pid" 2>/dev/null
    fi
    exit "$1"
}

echo "== pointer: compose button, Escape, close =="
start_panel a
kill -0 "$panel_pid" 2>/dev/null
check "panel starts" $?
log_has 'Configuration Loaded' "$tmp/panel-a.log"
check "QML config loads" $?

# The panel opens on the Dial tab; the compose row belongs to Msgs.
at $((PX + 190)) $((PY + 48))
ydotool click 0xC0 >/dev/null 2>&1
sleep 0.4
row "$tmp/row-base.png"

open_compose
check "click on '+ new message' opens the compose field" $?

collapse_compose
check "Escape collapses the compose field" $?

close_panel
check "click on the header x closes the panel" $?
if [ -f "$tmp/panel-a.log" ] && grep -qi 'error' "$tmp/panel-a.log"; then
    check "no QML errors" 1
else
    check "no QML errors" 0
fi

echo "== keyboard: Ctrl+Q =="
start_panel b
kill -0 "$panel_pid" 2>/dev/null
check "panel starts (second run)" $?

# A layer surface with OnDemand keyboard focus only takes keys after a click.
at $((PX + 190)) $((PY + 300))
ydotool click 0xC0 >/dev/null 2>&1
sleep 0.3

quit_with_key
check "Ctrl+Q closes the panel" $?

echo
echo "== $pass passed, $fail failed, $skipped skipped"
echo "   screenshots and logs in $tmp"
[ "$fail" -eq 0 ] || finish 1
finish 0
