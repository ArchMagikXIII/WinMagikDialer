#!/usr/bin/env bash
# Self-test for check-bundled-config.sh.
#
# The gate only has to be trusted if it passes the blank example and fails a
# filled-in one, so build both as synthetic APKs (an APK is a zip with an
# assets/ entry) and run the gate against them. The live values here are
# invented, and one check asserts they never reach the output, because a gate
# that echo the password on failure would leak it into a CI log.
#
#   bash packaging/android/test-check-bundled-config.sh
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd -- "$here/../.." && pwd)
gate="$here/check-bundled-config.sh"
example="$repo/dialer.toml.example"

pass=0
fail=0
check() {
    local what=$1 rc=$2
    if [ "$rc" -eq 0 ]; then
        pass=$((pass + 1))
        printf 'ok   %s\n' "$what"
    else
        fail=$((fail + 1))
        printf 'FAIL %s\n' "$what"
    fi
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# zipfile is in the standard library, so the test needs no `zip` binary; an
# APK is only a zip whose entries are stored at fixed names.
make_apk() {
    local out=$1 asset=${2:-}
    python3 - "$out" "$asset" "$example" <<'PY'
import sys, zipfile

out, asset, example = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(example, encoding="utf-8").read()
with zipfile.ZipFile(out, "w") as z:
    z.writestr("AndroidManifest.xml", b"\x03\x00\x08\x00")  # placeholder
    if asset == "example":
        z.write(example, "assets/dialer.toml")
    elif asset == "reformatted":
        # Same settings, different formatting: comments dropped, blank lines
        # dropped, CRLF line endings. A config that says the same thing must
        # pass, or every rebuild trips the gate.
        keep = [l for l in text.splitlines() if l.strip() and not l.lstrip().startswith("#")]
        z.writestr("assets/dialer.toml", "\r\n".join(keep) + "\r\n")
    elif asset == "live":
        live = (text
                .replace('host = "sip.example.com"', 'host = "10.1.2.3"')
                .replace('password = "change-me"', 'password = "s3cret-value"')
                .replace('caller_id = ""', 'caller_id = "3527821543"'))
        live = live.replace('url = ""', 'url = "http://10.1.2.3:8089/book.json"', 1)
        z.writestr("assets/dialer.toml", live)
    elif asset == "new-key":
        # A setting dialer.toml.example does not have. The gate compares
        # against the example rather than a list of names, so this is caught
        # without anyone having remembered to add the key to the script.
        z.writestr("assets/dialer.toml", text.replace("[server]\n", "[server]\nextra = \"surprise\"\n", 1))
    elif asset == "playback-off":
        # Not secret at all, and still refused: the asset has to be the
        # example, so a build cannot quietly ship different defaults.
        z.writestr("assets/dialer.toml", text.replace("playback = true", "playback = false", 1))
PY
}

echo "== gate on the blank example =="
make_apk "$tmp/blank.apk" example
out=$(bash "$gate" "$tmp/blank.apk" 2>&1)
check "the blank example passes" "$?"
case "$out" in OK:*) check "the pass is reported as OK" 0 ;; *) check "the pass is reported as OK" 1 ;; esac

echo "== gate ignores formatting =="
make_apk "$tmp/reformatted.apk" reformatted
out=$(bash "$gate" "$tmp/reformatted.apk" 2>&1)
check "the same settings written differently pass" "$?"
case "$out" in OK:*) check "the formatted pass is reported as OK" 0 ;; *) check "the formatted pass is reported as OK" 1 ;; esac

echo "== gate on an APK with no asset =="
make_apk "$tmp/none.apk"
out=$(bash "$gate" "$tmp/none.apk" 2>&1)
check "a missing asset passes" "$?"
case "$out" in *"has no assets/dialer.toml"*) check "the missing asset is named" 0 ;; *) check "the missing asset is named" 1 ;; esac

echo "== gate on live settings =="
make_apk "$tmp/live.apk" live
out=$(bash "$gate" "$tmp/live.apk" 2>&1)
[ $? -eq 1 ]; check "a filled-in config fails with exit 1" "$?"
case "$out" in *"server.host"*) check "the failure names the host key" 0 ;; *) check "the failure names the host key" 1 ;; esac
case "$out" in *"account.password"*) check "the failure names the password key" 0 ;; *) check "the failure names the password key" 1 ;; esac
case "$out" in *"account.caller_id"*) check "the failure names the caller ID key" 0 ;; *) check "the failure names the caller ID key" 1 ;; esac
case "$out" in *"contacts.url"*) check "the failure names the contacts URL key" 0 ;; *) check "the failure names the contacts URL key" 1 ;; esac
case "$out" in
    *s3cret-value* | *10.1.2.3* | *3527821543*) check "no configured value reaches the output" 1 ;;
    *) check "no configured value reaches the output" 0 ;;
esac

echo "== gate on a key the example does not have =="
make_apk "$tmp/newkey.apk" new-key
out=$(bash "$gate" "$tmp/newkey.apk" 2>&1)
[ $? -eq 1 ]; check "an unknown setting fails" "$?"
case "$out" in *"server.extra"*) check "the unknown key is named" 0 ;; *) check "the unknown key is named" 1 ;; esac

echo "== gate on a harmless change =="
make_apk "$tmp/playback.apk" playback-off
out=$(bash "$gate" "$tmp/playback.apk" 2>&1)
[ $? -eq 1 ]; check "a changed default still fails" "$?"
case "$out" in *"audio.playback"*) check "the changed key is named" 0 ;; *) check "the changed key is named" 1 ;; esac
case "$out" in *"server.host"*) check "unchanged keys are not listed" 1 ;; *) check "unchanged keys are not listed" 0 ;; esac

echo "== gate without the example =="
EXAMPLE_TOML="$tmp/absent.toml" bash "$gate" "$tmp/blank.apk" >/dev/null 2>&1
[ $? -eq 2 ]; check "an unreadable example is a usage error" "$?"

echo "== gate on something that is not an APK =="
printf 'not a zip\n' > "$tmp/plain.txt"
out=$(bash "$gate" "$tmp/plain.txt" 2>&1)
[ $? -eq 2 ]; check "a file that is not a zip is refused" "$?"
case "$out" in *"not a readable apk"*) check "the unreadable file is named" 0 ;; *) check "the unreadable file is named" 1 ;; esac

bash "$gate" "$tmp" >/dev/null 2>&1
[ $? -eq 2 ]; check "a directory is refused" "$?"

echo "== gate usage =="
bash "$gate" >/dev/null 2>&1
[ $? -eq 2 ]; check "no argument is a usage error" "$?"
bash "$gate" "$tmp/missing.apk" >/dev/null 2>&1
[ $? -eq 2 ]; check "a missing APK is a usage error" "$?"

echo
echo "== $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
