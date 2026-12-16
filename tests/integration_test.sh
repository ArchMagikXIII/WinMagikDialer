#!/usr/bin/env bash
# End-to-end test: runs the dialer against tests/fake_sip_server.py.
set -uo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
home="$here"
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

tmp="/tmp/voipdialer-e2e"
rm -rf "$tmp"
mkdir -p "$tmp"

cat > "$tmp/dialer.toml" <<'EOF'
[server]
host = "127.0.0.1"
port = 25060
local_port = 25070
register = true
expiry = 60
keepalive_secs = 30
ring_timeout_secs = 10

[account]
username = "1001"
password = "secret"
display_name = "Test Phone"
number = "1001"

[audio]
enabled = true
capture = false
playback = false
record = true

[ai]
enabled = true
auto_summarize = true
# Stand-in for a local model: the transcript is this command's stdout.
transcribe_cmd = "sh -c \"printf 'a recorded call' \""

[dial]
ring_timeout_secs = 8

[storage]
dir = "/tmp/voipdialer-e2e/data"
EOF

echo "== starting fake SIP server =="
python3 "$here/tests/fake_sip_server.py" 25060 > "$tmp/server.log" 2>&1 &
server_pid=$!
trap 'kill $server_pid 2>/dev/null' EXIT
sleep 0.6

echo "== register =="
"$bin" --config "$tmp/dialer.toml" register > "$tmp/register.log" 2>&1
check "registration succeeds" "$?"
grep -q "digest check: ok" "$tmp/server.log"; check "digest auth verified by server" "$?"

echo "== outbound sms =="
"$bin" --config "$tmp/dialer.toml" sms 1002 "hello from the dialer" > "$tmp/sms.log" 2>&1
check "sms command succeeds" "$?"
"$bin" --config "$tmp/dialer.toml" sms 1002 "second line" > /dev/null 2>&1
sleep 0.3
grep -q "MESSAGE received: hello from the dialer" "$tmp/server.log"; check "server received the sms" "$?"

echo "== outbound call with RTP =="
( sleep 3; echo "s"; sleep 1; echo "h" ) | "$bin" --config "$tmp/dialer.toml" call 1002 > "$tmp/call.log" 2>&1
check "call command exits cleanly" "$?"
grep -q "INVITE answered" "$tmp/server.log"; check "server answered the invite" "$?"
grep -q "call connected" "$tmp/call.log"; check "dialer reports a connected call" "$?"
grep -q "BYE" "$tmp/server.log"; check "dialer sent BYE on hangup" "$?"
grep -q "RTCP RR from client" "$tmp/server.log"; check "dialer sends RTCP receiver reports" "$?"
grep -Eq "media: +in [1-9][0-9]* out 0 lost 1 jitter [0-9]+ ms rtt unknown" "$tmp/call.log"; check "status shows the RTCP media statistics" "$?"

