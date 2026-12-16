# AGENT.md — working on WinMagikDialer

WinMagikDialer is the Windows-focused fork of
[ArchMagikXIII/MagikDialer](https://github.com/ArchMagikXIII/MagikDialer).
Upstream is Linux-first (Quickshell/Wayland, PulseAudio `parec`/`pacat`); this
fork keeps the same Zig core and adds a first-class Windows desktop app and
packaging.

**The Linux version is the source of truth for the product.** This fork must
keep checking upstream and porting its changes into the Windows version, not
drift into a separate implementation.

## Remotes and branches

- `origin` — this fork, over SSH:
  `git@github.com:ArchMagikXIII/WinMagikDialer.git`
- `upstream` — the Linux version, over HTTPS so fetches work without a key:
  <https://github.com/ArchMagikXIII/MagikDialer.git>
- `main` — the only long-lived branch; it must always build and run on Windows.

Never push to `upstream`. Never force-push `main`.

## GitHub authentication

`gh` is logged in as **ArchMagikXIII** on this machine. The keyring token has
`admin:public_key`, `gist`, `read:org`, `repo` and `workflow` scopes, so it can
add SSH keys and update `.github/workflows/` as well as create repositories.

The Windows machine's SSH key is at `%USERPROFILE%\.ssh\id_ed25519` and is
registered on the account (added 2026-12-06, title "Windows MagikDialer"). It
is loaded in the Windows OpenSSH Authentication Agent:

```text
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOmOn5JSj3cnTPbLGcwTbkG9NM8D1vd6eP1Fj85ySztX magik@magikxiii
SHA256:qpokAw1mtUoyhADZ+CrUueEWY8higkW6ixDYts7dAVI (ED25519)
```

`origin` uses SSH, so pushes need neither a browser nor a token. Verify before
pushing:

```powershell
ssh -T git@github.com     # Hi ArchMagikXIII!
gh auth status
git ls-remote origin HEAD
```

Do not log or commit the private key. Use `gh` for repository operations and
for adding keys or editing workflow files.

The fork repository was created and `main` first pushed on 2026-12-06.


## On every session: check upstream first

Before starting a task, and again before calling it done:

1. `git fetch upstream --prune`
2. `git log --oneline --decorate HEAD..upstream/main`
3. If there are new upstream commits, inspect them (`git show`,
   `git diff HEAD...upstream/main`) and port them into this fork. Do not
   silently skip upstream work.
4. Merge with `git merge upstream/main` (preferred; keeps fork history) or
   cherry-pick individual commits when a merge would drag in unrelated churn.
5. Resolve conflicts in favour of upstream behaviour for the core (`src/`) and
   in favour of this fork for the Windows layer (`windows/`,
   `build-windows.ps1`, and the standalone bits of `gui/panel.html`).
6. Build and test both sides (see below), then commit with an
   `Upstream sync: ...` message and push to `origin`.
7. Record the sync in the [Sync log](#sync-log) at the bottom of this file.

When upstream changes the CLI, panel protocol, config format or build steps,
update the Windows host and this document in the same change.

## Windows-specific files — preserve these

| Path | Purpose |
| --- | --- |
| `build-windows.ps1` | Builds the Zig backend and C# host, fetches/pins the WebView2 SDK, and assembles `dist\VoIPDialer\`. |
| `windows/VoIPDialerHost.cs` | Native WinForms window. Starts `voipdialer-backend.exe panel` hidden, waits for the tokenized loopback URL, hosts it in WebView2, and sends `quit` when the window closes. The token is parsed but redacted from the host log. WebView2 environment creation overlaps backend startup. Without the WebView2 runtime it shows a message with the runtime download address, starts no backend and exits 1 (no browser fallback); `VOIPDIALER_TEST_NO_WEBVIEW2=1` takes the same path without the modal so the smoke test can check it. A failed start stops the backend before exiting 1. A tray icon offers Open/Quit (double-click restores the window); `VoIPDialer.exe --quit` asks the running instance to quit the same way, stopping the backend cleanly. |
| `windows/AssemblyInfo.cs` | Product/version metadata compiled into the host exe. |
| `install-windows.ps1` | Installs the built app for the current user: mirrors `dist\VoIPDialer` into `%LOCALAPPDATA%\Programs\VoIPDialer` (keeping its `dialer.toml`), adds a Start Menu shortcut and an Apps entry, and carries its own `-Uninstall` (which keeps the installed `dialer.toml`). |
| `windows/make-installer.ps1` | Packs `dist\VoIPDialer` into a zip (without ffmpeg unless `-WithFfmpeg`), embeds it in `windows\MagikDialerInstaller.cs` with csc, and writes the tracked `MagikDialer.exe` at the repository root. Embedding ffmpeg is for offline machines only: the result is over GitHub's 100 MB file limit, so it cannot be committed. |
| `windows/MagikDialerInstaller.cs` | The single-file installer: extracts the embedded payload into `%LOCALAPPDATA%\Programs\VoIPDialer` (keeping `dialer.toml`), writes the Start Menu shortcut and the Apps entry, launches the app, and removes all of it with `-Uninstall` (keeping the config) via a scheduled self-delete. `-Dir <folder>` installs elsewhere (an upgrade reuses the folder recorded in the Apps entry, and a drive root is refused because uninstall empties it), `-Desktop` adds a desktop shortcut, `-NoLaunch` skips the launch, and video gets ffmpeg from a download: when `ffmpeg.exe`/`ffplay.exe` are neither beside the app nor on `PATH` it offers to fetch them into the folder (`-WithFfmpeg` does that without asking, `-NoFfmpeg` never does). |
| `MagikDialer.exe` | Tracked, ready-to-copy installer built by `windows\make-installer.ps1`. Rebuild and commit it whenever the app changes, or other machines install a stale build. |
| `windows/smoke-test.ps1` | Launches the packaged app and checks the window, backend, token redaction, 404/403 refusals, the missing-WebView2-runtime exit, close-to-minimize with the backend still running, second-launch activation/handoff and restore, `--quit` clean shutdown, and clean tree shutdown (31 checks). |
| `windows/integration-test.ps1` | The Windows port of `tests/integration_test.sh`: puts the bundled ffmpeg in `dist\VoIPDialer` on `PATH` and drives `zig-out\bin\voipdialer.exe` against `tests/fake_sip_server.py` through registration, a refused registration, calls, stereo recording with a local transcription, a two-sided call whose microphone is a WAV (`VOIPDIALER_CAPTURE_WAV`) for the turn-splitting and `turns: N` checks (`turns` on the `ipc` `history` rows too), SRTP, video in both directions, CANCEL, proxy routing, IPC, the panel's video notice and its `get video` download, transfer, call waiting (with the parked call's re-INVITE applied), hold through the audio (a WAV for the microphone, `COUNT_CLIENT_RTP=1` and `idle N ms` on the server, the peer's silence read back from the recording), a session timer refreshing a held call, a refused call ACKed before its retransmission, a refresh refused `491` and retried, the daemon, a busy `local_port`, a `MagikDialer.exe` install/uninstall round trip (skipped when the app is already installed; `-Installer <exe>` points it at a freshly built copy, which is what CI runs), including the installed host's missing-runtime exit (`VOIPDIALER_TEST_NO_WEBVIEW2=1`), the extension-102 caller-ID checks (registration and Contact stay on 102 while calls and texts present `3527821543` in From and P-Asserted-Identity), and `doctor --json`, `--capture` and the timed `--transcribe` probe. |
| `windows/daemon-stop.py` | Starts `daemon` in its own process group, sends `CTRL_BREAK_EVENT` after a delay and returns its exit code, so the suite can check the graceful stop Windows has instead of `SIGTERM`. |
| `.github/workflows/windows.yml` | Fork-only CI job: runs the unit tests and the standalone build on `windows-latest`, verifies the payload and version metadata, runs the integration suite (including the suite's own installer/ffmpeg round trip against the exe it just built), uploads the artifact. Keep it separate from upstream's `ci.yml` to avoid merge conflicts. |
| `windows/app.manifest` | Per-monitor DPI awareness and supported-OS declarations. |
| `windows/app.ico`, `windows/make-icon.ps1` | App/taskbar icon matching `packaging/voipdialer.svg`. |
| `windows/dialer.toml` | Starter config used when the repo has no `dialer.toml`: loopback and `register = false` so the app opens before a PBX is configured. |
| `gui/panel.html` | Cross-platform panel, the AAWS panel v1.9 from `Documents/AAF` (themes with default `warm`, `PANEL_VERSION`, the AAWS Messages board frame and `text` buttons). The `?app=1` standalone layout is fork-specific; preserve the AAWS logic, DOM ids and host `ring` message during merges. |
| `README.md` Windows section | Keep the Windows build/host documentation accurate when upstream edits nearby text. |
| `.gitignore` | `dist/` is ignored; the build output never goes into Git. |

## UI invariants

The browser panel is the AAWS v1.9 panel (default theme `warm`; the Colours
select switches `dark`, `light` and `warm`; `PANEL_VERSION` is shown in the
header). Those themes replace the fork's old pure-black-only styling, so port
AAWS panel updates rather than re-applying a black stylesheet:

- The Msgs tab frames the AAWS Messages board (`BOARD_URL`); the `text`
  buttons on Dial, Contacts and Calls open the board for that number, and the
  board is the single source of message state.
- Browser mode keeps the 400x660 floating card. `?app=1` switches to the
  full-bleed `html.standalone` layout used by the native window.
- Keep the native title bar; do not replace it with custom window chrome.
- Keep the AAWS panel version comment and bump `PANEL_VERSION` when the page
  changes.

## Build and test

Prerequisites: Zig 0.14.1, Windows 10/11, .NET Framework 4.x (`csc.exe`) and the
WebView2 runtime (ships with Edge). The build script also looks for Zig in
`%LOCALAPPDATA%\Programs\zig-x86_64-windows-0.14.1\zig.exe`.

`zig build test` builds the unit tests in `ReleaseSafe`: safety checks stay on,
but std does not print its Debug-only `error.Unexpected` stack dumps. Pass `-Dtest-debug` when that trace is the thing you are chasing. On Windows the
suite also decodes a generated H.264 stream through ffplay, with SDL's dummy
video driver so no window opens; it skips when ffmpeg and ffplay are not on
`PATH`. The Windows integration suite covers the same path end to end: the fake
server streams H.264 at the port the dialer offers (`VIDEO_SEND`) and the
dialer must log `video received (N NAL units)`.

```powershell
zig build test                     # core unit tests (ReleaseSafe)
zig build test -Dtest-debug        # same tests in Debug, with stack traces
zig build check-windows            # compile-only Windows cross-check
.\build-windows.ps1                # standalone app in dist\VoIPDialer
.\build-windows.ps1 -Run           # build and launch
.\build-windows.ps1 -SmokeTest     # build, verify lifecycle/token, close
.\windows\integration-test.ps1     # end-to-end against tests/fake_sip_server.py
```

A `comptime builtin.os.tag == .windows` branch is only analysed on the platform
it selects, so a type error hidden in the other branch passes `zig build test`
here and fails CI's Linux job. Type-check that branch from Windows without a
Linux machine or container:

```powershell
zig test src/main.zig -target x86_64-linux-gnu -fno-emit-bin
```

That is how `fd206d1`'s `?[]u8` / `[]const u8` mismatch in `src/ai.zig` was
found: the check reports `src/ai.zig:833:27: error: expected type '?[]u8',
found '[]const u8'`. `-fno-emit-bin` means nothing runs, so POSIX-only tests
that shell out (`sh`, `parec`) are fine.

When a test must use a shell, do it the way the older ones here do: `sh ...` on
POSIX and `cmd.exe /C "....bat"` on Windows, selected with
`comptime builtin.os.tag == .windows`. Assertions stay the same across both.

The build refuses to run while `VoIPDialer.exe` is open, so a locked backend
cannot leave a half-updated `dist\`. Close the window before rebuilding.

`windows\smoke-test.ps1` checks, with no manual clicking:

- the window opens with the AAWS panel, no browser chrome, and the title `VoIP Dialer`;
- without the WebView2 runtime (`VOIPDIALER_TEST_NO_WEBVIEW2=1`) it logs the reason, starts no backend and exits 1;
- the backend runs without a console window and listens on loopback;
- `host.log` shows `<token>` but never the 32-character capability;
- `/` and `/api/command` return 404 without the token and a foreign `Host`
  returns 403;
- `doctor` exits in a few seconds when no SIP server answers (the UDP
  `OPTIONS` ping times out instead of hanging);
- closing the window minimizes it to the taskbar instead of stopping the host,
  the backend keeps running (both the panel and its `ipc` child), and the window
  is minimized;
- a second launch hands off through the activation pipe, exits 0, leaves one
  host and no second backend, and restores the existing window;
- killing the host tree leaves no `voipdialer-backend.exe`;
- `dist\VoIPDialer\dialer.toml` survives rebuilds.

### Local SIP check without a PBX

`tests/fake_sip_server.py` (upstream) speaks digest REGISTER, OPTIONS,
INVITE/ACK/BYE with an SDP answer and a 440 Hz RTP stream, inbound MESSAGE,
call waiting and video, and logs everything it handles. Do not add a second
stub next to it: this one covers the whole signalling and media surface, and
keeping the upstream file means no merge churn.

On Windows it needs `python` (there is no `python3` alias) and a config that
registers `1001` with password `secret`. Python is only needed for this
optional check. `VIDEO=1` makes the server answer with an `m=video` line and
count the H.264 it receives; `VIDEO_SEND=<file.h264>` also streams that file
to the video port the dialer offers, which exercises the receive path.

```powershell
python tests\fake_sip_server.py 25060
# second window; dialer.toml must use [server] host/port 127.0.0.1:25060,
# register = true, and [account] username 1001 / password secret
$env:VOIPDIALER_CONFIG = "C:\path\to\that\dialer.toml"
.\zig-out\bin\voipdialer.exe doctor      # "answered OPTIONS" + registration
( sleep 9; Echo h ) | .\zig-out\bin\voipdialer.exe call 1002
```

The server log should show `digest check: ok`, `INVITE answered (200 OK with
SDP)`, the RTP stream, `RTCP SR from client` and the BYE; together those show
signalling and media both flow. `tests/integration_test.sh` automates the same
run on Linux with `python3` and `/tmp`, so keep the two in step.

## Windows-specific behaviour

- Plain `voipdialer gui` still falls back to the browser panel; the packaged
  app uses `voipdialer-backend.exe panel` plus WebView2.
- The host captures the full printed URL, including the per-launch
  `/<token>/` path, then appends `?app=1`; `gui/panel.html` uses that for the
  full-bleed standalone layout. The browser panel keeps the floating card.
  The host must never log the token: `LogLine` replaces it with
  `http://127.0.0.1:<port>/<token>/`.
- WebView2 environment creation starts before the backend URL is awaited, so
  startup does not pay for the two sequentially. Keep `EnsureCoreWebView2Async`
  on the UI thread.
- The panel only answers its own `Host` and same-origin requests. The host's
  `quit` POST needs no `Origin` header, but do not move the page or API off the
  token path; both are security boundaries upstream maintains.
- Audio uses WASAPI (`src/win_audio.zig`) and the default devices; config
  `capture_device`/`playback_device` are PipeWire/PulseAudio names and are
  ignored with a warning.
- Config precedence stays `--config`, `$VOIPDIALER_CONFIG`, `./dialer.toml`,
  then `%APPDATA%\voipdialer\dialer.toml`.
- Recordings are stereo on Windows too: the WASAPI capture thread writes the
  left channel and the decoded peer the right, through the same `WavWriter` as
  Linux. A machine with no capture device records silence on the left, so the
  recording still splits but the transcript is unlabelled.
- `VOIPDIALER_CAPTURE_WAV` stands in for the microphone: the capture side reads
  that 16-bit mono PCM WAV at the call's rate in place of a device, hands it
  over in real time and sends silence after its end, and a bad header, format
  or rate fails the open with the reason in the log. It exists because a
  Windows runner has no audio endpoint: the suite uses it to record a real left
  channel and to check `ai.split_turns` and the `turns: N` line in `calls`. The
  app and the installer never set it.
- `ai.transcribe_cmd` runs as a child process, and
  `ai.transcribe_timeout_secs` is enforced by `signalChild`'s Windows branch:
  Windows has no `SIGTERM`, so both the first and the forced signal call
  `TerminateProcess`. Keep the deadline on its own thread - `ai.zig`'s
  SIGTERM-ignoring test skips on Windows, and the deadline test uses `ping.exe`
  as the sleeper so the killed process itself owns the pipes (killing a shell
  wrapper leaves its child holding them).
- A refused registration reaches the page: the `register_failed` event carries the sentence the endpoint kept in `registerFailure()` (a rejected status, no answer, credentials the server keeps challenging). Keep that field wired when porting registration code - the app hides the log, so a bare `registration failed` is a dead end.
- The panel binds to `127.0.0.1` only. Do not change that to a public bind.
- Winsock's `SO_RCVTIMEO`/`SO_SNDTIMEO` take a `DWORD` of milliseconds, not a
  POSIX `timeval`. Always use `util.setRecvTimeout`/`util.setSendTimeout`; a
  raw `timeval` starts with zero seconds, which Windows reads as "wait forever"
  and hangs the receive threads during shutdown, hangup and TCP/TLS setup.
- Winsock also serialises the blocking calls of one socket: while a thread sits
  in `recvfrom`, another thread's `sendto` on that same socket never returns.
  Signalling, RTP and RTCP each send and receive on one socket, so every RX
  loop waits on `util.waitSocketReadable` (a 200 ms `select`) and only calls
  `recvfrom` once a datagram is waiting. Never add a bare blocking `recvfrom`
  to a socket that other threads send on, or `doctor`, `register` and outgoing
  audio freeze on the first packet.
- `select` alone holds that lock too: measured on a Windows call, a 20 ms audio
  frame cost 20 to 45 ms in `sendto` while the receive loop was polling the
  same socket, so the call went out at half speed. Audio is the only socket
  busy enough to care, so `sendAudio` leaves its packet in `Session.tx_frame`
  and the receive loop - the socket's only user - sends it on each pass, with a
  5 ms wait so a frame moves while the peer is quiet. Keep the audio socket to
  that one thread, and copy the pattern if video ever needs the frame rate.
- The signalling socket has the same single owner on Windows: `sendRaw` hands
  a datagram to the receive loop (`queueSignalling`) and that loop sends it
  (`flushSignalling`), because a `sendto` from the caller waited 8 to 36
  seconds for the loop's `select` to release the socket under load. That
  stalled REGISTER, INVITE and BYE past their transaction deadlines, and a
  hangup could take half a minute. Requests the loop answers itself (a 200 OK
  to an inbound request) are sent directly, since the socket is free then.
  Linux still sends from the calling thread.
- `windows/dialer.toml` is the tracked starter config despite the general
  `dialer.toml` ignore rule. It must stay placeholder-only (no credentials);
  the build copies it to `dist\` only when no config exists yet.
- `build-windows.ps1` compiles the host with the .NET Framework compiler; do
  not introduce a requirement for the .NET SDK.
- `MagikDialer.exe` carries the app inside itself, so a committed copy is a
  build artifact that goes stale: rebuild it with `windows\make-installer.ps1`
  whenever the app changes, and CI builds it on every push to prove the script
  still runs and the committed copy still reports the app's version. PowerShell
  does not wait for a GUI exe, so anything that runs it must use
  `Start-Process -Wait` rather than `$LASTEXITCODE`.
- ffmpeg cannot ride along in that installer: `ffmpeg.exe` and `ffplay.exe` are
  about 213 MB together and GitHub rejects any file over 100 MB, so the
  installer downloads them (offered after an install, or `-WithFfmpeg`;
  `-NoFfmpeg` for scripted installs) from the gyan.dev build the CI job installs,
  and writes them beside the dialer where `util.toolBesideExe` looks first. A
  fetched tool under 512 KB is treated as a broken download and removed.
  `VOIPDIALER_FFMPEG_URL` overrides the source, which is how CI exercises the
  extract path against a stand-in zip; do not commit a bundled copy instead.
- Video runs ffmpeg, and a copy beside the dialer wins over `PATH`
  (`util.toolBesideExe`, which `doctor` asks too): `build-windows.ps1` copies
  `ffmpeg.exe`/`ffplay.exe` from `PATH` or `%FFMPEG_DIR%` into `dist\VoIPDialer\`
  when it finds them, so video works on a machine that never installed ffmpeg.
  `-NoFfmpeg` skips that copy (and removes an older one) to keep the artifact
  small. Without a copy or a system install, a `[video] enabled` call still
  runs, logs `video send disabled: ffmpeg was not found ...`, and the suite
  skips its H.264 checks. The panel repeats that sentence on its notice line
  at startup (`video_unavailable`), because the app hides the backend log;
  the suite's `panel-notice` scenario starts the panel with no ffmpeg reachable
  and reads the event from the poll body and the handler from the served page.
  On Windows that event carries `"fetch":true` and the page shows a `get video`
  button, which sends `video-tools`: `video.fetchTools` downloads the same
  gyan.dev build through the OS PowerShell (an absolute
  `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`, because the
  PATH may hold nothing) and takes only `bin\ffmpeg.exe` and `bin\ffplay.exe`
  out of the zip, into the folder `toolBesideExe` reads. It runs on the panel's
  job thread and answers `{type: video_tools, state: started|progress|done|failed}`:
  the download reads the response a chunk at a time and reports `progress` with
  the bytes written and the announced total, which the page draws as
  `45% - 12s so far` (the clock alone when the total is unknown).
  `VOIPDIALER_FFMPEG_URL` overrides the URL, which is how the suite's
  `panel-notice` scenario fetches from a stand-in zip and then deletes what it
  fetched.
- A call that receives video logs `video received (N NAL units)` when it ends,
  so the receive path can be read from a log; the Windows suite checks it.
  RTCP is bound before the video RTP socket in `Session.create`, because an
  ephemeral video port can land on the audio port + 1 and disable the reports.
- The one-second microphone probe is shared: `doctor --capture` and the
  panel's `test microphone` button both call `probeCapture`, which runs
  `parec` upstream and `probeCaptureWasapi` on Windows. Keep the
  `{"type":"probe","state":"ok|silent|none|failed","message":...}` shape when
  porting the panel - `gui/panel.html` and `gui/shell.qml` both render it. The
  suite's `probe` scenario drives it through `ipc`, through the panel's own
  `api/command` + `api/poll` pair (what the button does), and through
  `doctor --capture`, and fails if the Windows build answers with the POSIX
  `parec` wording.
- Windows devices are picked by name: `win_audio.devices` enumerates the
  active endpoints and reads `PKEY_Device_FriendlyName`, `pickDevice` matches
  `audio.capture_device`/`audio.playback_device` case-insensitively and falls
  back to the default with a warning, and `checkDeviceName` in `cli.zig` lists
  the names when one does not match. The names are the ones Windows shows in
  Settings, not PulseAudio source/sink names.
- A taken `server.local_port` is explained once: `Endpoint.init` prints the
  busy-port sentence, and every command that starts a dialer (`daemon`,
  `register`, `call`, `sms`, `shell`, `ipc`) exits 1 on it without a generic
  `fatal: AddressInUse` line after it. `panel` and `gui` refuse before
  spawning anything.
- Windows cannot deliver `SIGTERM` to a native process. `daemon` installs a
  console control handler instead, so Ctrl+C, Ctrl+Break or a closing console
  take the SIGTERM path: hang up, unregister, `daemon: stopped`, exit 0. The
  suite sends `CTRL_BREAK_EVENT` through `windows\daemon-stop.py`, because the
  event only reaches a process group and PowerShell can create neither.

## Upstream areas that need care

- `gui/panel.html` — the AAWS v1.9 panel (themes, board frame, `PANEL_VERSION`)
  and the fork's `?app=1` standalone layout live in the same file. When porting
  upstream, keep the AAWS panel and its host `ring` message and re-apply only
  the fork's standalone pieces.
- `src/cli.zig` (`cmdGui`, `cmdPanel`, `cmdIpc`) — upstream may change the
  panel/IPC contract; keep the host's URL parsing and `quit` shutdown working.
- `src/panel.zig` — endpoint paths, the per-launch token URL and
  `VOIPDIALER_NO_BROWSER` must remain compatible with the host. If the URL
  shape changes, update the host regex and the redaction pattern together.
- `src/endpoint.zig`, `src/util.zig` — the RX loops call
  `util.waitSocketReadable` before `recvfrom` because of the Winsock blocking
  serialisation described above. Upstream will not have that call; put it back
  in `Endpoint.rxLoop`, `Session.recvLoop`, `Session.videoRxLoop` and
  `Session.rtcpLoop` if a merge drops it.
- `build.zig` — `check-windows` and native Windows builds must keep working.
- `README.md` — preserve the Windows section when upstream edits nearby text.

## Committing

- Use the repository's configured `user.name`/`user.email`; do not change
  global Git config.
- Fork-only changes: prefix `Windows: ...`.
- Upstream imports: prefix `Upstream sync: ...`.
- Keep `dist/`, `.zig-cache/`, `zig-out/`, `dialer.toml`, recordings and API
  keys out of commits.

## Where things stand

State as of 2026-12-16, at 0.2.7 (released) on top of upstream `b433c57`
(after `2b95af2`, the modern Messages tab and extension-102 caller-ID proof,
merged on top of the QML-pad call `4f3df8b`), with the AAWS panel v1.9 and
host changes from `Documents/AAF/MagikDialer` ported in: the browser panel is
the v1.9 copy (warm default theme, board frame, `text` buttons, `ring`), the
QML panel has upstream's modern Messages tab with suggestions and per-chat
drafts, the host raises on `ring`, accepts second-launch `tel:` handoff,
minimizes on close, and has a tray icon with Open/Quit (plus `--quit`).
`zig fmt --check build.zig src/`, `zig build test` (148
passed, 4 skipped - upstream's POSIX-only cases), `zig build`,
`zig build check-windows`, `node tests/panel_js_test.js` (149/0),
`node tests/qml_js_test.js` (205/0), `node tests/panel_dom_test.mjs` (22/0),
`windows/smoke-test.ps1` (31/31) and the full Windows suite (214 passed, 0
failed, 3 skipped on the last run) pass; `windows/tcp-test.ps1` remains green
(100 passed, 0 failed, 3 skipped). `tests/panel_test.sh` and
`tests/panel_browser_test.js` could not run on this Windows host (CI runs them
on Linux). The machine has WebView2 runtime 158.0.4370.61;
`VOIPDIALER_TEST_NO_WEBVIEW2=1` still exits 1 and logs the missing runtime.
`MagikDialer.exe` was rebuilt (1.3 MB, sha256 `6d5ba60c...`) and the installed
app 0.2.7 in `%LOCALAPPDATA%\Programs\VoIPDialer` matches `dist` (host
`cc14c481...`, backend `4668f540...`, panel `f8b8ab54...`) with `dialer.toml`
kept (`caller_id = "3527821543"`). On `c73879a`: CI `49852376880` and
`Windows app` `49852376960` are green. On `e63452f` (the upstream
Messages/caller-ID sync): CI `49858455883` and `Windows app` `49858455889`
are green. On `624f098` (tray Quit and `--quit`): CI `49869661541` and
`Windows app` `49869661773` are green. `9e11f43` is
released as `v0.2.7` (annotated tag on `adaa028`, the tracked `MagikDialer.exe`
rebuilt at 0.2.7 from that tree, installed app 0.2.7 in
`%LOCALAPPDATA%\Programs\VoIPDialer` with hashes matching `dist` and
`dialer.toml` kept with `caller_id = "3527821543"`). On `adaa028`: Release
`49644700857`, CI `49644693006` and `Windows app` `49644693069` all green;
the published `v0.2.7` `SHA256SUMS` is pinned in `packaging/PKGBUILD` and
`.SRCINFO` and the release body is `release-notes/v0.2.7.md`. The installer
scenario now checks the installed host's missing-runtime exit too (4 more
checks, 11 in the scenario); on `d54e66c` CI `49647233312` and `Windows app`
`49647233184` are green. `MagikDialer.exe`
was rebuilt at 0.2.6 before that as `v0.2.6` (annotated tag on `cd02330`,
Release runs `49619674336`/`49619621676`, CI `49619620674` and Windows app
`49619620911` all green). `Windows app` run
`49395166566` (commit `b54d200`) was the first green job since 2026-12-08: 7
unit checks, integration 210 passed / 0 failed / 2 skipped, TCP 100 / 0 / 3, no
`FAIL` line; the log artifact called the suites were writing under `%TEMP%`
instead of `runner.temp`, `recv-video` caught a one-shot H.264 burst, and
`rxLoopStream` never drained the signalling queue on exit (the TCP ACK for a
refused INVITE was freed unsent). All three are fixed and recorded in
`NOTES.md`. The upstream 0.2.5 merge added caller ID as `P-Asserted-Identity`,
local ringback/ringtone, the 40000-entry snapshot cap and 16 MiB panel line,
200-row contact paging, the Android config gate and the node panel suites, with
these entries plus the missing-runtime work are released as `CHANGELOG.md`'s
`[0.2.6] - 2026-12-15` section (body in `release-notes/v0.2.6.md`), and
upstream's QML-panel call check (`4f3df8b`) is in `gui/shell.qml` and
`tests/gui_smoke.sh` (20 checks). `windows/VoIPDialerHost.cs` now handles a
missing WebView2 runtime: it
shows the download address, starts no backend and exits 1; a failed start stops
the backend and exits 1 too. Keep this section current - a new session reads it
before anything else, and a stale copy is worse than none.

What landed last (Windows work on top of the 0.2.1 sync):

- Missing WebView2 runtime: `VoIPDialerHost` checks for it before starting the
  backend, shows a message naming the runtime and Microsoft's download address,
  starts no backend, and exits 1; no browser fallback. A start failure after the
  backend is up now stops it and exits 1.
- Upstream `bdf35c4` merged (20 commits after `14db5a3`): caller ID sent as
  `P-Asserted-Identity`, local ringback/ringtone, 40,000-entry phone-book
  snapshot with the 16 MiB panel line, 200-row contact paging, Android config
  gate, node panel suites and the installed-panel test. `src/` took upstream's
  behaviour, the fork panel kept its messages layout and gained the paging, and
  the node browser-panel test was adapted to that panel (156 checks).
- `tests/panel_browser_test.js` (the Chromium run) was adapted to the fork
  panel's title (`VoIP Dialer`) and `#account`/`#domain` header after CI run
  `49461384775` failed those two assertions on `c8cd73e`; `Windows app` run
  `49461384733` was green. Fixed in `d97bb09`, where CI (`49588111728`) and
  `Windows app` (`49588111558`) are both green.
- Upstream release bodies for `v0.2.4` through `v0.2.0` were pasted from their
  `CHANGELOG.md` sections over the generated compare links.
- SIP datagrams are queued to the receive loop on Windows. A `sendto` from
  the calling thread waited for that loop's `select` to release the socket -
  8 to 36 seconds under load - which delayed REGISTERs, INVITEs and BYEs past
  their transaction deadlines and made a hangup take half a minute. The core
  suite's call checks now run in seconds instead of timing out.
- `Endpoint.rxLoop` drains the signalling queue once more before it exits.
  `deinit` stopped and joined the loop and then freed the queue, so a datagram
  queued as the process shut down - the ACK for a refused INVITE, or a last
  BYE - was freed unsent. The Windows `refused` check caught it after the
  0.2.2-0.2.4 sync.
- `util.monoMs` follows a monotonic clock based at the wall clock's first
  reading. It used `std.time.nanoTimestamp`, which is the system clock on
  Windows, so an NTP correction could expire a timeout early or late.
- `voipdialer init --from-microsip` imports a MicroSIP account (UTF-16LE INI)
  into a starter config; MicroSIP's encrypted password is left blank with a
  warning.
- The `0.2.1` sync (see the [Sync log](#sync-log)) brought the inbound
  re-INVITE/disposition work and the ACK for a refused INVITE into `src/`, but
  the Windows suite did not cover any of it.
- So the suite now does, against the built binary on this machine: `hold`
  through the audio (a WAV stands in for the microphone, no RTP leaves while
  held, the peer is recorded as silence and comes back), `timer` (a 4 s session
  timer refreshes a held call with `sendonly`, never resumes it, never
  expires), `refused` (`486` ACKed before the server retransmits it),
  `refresh-491` (ACKed, retried with a fresh CSeq, timer re-armed, call kept
  up), call waiting's parked re-INVITE applied, and the `ipc` `history` turn
  count.
- Suite bugs fixed on the way: the turn-count check called a nonexistent
  `history` CLI command (it is an `ipc` command); `timer` raced its own hangup
  against the 2 s refresh (delays are now 6 s / 5 s); `hold` compared absolute
  frame counts that swing 14-690 with Windows' timer tick (it now needs a
  `>= 3 s` RTP gap at the resume of a 4.5 s hold); `waiting` sent one `a` and
  could beat the server's second call (now sent twice); `refused` raced its own
  500 ms T1 (now `REFUSAL_T1=2`).
- `build-windows.ps1` no longer bundles a package-manager shim as ffmpeg
  (Chocolatey's `bin\ffmpeg.exe` cannot run outside its `lib\` tree, which
  broke video and the `recv-video` check). Each copy is run with `-version`
  before it is kept, and a stale copy in `dist` is removed. `FFMPEG_DIR`
  pointing at a real folder still bundles.
- `windows/AssemblyInfo.cs` and the committed `MagikDialer.exe` are both
  0.2.6 (the `Windows app` job compares them); `MagikDialer.exe` is rebuilt
  from the final `dist`.
- Upstream `0.2.2`-`0.2.4` are in (see the [Sync log](#sync-log)): a call
  publishes a `dialing` state before the INVITE wait starts, so the panel shows
  `calling <number>` and its Call button becomes `end call`; `end call` while
  the invitation is still going out raises `Endpoint.requestCancel` on the
  input thread (the command loop is parked in the transaction), which sends
  `CANCEL` and leaves the call at once instead of waiting out the 45 s ring;
  and `message_sent` carries `delivered`, so a `202 Accepted` reads `accepted
  for <peer> - the server did not confirm delivery` in both panels while the
  log names the message context a 202 points at. `LineReader` grew the `hook`
  those cancels ride on.
- `build-windows.ps1` left `$LASTEXITCODE` at -1 after a successful build (an
  earlier probe set it), so `make-installer.ps1` without `-SkipBuild` threw
  "build-windows.ps1 failed" after `dist` had been built. It now exits 0,
  which is what the packaging step reads.
- `Invoke-Interactive` waits for events instead of only sleeping: a step can
  name a `WaitFile`/`WaitFilePattern` (a line the fake server logs and flushes)
  and a `TimeoutMs`, so hold/resume/hangup land after the `INVITE answered`,
  `sendonly`/`sendrecv` and `re-INVITE accepted` lines. `hold`, `timer`,
  `waiting`, `transfer`, `refresh-491`, the outbound/`turns`/SRTP calls, both
  video calls and the incoming shell use it, and a step whose line never
  arrives prints `[harness] ... never showed ...` and sends its key anyway, so
  a real bug still fails a check rather than hanging the suite.
- `.github/workflows/windows.yml` stages `%TEMP%\voipdialer-integration` and
  `%TEMP%\voipdialer-tcp` under `runner.temp` and uploads them as a
  `windows-suite-logs` artifact on failure (the job log only gives a count).
  They are different directories on a runner - `%TEMP%` is under
  `C:\Users\runneradmin\AppData\Local\Temp`, `runner.temp` is `D:\a\_temp` -
  and naming the `%TEMP%` paths in `with.path` uploaded no files at all. The
  job's timeout is 30 min.
- The two `src/ai.zig` turn tests the upstream sync brought in called `sh`, so
  they failed on Windows. They now write a `turn.bat` that reads the scratch
  file's name (`findstr %~1`) and a `t.bat` that prints a fixed line; the
  expectations are unchanged (`zig build test`: 145 passed, 3 skipped).

Next, in the order they were suggested:

1. Read `windows-suite-logs` from the next failing `Windows app` run: the fixed
   sleeps in `Invoke-Interactive` are gone, so a failure there now means either
   a real bug or a genuine timeout, and the `[harness] ... never showed ...`
   line on stdout says which step gave up. `48c5116`'s failures (`RTCP receiver
   reports`, `inbound message stored`, `shell exits cleanly`, `call waiting
   exits cleanly`) are the ones to keep in mind.
2. Check upstream again and port anything after `0.2.4`, recording it in the
   [Sync log](#sync-log).

## Sync log

| Date | Upstream commit | Notes |
| --- | --- | --- |
| 2026-12-06 | `28aae0d` | Fork created from MagikDialer `main`; added the standalone WebView2 host, black panel theme, Windows build script and this file. |
| 2026-12-06 | `373e612` | Merged call transfer, call waiting and RFC 4028 session timers. Core (`src/`), tests and QML came in unchanged; the panel gained the Swap button, transfer row and `waiting`/`parked` state without changing the black theme. `zig build test` and `zig build check-windows` pass, and the Windows app was rebuilt and relaunched. |
| 2026-12-06 | `8f401fe` | Merged the per-launch panel token (`4a4572e`), CI (`101d5c6`, `8f401fe`), and the docs/security/contributing files (`0bf8e0d`). The panel now serves under `/<token>/` with relative API calls; the host regex captures the token path, still appends `?app=1`, and redacts the token from `host.log`. |
| 2026-12-06 | `12b0643` | Merged the CI/test-only change that reports microphone checks as `SKIP` when the runner has no capture source. No Windows code changed. |
| 2026-12-06 | `ff983d9` | Merged the busy-port message (`util.errPortInUse`, printed by the bind in `Endpoint.init`), the daemon's exit 1 on a taken port, and the AUR `.SRCINFO`/`PKGBUILD` metadata. No conflicts; the four merged Zig files came back CRLF and were normalised to LF again. `zig build test` (107 passed, 2 skipped) and `zig build check-windows` pass. Checked on Windows: a second `daemon` on a busy `local_port` exits 1 with "SIP port 25673 is already in use - another voipdialer is probably running; stop it, or set server.local_port = 0 in <config>" and no `fatal:` line, while `register` prints the same sentence followed by `fatal: AddressInUse`. |
| 2026-12-06 | `3146bec` | Merged the 0.1.1 release, `--log-level` and JSON `doctor`, the headless `daemon`, the release/AUR packaging and the shared-arena lock with its busy-port refusals. Only `.gitignore` conflicted and both sides were kept; `src/cli.zig`, `src/main.zig`, `src/panel.zig` and `src/util.zig` merged clean but needed LF line endings again. The host version metadata moved to 0.1.1, and `zig build test` (107 passed, 2 skipped) and `zig build check-windows` pass. The smoke test still fails its two `doctor` checks: a blocking `recvfrom` in the endpoint's RX thread blocks `sendto` from the calling thread on the same UDP socket, so `doctor` and `register` hang against a silent server. Reproduced on the pre-merge commit, so it is not caused by this sync; fixed afterwards by polling the sockets with `select` before each `recvfrom`, which turns all 13 smoke checks green. |
| 2026-12-07 | `4fc8db7` | Merged the busy-port exits for `register`, `call`, `sms`, `shell` and `ipc` (`initEndpoint`) and the panel suite's shared-sentence checks - the same follow-up this fork had just done, so the fork's own copy of the helper was dropped in favour of upstream's. Only `src/cli.zig` and `CHANGELOG.md` conflicted; `NOTES.md`, `README.md` and `tests/panel_test.sh` came in. `zig build test`, `zig build check-windows` and the Windows suite pass, and the busy-port scenario still covers all five commands. |
| 2026-12-07 | `ed584e3` | Merged talk time in transcripts (`Talk time: Me 12s, Peer 9s`, first speaker leading with a 300 ms margin) and the `doctor` audio section that flags a `.monitor` capture device. `README.md` conflicted on the test counts only and upstream's 128/68 were kept. `windows/integration-test.ps1` needed no change: its transcript is one-sided, so it stays unlabelled. Added `install-windows.ps1` (per-user install, Start Menu and Apps entry, `-Uninstall`) and recorded it here. Verified: `zig fmt --check`, `zig build test`, `zig build check-windows`, `build-windows.ps1` and an install of the result. |
| 2026-12-07 | `210522d` | Merged local transcription (`ai.transcribe_cmd`, `ai.transcribe_timeout_secs`), the off-call-thread AI job, stereo recordings split into `Me`/`Peer`, the "both channels carry the same voice" warning, per-thread inbox reads with contact names, `redial`, and the single-pass inbox/perf work. `CHANGELOG.md` and `README.md` conflicted (both sides kept; upstream's 126-test count adopted). No `src/` conflict, but `WavWriter.close()` is a semantic one: the fork's `48ab492` returns header errors (`!void`) while upstream's new call sites assume `void`, so the new call sites in `audio.zig`/`ai.zig` handle the error. Two upstream timeout tests needed a Windows form: `ping.exe` as the sleeper and a skip for the untrappable-SIGTERM case. The Windows suite gained a stereo/local-transcription scenario (92 checks). Verified: `zig build test` (122 passed, 4 skipped on Windows), `zig build check-windows`, the full Windows suite green, `build-windows.ps1 -SmokeTest` green. |
| 2026-12-07 | `278de0b` | Merged `calls` printing `talk time:` from the stored transcript, `doctor` checking the configured device names against `pactl` with a `--capture` one-second probe, the panel's `probe` command and `test microphone` button, and the `talk` field in the history snapshot (`gui/shell.qml`, `gui/panel.html`). Nothing conflicted; `src/cli.zig` merged clean. The probe stays POSIX-only upstream, so on Windows the new button reports that no audio is checked rather than recording. Follow-ups from the previous sync: `windows/integration-test.ps1` puts `dist\VoIPDialer` on `PATH` for the run, so it uses the bundled ffmpeg and the video checks no longer skip without a system-wide install, and `install-windows.ps1 -Uninstall` keeps the installed `dialer.toml`. Verified: `zig fmt --check`, `zig build test` (127 passed, 4 skipped), `zig build check-windows`, the Windows integration suite and smoke test, and an uninstall/reinstall. |
| 2026-12-07 | `7539bcc` | Merged the stored-transcript read-back (`transcript <id\|last>`, `transcript <id>` on the IPC channel, the `id` in each `history` item, the Calls tab in both panels) and the `ipc` fix that dropped queued commands when stdin closed. `gui/panel.html` conflicted in its stylesheet only: upstream's module edits merged clean, the fork's black theme was kept, and the new `.transcript` pane and `text` button were restyled in it. `windows/integration-test.ps1` gained the read-back checks, the piped `ipc` burst (a `-CloseStdin` switch on `Invoke-Interactive`) and two served-page checks for the transcript pane. `zig fmt --check`, `zig build test` (129 tests), `zig build check-windows` and the Windows suite (118 checks) pass. |
| 2026-12-07 | `cc6e1b0` | Merged the `ipc` startup fix: `ready` and the first state line are written as the channel opens and the registration attempt runs on the first idle pass, so a server that accepts the connection and never answers no longer holds the panel blank for the 8 s transaction timeout. `src/cli.zig` conflicted: the fork's `video_unavailable` event stays where it was, and the `register_failed` sentence moved from the startup registration to the deferred attempt (it is written when that attempt fails, so a refused registration still reaches the page). `windows/integration-test.ps1` gained `-Transport` on `New-DialerConfig` and a silent-server check in the `ipc` scenario (an unaccepted `TcpListener`, `ipc` bounded at 4 s, `ready` and a state line in the log). `zig fmt --check`, `zig build test`, `zig build check-windows` and the Windows suite pass. |
| 2026-12-07 | `739d765` | Merged the call-list search: `calls <words>` keeps the calls whose peer, status, summary or stored transcript holds every word and prints `N of M calls match '<words>'`, `history [n] [words]` filters the same way for the panels, and the Calls tab gained a find box. Nothing conflicted. `windows/integration-test.ps1` checks both CLI searches, both filtered `history` commands in the piped `ipc` burst and the served page's find box. `zig fmt --check`, `zig build test`, `zig build check-windows` and the Windows suite pass. |
| 2026-12-07 | `8e2c734` | Merged `ce8d099` (`inbox --find <words>`, which prints the messages holding every word above `N of M messages match '<words>'`; the find box above the conversation list in both panels, sending `threads <words>`; and a filtered thread row showing the message that matched) and `8e2c734` (`match: <line>` under a filtered row in `calls`, the `match` field on a filtered `history` item, and the line drawn under the row in both panels). `gui/panel.html` conflicted in its style block only: the fork's restyled panel stays and gains upstream's `.list li.wrap` and `.list li .hit` rules for the matched line, and the fork's video notice and `get video` button stay where they were. `src/cli.zig` and `src/store.zig` merged clean but came back CRLF, normalised with `zig fmt`. `windows/integration-test.ps1` gained what the Linux suite checks: `inbox --find` with a match and with none, `match:` in the `calls` listing, `match` on a filtered `history` row in the piped `ipc` burst, a filtered `threads` row whose `last` is the message that matched, and the messages tab's find box plus the matched line in the served page. `zig fmt --check`, `zig build test`, `zig build check-windows` and the Windows suite (146 checks, 1 skipped: the installer round trip skips while the app is installed) pass, and `MagikDialer.exe` was rebuilt. |
| 2026-12-07 | `9c934af` | Merged `ai.split_turns` (off by default): `audio.splitTurns` cuts each side at its own silences (a turn ends after 350 ms of quiet, anything under 250 ms is dropped, and more than 60 turns is refused rather than run), each turn becomes a mono WAV beside the recording, and the transcriber runs once per turn in start order so the `Me:`/`Peer:` labels alternate. `src/settings.zig` carries the key and both panels expose it. Nothing conflicted, but the fork's `WavWriter.close()` returns `!void` while upstream's new call sites assume `void`: `writeTurn` propagates the error, its `errdefer` and the four new test call sites handle it. `windows/integration-test.ps1` gained `-SplitTurns` on `New-DialerConfig` and a second call with the setting on - Windows has no stand-in capture source, so that call is one-sided and has to keep the block transcript with no `*.turn.N.wav` left; the interleaving itself is pinned by the unit tests. `zig fmt --check`, `zig build test` (133 tests), `zig build check-windows` and the Windows suite (149 checks, 1 skipped) pass, and `MagikDialer.exe` was rebuilt. |
| 2026-12-07 | `29a95b2` | Merged `calls` printing `turns: N` under a labelled transcript (the number of transcriber runs it cost) with `summarize` logging the same count, the searched-for words marked inside a `match:` line in both panels, and `doctor --transcribe`: one timed run of `ai.transcribe_cmd` on a scratch WAV in `%TEMP%`, a per-call estimate when `ai.split_turns` is on, and a `turn splitting` line in every doctor run. `gui/panel.html` conflicted in its style block only, so the fork's black panel stays and gains `.list li .hit mark`; the fork's download notice now also counts the seconds while `get video` runs. The fork's `WavWriter.close()` returns `!void`, so `writeProbeWav` uses `try`, and the probe's unit test runs `cmd.exe /C "echo ..."` on Windows instead of `sh -c`. `windows/integration-test.ps1` gained the `doctor --transcribe` checks, a plain `doctor` run that must not start the model, and `-Installer <exe>`; the `turns:` line needs a labelled transcript, which Windows cannot record without a capture stand-in, so that count stays pinned by the unit test. CI now runs the suite's `installer` scenario against the exe it just built instead of keeping its own copy of the ffmpeg round trip. Verified: `zig fmt --check`, `zig build test`, `zig build check-windows`, the Windows suite, and `MagikDialer.exe` rebuilt. |
| 2026-12-08 | `b53d87f` | Merged the 0.2.0 and 0.2.1 releases: hold audio coverage, RFC 4028 session refreshes with the `491`/glare paths, in-dialog re-INVITEs applied to the addressed call, ACKs for refused INVITEs, the linear-time phone-book sync and the `socket_error` ordering fix. Only `CHANGELOG.md` conflicted (both sides kept). `zig fmt --check`, `zig build test` and `zig build check-windows` pass. Two fork fixes came out of the Windows suite: SIP datagrams are queued to the receive loop on Windows (a `sendto` from another thread waited 8-36 s for its `select`, delaying a BYE by up to half a minute), and `util.monoMs` now reads a monotonic clock instead of the system clock. Also added `init --from-microsip`. |
| 2026-12-08 | `868567b` | Merged 0.2.1: every inbound in-dialog re-INVITE is applied instead of refused `488` (codec kept or `488`, retargeted media, `sendonly`/`inactive` as hold, echoed `Session-Expires`, Contact as the new target), glare answers `491` and retries after 2.1-4 s with a fresh CSeq, and a refused INVITE (`486`/`487`/`488`/`491`, or the `401`/`407` challenge) is ACKed inside its own transaction. `CHANGELOG.md` conflicted only. `windows/integration-test.ps1` had not covered any of it, so this pass added the `hold`, `timer`, `refused` and `refresh-491` scenarios and extended `waiting` and `core`; `tests/fake_sip_server.py` gained `client_rtp_idle_ms()` and `REFUSAL_T1`, and counts client RTP only when asked. Five suite timing bugs were fixed (nonexistent `history` CLI command, `timer` refresh race, `hold` frame counts, `waiting` single `a`, `refused` T1), `build-windows.ps1` stopped bundling a Chocolatey ffmpeg shim, the stale 0.2.1 installer was rebuilt, and the Windows suite runs 201 / 0 / 0. |
| 2026-12-09 | `14db5a3` | Merged the 0.2.2, 0.2.3 and 0.2.4 releases: the 0.2.2 phone-book fix already arrived with `b53d87f`; a call publishes a `dialing` state before its INVITE wait and can be cancelled while it rings (`LineReader.hook` raises `Endpoint.requestCancel` so `CANCEL` leaves the parked transaction); `message_sent` carries `delivered`, so a `202` is no longer reported as delivery and the log names the message context it points at. The only `src/` conflict was `transact()`'s cancel check against this fork's form of the same wait (`tests/fake_sip_server.py` kept `REFUSAL_T1` and `client_rtp_idle_ms` beside the new `NO_ANSWER_FLAG`/`ACCEPT_ONLY_FLAG`). `CHANGELOG.md` was restructured so the fork's unreleased notes stay out of the released sections. `windows/AssemblyInfo.cs`, the CLI version and `MagikDialer.exe` are 0.2.4. Two Windows lineages had diverged (one with the MicroSIP import and queued SIP sends, one with the 0.2.1 suite coverage and the ffmpeg shim check) and were merged keeping both. Verified: `zig fmt --check`, `zig build test`, `zig build check-windows`, the full Windows suite 193 / 0 / 3, and `windows/make-installer.ps1`. |
| 2026-12-14 | `bdf35c4` | Merged the last upstream 0.2.5 batch (20 commits after `14db5a3`): caller ID presented as `P-Asserted-Identity` on INVITE/MESSAGE with `dialogFromUser()`/outbound ACK, local ringback and ringtone through `pacat`/WASAPI (`dial.ringback*`, `dial.ringtone`), 40,000-entry contacts snapshot cap with `max_ipc_line` at 16 MiB, browser-panel contact paging (200 rows + `show more contacts`), Android bundled-config gate and its self-test, `tests/panel_js_test.js`, `tests/qml_js_test.js`, `tests/panel_browser_test.js` and `tests/installed_panel_test.sh`. `src/` took upstream's side; the fork panel kept its messages tab and sliders, and `panel_js_test` was ported to the fork layout (156 checks). The Windows ring code passes `audio.playback_device` to `win_audio.Render.open`. `CHANGELOG.md` puts upstream's batch under `[Unreleased]` (version stays 0.2.5; the fork's tag came first). Verified: fmt, unit 148/4 skipped, node 156/184/36, build-windows, smoke 13/13, Windows suite 203/0/3, TCP 100/0/3. Also added the missing-WebView2-runtime message and pasted upstream release bodies v0.2.0-v0.2.4. |
| 2026-12-15 | `4f3df8b` | Merged the QML-panel call check: `gui/shell.qml` reports its pad keys and Call/End button centre beside callstate, and `tests/gui_smoke.sh` (20 checks) clicks `1 0 0 2` and Call/End against `tests/fake_sip_server.py` and asserts the INVITE, active state, BYE and idle. Doc conflicts in `AGENTS.md`, `NOTES.md` and `release-notes/v0.2.5.md` resolved keeping both sides, with `release-notes/v0.2.5.md` left as the published fork body. `qml_js_test.js` 184/0. Released as 0.2.6. |
| 2026-12-16 | `b433c57` | Ported `2b95af2` and `b433c57`: upstream's modern QML Messages tab (avatars, day separators, grouped bubbles, sent ticks, pill composer), `+ New message` contact suggestions, per-chat drafts previewed as `Draft: …`, header number subtitle and disabled-until-text send, preserving the fork's `register_failed` message detail. The AAWS v1.9 `gui/panel.html` stays unchanged because its Msgs tab is the AAWS board. `tests/fake_sip_server.py` gained `SIP_USER`/`SIP_PASSWORD` and `Contact`/REGISTER `From` logging; `tests/integration_test.sh` and the Windows core scenario now prove extension 102 registers and authenticates as 102 while calls/texts present `3527821543` in From and P-Asserted-Identity. `tests/qml_js_test.js` 205/0; Windows core 69/0. |
