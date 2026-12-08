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

# A call that is already up must outlive a dropped TCP connection: the RTP
# socket is separate, and once re-registered the dialer re-anchors the dialog
# with an in-dialog re-INVITE on the new connection.
run_reconnect_call_case() {
    local cfg="$WORK/dialer-reconnect-call.toml"
    local slog="$WORK/server-reconnect-call.log"
    local capture=false
    [ "$capture_ok" = "1" ] && capture=true

    mkdir -p "$WORK/data-reconnect-call"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25075
domain = "127.0.0.1"
transport = "tcp"
keepalive_secs = 5

[account]
username = "1001"
password = "secret"

[audio]
capture = $capture
playback = false
record = true

[storage]
dir = "$WORK/data-reconnect-call"
EOF

    DROP_AFTER=2 DROP_ONCE=1 LOG="$slog" MEDIA_PORT=26040 \
        python3 tests/fake_sip_tcp.py 25075 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    ( sleep 9; echo hangup ) | timeout 25 "$BIN" --config "$cfg" call 1002 \
        >"$WORK/call-reconnect-call.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== reconnect during a call =="
    check "mid-call reconnect exited cleanly" "[ $rc -eq 0 ]"
    check "mid-call: drop detected" "grep -q 'signalling connection lost' '$WORK/call-reconnect-call.log'"
    check "mid-call: connection re-established" "grep -q 'signalling reconnected' '$WORK/call-reconnect-call.log'"
    check "mid-call: call stayed up" "grep -q 'call connected' '$WORK/call-reconnect-call.log' && ! grep -q 'remote party hung up' '$WORK/call-reconnect-call.log'"
    check "mid-call: dialog re-anchored with a re-INVITE" "grep -q 'call re-established' '$WORK/call-reconnect-call.log'"
    check "mid-call: server saw the re-INVITE" "[ \$(grep -c 'INVITE sip' '$slog') -ge 2 ]"
    check "mid-call: server saw the ACK for it" "[ \$(grep -c 'ACK received' '$slog') -ge 2 ]"
    check "mid-call: BYE arrived on the new connection" \
        "awk '/TCP connected/{n++} /<- BYE/{bye=n} END{exit !(bye>=2)}' '$slog'"
    if [ "$capture_ok" = "1" ]; then
        local first last
        first=$(grep -o 'rtp received: [0-9]*' "$slog" | head -1 | awk '{print $3}')
        last=$(grep -o 'rtp received: [0-9]*' "$slog" | tail -1 | awk '{print $3}')
        check "mid-call: media kept flowing across the drop (${first:-?} -> ${last:-?} packets)" \
            "[ -n '$first' ] && [ -n '$last' ] && [ '$last' -gt '$first' ]"
    else
        skip "mid-call: media kept flowing across the drop: no audio source"
    fi
}

# An in-dialog re-INVITE from the far end (hold) must be answered with SDP
# rather than refused with 488, and must not end the call.
run_reinvite_case() {
    local cfg="$WORK/dialer-reinvite.toml"
    local slog="$WORK/server-reinvite.log"

    mkdir -p "$WORK/data-reinvite"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25076
domain = "127.0.0.1"
transport = "tcp"

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$WORK/data-reinvite"
EOF

    REINVITE_AFTER=2 REINVITE_BAD_CODEC_AFTER=3 LOG="$slog" MEDIA_PORT=26050 \
        python3 tests/fake_sip_tcp.py 25076 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    ( sleep 6; echo status; sleep 1; echo hangup ) | timeout 25 "$BIN" --config "$cfg" call 1002 \
        >"$WORK/call-reinvite.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== inbound re-INVITE =="
    check "re-INVITE call exited cleanly" "[ $rc -eq 0 ]"
    check "re-INVITE: server sent one" "grep -q 'sending re-INVITE' '$slog'"
    check "re-INVITE: answered 200 with SDP" "grep -q 're-INVITE answered 200' '$slog'"
    check "re-INVITE: client accepted and applied the hold" \
        "grep -q 're-INVITE accepted: call on hold' '$WORK/call-reinvite.log'"
    check "re-INVITE: status says the call is held" \
        "grep -q 'held:       yes' '$WORK/call-reinvite.log'"
    check "re-INVITE: ACK sent for the answer" "grep -q 'ACK sent for re-INVITE' '$slog'"
    check "re-INVITE: a codec-dropping offer was sent" \
        "grep -q 'sending re-INVITE (bad codec)' '$slog'"
    check "re-INVITE: codec-dropping offer answered 488" \
        "grep -q 'codec re-INVITE answered 488' '$slog'"
    check "re-INVITE: client says why it refused" \
        "grep -q \"re-INVITE refused: offer drops the call's codec\" '$WORK/call-reinvite.log'"
    check "re-INVITE: call stayed up" \
        "grep -q 'call connected' '$WORK/call-reinvite.log' && ! grep -q 'remote party hung up' '$WORK/call-reinvite.log'"
    check "re-INVITE: BYE still ended the call" \
        "grep -q 'BYE' '$slog' && [ $rc -eq 0 ]"
}