sleep 0.5
wav=$(ls "$tmp"/data/recordings/*.wav 2>/dev/null | head -1)
if [ -n "${wav:-}" ]; then
    size=$(stat -c%s "$wav")
    [ "$size" -gt 2000 ]; check "call recording written ($wav, $size bytes)" "$?"
else
    check "call recording written" "1"
fi

if [ -n "${wav:-}" ]; then
    python3 - "$wav" <<'PY'
import struct, sys, wave
w = wave.open(sys.argv[1])
frames = w.readframes(w.getnframes())
samples = struct.unpack("<%dh" % (len(frames) // 2), frames)
rms = (sum(s * s for s in samples) / max(len(samples), 1)) ** 0.5
print("  recording rms=%.0f frames=%d" % (rms, len(samples)))
sys.exit(0 if rms > 300 else 1)
PY
    check "recording contains the received tone" "$?"
fi

echo "== local transcription at hangup =="
grep -q '"transcript":"a recorded call"' /tmp/voipdialer-e2e/data/calls.jsonl 2>/dev/null
check "hangup transcribed the recording with ai.transcribe_cmd" "$?"
grep -q "call transcript saved (no ai.api_key" "$tmp/call.log"
check "no api key: transcript stored, summary skipped" "$?"

# Reading the transcript back is a store lookup, not a transcription: the
# command prints what hangup already saved and needs no model or key.
echo "== reading a stored transcript back =="
"$bin" --config "$tmp/dialer.toml" transcript last > "$tmp/read.log" 2>&1
check "transcript last exits 0" "$?"
grep -qx "a recorded call" "$tmp/read.log"
check "it prints the text stored at hangup" "$?"
# The listing's six-character id is enough to name the call again.
call_id=$(grep -o '"id":"[^"]*"' /tmp/voipdialer-e2e/data/calls.jsonl 2>/dev/null | tail -1 | cut -d'"' -f4)
call_id=${call_id:0:6}
if [ -n "$call_id" ]; then
    "$bin" --config "$tmp/dialer.toml" transcript "$call_id" > "$tmp/read_id.log" 2>&1
    grep -qx "a recorded call" "$tmp/read_id.log"
    check "transcript <id> reads the call the listing names" "$?"
else
    check "transcript <id> reads the call the listing names" 1
fi
"$bin" --config "$tmp/dialer.toml" transcript nosuchcall > "$tmp/read_bad.log" 2>&1
[ "$?" -eq 1 ] && grep -q "no such call" "$tmp/read_bad.log"
check "an unknown call is named and exits 1" "$?"

# A piped script is already at EOF when the first command runs, because the
# reader thread drains the pipe at once. The loop used to stop at that point and
# run only what it had read so far; every queued command has to run first.
echo "== a piped burst of ipc commands =="
(printf 'transcript last\ntranscript last\nhistory 1\nquit\n') |
    "$bin" --config "$tmp/dialer.toml" ipc > "$tmp/burst.log" 2>/dev/null
burst=$(grep -c '"type":"transcript"' "$tmp/burst.log")
[ "$burst" -eq 2 ]; check "both piped transcript commands answer ($burst of 2)" "$?"
grep -q '"type":"history"' "$tmp/burst.log"
check "the command after them runs too" "$?"

# Registration waits on the server, and that wait used to sit in front of the
# first line `ipc` wrote: a server that never answered left the panel blank for
# the whole 8 s timeout. `ready`, the state line and the opening commands have
# to come out while the connection is still silent.
echo "== ipc answers before a silent server times out =="
silent="/tmp/voipdialer-e2e-silent"
rm -rf "$silent" && mkdir -p "$silent"
cat > "$silent/silent.py" <<'PY'
import socket, sys

sock = socket.socket()
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.bind(("127.0.0.1", int(sys.argv[1])))
sock.listen(4)
held = []
while True:
    held.append(sock.accept()[0])  # connected, never answered
PY
python3 "$silent/silent.py" 25860 > "$silent/silent.log" 2>&1 &
silent_pid=$!
sleep 0.6
sed -e 's/port = 25060/port = 25860/' \
    -e 's/local_port = 25070/local_port = 25861/' \
    -e 's/^register = true/transport = "tcp"\nregister = true/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-silent/data#' \
    "$tmp/dialer.toml" > "$silent/dialer.toml"
(printf 'status\nquit\n') |
    timeout 4 "$bin" --config "$silent/dialer.toml" ipc > "$silent/ipc.log" 2>/dev/null
check "ipc exits without waiting for the server" "$?"
grep -q '"event":"ready"' "$silent/ipc.log"
check "the panel hears ready while the server is silent" "$?"
grep -q '"type":"state"' "$silent/ipc.log"
check "and gets call state before the registration attempt" "$?"
kill "$silent_pid" 2>/dev/null

echo "== inbox (inbound message received mid-call) =="
"$bin" --config "$tmp/dialer.toml" inbox 1002 > "$tmp/inbox.log" 2>&1
check "inbox lists messages" "$?"
grep -q "hello from server" "$tmp/inbox.log"; check "inbound message stored" "$?"
grep -q "hello from the dialer" "$tmp/inbox.log"; check "outbound message stored" "$?"

# The inbox search reads the message text, which is the part of a conversation
# no peer list or summary shows, and needs every word to be there.
echo "== searching the inbox =="
"$bin" --config "$tmp/dialer.toml" inbox --find server > "$tmp/inbox_find.log" 2>&1
check "inbox --find exits 0" "$?"
grep -q "1 of 3 messages match 'server'" "$tmp/inbox_find.log"
check "it says how many messages match" "$?"
grep -q "hello from server" "$tmp/inbox_find.log"; check "the matching message is printed" "$?"
if grep -q "hello from the dialer" "$tmp/inbox_find.log"; then
    check "messages without the word are left out" 1
else
    check "messages without the word are left out" 0
fi
"$bin" --config "$tmp/dialer.toml" inbox --find nosuchword > "$tmp/inbox_none.log" 2>&1
[ "$?" -eq 0 ] && grep -q "No messages match 'nosuchword' (3 stored)" "$tmp/inbox_none.log"
check "a word no message holds says so and still exits 0" "$?"
(printf 'threads server\nthreads nosuchword\nquit\n') |
    "$bin" --config "$tmp/dialer.toml" ipc > "$tmp/inbox_ipc.log" 2>/dev/null
grep -q '"peer":"1002","unread":0,"count":1,"last":"hello from server"' "$tmp/inbox_ipc.log"
check "ipc threads <words> filters the inbox the same way" "$?"
grep -q '"items":\[\]' "$tmp/inbox_ipc.log"
check "and an unmatched word comes back empty" "$?"

echo "== call history =="
"$bin" --config "$tmp/dialer.toml" calls > "$tmp/calls.log" 2>&1
check "calls lists history" "$?"
grep -q "1002" "$tmp/calls.log"; check "call record has the peer" "$?"

# The search reaches the stored transcript, which is the only place the words
# of a call are kept - the listing itself prints just the summary's first line.
echo "== searching the call list =="
"$bin" --config "$tmp/dialer.toml" calls recorded > "$tmp/calls_find.log" 2>&1
check "calls <word> exits 0" "$?"
grep -q "calls match 'recorded'" "$tmp/calls_find.log"
check "it says how many calls match" "$?"
grep -q "1002" "$tmp/calls_find.log"; check "a word said in the call finds it" "$?"
grep -q "match: a recorded call" "$tmp/calls_find.log"
check "the listing shows the line the word was on" "$?"
"$bin" --config "$tmp/dialer.toml" calls nosuchword > "$tmp/calls_none.log" 2>&1
[ "$?" -eq 0 ] && grep -q "No calls match 'nosuchword'" "$tmp/calls_none.log"
check "a word no call holds says so and still exits 0" "$?"
(printf 'history 20 recorded\nhistory 20 nosuchword\nquit\n') |
    "$bin" --config "$tmp/dialer.toml" ipc > "$tmp/calls_ipc.log" 2>/dev/null
grep -q '"items":\[{"id"' "$tmp/calls_ipc.log"
check "ipc history <words> filters the same way" "$?"
grep -q '"match":"a recorded call"' "$tmp/calls_ipc.log"
check "the ipc row carries the line that matched" "$?"
grep -q '"items":\[\]' "$tmp/calls_ipc.log"
check "and an unmatched word comes back empty" "$?"

echo "== encrypted call with SRTCP =="
sed -e 's/local_port = 25070/local_port = 25071/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e/srtp-data#' \
    -e 's/^record = true/record = true\nsrtp = true/' \
    "$tmp/dialer.toml" > "$tmp/dialer-srtp.toml"

( sleep 3; echo "s"; sleep 1; echo "h" ) | "$bin" --config "$tmp/dialer-srtp.toml" call 1002 > "$tmp/call-srtp.log" 2>&1
check "encrypted call exits cleanly" "$?"
grep -q "SRTP enabled" "$tmp/call-srtp.log"; check "dialer enabled SRTP on the encrypted call" "$?"
grep -q "SRTCP report from client (index 0" "$tmp/server.log"; check "encrypted call sends SRTCP reports" "$?"

echo
echo "passed: $pass   failed: $fail"
echo "logs: $tmp"
[ "$fail" -eq 0 ]

echo "== incoming call (server dials us) =="
tmp2="/tmp/voipdialer-e2e-incoming"
rm -rf "$tmp2" && mkdir -p "$tmp2"
sed -e 's/local_port = 25070/local_port = 25170/' \
    -e 's/port = 25060/port = 25160/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-incoming/data#' \
    -e 's/ring_timeout_secs = 8/ring_timeout_secs = 8\nauto_answer = true/' \
    "$tmp/dialer.toml" > "$tmp2/dialer.toml"

INVITE_AFTER_REGISTER=1 python3 "$here/tests/fake_sip_server.py" 25160 > "$tmp2/server.log" 2>&1 &
server2_pid=$!
trap 'kill $server_pid $server2_pid 2>/dev/null' EXIT
sleep 0.6

( sleep 7; echo quit ) | "$bin" --config "$tmp2/dialer.toml" shell > "$tmp2/shell.log" 2>&1
check "shell exits cleanly" "$?"
grep -q "client answered incoming call" "$tmp2/server.log"; check "dialer answered the incoming INVITE with SDP" "$?"
grep -q "call answered" "$tmp2/shell.log"; check "shell reports the answered call" "$?"
grep -q "remote party hung up" "$tmp2/shell.log"; check "shell handles remote BYE" "$?"
wav2=$(ls "$tmp2"/data/recordings/*.wav 2>/dev/null | head -1)
if [ -n "${wav2:-}" ]; then
    python3 - "$wav2" <<'PY'
import struct, sys, wave
w = wave.open(sys.argv[1])
frames = w.readframes(w.getnframes())
samples = struct.unpack("<%dh" % (len(frames) // 2), frames)
rms = (sum(s * s for s in samples) / max(len(samples), 1)) ** 0.5
print("  incoming recording rms=%.0f frames=%d" % (rms, len(samples)))
sys.exit(0 if rms > 300 else 1)
PY
    check "incoming call audio recorded" "$?"
else
    check "incoming call audio recorded" "1"
fi

echo
echo "total passed: $pass   failed: $fail"
[ "$fail" -eq 0 ]

echo "== video send (H.264 over RTP) =="
tmp3="/tmp/voipdialer-e2e-video"
rm -rf "$tmp3" && mkdir -p "$tmp3"
sed -e 's/local_port = 25070/local_port = 25270/' \
    -e 's/port = 25060/port = 25260/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-video/data#' \
    "$tmp/dialer.toml" > "$tmp3/dialer.toml"
cat >> "$tmp3/dialer.toml" <<'EOF'

[video]
enabled = true
source = "testsrc"
display = false
width = 320
height = 240
fps = 10
EOF

VIDEO=1 python3 "$here/tests/fake_sip_server.py" 25260 > "$tmp3/server.log" 2>&1 &
server3_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid 2>/dev/null' EXIT
sleep 0.6

( sleep 4; echo h ) | "$bin" --config "$tmp3/dialer.toml" video 1002 > "$tmp3/call.log" 2>&1
check "video call exits cleanly" "$?"
sleep 1
vp=$(grep -o "video packets: [0-9]*" "$tmp3/server.log" | tail -1 | awk '{print $3}')
if [ -n "${vp:-}" ] && [ "$vp" -gt 10 ]; then
    check "dialer sent H.264 RTP packets ($vp packets)" "0"
else
    check "dialer sent H.264 RTP packets" "1"
fi

echo
echo "all checks: passed: $pass   failed: $fail"
[ "$fail" -eq 0 ]

echo "== invite retransmission + CANCEL =="
tmp4="/tmp/voipdialer-e2e-cancel"
rm -rf "$tmp4" && mkdir -p "$tmp4"
sed -e 's/local_port = 25070/local_port = 25370/' \
    -e 's/port = 25060/port = 25360/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-cancel/data#' \
    "$tmp/dialer.toml" > "$tmp4/dialer.toml"

INVITE_AFTER_REGISTER=1 RETRANSMIT=1 python3 "$here/tests/fake_sip_server.py" 25360 > "$tmp4/server.log" 2>&1 &
server4_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid 2>/dev/null' EXIT
sleep 0.6

( sleep 4; echo quit ) | "$bin" --config "$tmp4/dialer.toml" shell > "$tmp4/shell.log" 2>&1
check "shell exits after cancelled invite" "$?"
grep -q "incoming call cancelled by caller" "$tmp4/shell.log"; check "client handled CANCEL" "$?"
grep -q "response 487" "$tmp4/server.log"; check "client answered pending INVITE with 487" "$?"
if grep -q "client answered incoming call" "$tmp4/server.log"; then
    check "cancelled call was not answered" "1"
else
    check "cancelled call was not answered" "0"
fi

echo
echo "final: passed: $pass   failed: $fail"
[ "$fail" -eq 0 ]

echo "== outbound proxy routing =="
tmp5="/tmp/voipdialer-e2e-proxy"
rm -rf "$tmp5" && mkdir -p "$tmp5"
# `host` cannot resolve, so only the proxy address can carry the signalling.
cat > "$tmp5/dialer.toml" <<'EOF'
[server]
host = "sip.invalid"
port = 25960
outbound_proxy = "127.0.0.1:25960"
local_port = 25970
register = true
expiry = 60

[account]
username = "1001"
password = "secret"
display_name = "Test Phone"
number = "1001"

[audio]
enabled = true
capture = false
playback = false
record = false

[storage]
dir = "/tmp/voipdialer-e2e-proxy/data"
EOF

python3 "$here/tests/fake_sip_server.py" 25960 > "$tmp5/server.log" 2>&1 &
server5_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid 2>/dev/null' EXIT
sleep 0.6

"$bin" --config "$tmp5/dialer.toml" register > "$tmp5/register.log" 2>&1
check "registration through the outbound proxy" "$?"
grep -q "digest check: ok" "$tmp5/server.log"; check "proxy verified the digest" "$?"
# The same config without the proxy cannot reach the unresolvable host.
sed -e 's/^outbound_proxy.*//' \
    -e 's/local_port = 25970/local_port = 25971/' \
    -e 's#/tmp/voipdialer-e2e-proxy/data#/tmp/voipdialer-e2e-proxy/data-direct#' \
    "$tmp5/dialer.toml" > "$tmp5/direct.toml"
"$bin" --config "$tmp5/direct.toml" register > "$tmp5/direct.log" 2>&1
direct_rc=$?
[ "$direct_rc" -ne 0 ]; check "registration fails without the proxy (host is unresolvable)" "$?"

echo
echo "proxy: passed: $pass   failed: $fail"
[ "$fail" -eq 0 ]

echo "== ipc save-settings applies without a restart =="
tmp6="/tmp/voipdialer-e2e-ipc"
rm -rf "$tmp6" && mkdir -p "$tmp6"
cat > "$tmp6/dialer.toml" <<'TOML'
[server]
host = "127.0.0.1"
port = 25460
local_port = 25470
register = true
expiry = 60

[account]
username = "1001"
password = "secret"
display_name = "Test Phone"
number = "1001"

[audio]
enabled = true
capture = false
playback = false
record = false

[storage]
dir = "/tmp/voipdialer-e2e-ipc/data"
TOML

python3 "$here/tests/fake_sip_server.py" 25460 > "$tmp6/server.log" 2>&1 &
server6_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid 2>/dev/null' EXIT
sleep 0.6

# The settings reply is requested twice, before and after the save: a dialer
# that only exits (the old behaviour) would never answer the second one.
( sleep 1.5
  echo "settings"
  sleep 0.5
  echo 'save-settings {"audio.codec":"alaw","dial.dial_prefix":"9","video.fps":"12","account.display_name":"Renamed Phone"}'
  sleep 1.5
  echo "settings"
  sleep 0.5
  echo "quit"
) | "$bin" --config "$tmp6/dialer.toml" ipc > "$tmp6/ipc.log" 2>&1
check "ipc exits cleanly after saving" "$?"

grep -q '"event":"settings_applied"' "$tmp6/ipc.log"; check "save produced settings_applied" "$?"
replies=$(grep -c '"type":"settings"' "$tmp6/ipc.log")
[ "${replies:-0}" -ge 2 ]; check "the dialer kept answering after the save ($replies replies)" "$?"
grep -q 'codec = "alaw"' "$tmp6/dialer.toml" && grep -q 'dial_prefix = "9"' "$tmp6/dialer.toml" \
    && grep -q 'fps = 12' "$tmp6/dialer.toml"
check "the config file carries the new values" "$?"
grep -q 'display_name = "Renamed Phone"' "$tmp6/dialer.toml"; check "text values are written too" "$?"

echo "== blind transfer (REFER) =="
tmp7="/tmp/voipdialer-e2e-transfer"
rm -rf "$tmp7" && mkdir -p "$tmp7"
sed -e 's/local_port = 25070/local_port = 25570/' \
    -e 's/port = 25060/port = 25560/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-transfer/data#' \
    "$tmp/dialer.toml" > "$tmp7/dialer.toml"

python3 "$here/tests/fake_sip_server.py" 25560 > "$tmp7/server.log" 2>&1 &
server7_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid 2>/dev/null' EXIT
sleep 0.6

( sleep 3; echo "t 1099"; sleep 1 ) | "$bin" --config "$tmp7/dialer.toml" call 1002 > "$tmp7/call.log" 2>&1
check "transfer command exits cleanly" "$?"
grep -q "REFER to <sip:1099@" "$tmp7/server.log"; check "server received the REFER" "$?"
grep -q "refer-sub: false" "$tmp7/server.log"; check "REFER asks for no implicit subscription" "$?"
grep -q "referred-by: <sip:1001@" "$tmp7/server.log"; check "REFER carries Referred-By" "$?"
grep -q "call transferred to 1099" "$tmp7/call.log"; check "dialer reports the transfer" "$?"
grep -q "BYE" "$tmp7/server.log"; check "dialer ends the call after the transfer" "$?"

echo "== call waiting (second INVITE, hold and resume) =="
tmp8="/tmp/voipdialer-e2e-waiting"
rm -rf "$tmp8" && mkdir -p "$tmp8"
sed -e 's/local_port = 25070/local_port = 25571/' \
    -e 's/port = 25060/port = 25561/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-waiting/data#' \
    "$tmp/dialer.toml" > "$tmp8/dialer.toml"

SECOND_INCOMING=1 python3 "$here/tests/fake_sip_server.py" 25561 > "$tmp8/server.log" 2>&1 &
server8_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid 2>/dev/null' EXIT
sleep 0.6

( sleep 3; echo "a"; sleep 2; echo "h"; sleep 1; echo "x"; sleep 1; echo "h" ) \
    | "$bin" --config "$tmp8/dialer.toml" call 1002 > "$tmp8/call.log" 2>&1
check "call waiting exits cleanly" "$?"
grep -q "call waiting from 1004" "$tmp8/call.log"; check "the second INVITE rings as call waiting" "$?"
grep -q "re-INVITE in dialog, direction sendonly" "$tmp8/server.log"; check "answering puts the first call on hold" "$?"
grep -q "sent parked re-INVITE (hold)" "$tmp8/server.log"; check "the server re-INVITEs the parked call" "$?"
grep -q "parked re-INVITE answered 200" "$tmp8/server.log"; check "the parked call's re-INVITE is answered, not refused" "$?"
grep -q "re-INVITE accepted: call on hold" "$tmp8/call.log"; check "the dialer applies the hold to the parked call" "$?"
grep -q "re-INVITE in dialog, direction sendrecv" "$tmp8/server.log"; check "hanging up resumes the first call" "$?"
grep -q "call resumed (1002)" "$tmp8/call.log"; check "the dialer reports the resumed call" "$?"
grep -q "cannot swap: no call waiting" "$tmp8/call.log"; check "swap refuses when nothing waits" "$?"

echo "== daemon (headless: answer, then stop on SIGTERM) =="
tmp10="/tmp/voipdialer-e2e-daemon"
rm -rf "$tmp10" && mkdir -p "$tmp10"
sed -e 's/local_port = 25070/local_port = 25573/' \
    -e 's/port = 25060/port = 25563/' \
    -e 's/ring_timeout_secs = 8/ring_timeout_secs = 5\nauto_answer = true/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-daemon/data#' \
    "$tmp/dialer.toml" > "$tmp10/dialer.toml"

INVITE_AFTER_REGISTER=1 python3 "$here/tests/fake_sip_server.py" 25563 > "$tmp10/server.log" 2>&1 &
server10_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid $server9_pid $server10_pid 2>/dev/null' EXIT
sleep 0.6

"$bin" --config "$tmp10/dialer.toml" daemon > "$tmp10/daemon.log" 2>&1 &
daemon_pid=$!
sleep 7
kill -TERM "$daemon_pid" 2>/dev/null
wait "$daemon_pid"
check "the daemon exits 0 on SIGTERM" "$?"
grep -q "client answered incoming call" "$tmp10/server.log"; check "the daemon answers a call" "$?"
grep -q "daemon: call with 1003 is up" "$tmp10/daemon.log"; check "the daemon logs the call" "$?"
grep -q "daemon: stopped" "$tmp10/daemon.log"; check "the daemon logs its shutdown" "$?"

# Without dial.auto_answer the headless daemon declines after the ring
# timeout, and the server sees the 480.
echo "== daemon (no auto_answer: decline 480) =="
tmp11="/tmp/voipdialer-e2e-daemon-decline"
rm -rf "$tmp11" && mkdir -p "$tmp11"
sed -e 's/local_port = 25070/local_port = 25574/' \
    -e 's/port = 25060/port = 25564/' \
    -e 's|ring_timeout_secs = 8|ring_timeout_secs = 2\nauto_answer = false|' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-daemon-decline/data#' \
    "$tmp/dialer.toml" > "$tmp11/dialer.toml"

INVITE_AFTER_REGISTER=1 python3 "$here/tests/fake_sip_server.py" 25564 > "$tmp11/server.log" 2>&1 &
server11_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid $server9_pid $server10_pid $server11_pid 2>/dev/null' EXIT
sleep 0.6

"$bin" --config "$tmp11/dialer.toml" daemon > "$tmp11/daemon.log" 2>&1 &
daemon_pid=$!
sleep 6
kill -TERM "$daemon_pid" 2>/dev/null
wait "$daemon_pid"
check "the declining daemon exits 0" "$?"
grep -q "response 480" "$tmp11/server.log"; check "the ring timeout declines with 480" "$?"
grep -q "daemon: nothing here to answer" "$tmp11/daemon.log"; check "the daemon says why it declined" "$?"

echo "== doctor --json (machine-readable checks) =="
tmp9="/tmp/voipdialer-e2e-doctor"
rm -rf "$tmp9" && mkdir -p "$tmp9"
sed -e 's/local_port = 25070/local_port = 25572/' \
    -e 's/port = 25060/port = 25562/' \
    -e 's/register = true/register = false/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-doctor/data#' \
    "$tmp/dialer.toml" > "$tmp9/dialer.toml"

python3 "$here/tests/fake_sip_server.py" 25562 > "$tmp9/server.log" 2>&1 &
server9_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid $server9_pid $server10_pid $server11_pid 2>/dev/null' EXIT
sleep 0.6

"$bin" --config "$tmp9/dialer.toml" doctor --json > "$tmp9/doctor.json" 2> "$tmp9/doctor.err"
check "doctor --json exits 0" "$?"
python3 - "$tmp9/doctor.json" <<'PY'
import json, sys

doc = json.load(open(sys.argv[1]))
assert doc["ok"] is True, doc
assert doc["version"] == "0.2.7", doc
names = [section["name"] for section in doc["sections"]]
assert names[:2] == ["config", "network"], names
network = doc["sections"][1]["checks"][0]
assert network["status"] == "ok", network
assert "25562" in network["message"], network
for section in doc["sections"]:
    for check in section["checks"]:
        assert check["status"] in {"ok", "missing", "failed"}, check
        assert check["message"], check
PY
check "the JSON report has the sections and verdicts" "$?"
[ ! -s "$tmp9/doctor.err" ]
check "doctor --json prints nothing on stderr" "$?"

echo "== stereo recording gives a transcript that names both sides =="
# The microphone is a stand-in `parec` (a real capture source is not needed),
# and the transcriber is run once per channel: the scratch file's name says
# which side it holds, so a labelled transcript proves the split really
# happened. The fake PBX streams its tone into the other channel.
tmp12="/tmp/voipdialer-e2e-stereo"
rm -rf "$tmp12" && mkdir -p "$tmp12/bin"
cat > "$tmp12/bin/parec" <<'SH'
#!/usr/bin/env bash
# Stand-in capture source: a 440 Hz tone at the rate the dialer asks for, in
# 20 ms blocks, for as long as the recording runs.
rate=8000
for a in "$@"; do case "$a" in --rate=*) rate="${a#--rate=}" ;; esac; done
exec python3 - "$rate" <<'PY'
import math, struct, sys

