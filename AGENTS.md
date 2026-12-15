# AGENTS.md

Notes for anyone (human or agent) picking this repository up. Project facts
live in `README.md`, the reasoning and history in `NOTES.md`, and user-facing
changes in `CHANGELOG.md`; this file is the short version: how to work here and
where things stand right now.

## What this is

`voipdialer` is a SIP softphone written in Zig: calls, texts, recording, hold,
transfer, call history, a phone book, and AI summaries of recorded calls. It
runs headless as a console app or a systemd user unit, and has two frontends
over one JSON-lines `ipc` control channel: a Quickshell panel and a browser
panel that works anywhere.

## Toolchain

- **Use `.toolchain/zig/zig` (0.14.1).** The system `zig` is newer and the
  source will not build with it: later releases removed `std` APIs this uses.
  CI pins 0.14.1 too, and `README.md` explains why the Arch package ships the
  released binary instead of building from source.
- Everything below assumes that binary; `zig` in a command means
  `.toolchain/zig/zig`.

## Build and test

```bash
.toolchain/zig/zig build                       # debug build into zig-out/
.toolchain/zig/zig build -Doptimize=ReleaseSafe --prefix /tmp/rel-safe
.toolchain/zig/zig fmt --check build.zig src/  # CI's format gate
.toolchain/zig/zig test src/main.zig -lc       # unit tests
bash tests/integration_test.sh                 # SIP over UDP against tests/fake_sip_server.py
bash tests/tcp_test.sh                         # TCP/TLS/Opus/glare against tests/fake_sip_tcp.py
bash tests/panel_test.sh                       # loopback panel HTTP API, token and origin checks
bash tests/stress_test.sh                      # concurrent calls sharing an allocator
bash tests/gui_smoke.sh                        # drives the real panel UI, a call from the pad included (needs a display)
powershell -File windows/tcp-test.ps1          # the TCP/TLS suite against the Windows binary
bash tests/installed_panel_test.sh             # the installed panel: named config, baked path, restart (needs ./install.sh and a display)
node tests/panel_js_test.js                    # 157 checks on the browser page's script (needs node)
node tests/qml_js_test.js                    # 184 checks on the QML panel's script (needs node)
node tests/panel_browser_test.js             # 24 checks on the browser page in headless Chromium, a call from the pad included
bash packaging/android/test-check-bundled-config.sh  # APK config gate, needs python3
```

The shell suites start their own fake servers and need `python3`, `openssl`,
`curl`, `ffmpeg`, `libopus` and `pulseaudio` with a capture source; a null
sink's monitor is enough. Each prints `passed: N failed: M` and its last line
is the total; the counts below are what a healthy tree reports.

Run the whole suite after touching `src/endpoint.zig`, `src/sdp.zig`,
`src/transport.zig` or either fake server; a change to `gui/shell.qml` needs
`node tests/qml_js_test.js`, and to its layout or items `gui_smoke.sh` too;
`tests/installed_panel_test.sh` is the one to run after `./install.sh` or a
change to `install.sh`'s path handling, and a change to `gui/panel.html`'s
markup, CSS or the dial/hangup flow needs `node tests/panel_browser_test.js`
(a Chromium build is installed here as `brave-origin`; CI's runner ships
Chrome). Doc-only or version-only changes
need only `zig fmt --check` plus the suite that asserts what you touched
(usually integration, for the version string).

## Layout