# Both sides send a re-INVITE at once: ours gets 491 and is retried after a
# random wait, and the far end's overlapping offer is answered 491.
run_glare_case() {
    local cfg="$WORK/dialer-glare.toml"
    local slog="$WORK/server-glare.log"

    mkdir -p "$WORK/data-glare"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25077
domain = "127.0.0.1"
transport = "tcp"

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$WORK/data-glare"
EOF

    # The drop makes the caller re-anchor with a re-INVITE; the server crosses
    # that one, which is a glare the caller has to back out of.
    GLARE=1 DROP_AFTER=2 DROP_ONCE=1 LOG="$slog" MEDIA_PORT=26055 \
        python3 tests/fake_sip_tcp.py 25077 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    ( sleep 10; echo status; sleep 1; echo hangup ) | timeout 30 "$BIN" --config "$cfg" call 1002 \
        >"$WORK/call-glare.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== re-INVITE glare =="
    check "glare: call exited cleanly" "[ $rc -eq 0 ]"
    check "glare: the server crossed the caller's re-INVITE" \
        "grep -q \"glare: crossing the caller's re-INVITE\" '$slog'"
    check "glare: the caller's offer was answered 491" \
        "grep -q \"answered the caller's re-INVITE 491\" '$slog'"
    check "glare: the caller refused our overlapping offer with 491" \
        "grep -q 'our glare re-INVITE answered 491' '$slog'"
    check "glare: the caller ACKed the 491 it got" \
        "grep -q 'ACK for the refused INVITE (cseq' '$slog'"
    check "glare: the caller retried after a random wait" \
        "grep -q 're-INVITE glare: retrying in' '$WORK/call-glare.log'"
    check "glare: the retry was accepted" "grep -q 're-INVITE accepted' '$slog'"
    check "glare: the call was re-anchored after the retry" \
        "grep -q 'call re-established on the new signalling connection' '$WORK/call-glare.log'"
    check "glare: the call stayed up" \
        "grep -q 'call connected' '$WORK/call-glare.log' && ! grep -q 'remote party hung up' '$WORK/call-glare.log'"
}

