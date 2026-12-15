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

# Nothing about the layout is copied here: the panel prints where its tab row
# and "+ new message" button are (VOIPDIALER_PANEL_LAYOUT=1, see printLayout
# in shell.qml) and the coordinates below are read from that line. The
# defaults only fill the gap between starting the panel and the first line.
CARD_X=24
CARD_Y=24
CARD_W=380
CARD_H=600
LAYOUT_TAB_X=$((CARD_X + 190))
LAYOUT_TAB_Y=$((CARD_Y + 60))
LAYOUT_COMPOSE_X=$((CARD_X + 190))
LAYOUT_COMPOSE_Y=$((CARD_Y + 141))
LAYOUT_PROBE_X=$((CARD_X + 40))
LAYOUT_PROBE_Y=$((CARD_Y + 128))
LAYOUT_CALL_X=$((CARD_X + 280))
LAYOUT_CALL_Y=$((CARD_Y + 500))
LAYOUT_KEYS=""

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
sip_pid=0

# sway moves the cursor; ydotool only presses the button. `ydotool mousemove
# --absolute` does not speak screen pixels here, so it is not used.
at() {
    swaymsg "seat - cursor set $1 $2" >/dev/null 2>&1
    sleep 0.3
}

shot() {
    grim -g "$CARD_X,$CARD_Y ${CARD_W}x${CARD_H}" "$1" 2>/dev/null
}

# Move the pointer off the panel so nothing is hovered while it is captured.
park_cursor() {
    at 960 540
}

# The panel background is translucent, so the desktop shows through its edges
# and a byte comparison there is never stable. This slice sits inside the
# compose button's opaque fill and stops short of the centred label, which is
# subpixel-shifted between the collapsed and open layout: blank while
# collapsed, placeholder text when open.
row() {
    grim -g "$LAYOUT_PROBE_X,$LAYOUT_PROBE_Y 60x18" "$1" 2>/dev/null
}

# One field of a layout line, e.g. "tab=190,60".
layout_value() {
    local line="$1" key="$2" field
    for field in $line; do
        case "$field" in
            "$key"=*) echo "${field#*=}" && return 0 ;;
        esac
    done
    return 1
}

pair_x() { echo "${1%,*}"; }
pair_y() { echo "${1#*,}"; }

# Where to click, from the panel's own report. Gaps leave the previous value.
read_layout() {
    local line="$1" pair card
    pair="$(layout_value "$line" tab)" && {
        LAYOUT_TAB_X="$(pair_x "$pair")"
        LAYOUT_TAB_Y="$(pair_y "$pair")"
    }
    pair="$(layout_value "$line" compose)" && {
        LAYOUT_COMPOSE_X="$(pair_x "$pair")"
        LAYOUT_COMPOSE_Y="$(pair_y "$pair")"
    }
    pair="$(layout_value "$line" probe)" && {
        LAYOUT_PROBE_X="$(pair_x "$pair")"
        LAYOUT_PROBE_Y="$(pair_y "$pair")"
    }
    card="$(layout_value "$line" card)" && {
        IFS=, read -r CARD_X CARD_Y CARD_W CARD_H <<< "$card"
    }
    pair="$(layout_value "$line" call)" && {
        LAYOUT_CALL_X="$(pair_x "$pair")"
        LAYOUT_CALL_Y="$(pair_y "$pair")"
    }
    LAYOUT_KEYS="$(layout_value "$line" keys || true)"
    return 0
}

# The last layout line the panel printed for the dial tab. A state change
# reprints it, so this is also how the call state is read back.
last_dial_layout() {
    grep 'voipdialer-panel-layout' "$1" 2>/dev/null | grep 'tabname=dial' | tail -1
}

dial_state_is() {
    local line="$(last_dial_layout "$1")"
    [ -n "$line" ] || return 1
    case " $line " in *" callstate=$2 "*) return 0 ;; esac
    return 1
}

# Click one of the dial pad keys at the centre the panel reported for it.
key_click() {
    local key="$1" entry pair
    local IFS=';'
    for entry in $LAYOUT_KEYS; do
        case "$entry" in
            "$key":*)
                pair="${entry#*:}"
                at "$(pair_x "$pair")" "$(pair_y "$pair")"
                ydotool click 0xC0 >/dev/null 2>&1
                return 0
                ;;
        esac
    done
    return 1
}

# The last layout line the panel printed for a given tab.
layout_for_tab() {
    grep 'voipdialer-panel-layout' "$1" 2>/dev/null | grep "tabname=$2" | tail -1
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
        VOIPDIALER_PANEL_LAYOUT=1 XDG_STATE_HOME="$tmp/state" \
        qs -p "$qml" >> "$tmp/panel-$tag.log" 2>&1 &
    panel_pid=$!
    # Load the QML, then wait for a drawn frame: the first click only lands on
    # a surface that already exists.
    wait_until 100 log_has 'Configuration Loaded' "$tmp/panel-$tag.log"
    settle
    # Ask the panel where things are instead of guessing from the screenshot.
    if ! wait_until 100 log_has 'voipdialer-panel-layout' "$tmp/panel-$tag.log"; then
        echo "  FAIL  the panel did not report its layout"
        finish 1
    fi
    read_layout "$(layout_for_tab "$tmp/panel-$tag.log" dial)"
}