rate = int(sys.argv[1])
count = rate // 50
frame = struct.pack(
    "<%dh" % count,
    *[int(9000 * math.sin(2 * math.pi * 440 * i / rate)) for i in range(count)],
)
out = sys.stdout.buffer
while True:
    out.write(frame)
    out.flush()
PY
SH
chmod +x "$tmp12/bin/parec"

cat > "$tmp12/bin/transcribe.sh" <<'SH'
#!/bin/sh
# Stand-in model: one run per channel, so the answer says which one it got.
case "$1" in
    *.me.wav) printf 'I will call you back' ;;
    *) printf 'can you hear me now' ;;
esac
SH
chmod +x "$tmp12/bin/transcribe.sh"

sed -e 's/local_port = 25070/local_port = 25870/' \
    -e 's/port = 25060/port = 25860/' \
    -e 's/^capture = false/capture = true/' \
    -e "s#^transcribe_cmd = .*#transcribe_cmd = \"$tmp12/bin/transcribe.sh {wav}\"#" \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-stereo/data#' \
    "$tmp/dialer.toml" > "$tmp12/dialer.toml"

python3 "$here/tests/fake_sip_server.py" 25860 > "$tmp12/server.log" 2>&1 &
server12_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid $server9_pid $server10_pid $server11_pid $server12_pid 2>/dev/null' EXIT
sleep 0.6