# The far end re-INVITEs while the caller's session refresh is still unanswered:
# the caller has an offer in flight, so it answers 491, finishes the refresh,
# and then accepts the far end's retry, which holds the call.
run_refresh_glare_case() {
    local cfg="$WORK/dialer-rglare.toml"
    local slog="$WORK/server-rglare.log"

    mkdir -p "$WORK/data-rglare"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25079
domain = "127.0.0.1"
transport = "tcp"

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$WORK/data-rglare"
EOF

    # A 4 s session timer refreshes at 2 s; the server withholds that refresh
    # and crosses it, then retries its own offer 1.5 s later, while the timer
    # keeps its 2 s beat going over the same connection.
    SESSION_TIMER=4 REFRESH_GLARE=1 LOG="$slog" MEDIA_PORT=26065 \
        python3 tests/fake_sip_tcp.py 25079 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    ( sleep 6; echo status; sleep 1; echo hangup ) | timeout 30 "$BIN" --config "$cfg" call 1002 \
        >"$WORK/call-rglare.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== session refresh crossing a far-end re-INVITE =="
    check "refresh glare: call exited cleanly" "[ $rc -eq 0 ]"
    check "refresh glare: the server crossed the caller's refresh" \
        "grep -q 'refresh glare: crossing it with our own offer' '$slog'"
    check "refresh glare: the caller refused our offer with 491" \
        "grep -q 'our glare re-INVITE answered 491' '$slog'"
    check "refresh glare: the caller says its own offer was pending" \
        "grep -q 're-INVITE refused as glare (ours is pending)' '$WORK/call-rglare.log'"
    check "refresh glare: the withheld refresh was answered after ours backed out" \
        "grep -q \"caller's refresh answered after our offer backed out\" '$slog'"
    check "refresh glare: the far end's retry was accepted" \
        "grep -q 'hold retry answered 200' '$slog' && grep -q 're-INVITE accepted: call on hold' '$WORK/call-rglare.log'"
    check "refresh glare: the timer kept refreshing the now-held call" \
        "[ \$(grep -c \"caller's re-INVITE (sendonly)\" '$slog') -ge 1 ]"
    check "refresh glare: status says the call is held" \
        "grep -q 'held:       yes' '$WORK/call-rglare.log'"
    check "refresh glare: the call stayed up" \
        "grep -q 'call connected' '$WORK/call-rglare.log' && ! grep -q 'remote party hung up' '$WORK/call-rglare.log'"
    check "refresh glare: BYE still ended the call" "grep -q 'BYE' '$slog'"
}

# The far end answers the caller's session refresh with 491, as it would if it
# had its own offer in flight: the client has to back out, wait the random
# 2.1-4 s, retry with a fresh CSeq, and re-arm the timer from the answer.
run_refresh_retry_case() {
    local cfg="$WORK/dialer-rretry.toml"
    local slog="$WORK/server-rretry.log"

    mkdir -p "$WORK/data-rretry"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25080
domain = "127.0.0.1"
transport = "tcp"

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$WORK/data-rretry"
EOF

    # A 4 s timer refreshes at 2 s; the server refuses that refresh once and
    # accepts the retry, which re-arms the timer for another refresh 2 s later.
    REFRESH_491=1 SESSION_TIMER=4 LOG="$slog" MEDIA_PORT=26080 \
        python3 tests/fake_sip_tcp.py 25080 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    ( sleep 11; echo status; sleep 1; echo hangup ) | timeout 30 "$BIN" --config "$cfg" call 1002 \
        >"$WORK/call-rretry.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    local refused retried
    refused=$(grep -o 'answered the caller.s refresh 491 (cseq [0-9]*' "$slog" | head -1 | grep -o '[0-9]*$')
    retried=$(grep -o 're-INVITE accepted (cseq [0-9]*' "$slog" | head -1 | grep -o '[0-9]*$')

    echo "== session refresh refused 491 =="
    check "refresh 491: call exited cleanly" "[ $rc -eq 0 ]"
    check "refresh 491: the server refused the caller's refresh" \
        "grep -q 'answered the caller.s refresh 491' '$slog'"
    check "refresh 491: the client says it will retry after a wait" \
        "grep -q 're-INVITE glare: retrying in' '$WORK/call-rretry.log'"
    check "refresh 491: the retry was accepted" "grep -q 're-INVITE accepted' '$slog'"
    check "refresh 491: the retry carried a fresh CSeq" \
        "[ -n '$refused' ] && [ -n '$retried' ] && [ '$retried' -gt '$refused' ]"
    check "refresh 491: the refused refresh was ACKed" \
        "grep -q 'ACK for the refused INVITE (cseq $refused)' '$slog'"
    check "refresh 491: the refresh did not fail" \
        "! grep -q 'session refresh failed' '$WORK/call-rretry.log'"
    check "refresh 491: the timer kept refreshing after the retry" \
        "[ \$(grep -c 'caller.s re-INVITE (sendrecv' '$slog') -ge 3 ]"
    check "refresh 491: the call stayed up and unheld" \
        "grep -q 'state:      active' '$WORK/call-rretry.log' && ! grep -q 'held:       yes' '$WORK/call-rretry.log' && ! grep -q 'session timer expired' '$WORK/call-rretry.log'"
    check "refresh 491: BYE still ended the call" "grep -q 'BYE' '$slog'"
}