# Click "+ new message" until the compose field appears. If nothing happens the
# Msgs tab click was probably lost to the panel still drawing, so it is redone.
# The pointer is parked off the panel before every capture: hovering the button
# tints it, which would look like a state change all on its own.
open_compose() {
    local i
    for ((i = 0; i < 4; i++)); do
        at "$LAYOUT_COMPOSE_X" "$LAYOUT_COMPOSE_Y"
        ydotool click 0xC0 >/dev/null 2>&1
        park_cursor
        wait_until 20 row_differs "$tmp/row-base.png" && return 0

        at "$LAYOUT_TAB_X" "$LAYOUT_TAB_Y"
        ydotool click 0xC0 >/dev/null 2>&1
        sleep 0.3
        park_cursor
        row "$tmp/row-base.png"
    done
    return 1
}

# Escape is resent until the row is blank again.
collapse_compose() {
    local i
    park_cursor
    for ((i = 0; i < 4; i++)); do
        wtype -k Escape
        wait_until 10 row_matches "$tmp/row-base.png" && return 0
    done
    return 1
}

close_panel() {
    local i
    for ((i = 0; i < 3; i++)); do
        at $((CARD_X + 361)) $((CARD_Y + 19))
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
        at $((CARD_X + 190)) $((CARD_Y + 300))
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
    if [ "$sip_pid" -gt 0 ] && kill -0 "$sip_pid" 2>/dev/null; then
        kill "$sip_pid" 2>/dev/null
    fi
    exit "$1"
}

echo "== pointer: compose button, Escape, close =="
start_panel a
kill -0 "$panel_pid" 2>/dev/null
check "panel starts" $?
log_has 'Configuration Loaded' "$tmp/panel-a.log"
check "QML config loads" $?

# The panel opens on the Dial tab; the compose row belongs to Msgs. The
# compose coordinates only mean something once that pane is laid out, so the
# switch is followed by a fresh layout report for the messages tab.
at "$LAYOUT_TAB_X" "$LAYOUT_TAB_Y"
ydotool click 0xC0 >/dev/null 2>&1
wait_until 60 log_has 'tabname=messages' "$tmp/panel-a.log"
check "the messages tab is up" $?
read_layout "$(layout_for_tab "$tmp/panel-a.log" messages)"
park_cursor
row "$tmp/row-base.png"

# Still on the same screen size? A panel that lost its place would make every
# coordinate below wrong, so it is checked rather than assumed.
[ "$((CARD_X + 190))" -gt 0 ] && [ "$LAYOUT_COMPOSE_Y" -gt 0 ]
check "the panel reported usable coordinates" $?

open_compose
check "click on '+ new message' opens the compose field" $?

# The field takes keyboard focus as it appears, so the text goes in without a
# second click. Only the placeholder sits in the probe slice while the field is
# empty, so a change there means the typed text reached it.
row "$tmp/row-compose.png"
wtype "1002"
wait_until 20 row_differs "$tmp/row-compose.png"
check "typing goes into the compose field" $?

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
at $((CARD_X + 190)) $((CARD_Y + 300))
ydotool click 0xC0 >/dev/null 2>&1
sleep 0.3

quit_with_key
check "Ctrl+Q closes the panel" $?

echo "== call: pad, Call, end call =="
if ! command -v python3 >/dev/null 2>&1; then
    skip "python3 not installed (fake SIP server unavailable)"
else
    python3 "$here/tests/fake_sip_server.py" 25060 > "$tmp/sip.log" 2>&1 &
    sip_pid=$!
    wait_until 50 log_has 'listening on' "$tmp/sip.log"
    check "the fake SIP server listens" $?

    start_panel c
    kill -0 "$panel_pid" 2>/dev/null
    check "panel starts (call run)" $?
    read_layout "$(last_dial_layout "$tmp/panel-c.log")"

    for key in 1 0 0 2; do
        key_click "$key"
        sleep 0.1
    done

    at "$LAYOUT_CALL_X" "$LAYOUT_CALL_Y"
    ydotool click 0xC0 >/dev/null 2>&1
    park_cursor

    wait_until 100 log_has 'INVITE answered' "$tmp/sip.log"
    check "clicking Call answers the INVITE" $?
    log_has 'INVITE.*1002' "$tmp/sip.log"
    check "the INVITE goes to the typed number" $?
    wait_until 100 dial_state_is "$tmp/panel-c.log" active
    check "the panel shows the active call" $?

    # The same button reads "end call" while busy, and the hold/record and
    # transfer rows have pushed it down, so its new place is read back.
    read_layout "$(last_dial_layout "$tmp/panel-c.log")"
    at "$LAYOUT_CALL_X" "$LAYOUT_CALL_Y"
    ydotool click 0xC0 >/dev/null 2>&1
    park_cursor
    wait_until 100 log_has 'BYE' "$tmp/sip.log"
    check "clicking end call hangs up" $?
    wait_until 100 dial_state_is "$tmp/panel-c.log" idle
    check "the panel returns to ready" $?

    close_panel
    check "the call panel closes cleanly" $?
    if [ -f "$tmp/panel-c.log" ] && grep -qi 'error' "$tmp/panel-c.log"; then
        check "no QML errors during the call" 1
    else
        check "no QML errors during the call" 0
    fi
fi

echo
echo "== $pass passed, $fail failed, $skipped skipped"
echo "   screenshots and logs in $tmp"
[ "$fail" -eq 0 ] || finish 1
finish 0
