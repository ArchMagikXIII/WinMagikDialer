#!/usr/bin/env bash
# End-to-end test for the cross-platform panel.
#
#   bash tests/panel_test.sh
#
# Runs the fake PBX, starts `voipdialer panel`, and drives the loopback HTTP API
# the page uses: the served HTML, the poll stream, and every command the buttons
# send (call, mute, hangup, sms, settings). The page's JavaScript needs a real
# browser and is not exercised here - this covers the server and the bridge.
set -uo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
zig="$here/.toolchain/zig/zig"
# CI installs Zig on PATH instead of shipping .toolchain/.
[ -x "$zig" ] || zig="zig"
bin="$here/zig-out/bin/voipdialer"

pass=0
fail=0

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

echo "== building =="
(cd "$here" && "$zig" build) || { echo "build failed"; exit 1; }

tmp="/tmp/voipdialer-panel"
rm -rf "$tmp"
mkdir -p "$tmp"

cat > "$tmp/dialer.toml" <<'EOF'
[server]
host = "127.0.0.1"
port = 25090
local_port = 25091
register = true
expiry = 60
keepalive_secs = 30

[account]
username = "1001"
password = "secret"
display_name = "Panel Test"
number = "1001"

[audio]
enabled = true
capture = false
playback = false
record = false

[ai]
enabled = false

[storage]
dir = "/tmp/voipdialer-panel/data"
EOF

echo "== starting fake SIP server =="
NO_ANSWER_FLAG="$tmp/no-answer" ACCEPT_ONLY_FLAG="$tmp/accept-only" \
    python3 "$here/tests/fake_sip_server.py" 25090 > "$tmp/server.log" 2>&1 &
server_pid=$!
panel_pid=""
trap 'kill $server_pid ${panel_pid:-} 2>/dev/null' EXIT
sleep 0.6

echo "== starting the panel =="
VOIPDIALER_NO_BROWSER=1 "$bin" --config "$tmp/dialer.toml" panel > "$tmp/panel.log" 2>&1 &
panel_pid=$!

base=""
for _ in $(seq 1 40); do
    base=$(grep -o 'http://127.0.0.1:[0-9]*/[0-9a-f]*/' "$tmp/panel.log" 2>/dev/null | head -1)
    [ -n "$base" ] && break
    sleep 0.25
done
[ -n "$base" ]; check "panel prints the address it serves on ($base)" "$?"

port=$(printf '%s' "$base" | sed 's|http://127.0.0.1:\([0-9]*\)/.*|\1|')
token=$(printf '%s' "$base" | sed 's|http://127.0.0.1:[0-9]*/||; s|/$||')
[ "${#token}" -eq 32 ]; check "the address carries a 32-character token" "$?"

status() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$@" 2>/dev/null; }

