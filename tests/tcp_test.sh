#!/usr/bin/env bash
# End-to-end check of TCP/TLS signalling and Opus media against
# tests/fake_sip_tcp.py.
set -u
cd "$(dirname "$0")/.."

BIN=./zig-out/bin/voipdialer
WORK=/tmp/voipdialer-tcp
rm -rf "$WORK"
mkdir -p "$WORK/data"

pass=0
fail=0
skips=0
check() {
    if eval "$2"; then
        echo "  PASS  $1"
        pass=$((pass + 1))
    else
        echo "  FAIL  $1"
        fail=$((fail + 1))
    fi
}
# A check that needs something this machine does not have is reported as a
# skip, not as a failure: a headless box (or CI) has no microphone, and the
# call still works there, it just sends no microphone packets.
skip() {
    echo "  SKIP  $1"
    skips=$((skips + 1))
}

# Whether the dialer can capture at all: `parec` from the sound server's
# tools and at least one source it can record from.
capture_ok=0
if command -v parec >/dev/null 2>&1 && command -v pactl >/dev/null 2>&1 &&
    [ -n "$(pactl list short sources 2>/dev/null)" ]; then
    capture_ok=1
fi

openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=localhost" \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" -days 1 >/dev/null 2>&1 || {
    echo "openssl is required for the TLS test"
    exit 1
}

wav_rms() {
    python3 - "$1" <<'PY'
import math, struct, sys
d = open(sys.argv[1], 'rb').read()[44:]
s = struct.unpack('<%dh' % (len(d) // 2), d)
print(int(math.sqrt(sum(v * v for v in s) / len(s))) if s else 0)
PY
}

wav_rate() {
    python3 - "$1" <<'PY'
import struct, sys
d = open(sys.argv[1], 'rb').read()
print(struct.unpack('<I', d[24:28])[0])
PY
}

run_case() {
    local label=$1 transport=$2 port=$3 tls=$4 media=$5 codec=${6:-pcmu} capture=${7:-false}
    local srtp=${8:-0}
    local srtp_flag=false
    [ "$srtp" = "1" ] && srtp_flag=true
    local cfg="$WORK/dialer-$label.toml"
    local slog="$WORK/server-$label.log"

    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = $port
domain = "127.0.0.1"
transport = "$transport"
tls_verify = false

[account]
username = "1001"
password = "secret"

[audio]
capture = $capture
playback = false
record = true
codec = "$codec"
srtp = $srtp_flag

[storage]
dir = "$WORK/data"
EOF

    CODEC=$codec TLS=$tls CERT="$WORK/cert.pem" KEY="$WORK/key.pem" LOG="$slog" MEDIA_PORT=$media SRTP=$srtp \
        python3 tests/fake_sip_tcp.py "$port" >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    "$BIN" --config "$cfg" register >"$WORK/reg-$label.log" 2>&1
    ( sleep 1; echo status; sleep 1; echo hangup ) |
        timeout 25 "$BIN" --config "$cfg" call 1002 >"$WORK/call-$label.log" 2>&1
    local call_status=$?

    sleep 0.4
    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== $label =="
    check "$label registration succeeded" "grep -q 'Registered' '$WORK/reg-$label.log'"
    check "$label call connected" "grep -qi 'call connected' '$WORK/call-$label.log'"
    check "$label call ended cleanly" "[ $call_status -eq 0 ]"
    check "$label server saw INVITE" "grep -q 'INVITE' '$slog'"
    check "$label server saw ACK" "grep -q 'ACK received' '$slog'"
    check "$label server saw BYE" "grep -q 'BYE' '$slog'"
    if [ "$tls" = "1" ]; then
        check "$label TLS handshake completed" "grep -q 'TLS handshake ok' '$slog'"
    fi
    check "$label parsed the client's media port" "grep -Eq 'media target 127.0.0.1:[1-9]' '$slog'"
    check "$label recorded a wav" "ls '$WORK/data'/recordings/*.wav >/dev/null 2>&1"

    local wav rms
    wav=$(ls -t "$WORK/data"/recordings/*.wav 2>/dev/null | head -1)
    rms=$(wav_rms "$wav")
    check "$label recorded remote audio (rms ${rms:-0})" "[ ${rms:-0} -gt 100 ]"

    if [ "$codec" = "opus" ]; then
        if [ "$capture_ok" = "1" ]; then
            check "$label negotiated opus (PT 111 on the wire)" "grep -q 'first rtp pt 111' '$slog'"
        else
            skip "$label negotiated opus (PT 111 on the wire): no audio source"
        fi
        check "$label recording is 16 kHz" "[ \"\$(wav_rate '$wav')\" = 16000 ]"
    fi
    if [ "$capture" = "true" ]; then
        if [ "$capture_ok" = "1" ]; then
            check "$label sent microphone RTP" "grep -q 'rtp received: [1-9]' '$slog'"
        else
            skip "$label sent microphone RTP: no audio source"
        fi
    fi
    if [ "$srtp" = "1" ]; then
        check "$label SRTP negotiated with the server" "grep -q 'srtp negotiated AES_CM_128_HMAC_SHA1_80' '$slog'"
        if [ "$capture_ok" = "1" ]; then
            check "$label server authenticated the client's SRTP" "grep -q 'rtp received: [1-9]' '$slog'"
        else
            skip "$label server authenticated the client's SRTP: no audio source"
        fi
        check "$label no unauthenticated media" "! grep -q 'unauthenticated' '$slog'"
    fi
}

run_reconnect_case() {
    local cfg="$WORK/dialer-reconnect.toml"
    local slog="$WORK/server-reconnect.log"

    mkdir -p "$WORK/data-reconnect"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25074
domain = "127.0.0.1"
transport = "tcp"

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$WORK/data-reconnect"
EOF

    DROP_AFTER=2 LOG="$slog" python3 tests/fake_sip_tcp.py 25074 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    ( sleep 9; echo quit ) | timeout 25 "$BIN" --config "$cfg" shell >"$WORK/shell-reconnect.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== reconnect =="
    check "reconnect shell exited cleanly" "[ $rc -eq 0 ]"
    check "reconnect: drop detected" "grep -q 'signalling connection lost' '$WORK/shell-reconnect.log'"
    check "reconnect: connection re-established" "grep -q 'signalling reconnected' '$WORK/shell-reconnect.log'"
    check "reconnect: server saw a second connection" "[ \$(grep -c 'TCP connected' '$slog') -ge 2 ]"
    check "reconnect: re-registered automatically" "[ \$(grep -c 'digest accepted' '$slog') -ge 2 ]"
}

run_case tcp tcp 25070 0 26000
run_case tls tls 25071 1 26010
run_case opus tcp 25072 0 26020 opus true
run_case srtp tcp 25073 0 26030 pcmu true 1
run_reconnect_case

echo
echo "final: passed: $pass   failed: $fail   skipped: $skips"
[ "$fail" -eq 0 ]
