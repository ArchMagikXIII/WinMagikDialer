# Engineering notes

Working notes for the SIP softphone: what the code does today, what was
changed most recently, how it was verified, and what is known to be missing.
User-facing documentation lives in `README.md`; this file is the record of
decisions and state.

Last updated: 2026-12-16.

## Build and test

```bash
.zig-cache is disposable; the toolchain ships in .toolchain/zig/zig (0.14.1)
zig build                       # zig-out/bin/voipdialer
zig build test                  # unit tests (build step)
zig test src/main.zig -lc       # 148 passed, 4 skipped
bash tests/integration_test.sh  # 144 checks, fake UDP SIP server
bash tests/tcp_test.sh          # 124 checks, TCP/TLS/Opus/SRTP/reconnect/re-INVITE/glare
                                   # (4 SKIP without a capture source)
bash tests/panel_test.sh        # 89 checks, the browser panel's HTTP API
bash tests/stress_test.sh       # 3 checks, 4 processes x 45 concurrent calls
bash tests/gui_smoke.sh         # 20 checks, real clicks/keys and a call from the panel
node tests/panel_js_test.js     # 149 checks, the browser page's script
node tests/panel_dom_test.mjs   # 22 checks, the browser page against a stub DOM
node tests/qml_js_test.js       # 205 checks, the QML panel's script
node tests/panel_browser_test.js # 24 checks, the browser page in real Chromium, a call included
bash tests/installed_panel_test.sh  # 11 checks, the installed panel and its child
bash packaging/android/test-check-bundled-config.sh  # 23 checks, APK config gate
.\windows\integration-test.ps1  # 214 checks, the Windows app end to end (PowerShell)
.\windows\tcp-test.ps1          # 100 checks, TCP/TLS signalling on Windows (3 SKIP)
zig build check-windows         # compile-only Windows cross-build
./install.sh                    # build + install binary, config, .desktop entry
packaging/make-dist.sh          # release tarballs for four targets + SHA256SUMS
```

All of it except `gui_smoke.sh`, `installed_panel_test.sh` and a browser run of
`panel_browser_test.js` runs in CI on every push and pull request:
`.github/workflows/ci.yml` runs the Linux suites on `ubuntu-latest`, and
`.github/workflows/windows.yml` builds the app on `windows-latest`, runs the
unit tests, checks that the committed `MagikDialer.exe` reports the same
version as the app it wraps, and then runs `windows\integration-test.ps1` and
`windows\tcp-test.ps1`. The test scripts use `.toolchain/zig/zig` when it
exists and `zig` on `PATH` otherwise, which is how CI runs them.

- Single static binary, no third-party Zig packages. Codecs that need C
  libraries (`libopus`, `libspandsp` for G.722) are loaded at runtime with
  `dlopen`, so a build without them still works and `doctor` reports what is
  available.
- Audio I/O shells out to `parec`/`pacat` on Linux and talks to WASAPI
  (`src/win_audio.zig`) on Windows; video to `ffmpeg`/`ffplay`, and
  transcription to whatever `ai.transcribe_cmd` names.
- The project is a git repository (`github.com/ArchMagikXIII/MagikDialer`,
  branch `main`, `LICENSE` is GPL-3.0). `.toolchain/`, the caches, the
  recordings and the real `dialer.toml` stay out of it (see `.gitignore`),
  so `dialer.toml.example` is the committed reference. `NOTES.md` and
  `README.md` remain the detailed record of decisions.

## Latest increment: a tray icon and clean quit for the Windows host (complete)

Closing the window minimizes the phone to the taskbar, which left Task Manager
as the only way to stop it. The host now adds a system tray icon whose menu
has `Open VoIP Dialer` and `Quit` (double-click also restores the window), and
`VoIPDialer.exe --quit` hands a quit message to the running instance over the
existing activation pipe. Both paths use `QuitForReal`, so `OnFormClosing`
stops the backend cleanly (the panel `quit` request, then the tree kill
fallback) and disposes the tray icon. A second launch with `--quit` when no
instance is running simply exits 0. The tray icon is created once the panel is
ready and disposed on close, including the backend-exit path.

`windows/smoke-test.ps1` now has 31 checks: it starts the app, minimizes it,
restores it with a second launch, quits it with `--quit` (handoff exits 0, the
host exits and the backend stops), then launches again to check the existing
tree-kill path. `build-windows.ps1 -SmokeTest` passed 31/31.

`MagikDialer.exe` was rebuilt (1.3 MB, sha256
`6d5ba60ccb9d3d65435ea115a6327075812d6473bfdbb9a42a1b21ec45ac5975`) and the
installed app 0.2.7 in `%LOCALAPPDATA%\Programs\VoIPDialer` matches `dist`
(host `cc14c481...`, backend `4668f540...`, panel `f8b8ab54...`), with
`dialer.toml` kept (`caller_id = "3527821543"`). GitHub runs on `624f098`:
CI `49869661541` and `Windows app` `49869661773`, both green.

## Latest increment: upstream Messages tab and extension-102 caller-ID proof (complete)

Ported upstream `2b95af2` and `b433c57` from `upstream/main` (base
`4f3df8b`). The fork keeps its AAWS v1.9 `gui/panel.html` untouched: its Msgs
tab is the AAWS Messages board, so the upstream browser chat restyle,
suggestions and drafts do not apply there. `gui/shell.qml` took upstream's
modern Messages tab: conversation avatars, names and unread badges, day
separators, grouped rounded bubbles with sent ticks, a pill composer,
`+ New message` contact suggestions, per-conversation drafts previewed as
`Draft: …`, the header number subtitle and the send button dimmed until there
is text. The fork's registration-failure detail (`register_failed` carrying
`message`) is preserved.

`tests/fake_sip_server.py` takes `SIP_USER`/`SIP_PASSWORD` from the
environment (defaults `1001`/`secret`) and logs `Contact` on INVITE/MESSAGE
and `From` on REGISTER. `tests/integration_test.sh` runs the caller-ID block
against a clean server as extension 102 and asserts registration, digest auth
and `Contact` stay on 102 while `From` and `P-Asserted-Identity` carry
`3527821543`. The Windows integration core scenario mirrors those nine checks
with `New-DialerConfig -Username/-Number`. `tests/qml_js_test.js` is upstream's
205 checks; the fork's browser panel suites remain 149
(`tests/panel_js_test.js`), 22 (`tests/panel_dom_test.mjs`) and 24
(`tests/panel_browser_test.js`, Linux CI).

Verified locally on Windows: `node tests/qml_js_test.js` 205/0,
`node tests/panel_js_test.js` 149/0, `node tests/panel_dom_test.mjs` 22 checks,
`bash -n tests/integration_test.sh`, Python compile of the fake server, and
`windows/integration-test.ps1 -SkipBuild -Only core` 69 passed / 0 failed
(including the 9 extension-102 caller-ID checks), and the full Windows suite
passed 214 passed / 0 failed / 3 skipped (the installer scenario skips while
the app is installed). Linux `tests/integration_test.sh`,
`tests/panel_test.sh` and `tests/panel_browser_test.js` run in CI.
GitHub runs on `e63452f`: CI `49858455883` and `Windows app` `49858455889`,
both green.

## Latest increment: the AAWS panel v1.9 and host activation from Documents/AAF (complete)

Source: `C:/Users/swyatt/Documents/AAF/MagikDialer` held a newer
`gui/panel.html` (v1.9, 1642 lines, sha256
`f8b8ab546c4033e7b15301b8f22f3270c78d66d7d1177f5b117f784055a49934`) and a
custom host `MagikDialer.exe` (0.2.5, hash `b0803b47...`). Its
`voipdialer-backend.exe` was older (0.2.5), so the repo backend at 0.2.7 was
kept.

### Panel

`gui/panel.html` is that v1.9 copy verbatim: three themes with
`DEFAULT_THEME = "warm"` and the Colours select (Dark, Light, Warm),
`PANEL_VERSION = "1.9"` beside the account, the AAWS Messages board framed in
the Msgs tab (`BOARD_URL = "http://10.0.0.150:8089/m"`), `+ new` and `board`
buttons, `text` buttons on Dial, Contacts and Calls that open the board for
that number, local keypad DTMF tones, amber notices that clear after
`NOTICE_WARN_SECS`, the `DIAL_HOLD_SECS` hold on Call, and an incoming call
that switches to the Dial tab and posts `ring` to the host. The old in-panel
thread list and composer, call transcript viewer, contact-add row and
Mic/Speaker sliders are gone; the backend commands behind them remain for the
QML panel and CLI.

`tests/panel_js_test.js` was rewritten for the new script (149 passed, 0
failed), `tests/panel_dom_test.mjs` rewritten against a stub DOM (22 passed),
`tests/panel_test.sh`'s page greps updated (89 checks; the Linux shell suite
was not runnable on this Windows host, so CI runs it), and
`windows/integration-test.ps1`'s `panel-page`/`panel-events` checks updated.

### Host

`windows/VoIPDialerHost.cs` ports the AAF host while keeping the repo's
missing-WebView2 checks and `VOIPDIALER_TEST_NO_WEBVIEW2`, `host.log`, the
missing-runtime exit code, the `VoIP Dialer` branding and version metadata
0.2.7:

- activation pipe `MagikDialer.Desktop.Activate.v1` (current user only) with
  `Activation.Clean` stripping `tel:`, keeping dial characters and capping at
  64 characters; a second launch of `Program.Main(string[] args)` hands off its
  first argument, exits 0 (or shows `VoIP Dialer is already running.`), and the
  running form restores/focuses and dials the number once the page is ready;
- `WndProc` intercepts `WM_CLOSE` and minimizes instead, logging `close
  requested by the window: minimizing instead`; `QuitForReal()` sets
  `allowClose` for the missing-runtime and backend-exit paths;
- a resizable window with `MinimumSize` 360x520, a listener thread calling
  `RestoreAndFocus`, handling the panel's `ring` message via
  `WebMessageReceived`, and injecting the pending number into `#number` after
  `NavigationCompleted` (with a 1500 ms flush timer).

`windows/smoke-test.ps1` now has 25 checks (close minimizes while the backend
keeps running, second launch hands off and restores, taskkill tree cleanup) and
passes 25/25. The full `windows/integration-test.ps1 -SkipBuild` run passes 209
passed, 0 failed, 3 skipped (the installer scenario skips while the app is
installed). `build-windows.ps1` rebuilt `dist\VoIPDialer` (new host and
panel), `windows\make-installer.ps1 -SkipBuild` rebuilt the tracked
`MagikDialer.exe` (1.3 MB, sha256 `730fd5c7...`), and
`install-windows.ps1 -SkipBuild` installed the matching host
(`3c37d59b...`), backend (`4668f540...`, still 0.2.7) and panel
(`f8b8ab54...`) into `%LOCALAPPDATA%\Programs\VoIPDialer` while keeping
`caller_id = "3527821543"`; the installed host metadata is 0.2.7.0.

Not verified locally: `tests/panel_test.sh` (hung on Windows loopback/process
semantics) and `tests/panel_browser_test.js` (skips here without a Unix-named
browser; a temporary Windows-adapted run hung in Git Bash). CI runs both on
Linux. GitHub runs on `c73879a`: CI `49852376880` and `Windows app`
`49852376960`, both green (the Windows run also passed the installer round
trip and TCP suite).

## Latest increment: the Windows CI timeout, retransmitted INVITEs and the missing-runtime path (complete)

### Why the Windows app job failed once

The failed attempt of `Windows app` (`49621861873`, attempt 1) and the
`windows-suite-logs` artifact showed one cause behind all ten failures: the
fake SIP server was dead from the core scenario onward. `server.log.err` had
`ConnectionResetError: [WinError 10054]` in `main()`'s `recvfrom`, and
`server.log` showed four identical INVITEs answered with four separate RTP
streams - the client had retransmitted during a slow moment, each answer
opened new media, so `media: ... lost -16` failed as well as the later
`turns`/SRTP registration timeouts (`registration request failed: Timeout`).

`tests/fake_sip_server.py` now:

- calls `ignore_udp_resets()` (`SIO_UDP_CONNRESET`, Windows only) on its
  sockets and catches `ConnectionResetError`/`OSError` in the main loop, the
  RTCP reader and `send`, so one departed peer cannot stop the server;
- caches the 200 OK of an outbound INVITE by Call-ID and CSeq and replays the
  same bytes for a retransmitted INVITE (RFC 3261 17.2.1) instead of opening
  another media socket and RTP thread.

Checked with a direct UDP retransmit: two 200 answers byte-identical, one
`RTP ->` line, no stderr. `windows/integration-test.ps1 -SkipBuild -Only core`
passed 64/64 on the local tree.

### Caller ID on Windows, and the missing runtime

The Linux suite's caller-ID checks are now in the Windows core scenario too:
`New-DialerConfig -CallerId 3527821543` runs a text and a call against the fake
server and asserts `From: "Test Phone" <sip:3527821543@` (at least twice) and
`P-Asserted-Identity: "Test Phone" <sip:3527821543@`, while registration stays
on `1001`. That verifies the code path from config to wire on Windows; what a
real callee's phone displays still needs a human call from extension 102, and
the installed `%LOCALAPPDATA%\Programs\VoIPDialer\dialer.toml` keeps
`caller_id = "3527821543"` across reinstall.

`windows/VoIPDialerHost.cs` checks `VOIPDIALER_TEST_NO_WEBVIEW2=1` in
`HasWebView2Runtime()` and skips the modal `MessageBox` only for that hook, so
the missing-runtime path is testable on a machine that has the runtime. It
also writes `host.log` through `EnsureLogFile()` on that path
(`WebView2 runtime not found; the backend was not started`).
`windows/smoke-test.ps1` grew four checks (17 total): the host exits, exits 1,
logs the reason, and starts no backend. First run failed after a cold build
because the 15 s wait was shorter than process start on a loaded machine; the
wait now follows `$TimeoutSeconds` and awaits the kill.

Verified on `9e11f43`: `windows/integration-test.ps1 -SkipBuild` 207 passed,
0 failed, 3 skipped; `windows/smoke-test.ps1` 17/17; `windows/make-installer.ps1
-SkipBuild` rebuilt `MagikDialer.exe`; `install-windows.ps1 -SkipBuild`
installed the matching `VoIPDialer.exe`/backend/panel hashes, kept
`caller_id = "3527821543"`, and the installed host took
`VOIPDIALER_TEST_NO_WEBVIEW2=1` to exit 1 with the log line. GitHub runs: CI
`49640911354` and `Windows app` `49640910985`, both green.

## Latest increment: upstream 4f3df8b and release 0.2.6 (complete)

### Upstream sync `4f3df8b`

One commit after `bdf35c4`: the QML panel reports the dial-pad key centres and
the Call/End button centre beside `callstate` and reprints its layout line on
call-state changes; `tests/gui_smoke.sh` (now 20 checks) places a real call
from the pad against `tests/fake_sip_server.py`. Merged cleanly in
`gui/shell.qml`, `tests/gui_smoke.sh`, `CHANGELOG.md`, `README.md` and
`CONTRIBUTING.md`; conflicts in `AGENTS.md` and `NOTES.md` kept both command
lists, and `release-notes/v0.2.5.md` stayed the published fork body.
`node tests/qml_js_test.js` passes 184/0.

### Release 0.2.7

Version 0.2.7 in `src/cli.zig`, `windows/AssemblyInfo.cs`, `packaging/PKGBUILD`,
`packaging/.SRCINFO`, the README tarball names and the integration version
assertion; `CHANGELOG.md` moves `[Unreleased]` to `[0.2.7] - 2026-12-15` and
`release-notes/v0.2.7.md` holds the paste-ready body. `zig fmt --check build.zig
src/`, `zig build test` (passed), `build-windows.ps1`, `windows/smoke-test.ps1`
17/17, `windows/make-installer.ps1 -SkipBuild` (`MagikDialer.exe` 0.2.7) and
`install-windows.ps1 -SkipBuild` (installed app 0.2.7, hashes match `dist`,
`caller_id = "3527821543"` kept) passed. Tag `v0.2.7` (annotated) published the
four tarballs and `SHA256SUMS`; Release `49644700857`, CI `49644693006` and
`Windows app` `49644693069` are green on `adaa028`. The `v0.2.7` sums are pinned
in `packaging/PKGBUILD` and `.SRCINFO` (`393cd907...` x86_64, `1b810cd2...`
aarch64), and the release body was replaced with the
`release-notes/v0.2.7.md` text (26 lines, 5 assets).

The installer scenario now checks the installed host's missing-runtime path too
(four more checks: exits, exits 1, logs `WebView2 runtime not found`, starts no
backend), so the hook is covered through an actual `MagikDialer.exe` install.
Verified locally after uninstalling the app: `-Only installer -Installer
.\MagikDialer.exe` passed 11/11, then `install-windows.ps1 -SkipBuild` restored
the 0.2.7 app with `caller_id` kept. On `d54e66c` CI `49647233312` and
`Windows app` `49647233184` are green (the latter with the installer scenario
now 11 checks).

### Release 0.2.6

Version 0.2.6 in `src/cli.zig`, `windows/AssemblyInfo.cs`, `packaging/PKGBUILD`,
`packaging/.SRCINFO`, the README tarball names and the integration version
assertion; `CHANGELOG.md` moves `[Unreleased]` to `[0.2.6] - 2026-12-15` (with
the missing-WebView2-runtime note and a single intro) and
`release-notes/v0.2.6.md` holds the paste-ready body. `MagikDialer.exe` rebuilt
at 0.2.6 (1,389,056 bytes), installed with `install-windows.ps1 -SkipBuild`
(keeping the installed `dialer.toml`, `caller_id = "3527821543"`), and
`windows/smoke-test.ps1` passed. Verified: `zig fmt --check build.zig src/`,
`zig build test` (148 passed, 4 skipped), `zig build`, `zig build check-windows`,
node suites 156/184/36, `build-windows.ps1`, Windows app version 0.2.6 and
`MagikDialer.exe` 0.2.6. Tag `v0.2.6` (annotated, on `cd02330`) published the
four tarballs and `SHA256SUMS`; the release workflow (`49619674336`/`49619621676`),
CI (`49619620674`) and `Windows app` (`49619620911`) are green. The `v0.2.6`
sums are pinned in `packaging/PKGBUILD` and `.SRCINFO` (`9c29fde9...` x86_64,
`1ef70dad...` aarch64), and the release body was replaced with the
`release-notes/v0.2.6.md` text (`## [0.2.6]` section plus the suite line).

## Latest increment: the last upstream 0.2.5 batch, release bodies and a missing-runtime message (complete)

### Upstream sync `bdf35c4`

Upstream had moved 20 commits past `14db5a3` (the 0.2.5 preparation, local call
tones, the 40000-entry phone book, the Android bundled-config gate and the three
node panel suites). `git merge upstream/main` conflicted in `AGENTS.md`,
`CHANGELOG.md`, `NOTES.md`, `README.md`, `dialer.toml.example`, `gui/panel.html`,
`packaging/.SRCINFO`, `release-notes/v0.2.5.md`, `src/cli.zig`, `src/config.zig`,
`src/endpoint.zig` and `src/settings.zig`.

- `src/` took upstream's behaviour. `account.caller_id` is presented as
  `P-Asserted-Identity` (the header a PBX trunk reads) on an initial INVITE and
  MESSAGE instead of the fork's `P-Preferred-Identity`; an outbound dialog keeps
  that From through `dialogFromUser()` and the non-2xx ACK while an answered one
  stays on the registered number. The phone-book snapshot cap is 40,000 entries
  (upstream's cap; the unit test now asserts 40,000 of the 41,010-entry book,
  and the panel's `max_ipc_line` is 16 MiB). `dial.ringback`/`dial.ringtone`
  play a local 440/480 Hz tone on the configured output device; on Windows the
  ring code passes `audio.playback_device` to `win_audio.Render.open`, whose
  fork signature takes the device name, or the build fails. The unused
  `addPreferredIdentity()` helper was removed.
- `gui/panel.html` keeps the fork's messages tab (list beside the open thread,
  always-visible new-conversation row, `save` in the thread, Mic/Speaker
  sliders) and takes upstream's contact paging: 200 matching rows at a time,
  a `show more contacts` button, and the list resets on a new book or a search.
  `tests/panel_js_test.js` was ported to that panel: two inline scripts (the
  `?app=1` standalone toggle is the first), the fork's row markup and open-thread
  rules, a thread reply with no conversation open is ignored rather than
  opening one, and the fork's seven extra wired controls are in its list (156
  checks). `tests/panel_dom_test.mjs` expects the 200-row page.
- `CHANGELOG.md` keeps the released `[0.2.5]` section and puts upstream's batch
  under `[Unreleased]`, since the fork's `v0.2.5` tag and release came before
  it; the version stays 0.2.5. `release-notes/v0.2.5.md` stays the published
  fork body, and `packaging/.SRCINFO` keeps the published fork checksums.
- Docs were combined: `README.md` keeps the fork's messages text and gets
  upstream's phone-book, tone, caller-ID and node-test entries; `AGENTS.md`
  keeps both command lists; `NOTES.md` keeps both increments.

### Upstream release bodies

`ArchMagikXIII/MagikDialer`'s releases `v0.2.4`, `v0.2.3`, `v0.2.2`, `v0.2.1`
and `v0.2.0` still carried the workflow's generated compare link. Their bodies
were replaced on 2026-12-14 with their `CHANGELOG.md` sections (v0.2.4 from
`release-notes/v0.2.4.md`) through the API with the stored credential: 1549,
1499, 660, 3002 and 13097 characters.

### The app without WebView2

`windows/VoIPDialerHost.cs` used to let `CoreWebView2Environment.CreateAsync`
throw into a generic error box, leaving the backend it had already started
running unseen behind it. The host now checks
`CoreWebView2Environment.GetAvailableBrowserVersionString()` before starting
anything: without the runtime it sets the status label, shows a message naming
Microsoft Edge WebView2 Runtime and its download address, starts no backend,
closes and exits 1 (no browser fallback, because the window is the app). A
startup failure caught after the backend started now calls `StopBackend()` and
exits 1 too; the catch uses an inner `if` instead of a `when` exception filter
because the .NET Framework compiler is C# 5. `Program.Main` returns the
form's `ExitCode` so `voipdialer gui` and scripts see a non-zero exit.

### Verified

`zig fmt --check build.zig src/` clean; `zig build test` 148 passed, 4 skipped;
`zig build` and `zig build check-windows` exit 0; `node tests/panel_js_test.js`
156/0, `tests/qml_js_test.js` 184/0, `tests/panel_dom_test.mjs` 36/0;
`build-windows.ps1` builds the host and app folder; `windows/smoke-test.ps1`
passes 13/13 (the WebView2 runtime is present on this machine again, version
158.0.4370.61, which is why the missing-runtime dialog was not exercised here).
The full Windows suite is 203 passed / 0 failed / 3 skipped and
`windows/tcp-test.ps1` is 100 passed / 0 failed / 3 skipped against the merged
tree (both exit 0). The missing-runtime dialog could not be exercised on this
machine because the runtime is installed; forcing a bad
`WEBVIEW2_BROWSER_EXECUTABLE_FOLDER` did not make the SDK's check fail, so that
path is verified by reading and by the C# build only. The Android gate
self-test timed out under this Windows shell (its `python3` is not on `PATH`)
and was left to CI.

### First CI run after the sync

On `c8cd73e`, `Windows app` (run `49461384733`) passed and `CI` (run
`49461384775`) failed only in `Browser panel in Chromium (node + Chrome)`: 22
passed, 2 failed. The new upstream browser test still expected upstream's page
title `voipdialer` and the combined header text `1001 · 127.0.0.1`, while the
fork panel has `<title>VoIP Dialer</title>` and separate `#account` and
`#domain` fields (`SIP · 127.0.0.1`). `tests/panel_browser_test.js` now checks
the fork title and that the header names the account and the server; the rest
of the browser test (tabs, phone-width layout, the call driven from the page)
already passed on the fork panel. The follow-up commit `d97bb09` is green on
both workflows: `CI` (run `49588111728`) and `Windows app` (run `49588111558`).

## Previous increment: panel volume and contacts, and the TCP/TLS suite on Windows (complete)

### The panel's sliders and contacts

Mic and Speaker sliders sit under Call/End as real controls, not decoration:
the `mic` and `speaker` IPC commands scale captured PCM before encoding and
decoded PCM on its way to the speaker, while the recording keeps the peer's
raw level. Gain lives on the `Endpoint`, so the next call starts where the
sliders are, and the page keeps the level in `localStorage`. Saving a contact
is `contact add <number> [name]` — number first so a name may contain spaces —
and `Book.upsert` renames an existing entry with the same digits instead of
adding a second line. The messages tab's new-conversation row is always
visible, so starting a chat no longer sits behind a `+ new message` click.
Opening a conversation had the same asymmetry: `sms` resolved a contact name to
its number, but `thread` took the first word of the line and resolved nothing,
so `thread Ada Lovelace` asked for the peer `Ada` - no such messages - while a
message sent from that view was stored under the number. `thread` now takes the
rest of the line, resolves through `resolveTarget` like `sms`, and the reply
carries `peer` (the number) plus `asked` (what was typed) so the page can settle
on the number. `Store.peerMatches` also compares digits, so `tel:1001` and
`1 0 0 1` open the conversation stored under `1001`; two peers without digits
still never match, which a test pins down.

A contacts snapshot carries up to 50,000 entries (`max_contacts_snapshot`); it
used to stop at 500, then at 5000, which truncated a larger PBX directory in the
panel even though the cache on disk held every entry. The cap clears 40,000
because the directory this was measured against holds 41,010. The page filters
the snapshot locally, so the cap is only a bound on the size of one JSON reply;
`CONTACT_ROWS` keeps it to the first 400 painted rows (with the total beside
them), because 41,010 rows in one page would freeze the tab.

The page adds contacts from two places: the name-and-number row above the
Contacts list, and a `save` button in an open message thread, which sends
`contact add <peer>` for the number being talked to and stays off once the book
has a name for it.

### `windows/tcp-test.ps1`

The Windows port of `tests/tcp_test.sh` drives `voipdialer.exe` against
`tests/fake_sip_tcp.py`: a plain TCP and a TLS call, the idle and mid-call
reconnect paths, applied and refused inbound re-INVITEs, glare and its retry,
a refused session refresh, a crossed far-end offer, a 486, a 487 and a
re-INVITE that is never answered. Opus and SRTP-over-TCP report SKIP because a
Windows Python ships neither library; `windows/integration-test.ps1` covers
both over UDP. CI runs the suite after the UDP one.

### The refresh-after-491 case was not a timer bug

The suite failed its refresh-after-491 check about one run in six: the retry
was accepted, then no further refresh reached the server for the rest of the
call. `monoMs` timings and timestamps on the fake server showed the client
logging "refreshing" while the request reached the server 9 s later, and a 491
answered 20 s after that. On Windows a `send` on a socket whose receive loop
is inside `select` waits for it — the contention `sendRaw` already documents
for `sendto` (measured at 8-36 s there). TCP messages now take the same route
as UDP: the calling thread queues the message and the receive loop
(`rxLoopStream`) writes it, so the socket has one owner. The same run then
sent a refresh every 2-3 s.

Verified: `windows/tcp-test.ps1` 100 passed, 0 failed, 3 skipped, twice in a
row; `refresh-retry` alone 6/6, with 8-9 refresh sends per call against 2-5
before. `zig test src/main.zig -lc` 144 passed, 4 skipped, `zig fmt --check`
clean. UDP is unchanged by construction (it already queued), and
`windows/integration-test.ps1` 202 passed, 0 failed, 3 skipped. Its
transcription checks write `python <script> {wav}` as `transcribe_cmd`, and the
dialer runs that by name, so where `python` is only the Microsoft Store alias
all 16 of them failed with "Python was not found"; the script now puts the
interpreter `Get-Python` found first on `PATH` before it starts a scenario, and
`-Only core` (60/60) and `-Only doctor` (8/8) pass with the stub still on
`PATH`.

Not verified at the time: the panel was not rendered in a browser, so the
slider layout was unchecked visually, and `windows/integration-test.ps1` as a
whole (video, installer, daemon) was not run. Both were done later in this
increment, below.

### The Windows GUI is the WebView2 window, and only that

`voipdialer gui` used to fall back to a browser tab whenever `VoIPDialer.exe`
was not beside the binary, so a plain `zig build`, or an install that lost its
host, opened the app as a page in whatever browser the machine defaults to. On
Windows there is no browser frontend now: `gui` starts `VoIPDialer.exe` from its
own folder and waits with it, and without that window it names where the window
comes from (the installer, or `build-windows.ps1`) and exits 1. `panel` has to
stay - it is the server the host runs - but on Windows it only serves and says
so instead of launching a browser. Off Windows nothing changes.

