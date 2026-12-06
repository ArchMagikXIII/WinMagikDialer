#!/usr/bin/env bash
# Build ReleaseSafe binaries for every target and pack one tarball per target,
# each with the GUI, the config template, the docs and the launcher entries.
#
#   packaging/make-dist.sh [OUTDIR]     # default: ./dist
#
# This is what .github/workflows/release.yml runs for a `v*` tag. The same
# command works from a checkout, so the artifacts can be inspected before a
# release exists.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
zig="$here/.toolchain/zig/zig"
# CI installs Zig on PATH instead of shipping .toolchain/.
[ -x "$zig" ] || zig="zig"

out="${1:-$here/dist}"
case "$out" in
    /*) ;;
    *) out="$here/$out" ;;
esac

version=$(sed -n 's/^const version = "\([^"]*\)";$/\1/p' "$here/src/cli.zig")
if [ -z "$version" ]; then
    echo "make-dist.sh: cannot read the version from src/cli.zig" >&2
    exit 1
fi

# Everything Zig can cross-compile without an SDK: libc comes with the
# toolchain, and only Apple's frameworks are out of reach (the project uses
# none).
targets="x86_64-linux-gnu aarch64-linux-gnu x86_64-windows-gnu aarch64-macos"

rm -rf "$out"
mkdir -p "$out"

for target in $targets; do
    name="voipdialer-$version-$target"
    stage="$out/$name"
    echo "== $name"
    (cd "$here" && "$zig" build -Doptimize=ReleaseSafe -Dtarget="$target" --prefix "$stage")

    # The build installs zig-out/bin/voipdialer(.exe); a tarball keeps the
    # binary at the top level and does not need the Windows symbols.
    for exe in "$stage"/bin/voipdialer "$stage"/bin/voipdialer.exe; do
        [ -f "$exe" ] || continue
        mv "$exe" "$stage/"
    done
    rm -rf "$stage/bin"

    mkdir -p "$stage/gui"
    sed "s|@BIN@|voipdialer|g" "$here/gui/shell.qml" > "$stage/gui/shell.qml"
    install -m 0644 "$here/gui/panel.html" "$stage/gui/panel.html"

    install -m 0644 "$here/dialer.toml.example" "$stage/dialer.toml.example"
    install -m 0644 "$here/README.md" "$here/CHANGELOG.md" "$here/LICENSE" "$stage/"

    # The launcher entries expect the binary on PATH.
    sed "s|@EXEC@|voipdialer|g" "$here/packaging/voipdialer.desktop" > "$stage/voipdialer.desktop"
    sed "s|@EXEC@|voipdialer|g" "$here/packaging/voipdialer-terminal.desktop" > "$stage/voipdialer-terminal.desktop"
    install -m 0644 "$here/packaging/voipdialer.svg" "$stage/voipdialer.svg"

    # The systemd user unit execs /usr/bin/voipdialer and is only meaningful
    # on Linux.
    case "$target" in
        *-linux-*)
            install -m 0644 "$here/packaging/voipdialer.service" "$stage/voipdialer.service"
            ;;
    esac

    tar -czf "$out/$name.tar.gz" -C "$out" "$name"
    rm -rf "$stage"
done

(cd "$out" && sha256sum *.tar.gz > SHA256SUMS && cat SHA256SUMS)
