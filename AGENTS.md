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
bash tests/gui_smoke.sh                        # drives the real panel UI (needs a display)
powershell -File windows/tcp-test.ps1          # the TCP/TLS suite against the Windows binary
```

The shell suites start their own fake servers and need `python3`, `openssl`,
`curl`, `ffmpeg`, `libopus` and `pulseaudio` with a capture source; a null
sink's monitor is enough. Each prints `passed: N failed: M` and its last line
is the total; the counts below are what a healthy tree reports.

Run the whole suite after touching `src/endpoint.zig`, `src/sdp.zig`,
`src/transport.zig` or either fake server. Doc-only or version-only changes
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
| `tests/` | the fake SIP servers and the shell suites; `packaging/make-dist.sh` builds tarballs |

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

- **Version 0.2.2**, released 2026-12-08 (tag `v0.2.2` on `f90ff15`; checksum
  pin `1d58356`). The release carries four tarballs (x86_64/aarch64 Linux,
  x86_64 Windows, aarch64 macOS) plus `SHA256SUMS`.
- Test counts on this tree: unit 140, integration 135, TCP 124, panel 86,
  stress 3, `gui_smoke` 11 checks.
- `packaging/PKGBUILD` is at `pkgver=0.2.2` with the published sums, and
  `.SRCINFO` is generated from it with `makepkg --printsrcinfo`. `makepkg -f`
  in `packaging/` proves the sums match the release; it leaves
  `packaging/src/`, `packaging/pkg/` and the downloaded tarball behind, which
  are either gitignored or should be deleted before committing.
- The copy installed on this machine is `~/.local/bin/voipdialer` from the
  released 0.2.2 tarball, with `shell.qml` and `panel.html` in
  `~/.local/share/voipdialer/gui/`. It is not rebuilt by the suites, which
  build their own.
- `release-notes-0.2.2.md` (untracked, local scratch) holds the release body
  that still has to be pasted over the workflow's generated compare link.
  `v0.2.0`, `v0.2.1` and `v0.2.2` all still have the generated body: pasting
  needs an authenticated API call or the web UI, and this environment has
  neither `gh` nor a token.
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

`release-notes/v0.2.4.md` carries the checklist. One file per tag lives in
`release-notes/` (`v<version>.md`): the body of the file is the paste-ready
GitHub release text, so write it before tagging. In short: bump `version` in
`src/cli.zig` and `pkgver` in `packaging/PKGBUILD`; move `[Unreleased]` under a
dated `CHANGELOG.md` heading; update the tarball names in `README.md` and the
version assertion in `tests/integration_test.sh`; commit `Release <version>`,
tag, push, and wait for the release workflow; then pin the published
`SHA256SUMS`, regenerate `.SRCINFO`, run `makepkg -f`, and commit the pin.