Looking for the host found a Windows-only trap: `voipdialer.exe` and
`VoIPDialer.exe` are the same path on a file system that ignores case, so a
console binary named that way "found" itself and re-ran the dialer instead of
opening a window. `windowsHost` now refuses a candidate that is the running
binary, and two tests pin both sides: the packaged layout (a
`voipdialer-backend.exe` beside the window) finds it, and a `voipdialer.exe`
never does.

The messages list also got room for its own controls. The column is about a
third of the card, where the find box asked for `find conversations - words that
were written` and the new-conversation field was squeezed beside its button. The
find box asks for `find messages`, the field and button take a full line each,
and a long contact name is cut with an ellipsis so the time stays on the row,
with the whole name in the row's tooltip.

Verified: `zig fmt --check build.zig src/` clean; `zig test src/main.zig -lc`
147 passed, 4 skipped, 0 failed; `zig build` exit 0; `node
tests/panel_dom_test.mjs` 32/32 (the page tests now also pin the empty thread's
disabled controls and the narrow column's layout rules);
`windows/integration-test.ps1 -SkipBuild` 203 passed, 0 failed, 3 skipped; `gui` in a `zig-out/bin` tree (where the window is
not a separate file) exits 1 with the message, and `panel` logs the serving line
with no browser process started; the packaged
`dist\VoIPDialer\voipdialer-backend.exe gui` opened the window and blocked until
killed; the reinstalled app (`install-windows.ps1 -SkipBuild`, installed
`dialer.toml` kept) opened through that same command, with its backend and
WebView2 children and no browser, and its Msgs tab shows the new controls and
the real conversations. The frame was captured with `PrintWindow`, driven to the
Msgs tab through UI Automation.

The single-file installer was rebuilt from that `dist` and round-tripped:
`windows/make-installer.ps1` wrote a 1.3 MB `MagikDialer.exe`, and the suite's
`installer` scenario (`-Only installer -Installer .\MagikDialer.exe`) passed 7/7
- it unpacks the app into a chosen folder, fetches both video tools from the
stand-in URL, records the folder in the Apps entry, and its `-Uninstall`
removes the entry and keeps only `dialer.toml`. The scenario skips while a real
install stands, so the app was uninstalled first and reinstalled afterwards with
`install-windows.ps1 -SkipBuild`; the installed `dialer.toml` came through
byte-identical, and the installed backend reports the version in the repo.

### 0.2.5

The version moved to 0.2.5 in `src/cli.zig`, `windows\AssemblyInfo.cs` and the
`doctor --json` assertion in `tests/integration_test.sh`, `CHANGELOG.md`'s
`[Unreleased]` heading became `[0.2.5] - 2026-12-14`, and `MagikDialer.exe` was
rebuilt from that tree, so the installer's metadata and the backend it carries
agree.

The release itself: `release-notes/v0.2.5.md` holds the paste-ready body (the
whole `[0.2.5]` section with its heading dropped, plus the suite counts, which
this release's section does not carry), `README.md`'s tarball names are 0.2.5,
and `packaging/PKGBUILD`/`.SRCINFO` carry `pkgver=0.2.5`.

`v0.2.5` is tagged on `0f8ecca`; the release workflow (run `49384553819`) is
green and published the four tarballs and `SHA256SUMS`. Both Linux sums were
fetched from that release and pinned in `PKGBUILD` and `.SRCINFO`. `makepkg -f`
cannot run on this machine, so the AUR build itself is unchecked here. The
release body is the `## [0.2.5]` section from `release-notes/v0.2.5.md`, pasted
over the generated compare link on 2026-12-14 with the repository's stored
credential (the fork has only this one release; `release-notes/v0.2.4.md` and
the older upstream bodies were pasted on `ArchMagikXIII/MagikDialer` in the
next increment).

Verified on the 0.2.5 tree on 2026-12-14: `zig fmt --check build.zig src/`,
`zig build test` (147 passed, 4 skipped), the full Windows suite (203 passed, 0
failed, 3 skipped: the two microphone-name checks and the installer round trip,
which skips while an install stands), `windows/tcp-test.ps1` (100 passed, 0
failed, 3 skipped), and the page suite inside the Windows run (36 checks).

Caller ID: `account.caller_id` (new in 0.2.5) is what `displayName`/`From` use
through `Config.callerId()`; `REGISTER`'s `From`/`To`, the `Contact` URI and the
OPTIONS ping still use `localNumber()`, because those address the registered
AOR. `buildInvite` and `buildMessage` add `P-Preferred-Identity` when the key is
set. Moving `account.number` instead would have put the DID into `REGISTER`'s
`To` and changed the AOR, which is why the key is separate.

Checked on the wire with a throwaway UDP listener on a built binary
(`caller_id = "3527821543"`, `number = "102"`): the INVITE carried
`From: "102" <sip:3527821543@127.0.0.1>` and
`P-Preferred-Identity: <sip:3527821543@127.0.0.1>`, while `Contact` stayed
`sip:102@127.0.0.1:49969`. The installed `dialer.toml` on this machine now
carries `caller_id = "3527821543"` beside `number = "102"`, so calls from
extension 102 present that number.

The `Windows app` workflow has been red since run 29 (`13aeb3d`, 2026-12-08).
With the repository's stored credential the job log is readable, and run
`49386317295` (`4aaef5b`) failed exactly two checks: `the dialer received the
H.264 stream` (integration, 209 passed / 1 failed / 2 skipped) and `refused
call: the refusal was ACKed` (TCP, 99 / 1 / 3). All three things behind that
are fixed now:

- The log artifact was always empty. The suites write under `%TEMP%`, which on
a Windows runner is `C:\Users\runneradmin\AppData\Local\Temp`, while `runner.temp`
is `D:\a\_temp`; the upload named the latter and found nothing (`No files were
found with the provided path`). A `Stage the suite's logs` step copies both
`voipdialer-*` directories under `runner.temp` before the upload.
- `refused call`: the client answers the 486 with an ACK as it exits, and the
scenario killed the server immediately after, so the server never read the
request still in the socket and the line never landed. The scenario now waits
for it with `Wait-Log` (up to 5 s) before `Stop-FakeTcpServer`.
- `recv-video`: the fake server streamed the H.264 file once, a ~40 ms burst
0.3 s after the 200 OK, so a machine that had not yet bound its receive socket
lost all of it - reproduced here by running two suites at once, and invisible
in an idle run. `send_video` now repeats the file until the call ends.

Locally `windows/tcp-test.ps1` is 100 passed / 0 failed / 3 skipped and
`recv-video` passes both alone and beside a full TCP run. `CI` (Linux) is green
on `64891ac`.

Run `49392598448` (`a492433`) then showed the staging step working (a 157 KB
artifact) and the integration half green - 210 passed, 0 failed, 2 skipped,
including the H.264 receive - with `refused call: the refusal was ACKed` still
failing over TCP. The artifact answered it: the fake server logged `call
refused 486 Busy Here` and then `connection closed`, with no `ACK` at all, so
the wait added above was not the problem - the client never sent it. The UDP
receive loop drains the signalling queue before it exits (the 0.2.5 fix for
the same symptom), `rxLoopStream` did not, and the ACK is queued on Windows
rather than written. Every exit path out of `rxLoopStream` now drains it while
the stream is still open.

Run `49395166566` (`b54d200`) is the first green `Windows app` job since 2026-12-08:
unit 7 passed, integration 210 passed / 0 failed / 2 skipped, `windows/tcp-test.ps1`
100 passed / 0 failed / 3 skipped, and no `FAIL` line anywhere in the log. `CI`
(Linux) is green on the same commit. The machine here has been rebuilt and
reinstalled from that tree (backend and panel byte-identical to `dist`), and
`MagikDialer.exe` is repacked from it.

## Previous increment: an inbound re-INVITE is applied, not refused (complete)
## Latest increment: the Android handoff, and a gate for its bundled config

The Android build went to AVS/Anthony without its sources, so what could be
checked here is the artifact he has: `voipdialer-0.2.20.apk`, which contains a
`panel.html` of its own and a `dialer.toml` asset. Two things came out of that.

`packaging/android/check-bundled-config.sh` is the gate. It unpacks the asset
and compares it key by key against `dialer.toml.example`, so a build that
ships the maintainer's live password, or a value that drifted from the example,
fails instead of passing because a hand-written list of keys happened to match.
It ignores comments, blank lines, CRLF and ordering, prints key names but never
values, exits 2 on a file that is not a zip rather than calling it an APK with
no asset, and supports an `EXAMPLE_TOML` override so its own self-test can feed
it a changed default or an unknown key. `test-check-bundled-config.sh` covers
those cases in 23 checks and runs in CI; on the real APK it exits 1 naming 15
keys, including `account.password`.

The APK's `panel.html` is not a drop-in for the repository one. It talks to a
`Phone` JS bridge - `Phone.unrestricted`, `Phone.tail`, `Phone.inCall`,
`Phone.speaker`, `Phone.openBatterySettings`, and `mic`/`speaker` commands -
so the WebView needs an injected object before that page can drive the phone.
That contract is written down in `packaging/android/README.md` instead of
porting the page, because the Java service, `android_main.zig`,
`android_audio.zig` and the Android `build.zig` target are in no commit on any
branch, and no SDK/NDK/JDK here can rebuild or re-sign the APK.

### Verified

The gate self-test passes 23 checks on this tree and the real APK fails the gate
naming 15 keys. The Android app itself was not built or run: there is no
Android source, SDK or NDK on this machine.

## Latest increment: local call tones and a 40000-contact phone book (complete)

Two related complaints from real use: a call was silent until the far end
answered, and the panel only saw 500 of the cached phone book.

### Why it was silent

`placeCall()` blocks in the INVITE transaction until the final response, but
the media session — and with it the `pacat`/WASAPI playback pipe — is only
created after `200 OK`. A `180 Ringing` is a SIP message and the PBX sends no
early media, so nothing reached the speaker during the ring. Incoming calls
had the same gap: `180` went out, but the local output stayed quiet.

`Endpoint.startTone()` now opens the configured output itself and runs an
8 kHz/20 ms tone thread: 440 + 480 Hz at 12 % of full scale. `startRingback()`
uses `dial.ringback_on_secs`/`dial.ringback_off_secs` (default 2/4) and is
called before the INVITE transaction waits; `startRingtone()` uses 1/2 for an
incoming call. `placeCall()` has `defer self.stopTone()`, `clearPendingInvite()`
stops a ring on answer/decline/CANCEL, and both code paths stop explicitly
before `Session.start()` so the tone pipe and the call's playback pipe never
overlap. A missing output device logs one warning and the call goes on
silently; `audio.playback = false`, `dial.ringback = false` or
`dial.ringtone = false` skips the respective tone. Because it lives in the
endpoint, `call`, `ipc`, the daemon and both panels behave the same.

Two focused harnesses ran against the fake server with a stand-in `pacat`
that captured stdin. An unanswered outgoing call produced 3.02 s of audio,
1.98 s non-silent, peak 3960 (the expected 12 % scale). An incoming call to
the daemon produced tone runs of 0.00-1.00 s and 3.00-3.02 s, with 1.5-2.5 s
quiet: the 1 s on, 2 s off cadence, cut at the 3 s decline. The shell suites
run with `playback = false`, so they do not cover the tones themselves.

### The contacts cap

`ipcContacts()` stopped after 500 entries; that is the list the panels filter,
so a directory of 41010 entries looked smaller than the cache on disk. The cap
is now 40000, above the whole 41010-entry PBX directory short of its last
ten entries, rather than a working set that happens to fit a small exchange.
The 32 MiB fetch limit and the 8 MiB cache read were already large enough.

The panel suite writes a 40001-entry cache and asserts the page receives
exactly 40000 entries through the HTTP command/poll path. Raising the cap
exposed a second, silent cut: `readLoop()` in `panel.zig` stopped appending to
a protocol line at 1 MiB, so the `contacts` line arrived truncated and the page
got 24643 of 40000 entries with valid-looking JSON before it. The cap is now
`max_ipc_line` at 16 MiB, and a unit test feeds a 40000-entry line through the
dialer-to-panel pipe and asserts the last entry survives.

The real directory was measured, not estimated: a copy of this machine's
41010-entry `contacts.jsonl` in a throwaway data dir, `ipc` answered
`contacts` with 40000 entries in a 2400935-byte line (2.29 MiB, read in 1.09 s
including startup), and the same through `panel` was a 2401205-byte poll body
in 7 ms over loopback. 16 MiB leaves about 7x headroom over the whole PBX
directory. A fresh `contacts sync` against the PBX was not run: the installed
config still points at the `https` URL that does not answer on 8089, and the
measurement above needed only the cache.

The page itself drew one `<li>` per entry, so a full directory would build
40000 rows on every poll. It now renders the first 200 matches, says
`first 200 shown` and reveals a `show more contacts` button for the next 200;
a search resets it, and a fresh `contacts` snapshot does too.

That function now has coverage: `tests/panel_js_test.js` reads
`gui/panel.html`, parses its one inline script, checks that all 55 element ids
the script reaches for exist in the markup, and runs `renderContacts()` under
node with a stub DOM - 1000 contacts render 200 rows with the button visible,
the next page 400, a search of 11 matches renders 11 with the button hidden, a
short book renders all 50, and a contact name and number are escaped.

The same harness now drives the rest of the rendering: the inbox draws one row
per conversation with its unread badge and escaped peer, and says so when a
search matches nothing; an open thread shows in/out bubbles, a pending message,
the empty state, the summary and a busy `ai` button, scrolls to the newest
message, and leaves a reader's scroll position alone when the content did not
change. The settings form is built from `ROWS`: 53 fields and 8 section
headings, a password input for `account.password`, an unchecked checkbox for a
false value, the stored `opus` choice selected, a capture field whose datalist
holds `system default` and the dialer's device, an escaped value, and the
config path. Its rebuild guard is pinned by changing a value without bumping
`settingsGeneration` and asserting the old form survives. The calls list draws
one row per call with its direction, status, length, talk split, turn count and
summary, puts the words a search matched in `<mark>` on the transcript line it
found them on (escaping that line piece by piece, so a `<` in it stays text),
and labels each transcript button with its call's id; `markWords` is checked on
case, several words, markup inside a match and overlapping matches. The
transcript above the list names the open call's peer, falls back to the id for a
call that has left the list, and closing it clears both. The protocol side is
covered too: `handleLine` hands a `state` line to `applyState`, a `settings`
line bumps `settingsGeneration` and fills the form's state, a new `contacts`
snapshot starts the list at the first page again, a transcript for a call that
is not open is dropped, a thread reply for another peer does not replace the
open thread, a message the dialer stored stops being pending, sync and summary
report started/done/failed with the counts and warnings they carry, `ready`
re-asks for settings and the lists, and an unknown line is ignored. Small
targets pinned by name: `resolveComposed` maps an exact contact name to its
number but not a partial one, `typeKey` appends while idle and sends `dtmf`
mid-call, and `sendSms` trims the draft, queues it, clears the box, and does
nothing without a peer or with blank text. The interaction layer is exercised
with a stub document: `switchTab` lights its own nav button, hides the other
sections, asks for the lists (or the settings on setup, or the conversations on
messages when none is open) and redraws; `wire()` attaches a handler to every
control on the page and those handlers are fired - a pad key types, Enter in
the number field dials, backspace removes a digit, a transfer target is sent
and cleared, sync disables its button and asks, `show more contacts` adds a
page, a phone book row fills the dialler and returns to it, both searches wait
for a pause and send on it (and at once on Enter), a typed contact name opens
its number, the summary button sends once and not twice, the transcript button
opens and then closes its call, the global key handler types only on the dial
tab outside a field, `save` sends every field with a checkbox as its state, and
rescan and the mic test send theirs. `poll()` runs against a stub `fetch` and
`setTimeout`: the first reply asks for settings and the lists, the URL carries
the last sequence with `cache: no-store`, the state and the lines in the body
are applied in order and the page drawn once, the next poll is 350 ms away, a
`reset` re-asks for the snapshots and the open thread, a 503 counts a failure
and retries with a longer delay, the fourth failure warns (once) and does not
draw, forty-one stop polling, and a reply after a failure clears the count and
returns to the live delay. 157 checks, run by CI. Deliberately
breaking `CONTACT_ROWS` to 0, renaming `id="morecontacts"`, dropping the
rebuild guard, forcing every bubble to `in`, removing the scroll-to-bottom,
un-escaping an unsearched match line, making the transcript header ignore the
row, dropping the `wrap` class from a matched call, showing a stale transcript,
leaving a stored message pending, skipping the contact-name lookup, typing
mid-call instead of sending `dtmf`, no longer hiding the sections on a tab
change, not asking for the conversations on the messages tab, sending a
checkbox as its value in `save`, keeping the failure count after a good poll,
or ignoring a `reset` each make it fail, so it is not just a
smoke run. The page in
a real browser was still not looked at.

Correction, 2026-12-14: this machine *does* have a browser —
`/usr/bin/brave-origin` (Brave Origin 159.1.101.63, Chromium 159) — and the
earlier "no browser of any kind" came from asking `command -v` about
`firefox`, `chromium`, `google-chrome` and friends, none of which is the name
it installs under. See "The browser panel, looked at" below.

The QML panel had no check of its own logic, although `gui/shell.qml` holds
the same kind of code behind its bindings. `tests/qml_js_test.js` lifts the
root item's 41 functions out of the file and evaluates each as an expression
inside `with (scope)`: the root properties are a stub object, so `notice = ...`
lands on the stub exactly as a QML property write would, and `inCall`,
`dialing` and `busy` are getters over `callState` the way the `readonly`
bindings are. The extraction brace-matches the body while skipping strings,
comments and regular expressions, the last because `escapeHtml`'s
`replace(/"/g, "&quot;")` would otherwise look like the start of a string.
184 checks: escaping and `markWords` (the accent span, every occurrence, a
case-insensitive match that keeps the transcript's own text, escaped markup);
`clock`, `fmtTime`, `fmtDay` and `fmtDuration` against a stub `Qt`;
`settingValue`, the device picker, `setSetting` replacing the map instead of
mutating it, the bool toggle, the choice cycle and `saveSettings` sending the
whole map only once the settings arrived; the dial pad (a digit appends, a key
mid-call is a `dtmf` tone, backspace, an empty number is not called), hangup,
swap and a trimmed transfer that clears its field; the tabs and the three
refresh commands, including an inbox and a calls search; `resolveComposed`,
the composer, `sendSms` queueing a draft and clearing it, `dropPending`, and a
summary asked for once; `toggleCall` opening and closing a transcript;
`probeMicrophone` and `quitPanel` guarding their second call; the position
clamp against the card and window size, a saved file read once, a mangled one
left in the corner; and every line `handleLine` accepts - state (including a
waiting call keeping the banner and a finished call refreshing), settings,
contacts, threads and history, a transcript for another call dropped and an
empty one explained, the probe, a stored message no longer pending, sync and
summary, `ready`, `incoming_call`, `message`, `message_sent` with and without
delivery, `message_failed`, and the eight events that only set a notice.
The dialer process's lifetime is covered too: the restart decision used to sit
in `Process.onRunningChanged`, where nothing without a session could reach it,
so it was lifted into `dialerStarted()` (refresh the lists, restart the
health timer) and `dialerStopped()` (stop that timer, show the dialer as down,
then reboot it, quietly after a save, not at all while quitting, and never
more than five times in a row before giving up and naming the binary).
Deliberately dropping `|| waiting`, not reloading an open thread on a message,
keeping a stored message pending, ignoring the calls search, unclamping the
right edge, or answering a transcript for another call each make it fail, as
do dropping `healthyTimer.stop()`, the `quitting` return, the budget's limit,
the cleared `reloading` flag, or the handler's call to `dialerStopped()`.
The items themselves - layout, the timers, the position file - are still only
exercised by `gui_smoke.sh` over a real display.

### The browser panel, looked at

The QML panel was not the only frontend nobody had *seen*. `gui/panel.html` is
one inline script with no build step, so `tests/panel_test.sh` covered its HTTP
API and `tests/panel_js_test.js` covered the script against a stub DOM, but
neither drew the page. That gap closed on 2026-12-14 because this machine has
Chromium after all (`/usr/bin/brave-origin`, Brave Origin 159.1.101.63,
Chromium 159); what had been checked was `command -v firefox`, `chromium`,
`google-chrome` and the other usual names, not the one Brave installs under.

`tests/panel_browser_test.js` (24 checks) starts the built binary's `panel`
subcommand against a scratch config with `register = false` and drives headless
Chromium over `--remote-debugging-pipe`: nothing to install, no npm package, no
HTTP debugging port, just node's `child_process` and NUL-separated JSON on fds
3 and 4. It requires the page to load with the account and server in its
header, `not registered` for a dialer that never registered, twelve keys on the
dial pad, every tab to switch and hide the other four, the setup form to show
the port the dialer was started with, no sideways overflow at 320, 390 and
412 px, the card to go full-bleed at 390 px and to stay at its 400 px maximum
in a wide window, and it writes a screenshot per tab into a temp directory.

What was seen, at 532 px and at 390 px: the dark card with the account line
`1001 · 127.0.0.1`, a red `not registered` pill top right, five tabs with the
active one raised, the number field and the 3x4 pad, a full-width blue `Call`
button with the backspace key beside it, and `not registered` again at the
bottom. Setup showed `test mic` and `rescan`, the config path and the server
form filled from the running config (host `127.0.0.1`, port from the scratch
file, transport `udp`, `Register` unchecked, `Verify TLS` checked).

Measurements from the same runs: `document.documentElement.scrollWidth` equal
to `clientWidth` at 320, 360, 390 and 532 px; the card 400 px wide and centred
(left 66 px at 532) above 400 px, and exactly the viewport width with no side
margin at 320, 360 and 390 px, the number field inset 15 px either side. Five
deliberate breakages each made it fail: not hiding the other panes, a 300 px
card, an added `min-width: 500px`, a header without the domain, and a pad key
removed. Without a browser or without a build the script prints a skip and
exits 0.

### A call placed from the browser page

Drawing the page is not the same as driving it. The last section of
`tests/panel_browser_test.js` starts `tests/fake_sip_server.py` on the scratch
config's SIP port (with `[audio] enabled = false`, so the box needs no sound
card), clicks `1002` on the pad, clicks `Call`, and waits for the page's own
state to say an active call is up. Every hop is real: the DOM handler posts to
`/api/command`, the panel writes `call 1002` to the dialer's `ipc` stdin, the
dialer sends an INVITE over UDP, the fake server answers 200 OK with SDP, the
state snapshot comes back through `/api/poll`, and `renderDial()` repaints.

What it asserts: the pad types `1002` into the number field, an idle
unregistered dialer says `not registered`, the fake server logs
`INVITE answered` after the click, `#callinfo` reads `1002 · 00:0…`, the Call
button is replaced by End with Mute/Hold/Record and the transfer row shown,
Mute makes the button `on` and adds `muted` to the call line, and End returns
the page to `not registered` with the server seeing the BYE. The in-call
screenshot taken here is at 390 px and shows `1002 · 00:00 · muted · rec`, the
pink End button where Call was, and the three in-call buttons.

The five new breakages each made it fail: End not sending `hangup` (no BYE,
page never idle), Call sending the wrong number (`10029` in the call line),
dropping the muted flag from the call line, keeping End hidden during a call,
and a pad key that leaves the field empty. The call section skips - and says
so - when `python3` is missing; the drawing checks above still run.

### A call placed from the QML panel

The browser page had a real call driven from its pad; the QML panel only had
the compose-field clicks in `gui_smoke.sh`. The panel now reports the dial pad
keys and the Call/End button centre in its layout line alongside `callstate`,
and reprints that line whenever the call state changes, so the smoke test can
click `1 0 0 2` and Call at the places the panel itself reports instead of
carrying a copy of the layout. The in-call hold/record and transfer rows push
the button down (its centre moves from y=403 to y=499 in the test run), so the
test reads the new line back before clicking `end call`.

Against `tests/fake_sip_server.py` on the scratch config's port, the new
section checks that the fake server listens, that the panel starts, that
clicking Call answers an INVITE to `1002`, that the panel reports
`callstate=active`, that clicking the same button sends the BYE, that the
panel returns to `callstate=idle`, that the panel closes, and that its log has
no QML errors - nine new checks, 20 in all, all passing. Dropping the pad's
keystrokes made four checks fail (no INVITE) and making Call dial instead of
hang up made the two hang-up checks fail. The call section skips when
`python3` is missing; it writes screenshots that were not inspected this
round.

### Verified

`zig build`, `zig fmt --check`, 141 unit tests, integration 139, TCP 124,
panel 88 and stress 3 all pass on this tree, as do the 157 checks in
`tests/panel_js_test.js` and the 184 in `tests/qml_js_test.js`, and
`gui_smoke` passed 20 of 20 (including the call from the pad), and
`tests/installed_panel_test.sh` passed 11 of 11 on the installed copy
(`./install.sh`, ReleaseSafe): named config loaded, the baked binary spawned
as the dialer, layout reported on the Dial tab, a killed dialer replaced by a
different process, nothing left behind and no QML errors, and
`tests/panel_browser_test.js` passed 24 of 24 in headless Chromium 159 on the
built binary, including a call placed from the page against the fake SIP
server.

## Latest increment: an inbound re-INVITE is applied, not refused (complete)

Every in-dialog re-INVITE used to be answered `488 Not Acceptable`, whatever
it offered. Hold/resume and session refreshes were only ever sent by us, so a
remote hold, a resume from the far end, or a PBX moving the media address
mid-call all looked like a failed call to the other side.

### Only the dialog we own

`reinviteTarget()` claims an INVITE when its Call-ID and To tag equal a live
dialog's, before the busy check, so a re-offer does not race the call-waiting
slots. Both the active call and the one parked behind it are live, so either
can be addressed; `dialogClaimed()` is the whole rule (Call-ID plus our To
tag) and has a unit test of its own.

### What is taken from the offer

The call's codec is settled (the codec object and the media threads are
built around it), so an offer that no longer contains it is refused by
`offerKeepsCodec()` instead of being rebuilt mid-call. Otherwise
`Session.sdpAnswer` produces the answer
we send, `Session.retarget()` moves `remote_audio`/`remote_video` to the
offer's address and port without touching the sockets or threads, `sendonly`
and `inactive` mark the call held, `sendrecv` resumes it, an echoed
`Session-Expires` re-arms the timer with us as refresher, and the Contact
header replaces `dlg.target_uri` (RFC 3261 12.2.1.2). The 200 goes out through
the same `buildResponse` as an answered call, so it carries Contact/Allow.

### Glare: two re-INVITEs at once

`reinviteOnce()` wraps our own re-INVITE transaction in the
`reinvite_pending` atomic. An in-dialog INVITE that arrives while it is set
cannot be applied without crossing offers, so `handleReinvite()` answers
`491 Request Pending` (RFC 3261 14.1). On the other side, a `491` returned to
our re-INVITE is not a failure: `reinvite()` waits a random 2.1-4 s and sends
a fresh transaction with the next CSeq. The wait runs on the thread that
asked for the re-INVITE (the command thread, or the pump for re-anchoring and
session refresh), never on the RX thread, so incoming signalling is still
read while it waits.

### A refused re-INVITE says why

A re-INVITE that does not end in 200 used to print one generic line, so a
call the far end had already ended (`481`), an offer it cancelled (`487`) and
one it never answered (the transaction timeout, or a `408`) read the same.
`reinvite()` now names the cause: `408`/timeout and `487` say the call is left
as it was, `481` says the dialog is gone, and a retry that comes back `491`
again says the far end never gave way. `reinviteTry()` reports the timeout so
the caller does not also print the error name, and `toggleHold()` no longer
adds its own "rejected: CallRejected" line on top.

### A refused INVITE is ACKed

Only a `200` was ever acknowledged. Every other final answer to an INVITE we
sent - `486 Busy Here`, `487`, `488`, `491`, and the `401`/`407` challenge
that starts an authenticated call - was left unacknowledged, though RFC 3261
17.1.1.3 makes that ACK part of the INVITE transaction. Over TCP the far end
simply gave up; over UDP it retransmitted the refusal until its timer F
fired, and with it the whole transaction stayed open. `transact()` now sends
the ACK itself, before it hands the response back, so every caller (initial
call, re-anchor, hold/resume, session refresh) is covered by one change.
`ackRefused()` copies the INVITE's header block and rewrites only what differs
for a non-2xx ACK: the request line becomes `ACK`, the CSeq method becomes
`ACK`, and the To tag comes from the response. The Via branch and the CSeq
number stay the INVITE's, which is what makes it the same transaction; a new
branch (what `buildAck()` does for the 2xx case) would be wrong here. The body
and its `Content-Type` are dropped and `Content-Length: 0` is sent instead.

### Checking hold on a real PBX

Everything above is exercised against the fake servers, which answer the way
the RFC says they may. A PBX is worth a pass by hand, and these are the
things to look at:

- `hold` then `status`: the far end's `200 OK` should carry SDP, and the call
  shows `held: yes`. A `488` here means the PBX refused the
  `a=sendonly` offer, which is the PBX's policy, not a parse failure.
- The far end answers with `a=recvonly` (normal) or `a=inactive` (PBX-side
  hold): both are accepted. This side stops sending as soon as `hold`
  succeeds either way; it does not follow the answer's direction.
- `resume`: the re-offer is `a=sendrecv` and the audio path has to come back
  on both channels. A PBX that keeps its own hold instead answers `200` with
  `a=sendonly`, and this build still marks the call resumed.
- While held, incoming RTP is counted (`media: in ...`) but played and
  recorded as silence, so a PBX that holds by playing music-on-hold is not
  heard and the MOH does not land in the recording. Conversely, the peer we
  put on hold hears silence from us, not MOH: the music has to come from the
  PBX, which only happens when the PBX, not this dialer, is doing the
  holding. Both halves are covered automatically now (see the integration
  case below): the fake server counts the client's RTP across a hold, and the
  recorded right channel has to go silent and then come back.
- A `491` to `hold` retries after 2.1-4 s with a new CSeq; if it keeps
  coming back, the far end never released its own re-INVITE and the call is
  left as it was. A `491` to a session refresh does the same, so a refresh can
  lose the glare race without losing the call.
- A refused call (`486 Busy Here`, say) is ACKed by the INVITE transaction
  itself, not by the ACK that follows a `200`, so the PBX stops retransmitting
  the refusal.
- With a session timer running, the refresh is an in-dialog re-INVITE that
  repeats the current direction (`sendonly` while held), so a long hold is
  not dropped by a timer in either direction.

### Verification (2026-12-07)

- `zig build`, `zig fmt --check src/` clean.
- `tests/tcp_test.sh`: 124 checks, 0 failed. The fake server sends a
  `sendonly` re-INVITE two seconds into a call, ACKs the 200 and logs it; the
  checks cover the accepted hold, the SDP answer, `held: yes` in `status`, and
  that a later BYE still ends the call normally. Three more send an offer
  with only Opus on a PCMU call: it must come back `488`, be logged, and leave
  the call up. Eight drive glare: the server drops the connection, then crosses
  the re-anchor re-INVITE with one of its own. The caller answers that `491`,
  waits, retries with a new CSeq, and the retry re-anchors the call. Six
  more refuse the re-anchor with `487`: the client names the cancellation, the
  re-anchor is reported failed, and the call stays up until BYE. A last case
  (`IGNORE_REINVITE=1`) swallows the re-anchor re-INVITE entirely: the
  transaction has to run into its 8 s timeout, print `re-INVITE timed out: no
  answer`, report the re-anchor failed with the error name and not claim the
  call was re-established, with the call still active, unheld and BYE-able.
  Ten more (2026-12-08) answer a 4 s `SESSION_TIMER`, so the caller's refresh
  fires two seconds into the call, and `REFRESH_GLARE=1` makes the server
  withhold that refresh and cross it with a `sendonly` offer of its own. The
  caller signs its own offer as pending (`re-INVITE refused as glare (ours is
  pending)`), so the far end's offer is refused `491`; the server then answers
  the withheld refresh, ACKs it, and retries its hold 1.5 s later, which the
  caller accepts. `status` says `held:       yes`, the timer keeps refreshing
  the now-held call over the same connection (`caller's re-INVITE
  (sendonly)`), nothing times out, and BYE still ends the call.
  Nine more (2026-12-08) refuse the caller's `sendrecv` session refresh once
  with `491` (`REFRESH_491=1`), the far end's own offer being in flight: the
  client logs `re-INVITE glare: retrying in`, waits the random 2.1-4 s, and
  retries with a higher CSeq, which the server accepts and logs as `caller's
  re-INVITE (sendrecv) cseq N`. No `session refresh failed` is logged, the
  re-armed timer sends at least one further refresh, `status` still says
  `state:      active` without the hold, nothing expires, and BYE ends it.
  Refusals are checked for their ACK too (2026-12-08): the fake server now
  records the CSeq it refused and logs `ACK for the refused INVITE (cseq N)`
  when an ACK with that number arrives, and the cases assert it for the `487`,
  both glare `491`s and the refused session refresh. Seven more make the glare
  permanent (`REFRESH_491=99`): the refresh and its retry are both refused, the
  client says `re-INVITE still colliding after the retry`, backs off with
  `session refresh failed: CallRejected; retrying in a minute` instead of
  hanging up, ACKs both refusals, and the call is still active and unheld when
  BYE ends it. Five more (`REJECT_CALL=486`) refuse the call outright: the
  command exits non-zero, prints `call rejected: 486 Busy Here` and `call
  rejected by the far end`, the refusal is ACKed with the INVITE's own CSeq,
  and no dialog is ever reported.
- `tests/integration_test.sh`: 135 checks, 0 failed. Once the waiting
  call is answered and the first one is parked, the fake PBX sends a
  `sendonly` re-INVITE inside that parked dialog; the checks are that it was
  sent, answered `200` rather than `488`, and applied (`re-INVITE accepted:
  call on hold`), with the existing resume check still passing.
- `tests/integration_test.sh`, hold audio (9 of those checks): a call is held
  for two seconds through `ipc` (which has `hold`, the call loop does not)
  while the fake server streams its tone and a stand-in `parec` keeps a real
  outgoing stream going. `COUNT_CLIENT_RTP=1` makes the server drain its
  media socket once per packet and log the count at the `sendonly` offer, the
  `sendrecv` resume and the BYE: 273342 frames before the hold, 54 in the two
  seconds of it (the stand-in microphone runs unpaced, so those are only the
  frames in flight when the offer arrived), 49868 after the resume. The
  recorded right channel has a 2.0 s stretch under the silence floor between
  two stretches of tone, which is the hold. The case also checks the
  `sendonly`/`sendrecv` re-INVITEs, `call on hold`/`call resumed`, and that
  the state line the panel reads carries `"held":true` and then
  `"held":false` - the text `status` output is checked in the TCP suite
  instead, because `ipc status` only forces a state snapshot.
- `tests/integration_test.sh`, held session refresh (5 of those checks): the
  client offers `Session-Expires: 1800`, so the fake server answers
  `SESSION_TIMER=4;refresher=uac` and echoes it on every in-dialog re-INVITE,
  which is what re-arms the timer. The client refreshes at half the interval,
  so the case sees `sendrecv` (the refresh before the hold), `sendonly` (the
  hold) and another `sendonly` (the refresh while held, which repeats the
  direction instead of resuming the audio), with no `session timer expired`
  and a normal BYE at the end.
- `tests/integration_test.sh`, the non-2xx ACK (12 new checks, 2026-12-08):
  the fake UDP server can turn a call down (`REJECT_CALL=486`) and now
  retransmits a non-2xx final response every 500 ms until the ACK arrives, the
  way RFC 3261 17.1.2.2 has a UAS do. The refused call exits 1, prints `call
  rejected: 486 Busy Here`, and the server logs `ACK for the refused INVITE
  (cseq N); retransmissions: 0` with no retransmission at all. The same ACK
  inside a dialog is covered by `REFRESH_491=1` with `SESSION_TIMER=4`: the
  refresh is refused `491`, ACKed, retried with a higher CSeq (`72359 ->
  72360` in the run below), never expires and still ends with a BYE - so the
  retry path and the ACK are both exercised over UDP, not only over TCP.
- `zig test src/main.zig -lc`: 139 tests (2 new: `dialogClaimed` accepts only
  the matching Call-ID and our To tag, and `offerKeepsCodec` rejects an offer
  without the settled codec or without audio).
- `tests/gui_smoke.sh`: 11 passed, 0 failed. It no longer carries a copy of
  the layout: with `VOIPDIALER_PANEL_LAYOUT=1` the shell prints
  `voipdialer-panel-layout` (card, tab row, compose row, probe) through
  `printLayout()` and again on every tab change, and the test reads those
  coordinates. Two new checks cover that report. The probe slice was also
  narrowed to 60 px: at 110 px it caught the button label, which sits a
  subpixel differently after the compose row collapses, so a correct Escape
  still looked like a failure. The pointer is parked off the panel before
  every capture, since hovering the button tints it. One check types `1002`
  into the open compose field and waits for the probe slice to change from
  the placeholder text, then Escape still collapses the row.
- `tests/panel_test.sh` 73/73 and `tests/stress_test.sh` 3/3 unchanged.
- The whole suite was re-run on 2026-12-08 after the hold-audio and timer
  cases: `zig test src/main.zig -lc` 139/139, integration 123/123, TCP 100/100,
  panel 73/73, stress 3/3 (180 calls, 0 aborted).
- The TCP suite was re-run again the same day after the refresh-`491` case:
  109/109. The change is in `tests/fake_sip_tcp.py` and `tests/tcp_test.sh`
  only, so the UDP integration, panel, stress and unit suites were not
  re-run; the binary was rebuilt (`zig build`) before the run.
- After the non-2xx ACK landed in `transact()`, the whole suite was run
  against a rebuilt binary: `zig fmt --check src/` clean, `zig test
  src/main.zig -lc` 139/139, integration 123/123, TCP 124/124, panel 73/73,
  stress 3/3 (180 calls, 0 aborted). The ACK fix is exercised through the
  fake servers rather than only by reading the code: the refused-call case
  shows the ACK going out with the INVITE's CSeq, and the `487`/`491` cases
  show it after a refusal inside a dialog.
- Both suites were run again after the UDP knobs landed: integration 135/135
  (12 new) and TCP 124/124. The unit, panel and stress suites were not
  re-run for that change; it touches the two fake servers and the integration
  script only.
- `tests/gui_smoke.sh` was run again on 2026-12-08 while cutting the tag -
  11 passed, 0 failed, no skips - so the panel was driven, not just compiled.

### A real phone book, not a test fixture

- The first real PBX the dialer was pointed at (`10.0.0.145`, UDP, one
  extension) registers and calls, and its phone book is a single JSON document
  of 41010 entries, 5.3 MB, served over plain HTTP on the LAN. Three things
  only showed up against data that size:
  - `contacts sync` refused it: `http.GetOptions.max_bytes` defaults to 4 MiB,
    which is below that directory. The contacts fetch now asks for 32 MiB
    (`contacts_response_max` in `src/cli.zig`), in both the command and the
    panel job.
  - Listing the cached book took 12 s in a `ReleaseSafe` build (50 s in a
    Debug one). `appendEntry()` dropped duplicate numbers by scanning every
    entry already collected, so 41010 entries meant 840M case-insensitive
    comparisons. The scan is now a `std.HashMap` keyed on the number with a
    case-insensitive context (`dedupeByNumber`), run once per parse and once
    per cache load; listing is 0.26 s and the import went from 34 s to 2 s,
    with byte-identical output before and after (`cmp` on two listings).
  - The phone-book URL in the config had `https`, but the PBX serves it over
    `http`: `https` to `10.0.0.150:8089` fails to connect and `http` answers
    200. The comment about a self-signed certificate was wrong for this box.
- A six-second call to voicemail (`*97`) connected and recorded: the peer's
  audio is on the recording's right channel (rms 2998, peak 27004 over 5.7 s),
  so signalling and the inbound media path work through this network. The left
  channel was silent in that run; it turned out the capture source was muted
  rather than missing, which is corrected below.
- Nothing about the account is in the repository: `dialer.toml` is ignored,
  and only the file on this machine carries the password.
- Suites after the contacts change: `zig fmt --check src/` clean, unit 140/140
  (one new test: a number listed twice is kept once and the first line wins),
  integration 135/135, panel 73/73.

### Hold and DTMF on that PBX

- A call to voicemail (`*97`) was held and resumed through the `ipc` channel,
  and the PBX accepted both re-INVITEs: the log reads `call on hold` and then
  `call resumed`, with `held` going true and back to false in the state
  events, and no error or warning in the session. So hold works against this
  box, not just against the fake server.
- DTMF is the one thing the dialer sends that leaves no trace: nothing is
  logged, and there is no `tcpdump` here (and not root), so the send was
  checked with `strace -f -e trace=sendto -xx` on the dialer's own process.
  Four digits went out as twelve RFC 2833 packets - three per digit, lasting
  160, 320 and 480 ms - payload type 101, in a contiguous sequence, addressed
  to `10.0.0.145:12750`, the media port from the PBX's SDP answer. What that
  proves is the client's side: the events are built and sent where the PBX
  asked for them. That the PBX then acted on them is still unproven, because
  DTMF has no response in RTP and this box has no way to hear the far end.
- The asterisk echo test (`*43`) was tried first as a way to hear the tones
  come back, and it connects, but its recording carries no DTMF: Asterisk's
  `Echo()` returns audio, not `telephone-event` frames. A Goertzel scan of the
  recording's right channel found no tone at all, and the same scan reads a
  synthetic DTMF tone correctly, so the absence is real rather than a broken
  detector. Don't use `*43` to check DTMF.

### Both directions of a real call

- The earlier conclusion "this box has no capture source" was wrong. PipeWire
  lists `alsa_input.pci-0000_05_00.6.analog-stereo` and it is the default
  source, but it was muted: `pactl get-source-mute` said `Mute: yes` and
  `parec` recorded 4 s of pure zeros. Unmuting it and setting the source
  volume to 40 % gives rms 4197 with no clipped samples; at the full 100 % it
  clipped (rms 18582, peak 32768).
- A call to the maintainer's mobile (`352-205-2062`) was placed before and
  after that change. Before it, the call connected and their audio arrived
  (right channel rms 1369) while ours was silent. After it, both directions
  carry audio: left rms 4826, right rms 1533 over 10.7 s of a connected call,
  and the far end hung up first, which arrived as a `remote_hangup` event and
  took the state back to `idle`. So outbound media, inbound media and a
  far-end BYE all work through this PBX, not just through the fake servers.
- The transmit side still peaks at full scale in that recording, so the source
  level is worth lowering further (or the client's own capture gain checked)
  before relying on a call sounding clean at the far end.

### A call the panel can see

- Pressing Call in a panel did nothing visible until the call connected. The
  frontends were not at fault: both already draw `calling <peer>`, and the
  Quickshell button already turns into `end call`, when they receive a
  `dialing` state. None ever arrived. `placeCall()` sets `state = .dialing` and
  then waits for the final response inside the `ipc` loop's own thread, and the
  state line is written at the top of that loop, so the line was not produced
  until the call was up or had failed. On this PBX that wait is 15 s for a
  mobile, and it can be the full `dial.ring_timeout_secs` (45 s) for a number
  nobody answers.
- The fix is in the `call`/`dial` command of the `ipc` loop: a full state
  snapshot with `state` set to `dialing` and the resolved number as `peer` is
  written before `placeCall()` is entered, and `force_state` makes the loop
  emit the real state afterwards, so a failed call clears the line instead of
  leaving the panel on `calling ...` forever. `ipcState()` grew an optional
  override for this (`ipcStateLine()`); the snapshot carries every other field
  so the frontends never blank one.
- Verified rather than assumed: `tests/panel_test.sh` gained a check that the
  dialing line arrives with `"registered":true,"peer":"1002"` before the
  active one (74/74), `tests/gui_smoke.sh` still passes 11/11 against the new
  build, and a live call to `*97` on this PBX now logs
  `"state":"dialing",...,"peer":"*97"` and then `"state":"active"`.
- The panel was then watched for real: a call placed from the Quickshell
  panel shows `calling <number>...` in the footer and the Call button turns red
  `end call`, so the feedback is there on screen and not just in the stream.
- Cancelling grew out of the same finding. The hang-up was queued behind the
  blocked loop, so pressing `end call` during a ring did nothing until the
  call resolved - 45 s on a number nobody answers. `LineReader` now has an
  optional per-line hook that runs on the input thread, and `ipc` points it at
  `Endpoint.requestCancel()`, which only raises an atomic flag; the INVITE
  transaction polls it, sends `CANCEL` and returns `error.Cancelled`. The
  check is gated on `state == .dialing`, because a hold or a session refresh is
  also an INVITE and must never be cancelled from there, and `placeCall()`
  clears the flag on entry so an old hang-up cannot kill the next call.
- The fake UDP server rings without answering while a control file named by
  `NO_ANSWER_FLAG` exists (a file, not an env var, so one server can be
  toggled mid-run), keeps the transaction open in its single-threaded loop, and
  answers `487` to the stored INVITE when the `CANCEL` arrives. The panel
  suite rings a call, cancels it, checks the state is back to idle and the
  `487` was sent, then places and ends an ordinary call to prove nothing was
  left stuck: 80/80.
- Mistake worth not repeating: a second `qs -p gui/shell.qml` exits when a
  panel is already running, so clicks and keystrokes aimed at it landed in the
  user's live panel instead. Close any running panel before driving the GUI by
  hand, and check with `ps -eo pid,args | grep 'qs -p'` that the one being
  clicked is the one just started.
- `~/.local/bin/voipdialer` is the released 0.2.2 with the dialing fix
  installed from `zig-out/`; the cancel fix needs a rebuild and reinstall
  before the installed panel has it.

### Texts the server accepts but never delivers

- Reported as "texts send but they don't receive". The dialer was not lying
  about the send: the `MESSAGE` went out and the PBX answered. It was lying
  about the word *delivered*, which it printed for any 2xx.
- What this PBX actually answers was taken off the wire with `strace -f -e
  trace=recvmsg,recvfrom -s 500 -xx`: `SIP/2.0 202 Accepted`, `Server:
  FPBX-17.0.33.2(22.11.0)`, `Content-Length: 0` and no body. RFC 3261 21.3
  makes that "accepted for processing", not a delivery receipt, and Asterisk
  returns it for a text it will not route; `200 OK` is what a handled one gets.
- A text to our own extension (`102`) is the clean experiment: it was accepted
  `202` and never came back as an incoming message, so nothing on this server
  looped it to the registration. `calls.jsonl` shows the same shape for the
  real ones - texts to mobile numbers (`352...`), and PSTN SMS needs an SMS
  gateway or an SMS-capable trunk on the PBX, which this FreePBX does not have
  for a plain SIP `MESSAGE`. Extension-to-extension texts need a message
  context (Asterisk 20+ `message_context` on the endpoint, or a dialplan route
  that calls `MessageSend`); without one the text is accepted and discarded.
- What the PBX needs, from Asterisk's own `res/res_pjsip_messaging.c`:
  `context = S_OR(endpt->message_context, endpt->context)`. With no message
  context the text is pushed into the endpoint's *call* context, and FreePBX's
  dialplan handles calls, not messages, so nothing routes it. The fix is the
  extension's Advanced -> Message Context set to a custom dialplan context
  that calls `MessageSend(<device>, ${MESSAGE(from)})`; PSTN numbers need a
  trunk whose provider carries SIP `MESSAGE` (many expose REST APIs instead).
  Both are server settings, so nothing in this repo can turn them on.
- The live probe of that was cut short: this machine left the `10.0.0.0/24`
  network mid-run (`wlan0` now `192.168.1.228`, `ping 10.0.0.145` 100% loss,
  registration `Timeout`), so the 202 evidence here is from when it was
  reachable.
- Fixed on our side: `logMessageVerdict()` distinguishes the two, so a `202`
  reads "accepted by the server (202, not a delivery receipt)" and only a
  `200` says delivered. The panel still reports the text as sent, which is
  true. Making a server deliver is a PBX configuration question, not a client
  bug, and `README.md`'s limitations now say so.
- The verdict alone still left the reader to work out the setting, so the
  first `202` of a run is followed by one line naming it ("give the endpoint a
  message context"). It is a container-level flag rather than a per-peer one:
  the cause is the server, and repeating it under every send is noise. The
  self-check in `README.md` is the experiment above turned into a command -
  text your own extension and see whether it returns as an incoming message.
  It cannot tell "no message context" from "routes nowhere", but it does
  separate a server that delivers from this one.

### A caller ID that is not the extension

- Calls from this PBX did not present the number its texts did. The dialer was
  not sending two identities: both the INVITE and the MESSAGE carried `From:
  "Sean" <sip:102@10.0.0.145>`. FreePBX derives the caller ID of a call from
  the outbound request's From user when the extension's **Outbound CID** is
  empty, while the SMS side used the trunk's DID, so only the call looked
  wrong.
- Registration must stay on `102` (the AOR the server knows), so the fix is a
  second identity rather than changing `account.number`: `account.caller_id`
  feeds the From user of the initial INVITE and MESSAGE and the dialogs we
  place (re-INVITE, ACK, BYE, REFER), while REGISTER and the Contact URI keep
  `localNumber()`. An answered call keeps our AOR in its From. Both requests
  also carry the number as `P-Asserted-Identity` for a trunk that reads that
  header instead. Empty keeps the old behaviour.
- Verified by the fake UDP server: four new integration checks assert that a
  text and a call both present `sip:3527821543@` and that the INVITE carries
  the P-Asserted-Identity.
- Verified on the real PBX once 10.0.0.145 answered again. `voipdialer
  register` still logs `registered as 102`, and `strace -f -e trace=sendto`
  over `voipdialer call 9999` (a non-existent extension, so nothing rings)
  shows every INVITE - the first, the one challenged for Digest auth, and the
  one retried after `491` - with `From: "102" <sip:3527821543@10.0.0.145>`
  and the same `P-Asserted-Identity`, while `Contact` stays
  `<sip:102@...>` and `Authorization` stays `username="102"`. What the far
  end *displays* still needs a call to a phone; a PBX that sets the
  extension's Outbound CID also overrides the client - that setting is the
  other half of the fix.
- The installed `~/.local/bin/voipdialer` on this machine is now this working
  tree's ReleaseSafe build (`./install.sh`), and
  `~/.config/voipdialer/dialer.toml` - the copy the app reads, not the
  gitignored repo one - carries `caller_id = "3527821543"`; before that both
  were the 0.2.4 release, which does not know the setting.

### The 0.2.5 release

- `0.2.5` is the caller-ID release, and it is prepared but not published:
  `version`, `pkgver`, the README tarball names and the integration
  assertion are bumped, `CHANGELOG.md`'s `[Unreleased]` entries sit under
  `## [0.2.5] - 2026-12-10`, and `release-notes/v0.2.5.md` holds the body.
  Tagging `v0.2.5` and pushing is what publishes, so that step is left to
  whoever cuts the release; nothing here has touched the remote besides the
  feature commit.
- `pkgver` moved before the sums exist, which is the documented order but
  leaves `makepkg -f` refusing in the meantime: the checksums in
  `packaging/PKGBUILD` are still `0.2.4`'s. That is expected until step 4 of
  the checklist, not a broken package.
- `~/.local/bin/voipdialer` was reinstalled from this tree after the bump, so
  it reports `0.2.5` and carries the caller-ID work.

### The release

- `v0.2.4` is tagged on `428042d` (the pin commit is `0b79ca9`); the release
  workflow and CI are green, and the published `x86_64` tarball passes
  `sha256sum -c` and reports `voipdialer 0.2.4`. Both sums are pinned
  (`d77a5b4a...f013` `x86_64`, `0a7ffc5c...05aa` `aarch64`), `.SRCINFO` was
  regenerated and `makepkg -f` built `voipdialer-bin 0.2.4-1`.
- `~/.local/bin/voipdialer` is the released `0.2.4` binary and the matching
  `gui/shell.qml` and `panel.html` are in `~/.local/share/voipdialer/gui/`, so
  the 202 wording is live on this machine. Nothing is left on `main` that is
  not in the tag this time.
- The `v0.2.4` release body is still the workflow's generated compare link
  (no `gh`, no token). Paste-ready text is in `release-notes/v0.2.4.md`, one
  file per tag now, so the body is written before the tag rather than after.
- `v0.2.3` is tagged on `6a69445` (the pin commit is `f0836a8`); the release
  workflow (`48146277709`) and CI on that commit (`48146273083`) are green.
  `SHA256SUMS` was fetched from the release and both sums pinned:
  `7a958e0c...4bd7` for `x86_64`, `0f96febc...fec5` for `aarch64`.
  `.SRCINFO` was regenerated with `makepkg --printsrcinfo` and `makepkg -f`
  built `voipdialer-bin 0.2.3-1` from the release tarball, so the sums match.
- `~/.local/bin/voipdialer` reports `0.2.3`. It was installed from this
  checkout's `zig-out/bin`, not the tarball, so it also carries the text-verdict
  fix committed after the tag; the released tarball has the dialing and cancel
  work but still prints "delivered" for a `202`.
- The `v0.2.3` release body is still the workflow's generated compare link for
  the same reason as below - no `gh` and no token here.
- `v0.2.2` is tagged on `f90ff15` (the pin commit is `1d58356`); the release
  workflow (`48127957187`) is green and carries the same four tarballs and
  `SHA256SUMS` as `0.2.1`, and CI on that commit (`48127952725`) is green too.
- Both Linux tarballs were downloaded and `sha256sum -c SHA256SUMS` passes;
  the extracted `x86_64` binary reports `voipdialer 0.2.2`.
- `packaging/PKGBUILD` is at `pkgver=0.2.2` with the published sums, and
  `.SRCINFO` was regenerated from it with `makepkg --printsrcinfo`.
  `makepkg -f` built `voipdialer-bin 0.2.2-1` from the release tarball, so the
  sums match.
- The copy on this machine was still `0.1.0` (from 2026-12-05, before the
  audio and panel work), so it was replaced from the released tarball:
  `~/.local/bin/voipdialer` now reports `0.2.2`, and the matching `gui/`
  `shell.qml` and `panel.html` went into `~/.local/share/voipdialer/gui/`.
  The `0.2.1` release body is still the workflow's generated compare link for
  the same reason as below - no `gh` and no token here.
- `v0.2.1` is tagged on `fdc6717`; the release workflow (`48114064741`) is
  green and the release carries the same four tarballs and `SHA256SUMS` as
  `0.2.0`. CI on that commit (run `48114060017`) is green too.
- Both Linux tarballs were downloaded and `sha256sum -c SHA256SUMS` passes;
  the extracted `x86_64` binary reports `voipdialer 0.2.1`.
- `packaging/PKGBUILD` is at `pkgver=0.2.1` with the published sums, and
  `.SRCINFO` was regenerated from it with `makepkg --printsrcinfo`.
  `makepkg -f` built `voipdialer-bin 0.2.1-1` from the release tarball, so the
  sums match.
- `tests/gui_smoke.sh` was run against the `0.2.1` build after the tag: 11
  passed, 0 failed, 0 skipped, so the panel was driven with real pointer and
  keyboard events, not just compiled (the suite rebuilds from the checkout, so
  this is the same binary the tag carries).
- The `v0.2.1` release body is still the workflow's generated compare link.
  Pasting the notes from `release-notes-0.2.0.md` needs an authenticated call
  and this environment has neither `gh` nor a token, so that one edit is left
  for the maintainer.
- `v0.2.0` is tagged on `79dfdae`; the release workflow (`48007508198`) is
  green and the release carries the four tarballs and `SHA256SUMS`.
- CI on that commit is green too (run `48007505036`, number 34: format, both
  builds, the Windows check and the four suites).
- Both Linux tarballs were downloaded and `sha256sum -c SHA256SUMS` passes.
  The extracted `x86_64` binary reports `voipdialer 0.2.0`, and its
  `doctor --json` is `ok: false` only because this box has no SIP server to
  answer `OPTIONS` or register against, with SRTP, contacts and AI off in the
  default config; the version and the ten sections are the ones the tag ships.
- `packaging/PKGBUILD` is at `pkgver=0.2.0` with the published sums, and
  `.SRCINFO` was regenerated from it with `makepkg --printsrcinfo`.
  `makepkg -f` built `voipdialer-bin 0.2.0-1` from the release tarball, so the
  sums match, and the packaged binary reports `0.2.0`.
- The `doctor` version assertion in `tests/integration_test.sh` names `0.2.0`
  now: `zig fmt --check` clean, `zig test src/main.zig -lc` 139/139 and
  `tests/integration_test.sh` 109/109 after the bump.

### Known gaps

- Both fake servers now retransmit a refused INVITE until it is ACKed and
  record the ACK (`REJECT_CALL`, `REFRESH_491` on UDP and TCP), so every
  refusal path is covered on both transports. What is not covered is an ACK
  that is *lost*: RFC 3261 17.1.2.2 has the client repeat its ACK when the
  final response comes again, and nothing drops a packet to force that.
- The fake TCP server answers the caller's `491` with no ACK of its own when
  the *client* refuses the server's overlapping offer: it never ACKs its own
  refused in-dialog INVITE, which no check looks at.

### Windows coverage of the same fixes (2026-12-08)

The 0.2.1 fixes were checked against the Linux suites only, and the Windows
end-to-end script had not caught up with them. It has now, and the whole script
runs green on this machine (201 checks, 0 failed, 0 skipped) against the built
`zig-out\bin\voipdialer.exe`:

- `hold` (new): a 12 s WAV stands in for the microphone
  (`VOIPDIALER_CAPTURE_WAV`), so capture keeps running through the hold; the
  fake server runs with `COUNT_CLIENT_RTP=1`. The check needs both halves of a
  hold to change, not just the signalling: no RTP leaves while held (89 frames
  before, 11 in flight, 30 after the resume on the last run) and the peer's
  tone is written to the stereo recording as silence for the length of the
  hold (1.9 s on a 6.6 s recording) and comes back afterwards. `ipc`'s `held`
  flag is read from the `state` lines the panel itself uses.
- A count alone would not prove the stream stopped, because a paced WAV still
  has frames in flight when the resume offer is sent. `client_rtp_idle_ms()`
  logs how long the server had been quiet at that moment (`idle 4672 ms` on the
  last run), and the check requires at least 3 s at the resume of a 4.5 s hold.
- The first version of the check also required 100 frames before the hold and
  20 after the resume. Those numbers do not hold: the WAV is paced by the call
  clock and Windows' timer tick, and the count before a hold ranged from 14 to
  690 across runs on this machine. The gap is the invariant; the counts are now
  only `>= 10` before and `>= 5` after, to show the stream ran and came back.
- `timer` (new): `SESSION_TIMER=4` makes the server answer with a 4 s timer, so
  the client refreshes at 2 s. The direction list must contain a `sendrecv`
  refresh before the hold, a `sendonly` for the hold, another `sendonly` while
  held and no `sendrecv` afterwards, and the call must still end in BYE with
  no expiry. The script holds 6 s after dialling and keeps the hold 5 s, so the
  first refresh lands before the hold and a second one inside it.
- `refused` (new): `REJECT_CALL=486` and `REFUSAL_T1=2`; the call exits 1,
  names the refusal, and the server's `retransmissions: 0` shows the ACK ended
  the transaction before even the stretched first resend.
- `refresh-491` (new): `REFRESH_491=1` with the same 4 s timer; the client
  names the glare, ACKs the `491`, retries with a fresh CSeq, re-arms the timer
  and keeps the call up.
- `waiting` (extended): the parked call's in-dialog re-INVITE is now checked to
  be answered `200` and applied as a hold, not refused.
- `core` (extended): `ipc`'s `history` rows carry the transcript's turn count
  (`"turns":3`), and a call with no labelled transcript carries `null`.

Test bugs found and fixed on the way:

- The first version of the turn-count check called `history 20` as a CLI
  command. There is no such command - `calls` is the console listing and
  `history` lives on `ipc` - so it printed the usage text and failed. It now
  drives `ipc` like the panel does.
- `timer` is timing-sensitive. With the Linux suite's 3 s hold against a 2 s
  refresh interval, a Windows start slow enough to push the `hold` line past
  the refresh made the hangup race it, and only one `sendonly` appeared (seen
  twice: once in five runs, once on a full run). The delays are now 6 s and
  5 s, and four runs since have passed.
- `waiting` sent a single `a` 3 s in, but the server places the second call
  1.5 s after it answers the first, which on a slow connect arrives later. It
  now sends `a` twice (answering nothing is refused harmlessly), so the check
  no longer depends on start-up time.
- `refused` measured a race it did not mean to. A client descheduled for over
  500 ms ACKs after the first retransmission; T1 is now 2 s via `REFUSAL_T1`,
  which leaves the point of the check (the ACK ends the transaction) intact.
- The `hold` bound was tightened *and* widened at the same time: the hold is
  longer (4.5 s) so the gap threshold could rise to 3 s, which a stream that
  merely slowed down cannot fake.

`windows\AssemblyInfo.cs` had been bumped to 0.2.1 but the committed
`MagikDialer.exe` was still the 0.1.1 build, and the Windows CI job compares
the two versions, so the installer was rebuilt with
`./windows/make-installer.ps1` (WebView2 SDK download, ReleaseSafe backend,
payload zip) and now reports 0.2.1.

### The config that could travel

`build-windows.ps1` copied the checkout's `dialer.toml` into `dist\VoIPDialer`
whenever that folder had none, and the checkout's file is the live account: it
carries the SIP password on this machine. `dist` is exactly what
`windows\make-installer.ps1` packs into `MagikDialer.exe`, so a build here put
a working credential into a file meant to be copied to other machines. The
build now looks for a `password = "..."` before it copies anything: an existing
`dist` config that has one is replaced by the starter `windows\dialer.toml`, and
the checkout's config only reaches `dist` when it has no password, with a line
on the console either way. `make-installer.ps1` also refuses to pack a `dist`
config that still has one, which catches a `dist` edited by hand. The installed
copy is untouched by all of this: `install-windows.ps1` keeps the `dialer.toml`
already in `%LOCALAPPDATA%\Programs\VoIPDialer`, so a re-install never wipes or
rewrites the user's account.

### The shim that broke video

The rebuilt `dist\VoIPDialer` broke the video checks, and the reason was a real
packaging bug rather than the test. `build-windows.ps1` took `ffmpeg.exe` from
`PATH`; on this machine that is Chocolatey's shim, which finds its payload by
walking up to `..\lib\ffmpeg\tools\ffmpeg\bin\ffmpeg.exe` from its own
location. Copied into `dist\VoIPDialer`, it dies with "Cannot find file at
'..\lib\ffmpeg\...'", so the dialer started it, got nothing, and sent no H.264
packets. The suite puts `dist\VoIPDialer` first on `PATH`, so once the folder
existed every later run lost video (`recv-video` skipped as well, because the
suite's own `ffmpeg -encoders` ran the broken copy).

The build now copies a candidate and then runs the copy with `-version`,
keeping it only if it answers `ffmpeg version`/`ffplay version`; a copy that
does not is removed with a note to set `%FFMPEG_DIR%` to a real folder, and the
same test removes a stale copy an earlier build left in `dist`. Checked both
ways here: Chocolatey's shim is refused, `FFMPEG_DIR=C:\ProgramData\chocolatey\
lib\ffmpeg\tools\ffmpeg\bin` bundles the real 110 MB/112 MB pair, and
`-NoFfmpeg` leaves neither.

### A machine-wide stall, mistaken for a product bug

Three `hold` runs in a row failed with every IPC line arriving 25 s late
(`registered` at :42:42, the microphone line at :42:46, `call on hold` at
:43:14, and the server's ACK after five RTCP reports). Nothing in the dialer
waits 25 s, and the same binary's `timer` scenario, the `version` command
(13 ms) and a rerun passed; SearchIndexer and conhost were busy at the time.
So those failures were the box stalling the whole process, not the audio path,
and no product change was made for them.

A second one looked the same and was: a `hold` run started at 11:55 on 12/8
and its server log was last written at 00:23 on 12/9, with the INVITE
answered and nothing after it - the machine slept mid-run and the shell's
20-minute timeout killed it. Nothing to fix beyond the timing margins above.

The lesson for the next session: when several unrelated checks fail together
and their log timestamps are seconds or hours apart, check the machine (and
the clock) before the code.

### The runner's clock, and a harness that waits

The push of `9c2d791` ran `CI` green and `Windows app` red at its integration
step - and `13aeb3d`, the commit before the suite work, had failed the same
step. That made the failure look like the runner's timing rather than anything
this pass changed, but there was no way to tell which checks failed: the job's
log only reports a count, and the suite's per-scenario logs live in
`%TEMP%` on a runner that is thrown away. The workflow now uploads that folder
as a `windows-suite-logs` artifact whenever the job fails, and its timeout is
30 minutes (it was 25, and the suite can now take longer by waiting rather than
sleeping).

The fixed sleeps were the likely cause, so `Invoke-Interactive` no longer only
sleeps. A step can name a line to wait for in the fake server's log
(`WaitFile`/`WaitFilePattern`, with `TimeoutMs`, default 20 s), and the key is
sent once it appears:

- `waiting` answers the second call when the server logs it was placed, hangs
  up when the parked re-INVITE was answered `200`, and swaps once the resume
  re-INVITE is on the wire.
- `hold` sends the hold after the INVITE was answered, the status after the
  `sendonly` arrived, the resume after it was accepted (then 4.5 s), and the
  hangup after the `sendrecv` went out. The measured gap at the resume is now
  about 5-6 s, so a 3 s threshold is easy.
- `timer` sends the hold only after the first `sendrecv` refresh is logged and
  hangs up 5 s after the `sendonly` hold arrived, so the second refresh lands
  inside the hold by construction rather than by luck.
- `refresh-491` reads `status` once the retried re-INVITE was accepted, not 8 s
  after dialling.
- The outbound/`turns`/SRTP calls and both video calls send `s`/`h` after the
  INVITE was answered, and the incoming shell quits after the server's BYE.

A step whose line never arrives says so on stdout and sends the key anyway, so
a real product bug fails its check rather than hanging the suite. That was
tested by accident: the first version of this idea read the client's output
with `OutputDataReceived` and deadlocked (`transfer` hung until the shell
timeout). Waiting only on the server's log, which the fake server flushes, is
simpler and was green on every scenario.

The first full run with the waits cut the `turns` and SRTP calls short (the
`turns` recording was 65,964 bytes, ~2 s, so the second WAV burst was cut off
and `calls` counted two turns; the SRTCP check also needs a few seconds of
call). The calls keep their 3 s + 1 s durations - the wait is added before the
first key, not instead of the call's length.

### An ACK freed before it was sent

The first suite run on the rebased 0.2.2-0.2.4 tree went green except for
`refused`: the server logged `call refused 486` and never the ACK, and the
client logged the rejection and exited. The refusal itself was fine, so this
was the Windows signalling queue added for the slow-send fix - `Endpoint.deinit`
sets `running` false, joins the receive loop, and only then frees
`sip_tx_queue`. The ACK is queued by the transaction thread while it unwinds,
the loop sees `running` false and returns without a final drain, and `deinit`
frees exactly what was never sent. The same shape would lose a last BYE.

`rxLoop` now calls `flushSignalling()` once more after the loop ends, while the
socket is still open (`deinit` closes it after the join). Re-running `refused`
twice logged `ACK for the refused INVITE ...; retransmissions: 0` both times,
and the full suite went back to 201 passed.

Two `src/ai.zig` unit tests that the 0.2.2-0.2.4 sync brought in were written
for a POSIX shell: `sh` does not exist here, so both failed their first Windows
run. The turn-ordering test now writes a `turn.bat` that reads the scratch
file's name with `findstr %~1` and prints the matching turn, and the
peer-spoke-first test writes a `t.bat` that prints a fixed line. Neither test's
expectation changed - only the stand-in changed - so they still check the same
labels and talk time (145 passed, 3 skipped).

Known gaps for this pass:

- The Windows suite has no TCP/TLS, SRTP-glare or video cases: the tests added
  here run against the UDP fake server, exactly like their Linux counterparts
  in `integration_test.sh`. `tests/tcp_test.sh` covers the TCP side of glare,
  refusals and the held refresh, and it has no Windows port.
- The hold check tolerates a handful of frames in flight (it needs ≥10 before
  and ≥5 after, with a ≥3 s gap). A stream that never fully stopped could only
  pass by also going quiet for three seconds of a 4.5 s hold.
- The silence check works on 100 ms blocks of the right channel and requires a
  1 s run below 100/32768. A DC offset or a very quiet peer tone would confuse
  it; the fake server's tone is loud enough not to.
- The refusal checks still assume the ACK arrives within T1 (now 2 s here).
- `windows/smoke-test.ps1` cannot finish on this machine since the WebView2
  runtime went missing: the registry still lists 145.0.3800.97, but
  `C:\Program Files (x86)\Microsoft\EdgeWebView\Application` is gone, so the
  host shows "Couldn't find a compatible Webview2 Runtime installation" in a
  modal box (which also disables the main window, so `CloseMainWindow()` sends
  nothing and the last two checks fail). The build from `HEAD` before this
  pass fails the same way, and a `WM_CLOSE` posted to the window still exits
  cleanly and takes the backend with it, so the app is fine; reinstalling the
  Evergreen runtime is what restores the test.
  A machine stalled for longer than that would report a retransmission even
  though the ACK followed.
- The `timer` margins are tuned to the 4 s test timer: the refresh is due 2 s
  after the answer, and the 6 s / 5 s delays assume connect takes under 4 s.

## Previous increment: local transcription, no API key needed (complete)

The AI path could only send a recording to an OpenAI-compatible
`/audio/transcriptions` endpoint. Anyone who wanted a transcript of a call
without uploading it - or without a key at all - could not have one, even
though the recordings are plain 16 kHz WAV that any local model reads.

### A command, not a linked inference engine

The dialer stays one static binary with no third-party packages, so the model
goes behind a process instead of into the build: `ai.transcribe_cmd` is run and
its stdout is the transcript. The tokenizer is the small part of a shell this
needs - whitespace separates arguments, double quotes group one that contains
spaces, `{wav}` becomes the recording path and `{lang}` the configured
language, and a command with no `{wav}` gets the path appended, so
`whisper-cli -m ggml-base.en.bin` works without knowing about placeholders. A
non-zero exit, a signal, or a command that cannot be started means no
transcript: each is reported - with the first 300 bytes of stderr rather than
swallowed - as `TranscribeFailed`.

### Transcription without a key, summary without a key

`Client.available()` meant "the chat endpoint is configured" and was gating
transcription too, so a local setup was impossible without a dummy key.
`canTranscribe()` is now its own question (`ai.transcribe_cmd` set, or a key),
and the two callers use the right one: `Endpoint.summarizeCall` transcribes
whatever it can and only then asks whether a summary is possible; `summarize`
stores and prints the transcript and exits 0 with `No summary: ai.api_key is
empty.` `config.problems` and the doctor's AI section likewise stopped calling
the missing key a failure when a local command is set.

### Off the call thread, with a deadline

The first cut ran the command inside `endCall`, so `whisper-cli` on a long call
stopped the whole dialer for as long as it took to transcribe: the daemon
stopped answering and a `shell` ignored its next command until it returned. The work
now runs in `AiJob`, on its own thread, exactly the way the CLI already runs a
contacts download or a thread summary ("a slow HTTP server or model never
stalls the control channel"). The job owns copies of the recording path, the
record id and the peer, plus pointers to the config and the store - both of
which outlive the endpoint - and writes through the store's lock, so nothing
it touches is freed by `endCall`. `Endpoint.ai_pending` is incremented before
the thread starts and decremented by the job when it is done; `deinit` waits
for it to reach zero, which is what keeps a one-shot `voipdialer call` from
exiting before the transcript is stored.

`Child.run` has no deadline, so a transcriber that never exits held the
endpoint forever. `ai.transcribe_timeout_secs` (default 900, `0` waits
forever) bounds it: `runCommand` reads the pipes on the calling thread while a
one-thread watchdog waits on a condition variable for the deadline, then sends
`SIGTERM` and, after a one-second grace, `SIGKILL`. The watchdog never reaps:
the owner joins it before `child.wait()`, so a signal cannot land on a reused
pid, and the pipes still reach EOF from the child's death, which is what ends
the read. The timeout is the reason the wait in `deinit` is bounded too.

### Speaker labels from a stereo recording

A transcript that cannot say who spoke is half a transcript, and no
speech-to-text tool can recover that from one mixed track. The separation has
to happen while the call is up, so `Session` now writes the recording as stereo
- microphone on the left, peer on the right - instead of summing the two. The
frame written per 20 ms tick is built exactly where the mixed one was, in
`recordRemote`, from `last_local` and the decoded packet; a tick with no local
sample writes silence on the left rather than shifting the two apart. The file
is still one WAV of the same length, so playback, `calls.jsonl` and the
`recording` field are unchanged; an older mono recording stays readable.

`transcribeWav` splits before it transcribes: `audio.splitStereo` streams the
file in 64 KB chunks into two mono WAVs next to it (`<name>.wav.me.wav` and
`.peer.wav`), tracking the peak of each side on the way, and deletes both
copies once the commands have run. A side whose peak never passes
`silence_floor` (256, about -42 dBFS) held no speech and is not sent at all,
so a one-sided call costs one run and keeps the old unlabelled transcript; both
sides speaking gives `Me: ...` and then `Peer: ...`, separated by a blank line.
A file that is not stereo 16-bit PCM - an old recording, or something else with
a `.wav` name - returns null and goes through as a single file, which is also
what the API path did before.

### Why the turns are not interleaved

Two one-sided transcripts joined `Me` then `Peer` are chronological only per
speaker: someone who spoke second but started first reads as if they answered
first. The obvious fix is the timestamps `whisper-cli -oj` writes beside each
file, so this was built - `mergeTurns` sorted both sides' segments by
`offsets.from` and started a new paragraph at every change of speaker - and
then measured, which is where it fell apart.

`whisper-cli` 1.9.6 does not report when a side started speaking. A side that
opens with silence gets a first segment from 0, and a long call gets segments
that begin at 0 and 30 s because those are the windows, not the words. Measured
on a 60 s stereo clip with the local side talking at 0-11 s and 40-51 s and the
peer at 20-31 s, both sides reported `0-30000` and `30000-60000`; `-ml 60`
moved one boundary to 16.32 s but still started the peer's side at 0, 20 s
before it said anything. Merging on those offsets would print `Me` and `Peer`
blocks in an order the call never had - worse than the honest two blocks, since
a reader believes turn order. The code was removed; what is left is the
measurement, and the sidecar (when a command writes one) is deleted with the
scratch copies rather than left in the recordings directory.

The real fix is voice activity detection, not timestamps: split each side at
the silences, transcribe the chunks, and place each chunk by the time it really
started. That pipeline was measured before it was written into the dialer. A
17 s stereo clip was built from the jfk sample with four alternating turns (me
0-3.8 s, peer 5-8.4 s, me 10-11.6 s, peer 14-15.5 s), then split with the
constants already in `audio.zig` - 20 ms blocks above the 200 RMS floor, an
utterance ending after 400 ms of silence - and each chunk handed to
`whisper-cli` with `ggml-base.en`. The segmentation found exactly four chunks,
starting at 0.00, 4.86, 9.86 and 13.86 s, and every chunk transcribed to what
that side actually said (`and so my fellow america`, `What your country can do
for you.`, `Ask what you can do.`, `Do for your country.`). Sorted by start
time, that is the turn order the call really had, which timestamps could not
give.

The cost is why it is not in the binary. whisper pads every input to 30 s, so
each utterance is a full encode no matter how short it is: 0.90-0.94 s here,
and the four runs took 3.65 s against 2.02 s for one run per side on the same
clip. A twenty-utterance call would add about 18 s; an hour of conversation,
minutes, all after the call has ended. Shipping it needs a budget (split the
turns that fit and leave the rest as one block per side) and a judgement on
chunk quality, which wants real call recordings rather than a newsreel sample.
Both are open.

That budget now exists: `ai.split_turns` is off by default, cuts up to 60
turns, and leaves a busier recording as one block per side (see
"Interleaving the turns, behind a setting"). The chunk-quality judgement
still asks for real recordings; what shipped was checked against a synthetic
three-turn file and one stereo call from the fake PBX, not against a real
conversation.

Splitting costs one more pass over a call's length of audio per side. Measured
here with `ggml-base.en` on a 55 s clip repeated from the jfk sample: two runs
(55 s per side) took 9.9 s against 9.3 s for one run on the mixed file, about
6% - whisper spends very little time on the silence either side spells out.
The 5.5 s clip was 2.0 s against 0.94 s, where a second model load dominates.

### Both channels hearing the same thing

A capture device that is a monitor of the sink, or an open speaker with no echo
cancellation, puts the peer's voice on the microphone channel too, and then
`Me:` is not the local side, it is both. `audio.copyChannels` already decodes
every frame, so it also keeps a running Pearson correlation of the two channels
on one frame in 64 (eight milliseconds at 8 kHz); `ChannelPeaks.mirror` is set
when it reaches 0.99, which a scaled copy reaches too, as it should. Silence
has no correlation to report and answers 0, so a one-sided recording is never
flagged. `transcribeStereo` logs one warning when both sides were audible and
mirror is set, naming `audio.capture_device` and headphones as the things to
check, and stores the transcript anyway: a warning the caller can act on beats
a quiet lie. It is a heuristic - a long stretch of double talk over a speaker
is the case it misfires on - which is why it is a log line and not a doctor
failure.

### Talk time, and which side spoke first

The pass that measures peaks now measures voices too. `copyChannels` sums the
squared samples of each 20 ms block (`rate/50` frames) and counts a block as
speech when its RMS passes 200, which sits between an idle telephone line and a
voice; `SpeechStats` keeps the total and the offset of the first voiced block,
so one decode answers both "how long did this side talk" and "who started".

`transcribeStereo` uses the second answer to choose the leading paragraph: when
the peer's first block is at least 300 ms before the local side's, `Peer:` comes
first, because that is what an answered call sounds like. Anything closer keeps
the local side first, so room noise cannot reorder a transcript. With both sides
speaking, the transcript also closes with `Talk time: Me 12s, Peer 9s`, rounded
to the second (20 ms blocks do not deserve more digits) and written `2m 05s`
past a minute. The stored transcript and the summary prompt therefore carry the
durations without a new field in `calls.jsonl`, and a one-sided call keeps the
short unlabelled text it had. `voipdialer calls` prints them back under each
call (`talk time: Me 12s, Peer 9s`) by reading the line out of the stored
transcript (`ai.transcriptTalkTime`), so the listing and the record cannot
disagree and nothing is stored twice.

`doctor` gained an `audio` section while this was open. It prints the capture
and playback devices and flags a capture device whose name ends in `.monitor`:
that is exact for PulseAudio and PipeWire monitor sources, which record what the
machine plays, and it is the same mistake the transcription warning catches
after the call, named before it instead.

That section then grew two checks, both about the same failure: a call whose
microphone never opened, which only shows up afterwards as a transcript with
one side. Device names are exact, so `pactl list sources|sinks` is asked for
the names it knows and a configured name that is not among them fails the run -
`checkDeviceName` stays quiet when the list is empty, since a machine without a
sound server has nothing to compare and should not be told its config is wrong.
Run against this machine with an old `capture_device`, that is how it reads:
`alsa_output.pci-0000_00_1f.3.analog-stereo.monitor` is not in `pactl list
sources`, because the card here is `pci-0000_05_00.6`.

`doctor --capture` is the other half: it records one second from the configured
source through the same `parec` command line the call uses and reports what
arrived - rms and peak, `no audio` when nothing came back at all, a nudge when
the second was silent (which usually means nobody spoke during it), and the
same full-scale warning `audio-test` gives. It is behind a flag because opening
the microphone is not something a diagnostic should do unasked; plain `doctor`
still only looks at names. `audio-test` remains the full check, since it also
plays a tone back.

### The same answers in the two panels

The panel could list calls and edit devices but never said who spoke or whether
the microphone worked, so the two things `calls` and `doctor` had just learned
stayed in a terminal. Each item of the `history` snapshot now carries `talk` -
the same `ai.transcriptTalkTime` read-back, `null` until a transcript exists -
and both GUIs print it under the row (`gui/shell.qml` adds a line and grows the
row height, `gui/panel.html` a tail). Nothing new is stored: the transcript
still owns the numbers.

The Setup tab's `test mic` button is the doctor's probe behind the same one
second of `parec`. The measurement moved into `probeCapture`, which answers a
tagged union (`unavailable`, `failed`, `empty`, `level`) instead of printing,
so `captureProbe` keeps doctor's wording and the new `probe` IPC command words
it for the footer, and only one place opens the microphone. `probe` replies
with one `{"type":"probe","state":...,"message":...}` line - `ok`, `silent`,
`none` or `failed` - and each GUI shows that message beside the button. It is a
command, not something the panel does when the tab opens, so the microphone
still only opens because a user asked: the rule plain `doctor` already keeps.

One difference from the doctor: this probe runs on the dialer's control loop,
which also carries call state. A `parec` that connects and then delivers
nothing would block that read forever, so each 20 ms frame is waited for with
`poll` (100 ms, POSIX only) and the probe gives up instead. `doctor --capture`
and `audio-test` run the same wait now, so a stuck device ends them too.

### Reading a transcript back, and the queue the loop dropped

The transcript was only readable by re-running the transcriber (`summarize`),
which needs the model, so once a call was over the text sat in `calls.jsonl`
with nothing that would print it. `voipdialer transcript <id|last>` prints what
is stored - exact id, id prefix (the listing's six characters) or `last` - and
runs no command at all; a call with no transcript is named and exits 1. Both
panels use the same lookup through a `transcript <id>` command on the control
channel, which answers `{type, id, peer, text}` with `text` null when the call
was never transcribed. That is why the `history` snapshot now carries each
call's `id`: a row is expanded by sending it back, and a reply that arrives for
a row opened earlier is dropped by comparing the two.

The browser panel puts a `text` button on each call row and prints the reply
under the list; the Quickshell panel folds it out under the row, growing the
delegate by the wrapped text's height. Neither asks the dialer when the tab
opens - the same rule the mic probe keeps - so nothing is read until a row is
clicked, and clicking it again closes it.

Writing the test for the panel path turned up a bug that had nothing to do
with transcripts: the reader thread drains stdin at once, so a piped script has
already reached EOF by the time the first command runs.
The loop checked `reader.isClosed()` at the top of every iteration and broke on
it, throwing away every line still queued in the `LineReader`, so
`printf 'history\ntranscript last\nquit\n' | voipdialer ipc` ran only what it
had already dequeued - a race, usually one command. EOF now ends the
loop only when the queue is empty (`reader.next` returns null, which it only
does when closed), so a piped burst runs all of it. The panel posts one command
per request, which is why nothing noticed before; `strace -f -e trace=read` on
the piped case is what showed the reader had queued the lines while the main
loop had already walked away.

### The panel no longer waits for a silent server

`ipc` registered before it wrote a single line, and registration is a
synchronous transaction with an 8 s timeout. Against a server that accepts the
connection and never answers, `ready` - and the call list, the messages and
every stored transcript behind it - appeared at 8.00 s, with the process taking
the same 8.21 s to exit after a `quit` typed in the first second. The panel was
simply a blank window for that long while the dialer had nothing to ask the
server for.

The registration attempt now runs on the first pass of the control loop that
finds nothing queued on stdin, instead of before the loop starts. `ready` and
the first `state` line are written as the channel opens, the panel's opening
commands (`settings`, `history`, `threads`, `contacts`) are answered from the
store without any server involved, and only then does the dialer block on the
registration it was going to make anyway. Measured against the same silent
server: `ready` at 0.00 s, a piped `status`/`history 3` answered at 0.00 s, and
exit at 0.20 s; against the fake PBX, `"registered":true` still arrives at
0.05 s, so nothing waits longer when the server does answer.

One thing this trades away: a command typed in the first 50 ms now runs before
registration lands, so a `call` piped as the very first line is placed
unregistered. Every other path (`call`, `shell`, `daemon`, and `ipc` once the
queue is empty) still registers first, and no frontend can reach a dial that
fast - the panel's first sends are read-only.

### Finding a call by what was said

The call listing could only be read top-down: twenty rows and no way to ask for
the one where a word was mentioned. `voipdialer calls <words>` now keeps the
calls that hold every word - in the peer, the status, the summary or the stored
transcript - and prints `N of M calls match 'words'` before the table, so a
search that found nothing says so instead of printing an empty table. The
filter reads the store, not the `--limit` window, and a word that matched only
through the transcript is still a match: the words of a call live nowhere else,
which is why this had to run in the dialer and not in the page.

`ipc` takes the same words after the limit (`history 20 invoice`), and both
panels send the query with the refresh they already made: the browser panel has
a find box above the list (one command per 180 ms pause in typing, and Enter
sends at once) and the Quickshell panel the same, between the tab and the
list, with its 200 ms timer outside the layout. Filtering is the dialer's job
in both, so a query costs one round trip and no page ever holds a transcript it
was not asked to show. The rows are unchanged otherwise - the stored text still
only leaves the store when a row is clicked.

A filtered list said which calls matched but not why, and a number with a
summary line says nothing about a word that was said. Each matching row now
carries `match:` - the line of the summary or the stored transcript holding
the most of the query's words, first line wins a tie - so `calls recorded`
shows `match: a recorded call` under the call. The line is a slice of the
stored text: no copy, no new field in `calls.jsonl`. The terminal listing
leaves it out when it is the summary line already printed above, and an
unfiltered list carries no excerpt at all. `history` sends it as `match`
(string, or `null` when no single line holds a word: a query can still match
the peer or two separate lines), and both panels draw it under the row in
the transcript's monospace, elided rather than wrapped.

### Finding a conversation by what was said

The inbox listing showed one line per conversation - the newest - so a word
written three messages ago was not findable without opening every thread.
`voipdialer inbox --find <words>` prints every message holding all of them,
newest first, with the peer label and direction, above
`N of M messages match 'words'`; no match says so and exits 0, like the call
search. The words are not required to be adjacent, and the search reads the
body only: the peer is already the row's name, and matching it too would list
a thread with a count that no visible line explains. It does not mark anything
read, so a search is not the same as opening the conversation.

The panel needs the same search, and it holds no messages, so the words travel
with the snapshot it already asks for: `threads <words>` filters the rows in
`store.threadSummaries`, whose backward pass now skips non-matching messages.
The counts and `last` come from the matches, so a row shows the message that
was found rather than the thread's most recent words, and the order is by the
newest match. Both panels put a find box above the conversation list (180 ms
of quiet in the browser panel, a 200 ms `Timer` in Quickshell) and send the
same words on Enter.

### Interleaving the turns, behind a setting

`ai.split_turns` (off by default) uses `audio.splitTurns`: each channel is
followed on its own, a turn opens on the first 20 ms block above the speech
floor and closes after 350 ms of quiet, and turns under 250 ms are dropped as
clicks or breaths. Each turn becomes a mono WAV beside the recording, and the
turns run through the transcriber in start order, so the labels alternate the
way the call did instead of printing one block per side.

Why it is not the default is cost, measured here with `whisper-cli` and
`ggml-base.en` (three runs per shape, wall clock): a run takes 883-911 ms for
a 2 s utterance and 892-896 ms for a 12 s side - starting the model dominates
a short file. Block mode on a 12 s call is two runs (~1.8 s); four turns are
four runs (~3.6 s), so a 20-turn call is about 18 s. A recording with more
than `audio.max_turns` (60) is not cut up at all, so a very busy call falls
back to the block transcript rather than starting sixty processes.

The rest of the path is unchanged: `splitStereo` still runs first - it is what
says both sides were heard, raises the mirror warning, and measures the peaks
for the talk-time line - and the turn WAVs are deleted with the side copies. A
mono recording and a one-sided call never take this path, and the setting is
in the settings JSON, so saving from a panel does not drop it.

Because the price is per run, `doctor --transcribe` measures one run rather
than trusting the number above from another machine: it writes a second of tone
to `$TMPDIR` (mono 8 kHz, deleted on every path), runs `ai.transcribe_cmd` on
it once and reports the wall clock, then says what ten turns would cost when
`ai.split_turns` is on (at most two runs when it is off). The measurement is
startup-dominated by construction, which is exactly what a turn costs; the
content of the file does not matter, and a remote endpoint is never asked. A
plain `doctor` only says whether the setting is on - it never starts a model -
and a probe with no `transcribe_cmd` is a `[ ]`, not a failure.

### Verification

- `zig build`, `zig build check-windows`, `zig fmt --check build.zig src/`.
- `zig build test --summary all`: 137/137. Four cover the turn splitter:
  `splitTurns` cuts a 3 s stereo file into me/peer/me in start order with
  +-20 ms starts and each WAV mono at 8 kHz, ~600 ms long and carrying its own
  side's sample; a silent file is not cut; a 16 s file with 100 turns is
  refused rather than run; and the AI test with `split_turns` transcribes
  three utterances into `Me: first words` / `Peer: second words` /
  `Me: third words` plus `Talk time: Me 1s, Peer 1s`, leaving no
  `call.wav.turn.N.wav` behind. Thirteen more alongside the four
  below: a stereo WAV splits back into its two sides with the right peaks, a
  mono one is not split at all, a stereo call with both sides audible comes
  back as `Me:`/`Peer:` plus `Talk time`, a silent side is skipped and leaves
  no labels, and a recording with nothing above the floor runs no command;
  identical channels are flagged as a mirror while two tones and silence are
  not; a transcriber's `<input>.json` (`-oj`) is deleted with the copy it
  belongs to; speech time and first word are measured per side and silence
  measures zero; a side that starts 1.5 s late is printed second with
  `Talk time: Me 1s, Peer 2s`; durations read as `0s`, `59s`, `1m 00s` and
  `2m 05s`; a `.monitor` device name is recognised; and the `Talk time:` line
  is read back out of a stored transcript (label stripped, `\r` tolerated, a
  transcript without one and a mere mention of the words both answer null).
  Three more are new with the probes: `transcribeProbe` times a `sh -c`
  stand-in and reports `one run took` plus a 10-turn estimate with
  `split_turns` on, reports `no ai.transcribe_cmd to time` as a missing check
  that leaves `all_ok` true, and `util.tempDir` answers a directory the caller
  owns (a path can be joined onto it). The transcript reader also answers the
  turn count now: two labelled blocks are 2, the alternating split form is 3,
  a line that mentions `Me:` mid-sentence does not add one, and plain or empty
  text answers null. Four from the first
  cut: the
  command is split
  and quoted and `{wav}`/`{lang}` are substituted; a command without `{wav}`
  gets the path appended; a real `sh` command's stdout becomes the transcript
  (trimmed, and `available()` false without a key); a failing or missing
  command is `TranscribeFailed` rather than an empty transcript. The deadline
  has two more: `exec sleep 30` with a one-second limit comes back with
  `timed_out`, and a shell that ignores `SIGTERM` (`trap '' TERM; exec sleep
  30`) is stopped by the `SIGKILL` after the grace. The settings round-trip
  test now covers `ai.transcribe_cmd` through JSON, save and reload.
- `tests/panel_test.sh` 73/73, `tests/tcp_test.sh` 49/0,
  `tests/integration_test.sh` 106/0. Three more cover `ai.split_turns`
  end-to-end: a second stereo call with the setting on runs the fake
  transcriber once per turn file, the stored transcript carries a labelled
  `Me: turn N` and `Peer: turn N`, and no `*.turn.N.wav` is left in the
  recordings directory. (Both fake sources hold one continuous tone, so that
  call is two turns - the interleaving itself is what the unit tests pin.)
  Two more cover the matching line:
  `calls recorded` prints `match: a recorded call` under the call, and the
  filtered `history` row carries `"match":"a recorded call"`; the panel suite
  checks that a search answer carries a `match` field (null here, since those
  calls were not recorded) and that the page draws it and marks the words. Two
  more read the turn count back: `turns: 2` under the stereo call and
  `transcribed 2 turns` from `summarize last`. Four cover the transcriber
  probe: a timed run, the `turn splitting: on` line, the 10-turn estimate, and
  that a plain `doctor` starts no model. Seven of the new checks
  hold the inbox
  search: `inbox --find server` prints `1 of 3 messages match 'server'` with
  only that message under it, `--find nosuchword` says
  `No messages match 'nosuchword' (3 stored)` and exits 0, and one piped `ipc`
  shows `threads server` keeping the conversation with `"count":1` and
  `"last":"hello from server"` while `threads nosuchword` answers
  `"items":[]`. In the panel suite, the served page carries `#threadfind` and
  `threadsCommand`, and `threads panel` comes back with the conversation and
  `"last":"hello from the panel"` while `threads nosuchword` comes back empty.
  The store test now checks the filtered summary and `searchMessages` (one
  peer, all words, not adjacent, unread left alone). Three of the new checks
  hold the
  registration change: a silent accept-only TCP server on 25860, `printf
  'status\nquit\n' | timeout 4 voipdialer ipc` exiting 0 (it used to be killed
  at the 4 s mark with no output at all), then that log carrying a `ready`
  event and a `state` line. Six more cover the search: `calls recorded` prints
  `1 of 1 calls match 'recorded'` with the call under it, `calls nosuchword`
  says `No calls match 'nosuchword' (1 recorded).` and still exits 0,
  `history 20 recorded` comes back with one item and `history 20 nosuchword`
  with `"items":[]` from one piped `ipc`. In the panel suite, the served page
  carries the `#callfind` box and `historyCommand`, a posted `history 20 1002`
  answers with the call and `history 20 nosuchword` with an empty list; that
  suite's poll body is one JSON line, so the wait counts occurrences of
  `"type":"history"` rather than matching lines. Three of the panel's new checks are the mic
  button in the served page, a `probe` posted through the API answering with a
  `probe` line, and that line carrying one of the four states plus a message.
  Four more cover the transcript pane: the `#calltext` element and its handler
  are in the served page, every `history` item carries an `id`
  (`c-1796639315840-244083` here), `transcript <id>` answers with a `text` of
  `null` for a call that was never transcribed, and an id the store does not
  know comes back as an `error` event instead of a hang.
  Two of the older checks were new in this increment: the suite's
  config now sets `transcribe_cmd` to a `printf`, so the recorded call is
  transcribed at hangup and `calls.jsonl` holds the text, with the "summary
  skipped" line instead of a key error.
- Six more run the read-back through the real binary: `transcript last` prints
  the text `hangup` stored, the six-character id read out of `calls.jsonl`
  reads the same call, an unknown one is named and exits 1, and on the stereo
  call `transcript last` prints both `Me:`/`Peer:` blocks with the `Talk time:`
  line still in place. The other two are the piped burst - two `transcript`
  replies and a `history` after them from one `printf | voipdialer ipc` - which
  is the check that would have caught the dropped queue.
- Four more checks cover the labels through the real binary rather than through
  a unit test: a stand-in `parec` on `PATH` (a 440 Hz tone at the requested
  rate) puts audio on the microphone channel while the fake PBX's tone fills
  the peer channel, the transcriber is a script that answers `*.me.wav` one way
  and anything else another, and the suite then asserts `channels=2` with a
  peak above the silence floor in both halves (`9000`/`11900` here), the
  stored transcript `Me: I will call you back` / `Peer: can you hear me now`,
  the closing `Talk time: Me …s, Peer …s` line, and that `recordings/` holds
  only the WAV afterwards. Three more run the two follow-ups through the same
  binary and that same call's store: `calls --limit 1` prints `talk time: Me`
  under the call, `doctor --capture` with the stand-in `parec` on `PATH`
  prints `capture probe: rms …` (a level, not silence), and a plain `doctor`
  prints no `capture probe` line at all, so the microphone is only opened when
  the flag asks.
- Observed by hand against a hand-written `calls.jsonl`: `summarize last` with
  `transcribe_cmd = "sh -c \"printf ' hello from the call ' \""` and no
  `api_key` printed `Transcript: hello from the call` and exited 0, the stored
  record gained `"transcript":"hello from the call"`, and `doctor` showed
  `[ok] local transcription: ...` next to `[ ] no ai.api_key - transcripts are
  stored, summaries are skipped`.
- The history JSON test now adds a second call whose transcript ends in
  `Talk time: Me 4s, Peer 2s` and asserts the snapshot's newest item carries
  exactly that `talk` string while the older one without a transcript carries
  `null`.
- Observed by hand through `voipdialer ipc` on this machine, whose default
  source is full-scale noise: `probe` answered
  `{"type":"probe","state":"ok","message":"rms 25311, peak 32768 over 1s
  from the default source - the input hits full scale, lower the microphone
  level"}` (the rms moves run to run), which is the clipping nudge the panel
  then shows under the button. The whole reply arrives in about a second, so
  the control loop is free again for the next command.
- Observed by hand with a transcriber that sleeps eight seconds, against the
  fake server in `daemon` mode: `daemon: the call is over after 4s` and
  `transcribing call audio...` are logged in the same second (the loop kept
  going), `SIGTERM` at seven seconds logged `daemon: stopped` and then
  `waiting for call transcription to finish...`, the transcript was stored
  seven seconds later, and the daemon exited 0 with
  `"transcript":"slow but saved"` in `calls.jsonl`. With
  `transcribe_cmd = "sh -c \"exec sleep 60\""` and
  `transcribe_timeout_secs = 2`, `summarize last` exited 1 after two seconds
  with `transcriber 'sh' was stopped after 2s (ai.transcribe_timeout_secs)`.
- Observed by hand against the fake server with a stand-in `parec` on `PATH`
  (a 440 Hz tone at the requested rate, so the microphone side carries
  audio): the recorded call is `channels 2` at 8 kHz, left peak 9000 and right
  peak 11900, and `calls.jsonl` holds
  `"transcript":"Me: I will call you back\n\nPeer: can you hear me now"` from
  a stand-in transcriber that branches on `*.me.wav`. Only the recording is
  left in `recordings/` afterwards.
- Observed by hand with a real model instead of a stand-in: `whisper.cpp`
  built release, `ggml-base.en.bin` (142 MB), and a stereo 8 kHz recording made
  from `samples/jfk.wav` pushed through a mu-law round trip (so it is telephony
  audio) with half the sentence on each channel. `summarize last` took 2.0 s
  for the call - two whisper runs of 5.5 s each - and stored
  `Me: And so my fellow Americans ask not` and
  `Peer: What your country can do for you, ask what you can do for your country.`
  The channel copies were gone afterwards. That is the "a few seconds per call"
  the README quotes, measured rather than guessed.
- Observed by hand with the same model on an 11 s stereo recording whose two
  channels hold the same sentence: `summarize last` logged `both sides of
  /tmp/realmodel/mirror.wav carry the same audio: check audio.capture_device,
  and use headphones if the speaker is open - 'Me' and 'Peer' may be the same
  voice` and still stored both blocks. Recordings with a different voice on
  each side logged no such line, so the warning is not noise on ordinary calls.
- Observed by hand with the same model after the change: the 11 s clip whose far
  end opens the call printed `Peer: And so, my fellow Americans!` and then
  `Me: Not what your country can do for you, ask what you can do for your
  country.`, closed by `Talk time: Me 7s, Peer 4s` - the 7.4 s and 3.6 s the
  clip was built from, rounded. The clip where the local side speaks first kept
  `Me` first, so the 300 ms margin did not reorder it.
- `doctor` against a config whose `capture_device` was the monitor of a sink
  printed `[ok] capture: …`, `[ok] playback: system default` and `[ ] capture
  is a monitor source: it records what is played, not the microphone, so a call
  recording cannot tell the two sides apart`, and exited 0 - a `[ ]` is a note,
  not a failure.
- Checked by hand before building anything on them: `whisper-cli -oj` timestamps
  on three stereo clips whose speech sits at known times. An 11 s clip with one
  side speaking from 0 s gave `0-11000` for both sides; a 60 s clip with speech
  at 0-11, 20-31 and 40-51 s gave `0-30000` and `30000-60000` on both; `-ml 60`
  split at 16.32 s but still reported the peer's first words (at 20 s) as
  starting at 0. That is why the interleaving was dropped: see "Why the turns
  are not interleaved". Two runs against one mixed run on a 55 s clip were
  9.9 s and 9.3 s.

### Known gaps

Transcription is serialised with nothing but the store's lock, so a call that
ends while an earlier transcription is still running starts a second command;
both are bounded by the timeout but they compete for the CPU. A command's own
children are not killed with it, so a wrapper script that forks and keeps the
stdout pipe open hides the timeout until those children exit. Stdout is taken
as-is, so a tool that prints progress there will have that progress in the
transcript; `whisper-cli -nt` keeps its logs on stderr. Speaker labels are per
side unless the transcriber writes timed segments: without `-oj` the two
transcripts are joined `Me` then `Peer` so who spoke first is lost, and with it
the turns are ordered but their boundaries are the model's. The local channel
is the microphone, so an open speaker puts the peer's voice on it too
(headphones or echo cancellation fix that, and the mirror warning names it),
and two speaking sides mean two model runs - about 6% slower than one mixed
pass when measured - plus two scratch copies taking as much disk again while
they last. All of this is documented in `README.md` rather than left for the
user to discover.

## Previous increment: contact names, redial, and one pass per inbox listing (complete)

Three things a phone should have had, plus the scan behind the inbox list. No
version change: this sits under `Unreleased`, and `0.1.1` stays the released
tag.

### Reading one conversation no longer reads them all

`cmdInbox` ended a thread view with `store.markAllRead()`, which cleared the
unread flag on every incoming message. `store.markRead(peer)` already existed
for the panel (which shows threads side by side), so the terminal path was the
odd one out: `inbox <peer>` now clears only that thread and the other rows keep
their `N unread`. `markAllRead` had no other caller and was removed; the store
round-trip test uses `markRead`.

### Names where a number was

`inbox` labels each row `Ada Lovelace <1001>` when the cached phone book owns
the number, and the thread header does the same. `contacts.Book.findByNumber`
compares digits only, so `+1 (555) 010-0199` and `+15550100199` are the same
line; the fuzzy `find` used for dialling by name is unchanged. The book is
opened once per listing, not once per row.

### `redial`

`voipdialer redial` (and `redial` / `r` in the shell) calls the peer of the most
recent call record, incoming or missed included - on a handset that key means
"call that person back". With no history it says so and exits 1. The shell path
reuses the existing `call` branch instead of opening a second endpoint.

### One pass instead of one pass per conversation

`inbox`'s list and `ipc threads` both did `store.peers()` and then
`store.messagesWith(p)` per peer: each of those walked the whole message list
and copied every body, only to count messages and show the last one, so a
listing was O(conversations x messages) and allocated once per message.
`store.threadSummaries` walks the list backwards once, keeps a hash map from
peer to row, and copies only each thread's last body. Both callers use it and
the JSON shape is unchanged.

Measured on a 200-conversation, 200-message store (7.5 MB of
`messages.jsonl`), `voipdialer -c ... inbox`, wall clock, five runs each, Debug
build:

| binary | runs (ms) |
| --- | --- |
| before | 1424, 1433, 1411, 1394, 1412 |
| after | 784, 796, 781, 791, 783 |

About 0.64 s of the 1.42 s was the repeated scan; the rest is reading and
parsing the JSON lines at startup, which neither version changed. A release
build shrinks both, but the ratio is the point: 200 scans of 40k records became
one.

### Verification

- `zig build`, `zig build check-windows`, `zig fmt --check build.zig src/`.
- `zig build test --summary all`: 110/110. Two new tests: thread summaries are
  one row per peer, newest first, with the right count/unread/last line; and
  `findByNumber` matches through punctuation. `store round trip` now uses
  `markRead`.
- `tests/panel_test.sh` 47/47, `tests/integration_test.sh` 61/0,
  `tests/tcp_test.sh` 49/0.
- Observed on a two-thread store: `inbox 1001` left `1 unread` on the 1002 row
  (the old binary cleared both); the listing and header showed
  `Bob Builder <1002>` from a `contacts.jsonl` entry written as `10 02`;
  `redial` with an empty history exited 1, and with a call record it printed
  `redialling 1002` before dialling.

## Previous increment: every command exits cleanly on a busy port (complete)

The last record closed the busy-port gap for `daemon` and left one behind it:
`register`, `call`, `sms`, `shell` and `ipc` bind the same socket, so they got
the new sentence and then `main`'s `fatal: AddressInUse` printed underneath it.
No version change - this sits under `Unreleased`, and `0.1.1` stays the
released tag.

### One helper, six commands

`Endpoint.init` is the only thing that binds, and every command called it with
`try`, which let `error.AddressInUse` reach `main`'s generic `fatal:` line.

- `cli.initEndpoint(allocator, cfg, store) !?*Endpoint` wraps the call and
  returns `null` for `error.AddressInUse` alone, forwarding every other error
  unchanged. A command that gets `null` returns 1, so the bind's explanation is
  the whole output. `cmdDaemon`'s one-off `switch` moved into the helper with
  it, which is why the six commands now share one line instead of two shapes of
  copy-paste.
- `cmdRegister`, `cmdCall`, `cmdSms`, `cmdShell` and `cmdIpc` use it. Observed
  with 25093 held, each of `register`, `shell` and `ipc` printed the sentence
  once and exited 1, with no `fatal:` line.
- Two paths deliberately keep their own reporting: `cmdDoctor` says
  `cannot start endpoint: AddressInUse` inside its report format, and `ipc`'s
  rebuild after saving settings reports the failure to the panel as an event,
  because the panel is the only thing listening there.

### The suite says the sentence is one sentence

The busy-port checks tested each printer on its own, which would not notice two
copies of the text drifting apart. `util.errPortInUse` is the single copy, and
`tests/panel_test.sh` now proves the printers agree:

- three new checks (47): `register` on the panel's port exits 1 and adds no
  `fatal:` line, and the whole line printed by `panel`, `gui` and `daemon` is
  compared for equality once all three have run against the same port and the
  same config file. The comparison is guarded against three empty strings, so
  grepping the wrong log fails it rather than passing it.
- `register` stands in for `call`, `sms`, `shell` and `ipc`: it is the only one
  of the five that finishes with no stdin and no number to call, and they all
  bind through `initEndpoint`.

### Verification (2026-12-06)

- `zig build`, `zig build check-windows` and `zig fmt --check build.zig src/`
  clean. The changed commands compile for Windows; they were not run there.
- `zig build test`: 108/108. No unit test covers the message and `initEndpoint`
  needs a real socket, so the panel suite is where this is checked.
- `tests/panel_test.sh`: 47/47, run twice in full; the busy-port section is
  green for `panel`, `gui`, `daemon` and `register`.
- `tests/integration_test.sh`: 61/0 and `tests/tcp_test.sh`: 49/0, because
  `cli.zig` changed how five commands start up.
- CI run `47701174244` on `9d83ad3` is green on all thirteen steps - format,
  ReleaseSafe build, unit tests, the Windows check, and the integration,
  transport, panel and stress suites.

### Known gaps

- `packaging/PKGBUILD` and `packaging/.SRCINFO` are at `pkgver=0.1.1` and the
  package is not in the AUR; publishing needs the maintainer's account and key.
- `tests/gui_smoke.sh` needs a Wayland session and could not run on this
  machine, so the QML panel's own busy-port path was not watched again here.

## Previous increment: the bind names a busy port for the daemon, and the AUR gets its `.SRCINFO` (complete)

The two gaps the last record left: only the two frontends explained a busy
`server.local_port`, so `daemon`, `register` and the interactive commands still
failed with `cannot bind SIP port ...: AddressInUse`, and the AUR had no
`.SRCINFO` to publish. Neither changes the version - both sit under
`Unreleased`, and `0.1.1` stays the released tag.

### The bind, not the probe, explains a busy port

The sentence lived in `panel.warnIfPortInUse`, which only the frontends call -
and they call it because they spawn a dialer. The daemon has no such moment: it
is the dialer, and its own bind is what fails.

- `util.errPortInUse(port, config_path)` holds the sentence now. The panel's
  probe prints it through that, and so does the failing `bind` in
  `Endpoint.init`, so the frontends and the dialer say the same thing and
  `daemon`, `register`, `shell` and `call` get it from the one place that knows
  the port is really taken.
- `cmdDaemon` returns 1 on `error.AddressInUse` instead of letting it reach
  `main`, which printed `fatal: AddressInUse` right after the explanation and
  made a taken port look like a crash. Observed with 25093 held, the whole
  output is now:

  `ERR SIP port 25093 is already in use - another voipdialer is probably running; stop it, or set server.local_port = 0 in <config>`

- `register` and the interactive commands print the same sentence but still end
  on the generic `fatal:` line; that path was left alone.
- The bind is the authority the earlier hints deferred to: the probe can lose a
  race between the check and the child's bind, the bind cannot.

### `.SRCINFO` for `voipdialer-bin`

`packaging/PKGBUILD` was written before there was an AUR repository to put it
in, and the AUR reads `.SRCINFO` rather than the `PKGBUILD` alone.

- `packaging/.SRCINFO` is `makepkg --printsrcinfo` output from the `PKGBUILD`,
  unedited: `pkgbase voipdialer-bin`, `pkgver=0.1.1`, `pkgrel=1`,
  `arch=(x86_64 aarch64)`, the per-arch sources and their `sha256sums`.
  Publishing is copying the two files into the AUR clone, and still needs the
  maintainer's account and key, so it stays a gap.
- The `PKGBUILD` header records how to regenerate it, so the pair cannot drift
  quietly: `cd packaging && makepkg --printsrcinfo > .SRCINFO`.

### Verification (2026-12-06)

- `zig build`, `zig build check-windows` and `zig fmt --check build.zig src/`
  clean. The changed bind path compiles for Windows; it was not run there.
- `zig build test`: 108/108. No unit test covers the message - the bind needs a
  real socket, so the panel suite is where it is checked.
- `tests/panel_test.sh`: 44/44, run twice. The three new checks are the daemon
  on the port the panel holds: it exits 1, names the port, and adds no `fatal:`
  line.
- `tests/integration_test.sh`: 61/0 and `tests/tcp_test.sh`: 49/0, because
  `endpoint.zig` changed; only the text printed on a failed bind differs.
- `makepkg --printsrcinfo` in `packaging/` regenerates `packaging/.SRCINFO`
  identically. The package itself was not rebuilt: `makepkg -f` downloads the
  release tarballs, and nothing the package installs changed.
- CI run `47699496660` on `1a52914` is green on all thirteen steps - format,
  ReleaseSafe build, unit tests, the Windows check, and the integration,
  transport, panel and stress suites.

### Known gaps

- `register` and the interactive commands still add `fatal: AddressInUse` after
  the explanation; only the daemon exits cleanly on it.
- `packaging/PKGBUILD` and `packaging/.SRCINFO` are at `pkgver=0.1.1` and the
  package is not in the AUR; publishing needs the maintainer's account and key.

## Previous increment: the `gui` path refuses a busy port, and an allocator check that always fires (complete)

The two gaps the last record left: the `qs` path still started quickshell for a
dialer that died of `AddressInUse`, and the allocator fix could only be watched
by a probabilistic stress suite. Neither changes the version - both sit under
`Unreleased`, and `0.1.1` stays the released tag.

### One busy-port check for both frontends

`panel.warnIfPortInUse(cfg)` holds the probe and the message now, so the check
is one function instead of one call site: `panel.run` asks it first, and
`cmdGui` asks it after the Windows early return (which lands in `panel.run`
anyway) and before it looks for `qs` or spawns it.

- A held port prints the same `SIP port 25091 is already in use - another
  voipdialer is probably running; stop it, or set server.local_port = 0 in
  <config>` line and exits 1 for `gui` as for `panel` - no QML panel appearing
  over a dialer that is already gone, and no browser tab either when the
  fallback would have served one.
- Asking before `qs` is located keeps the behaviour identical on a machine with
  quickshell (`qs` is installed on this one) and on CI, where it is missing and
  `panel.run` is the fallback: nothing is spawned either way, so the two new
  checks in the panel suite run everywhere.
- The probe is still a hint, not the authority: it gives the port up at once and
  the child binds it for real a moment later, so losing a race to another
  process still surfaces through the dialer's own bind error.
- `tests/panel_test.sh` adds two checks - `gui` on the held port exits 1, and it
  names the port - for 41.

### An allocator check that fails every time

`src/main.zig` builds the process heap through `lockedArena(&arena, &shared)`
rather than inline, so a test can build the same heap and probe it.

- The test holds `shared.mutex`, starts a thread that allocates, waits for that
  thread to say it has started, sleeps 100 ms, and asserts the allocation has
  not finished; then unlocks, joins, and asserts it did. A heap wired to the
  bare arena finishes at once, and the test fails.
- That is the lock, not the crash: the crash needs two threads to reach the arena
  in the same instant, which no test can stage. What this backs is the claim
  "the allocator every thread uses serialises its allocations" - the property
  `0285571` added and the stress suite could only sample.
- Checked by breaking it: with `lockedArena` returning `arena.allocator()`,
  `zig build test` reports `107/108 passed, 1 failed` on exactly this test; the
  restored tree is `108/108`.

### Verification (2026-12-06)

- `zig build`, `zig build check-windows` and `zig fmt --check build.zig src/`
  clean. The helper and the port check compile for Windows; neither was run
  there.
- `zig build test`: 108/108, one more than before; the temporary bare-arena
  version fails 107/108.
- `tests/panel_test.sh`: 41/41, the two new `gui` checks included. The busy
  `gui` run printed only the port line and left no `qs` behind.
- `tests/integration_test.sh`: 61/0, `tests/tcp_test.sh`: 49/0. Neither touches
  the GUI, but `cli.zig` and `main.zig` changed, so they were run again.
- `tests/stress_test.sh` was not re-run: it takes 32 s and nothing on the path
  it exercises changed - `lockedArena` builds the same wrapper `main` built
  inline before.
- CI run `47693524960` on `3146bec` is green on all thirteen steps, the unit
  tests and the panel suite among them.

### Known gaps

- The `gui` check is the same hint the panel's is, so a process that takes the
  port between the probe and the dialer's own bind still fails the old way.
- `packaging/PKGBUILD` builds `voipdialer-bin` 0.1.1 but it is not in the AUR;
  publishing needs the maintainer's AUR account and key.

## Previous increment: a stress suite, a busy-port guard, and `0.1.1` (complete)

The three follow-ups the last record listed: `v0.1.0` still carried the
allocator abort, nothing in the suites would notice a concurrency regression,
and the `gui` fallback still opened a browser for a panel it could not keep.

### The stress suite

`tests/stress_test.sh` gives each instance its own fake PBX and SIP port, then
places 45 calls per instance in four processes at once, so 180 calls run with
four processes allocating concurrently. A call is hung up on stdin 0.4 s in, so
the next one starts while the previous one's threads are still winding down -
the window the bare arena used to lose.

- Three checks: no call exited non-zero, every call was answered (the PBX's
  `INVITE answered` line), and every call was hung up (`<- BYE`), so an abort
  cannot hide behind a call that never got that far. One run is about 32 s.
- It is a stress check, not a deterministic one. Measured here: the pre-`0285571`
  binary (`/tmp/vd-old`) failed two runs with 2 and 1 aborts in 180 calls
  (`incorrect alignment`, `@memcpy arguments alias`); the current binary
  passed two runs with 0 in 180. A reverted allocator therefore fails the
  suite most of the time, not every time.
- `.github/workflows/ci.yml` runs it as its own step, after the panel suite.

### A pinned port that is already taken

`voipdialer panel` (and so the `gui` fallback) spawned the dialer and printed
its URL before the child found the port busy, so the browser opened a page whose
server was already gone; with the `daemon` unit running, that was silent apart
from one line in the terminal.

- `panel.run` now binds the configured `server.local_port` as a plain UDP
  socket before it does anything else (nothing when the port is 0, the
  ephemeral default). A held port prints
  `SIP port 25091 is already in use - another voipdialer is probably running;
  stop it, or set server.local_port = 0 in <config>` and exits 1, before the
  dialer is spawned and before the browser is opened.
- The probe is a hint, not the authority: it gives the port up at once and the
  dialer binds it for real a moment later, so a process that takes it in
  between still fails the old way. It binds the wildcard address, which is what
  the dialer binds, so it also sees an instance that holds 127.0.0.1 only.
- The `qs` path is not covered: there the dialer is Quickshell's child and the
  line above is all the user gets. The probe was compile-checked for Windows
  with `zig build check-windows`, not run there.
- `tests/panel_test.sh` starts a second panel on the port the first one holds
  and checks that it exits 1, names the port, and prints no `panel: http://`
  line (39 checks now).

### Verification (2026-12-06)

- `zig build`, `zig build check-windows`, `zig fmt --check build.zig src/`
  clean. The probe compiles for Windows; it was not run there.
- `zig build test`: 107 unit tests, unchanged - the probe needs a real socket,
  so the panel suite is what covers it.
- `tests/panel_test.sh`: 39 checks, 0 failed, twice (three new ones).
- `tests/stress_test.sh`: 3/3, three runs, about 32 s each; `/tmp/vd-old` (the
  binary before `0285571`) failed its two runs with 1 and 2 aborts in 180
  calls.
- `tests/integration_test.sh`: 61/0 (its doctor JSON assertion pins the version,
  so it now expects `0.1.1`), `tests/tcp_test.sh`: 49/0.
- CI run `47646510276` on `4fb95eb` is green on all thirteen steps,
  including the new "Stress suite (concurrent calls, shared allocator)".

### The release

- `v0.1.1` is tagged on `4fb95eb`; the release workflow (`47646512359`) is
  green and the release carries the four tarballs and `SHA256SUMS`.
- The published `x86_64` tarball was downloaded: `sha256sum -c` passes,
  `voipdialer version` says `0.1.1`, `doctor --json` says `ok` with that
  version, and a second `panel` on the running one's pinned port exits 1 with
  the busy-port line - so the two things this tag is for are in the artifact.
- `packaging/PKGBUILD` is at `pkgver=0.1.1` with the two new `sha256sums`;
  `makepkg -f` built it and the packaged binary reports `0.1.1`.

### Known gaps

- The stress suite is probabilistic: a reverted allocator fails it most of the
  time, not every time (1-2 aborts per 180 calls here). ThreadSanitizer would
  be deterministic but still cannot be built on this machine (`libtsan` wants
  `linux/scc.h`).
- At this tag the busy-port probe was in the browser panel only; the Quickshell
  path was closed in the next increment. A `daemon` that holds the port still
  reports through the dialer's own bind line, and the probe was
  compile-checked for Windows, not run there.
- CI step logs still need repository admin, so the runs above are known green
  from the job and step list, not from what the steps printed.
- The aarch64 Linux, Windows and macOS tarballs were cross-built, never run.

## Previous increment: the shared allocator takes a lock (complete)

One CI run failed on `b7ea5dc` in the panel suite and its step log could not be
read back (the logs endpoint wants repository admin), so the failure was put
down as a suspected flake. It was not: re-running `tests/panel_test.sh` locally
reproduced it, one run in eight, with nine checks failing from the second call
onwards - the point where the panel's `ipc` child stops answering, because the
child had died.

A core dump from that child (`coredumpctl info`) named the abort: `sip.parse`
-> `Allocator.dupe` -> `memcpyAlias`, reached through `placeCall` -> `transact`
-> `waitResponse`. `dupe` copies into a fresh allocation, so the panic means the
allocator handed back memory that overlapped the source. The same crash had
left cores behind on earlier days, from both `call 1002` and `ipc`.

`main` gave every thread one `ArenaAllocator`, and an arena keeps its bump
pointer without a lock: two threads allocating at the same moment read the same
`end_index` and are handed the same bytes. That is a real overlap, not a
false alarm from the check, and it also explains the second panic shape
(`incorrect alignment`) seen under load. Nothing else in the process can do
this - the panel's own `GeneralPurposeAllocator` is thread-safe, and the
endpoint's `responses` list is mutex-guarded, with entries freed only after
`orderedRemove`.

- Fix: `main.zig` shares the arena through `std.heap.ThreadSafeAllocator`, so
  `alloc`, `resize` and `free` are serialised. The arena is still never really
  freed before exit; the lock only makes it safe to share.
- Measured with four concurrent `call 1002` loops (180 calls): the old binary
  aborted 3 times (`@memcpy arguments alias`, `incorrect alignment`), the fixed
  one 0 times. ThreadSanitizer would have been the direct check but cannot be
  built here (`libtsan` wants `linux/scc.h`).
- The suites were re-run after the change: unit tests, integration, TCP and the
  panel suite.

A second, unrelated flake turned up in the same suite while re-running it: "the
fallback serves the panel" failed once in six runs. The `gui` fallback starts a
second panel, which started a second dialer on the same `local_port` as the
panel already running above it, so that child always died of `AddressInUse` and
took the fallback panel with it - the URL only appeared first because printing
it happens to come before the child notices. The test now gives the fallback
its own port and storage, waits for the exact line it asserts, and checks that
the fallback's dialer stays up (36 checks now).

What this does not settle: the CI step log itself is still unreadable without a
token, so the link between this abort and the `b7ea5dc` failure rests on the
local reproduction matching it check for check, not on reading that log.
`pkexec` is no help there - the 403 comes from GitHub's authorization, not from
file permissions on this machine. `v0.1.1` is the tag that ships this fix;
the `v0.1.0` tarballs are from before it.

## Previous increment: doctor JSON, log levels, a headless daemon, packaging (complete)

The three follow-ups the last record listed: machine-readable doctor output
and log levels, a systemd user unit (which needed a headless mode to run) and
a first tag with release artifacts.

### `doctor --json` and `--log-level`

`cmdDoctor` printed its checks with `std.debug.print`, so a support ticket had
to quote indented text and nothing could read the result. The checks now go
through `DoctorReport` in `src/cli.zig`: each is recorded with its section and
a verdict (`ok`, `missing`, `failed`) and rendered either as the same indented
text on stderr or, with `--json`, as one object on stdout. One set of checks
feeds both, so the two cannot drift.

- `{"ok": ..., "version": ..., "config": ..., "sections": [{"name": ...,
  "checks": [{"status": ..., "message": ...}]}]}`, two-space indented with
  `std.json.stringify`.
- The text output is unchanged byte for byte (checked against the same
  config); `[x]` still fails the run (exit 1), `[ ]` does not.
- `--json` writes nothing to stderr (checked), so stdout is the document.
- `--log-level debug|info|warn|error` (any case; `warning` and `err` too)
  replaces the old debug-only switch: `util.min_level` is compared in
  `levelEnabled`, `-v` means `debug`, the default is `info`, and an unknown
  level exits 2. `init` under `warn` or `error` prints only the "Next:" line.

### A headless daemon

A registered dialer only existed while `shell` or the panel was open, so a
machine could not take a call by itself and a systemd unit had nothing to run.
`voipdialer daemon`:

- registers (exit 1 when that fails, so the unit retries), and logs the
  account and whether calls are answered;
- with `dial.auto_answer` answers at once, and refuses a second caller `486`
  instead of silently parking the call in progress;
- without it rings for `dial.ring_timeout_secs` and then declines `480`,
  logging why;
- stores incoming texts like `shell`, logs them and DTMF, ends a call on
  `BYE`/`CANCEL` through `remoteHangup` (which the shell's handler already
  did, so the first daemon run logged no call end until it was added), and logs
  the call going up and over;
- SIGTERM/SIGINT store to an atomic in a `callconv(.c)` handler, the loop
  stops at the next turn, hangs up and unregisters, exit 0.

`packaging/voipdialer.service` runs it under the user manager
(`WantedBy=default.target`, `Restart=on-failure`, `RestartSec=10`,
`KillSignal=SIGTERM`).

### Packaging

- `packaging/make-dist.sh` cross-builds ReleaseSafe for `x86_64-linux-gnu`,
  `aarch64-linux-gnu`, `x86_64-windows-gnu` and `aarch64-macos` and packs one
  tarball each: the binary at the top (`.exe` on Windows, no `.pdb`), `gui/`
  with `@BIN@` filled in, `dialer.toml.example`, the docs, both desktop
  entries and the icon; the Linux tarballs add the unit. `SHA256SUMS` sits
  beside them.
- `.github/workflows/release.yml` on a `v*` tag: checks the tag against
  `const version` in `src/cli.zig`, runs `zig fmt --check` and `zig build
  test`, runs the script, and publishes the tarballs and `SHA256SUMS` with
  generated release notes.
- `packaging/PKGBUILD` (AUR `voipdialer-bin`) installs the released Linux
  tarball for `x86_64`/`aarch64`. It is a `-bin` package because the project
  needs Zig 0.14.1 specifically and Arch's `zig` moves ahead.

### Verification (2026-12-06)

- `zig build`, `zig fmt --check build.zig src/`, `zig build check-windows`
  clean.
- `zig test src/main.zig -lc`: 107 tests. New: level parsing and filtering
  (including that `warning`/`err` work and an unknown level is rejected), the
  report's sections and verdicts through `std.json.parseFromSlice`, and that a
  `[ ]` check does not fail the run.
- `tests/integration_test.sh`: 61 checks, 0 failed. New: `doctor --json` exits
  0 against the fake PBX, the JSON parses and carries config and network
  sections with the right port, and stderr is empty; the daemon answers, logs
  the call and its shutdown and exits 0 on SIGTERM; without `dial.auto_answer`
  the server sees `480` after the ring timeout.
- `tests/tcp_test.sh` 49/0, `tests/panel_test.sh` 35/0. `tests/gui_smoke.sh`
  gave 7/1 on the first run after the rebuild and 8/0 twice after it: the
  usual coordinate flake on a fresh QML cache, not a failure of this change.
- All four cross-builds produced what they should (`file`: ELF x86-64, ELF
  aarch64, PE32+, Mach-O arm64); `packaging/make-dist.sh` packed four
  tarballs; the x86-64 Linux one was extracted and its binary ran
  `doctor --json` with `ok: true`.
- The release workflow ran on the tag: run `47635766446` is `success`, and the
  release (`v0.1.0`) carries four tarballs and `SHA256SUMS`. The published
  x86_64 tarball was downloaded, its checksum passed `sha256sum -c`, and its
  binary ran `version`, `doctor --json` (`ok`, 9 sections) and `panel` (the
  page URL was printed).
- The CI run on `b7ea5dc` failed in the panel suite: the check-run annotation
  only says "Process completed with exit code 1" and the step log needs admin
  rights. The next run on the same `src/` and `tests/` (`8cfd0fb`, docs after
  it) is green, and the suite passed three times in a row locally, so it is
  treated as a timing flake; which check failed is unknown.
- The daemon ran under the real user manager as one transient unit
  (`systemd-run --user`): registered, answered, logged to the journal, and
  `systemctl --user stop` ended it with `daemon: stopped`. The unit file
  passes `systemd-analyze --user verify` with the binary path filled in.
- `packaging/PKGBUILD` was built with `makepkg -f` on this machine, and the
  package's binary ran from the package root: `version`, `doctor --json` (ok),
  and `panel` found `usr/share/voipdialer/gui` (its URL line was printed).

### Known gaps

- The JSON has no schema version (`version` is the dialer's), so a consumer
  cannot tell a changed layout from a changed build.
- `--log-level` is a global option (accepted before the command only), and
  there is no per-module filter.
- The daemon answers one call with one global policy; a caller behind an
  active call is always refused, and that `486` path was read, not observed
  (the fake PBX's second INVITE drives call waiting, not a busy line).
- The daemon has no control channel: no DTMF, no transfer, no hang-up except
  SIGTERM, and recording starts and stops with the call.
- The aarch64 Linux, x86_64 Windows and aarch64 macOS binaries were
  cross-compiled, never run.
- The workflow's step logs need admin rights on the repository, so only the
  run-level `success` was read, not what each step printed.
- `packaging/PKGBUILD` landed after the tag, so the `v0.1.0` source tarball
  does not contain it; an AUR upload carries the file itself.
- Nothing is signed: `SHA256SUMS` arrives over TLS from GitHub, and no
  signature file exists.

## Previous increment: the panel is locked down, CI runs the suites, docs (complete)

### The panel is no longer an open port

`src/panel.zig` bound 127.0.0.1 on a random port and answered anything that
found it, so any local process (or a page in the browser you already have
open, with a cross-site `POST` or DNS rebinding) could place calls. The port
was the only secret, and a random port is not one.

The page is now served under `/<token>/`, 32 hex characters from
`std.crypto.random`, printed in the URL and nowhere else. Findings:

- `tokenRoute()` compares the path against the token and returns the route
  after it, so every route (`/`, `/api/poll`, `/api/command`) needs it; a
  path without it is a plain 404, which does not confirm the server exists.
- `trusted()` refuses a request whose `Host` is not our `127.0.0.1:<port>`
  (that is the DNS-rebinding case: the browser thinks it is on the
  attacker's domain and sends that host), whose `Origin` is present and not
  `http://127.0.0.1:<port>`, or whose `Sec-Fetch-Site` is present and not
  `same-origin`/`none`.
- curl and the tests send no `Origin`/`Sec-Fetch-Site` and always send the
  matching `Host`, so a script that already knows the token still works;
  that is fine, because knowing the token means it read the URL.
- The page's two `fetch` calls are relative now (`api/poll`,
  `api/command`), so the token path is carried by the URL itself and the
  page has no idea what the token is. Opened without the trailing slash,
  `/<token>` answers 301 to `/<token>/`, because a relative fetch from the
  bare path would resolve to `/api/poll` and lose the token.
- Responses add `Referrer-Policy: no-referrer` and
  `X-Content-Type-Options: nosniff`.
- The token is generated per launch with `util.randomHex(heap, 16)`; a
  restart gives a new one, and nothing logs it (only the URL line does).

### CI

`.github/workflows/ci.yml`, one job on `ubuntu-latest`: Zig 0.14.1 via
`mlugg/setup-zig`, `ffmpeg` and `libopus0` installed (the fake servers use
the Opus library to encode, and the dialer needs ffmpeg to send H.264), then
`zig fmt --check`, a ReleaseSafe build, `zig build test`, `zig build
check-windows`, and the three end-to-end suites. `gui_smoke.sh` is not run:
it needs a sway session and ydotool, and it skips itself without them, so a
green CI run still says nothing about the QML panel.

The three scripts that hard-coded `.toolchain/zig/zig` now fall back to
`zig` on `PATH`, which is what CI installs.

The first run failed at the transport suite, and the logs are not readable
without admin rights on the repository. The cause was reproducible by
hiding `parec`/`pactl` from `PATH`: a runner has no microphone, so the
dialer sent no RTP and the four packets-from-us checks failed (including
"negotiated opus", which reads the first client packet). The suite now
checks for a capture source once and reports those four as `SKIP` with the
reason, and CI starts PulseAudio with a null sink, whose monitor is a real
source, so they run there instead. Verified locally both ways: 49/0/0 with
audio, 45/0/4 without. The second push (`12b0643`) is green: all twelve
steps, including "Give the dialer a silent capture source". Whether the
four checks ran or skipped there cannot be read without admin rights on
the repository, but the step prints `pactl list short sources`, so the
run page says which.

### Docs

`CHANGELOG.md` (Keep a Changelog: everything is under `Unreleased`, because
nothing is tagged yet), `SECURITY.md` (private reporting through GitHub,
scope, and what is deliberately not a vulnerability: the panel token is a
capability, plain RTP and unencrypted video are the documented defaults),
and `CONTRIBUTING.md` (build rules, the test commands with their counts,
style, the PR checklist).

### Verification (2026-12-06)

- `zig build`, `zig fmt --check src/`, `zig build check-windows` clean.
- `zig test src/main.zig -lc`: 104 tests passed (two new: the origin/host
  checks and the token route).
- `tests/panel_test.sh`: 35 checks, 0 failed. New: the address carries a
  32-character token, the page and a command without the token are 404, the
  bare token path redirects (301) so a relative `fetch` keeps the token, a
  cross-site `POST` is 403, a request with another `Host` is 403, and the
  refused requests placed no call (the PBX log has no INVITE).
- `tests/integration_test.sh` 51/0 and `tests/tcp_test.sh` 49/0, unchanged.
- The page's JavaScript passes `node --check`; the token URL was not opened
  in a real browser here, so what a browser does with a relative `fetch` and
  the `Sec-Fetch-Site` header is covered by unit tests only.
- The workflow ran on GitHub: the first push (`8f401fe`) failed in the
  transport suite (no microphone on the runner), and the second
  (`12b0643`) is green on every step.
- The run's step logs are not readable without admin rights, so what the
  runner printed (and whether the four capture checks skipped) is inferred
  from counts and from reproducing the failure locally, not read.

### Known gaps

- The panel token is a capability, not a login: whoever reads the printed
  URL can drive the dialer, and it lives as long as the process. A
  screenshot or a shared terminal leaks it, and that is outside the dialer's
  control.
- CI covers Linux only: the Windows job is a compile check, and audio,
  `gui_smoke.sh` and the QML panel never run there.
- The transport suite can report 4 `SKIP`s in CI if the sound server does
  not come up on the runner; the badge stays green either way, so a green
  run means 45 checks at worst, not 49.
- The QML panel and the page's JavaScript are still not covered by an
  automated check.

## Previous increment: transfer, call waiting and session timers (complete)

The three features a business phone is judged on that were still missing.

### Blind transfer

`voipdialer transfer <target>` (or `t <target>` in a call, or the `transfer`
field in either panel) sends an in-dialog `REFER` to the far end:

- `Refer-To: <sip:target@domain>`, built with the same target resolution as
  a call, plus `Referred-By` and `Refer-Sub: false` (RFC 4488), so no
  implicit subscription is created and the 2xx is the whole verdict.
- A digest retry on 401/407, like every other request.
- 2xx ends the call with BYE and records the status as `transferred`; a
  3xx-6xx leaves the call up and returns `transfer rejected`.
- A call waiting behind the active one is resumed when the active one is
  transferred away.

### Call waiting

`Endpoint` now has two slots: the active dialog and session, and `parked`,
an answered call held with `a=sendonly`.

- A second INVITE while a call is up is accepted (100/180) and pushed as
  `incoming_call`; a third caller gets 486. The state stays `active`, and
  the `state` line carries `waiting` so both frontends keep the banner up.
  (It used to be overwritten with `ringing_in`, which made the parking
  impossible - the first integration run caught it.)
- `answer()` parks the active call first (re-INVITE `sendonly`), then
  answers the waiting one; `swap` holds the active one and resumes the
  parked one; `hangup` ends the active call and resumes the parked one
  automatically; `decline` leaves the active call untouched.
- A BYE is matched against both Call-IDs: one for the parked call arrives
  as `remote_bye_parked` and closes only that call. Declining or
  cancelling a waiting call no longer resets the active call's state.
- State: `waiting` (a second call is ringing) and `parked` (peer on hold).

### Session timers and PRACK

- INVITEs advertise `Supported: 100rel, replaces, timer` and offer
  `Session-Expires: 1800;refresher=uac` with `Min-SE: 90`. A `422` retries
  with the server's `Min-SE`; a 200 without `Session-Expires` means the
  server has no timer.
- Answering a caller that offered a timer echoes the interval with
  `refresher=uas`, so we refresh in both directions.
- `pump()` refreshes with an in-dialog re-INVITE at half the interval; if
  the far end was the refresher and stays silent past the interval, the
  call ends. A failed refresh retries in a minute instead of hanging up.
- A reliable 18x (`RSeq`) is answered with `PRACK`/`RAck` (RFC 3262); the
  unmatched 200 to a PRACK is dropped by capping the response queue at 64.

### Verification (2026-12-06)

- `zig build`, `zig fmt --check src/`, `zig build check-windows` clean.
- `zig test src/main.zig -lc`: 102 tests passed (one new: timer header
  parsing for uac/uas/absent and `Min-SE`).
- `tests/integration_test.sh`: 51 checks, 0 failed. New: a REFER transfer
  (202, `Refer-Sub: false`, `Referred-By`, BYE after it) and call waiting
  (second INVITE, `sendonly` hold on answer, `sendrecv` resume on hangup,
  swap refused with nothing waiting). The fake PBX now answers in-dialog
  re-INVITEs properly (it used to treat them as new calls) and echoes
  `Session-Expires`.
- `tests/tcp_test.sh` 49/0, `tests/panel_test.sh` 28/0 (the transfer a
  panel command now performs, and the new page controls), `tests/gui_smoke.sh`
  8/0 with `qs` present, so the QML loads without errors.
- The page's JavaScript passes `node --check`; the new transfer field and
  swap button were not clicked in a browser.

### Known gaps

- Two calls at most; no conferencing and no attended transfer (hold one
  call, dial a second, complete); the transfer is blind only.
- A far-end re-INVITE is applied to the call it addresses, active or parked;
  only a re-offer that drops the call's settled codec is still answered 488.
- No REFER progress reports (we ask for none), so a transfer the PBX
  accepts and then fails cannot be reported.
- Session timers are always ours; the "the far end refreshes" branch is
  only exercised by unit tests, not end to end.

## Previous increment: the panel is no longer Quickshell-only (complete)

The GUI was a Quickshell config, and Quickshell is a Wayland layer-shell
client, so the panel could not exist on Windows or macOS. There are now two
frontends over one control channel: the QML one, and a browser page the binary
serves itself, so `voipdialer panel` is the GUI on every platform with nothing
installed but a browser.

### The server

`src/panel.zig` listens on 127.0.0.1:0 (an ephemeral port, printed on stderr),
serves `gui/panel.html`, and starts `voipdialer ipc` as a child with piped
stdin/stdout.

- `GET /api/poll?since=N` returns the current `state` object plus every
  protocol line the page has not seen: events (`ready`, `message_sent`, ...)
  and snapshots (`contacts`, `threads`, `thread`, `history`, `settings`).
  State lines are kept apart from the event buffer - there is only ever one
  current state - and the buffer holds 512 lines. A page that missed more is
  told `reset: true` and asks for the snapshots again.
- `POST /api/command` writes one command line to the dialer's stdin, so the
  page sends exactly the commands the QML panel sends (`call`, `mute`, `sms`,
  `save-settings`, ...). A body with a newline is refused: one command per
  request.
- `Connection: close`, one thread per request (a browser's preconnect socket
  must not stall a poll), at most 32 in flight, `no-store` on everything.
- The listener is polled with a 500 ms timeout (`std.posix.poll`, or `WSAPoll`
  on Windows, which has neither `poll` nor a way to interrupt `accept`), so the
  loop notices the dialer exiting. SIGTERM/SIGINT/SIGHUP kill the child before
  exiting, so `kill` on the panel cannot leave a registered dialer behind; on
  Windows the console shares Ctrl+C with the child.
- `findGuiDir` moved here from `cli.zig` and now takes the file to look for:
  `gui` looks for `shell.qml`, `panel` for `panel.html`, in
  `$VOIPDIALER_GUI`, `<prefix>/share/voipdialer/gui`, the checkout's `gui/`, or
  a `gui/` beside the binary.

### The page

`gui/panel.html` is one self-contained file (inline CSS and JS, no network
assets): the five tabs of the QML panel - dial pad with DTMF, contacts with
local search and sync, message threads with queued sends and an AI summary,
call history, and the Setup form - over the same behaviour model
(`applyState`, `handleLine`, `openThread`, pending messages, notice line).

- The Setup form is generated from the same row description the QML uses
  (`server.host` text, `audio.codec` choice, `account.password` secret, device
  datalists), collected into one object and sent as `save-settings <json>`, so
  the page never parses or writes TOML.
- Draft bubbles appear faded until `message_sent`, as in the QML, and opening
  a thread marks it read (`thread <peer>`).
- The messages tab keeps its conversation list beside the open thread (a 36%
  column, at least 116 px) instead of swapping it out, and marks the open row,
  so the `‹` back button is gone: the list is always there to pick from. A row
  is the contact's name over the number it was sent to, then the last line and
  the time; a number the book does not know is its own label and is not printed
  twice. The list repaints only when its contents change, and the open row's
  mark is part of them, so its `scrollTop` is saved and restored around it.
- With no thread open the pane reads `pick a conversation` and the composer,
  `call` and `ai` are disabled, so nothing can be aimed at no peer.
- Lists and the form are only repainted when their contents change, so a poll
  every 350 ms cannot wipe out a half-typed value.
- `VOIPDIALER_NO_BROWSER=1` skips `xdg-open`/`open`/`start` (tests, headless
  boxes).

`gui` keeps the Quickshell panel where it exists and falls back to this one
when `qs` is missing. On Windows it does not fall back to the page: the desktop
app is `VoIPDialer.exe` (WebView2, its own window with no address bar), so `gui`
starts the host beside the binary and stays with it, and passes
`VOIPDIALER_CONFIG` so the account the command line resolved is the one the
window shows. The browser page is left for a plain build with no host beside
the dialer. `panel` always opens the browser page - that is what the host runs
behind the window.

### Verification (2026-12-06)

- `zig build` exit 0; `zig build check-windows` exit 0 (`WSAPoll` and the
  Windows browser launch compile); `zig fmt --check src/` clean.
- `zig test src/main.zig -lc` - "All 101 tests passed". New: request parsing
  (partial body, head only, query string), the poll buffer (state kept apart
  from events, only unseen lines, reset when the page fell behind), and GUI
  directory lookup for both files.
- `bash tests/panel_test.sh` - 22 passed, 0 failed, twice. It starts the fake
  PBX, runs `voipdialer panel`, and drives the HTTP API: page served with all
  five tabs, the `ready` event and the `registered` state, `call 1002` ->
  active -> `mute` -> muted -> `hangup` -> idle (answered INVITE and BYE at the
  PBX), `sms` -> `message_sent` with the MESSAGE received, `settings` ->
  `save-settings` -> `settings_applied` -> the new value read back, `gui` with
  no `qs` on PATH falling back to this panel, and SIGTERM taking the dialer
  child with it. `spawn` reports a missing executable from `wait`, not
  `spawn`, so the fallback checks `PATH` for `qs` first - found by running the
  fallback by hand.
- The page's JavaScript was checked with `node --check` and driven through
  `handleLine`/`render` against a stub DOM (state, contacts, threads, thread,
  history, settings, every event, tab switching, an outgoing message): the
  form renders, values are escaped, bubbles appear.

### Known gaps

- The page's layout and tab switching are now checked in a real browser (see
  "The browser panel, looked at"); focus order, scrolling inside long threads
  and anything on Windows remain unseen (the increment "compiles", it is not
  "supported").
- The port has no authentication. It is loopback-only, but any local process
  that finds the port can drive the dialer, so the printed URL is a capability.
- Closing the tab does not stop anything: the panel and the dialer keep running
  until the process is stopped. There is no quit button.
- Two tabs share one dialer: the state is common, so they would fight over the
  open thread (only the view; the call is unaffected).
- There is no native (toolkit) window on Windows; the GUI is a browser page.

## Previous increment: SRTCP, so an encrypted call reports too (complete)

The previous increment left RTCP off on an SRTP call, because plaintext
reports on a session the SDP calls encrypted would either be dropped by the
peer or leak call metadata. The same reports now travel wrapped in SRTCP, so
`s` shows loss, jitter and RTT on an encrypted call as well.

### The envelope

`src/srtp.zig` gained `Control`, one direction of an SRTCP stream (RFC 3711
3.4): the compound RTCP packet, the four-byte E-and-index word, then the
ten-byte tag.

- Session keys come from the same master key and salt under labels 0x03
  (encryption), 0x04 (authentication) and 0x05 (salt), so one master key
  never derives both the SRTP and the SRTCP keys (RFC 3711 4.3.2).
- The first eight octets stay in the clear — version, length and the
  reporting SSRC — and the rest of the compound packet is encrypted with
  AES-CM, IV = salt XOR SSRC XOR index, the same construction as SRTP but
  with the 32-bit index instead of ROC || SEQ.
- The tag covers the whole packet including the E/index word and the clear
  header, and SRTCP has no rollover counter to mix in. The index starts at
  zero and increments modulo 2^31 after each packet, so a replayed packet
  presents an index that has been used already.
- The receiver keeps a separate 64-packet replay mask over the peer's indices
  and only accepts one after the tag verifies; an unencrypted packet (E = 0)
  is accepted unmodified, as the RFC allows.

### On the session

- `enableSrtp` now also builds both SRTCP directions, and `start` starts the
  report thread on an encrypted call instead of warning that it cannot.
  `rtcpLoop` unprotects each datagram before `handleReport` sees it, and
  `sendReport` protects the compound packet before it goes out.
- A datagram that fails the tag or the replay check is dropped and the loop
  keeps running; the old "RTCP disabled on an SRTP call" warning is gone.

### Verification (2026-12-06)

- `zig build` exit 0; `zig build check-windows` exit 0; `zig fmt --check`
  clean on the touched files.
- `zig test src/main.zig -lc` — "All 98 tests passed". New: FFmpeg's
  `libavformat/tests/srtp.c` vector decrypts to a valid RR about
  0x87654321 and re-encrypts byte for byte at index 3 (tag included), an
  encrypted round trip keeps the header readable and increments the index,
  replay and a flipped byte are rejected, a packet too short for a report is
  rejected, and the SRTCP keys are checked to differ from the SRTP ones.
- `bash tests/integration_test.sh` — 39 passed, 0 failed. New: the fake PBX
  answers an SAVP offer with its own SDES key, advertises the RTP port it
  actually bound so the reports come back to it, and logs
  `SRTCP report from client (index 0, 54 bytes)` for an encrypted call.
- `bash tests/tcp_test.sh` — 49 passed, 0 failed.
  `bash tests/gui_smoke.sh` — 8 passed, 0 failed.

### Known gaps

- No SRTCP re-keying and no MKI, and a call that rekeys is out of scope.
- Video RTP still has no RTCP; only the audio stream is reported.
- The fake PBX checks the SRTCP envelope (E bit, index, length) but never
  decrypts it, so the keystream is covered by the unit tests only.

## Previous increment: RTCP sender and receiver reports (complete)

A call had no view of the network: the packet counters were internal and
nothing measured loss, jitter or latency. `s` in a call now prints

```
media:      in 69 out 0 lost 1 jitter 20 ms rtt unknown
```

### The module

`src/rtcp.zig` builds and parses only what a two-party call needs: SR (200),
RR (201), SDES (202) with one CNAME item, and the 24-byte report block. A
compound packet is a report followed by SDES, and the parser walks a whole
compound packet instead of assuming one packet per datagram.

- The accounting follows RFC 3550 A.1 (duplicates and reordered packets are
  not loss, a wrap past 65535 bumps `cycles`, and a jump of more than 3000
  resets the stream because the sender restarted) and A.8 (the smoothed
  interarrival jitter, scaled by 16 in fixed point, converted with the
  codec's clock).
- The report block carries the cumulative loss as a 24-bit signed number, so
  a stream with duplicates can go negative, and the fraction lost since the
  previous report, which is why `reportBlock()` moves the prior counters on.
- RTT is RFC 3550 6.4.1: `A - LSR - DLSR`, where LSR/DLSR echo our own SR.
  An LSR that is not the last SR we sent is ignored, so a late reply cannot
  measure the wrong interval.
- NTP stamps are the 64-bit SR timestamp, and LSR, DLSR and the RTT all use
  the middle-32-bit units the RFC defines.

### On the session

- `Session.create` binds RTCP on `audio_port + 1` right after the RTP socket,
  which is where the peer sends reports by default. If that port is taken the
  call goes on without RTCP and logs why.
- `rtcpLoop` is its own thread with a 100 ms receive timeout: it sends the
  first report 1 s in, so the figures exist before the first five-second
  interval, then one every 5 s. An SR when RTP went out since the last
  report, an RR otherwise, which is the RFC's rule.
- The destination follows `remote_audio`, so it uses the latched symmetric
  RTP source + 1 rather than what the SDP advertised.
- `rtcp_rx` is shared by `recvLoop` (per packet), the report thread (SRs and
  echoed RRs) and the status reader, guarded by `rtcp_mutex`. `rtcp_tx` is
  only touched by the report thread, so it needs no lock.
- SRTCP was not implemented yet, so an SRTP call did not start the report
  thread and a warning said why (added in the next increment).

### Verification (2026-12-06)

- `zig build` exit 0; `zig build check-windows` exit 0;
  `zig fmt --check` on the touched files clean.
- `zig test src/main.zig -lc` — "All 95 tests passed". New: SR round trip
  through `parseSenderReport`/`findBlock`, a compound RR + SDES packet, loss
  and jitter against hand-computed figures (arrivals 0/25/40/65 ms apart →
  `lost 0`, `jitter 875 µs`), a gap reported as `lost 1` with
  `fraction 51`, a wrap past 65535, late and duplicate packets, a sender
  restart, the NTP middle bits, RTT from an echoed block (250 ms exactly,
  150 ms with a 100 ms DLSR) and malformed input (empty, version 1,
  over-long, RTP).
- `bash tests/integration_test.sh` — 36 passed, 0 failed. New: the fake PBX
  binds its RTCP socket on its own RTP source + 1, logs `RTCP RR from
  client` and drops frame 20, so `s` at t=3 s shows
  `media: in 69 out 0 lost 1 jitter 20 ms`; a check asserts that line.
- `bash tests/tcp_test.sh` — 49 passed, 0 failed.
  `bash tests/gui_smoke.sh` — 8 passed, 0 failed.
- Scratch run (in /tmp, not in the repo) with `audio.capture = true` so RTP
  goes out too: the client sent two `RTCP SR from client (84 bytes)`
  packets, the fake PBX echoed the SR, and `s` printed
  `media: in 69 out 138 lost 1 jitter 20 ms rtt 16 ms`, then
  `in 143 out 288`. The 16 ms is the fake PBX's 20 ms poll plus its
  `recvfrom` timeout, not loopback latency.

### Known gaps

- No SRTCP yet: an SRTP call got no reports at all (they were skipped
  rather than sent in the clear).
- Video RTP has no RTCP; only the audio stream is reported.
- The interval is a fixed 5 s: no bandwidth-based scaling for many
  participants and no randomised send time after the first report.
- No AVPF feedback (NACK, PLI, REMB) and no XR blocks. The peer's fraction
  lost and jitter about *our* audio are parsed but not shown.
- The fake PBX's RR is a stub: it echoes LSR with DLSR 0, so the scratch
  RTT is a lower bound of the real path.

## Previous increment: a panel you can move, and in-app settings (complete)

### Moving the panel

A wlr-layer-shell surface has no move request: its place is anchors plus
margins, and margin writes are double-buffered with no "applied" notification.
Dragging one while reading item-local pointer coordinates therefore fights its
own pending writes — a 300 px test drag moved the card 983 px. The surface is
now full-screen and never moves; the 380x600 card is an ordinary `Item` inside
it, dragged in Qt's coordinate space, and `mask: Region` keeps everything but
the card click-through (the same approach the Magikos bar and notification
popups use).

Wayland reports item-local coordinates against the transform a grab started
with, not the moving card, so the handler snapshots the card origin on press
and positions it as `origin + (pointer - grab)`. That is idempotent — repeated
motion events with the same coordinates (a mask change re-delivers some) do not
add extra movement. The position is written to
`$XDG_STATE_HOME/voipdialer/panel.json` on release and restored on start,
clamped by the card if the monitor got smaller.

### Setup tab

`src/settings.zig` turns a loaded config into one JSON object of dotted TOML
keys, applies an edited object back onto it, and rewrites the file atomically.
Strings are copied into an arena owned by the IPC loop, so the config never
owns memory one field at a time. An object is rejected as a whole when a value
cannot work (port out of range, unknown transport or codec, a boolean that is
not one), so a save never leaves a file the dialer cannot start with.

`voipdialer ipc` grew two commands: `settings` returns the object, the config
path and the two device lists, and `save-settings <json>` applies it and writes
the file. `settings.apply` runs on a copy first, so a rejected object leaves
both the running config and the file alone.

Saving used to exit the dialer and let the panel restart it. It now rebuilds
the endpoint in place: the old one is torn down (closing its socket and any
call), `cfg` is pointed at the new values, and `Endpoint.init` runs again
before `register`. The line reader is untouched, so the panel never sees the
process go away; it gets `settings_applied` with the new account and domain and
re-reads `settings`. Two cases still take the old path (`settings_saved`, the
process exits, the panel restarts it): `Endpoint.init` fails on the new values
(an unresolvable host, a port it cannot bind) and `storage.dir` moved, because
the message store has the old directory open. A save still ends a call in
progress either way.

Devices come from `src/devices.zig`, which parses `pactl list sources|sinks`
for names and descriptions; the picker's chips set the field to the node name
`parec`/`pacat` already take as `--device=`. No `pactl` (or no sound server)
means empty lists and a typable field, so the panel still works on Windows and
headless boxes. The lists ride along in the `settings` reply, which makes
opening the tab one round trip and a rescan just re-asking.

The panel's fifth tab renders that object from a row description
(`text`/`number`/`bool`/`choice` rows, section headers, and an optional
`devices` picker), so the form and the JSON cannot drift apart; password and
API-key fields are masked. `video.*` and `ai.*` are rows like everything else.
Saving rewrites the file, so comments in a hand-edited config are not preserved
— the panel says so beside the button, and `voipdialer init` still writes the
commented template.

### Verification (2026-12-05)

- `zig build`, `zig build check-windows`, `zig fmt --check` on the touched
  files — all exit 0 (`settings.zig` is portable and compiles for Windows).
- `zig test src/main.zig -lc` — "All 85 tests passed", including three new
  ones: config → JSON → config → file → config round trip (now covering video
  and AI), rejection of bad transport/port/codec/boolean/video values (session
  5060→5080, `TCP`→`tcp`), and `pactl` output → device list.
- `bash tests/integration_test.sh` — 29 passed, 0 failed.
- `bash tests/gui_smoke.sh` — 8 passed, 0 failed. The Msgs tab click moved from
  `PX+238` to `PX+190` because a fifth tab narrows the row; Msgs is now
  x 182..246, so the old coordinate was landing on Calls.
- Ad-hoc drag check on the live sway session, 9 checks: the card follows the
  pointer, the input mask follows it (the old corner's `×` no longer hits, the
  new corner's does), and a restart opens at the saved spot.
- Ad-hoc Setup check: the tab renders, the host field was edited to
  `sip.example.org` with the real keyboard, and saving rewrote the config with
  that host and no QML warnings. The same path over raw IPC changed port
  5060→5071, codec ulaw→alaw and a display name, then exited cleanly.
- Second round (devices, video/AI, in-place apply): `zig test` 85, integration
  34 (five new checks drive `ipc` through `settings` → `save-settings` →
  `settings` and require the process to still answer, the file to carry the new
  codec/prefix/fps/display name, and `settings_applied` to be emitted; that
  config pins `local_port`, so it also proves the old socket is released before
  the new one binds).
- Panel check on the live sway session (a throwaway copy with a taller card so
  the whole form fits one screen, the checked-in panel unchanged): the device
  picker listed the real PipeWire nodes, clicking one filled the text field and
  highlighted the row, and `save and reconnect` rewrote `dialer.toml` with
  `capture_device = "alsa_output...monitor"`, showed `settings applied`, and
  left the `voipdialer ipc` pid unchanged. Video and AI rows render from the
  config with the API key masked.

### Known gaps

- The panel is dragged by any bare part of the card; there is no title bar or
  visible grab handle, and no keyboard way to move it.
- A save still ends a call in progress (the panel says so next to the save
  button); live renegotiation is not attempted.
- The device picker is `pactl` only; a Windows build shows no devices and falls
  back to typing a name.
- Changing `storage.dir` restarts the dialer child, and `server.domain` has no
  row (it is derived from `server.host` unless set by hand).

## Previous increment: WASAPI audio and a steadier GUI test (complete)

### Windows audio

`src/win_audio.zig` gives a call session the same two operations the
`parec`/`pacat` children gave it: read 20 ms of 16-bit mono PCM, write 20 ms of
it. It talks to WASAPI in shared mode, so nothing has to be installed.

- COM is called through hand-written vtables (`IMMDeviceEnumerator`,
  `IMMDevice`, `IAudioClient`, `IAudioCaptureClient`, `IAudioRenderClient`).
  The GUIDs are parsed from their canonical strings at compile time, and the
  COM apartment is initialised as multithreaded so the streams can be created
  on the session thread and used on the capture/playback threads.
- `AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY`
  lets a stream ask for 8 or 16 kHz mono 16-bit and have the engine convert and
  resample to the device mix format, so the negotiated codec rate is passed
  straight through and there is no format negotiation to get wrong.
- Capture pulls whole WASAPI packets and keeps the remainder in an 8 KB stash,
  so a caller asking for exact 20 ms frames never has to split a packet, which
  WASAPI cannot release partially. Playback waits for room in the device
  buffer (200 ms of buffer) and drops a frame after 1 s instead of stalling the
  playback thread. Capture gives up with `DeviceStalled` after 2 s without
  data, so a removed device ends the capture thread rather than hanging it.
- `audio.capture_device`/`playback_device` are PulseAudio names: on Windows
  they are ignored with a warning and the default endpoints are used.
- `voipdialer audio-test` records and plays through WASAPI there, and `doctor`
  reports the WASAPI backend instead of complaining about missing
  `parec`/`pacat` (it still checks `ffmpeg`/`ffplay` for video).

Everything sits behind `pub const enabled`, and the callers gate on it with
`if (comptime ...)`, so the Linux build never analyses the COM code and its
behaviour is unchanged: `parec`/`pacat` are still spawned exactly as before,
and a failed spawn still only means silence.

### GUI smoke test

`tests/gui_smoke.sh` no longer sleeps a fixed 4 s and hopes. It waits for
"Configuration Loaded" in the panel log, then for two identical frames
(drawing finished), and retries the interactions it depends on: the `+ new
message` click is repeated with a fresh Msgs-tab click until the compose row
responds, Escape is resent until the row is blank again, and the header `×`
and `Ctrl+Q` are retried while the panel is still alive. `wait_exit` only
observes; `finish` does the killing. Check count is unchanged at 8.

### Verification (2026-12-05)

- `zig build` — exit 0; `zig build check-windows` — exit 0, so the new module,
  its `ole32` imports and the Windows-only branches in `endpoint.zig` and
  `cli.zig` all compile for `x86_64-windows-gnu`.
- `zig test src/main.zig -lc` — "All 82 tests passed" (no new unit tests: every
  line added is Windows-only and cannot run here).
- `bash tests/integration_test.sh` — 29 passed, 0 failed; audio is disabled in
  its config, so the session's new comptime branches are still exercised on
  the Linux side by `zig build`.
- `bash tests/gui_smoke.sh` — 8 passed, 0 failed, twice in a row.
- `zig fmt --check` on the touched files — clean.

### Known gaps

- The WASAPI path is compile-checked only. There is no real Windows machine in
  this session and the earlier wine prefix would not host audio, so the first
  real run may still need a fix in a vtable offset or a buffer flag.
- Windows device selection (endpoint IDs) is not implemented; the default
  endpoints are always used.
- Playback drops a frame when the device buffer stays full for a second; there
  is no adaptive buffering or drift correction beyond what the engine does.
- The panel is still Wayland-only, so a Windows run means `voipdialer shell`.

## Previous increment: Windows cross-compile check

The question was whether the app could run on Windows, since Zig
cross-compiles. Measured answer: the signalling core already does, the audio
and the panel do not.

### Portability fixes

- `util.envVar(allocator, key)` replaces every `std.posix.getenv` call
  (Windows makes that one a `@compileError` because environment strings are
  WTF-16). On POSIX it returns the process environment in place, so nothing is
  allocated and Linux behaviour is byte-for-byte what it was. Five call sites:
  `util.expandHome`, `config.findConfigPath` (two) and `cli` (two).
- `util.homeDir()` tries `$HOME`, then `%USERPROFILE%` on Windows.
  `util.defaultConfigPath()` builds `%APPDATA%/voipdialer/dialer.toml` on
  Windows and the old `~/.config/voipdialer/dialer.toml` elsewhere, so the last
  step of the lookup order is one helper instead of inline path assembly.
- `commandExists` splits `PATH` on `std.fs.path.delimiter` (`;` on Windows)
  instead of a hard-coded `:`.
- `cmdGui`: the SIGTERM/SIGINT/SIGHUP block is wrapped in
  `if (builtin.os.tag != .windows)`, because `std.posix.Sigaction` is `void`
  there. The condition is comptime-known, so the block is not analysed for a
  Windows target. `VOIPDIALER_LAUNCHER_PID` is exported only on POSIX, since
  the watchdog it feeds is a POSIX shell loop.
- `panel_pid` is now `std.atomic.Value(usize)`: `Child.id` is a pid on POSIX
  and a process HANDLE on Windows, so it is stored through `@intCast` or
  `@intFromPtr` and `forwardToPanel` casts back before `kill`.
- Codec loaders gained the Windows names (`opus.dll`, `spandsp-2.dll`,
  `libspandsp.dll`) after the existing `.so`/`.dylib` candidates.

### Build step

`zig build check-windows` (in `build.zig`) compiles the whole program for
`x86_64-windows-gnu` Debug without installing it, so a POSIX-only call that
escapes a platform guard fails the check instead of shipping.

### Verification (2026-12-05)

- `zig build check-windows` — exit 0. `zig build` — exit 0;
  `zig fmt --check build.zig` clean.
- `zig test src/main.zig -lc` — "All 82 tests passed". New: `environment
  lookup finds a variable the process has`, which uses an arena so the Windows
  allocation path cannot upset the testing allocator.
- `bash tests/integration_test.sh` — 29 passed, 0 failed (the env and config
  changes sit on every start-up path).
- `bash tests/gui_smoke.sh` — 8 passed, 0 failed on re-run. The first run after
  the change gave 7/8: the click on the Msgs tab landed before the panel had
  drawn, so `+ new message` was never opened and both row captures were
  identical. That is a timing flake in a coordinate-based test, not a
  regression.
- Cross-target smoke from the unpatched tree:
  `zig build-exe src/main.zig -lc -target x86_64-windows-gnu` produced a PE32+
  console binary; under wine it ran `init` (wrote `dialer.toml`) and `doctor`
  (config parsed, G.711 `[ok]`, G.722/Opus "missing runtime library",
  `parec`/`pacat`/`ffmpeg`/`ffplay` reported missing). The `%APPDATA%` branch
  was not observed at runtime: creating a second wine prefix hung in this
  session, so it is compile-checked only. `aarch64-macos` also cross-compiles
  cleanly, which is why the code is described as POSIX-portable rather than
  Linux-only.

### Known gaps

- No Windows audio backend: `parec`/`pacat` are spawned by name, so a Windows
  build places calls, records the far end and keeps history, but has no
  microphone or speaker.
- No Windows panel: Quickshell is Wayland-only, so the GUI cannot work there.
- Real Windows is untested (wine only), and the wine run hung on the
  registration probe, so socket timeouts are unproven on that target.
- `tests/gui_smoke.sh` is coordinate- and timing-based: a click that lands
  before the panel has drawn fails a check without a real regression.

## Previous increment: compose, keyboard close, orphan watchdog (complete)

Three gaps left by the closing work, plus one the panel had from the start.

### Compose button (messages)

The thread list is built from stored messages, so a number with no conversation
could not be texted at all: it only appeared after an inbound message. The Msgs
tab now has a `+ new message` row above the list. Clicking it turns the row into
a field for a number or contact name; `open` (or Enter) opens that thread, which
may be empty, and the normal composer sends the first message. Escape leaves the
field. `resolveComposed()` maps an exact contact name (or number) to the stored
number before opening the thread, so a conversation started as "Alice" is the
same thread the reply lands in instead of an empty one keyed "Alice".

### Ctrl+Q closes the panel

`Ctrl+Q` and `Ctrl+W` call `quitPanel()` from `Keys.onPressed` before any other
handling, the same path as the `×`: `quit` to the dialer, then `Qt.quit()`.

### Orphan watchdog (SIGKILL of the launcher)

Signal forwarding cannot cover SIGKILL, which was the remaining way to end up
with an orphaned panel on this machine. `cmdGui` now also exports
`VOIPDIALER_LAUNCHER_PID` (its own pid). The panel runs one `sh` loop that
compares the executable behind that pid (`/proc/<pid>/exe`, by basename) with
`$VOIPDIALER_BIN` every 5 s; when it no longer matches, the loop prints `gone`
and the panel calls `quitPanel()`. A shell loop rather than a QML `Timer` keeps
the check off the QML thread and costs nothing while the launcher lives. The
watchdog is disabled when the variable is absent (a bare `qs -p gui` run).
Comparing the executable, not just pid existence, keeps a recycled pid from
holding an orphan open.

### Verification (2026-12-05)

- `zig build` exit 0; `zig fmt --check src/cli.zig` exit 0;
  `zig test src/main.zig -lc` — "All 81 tests passed".
- Panel against the real binary (temp config, `register = false`, audio off),
  seeded timers in /tmp copies to drive what a mouse/keyboard would:
  - Msgs tab switch → `threads=0` and the tab rendered with no QML warnings;
    `+ new message` flow → `composing=true`, then `openPeer=1002` and
    `composing=false`; `resolveComposed("alice")` → `1001` with a seeded
    contact, and `" 1002 "` → `1002`. Exit 0.
  - Restart budget: a stand-in binary that logs and exits 1 gave exactly six
    launches (initial + five retries), then `restarts=6` with the notice
    `dialer keeps exiting - gave up (<path>)`, and the count did not grow in the
    following four seconds. This closes the earlier "budget exhaustion is only
    read" gap.
  - Orphan watchdog: a launcher stand-in (a real binary named `voipdialer`,
    `sleep 3600`) kept the panel alive for 7 s; after `kill -9` of it the panel
    exited 0 four seconds later, with no QML problems and nothing left behind.
    A shell-script stand-in is not a valid launcher for this test: `/proc/PID/exe`
    is `dash`, so the watchdog correctly treats it as replaced.
  - `cmdGui` export: a stub `qs` printed `pid=<child> ppid=<launcher>
    launcher=<launcher>` and the binary it was pointed at, so the pid reaches the
    panel and equals the real parent.
- `Ctrl+Q` was key-injected (see "Local test tooling"): a /tmp copy with
  `WlrLayershell.keyboardFocus: WlrKeyboardFocus.Exclusive` — the shipped panel
  is `OnDemand`, so a layer surface only takes the keyboard on click — and a
  timer that switched to the Msgs tab. `wtype -M ctrl -k q -m ctrl` made it
  exit 0 within a second, no QML problems. A `grim -g "24,24 380x600"` capture
  of that run shows the Msgs tab with `+ new message` above "no conversations
  yet".
- Clicks: `tests/gui_smoke.sh` now drives the panel with real events. A left
  click on `+ new message` opened the field (placeholder "number or contact"
  plus an `open` button), Escape collapsed it again, and a click on the `×`
  exited 0. The keyboard run clicks the panel body first, because a layer
  surface with `OnDemand` keyboard focus only takes keys after a click, then
  sends `Ctrl+Q`. 8 checks, 0 failed.

### Local test tooling (installed 2026-12-05)

There is no root here (`sudo` wants a password), so the injection tools live in
`~/.local/bin`:

- `wtype` — built from source (the repo vendors
  `protocol/virtual-keyboard-unstable-v1.xml`; `wayland-scanner` + gcc, no meson
  needed) against the system wayland/xkbcommon headers. Sway implements the
  virtual-keyboard protocol, so `wtype -M ctrl -k q -m ctrl` types into whatever
  surface holds keyboard focus.
- `ydotool` 1.0.4 + `ydotoold` — static release binaries. `/dev/uinput` is
  writable by this user through an ACL (`getfacl /dev/uinput`), so the daemon
  needs no root, but it must be running:
  `YDOTOOL_SOCKET=/run/user/1000/ydotool.sock ~/.local/bin/ydotoold -p $YDOTOOL_SOCKET &`
  and the same `YDOTOOL_SOCKET` for `ydotool key|click|mousemove`. Pointer moves
  are real ones on this desktop.
- `grim`, `slurp`, `swaymsg` and `qs` were already present.
- `ydotoold` runs as a systemd **user** unit
  (`~/.config/systemd/user/ydotoold.service`, enabled; socket
  `$XDG_RUNTIME_DIR/.ydotool_socket`). The unit lives outside this repository.
- `ydotool mousemove --absolute` does not take screen pixels here (a move to
  `214,115` landed nowhere near it), so `tests/gui_smoke.sh` positions the
  cursor with `swaymsg 'seat - cursor set <x> <y>'` and uses `ydotool` only to
  press the button. The panel is at `24,24` and `380x600` (`shell.qml`), which
  is where the script's offsets come from.
- `tests/gui_smoke.sh` compares screenshots only inside opaque regions: the
  panel is translucent (`#ee1e1e2e`), so its edges and anything behind the
  window differ between runs even when nothing changed.

## Previous increment: closing the panel (complete)

The panel could not be closed. Killing the `voipdialer gui` launcher left
quickshell reparented to init, still showing the panel and still respawning the
dialer; killing the `ipc` child was undone by the restart logic, because every
new child emits `ready`/`registered` and both handlers reset `restarts` to zero
— the documented five-try cap could never be reached.

- `cmdGui` installs SIGTERM/SIGINT/SIGHUP handlers before spawning `qs`, keeps
the child pid in an atomic, and the handler (async-signal-safe: atomic store and
`kill` only) forwards the signal. After `wait()` it returns `128 + signal`, so
`kill <pid>` gives 143 and quickshell dies with its launcher. SIGKILL is not
catchable; the panel now notices a vanished launcher and closes itself (see the
increment above).
- Panel: `ready`/`registered` no longer reset the budget. New `healthyTimer`
refills it only after the dialer has been up 10 s, so five consecutive exits
stop the loop with "dialer keeps exiting - gave up (<binary>)". New `quitting`
flag keeps the shutdown itself out of the restart path.
- The `×` in the header calls `quitPanel()`: sends `quit` (hang up and
unregister), then `Qt.quit()` 200 ms later, which ends quickshell and therefore
the `voipdialer gui` launcher.

### Verification (2026-12-05)

- `zig build` exit 0; `zig test src/main.zig -lc` — "All 81 tests passed".
- Launcher: a stand-in `qs` (sleep script) started via `VOIPDIALER_GUI=<tmp>/gui`;
  `kill -TERM <launcher>` exited 143 and the child was gone. Before the change
  it survived with ppid 1, which is exactly how the stuck panel was found on
  this machine: `qs -p .../share/voipdialer/gui` with ppid 1 and an `ipc` child
  younger than quickshell itself.
- Panel: a copy in /tmp with `Timer { interval: 2500; onTriggered:
  root.quitPanel() }` appended loaded with "Configuration Loaded" and no QML
  errors, quit at ~2.5 s with exit 0, and left no `voipdialer ipc` process. A
  control copy without the timer was still up after 4 s and exited on SIGTERM.
- Not verified: the × was not clicked and not looked at (no pointer/keyboard
  injection used); it calls the same `quitPanel()` the timer exercised. The
  budget running out (six kills of the child) and a real crash loop are
  untested — that path is only read.

## Previous increment: hold, recording, queued texts, background jobs (complete)

The panel work left three gaps: `sms` blocked the control loop for up to the
8 s transaction timeout, contacts sync and thread summaries were terminal-only,
and a connected call had no hold or recording control. All three are closed.

### Hold and recording

- `Endpoint.toggleHold()` sends an in-dialog re-INVITE (`buildReinvite`: same
  Call-ID, From/To tags, new CSeq, Contact) whose offer is `a=sendonly`, and
  `a=sendrecv` to resume. The offer comes from the existing session, so nothing
  is renegotiated beyond direction; `sdp.OfferOptions.direction` and
  `Session.sdpOfferDirection()` are new.
- The 200's `Contact` is ACKed with a fresh branch, then `Session.setHeld()`
  flips: `captureLoop` stops sending, `playbackLoop` keeps popping the jitter
  buffer but plays and records silence. Recording continues either way.
- A rejected re-INVITE (`3xx`+) leaves the call untouched and reports
  `CallRejected`; `hold` with no active call is `no active call`, not a silent
  no-op. `Info.held` reaches the GUI through the state line.
- `Session.startRecording`/`stopRecording`/`isRecording` guard `recorder` with
  the existing `rec_mutex` (only `recordRemote` writes, and it already took
  it). `Endpoint.toggleRecording()` opens a new WAV when switching on. `Info`
  now reports the path only *while* recording, so `recording` actually toggles.

### MESSAGEs no longer block

- `Endpoint.queueMessage()` resolves the target and appends to `outbox`;
  `pump()` calls `pumpOutbox()`, which advances one message at a time: first
  transmission, RFC 3261 retransmissions (up to six, 500 ms × attempt), digest
  retry (challenge kept, CSeq bumped, request rebuilt) and an 8 s timeout.
- Verdicts go into `outbox_reports`; the IPC loop drains them into
  `message_sent` / `message_failed` (peer, text and reason). The message is
  stored only after `message_sent`, and `threads` is refreshed.
- `sms` answers at once — `{"type":"sms","peer":...}` — and the GUI shows the
  text as a faded bubble (`pendingSms`) until the thread snapshot contains it,
  dropping it with a notice on failure, so nothing looks delivered early.
- The terminal `sms` command still uses the blocking `sendMessage`; there is no
  reason to queue when the user is waiting on the prompt.

### Background jobs for the panel

- `sync` (contacts download) and `summary <peer>` (AI thread summary) run on a
  `std.Thread` (`Job`) because blocking HTTP/AI must not stall the channel. The
  worker uses its own GPA and publishes results through `page_allocator`
  strings before storing `done` (release/acquire). One job at a time.
- The contacts job does fetch, parse and `Book.save` entirely inside the thread
  (no shared `Book`), and reports the entry count. The summary job gets a
  transcript built on the main thread, because `Store` is not thread-safe.
- Reply lines: `{"type":"sync","state":"started|done|failed",...}` and
  `{"type":"summary","peer":...,...}`.
- Panel: a `sync` button in Contacts, an `ai` button in a thread header and a
  summary card above the bubbles.

### Bug found on the way

`http.readResponse` allocated the raw response with `errdefer raw.deinit()` and
never freed it on the success path, so every HTTP request leaked its response
body. It only became visible when a thread with a GPA reported the leak at
deinit; now it is `defer`.

### Verification (2026-12-05)

- `zig build` exit 0; `zig test src/main.zig -lc` — "All 81 tests passed". New:
  `sdp.test.hold offers sendonly and resume offers sendrecv`.
- Protocol harness (`/tmp/followup-test/check.py`, scratch, not in the repo)
  against `tests/fake_sip_server.py`: call → `hold` (server logged a second,
  in-dialog INVITE and answered it; state `held:true`) → `hold` (resumed) →
  `record` off/on → `sms 1001 hello from the queue` (ack first, `message_sent`
  ~40 ms later, text found in `thread 1001`) → `sync` failed with no server,
  then done with 2 entries and `contacts` returning them → `summary` failing
  with "AI is not configured" → `hold` while idle giving `no active call`.
  Exit 0.
- Latency probe with a call active: `threads`, `status` and the `sms` ack all
  answered immediately, and the ack arrives *before* `message_sent`, i.e.
  sending no longer waits for the server.
- Panel driven by pointer (`swaymsg seat - cursor`) with grim screenshots:
  contacts `sync` → "contacts updated (2)" and both entries; in-call `hold` →
  button reads `resume`, footer `1001 00:04 held rec`; second click → `hold`
  and footer without `held`; `record` → `record` and footer without `rec`;
  `ai` button visible in a thread header. The panel log had no QML errors and,
  after the HTTP fix, no allocator leaks.
- A seeded copy of the panel (in /tmp, not the repo) rendered the summary card,
  delivered bubbles and the faded queued bubble without warnings — the pending
  path cannot be reached without typing.
- `bash tests/integration_test.sh` — 29 passed, 0 failed;
  `bash tests/tcp_test.sh` — 49 passed, 0 failed.

### Not verified / known gaps

- Hold against a real PBX: the fake server answers the re-INVITE with a fixed
  SDP and ignores `sendonly`, so only our side is covered (we stop sending,
  play silence, publish the direction). Music-on-hold and re-INVITE glare are
  untested.
- The AI summary is only exercised up to the "not configured" error (no key on
  this machine); the success path, and the seeded `ai` card with real text, are
  untested. Contact sync was checked against `python -m http.server`, not a
  real phone book.
- Typing into the composer is still untested: `wtype`/`ydotool` are absent and
  `xdotool` cannot reach a Wayland surface. The pending bubble was verified by
  seeding the model, not by sending from the UI.
- While on hold the recorder keeps writing (local mic mixed with silence).
  That is a choice; no real peer has confirmed it is the useful one.

## Previous increment: panel tabs, SMS and history (complete)

The panel was a dial pad with an unread counter; everything else needed the
terminal. It now has contacts, conversations (with sending) and call history,
accepts typed input, and restarts the dialer if it dies.

### Control channel additions (`voipdialer ipc`)

Four queries answer with a snapshot line instead of an event, so the GUI can
render without polling:

- `contacts [query]` -> `{"type":"contacts","items":[{"name","number"}]}`.
  Reads the cached `contacts.jsonl` (no HTTP inside the loop). `query` filters
  by name substring or number; the panel holds the whole list and filters as
  you type.
- `threads` -> `{"type":"threads","items":[{"peer","unread","count","last","at"}]}`,
  newest peer first.
- `thread <peer>` -> `{"type":"thread","peer","items":[{"dir","text","at"}]}`,
  oldest first.
- `history [n] [words]` -> `{"type":"history","items":[{"id","peer","dir","at","duration","status","summary","talk"}]}`,
  newest first, default 20. `words` filters the same way `voipdialer calls
  <words>` does (peer, status, summary or the stored transcript), and both
  panels send the query their find box holds with every refresh.

Plus `sms <peer> <text>`: resolves contacts, sends through the existing
`Endpoint.sendMessage`, stores the outgoing message and answers with the
refreshed `thread` snapshot. The body keeps its spaces — the command word and
peer are split by hand (`ipcRest`), not by the tokenizer.

`thread` used `Store.markAllRead()`, which cleared every peer's unread count:
opening one conversation zeroed the badge for the others. New
`Store.markRead(peer)` marks only that conversation; `markAllRead()` stays for
`inbox`.

### Panel

- Four tabs (Dial / Contacts / Msgs / Calls) in the header row. Msgs shows the
  unread count.
- Contacts: search field + list, click fills the number and switches to Dial.
- Msgs: conversation list (peer, unread, last line, time); opening one shows
  bubbles (outgoing right, accent) and a composer with Send; a `call` button
  jumps to Dial and places the call.
- Calls: direction, peer, status, time, duration and summary, reloaded when a
  call returns to idle.
- Keyboard: `PanelWindow { focusable: true }` plus `Keys.onPressed` on the
  content item — digits/`*`/`#` dial, Enter calls, Backspace deletes, Escape
  leaves a thread. Text fields are real `TextInput`s (synced to the model with
  `Connections` so programmatic changes and typing agree).
- Data is refreshed when a process starts, on tab switch, on inbound messages
  and at call end; there is no polling timer.
- The dialer is restarted 1.5 s after `Process.running` goes false, up to five
times, then the panel stops retrying and shows the binary path.
- Bubble layout bug found by the screenshot pass: `Width` used
  `ListView.view.width` inside the delegate, which is null while the delegate
  is created (`TypeError: Cannot read property 'width' of null`), so bubbles
  collapsed to a sliver. It now measures against the delegate's own id.

### Verification (2026-12-05)

- `zig test src/main.zig -lc` — "All 80 tests passed". New: `markRead clears
  only one conversation`, `ipc conversation and history lines are valid json`
  (parses every emitted line and checks text/duration).
- Protocol driven by a Python harness against `tests/fake_sip_server.py`:
  `ready` -> `call 1001` -> active -> inbound `message` from 1002 ->
  `sms 1001 hello from the panel` (thread snapshot with the out message) ->
  `hangup` -> `threads` (1001 and 1002, unread 0 and 1 after the fix) ->
  `thread 1001` -> `history` (out, 1 s, answered) -> `contacts` (3 entries) ->
  `contacts ali` -> `sms` usage error. Exit 0.
- Panel driven with pointer events (`swaymsg seat - cursor set/press/release`),
  screenshots inspected each time: contacts list, conversation list with unread
  badge, thread bubbles + composer, call history, and a live call (number
  1002, `end call`, footer `1002 00:04`, notice `1002: hello from server`).
  Clicking a contact then Call produced INVITE -> 200/ACK -> BYE in the server
  log.
- Restart: `SIGKILL` on the `ipc` child gave a new child within ~1.5 s and a
  second `registered as 1001` line; the server logged the fresh REGISTERs.
- No QML warnings in the final runs (the earlier width `TypeError` is gone).

### Not verified / known gaps

- Typing into the fields was not exercised: this machine has no virtual
  keyboard tool (`wtype`/`ydotool` absent) and sway IPC only injects pointer
  events. The key handler and `TextInput`s load without errors, but keystrokes
  themselves are untested.
- `sms` runs on the event loop: a slow or silent server blocks the panel for up
  to the 8 s transaction timeout. Contact sync and thread summaries are not in
  the panel (blocking HTTP / AI calls would be worse) — the terminal still owns
  them.
- Clicking was checked on sway only, with a synthetic pointer; touch/hover
  behaviour is untested.

## Previous increment: the panel is a GUI entrypoint (complete)

The Quickshell panel existed but was unreachable: `install.sh` skipped it when
`qs` was missing, nothing on the machine launched it, and the installed desktop
entry ran `foot ... shell`, so starting the app still gave a terminal and
`~/.config/quickshell/voipdialer/` did not exist. The GUI is now part of the
install and starts from the binary.

### `voipdialer gui`

- Finds the panel directory, then runs `qs -p <dir>` in the foreground, so its
exit status is the command's. Search order: `$VOIPDIALER_GUI`, the install share
directory (`<prefix>/bin/../share/voipdialer/gui`), the checkout
(`zig-out/bin/../../gui`), then `gui/` beside the binary. Panels are recognised
by a `shell.qml` inside them; if none is found the command says to run
`./install.sh` or set `VOIPDIALER_GUI`.
- It exports `VOIPDIALER_BIN` (its own `/proc/self/exe`) and
`VOIPDIALER_CONFIG` (`cfg.path`, so `--config`/`$VOIPDIALER_CONFIG` carry over)
into quickshell's environment; the QML child inherits them. This is why the
panel always drives the binary that launched it, not a stale installed copy.
- A missing `qs` is reported as such instead of a bare `FileNotFound`.
- New unit test builds a fake `zig-out/bin` + `gui/shell.qml` tree and a
`prefix/bin` + `prefix/share/voipdialer/gui` tree and checks both resolve.
- Renamed the old "Quickshell panel" heading below to "previous increment".

### Packaging

- `install.sh` installs `gui/shell.qml` (with `@BIN@` substituted) to
`$(dirname <prefix>)/share/voipdialer/gui/` unconditionally, so the GUI ships
with the binary; it still registers the quickshell config for `qs -c
voipdialer` when `qs` exists.
- `packaging/voipdialer.desktop` is now the GUI launcher (`Exec=@EXEC@ gui`,
name "VoIP Dialer"). New `packaging/voipdialer-terminal.desktop` keeps the foot +
`shell` entry as "VoIP Dialer (Terminal)". `voipdialer-gui.desktop` is gone and
`install.sh` deletes a previously installed copy so the launcher does not show
the dialer twice.

### Verification (2026-12-05)

- `zig build` exit 0; `zig test src/main.zig -lc` — "All 78 tests passed".
- `./install.sh` on the live machine installed the panel, both entries and the
quickshell config; `Exec` lines point at `~/.local/bin/voipdialer gui` and
`... shell`.
- Live launch on the sway session with
`VOIPDIALER_CONFIG=/tmp/ipc-test/dialer.toml voipdialer gui` against
`tests/fake_sip_server.py`: log `opening the panel from
~/.local/bin/../share/voipdialer/gui`, quickshell printed `Configuration
Loaded`, its child registered (`registered as 1001 @ 127.0.0.1`, server logged
`digest check: ok`), and a screenshot showed the 340x452 dark card at the top
left with the dial pad, "enter a number", del/call and "ready". Killing
quickshell ended the `ipc` child via stdin EOF.
- `./install.sh` into a throwaway `HOME`/`--prefix` produced
`<prefix>/share/voipdialer/gui/shell.qml`, both entries with the right `Exec`,
and the quickshell config.
- Not verified this round: clicking the panel's buttons with a real pointer
(the functions they call were exercised in the previous increment), and the
panel against the real PBX.

## Previous increment: Quickshell panel (complete)

The dialer now has an optional GUI: `gui/shell.qml`, a Quickshell 0.3 config
that renders a floating dark card (dial pad, call/end, mute, incoming call
answer/decline, unread badge). It is a pure view over a new machine-readable
control mode, so no SIP/audio code was duplicated in QML.

### Control channel: `voipdialer ipc`

- stdin: one command per line —`call <target>`, `answer`, `decline`, `hangup`,
  `mute`, `dtmf <digits>` (or `d<digits>`), `register`, `status`, `quit`.
- stdout: one JSON object per line, nothing else. stderr keeps the usual
  human-readable log.
  - `{"type":"event","event":"ready","account","domain"}`
  - `{"type":"state",...}` written only when the rendering changes, so the GUI
    never polls; `duration` ticks once per second during a call.
  - events: `incoming_call` (from/display), `message` (from/text), `busy`,
    `remote_hangup`, `dtmf`, `registered`, `register_failed`, `error`.
- Incoming calls are reported before auto-answer; a second call is declined
  with 486 and reported as `busy`. Remote BYE/CANCEL call `remoteHangup()` so
  call history and recordings are finalised exactly as in the terminal UI.
- On quit it hangs up and unregisters, like `shell` does.
- `LineReader.isClosed()` lets the loop exit when stdin hits EOF (e.g. the GUI
  dies) instead of spinning.
- JSON string escaping is hand-rolled (`writeJsonString`) with a unit test.

### QML frontend

- `Process { command: [binPath, "ipc"]; stdinEnabled: true }` plus `SplitParser`
  drives the channel; `proc.write(cmd + "\n")` sends commands. Note: Quickshell
  drops writes issued before the child process has started, hence the
  `if (proc.running)` guard in `send()`.
- `binPath` is `$VOIPDIALER_BIN`, else a `@BIN@` placeholder that `install.sh`
  replaces with the install prefix, else `$HOME/.local/bin/voipdialer`. The
  placeholder is detected by its leading `@` rather than by comparing to the
  literal, because `sed` rewrites every occurrence — the first version
  compared to `"@BIN@"`, which sed also replaced, so the panel silently fell
  back to `~/.local/bin` (found by the temp-HOME install test below).
- Style: Catppuccin-ish dark translucent card (`#ee1e1e2e`), 18 px radius,
  hairline white border, monospace digits — i.e. the usual Quickshell floating
  panel idiom rather than a decorated app window. It anchors top-left with a
  24 px margin and `exclusionMode: ExclusionMode.Ignore`.
- Keyboard focus is not requested; everything works by clicking. There is a
  "del"/"mute" button and a call/end button; keypad taps become DTMF while a
  call is active.

### Packaging

- `install.sh` installs the panel to
  `${XDG_CONFIG_HOME:-~/.config}/quickshell/voipdialer/shell.qml` (with the
  binary path substituted) and a `voipdialer-gui.desktop` entry
  (`Exec=qs -c voipdialer`) when `qs` is on PATH. The terminal entry is now
  named "VoIP Dialer (Terminal)".
- Run from the checkout without installing:
  `VOIPDIALER_BIN=$PWD/zig-out/bin/voipdialer qs -p gui`.
- The installed copy is checked the same way, without touching the real PBX:
  with `XDG_CONFIG_HOME` over a scratch copy of the installed named config and
  `VOIPDIALER_CONFIG` pointing at a loopback config with `register = false`,
  `qs -c voipdialer` printed `Configuration Loaded`, spawned
  `~/.local/bin/voipdialer ipc` (the path `install.sh` baked into the QML), and
  drew the panel: its header with an offline dot, the Dial, Contacts, Msgs,
  Calls and Setup tabs, the dial pad and a `ready` status line, read off a grim
  capture on 2026-12-14. That also shows the lifted `dialerStarted()` and
  `dialerStopped()` in a real session, not just under node. The panel and its
  child were stopped afterwards; nothing registered with the PBX.

### Verification (2026-12-05)

- `zig build` — exit 0; `zig test src/main.zig -lc` — "All 77 tests passed".
- `bash tests/integration_test.sh` — `proxy: passed: 29 failed: 0`;
  `bash tests/tcp_test.sh` — `final: passed: 49 failed: 0`.
- `voipdialer ipc` piped against `tests/fake_sip_server.py`: got `ready`,
  idle state, `active` after `call 1001`, an `incoming_message` event,
  `muted: true` after `mute`, back to `idle` after `hangup`, exit 0.
- Quickshell: `qs -p gui` loads with "Configuration Loaded" and no QML errors,
  spawns `voipdialer ipc`, and the dialer registers. A copy of the panel with
  two test timers (`send("call 1001")`, later `send("hangup")`) drove a full
  INVITE → 200/ACK → BYE through the fake server, confirming `send()`,
  `handleLine()` and the state model.
- Install path: `install.sh --prefix` into a temporary `HOME` installed the
  panel plus both desktop entries and baked the binary path into the QML;
  `qs -c voipdialer` with that `XDG_CONFIG_HOME` loaded the panel and the
  dialer registered, proving the baked path is used.
- Not verified: actual mouse/keyboard interaction (no click simulation was
  used), and the panel against the real PBX. Buttons call the same functions
  the timer test exercised.

## Previous increment: outbound proxy routing (complete)

`server.outbound_proxy` had existed in the config, the example TOML and the
README, but was never used for routing — README listed it under limitations.
It now selects the signalling destination.

### Behaviour

- `Config.signallingTarget()` returns `{ host, port }`: the parsed proxy when
  `outbound_proxy` is non-empty and valid, otherwise `server.host` +
  `sipPort()`. `sipPort()` means 5060 by default, 5061 for `transport = "tls"`
  when the port is left at 5060.
- Only the transport destination and the TLS SNI/verify host change. SIP URIs,
  `From`/`To`/`Contact` and the domain still come from `sipDomain()`, which is
  standard outbound-proxy behaviour (Request-URI stays the real target).
- Every request goes through the same path — REGISTER, OPTIONS, INVITE, ACK,
  BYE, MESSAGE, keepalives — because they all use `Endpoint.server`.
- Proxy strings accepted by `parseHostPort()`:
  - `host`, `host:port`
  - `sip:host`, `sips:host`, with or without a port
  - `;`/`?` URI parameters after the authority (`proxy.example.com;lr`)
  - `[2001:db8::1]:5080` for IPv6 literals
  - a bare IPv6 literal (several colons, no port) is treated as a host
  - missing port → the transport default; empty host or port 0 → invalid
- A malformed proxy does not break calls: routing falls back to the plain
  server, and `problems()` reports
  `server.outbound_proxy = '<value>' is not valid (use host or host:port)`,
  which `doctor` prints as `[x]`. `doctor` also prints
  `[ok] outbound proxy <host> -> <addr:port>` when a proxy is in use.

### Files touched

| File | Change |
| --- | --- |
| `src/config.zig` | `Config.Target`, `Config.signallingTarget()`, private `parseHostPort()`, proxy validation in `problems()`, unit test "outbound proxy is the signalling target" (defaults, host:port, `sip:` prefix, TLS default 5061, IPv6, malformed fallback). |
| `src/endpoint.zig` | `init()` resolves and connects to `signallingTarget()`; streams use `target.host` for TLS SNI/verification. `reconnect()` reconnects to `cfg.signallingTarget().host`. All sends already used the stored `server` address. |
| `src/cli.zig` | `cmdDoctor()` network section resolves and labels the proxy target; the OPTIONS/registration section uses the same target. |
| `tests/integration_test.sh` | New final section "== outbound proxy routing ==": `host = "sip.invalid"` (unresolvable) with `outbound_proxy = "127.0.0.1:25960"`, ports 25960/25970; registration must succeed and the fake server must log `digest check: ok`; the identical config without the proxy (port 25971) must fail. `server5_pid` added to the EXIT trap. |
| `README.md` | Feature bullet, routing paragraph after the provider-mapping table, test counts 76/29, limitation bullet reduced to "No DNS SRV/NAPTR (A/AAAA only)." |
| `dialer.toml.example`, `dialer.toml`, `src/cli.zig` init template | Already documented the key; left as-is. |

### Verification (last run, 2026-12-05)

- `zig build test` — exit 0.
- `zig test src/main.zig -lc` — "All 76 tests passed".
- `bash tests/integration_test.sh` — `proxy: passed: 29 failed: 0`
  (earlier stages 15/20/22/26 unchanged).
- `bash tests/tcp_test.sh` — `final: passed: 49 failed: 0`.
- `zig build` then `doctor` against a local proxy config printed
  `[ok] outbound proxy 127.0.0.1 -> 127.0.0.1:25960`.

### Not verified

- Routing against a real SBC/outbound proxy. The fake servers accept the
  request regardless of Request-URI host and do no proxy authentication, so
  strict routing, `Route` headers, and proxy 407 challenges are untested. A
  proxy that demands its own credentials needs `account.auth_id`/password to
  match it, and a second digest realm is not supported.
- Inbound calls through a proxy (Contact/Record-Route rewriting).

## State of the rest of the project

Verified working end to end against fake servers:

- Quickshell panel over `voipdialer ipc`: dial/answer/decline/hangup/mute/
  hold/record, DTMF, contacts search and background sync, message threads with
  queued sending and an AI summary, call history, keyboard input and automatic
  dialer restart.

- SIP over UDP, TCP and TLS (RFC 3261 framing, self-signed certs with
  `tls_verify = false`), automatic reconnect + re-register over TCP/TLS with
  an active call re-anchored on the new connection, session timers (RFC 4028)
  and PRACK (RFC 3262).
- Digest auth (MD5, `qop=auth`), OPTIONS, REGISTER, INVITE/ACK/BYE, CANCEL →
  487, duplicate INVITEs, inbound calls, RFC 4733 DTMF, MESSAGE both ways.
- PCMU, PCMA, G.722, Opus (PT 111, 16 kHz); 20 ms packetisation, jitter
  buffer, symmetric RTP latching, stereo WAV recording (mic left, far end
  right).
- SDES-SRTP and SRTCP with AES_CM_128_HMAC_SHA1_80, replay windows, both
  directions.
- H.264 video via ffmpeg/ffplay (experimental, single NAL + FU-A).
- Contacts (JSON/HTML/CSV, chunked HTTPS responses), local call/message
  history in JSON-lines with a search over calls and messages, AI
  transcription (an OpenAI-compatible endpoint or a local
  `ai.transcribe_cmd`) and summaries via the chat API.

Known limitations (kept in sync with README's "Limitations" list):

- One signalling connection and at most two calls: an active one and one on
  hold behind it (call waiting). A third caller gets `486`, and there is no
  conferencing. Hold/resume, blind transfer and the session-timer refresh are
  sent as our own re-INVITE/REFER; a re-INVITE *from* the far end is applied
  to the call it addresses, active or parked (a re-offer that drops its codec
  gets `488 Not Acceptable`), and a transfer's progress is not followed
  (`Refer-Sub: false`).
- The GUI covers dialling, contacts (with sync), message threads (with AI
  summaries), hold, recording, call history with search, and a Setup tab that
  edits the config and applies it without restarting the dialer.
- No DNS SRV/NAPTR (A/AAAA only).
- A TCP/TLS reconnect re-registers and re-anchors an active call with a
  re-INVITE; RTP keeps flowing on its separate socket. A server that ended the
  dialog at its side rejects that re-INVITE, which is logged and leaves the
  call up for the user to hang up.
- RTCP is audio-only SR/RR (loss, jitter and RTT in `s`), carried as
  SRTCP on an encrypted call: no AVPF feedback, and nothing for video.
- No ICE/STUN/TURN; SRTP is SDES-only (no DTLS-SRTP, re-keying); video is
  never encrypted.
- Opus is mono; G.722 uses the 8 kHz interworking mode.
- Video is H.264 only and experimental; received video needs `ffplay`.
- Summaries still need an external chat API; only transcription can be local.
  Speaker labels come from the two recording channels, not the model
  (`ai.split_turns` cuts the recording into turns at one run each).
- Windows: the console binary cross-compiles and has a WASAPI audio backend
  plus the `%APPDATA%` config fallback, but none of it has run on real
  Windows; it always uses the default audio devices, and the GUI there is the
  browser panel rather than a native window.
- The browser panel is guarded by a per-launch token in its printed URL, not
  by a login: anyone who reads that URL can drive the dialer until the
  process exits.

## Environment notes (this machine)

- Installed binary comes from `./install.sh`; the desktop entry launches
  `foot -T "VoIP Dialer" -a voipdialer @EXEC@ shell`.
- Live config: `~/.config/voipdialer/dialer.toml` (mode 600) and the repo's
  `dialer.toml` both point at PBX `10.0.0.145`, user `102`, contacts
  `https://10.0.0.150:8089/contacts`, `tls_verify = false`.
- Pushing to `origin` uses `~/.ssh/id_ed25519` (pinned for `github.com` in
  `~/.ssh/config`). gpg-agent's ssh support is enabled, but importing a key
  needs a pinentry prompt and an agent shell has no TTY for it, so `git`
  reads the key file directly.
- Scratch harness for the chunked HTTPS contacts test lives in
  `Projects/zig-cache-test/contacts-e2e/` (`server.py` + self-signed
  `cert.pem`/`key.pem`).
- Test ports in use: 25060–25360 (UDP integration), 25960–25971 (proxy case),
  plus the TCP/TLS suite's own ephemeral ports. Each fake media stream also
  claims its RTP source + 1 for RTCP.

### Power: the abrupt end on 2026-12-05

The session that wrote the previous increment ended without a shutdown. The
journal for boot -1 runs from 01:02:14 to 18:46:01 and stops on a
`[UFW BLOCK]` line: no `Stopping ...`, no `Journal stopped`, and UPower's
critical action (`PercentageCritical=5`, `PercentageAction=2`,
`CriticalPowerAction=Auto`) never logged a power-off. The OS did not choose to
end that boot; the hardware cut power.

The same boot shows:

- It started with `ACPI: AC: AC Adapter [ACAD] (off-line)`; the only ACAD
  events afterwards are two udev triggers (01:02:42, 03:43:09) whose
  `scaling_governor` write failed.
- Two S3 suspends on a low battery, 18:41:58 → 18:42:11 and
  18:42:46 → 18:43:21, then a hard cut 2 min 40 s later.
- No userspace charge threshold exists on this HP Pavilion Gaming 15-ec1xxx
  (BIOS F.35, `hp_wmi` loaded): `BAT0` has no `charge_control_start_threshold`
  or `charge_control_end_threshold`, TLP is not installed, and UPower's
  config only sets the critical levels above. A charge stop cannot explain
  draining to 0 while plugged in: a cap stops the charge, it does not
  discharge a battery that is on AC.
- There is no hibernate target to fall back on: `/sys/power/state` lists
  `disk`, but swap is 15 GiB of zram and the boot log shows the
  `HibernateLocation` efivar check skipped, so there is no resume image.
  `CriticalPowerAction=Auto` could only have powered off — and it never ran.
- Charging works when the adapter supplies: the battery was at 15–17 % while
  this note was written, gaining ~38 W (43.6 Wh design capacity, 100 %
  health, 392 cycles). UPower's rate history does sawtooth between 37.9 W and
  0 W at 5–30 s intervals, so the EC starts and stops the charge instead of
  running it continuously.

So the likely sequence is a lid-close suspend at a low charge (nothing runs
while asleep), with no hibernate target, and a hard cut on waking; what is
unanswered is whether the adapter was delivering at 18:46. Next time it
happens, `upower -d`, `journalctl -b -1 | tail` and
`systemctl status systemd-logind` settle it, and keeping the lid open below
~20 % avoids the suspend-in-the-dark path altogether.

## Possible next steps

1. Inbound re-INVITE handling (session timers, remote hold) instead of `488`.
2. DNS SRV/NAPTR lookup for `server.host`.
3. Proxy authentication (407 from the proxy, separate credentials) and
   `Route` header support for strict-routing SBCs.
4. RTCP for the video stream, and AVPF feedback (NACK/PLI/REMB) so a lost
   frame can be asked for again.
5. A native panel window (Win32, or Qt Quick as a cross-platform toolkit)
   instead of the browser page, if a real window turns out to matter more than
   "works everywhere with nothing installed".
6. A quit control on the panel (a button that stops the dialer, not only the
   process), and a way for a closed tab to stop it. The per-session token on
   the loopback port is done (the latest increment).
7. A `.deb`, and signatures for the release tarballs (the checksums are
   published, nothing is signed).
8. Publishing the AUR package: `packaging/PKGBUILD` and its `.SRCINFO` are in
   the tree, the AUR repository is not created.
9. A daemon answer policy per caller (one global `dial.auto_answer` today),
   and a control channel for a headless call (DTMF, transfer, hang up).
10. Running the aarch64 Linux, Windows and macOS binaries somewhere real;
    both the cross-build and the `-bin` package are otherwise unproven.

## Small pre-existing oddities noticed, deliberately untouched

- `config.zig` test setup assigns `cfg.contacts` twice in a row. (`cli.zig`
  `cmdDoctor()` had a no-op `defer _ = 0;`; the rewrite above removed it.)