# Glare that does not clear: the far end refuses both the refresh and its
# retry, so the client reports the collision by name, backs off for a minute
# instead of hanging up, and ACKs both refusals.
run_refresh_collision_case() {
    local cfg="$WORK/dialer-rcoll.toml"
    local slog="$WORK/server-rcoll.log"

    mkdir -p "$WORK/data-rcoll"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25081
domain = "127.0.0.1"
transport = "tcp"

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$WORK/data-rcoll"
EOF

    # Every refresh is refused, so the retry after the wait is refused too and
    # the client has to give up on this interval rather than the call.
    REFRESH_491=99 SESSION_TIMER=4 LOG="$slog" MEDIA_PORT=26081 \
        python3 tests/fake_sip_tcp.py 25081 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    ( sleep 9; echo status; sleep 1; echo hangup ) | timeout 30 "$BIN" --config "$cfg" call 1002 \
        >"$WORK/call-rcoll.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== session refresh still colliding after the retry =="
    check "refresh collision: call exited cleanly" "[ $rc -eq 0 ]"
    check "refresh collision: both attempts were refused" \
        "[ \$(grep -c 'answered the caller.s refresh 491' '$slog') -eq 2 ]"
    check "refresh collision: the client names the second collision" \
        "grep -q 're-INVITE still colliding after the retry (491 Request Pending)' '$WORK/call-rcoll.log'"
    check "refresh collision: the client backs off instead of hanging up" \
        "grep -q 'session refresh failed: CallRejected; retrying in a minute' '$WORK/call-rcoll.log'"
    check "refresh collision: both refusals were ACKed" \
        "[ \$(grep -c 'ACK for the refused INVITE' '$slog') -eq 2 ]"
    check "refresh collision: the call stayed up and unheld" \
        "grep -q 'state:      active' '$WORK/call-rcoll.log' && ! grep -q 'held:       yes' '$WORK/call-rcoll.log' && ! grep -q 'session timer expired' '$WORK/call-rcoll.log'"
    check "refresh collision: BYE still ended the call" "grep -q 'BYE' '$slog'"
}

# A call the far end refuses outright: the refusal is ACKed inside the INVITE
# transaction (there is no dialog to ACK it in), and nothing rings.
run_refused_call_case() {
    local cfg="$WORK/dialer-refused.toml"
    local slog="$WORK/server-refused.log"

    mkdir -p "$WORK/data-refused"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25082
domain = "127.0.0.1"
transport = "tcp"

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$WORK/data-refused"
EOF

    REJECT_CALL=486 LOG="$slog" MEDIA_PORT=26082 \
        python3 tests/fake_sip_tcp.py 25082 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    timeout 20 "$BIN" --config "$cfg" call 1002 >"$WORK/call-refused.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== call refused by the far end =="
    check "refused call: the command failed" "[ $rc -ne 0 ]"
    check "refused call: the server refused it" "grep -q 'call refused 486 Busy Here' '$slog'"
    check "refused call: the client names the status" \
        "grep -q 'call rejected: 486 Busy Here' '$WORK/call-refused.log'"
    check "refused call: the refusal was ACKed" \
        "grep -q 'ACK for the refused INVITE (cseq' '$slog'"
    check "refused call: no dialog was reported" \
        "! grep -q 'call connected' '$WORK/call-refused.log'"
}

