#!/usr/bin/env bash
# Reject an APK that bundles a filled-in dialer.toml.
#
# The 0.2.20 APK shipped a live SIP password in assets/dialer.toml. The asset
# has to be the same blank example the desktop packages use, so this gate runs
# after packaging and before anything is handed out. It prints key names only,
# never values, because the values are the secret.
#
#   bash packaging/android/check-bundled-config.sh path/to/app.apk
#
# Exit 0 when the asset is absent or matches dialer.toml.example, 1 when any
# setting differs from the example, 2 on usage or archive errors.
#
# The comparison is against the example itself rather than a fixed list of
# interesting keys. A packaged config may only differ from the example by
# being absent, so a setting added to dialer.toml.example later, or a renamed
# one, is covered without editing this script - the failure mode of a list is
# that the key nobody thought of is the one that ships a password.
set -uo pipefail

apk=${1:-}
if [ -z "$apk" ] || [ ! -f "$apk" ]; then
    echo "usage: $0 path/to/app.apk" >&2
    exit 2
fi

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
example=${EXAMPLE_TOML:-$here/../../dialer.toml.example}
if [ ! -f "$example" ]; then
    echo "FAIL: cannot read $example" >&2
    exit 2
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Without this an ordinary file, or an AAB whose layout differs, would hit the
# missing-asset branch below and pass. A gate that reports OK for something it
# could not read is worse than no gate, because the build gets the green light.
if ! unzip -l "$apk" > /dev/null 2>&1; then
    echo "FAIL: $apk is not a readable apk/zip" >&2
    exit 2
fi

if ! unzip -p "$apk" assets/dialer.toml > "$tmp/apk.toml" 2>/dev/null; then
    echo "OK: $apk has no assets/dialer.toml"
    exit 0
fi

# `section.key<TAB>value`, sorted so join can line the two files up. Values are
# never printed; they are only compared.
parse() {
    LC_ALL=C awk '
        # \r is trimmed as well: a config that came through a Windows editor
        # has CRLF line endings, and leaving the \r on the value would report
        # every key as changed.
        function trim(s) { gsub(/^[ \t\r]+|[ \t\r]+$/, "", s); return s }
        /^[ \t]*\[/ {
            line = $0
            sub(/^[ \t]*\[/, "", line)
            sub(/\][ \t]*.*/, "", line)
            section = trim(line)
            next
        }
        /^[ \t]*#/ || /^[ \t]*$/ { next }
        {
            eq = index($0, "=")
            if (eq == 0) next
            key = trim(substr($0, 1, eq - 1))
            val = trim(substr($0, eq + 1))
            if (substr(val, 1, 1) == "\"") {
                val = substr(val, 2)
                sub(/"[ \t\r]*$/, "", val)
            } else {
                sub(/[ \t]+#.*/, "", val)
                val = trim(val)
            }
            print section "." key "\t" val
        }
    ' "$1" | LC_ALL=C sort -t "$(printf '\t')" -k1,1
}

parse "$tmp/apk.toml" > "$tmp/apk.keys"
parse "$example" > "$tmp/example.keys"

# Keys only in the APK (first file) are reported, as are shared keys whose
# values differ. -e '' makes a missing example value compare as empty, which
# reports an APK-only key instead of dropping it.
bad=$(
    LC_ALL=C join -t "$(printf '\t')" -j1 -a1 -e '' -o '0,1.2,2.2' \
        "$tmp/apk.keys" "$tmp/example.keys" |
    while IFS=$'\t' read -r key apkval exval; do
        [ -n "$key" ] || continue
        [ "$apkval" = "$exval" ] || printf '%s ' "$key"
    done
)
bad=${bad% }

if [ -n "$bad" ]; then
    echo "FAIL: $apk bundles configuration that differs from dialer.toml.example:$bad" >&2
    echo "The APK asset must be the blank example; values are not printed." >&2
    exit 1
fi

echo "OK: bundled dialer.toml matches the blank example"