( sleep 3; echo "s"; sleep 1; echo "h" ) \
    | PATH="$tmp12/bin:$PATH" "$bin" --config "$tmp12/dialer.toml" call 1002 > "$tmp12/call.log" 2>&1
check "the stereo call exits cleanly" "$?"

wav12=$(ls "$tmp12"/data/recordings/*.wav 2>/dev/null | head -1)
if [ -n "${wav12:-}" ]; then
    python3 - "$wav12" <<'PY'
import struct, sys, wave

w = wave.open(sys.argv[1])
frames = w.readframes(w.getnframes())
samples = struct.unpack("<%dh" % (len(frames) // 2), frames)
left = max(abs(s) for s in samples[0::2])
right = max(abs(s) for s in samples[1::2])
print("  channels=%d left peak=%d right peak=%d" % (w.getnchannels(), left, right))
sys.exit(0 if w.getnchannels() == 2 and min(left, right) > 256 else 1)
PY
    check "the recording is stereo, with audio on both sides" "$?"
else
    check "the recording is stereo, with audio on both sides" "1"
fi
# `Me: ...` and then `Peer: ...`, with the JSON newlines as written.
grep -qF 'Me: I will call you back\n\nPeer: can you hear me now' "$tmp12/data/calls.jsonl" 2>/dev/null
check "the stored transcript names both sides in order" "$?"
# Both sides spoke, so the transcript closes with how long each one did.
grep -qE 'Talk time: Me [0-9]+(m [0-9]{2})?s, Peer [0-9]+(m [0-9]{2})?s' "$tmp12/data/calls.jsonl" 2>/dev/null
check "the transcript says how long each side spoke" "$?"
leftovers=$(ls "$tmp12"/data/recordings | wc -l)
[ "${leftovers:-0}" -eq 1 ]; check "the channel copies are cleaned up after transcription" "$?"

# The per-side numbers are in the stored transcript, so the listing can show
# them without a second copy in the call record.
"$bin" --config "$tmp12/dialer.toml" calls --limit 1 > "$tmp12/calls.log" 2>&1
grep -q "talk time: Me " "$tmp12/calls.log"
check "the call listing shows who spoke for how long" "$?"
# Two labelled blocks are two turns, and two transcriber runs.
grep -q "turns: 2" "$tmp12/calls.log"
check "the call listing says how many turns the transcript has" "$?"

# The same read-back on a labelled transcript: both blocks and the closing
# talk-time line, straight out of calls.jsonl.
"$bin" --config "$tmp12/dialer.toml" transcript last > "$tmp12/read.log" 2>&1
grep -q "Me: I will call you back" "$tmp12/read.log" && grep -q "Peer: can you hear me now" "$tmp12/read.log"
check "transcript last prints both labelled blocks" "$?"
grep -q "Talk time: Me " "$tmp12/read.log"
check "transcript last keeps the talk-time line" "$?"

# Opt-in `ai.split_turns`: the recording is cut into utterances and the
# transcriber runs once per turn, so the labels come from the turn files rather
# than from the two sides. Each turn file is scratch and has to be gone after.
echo "== turns interleaved by silence =="
cat > "$tmp12/bin/turns.sh" <<'SH'
#!/bin/sh
# Stand-in model for the turn files: the name says which turn it was given.
case "$1" in
    *.turn.*) printf 'turn %s' "$(basename "$1" | sed 's/.*\.\([0-9]*\)\.wav$/\1/')" ;;
    *) printf 'one block' ;;
esac
SH
chmod +x "$tmp12/bin/turns.sh"
sed -e 's/^\[ai\]$/[ai]\nsplit_turns = true/' \
    -e "s#^transcribe_cmd = .*#transcribe_cmd = \"$tmp12/bin/turns.sh {wav}\"#" \
    -e 's#/tmp/voipdialer-e2e-stereo/data#/tmp/voipdialer-e2e-turns/data#' \
    "$tmp12/dialer.toml" > "$tmp12/turns.toml"
( sleep 3; echo "s"; sleep 1; echo "h" ) \
    | PATH="$tmp12/bin:$PATH" "$bin" --config "$tmp12/turns.toml" call 1002 > "$tmp12/turns.log" 2>&1
check "the split-turns call exits cleanly" "$?"
turns_calls=/tmp/voipdialer-e2e-turns/data/calls.jsonl
grep -q 'Me: turn ' "$turns_calls" 2>/dev/null && grep -q 'Peer: turn ' "$turns_calls" 2>/dev/null
check "each side's utterance is labelled from its turn file" "$?"
leftover_turns=$(ls /tmp/voipdialer-e2e-turns/data/recordings/*.turn.*.wav 2>/dev/null | wc -l)
[ "${leftover_turns:-0}" -eq 0 ]; check "the turn WAVs are scratch, not recordings" "$?"
# Transcribing again says how many runs it took, which is the cost of the
# setting: the two stand-in sources are one turn each.
PATH="$tmp12/bin:$PATH" "$bin" --config "$tmp12/turns.toml" summarize last > "$tmp12/turns_sum.log" 2>&1
grep -q "transcribed 2 turns" "$tmp12/turns_sum.log"
check "summarize says how many turns it transcribed" "$?"

# `doctor --capture` records one second from the configured source. The same
# stand-in `parec` answers, so the check has to see a level, not silence.
PATH="$tmp12/bin:$PATH" "$bin" --config "$tmp12/dialer.toml" doctor --capture > "$tmp12/doctor.log" 2>&1
grep -q "capture probe: rms " "$tmp12/doctor.log"
check "doctor --capture reports the level of what it recorded" "$?"
# Plain `doctor` leaves the microphone alone; only the flag opens it.
PATH="$tmp12/bin:$PATH" "$bin" --config "$tmp12/dialer.toml" doctor > "$tmp12/doctor_plain.log" 2>&1
grep -q "capture probe" "$tmp12/doctor_plain.log"
[ "$?" -eq 1 ]; check "the capture probe runs only when asked" "$?"

# `doctor --transcribe` times one run of the configured command, which is what
# `ai.split_turns` multiplies by the number of turns.
PATH="$tmp12/bin:$PATH" "$bin" --config "$tmp12/turns.toml" doctor --transcribe > "$tmp12/doctor_ai.log" 2>&1
grep -q "transcriber probe: one run took " "$tmp12/doctor_ai.log"
check "doctor --transcribe times one transcriber run" "$?"
grep -q "turn splitting: on - one transcriber run per turn" "$tmp12/doctor_ai.log"
check "doctor says split turns cost one run each" "$?"
grep -q "at that rate a 10-turn call is about " "$tmp12/doctor_ai.log"
check "and turns that timing into a per-call estimate" "$?"
grep -q "transcriber probe" "$tmp12/doctor_plain.log"
[ "$?" -eq 1 ]; check "the transcriber probe runs only when asked" "$?"

# Hold has two audio halves that only the real media path can show: the peer's
# RTP keeps arriving (and is counted) but has to be written as silence, and the
# microphone keeps capture running but nothing may go out to the peer. Both
# stand-ins are already here: the fake server streams its tone, and `parec`
# keeps a real outgoing stream going.
echo "== hold silences the peer and stops sending audio =="
tmp13="/tmp/voipdialer-e2e-hold"
rm -rf "$tmp13" && mkdir -p "$tmp13/bin"
cp "$tmp12/bin/parec" "$tmp13/bin/parec"

sed -e 's/local_port = 25070/local_port = 25890/' \
    -e 's/port = 25060/port = 25880/' \
    -e 's/^capture = false/capture = true/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-hold/data#' \
    "$tmp/dialer.toml" > "$tmp13/dialer.toml"

COUNT_CLIENT_RTP=1 python3 "$here/tests/fake_sip_server.py" 25880 > "$tmp13/server.log" 2>&1 &
server13_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid $server9_pid $server10_pid $server11_pid $server12_pid $server13_pid 2>/dev/null' EXIT
sleep 0.6

# Hold for two seconds, long enough for a 1 s silent stretch to be unambiguous
# in the recording. `ipc` carries `hold` (a toggle), which the call loop does
# not, and its state line is the panel's own `held` field.
( sleep 1; echo "call 1002"; sleep 3; echo "hold"; sleep 0.5; echo "status"; sleep 1.5; echo "hold"; sleep 0.5; echo "hangup"; sleep 1; echo "quit" ) \
    | PATH="$tmp13/bin:$PATH" "$bin" --config "$tmp13/dialer.toml" ipc > "$tmp13/ipc.log" 2>&1
check "the hold call exits cleanly" "$?"
grep -q "call on hold" "$tmp13/ipc.log"; check "the dialer reports the hold" "$?"
grep -q "call resumed" "$tmp13/ipc.log"; check "the dialer reports the resume" "$?"
grep -q '"state":"active".*"held":true' "$tmp13/ipc.log"; check "the state line the panel reads carries held" "$?"
awk '/"held":true/{seen=1} seen && /"state":"active".*"held":false/{found=1} END{exit !found}' "$tmp13/ipc.log"
check "the state line drops held again on resume" "$?"
grep -q "re-INVITE in dialog, direction sendonly" "$tmp13/server.log"; check "hold is a sendonly re-INVITE" "$?"
grep -q "re-INVITE in dialog, direction sendrecv" "$tmp13/server.log"; check "resume is a sendrecv re-INVITE" "$?"

# What the client sent: the hold has to cut the outgoing stream, and the resume
# has to bring it back. The stand-in microphone runs unpaced, so the counts are
# rates rather than seconds: a handful of frames can be in flight when the
# offer arrives, but two seconds of a running stream could only be a large
# fraction of what the same stream sent before the hold.
rtp=$(python3 - "$tmp13/server.log" <<'PY'
import re, sys

text = open(sys.argv[1]).read()
bounds = {name: int(n) for name, n in re.findall(r"client RTP (before hold|during hold|total): (\d+)", text)}
if len(bounds) != 3:
    print("missing counts", bounds)
    sys.exit(1)
bounds["held"] = bounds["during hold"] - bounds["before hold"]
bounds["resumed"] = bounds["total"] - bounds["during hold"]
print("  ".join(f"{k}={v}" for k, v in bounds.items()))
sys.exit(
    0
    if bounds["before hold"] >= 1000
    and bounds["held"] <= bounds["before hold"] // 100
    and bounds["resumed"] >= 1000
    else 1
)
PY
)
[ "$?" -eq 0 ]; check "no RTP goes out while held, and it comes back on resume ($rtp)" "$?"

wav13=$(ls "$tmp13"/data/recordings/*.wav 2>/dev/null | head -1)
if [ -n "${wav13:-}" ]; then
    python3 - "$wav13" <<'PY'
import struct, sys, wave

w = wave.open(sys.argv[1])
if w.getnchannels() != 2:
    print("  not stereo")
    sys.exit(1)
rate = w.getframerate()
frames = w.readframes(w.getnframes())
samples = struct.unpack("<%dh" % (len(frames) // 2), frames)
peer = samples[1::2]  # the right channel carries what the far end sent
block = max(rate // 10, 1)  # 100 ms
peaks = [max(abs(s) for s in peer[i:i + block]) for i in range(0, len(peer) - block + 1, block)]

best_start, best_len, run = 0, 0, 0
for i, p in enumerate(peaks):
    run = run + 1 if p < 100 else 0
    if run > best_len:
        best_start, best_len = i - run + 1, run
before = any(p > 1000 for p in peaks[:best_start])
after = any(p > 1000 for p in peaks[best_start + best_len:])
print("  peer blocks=%d longest silence=%.1fs at %.1fs tone before=%s after=%s"
      % (len(peaks), best_len / 10, best_start / 10, before, after))
sys.exit(0 if best_len >= 10 and before and after else 1)
PY
    check "the peer's audio is recorded as silence while held, and comes back" "$?"
else
    check "the peer's audio is recorded as silence while held, and comes back" "1"
fi

# RFC 4028: a session timer is refreshed with an in-dialog re-INVITE that
# repeats the current direction, so a call held longer than the timer must keep
# offering `sendonly` - a refresh that offered `sendrecv` would quietly resume
# the audio, and a timer nobody refreshes would end a perfectly good call.
# The client offers 1800 s, so the fake server answers with 4 s instead.
echo "== a session timer refreshes a held call without resuming it =="
tmp14="/tmp/voipdialer-e2e-timer"
rm -rf "$tmp14" && mkdir -p "$tmp14"
sed -e 's/local_port = 25070/local_port = 25910/' \
    -e 's/port = 25060/port = 25900/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-timer/data#' \
    "$tmp/dialer.toml" > "$tmp14/dialer.toml"

SESSION_TIMER=4 python3 "$here/tests/fake_sip_server.py" 25900 > "$tmp14/server.log" 2>&1 &
server14_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid $server9_pid $server10_pid $server11_pid $server12_pid $server13_pid $server14_pid 2>/dev/null' EXIT
sleep 0.6

# The timer fires at half the interval: one refresh before the hold, then the
# hold itself, then another refresh while held.
( sleep 1; echo "call 1002"; sleep 3; echo "hold"; sleep 3; echo "hangup"; sleep 1; echo "quit" ) \
    | "$bin" --config "$tmp14/dialer.toml" ipc > "$tmp14/ipc.log" 2>&1
check "the timed call exits cleanly" "$?"
grep -q "session timer: 4;refresher=uac" "$tmp14/server.log"; check "the server answered with the short timer" "$?"
python3 - "$tmp14/server.log" <<'PY'
import re, sys

text = open(sys.argv[1]).read()
directions = re.findall(r"re-INVITE in dialog, direction (\w+)", text)
print("  re-INVITE directions:", " ".join(directions))
try:
    first_hold = directions.index("sendonly")
except ValueError:
    sys.exit(1)
# A refresh before the hold proves the timer was running at all; a second
# sendonly after it proves the refresh repeated the held direction, and no
# sendrecv afterwards proves the refresh did not resume the audio.
ok = "sendrecv" in directions[:first_hold] and "sendonly" in directions[first_hold + 1:] and "sendrecv" not in directions[first_hold + 1:]
sys.exit(0 if ok else 1)
PY
check "a refresh runs before the hold, repeats sendonly while held, never resumes" "$?"
grep -q "session timer expired" "$tmp14/ipc.log"
[ "$?" -eq 1 ]; check "the timer never expires the held call" "$?"
grep -q "BYE" "$tmp14/server.log"; check "the held call still ends with a BYE" "$?"

# RFC 3261 17.1.1.3: a refused INVITE ends its transaction only once it is
# ACKed, so a UDP far end that does not get the ACK keeps retransmitting the
# refusal. The server here resends it every 500 ms until the ACK arrives.
echo "== a refused call is ACKed, so the refusal stops being retransmitted =="
tmp15="/tmp/voipdialer-e2e-refused"
rm -rf "$tmp15" && mkdir -p "$tmp15"
sed -e 's/local_port = 25070/local_port = 25930/' \
    -e 's/port = 25060/port = 25920/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-refused/data#' \
    "$tmp/dialer.toml" > "$tmp15/dialer.toml"

REJECT_CALL=486 python3 "$here/tests/fake_sip_server.py" 25920 > "$tmp15/server.log" 2>&1 &
server15_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid $server9_pid $server10_pid $server11_pid $server12_pid $server13_pid $server14_pid $server15_pid 2>/dev/null' EXIT
sleep 0.6

timeout 20 "$bin" --config "$tmp15/dialer.toml" call 1002 </dev/null > "$tmp15/call.log" 2>&1
rc=$?
[ "$rc" -eq 1 ]; check "the refused call exits 1" "$?"
grep -q "call rejected: 486 Busy Here" "$tmp15/call.log"; check "the client names the refusal" "$?"
grep -q "call refused 486 Busy Here" "$tmp15/server.log"; check "the server refused it" "$?"
grep -q "ACK for the refused INVITE (cseq" "$tmp15/server.log"; check "the refusal was ACKed" "$?"
grep -q "retransmissions: 0" "$tmp15/server.log"
[ "$?" -eq 0 ] && ! grep -q "retransmitted the refusal" "$tmp15/server.log"
check "the ACK arrived before any retransmission" "$?"

# The same ACK inside a dialog: a refresh the far end refuses with 491 is a
# glare, so the client waits 2.1-4 s and retries with a fresh CSeq.
echo "== a session refresh refused 491 is retried, not lost =="
tmp16="/tmp/voipdialer-e2e-rretry"
rm -rf "$tmp16" && mkdir -p "$tmp16"
sed -e 's/local_port = 25070/local_port = 25950/' \
    -e 's/port = 25060/port = 25940/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-rretry/data#' \
    "$tmp/dialer.toml" > "$tmp16/dialer.toml"

REFRESH_491=1 SESSION_TIMER=4 python3 "$here/tests/fake_sip_server.py" 25940 > "$tmp16/server.log" 2>&1 &
server16_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid $server9_pid $server10_pid $server11_pid $server12_pid $server13_pid $server14_pid $server15_pid $server16_pid 2>/dev/null' EXIT
sleep 0.6

( sleep 1; echo "call 1002"; sleep 8; echo "status"; sleep 1; echo "hangup"; sleep 1; echo "quit" ) \
    | "$bin" --config "$tmp16/dialer.toml" ipc > "$tmp16/ipc.log" 2>&1
check "the retried call exits cleanly" "$?"
grep -q "refresh answered 491" "$tmp16/server.log"; check "the server refused the refresh" "$?"
grep -q "re-INVITE glare: retrying in" "$tmp16/ipc.log"; check "the client waits and retries" "$?"
grep -q "ACK for the refused INVITE (cseq" "$tmp16/server.log"; check "the refused refresh was ACKed" "$?"
refused=$(sed -n 's/.*refresh answered 491 (cseq \([0-9]*\)).*/\1/p' "$tmp16/server.log" | head -1)
retried=$(sed -n 's/.*re-INVITE accepted (cseq \([0-9]*\)).*/\1/p' "$tmp16/server.log" | head -1)
[ -n "$refused" ] && [ -n "$retried" ] && [ "$retried" -gt "$refused" ]
check "the retry used a fresh CSeq ($refused -> $retried)" "$?"
grep -q "session timer expired" "$tmp16/ipc.log"
[ "$?" -eq 1 ]; check "the timer never expired the call" "$?"
grep -q "BYE" "$tmp16/server.log"; check "BYE still ended the call" "$?"

# Last, because it adds a stored text and a call record that the counts in
# the inbox and history sections above would otherwise see.
echo "== caller id: extension 102 presents 3527821543 =="
# A clean server and log so every identity line below belongs to this run.
# Registration authenticates and registers as 102; only the outbound From of
# a call or text carries the public number.
tmp17="/tmp/voipdialer-e2e-caller"
rm -rf "$tmp17" && mkdir -p "$tmp17"
sed -e 's/local_port = 25070/local_port = 25990/' \
    -e 's/port = 25060/port = 25980/' \
    -e 's/^username = "1001"$/username = "102"/' \
    -e 's/^number = "1001"$/number = "102"\ncaller_id = "3527821543"/' \
    -e 's#/tmp/voipdialer-e2e/data#/tmp/voipdialer-e2e-caller/data#' \
    "$tmp/dialer.toml" > "$tmp17/dialer.toml"
SIP_USER=102 python3 "$here/tests/fake_sip_server.py" 25980 > "$tmp17/server.log" 2>&1 &
server17_pid=$!
trap 'kill $server_pid $server2_pid $server3_pid $server4_pid $server5_pid $server6_pid $server7_pid $server8_pid $server9_pid $server10_pid $server11_pid $server12_pid $server13_pid $server14_pid $server15_pid $server16_pid $server17_pid 2>/dev/null' EXIT
sleep 0.6

"$bin" --config "$tmp17/dialer.toml" sms 1002 "from the did" > "$tmp17/sms_caller.log" 2>&1
check "sms with a caller id succeeds" "$?"
( sleep 2; echo "h" ) | "$bin" --config "$tmp17/dialer.toml" call 1002 > "$tmp17/call_caller.log" 2>&1
check "call with a caller id succeeds" "$?"
[ "$(grep -c 'From: "Test Phone" <sip:3527821543@' "$tmp17/server.log")" -ge 2 ]
check "a call and a text both present the caller id" "$?"
grep -q 'P-Asserted-Identity: "Test Phone" <sip:3527821543@' "$tmp17/server.log"
check "the caller id is also sent as P-Asserted-Identity" "$?"
[ "$(grep -c '  Contact: <sip:102@' "$tmp17/server.log")" -ge 2 ]
check "a call and a text still address the extension in Contact" "$?"
grep -q 'digest check: ok' "$tmp17/server.log"
check "extension 102 authenticated with its own credentials" "$?"
grep -q '  From: "Test Phone" <sip:102@' "$tmp17/server.log"
check "registration stays on extension 102" "$?"
! grep -q '  Contact: <sip:3527821543@' "$tmp17/server.log"
check "the public number never appears in Contact" "$?"
grep -q 'registered.*sip:102@' "$tmp17/server.log"
check "the registered contact is extension 102" "$?"

echo
echo "total passed: $pass   failed: $fail"
[ "$fail" -eq 0 ]