# The far end cancels our re-INVITE with 487: it is not a glare and cannot be
# retried, so the client says so by name and leaves the call up.
run_reinvite_reject_case() {
    local cfg="$WORK/dialer-reject.toml"
    local slog="$WORK/server-reject.log"

    mkdir -p "$WORK/data-reject"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25078
domain = "127.0.0.1"
transport = "tcp"

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$WORK/data-reject"
EOF

    # The drop makes the caller re-anchor with a re-INVITE, which is refused.
    REJECT_REINVITE=487 DROP_AFTER=2 DROP_ONCE=1 LOG="$slog" MEDIA_PORT=26060 \
        python3 tests/fake_sip_tcp.py 25078 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    ( sleep 6; echo status; sleep 1; echo hangup ) | timeout 25 "$BIN" --config "$cfg" call 1002 \
        >"$WORK/call-reject.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== re-INVITE rejected 487 =="
    check "487: call exited cleanly" "[ $rc -eq 0 ]"
    check "487: the server refused the re-INVITE" \
        "grep -q \"caller's re-INVITE answered 487\" '$slog'"
    check "487: the client names the cancellation" \
        "grep -q 're-INVITE cancelled by the far end (487 Request Terminated)' '$WORK/call-reject.log'"
    check "487: the re-anchor was reported as failed" \
        "grep -q 'call not re-established after reconnect: CallRejected' '$WORK/call-reject.log'"
    check "487: the rejection was ACKed" \
        "grep -q 'ACK for the refused INVITE (cseq' '$slog'"
    check "487: the call stayed up" \
        "grep -q 'call connected' '$WORK/call-reject.log' && ! grep -q 'remote party hung up' '$WORK/call-reject.log'"
    check "487: BYE still ended the call" "grep -q 'BYE' '$slog'"
}

# The far end never answers a re-INVITE: the transaction has to run into its
# own timeout, say so, and leave the call up rather than claiming a reconnect.
run_reinvite_timeout_case() {
    local cfg="$WORK/dialer-timeout.toml"
    local slog="$WORK/server-timeout.log"

    mkdir -p "$WORK/data-timeout"
    cat >"$cfg" <<EOF
[server]
host = "127.0.0.1"
port = 25079
domain = "127.0.0.1"
transport = "tcp"

[account]
username = "1001"
password = "secret"

[audio]
enabled = false

[storage]
dir = "$WORK/data-timeout"
EOF

    # The drop makes the caller re-anchor with a re-INVITE the server swallows.
    IGNORE_REINVITE=1 DROP_AFTER=2 DROP_ONCE=1 LOG="$slog" MEDIA_PORT=26070 \
        python3 tests/fake_sip_tcp.py 25079 >/dev/null 2>&1 &
    local srv=$!
    sleep 0.7

    # The re-INVITE waits 8 s for an answer, so the hangup comes after that.
    ( sleep 14; echo status; sleep 1; echo hangup ) | timeout 30 "$BIN" --config "$cfg" call 1002 \
        >"$WORK/call-timeout.log" 2>&1
    local rc=$?

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null

    echo "== re-INVITE never answered =="
    check "timeout: call exited cleanly" "[ $rc -eq 0 ]"
    check "timeout: the server saw the re-INVITE and stayed silent" \
        "grep -q \"ignoring the caller's re-INVITE: no answer\" '$slog'"
    check "timeout: the client reports the missing answer" \
        "grep -q 're-INVITE timed out: no answer, call left as it was' '$WORK/call-timeout.log'"
    check "timeout: the re-anchor was reported as failed" \
        "grep -q 'call not re-established after reconnect: Timeout' '$WORK/call-timeout.log'"
    check "timeout: the client did not claim a re-anchor" \
        "! grep -q 'call re-established on the new signalling connection' '$WORK/call-timeout.log'"
    check "timeout: the call stayed up and unheld" \
        "grep -q 'state:      active' '$WORK/call-timeout.log' && ! grep -q 'held:       yes' '$WORK/call-timeout.log' && ! grep -q 'remote party hung up' '$WORK/call-timeout.log'"
    check "timeout: BYE still ended the call" "grep -q 'BYE' '$slog'"
}

run_case tcp tcp 25070 0 26000
run_case tls tls 25071 1 26010
run_case opus tcp 25072 0 26020 opus true
run_case srtp tcp 25073 0 26030 pcmu true 1
run_reconnect_case
run_reconnect_call_case
run_reinvite_case
run_glare_case
run_refresh_glare_case
run_refresh_retry_case
run_refresh_collision_case
run_refused_call_case
run_reinvite_reject_case
run_reinvite_timeout_case

echo
echo "final: passed: $pass   failed: $fail   skipped: $skips"
[ "$fail" -eq 0 ]
