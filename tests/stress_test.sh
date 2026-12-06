#!/usr/bin/env bash
# Stress the shared allocator with concurrent outbound calls.
#
#   bash tests/stress_test.sh [iterations] [instances]
#
# Every thread in a dialer allocates through one arena. While that arena was
# shared without a lock, two threads could be handed the same bytes, and the
# call aborted with `@memcpy arguments alias` or `incorrect alignment` - that
# is what took the panel suite down once. This runs the outbound-call path in
# several processes at once, each with its own fake PBX and SIP port.
#
# It is a stress check, not a deterministic one: with a bare arena it failed
# in 3 of 180 calls here, so a reverted allocator fails this suite most of
# the time, not every time.
set -uo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
zig="$here/.toolchain/zig/zig"
# CI installs Zig on PATH instead of shipping .toolchain/.
[ -x "$zig" ] || zig="zig"
bin="$here/zig-out/bin/voipdialer"

iterations="${1:-45}"
instances="${2:-4}"
case "$iterations$instances" in
    ''|*[!0-9]*) echo "usage: $0 [iterations] [instances]"; exit 2 ;;
esac
[ "$iterations" -ge 1 ] && [ "$instances" -ge 1 ] || {
    echo "usage: $0 [iterations] [instances]"; exit 2; }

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

tmp="/tmp/voipdialer-stress"
rm -rf "$tmp"
mkdir -p "$tmp"

# One process per instance, each with its own fake PBX: they share nothing
# but the model name, so the only contention is inside each dialer.
run_instance() {
    local idx="$1"
    local port=$((25700 + idx * 10)) local_port=$((25701 + idx * 10))
    local dir="$tmp/$port"
    mkdir -p "$dir"

    cat > "$dir/dialer.toml" <<EOF
[server]
host = "127.0.0.1"
port = $port
local_port = $local_port
register = true
expiry = 60
keepalive_secs = 30

[account]
username = "1001"
password = "secret"
display_name = "Stress $idx"
number = "1001"

[audio]
enabled = true
capture = false
playback = false
record = false

[ai]
enabled = false

[storage]
dir = "$dir/data"
EOF

    python3 "$here/tests/fake_sip_server.py" "$port" > "$dir/server.log" 2>&1 &
    local srv=$!
    sleep 0.6

    local aborted=0 i code
    for i in $(seq 1 "$iterations"); do
        # Each call ends with a hangup on stdin, so the next one starts at
        # once and its own threads are still starting up while the previous
        # call's are going down - the window the arena used to lose.
        ( sleep 0.4; echo h ) | "$bin" --config "$dir/dialer.toml" call 1002 \
            > "$dir/call-$i.log" 2>&1
        code=$?
        if [ "$code" -ne 0 ]; then
            aborted=$((aborted + 1))
            echo "  instance $idx call $i: exit=$code $(grep -m1 -iE 'panic|abort|alias|alignment' "$dir/call-$i.log" | head -c 160)"
        fi
    done

    kill "$srv" 2>/dev/null
    wait "$srv" 2>/dev/null
    echo "$aborted" > "$dir/aborted"
    grep -c "INVITE answered" "$dir/server.log" > "$dir/answered"
    grep -c "<- BYE " "$dir/server.log" > "$dir/hungup"
}

echo "== $instances instances x $iterations calls =="
for i in $(seq 0 $((instances - 1))); do
    run_instance "$i" &
done
wait

echo "== results =="
calls=$((iterations * instances))
aborted=0
answered=0
hungup=0
for i in $(seq 0 $((instances - 1))); do
    dir="$tmp/$((25700 + i * 10))"
    a=$(cat "$dir/aborted" 2>/dev/null || echo "?")
    n=$(cat "$dir/answered" 2>/dev/null || echo 0)
    h=$(cat "$dir/hungup" 2>/dev/null || echo 0)
    echo "  instance $i (port $((25700 + i * 10))): $n/$iterations answered, $h hung up, $a aborted"
    [ "$a" = "?" ] && a=$iterations
    aborted=$((aborted + a))
    answered=$((answered + n))
    hungup=$((hungup + h))
done

check "every call ran (no instance aborted) - $calls calls, $aborted aborted" \
    "$([ "$aborted" -eq 0 ] && echo 0 || echo 1)"
check "every call was answered by its PBX" \
    "$([ "$answered" -eq "$calls" ] && echo 0 || echo 1)"
check "every call was hung up" \
    "$([ "$hungup" -eq "$calls" ] && echo 0 || echo 1)"

echo
echo "== $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