[ "$(status "http://127.0.0.1:$port/")" = "404" ]
check "the page is not served without the token" "$?"
[ "$(status -X POST --data-binary 'call 1002' "http://127.0.0.1:$port/api/command")" = "404" ]
check "a command without the token is refused" "$?"
[ "$(status "${base%/}")" = "301" ]
check "the token path without a trailing slash redirects" "$?"
[ "$(status -X POST --data-binary 'call 1002' -H 'Origin: https://evil.example' "${base}api/command")" = "403" ]
check "a cross-site post is refused" "$?"
[ "$(status -H 'Host: evil.example' "${base}api/poll?since=0")" = "403" ]
check "a request through another host is refused" "$?"
if grep -q "INVITE" "$tmp/server.log"; then
    check "the refused requests placed no call" 1
else
    check "the refused requests placed no call" 0
fi

echo "== a taken SIP port =="
# The panel above already holds 25091; on a machine with the systemd unit it
# is the daemon that holds it. The fallback used to print its URL and open a
# browser tab for a panel whose dialer died of AddressInUse straight away.
VOIPDIALER_NO_BROWSER=1 "$bin" --config "$tmp/dialer.toml" panel > "$tmp/busy.log" 2>&1
busy_code=$?
[ "$busy_code" -eq 1 ]; check "a second panel on a taken port exits 1 (got $busy_code)" "$?"
grep -q "SIP port 25091 is already in use" "$tmp/busy.log"; check "it names the busy port" "$?"
if grep -q "panel: http://127.0.0.1" "$tmp/busy.log"; then
    check "it promises no panel address" 1
else
    check "it promises no panel address" 0
fi

# `gui` starts the same dialer - its `ipc` child, through quickshell - so it has
# to refuse the taken port too, and before it spawns anything. Checking the port
# first keeps this honest on a box with `qs` installed (this one) and on CI,
# where it is missing and the browser panel is the fallback.
VOIPDIALER_NO_BROWSER=1 timeout 20 "$bin" --config "$tmp/dialer.toml" gui > "$tmp/busy-gui.log" 2>&1
gui_code=$?
[ "$gui_code" -eq 1 ]; check "gui on a taken port exits 1 (got $gui_code)" "$?"
grep -q "SIP port 25091 is already in use" "$tmp/busy-gui.log"; check "gui names the busy port" "$?"

# The daemon reaches the port through the bind itself, so the message comes
# from there. It used to be "cannot bind SIP port ...: AddressInUse" followed by
# "fatal: AddressInUse"; the bind now prints the advice the frontends print,
# and the daemon exits on it instead of letting the generic fatal line bury it.
timeout 30 "$bin" --config "$tmp/dialer.toml" daemon > "$tmp/busy-daemon.log" 2>&1
daemon_code=$?
[ "$daemon_code" -eq 1 ]; check "the daemon on a taken port exits 1 (got $daemon_code)" "$?"
grep -q "SIP port 25091 is already in use" "$tmp/busy-daemon.log"; check "the daemon names the busy port" "$?"
if grep -q "fatal:" "$tmp/busy-daemon.log"; then
    check "the daemon adds no fatal line" 1
else
    check "the daemon adds no fatal line" 0
fi

# `register`, `call`, `sms`, `shell` and `ipc` bind the same socket through the
# same helper; `register` is the one that finishes without a stdin or a called
# number, so it stands in for the rest.
timeout 30 "$bin" --config "$tmp/dialer.toml" register > "$tmp/busy-register.log" 2>&1
register_code=$?
[ "$register_code" -eq 1 ]; check "register on a taken port exits 1 (got $register_code)" "$?"
if grep -q "fatal:" "$tmp/busy-register.log"; then
    check "register adds no fatal line" 1
else
    check "register adds no fatal line" 0
fi

# One sentence, three printers: both frontends explain the port before they
# spawn anything, and the daemon gets it from the bind that really failed. They
# share `util.errPortInUse`, and this is what keeps them sharing it. Only the
# message is compared - each line starts with its own `HH:MM:SS ERR` - and an
# empty extraction stays unequal, so a renamed message fails this.
panel_line=$(grep -m1 -o "SIP port 25091.*" "$tmp/busy.log")
gui_line=$(grep -m1 -o "SIP port 25091.*" "$tmp/busy-gui.log")
daemon_line=$(grep -m1 -o "SIP port 25091.*" "$tmp/busy-daemon.log")
[ -n "$panel_line" ] && [ "$panel_line" = "$gui_line" ] && [ "$panel_line" = "$daemon_line" ]
check "the frontends and the daemon print one identical sentence" "$?"

poll() { curl -fsS --max-time 3 "${base}api/poll?since=0" 2>/dev/null; }
post() { curl -fsS --max-time 5 -X POST --data-binary "$1" "${base}api/command" 2>/dev/null; }
await() {
    local pattern="$1" limit="${2:-24}" i=0
    while [ "$i" -lt "$limit" ]; do
        poll | grep -q "$pattern" && return 0
        sleep 0.25
        i=$((i + 1))
    done
    return 1
}

echo "== page and protocol =="
curl -fsS --max-time 3 "$base" > "$tmp/page.html" 2>/dev/null
check "the page is served" "$?"
# The Windows fork brands the tab "VoIP Dialer"; accept the upstream name too
# so this stays true for both variants.
grep -Eq '<title>(voipdialer|VoIP Dialer)</title>' "$tmp/page.html"; check "the page is the panel" "$?"
tabs_ok=0
for tab in dial contacts msgs calls setup; do
    grep -q "id=\"tab-$tab\"" "$tmp/page.html" || tabs_ok=1
done
check "the page has all five tabs" "$tabs_ok"
grep -q 'id="transferto"' "$tmp/page.html" && grep -q 'id="swap"' "$tmp/page.html"
check "the page has the transfer field and the swap button" "$?"
poll | grep -q '"waiting":false' && poll | grep -q '"parked":""'
check "the state carries the call-waiting fields" "$?"
if grep -q '/tmp/voipdialer-panel' "$tmp/page.html"; then
    check "the page embeds no config, it asks the dialer" 1
else
    check "the page embeds no config, it asks the dialer" 0
fi

await '"event":"ready"'; check "the ready event reaches the page" "$?"
await '"registered":true'; check "the state stream reports the registration" "$?"

echo "== a phone book larger than the old cap =="
# The panel used to receive the first 500 cached contacts only. A 40001-entry
# cache has to come back whole (the cap is 40000, above the 41010-entry PBX
# directory), and the cut has to be the cap, not a side effect of deduplication
# or the JSON framing. The entry count is the real PBX directory's.
mkdir -p "$tmp/data"
python3 - "$tmp/data/contacts.jsonl" <<'PY'
import json, sys
with open(sys.argv[1], "w") as f:
    for i in range(40001):
        f.write(json.dumps({"name": "Contact %d" % i, "number": "9%05d" % i}) + "\n")
PY
post "contacts" > /dev/null
await '"type":"contacts"'; check "the panel serves the phone book" "$?"
contact_count=$(poll | grep -o '"number":' | wc -l)
[ "$contact_count" -eq 40000 ]
check "it carries 40000 of 40001 cached entries (got $contact_count)" "$?"

echo "== call, mute, hangup =="
post "call 1002" | grep -q '"ok":true'; check "call is accepted" "$?"
# The dialer blocks in the INVITE transaction, so it has to publish this itself
# before it waits: without it the panel shows nothing until the call is up.
await '"state":"dialing","registered":true,"peer":"1002"'
check "the panel is told the call is going out" "$?"
await '"state":"active"'; check "the state stream shows the call connected" "$?"
grep -q "INVITE answered" "$tmp/server.log"; check "the PBX answered the invite" "$?"

post "mute" > /dev/null
await '"muted":true'; check "mute is reflected in the state" "$?"

post "hangup" > /dev/null
await '"state":"idle"'; check "hangup returns to idle" "$?"
grep -q "BYE" "$tmp/server.log"; check "the dialer sent BYE on hangup" "$?"

echo "== cancelling a call that is still ringing =="
# The dialer is parked inside the INVITE transaction here, so this also covers
# the hang-up reaching it from the input thread rather than the command loop.
: > "$tmp/no-answer"
post "call 1003" > /dev/null
await '"state":"dialing","registered":true,"peer":"1003"'
check "a call that is not answered shows as dialing" "$?"
grep -q "ringing, no answer" "$tmp/server.log"; check "the PBX is ringing and has not answered" "$?"
post "hangup" > /dev/null
await '"state":"idle"'; check "a hangup ends the ringing call" "$?"
grep -q "INVITE answered 487 after CANCEL" "$tmp/server.log"
check "the INVITE was terminated with 487 after the CANCEL" "$?"
rm -f "$tmp/no-answer"
post "call 1002" > /dev/null
await '"state":"active","registered":true,"peer":"1002"'
check "the next call still connects after a cancel" "$?"
post "hangup" > /dev/null
await '"state":"idle"'; check "and ends cleanly" "$?"

echo "== blind transfer from the panel =="
post "call 1002" > /dev/null
await '"state":"active"'; check "a second call connects for the transfer" "$?"
post "transfer 1099" > /dev/null
await '"event":"transfer_ok"' 32; check "the dialer reports the transfer" "$?"
grep -q "REFER to <sip:1099@" "$tmp/server.log"; check "the PBX received the REFER" "$?"
await '"state":"idle"' 32; check "the transferred call returns to idle" "$?"

echo "== text message =="
post "sms 1002 hello from the panel" > /dev/null
await '"event":"message_sent"' 32; check "the queued message is acknowledged" "$?"
grep -q "MESSAGE received: hello from the panel" "$tmp/server.log"; check "the PBX received the message" "$?"
poll | grep -q '"event":"message_sent".*"delivered":true'
check "a 200 is reported as delivered" "$?"

# A PBX answers 202 for a text it takes and cannot route (Asterisk does this
# with no SMS gateway or message context). The panel must not call that sent
# and delivered: the whole point is that the two verdicts look different.
: > "$tmp/accept-only"
post "sms 1003 text nobody can route" > /dev/null
await '"event":"message_sent".*"delivered":false' 32
check "a 202 is reported as accepted, not delivered" "$?"
grep -q "MESSAGE accepted but not delivered: text nobody can route" "$tmp/server.log"
check "the PBX took the text without delivering it" "$?"
# The cause is the server, so the setting to change is named once per run and
# not under every send: two 202s must produce one line.
grep -q "give the endpoint a message context" "$tmp/panel.log"
check "the log names the setting that would deliver texts" "$?"
post "sms 1003 another text nobody can route" > /dev/null
await '"event":"message_sent".*"delivered":false' 32
check "a second 202 is still reported as accepted" "$?"
hint_lines=$(grep -c "give the endpoint a message context" "$tmp/panel.log")
check "and the hint is not repeated for it" "$([ "$hint_lines" = 1 ] && echo 0 || echo 1)"
rm -f "$tmp/accept-only"

echo "== finding a conversation by what was written =="
# The inbox filter runs in the dialer for the same reason as the calls one: the
# page holds no messages. A conversation comes back only when one of its
# messages holds every word, and it shows that message rather than its latest.
grep -q 'id="boardframe"' "$tmp/page.html"; check "the messages tab frames the AAWS Messages board" "$?"
grep -q 'const BOARD_URL = "http://10.0.0.150:8089/m"' "$tmp/page.html"
check "the page points the frame at the board" "$?"
grep -q 'const PANEL_VERSION = "[0-9]*\.[0-9]*"' "$tmp/page.html"
check "the page carries its panel version" "$?"
# The poll body is one JSON line, so count occurrences, not matching lines.
thread_snaps() { poll | grep -o '"type":"threads"' | wc -l; }
wait_threads() {
    local before="$1" i=0
    while [ "$i" -lt 24 ]; do
        [ "$(thread_snaps)" -gt "$before" ] && return 0
        sleep 0.25
        i=$((i + 1))
    done
    return 1
}
before=$(thread_snaps)
post "threads panel" > /dev/null
wait_threads "$before"; check "the dialer answers a conversation search" "$?"
poll | grep '"type":"threads"' | tail -1 | grep -q '"peer":"1002"'
check "a word the thread holds keeps it in the list" "$?"
poll | grep '"type":"threads"' | tail -1 | grep -q '"last":"hello from the panel"'
check "the row shows the message that matched" "$?"
before=$(thread_snaps)
post "threads nosuchword" > /dev/null
wait_threads "$before"; check "a search that matches nothing is answered" "$?"
poll | grep '"type":"threads"' | tail -1 | grep -q '"items":\[\]'
check "and it comes back as an empty list" "$?"

echo "== settings round trip =="
post "settings" > /dev/null
await '"type":"settings"' 32; check "the settings snapshot includes the config" "$?"
post 'save-settings {"account.display_name":"Panel Two"}' > /dev/null
await '"event":"settings_applied"' 32; check "saving settings reconnects in place" "$?"
post "settings" > /dev/null
await '"account.display_name":"Panel Two"' 32; check "the saved value is read back" "$?"

echo "== microphone probe from the setup tab"
grep -q 'id="probe"' "$tmp/page.html"; check "the setup tab has the mic test button" "$?"
# The button records one second from the configured device. Whether this box
# has a working one is not the point: every outcome has to come back as one
# `probe` line with a state and a message, so the tab can show it.
post "probe" > /dev/null
await '"type":"probe"' 40; check "the mic test answers with a probe line" "$?"
poll | grep -q '"type":"probe","state":"\(ok\|silent\|none\|failed\)","message":"[^"]'
check "the probe line carries a state and a message" "$?"

echo "== the transcript behind a call =="
# The backend still answers a transcript request for the GUIs that expand a
# call row. The browser panel has no transcript pane any more: calls and
# contacts rows carry a text button that opens the AAWS Messages board.
grep -q 'id="textnum"' "$tmp/page.html"; check "the Dial tab has a text button" "$?"
grep -q 'button\[data-text\]' "$tmp/page.html"; check "a call or contact row offers its text button" "$?"
post "history" > /dev/null
await '"type":"history"' 32; check "the history snapshot arrives" "$?"
call_id=$(poll | grep -o '"type":"history".*' | grep -o '"id":"[^"]*"' | head -1 | cut -d'"' -f4)
[ -n "$call_id" ]; check "each call in the snapshot carries an id ($call_id)" "$?"
if [ -n "$call_id" ]; then
    post "transcript $call_id" > /dev/null
    await '"type":"transcript"' 32; check "asking for one call's transcript is answered" "$?"
    poll | grep -q '"type":"transcript","id":"'"$call_id"'","peer":"[0-9]*","text":null'
    check "a call with no transcript answers null" "$?"
else
    check "asking for one call's transcript is answered" 1
    check "a call with no transcript answers null" 1
fi

# An id the store does not know is an error line, not a crash or a hang.
post "transcript nosuchcall" > /dev/null
await '"event":"error".*no such call' 32; check "an unknown call id is reported" "$?"

echo "== finding a call by what was said =="
# The filter runs in the dialer, which is the only side holding the stored
# transcripts; the page sends the words with the command it already used.
grep -q 'id="callfind"' "$tmp/page.html"; check "the calls tab has a find box" "$?"
grep -q 'function historyCommand' "$tmp/page.html"
check "the page sends the words with the history command" "$?"
# The poll body is one JSON line, so count occurrences, not matching lines.
histories() { poll | grep -o '"type":"history"' | wc -l; }
wait_history() {
    local before="$1" i=0
    while [ "$i" -lt 24 ]; do
        [ "$(histories)" -gt "$before" ] && return 0
        sleep 0.25
        i=$((i + 1))
    done
    return 1
}
before=$(histories)
post "history 20 1002" > /dev/null
wait_history "$before"; check "the dialer answers a search" "$?"
poll | grep '"type":"history"' | tail -1 | grep -q '"peer":"1002"'
check "a word the call holds keeps it in the list" "$?"
# There is no transcript behind these calls, so the row has no line to show -
# the field is still there, which is what the page checks before drawing one.
poll | grep '"type":"history"' | tail -1 | grep -q '"match":'
check "a row carries the matching line, null without a transcript" "$?"
grep -q 'match: ' "$tmp/page.html"; check "the page draws the matching line under a row" "$?"
grep -q 'function markWords' "$tmp/page.html"
check "the page marks the words that matched in that line" "$?"
before=$(histories)
post "history 20 nosuchword" > /dev/null
wait_history "$before"; check "a search that matches nothing is answered" "$?"
poll | grep '"type":"history"' | tail -1 | grep -q '"items":\[\]'
check "and it comes back as an empty list" "$?"

echo "== gui without quickshell =="
# The fallback starts a second dialer, so it needs its own SIP port and storage:
# sharing them with the panel above made its child die of AddressInUse, and the
# URL was printed only just before the child took the panel down with it.
sed -e 's|^local_port = 25091|local_port = 25092|' \
    -e "s|/tmp/voipdialer-panel/data|$tmp/gui-data|" \
    "$tmp/dialer.toml" > "$tmp/gui.toml"
env PATH=/nonexistent VOIPDIALER_NO_BROWSER=1 "$bin" --config "$tmp/gui.toml" gui > "$tmp/gui.log" 2>&1 &
gui_pid=$!
for _ in $(seq 1 40); do
    grep -q "panel: http://127.0.0.1" "$tmp/gui.log" 2>/dev/null && break
    sleep 0.25
done
grep -q "quickshell (qs) is not installed" "$tmp/gui.log"; check "gui falls back to the browser panel without qs" "$?"
grep -q "panel: http://127.0.0.1" "$tmp/gui.log"; check "the fallback serves the panel" "$?"
if grep -q "AddressInUse\|fatal:" "$tmp/gui.log"; then
    check "the fallback's dialer keeps running" 1
else
    check "the fallback's dialer keeps running" 0
fi
kill -TERM "$gui_pid" 2>/dev/null
sleep 0.6

echo "== closing the panel =="
drag_child=$(pgrep -P "$panel_pid" | head -1)
kill -TERM "$panel_pid" 2>/dev/null
sleep 1
if kill -0 "$panel_pid" 2>/dev/null; then
    check "the panel exits on SIGTERM" 1
else
    check "the panel exits on SIGTERM" 0
fi
if [ -n "${drag_child:-}" ] && kill -0 "$drag_child" 2>/dev/null; then
    check "the dialer child goes with it" 1
    kill "$drag_child" 2>/dev/null
else
    check "the dialer child goes with it" 0
fi
panel_pid=""

echo
echo "== $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