| Path | What lives there |
| --- | --- |
| `src/main.zig` | entry point and the root of the unit-test tree |
| `src/cli.zig` | every subcommand, `ipc`, `doctor`, contacts/SMS/history commands; holds `version` |
| `src/endpoint.zig` | the SIP endpoint: registration, INVITE/ACK/BYE, dialogs, hold, transfer, session timers, glare/491 retry |
| `src/transport.zig`, `src/sip.zig`, `src/sdp.zig` | UDP/TCP/TLS framing, message parsing/building, SDP offer/answer |
| `src/rtp.zig`, `src/rtcp.zig`, `src/srtp.zig` | media framing, reports, SDES-SRTP/SRTCP |
| `src/audio.zig`, `src/codec.zig`, `src/g711.zig`, `src/g722.zig`, `src/opus.zig` | capture/playback, jitter buffer, codecs, WAV recording |
| `src/contacts.zig`, `src/store.zig`, `src/ai.zig`, `src/http.zig` | phone book, history/messages, transcription and summaries, HTTP client |
| `src/config.zig`, `src/toml.zig`, `src/settings.zig`, `src/util.zig` | config parsing and validation, TOML, runtime settings, small helpers |
| `src/devices.zig`, `src/video.zig`, `src/win_audio.zig` | device listing, H.264 video via ffmpeg, the WASAPI backend |
| `src/panel.zig`, `gui/shell.qml`, `gui/panel.html` | the loopback panel server and the two frontends |
| `tests/` | the fake SIP servers and the shell suites; `packaging/make-dist.sh` builds tarballs, `packaging/android/` holds the APK config gate and Android handoff notes |

## Conventions

- Comments explain *why*, in full sentences, and stay near the code they
  describe. Match the surrounding density rather than adding narration.
- `CHANGELOG.md` follows Keep a Changelog: work goes under `[Unreleased]` and
  moves to a dated heading only when the release is cut. Test-only changes get
  an `### Added` bullet that says what is now checked.
- Keep `README.md` (features, limitations, test counts), `NOTES.md` (reasoning,
  measurements, what was and was not verified) and `CHANGELOG.md` in sync with
  behaviour. Hand-wavy claims age badly here: state measurements, and say
  plainly when something was not run.
- Commit subjects are imperative and specific ("Load a real PBX phone book
  instead of refusing it"), with the body explaining why.
- Nothing account-specific belongs in the repository. `dialer.toml` is
  gitignored and carries the real password on this machine only; source,
  docs and tests use `dialer.toml.example` values.
- A refused INVITE must be ACKed inside its own transaction (RFC 3261
  17.1.1.3), reusing the INVITE's Via branch and CSeq. That is covered over
  both transports and easy to regress.

## Where things stand

- **Version 0.2.5**, prepared but not tagged. `version`, `pkgver`, the README
  tarball names and the integration version assertion are `0.2.5`, and
  `CHANGELOG.md` has the dated `[0.2.5]` heading; the tag and push that
  publish the tarballs are the remaining step. The last release is `0.2.4`
  (tag on `428042d`, checksum pin `0b79ca9`), whose four tarballs
  (x86_64/aarch64 Linux, x86_64 Windows, aarch64 macOS) and `SHA256SUMS`
  published cleanly.
- Test counts on this tree: unit 141, integration 139, TCP 124, panel 88,
  stress 3, `gui_smoke` 20 checks, `installed_panel_test` 11 checks, 157
  checks on the browser page's script
  (`tests/panel_js_test.js`, needs `node`), 24 on the page in headless Chromium
  (`tests/panel_browser_test.js`, skips without a browser), 184 on the QML
  panel's script
  (`tests/qml_js_test.js`, needs `node`), and 23 checks in the Android
  bundled-config gate's self-test.
- There is no Android project here. `packaging/android/README.md` records what
  the `0.2.20` APK (debug-signed, arm64 only, live `assets/dialer.toml`) was
  built with and which sources are missing, and
  `packaging/android/check-bundled-config.sh` fails an APK whose bundled
  config differs from `dialer.toml.example` in any key, so a new setting is
  covered without editing the gate. Both are run by CI; neither can build an
  APK, which needs the original Android tree, the SDK/NDK and a keystore.
- `packaging/PKGBUILD` is at `pkgver=0.2.5` but still carries the `0.2.4`
  sums, so `makepkg -f` will refuse until the `v0.2.5` `SHA256SUMS` is pinned;
  `.SRCINFO` is generated from it with `makepkg --printsrcinfo`. `makepkg -f`
  in `packaging/` is what proves the sums match a release; it leaves
  `packaging/src/`, `packaging/pkg/` and the downloaded tarball behind (both
  directories exist right now from the `0.2.4` check), which are gitignored
  and safe to delete.
- The copy installed on this machine is `~/.local/bin/voipdialer` built from
  this working tree with `./install.sh` (ReleaseSafe, and it already presents
  the caller ID), with `shell.qml` and `panel.html` in
  `~/.local/share/voipdialer/gui/`. It is not rebuilt by the suites, which
  build their own; re-run `./install.sh` after changing `src/` or `gui/` if
  the installed copy should match. Its config is
  `~/.config/voipdialer/dialer.toml` (not the repo's `dialer.toml`), and it
  carries `caller_id = "3527821543"`.
- `release-notes/v0.2.5.md` holds the paste-ready body, as every tag does.
  `v0.2.0` through `v0.2.4` still show the workflow's generated compare link:
  pasting needs an authenticated API call or the web UI, and this environment
  has neither `gh` nor a token.
- The AUR upload of `voipdialer-bin` has never been done for any version; it
  needs the maintainer's account and SSH key.

## Real-PBX findings (10.0.0.145, UDP, extension 102)

Kept here because they are the difference between "tests pass" and "works":

- Registration, media in both directions, hold/resume, recording, voicemail
  (`*97`) and a far-end BYE all work. Hold and resume are accepted by the PBX
  as our own re-INVITEs, and a call answered on a mobile reaches the recording
  on the right channel with our audio on the left.
- The phone book is one 5.3 MB JSON document of 41010 entries served over
  plain **HTTP** on port 8089 of a different host; `https` does not connect
  there. `contacts sync` allows 32 MiB responses for exactly this directory.
- The caller ID a call presents is the From user of its INVITE, which this
  PBX turns into the outbound caller ID (a text's sender came from the trunk
  instead, which is why the two looked different). `account.caller_id` sets
  it without moving registration off `102`; a `strace -f -e trace=sendto`
  over `call 9999` shows the real INVITEs (including the Digest and `491`
  retries) presenting `3527821543` while `Contact` and `Authorization` stay
  on `102`. What the far end displays still has to be read off a phone, and
  a non-empty **Outbound CID** on the extension overrides the client.
- DTMF is sent as RFC 4733 `telephone-event` (PT 101) to the media port from
  the PBX's answer, three packets per digit. Nothing logs it and RTP has no
  response, so whether the PBX *acts* on it is unproven. `strace -f -e
  trace=sendto -xx` on the dialer's own process is how it was observed.
- This box's microphone was muted, which is why recordings had a silent left
  channel for a while. The source is `alsa_input.pci-0000_05_00.6.analog-stereo`
  and needs `pactl set-source-mute … 0`; at 40 % volume it does not clip, at
  100 % it does. Check that before concluding the client sends no audio.
- The Asterisk echo test (`*43`) returns audio but not DTMF; do not use it to
  check tones.

## Known gaps

One active call plus one held (no conferencing); a far-end re-INVITE that
drops all codecs is answered `488`; no `NOTIFY` after `REFER`; no DNS
SRV/NAPTR; no ICE/STUN/TURN; SDES-only SRTP with unencrypted video; mono Opus;
H.264 only and experimental; summaries need an external chat API; the Windows
build has never run on real Windows. `README.md`'s Limitations list is the
user-facing version and must stay in sync with this.

## Cutting a release

`release-notes/v0.2.5.md` carries the checklist. One file per tag lives in
`release-notes/` (`v<version>.md`): the body of the file is the paste-ready
GitHub release text, so write it before tagging. In short: bump `version` in
`src/cli.zig` and `pkgver` in `packaging/PKGBUILD`; move `[Unreleased]` under a
dated `CHANGELOG.md` heading; update the tarball names in `README.md` and the
version assertion in `tests/integration_test.sh`; commit `Release <version>`,
tag, push, and wait for the release workflow; then pin the published
`SHA256SUMS`, regenerate `.SRCINFO`, run `makepkg -f`, and commit the pin.
An Android APK is not part of a release; if one is handed out, run
`packaging/android/check-bundled-config.sh` on it first and ship it only when
the gate passes.
