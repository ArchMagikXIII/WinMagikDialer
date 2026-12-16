# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project aims
to follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- The browser panel is the AAWS panel v1.9: a warm default theme with a
  Colours picker (Dark, Light, Warm), the panel version beside the account, the
  AAWS Messages board framed in the Msgs tab (`http://10.0.0.150:8089/m`),
  `text` buttons on the Dial, Contacts and Calls tabs that open the board for
  that number, `+ new` and `board` controls there, local DTMF key tones on the
  keypad, amber notices that clear themselves, a `Dialing...` hold on the Call
  button, and an incoming call that switches to the Dial tab and posts `ring`
  to the host.
- The Windows host raises and focuses its window when the panel posts `ring`,
  hands a second launch's first argument (including `tel:` links) through the
  `MagikDialer.Desktop.Activate.v1` pipe, and dials that number once the panel
  is ready. A second launch exits 0; starting it with no number just restores
  the window.
- The Windows installer scenario checks the installed host's missing-runtime
  path as well: with `VOIPDIALER_TEST_NO_WEBVIEW2=1` the copy unpacked into the
  chosen folder exits 1, logs the reason in `host.log` and starts no backend.
- The Windows host has a system tray icon: double-click or Open restores the
  window and Quit shuts the dialer down cleanly, stopping the backend;
  `VoIPDialer.exe --quit` asks the running instance to quit the same way.
  Closing the window still minimizes it to the taskbar.

### Changed

- The QML panel's Messages tab now reads like a modern phone chat app:
  conversation rows carry an avatar, contact name, short time and unread
  badge; threads show date separators, grouped rounded bubbles, sent ticks and
  a pill composer. `+ New message` suggests matching phone-book entries, drafts
  stay with their conversation and preview as `Draft: …`, the header shows a
  known contact's number, and the send button stays dimmed until there is
  text. The browser panel keeps the AAWS Messages board unchanged.
- The integration suites prove extension 102's caller-ID path: registration and
  `Contact` stay on `102`, while calls and texts present `3527821543` in `From`
  and `P-Asserted-Identity`. The fake SIP server accepts `SIP_USER` and
  `SIP_PASSWORD` and logs `Contact` on INVITE/MESSAGE and `From` on REGISTER;
  `tests/integration_test.sh` has 144 checks and `tests/qml_js_test.js` 205.
- Closing the Windows window minimizes it to the taskbar instead of stopping
  the dialer, so incoming calls still arrive while it is minimized; the window
  is resizable with a 360x520 minimum. Quit from the tray icon or with
  `VoIPDialer.exe --quit` to stop the dialer and its backend cleanly (the
  missing-runtime and backend-exit paths still close it themselves).
- The browser panel dropped the old in-panel thread list and composer, the
  call transcript viewer, the contact-add row and the Mic/Speaker sliders; the
  backend commands behind them remain for the QML panel and the CLI.
  `tests/panel_js_test.js` (149 checks), `tests/panel_dom_test.mjs` (22
  checks), `tests/panel_test.sh` (89 checks) and the Windows suite's page
  checks were updated for the new panel and host.

## [0.2.7] - 2026-12-15

A Windows maintenance release: the missing-WebView2-runtime path is recorded
and testable, the Windows suite checks the caller ID, and the fake SIP server
no longer dies or duplicates media when a client retransmits.

### Added

- The Windows host records a missing WebView2 runtime in `host.log`
  (`WebView2 runtime not found; the backend was not started`) before exiting 1,
  so the reason is on disk when the window cannot show it.
- The Windows suite checks the caller ID a call and a text present, as the
  Linux suite does: `From` and `P-Asserted-Identity` carry
  `account.caller_id` while registration stays on the extension.
- `windows\smoke-test.ps1` covers the missing-WebView2-runtime path: with
  `VOIPDIALER_TEST_NO_WEBVIEW2=1` the host logs that the runtime is missing to
  `host.log`, starts no backend and exits 1. The modal box is skipped only for
  that hook, so the check runs on a machine that has the runtime.

### Fixed

- `tests/fake_sip_server.py` survives a Windows UDP `ConnectionResetError`
  (WSAECONNRESET 10054) from a client that just exited, which used to kill the
  single-threaded loop and fail every later check in the run, and answers a
  retransmitted INVITE with the cached 200 instead of opening a second media
  stream, which had driven the RTCP `lost` count negative.

## [0.2.5] - 2026-12-14

### Added

- `voipdialer init --from-microsip` imports the SIP account from a local
  `MicroSIP.ini` instead of asking for the server and credentials again: the
  server (with any explicit port), domain, transport, SRTP, dial prefix,
  contacts URL and display name come across. MicroSIP writes that file as
  UTF-16LE and stores the SIP password encrypted, so the file is decoded and
  the password is left blank with a warning to set `[account].password`
  before registering; `import-microsip` is the same command.
- The log names the setting to change the first time a run sees a text
  accepted with `202`, so a PBX that will not route texts points at its
  endpoint's message context instead of only saying the text was accepted.
- The browser panel has Mic and Speaker sliders directly under Call/End, in
  two equal columns that match the buttons above. They are real controls, not
  decoration: `mic <0-100>` and `speaker <0-100>` over the IPC channel scale
  captured PCM before it is encoded and decoded PCM before it reaches the
  speaker (the recording keeps the peer's own level), so a quiet microphone can
  be lifted without touching the system mixer. The level is kept on the
  endpoint, so the next call starts where the sliders are, and the page
  remembers it in the browser.
- Contacts can be saved from the panel: a name and number row above the list
  writes the entry (`contact add <number> [name]`, or `voipdialer contacts add`
  on the CLI) and refreshes the list. Saving a number that is already there
  renames that entry instead of adding a second line.
- The messages tab needs one fewer click: the new-conversation field and its
  button are always visible instead of appearing behind `+ new message`.
- Outbound calls can present a caller ID that is not the extension: `[account]
  caller_id` goes into the `From` URI and a `P-Preferred-Identity` header on
  INVITE and MESSAGE, while authentication and `REGISTER` keep using
  `username`, so a DID behind a PBX extension reaches the far end without the
  registration changing. Empty keeps the old behaviour (`account.number`, then
  `username`). The Setup tab and `dialer.toml.example` carry the key.
- The open conversation can save its number: the messages header has a `save`
  button beside `call` and `ai` that writes the peer to the phone book (the same
  `contact add <number>` the Contacts tab sends), and it stays off once the book
  has a name for that number. The Contacts tab keeps its own row for a name and
  number typed by hand.
- The TCP/TLS suite runs on Windows: `windows/tcp-test.ps1` repeats the
  `tests/tcp_test.sh` cases against the Windows binary (plain and TLS calls,
  the reconnect paths, inbound re-INVITEs, glare and its retry, refused and
  crossed session refreshes, 486/487 and an unanswered re-INVITE), and CI runs
  it after the UDP suite. Opus and SRTP-over-TCP report SKIP there, because a
  Windows Python ships neither library; both stay covered over UDP.

### Fixed

- The messages tab could open a thread with nothing in it. Opening a
  conversation by contact name asked the dialer for the first word only (peer
  `Ada` from `Ada Lovelace`) and never resolved the name, so the messages, which
  are stored under the number, did not match. `thread <peer>` now takes the
  whole argument, resolves a contact name the way `sms` already did, and answers
  with both the text that was typed and the number it resolved to, which the
  page keeps from then on: the header names the person and shows the number that
  was contacted. A conversation also opens from the same number written another
  way (`tel:1001`, `1 0 0 1`), not just the exact string it was stored under.
- A Windows build could put a live SIP account into `dist\VoIPDialer`: when
  that folder had no `dialer.toml`, `build-windows.ps1` copied the checkout's,
  and that file holds the account password. `dist` is what
  `windows\make-installer.ps1` packs into `MagikDialer.exe`, so the password
  would travel to whoever ran the installer. A config with a
  `password = "..."` is now replaced there by the starter
  `windows\dialer.toml` (and the checkout's is only copied when it has no
  password), and the installer stops rather than pack a `dist` config that
  still has one. An installed copy is untouched: `install-windows.ps1` keeps
  the `dialer.toml` already in `%LOCALAPPDATA%\Programs\VoIPDialer`.
- The contacts list sent to the panel stopped at 500 entries, so a larger book
  looked truncated even after a successful sync. A snapshot now carries up to
  5000; the book on disk was never capped.
- Windows sent SIP slower than its transactions could wait: a `sendto` from the
  calling thread waited for the receive loop's `select` to release the socket,
  measured at 8 to 36 seconds under load, so a REGISTER, INVITE or BYE could
  miss its deadline and hanging up could take half a minute. A `send` on the
  TCP/TLS stream collided the same way: session refreshes left the client up to
  22 seconds late and their answers came back as slowly, which is what made the
  TCP refresh test flake. The signalling socket now has one owner there, as
  call audio already did: the calling thread queues its message and the receive
  loop sends it. Linux is unchanged.
- On Windows, a datagram queued just before shutdown could still be freed
  unsent: `Endpoint.deinit` stopped and joined the receive loop, then released
  the signalling queue, so the ACK for a refused INVITE (and a last BYE) could
  be dropped. The loop now drains the queue once more before it exits. The
  Windows suite's `refused` check caught this after the 0.2.2-0.2.4 sync.
- The same drain was missing from the TCP/TLS receive loop, so over those
  transports that ACK was still freed unsent when the caller exited first: on
  the runner `refused call: the refusal was ACKed` failed with no `ACK` in the
  fake server's log at all, while the same check passed here. Every exit path
  out of `rxLoopStream` - a lost connection, a failed reconnect, `deinit`
  clearing `running` - now drains the queue while the stream is still open.
- `util.monoMs` used `std.time.nanoTimestamp`, which reads the system clock on
  Windows, so an NTP correction or a resuming VM could move a deadline and make
  a timeout expire early or late. Timeouts now follow a monotonic clock.
- A large PBX phone book now syncs and loads in linear time. `contacts sync`
  refused any response over 4 MiB and the directory this was tried against is
  41010 entries, 5.3 MB of JSON, so the sync failed outright; the contacts
  fetch now allows 32 MiB. The cache also kept itself free of duplicate
  numbers by scanning every entry already read, which made loading quadratic:
  listing that directory took 12 s in a `ReleaseSafe` build and takes 0.26 s
  now, and its import went from 34 s to 2 s. The first line for a number still
  wins, and the kept entries are unchanged.
- The Windows end-to-end suite covers the 0.2.1 signalling fixes, not only the
  Linux suites: hold is checked through the audio as well as the SIP messages
  (a WAV stands in for the microphone so capture keeps running, the fake server
  counts what the dialer sends and logs how long it had been quiet when the
  resume offer arrived, and the recording is read back to prove the peer sounds
  silent while held and comes back on resume); a session timer is checked to
  refresh a held call with `sendonly` instead of resuming it; a call the server
  refuses (`486`) is checked to be ACKed before the refusal is retransmitted;
  and a refresh answered `491` is checked to be ACKed, retried with a fresh
  CSeq after its wait, to re-arm the timer and to leave the call up. The
  call-waiting scenario also checks that the parked call's in-dialog re-INVITE
  is applied rather than refused.
- The fake server records when it last heard client RTP, and the Windows hold
  check uses that gap (`idle N ms`) because a frame count alone cannot tell a
  paused stream from a paced one.
- `tests/fake_sip_server.py` takes `REFUSAL_T1` (default 0.5 s, RFC 3261's T1)
  for how long a refused INVITE waits before its first retransmission, so a
  suite can show the ACK ends the transaction without racing a loaded
  machine's scheduler.
- The core scenario checks that `ipc`'s `history` rows carry the transcript's
  turn count (`turns: 3` for a labelled transcript, `null` when there is none),
  and `doctor --json` now expects `0.2.5`.

### Changed

- The phone book snapshot carries up to 50,000 entries instead of 5,000, so a
  directory of 40,000-odd numbers reaches the panel whole - the one this was
  measured against holds 41,010. The Contacts tab paints the first 400 rows and
  says how many there are, because 41,010 rows in one page would freeze it.
- `voipdialer gui` opened a browser tab on Windows even though the desktop app
  is its own WebView2 window. It now starts `VoIPDialer.exe` from the folder the
  dialer runs in, stays with the window until it closes, and hands it the
  config the command line resolved (`VOIPDIALER_CONFIG`). A Windows build
  without that window no longer opens a browser tab: `gui` names the missing
  window and exits, and `panel` serves the page without launching a browser,
  because the desktop app is the only GUI there. Off Windows both commands
  behave as before.
- The messages tab keeps its conversation list beside an open thread instead of
  hiding it, and marks the row that is open, so another conversation is one
  click away. Every row names who was contacted: the phone book's name with the
  number that was dialled under it, then the last line and the time. With no
  thread open the pane says `pick a conversation` and its composer is off. The
  column is narrow, so its find box asks for `find messages` and the
  new-conversation field and button each take a full line rather than being
  squeezed to a few characters. A long contact name is cut with an ellipsis so
  the time stays on the row, and the row's tooltip keeps the whole name.
- `windows/integration-test.ps1`'s interactive helper waits for the event a key
  depends on instead of only sleeping. Each step can name a line to wait for in
  the fake server's log (`WaitFile`/`WaitFilePattern`, `TimeoutMs`), so a hold is
  sent after the call is answered and a hangup after the hold was accepted,
  rather than after a fixed delay that a loaded runner can outrun. A step whose
  event never arrives sends its key anyway after the timeout, so a product bug
  still fails a check instead of hanging the suite.
- `.github/workflows/windows.yml` uploads `%TEMP%\voipdialer-integration` as a
  `windows-suite-logs` artifact when the job fails. The step's own output only
  says how many checks failed; the per-scenario logs say why. The job's timeout
  is 30 minutes, since the suite waits on events now rather than racing a fixed
  clock.
- The Windows workflow's `Install ffmpeg` step downloads a static GPL build
  from the BtbN/FFmpeg-Builds GitHub release instead of gyan.dev, retries three
  times, and fails with a clear message if the archive holds no `ffmpeg.exe`.
  gyan.dev is one mirror and answered 503 for a whole job on `fd206d1`, before
  any build step ran.

### Fixed

- `build-windows.ps1` bundled a package-manager shim as ffmpeg: Chocolatey's
  `bin\ffmpeg.exe` resolves `..\lib\ffmpeg\...` relative to itself, so the copy
  in `dist\VoIPDialer` died with "Cannot find file at '..\lib\...'" and video
  silently produced no packets. A candidate is now copied and then asked for
  `-version`; a copy that does not answer is removed, with a note to point
  `%FFMPEG_DIR%` at a real folder, and a stale copy an earlier build made is
  removed the same way. A real ffmpeg (checked against the Chocolatey lib
  folder) is still bundled.
- The Windows `timer` check no longer depends on a prompt start. The server
  answers before the first refresh is due, then fires it 2 s later, so the
  hold has to arrive in that window and last past another 2 s; the delays are
  now 6 s before the hold and 5 s of hold (the Linux suite's 3 s and 3 s were
  tuned for a machine that connects in well under a second). That race failed
  once locally and once on the full run.
- The Windows `hold` check no longer assumes a frame rate. The WAV stand-in is
  paced by the call clock and Windows' timer tick, and how many frames arrive
  before the hold varied from 14 to 690 across runs, so absolute counts made
  the check flaky. What does not vary is the silence the fake server reports at
  the resume offer: the hold is now 4.5 s and the check requires a gap of at
  least 3 s, with the counts only showing the stream ran before and resumed
  after.
- The Windows `refused` check stretched T1 to 2 s (`REFUSAL_T1`): a client
  that is descheduled for more than 500 ms ACKs after the first retransmission,
  which made "the ACK beat the retransmission" measure the machine rather than
  the transaction.
- The Windows `waiting` check sends `a` twice. The server places the second
  call 1.5 s after answering the first, and a slow connect could leave nothing
  waiting when the first `a` arrived; answering nothing is refused harmlessly,
  so the repeat only makes the check independent of start-up time.

### Changed

- `windows\AssemblyInfo.cs` and the shipped `MagikDialer.exe` are 0.2.5, so the
  installer's metadata matches the backend it carries.
- `--help` lists `video <target>`, which the `README.md` command table
  documented but the usage text had left out, and that table gains
  `contacts add`, which it had left out instead. The release tarball names in
  `README.md`, `packaging/PKGBUILD` and `packaging/.SRCINFO` are 0.2.5.

## [0.2.6] - 2026-12-15

One number for calls and texts, even when the account registers as an
extension, a ring you can hear while the call is placed, and a 40,000-entry
phone book that reaches the panel whole.

### Added

- Calls and texts present `account.caller_id` as before, but now carry it as
  `P-Asserted-Identity` (the header a PBX trunk reads) on an initial INVITE
  and MESSAGE, replacing the `P-Preferred-Identity` 0.2.5 sent. The dialog's
  later requests keep the same From: an outbound dialog presents the caller
  ID, one we answered keeps the registered number. Four integration checks
  assert the presented From and the `P-Asserted-Identity`; the unit config
  test covers the fallback.
- The log names the setting to change the first time a run sees a text
  accepted with `202`, so a PBX that will not route texts points at its
  endpoint's message context instead of only saying the text was accepted.
- Outgoing and incoming calls play local tones through the configured output
  device. The far end's `180 Ringing` is a SIP message, not audio, and this PBX
  sends no early media, so an outgoing call used to be silent for the whole
  ring. A dial now gets a 440/480 Hz ringback (`dial.ringback`, on for
  `ringback_on_secs` then silent for `ringback_off_secs`, defaults 2 and 4),
  and an incoming call gets a shorter 1 s on, 2 s off ring (`dial.ringtone`)
  until it is answered or declined. Both run in the endpoint on the same
  `pacat`/WASAPI path as call audio, so the console, the Quickshell panel and
  the browser panel all get them; `audio.playback = false` or a missing output
  device leaves them silent with one warning. The four settings are in
  `dialer.toml.example` and both panels' Setup tabs.
- `packaging/android/check-bundled-config.sh` rejects an Android APK whose
  bundled `assets/dialer.toml` differs from `dialer.toml.example` in any key,
  including a key the example does not have, instead of watching a fixed list
  of settings; formatting, comments and CRLF are ignored. It prints key names
  only, so a password never reaches the log. The `0.2.20` APK fails it on 15
  keys, and `packaging/android/README.md` records what that APK was built with,
  how it is signed, what the Android panel expects, and which Android sources
  this repository does not contain.
  `packaging/android/test-check-bundled-config.sh` checks the gate itself (23
  checks, run in CI): it builds APKs in a temp dir with only `python3` and
  asserts that the example and the same settings reformatted pass, that a
  filled-in config, an unknown key and a changed default fail naming their
  keys, that no configured value appears in the output, and that a file that
  is not a zip is refused instead of being read as an APK with no asset.
- `tests/panel_js_test.js` (156 checks under node; ported to this fork's messages layout and controls) now covers the browser page's
  inline script, which nothing loaded before: it parses, every element id the
  script reaches for exists in the markup, and the escaper covers markup and
  quotes. `renderContacts()` pages a 1000-entry book 200 rows at a time, reports
  how many it left out, shows and hides the button, and still pages search
  results. The inbox renders one row per conversation with its unread badge and
  escapes its peer, an open thread shows bubbles on the right side, a pending
  message, the empty state, the summary and a button busy while one is made,
  and it scrolls to the newest message without moving a reader who is already
  there. The settings form draws one control per field, a password input for a
  secret, the stored choice and the device list, and is only rebuilt when the
  dialer sends a new settings object, so half-typed values survive a poll. The
  calls list draws one row per call with its direction, status, length, talk
  split and turn count, marks the words a search found on the transcript line
  it came from, and labels each transcript button with its call; the transcript
  names the open call's peer and closing it clears both. The lines the dialer
  sends are driven through `handleLine`: a state line is applied, a settings
  line bumps the form's generation, a new phone book restarts its paging, a
  transcript for another call is dropped, a thread reply for another peer is
  ignored, and sync and summary carry their counts, warnings and busy states.
  Composing is pinned by name too: an exact contact name becomes its number, a
  key appends while idle and sends `dtmf` mid-call, and a draft is trimmed,
  queued and cleared. The interaction layer is covered through a stub
  `document` as well: a tab lights its button, hides the other sections and
  asks for what it shows; every control `wire()` attaches has a handler, and
  firing them types, dials, transfers, syncs, pages, searches, opens
  conversations, summarises once, reads a transcript, saves the form and
  probes the microphone; and `poll()` asks for the settings and lists on its
  first reply, carries the last sequence in its URL, applies the state and
  lines in order, re-asks after a `reset`, backs off after a failure, warns on
  the fourth, stops after forty-one and resets after a reply. 156 checks in
  all, run by CI.
- `tests/qml_js_test.js` (184 checks under node) covers the QML panel's script,
  which only a real Quickshell session reached before. It lifts the root item's
  41 functions out of `gui/shell.qml` and runs them against a stub `proc`, a
  stub `Qt` and a set of root properties, so the commands and the lines the panel exchanges
  with the dialer are checked without a display: escaping and `markWords`,
  `clock`/`fmtTime`/`fmtDay`/`fmtDuration`, the settings map read, toggled,
  cycled and sent, the dial pad (a digit while idle, a `dtmf` tone mid-call),
  hangup, swap and a trimmed transfer, the tabs and the three refresh commands,
  composing a number from a contact name, a queued and cleared draft, a
  transcript opened and closed, the microphone probe and quit guards, the
  position clamp and a saved spot read once, and every `state`, `settings`,
  `contacts`, `threads`, `history`, `transcript`, `probe`, `thread`, `sync`,
  `summary` and `event` line `handleLine` accepts. The restart decision that
  sat in `Process.onRunningChanged`, where only a live session could reach it,
  is now `dialerStarted()` and `dialerStopped()` and is checked as well: the
  lists are refreshed on start, the health timer follows the process, and a
  stop reboots the dialer unless the panel is quitting, does it silently after
  a save without spending the budget, and gives up after five tries in a row.
  Deliberate breakages, among them dropping the waiting-call banner,
  unclamping the right edge, the budget's limit and the handler's call to
  `dialerStopped()`, each make it fail. The items, layout and timers still
  need `gui_smoke.sh` and a display, which passed 11 of 11 after the refactor.
- `tests/panel_browser_test.js` (24 checks) is the first check that draws the
  browser panel and drives it: it serves the page from the built binary and
  loads it in real headless Chromium over `--remote-debugging-pipe` (node only,
  no npm package and no debugging port), then requires the header, the
  `not registered` state, twelve dial-pad keys, every tab to switch and hide
  the other panes, the setup form to match the running config, no sideways
  overflow at 320, 390 and 412 px, and the card to be full-bleed at 390 px but
  capped at 400 px in a wide window, saving a screenshot per tab. It then
  places a real call against `tests/fake_sip_server.py`: the pad types `1002`,
  a click on Call reaches the server, the page shows the call active with its
  clock and the in-call buttons, Mute flags it, and End returns the page to
  idle after the BYE. It skips without a Chromium build, and the call alone
  without `python3`. Ten deliberate breakages, among them a 300 px card, a
  removed pad key, a Call that sends the wrong number and an End that sends
  nothing, each make it fail.
- `tests/gui_smoke.sh` (now 20 checks) places a real call from the QML panel
  against `tests/fake_sip_server.py`: the test reads the pad keys and the
  Call/End button from the panel's own layout report, clicks `1 0 0 2` and
  Call, asserts the server logged the INVITE to `1002` and answered it and
  that the panel reports its state `active`, then clicks the same button (now
  `end call`, shifted down by the in-call rows) and waits for the BYE and the
  panel back at `idle`. Dropping the pad's keystrokes or making Call dial
  instead of hang up each make it fail.
- `tests/installed_panel_test.sh` (11 checks) launches the installed panel —
  the one whose `shell.qml` sits under `~/.local/share/voipdialer/gui` — the
  way a desktop session does, and checks that `qs -c voipdialer` loads that
  named config, spawns the binary path `install.sh` baked into it as the dialer
  child, reports its first layout on the Dial tab, replaces a killed dialer
  with a different process, and leaves no child behind at exit. It runs against
  a scratch `XDG_CONFIG_HOME` and a loopback config with `register = false`, so
  it cannot reach a real PBX, and it skips without `qs`, a Wayland display or
  an install.
- The panel now receives a phone book of 40000 entries where it used to stop
  at 1 MiB of a single protocol line, which truncated the `contacts` JSON and
  silently dropped entries: the 40001-entry panel test got 24643 back until
  `max_ipc_line` was raised to 16 MiB. A unit test pushes a 40000-entry line
  through the dialer-to-panel pipe and asserts the last entry arrives.

### Changed

- The Windows desktop app handles a missing WebView2 runtime: `VoIPDialer.exe`
  checks for it before starting the backend, shows a message naming the
  runtime and Microsoft's download address, starts no backend and exits 1
  instead of falling back to a browser. A backend that fails to start is
  stopped before exiting 1 too, and the Chromium panel test now asserts this
  fork panel's title (`VoIP Dialer`) and `#account`/`#domain` header.
- The phone book handed to the panels holds up to 40000 entries instead of
  5000. The PBX directory this is sized against holds 41010 entries, so a
  cap at 5000 still cut it off; the panel suite loads 40001 and asserts the
  page receives exactly 40000.
- The browser panel draws the first 200 matching contacts, says how many it
  left out and offers a `show more contacts` button for the next 200, instead
  of one DOM row per entry: 40000 rows would stall the page on every poll.

## [0.2.4] - 2026-12-09

A patch so a text that never arrived stops looking like one that did.

### Fixed

- A text the server only accepted is no longer reported as delivered. `202
  Accepted` means the server took the request and says nothing about the text
  reaching anyone, and a PBX answers it even for a text it drops; the dialer
  logged "message delivered to <peer>" for that, so a sent-but-never-received
  text looked like a success. A `202` now reads "accepted by the server (202,
  not a delivery receipt)" and only `200 OK` still says delivered.
- The panel says which of the two it got. `message_sent` now carries
  `delivered`, and both frontends read it: a `200` still shows `sent to
  <peer>`, while a `202` shows `accepted for <peer> - the server did not
  confirm delivery`. The panel suite answers a text with `202` from a new fake
  server flag and checks the difference reaches the page's event stream.

## [0.2.3] - 2026-12-08

A patch so the panel answers the Call button, while the call is going out and
when it should be given up.

### Fixed

- The panel shows a call while it is being placed. `placeCall()` waits for the
  final response in the dialer's own thread, and the state it sets there was
  only written once the call was up or dead, so for the whole ring - 45 s on a
  dial that is not answered quickly - pressing Call looked like nothing had
  happened. The dialer now publishes a `dialing` state carrying the number
  before that wait starts, and forces the real state out afterwards so a call
  that fails clears the line again. Both panels already drew that state as
  `calling <number>` and the Quickshell button already turned into `end call`,
  so no frontend changed; the panel suite now checks the line arrives, with
  the peer, before the call connects.
- A call that is still ringing can now be called off. While the INVITE is out
  the dialer is parked in its transaction, so the hang-up sat in the command
  queue until the call resolved: on a number nobody answers that is 45 s, and
  the only way out was to wait. The input thread now raises a flag the INVITE
  transaction polls, which sends `CANCEL` and leaves the call, so `end call`
  in either panel cancels at once. A re-INVITE is never cancelled this way,
  because those are sent while the call is up. The panel suite rings a call
  the fake PBX deliberately leaves unanswered, cancels it, and checks the
  `487` that ends the transaction.

## [0.2.2] - 2026-12-08

A patch so a real PBX phone book loads instead of failing outright.

## [0.2.1] - 2026-12-08

A patch with one signalling fix and the test coverage that came with it.

### Added

- Hold now has audio coverage, not just signalling: the integration suite holds
  a call against the fake server with a real outgoing stream, and checks both
  that no RTP leaves while held (a few frames in flight at most, and the
  stream returns on resume) and that the peer's incoming tone is written to
  the recording as silence for the length of the hold. The fake server only
  counts the client's RTP when `COUNT_CLIENT_RTP=1` is set, so the other cases
  are unchanged.
- A held call is also covered across a session-timer refresh: the fake server
  answers `SESSION_TIMER=<secs>` (and echoes it on every in-dialog re-INVITE),
  and the suite checks that the refresh runs before the hold, repeats
  `sendonly` while held instead of resuming the audio, and never lets the
  timer expire the call.
- A session refresh that crosses a far-end re-INVITE is covered over TCP: the
  fake server withholds the refresh (`REFRESH_GLARE=1`) and sends its own
  `sendonly` offer, so the caller has to refuse that offer `491` and say its
  own is pending, then accept the far end's retry once the refresh completes.
  The timer keeps refreshing the now-held call over the same connection.
- A session refresh the far end refuses with `491` is covered over TCP: the
  fake server answers the first `sendrecv` refresh with `491`
  (`REFRESH_491=1`), and the suite checks the client names the glare, retries
  with a fresh CSeq after its wait, re-arms the timer from the `200`, and
  keeps the call up and unheld with no expiry.
- Refusals are covered end to end over TCP: the fake server now records the
  CSeq it refused and logs the ACK that answers it, so the suite checks the
  ACK for a refused call (`REJECT_CALL=486`), a `487`, and both `491`s of a
  refresh. Glare that never clears (`REFRESH_491=99`) is covered too: the
  retry is refused as well, and the client reports the second collision and
  backs off for a minute instead of hanging up.
- The ACK is covered over UDP too, where it matters most: the fake UDP server
  can refuse a call (`REJECT_CALL=486`) and retransmits that refusal every
  500 ms until the ACK ends the transaction, so the suite checks that the ACK
  arrives before the first retransmission. A refused refresh (`REFRESH_491=1`)
  is checked the same way, and its retry with a fresh CSeq shows the glare
  path over UDP.

### Fixed

- An INVITE refused with a non-2xx final response is now ACKed inside its own
  transaction, the way RFC 3261 17.1.1.3 requires: a busy (`486`), cancelled
  (`487`), refused (`488`) or colliding (`491`) answer, and the `401`/`407`
  challenge that starts an authenticated call. The ACK reuses the INVITE's
  Via branch and CSeq, as the transaction requires, and takes only the To tag
  from the response. Without it a UDP far end kept retransmitting the refusal
  until its timer F fired, and a call that was turned down never finished its
  transaction.

## [0.2.0] - 2026-12-08

Everything below landed since `0.1.1`: local transcription with no API key,
stereo recordings that say who spoke, searchable messages and call history, a
redial key, and a call that survives a dropped signalling connection.

### Added

- `MagikDialer.exe` ships in the repository as a single-file installer of the
  Windows app: copy it to another machine and run it. It installs per user into
  `%LOCALAPPDATA%\Programs\VoIPDialer`, keeps an existing `dialer.toml`, adds
  the Start Menu and Apps entries, and starts the app; `-Uninstall` removes it
  and keeps the config, `-NoLaunch` installs quietly, `-Desktop` also adds a
  desktop shortcut, and `-Dir <folder>` installs outside
  `%LOCALAPPDATA%\Programs\VoIPDialer` (an upgrade reuses the folder the Apps
  entry records). `windows\make-installer.ps1`
  rebuilds it from `dist\VoIPDialer`, leaving the ~220 MB of ffmpeg tools out
  unless `-WithFfmpeg` asks for them.
- Video works on a machine that never installed ffmpeg: the installer offers to
  download `ffmpeg.exe` and `ffplay.exe` into the install folder, `-WithFfmpeg`
  downloads them without asking, and `-NoFfmpeg` never does. The two tools are
  about 213 MB together, over GitHub's 100 MB limit for one file, so they cannot
  be embedded in the installer the repository ships; the download puts them
  beside the dialer, where the dialer looks before `PATH`.
- The app can fetch them itself: with video enabled and ffmpeg missing, the
  panel's notice line offers a `get video` button (`ipc`'s `video-tools`) that
  downloads the same build into the app folder on a background thread, says
  when video is ready, and can be pressed again after a failure.
  `VOIPDIALER_FFMPEG_URL` overrides the source here too, and the Windows suite
  checks the button with a stand-in zip. While it runs the notice counts the
  seconds, because a line that never changes reads as a hang, and it draws the
  percentage once the download reports its bytes (`45% - 12s so far`, or the
  clock alone when the server announces no size): any other message takes the
  line over, and the result replaces the count.
- The Windows suite installs `MagikDialer.exe` into a temp folder with a
  stand-in ffmpeg download, checks the folder and the Apps entry, and
  uninstalls it again; the check is skipped on a machine that already has the
  app installed, where the installer would refuse a second folder.
  `-Installer <exe>` points the scenario at a freshly built copy, which is what
  the Windows CI job runs instead of keeping its own copy of the round trip.
- The Windows suite can record a two-sided call on a machine with no sound
  card: with `VOIPDIALER_CAPTURE_WAV` set, the capture side reads a 16-bit mono
  WAV at the call's rate in place of a device, so the left channel holds real
  audio. The `ai.split_turns` scenario uses it and checks the interleaved
  transcript and `calls`' `turns: 3`, which a runner without an audio endpoint
  could not reach before.
- Video works without a system-wide ffmpeg: `build-windows.ps1` copies
  `ffmpeg.exe` and `ffplay.exe` from `PATH` or `%FFMPEG_DIR%` next to the
  backend, and the dialer runs a copy beside itself before it falls back to
  `PATH` (`doctor` reports the same file). `build-windows.ps1 -NoFfmpeg`
  skips that copy, and removes one an earlier build left, when the artifact
  should stay small; video then needs ffmpeg on `PATH`.
- The video receive path has a test: one hands ffplay a real H.264 stream (on
  SDL's dummy video driver, so no window opens) and expects a clean exit. It
  skips where ffmpeg and ffplay are not installed; the Windows CI job now runs
  `zig build test`, so it exercises that check with the ffmpeg it installs.
- The video receive path is checked against a peer, not only by its own test:
  `tests/fake_sip_server.py` streams a real H.264 file (`VIDEO_SEND=<file>`)
  at the video port the dialer offers, and the Windows suite runs a video call
  that must log `video received (N NAL units)` after stripping the RTP and
  decoding through ffplay on SDL's dummy driver. Every call that receives
  video logs that count, so a one-way stream is visible.
- The Windows suite uses the ffmpeg that `build-windows.ps1` bundles: it puts
  `dist\VoIPDialer` on `PATH` for the run, so the video checks run on a machine
  where ffmpeg was never installed system-wide.
- Video that cannot run says why: the panel shows `video is enabled but ffmpeg
  was not found - install it, or copy it beside the dialer; calls still
  connect without video` on its notice line at startup, and an encoder that
  cannot start names ffmpeg instead of `video send disabled: FileNotFound`.
  The Windows suite starts the panel with no ffmpeg reachable and reads the
  notice from both the page it serves and its poll output.
- `voipdialer daemon` stops gracefully on Windows: Ctrl+C, Ctrl+Break or a
  closing console take the `SIGTERM` path, so the call is hung up, the
  registration dropped, `daemon: stopped` logged and the exit code is 0.
- The Windows end-to-end suite exercises that stop with `CTRL_BREAK_EVENT`
  (`windows/daemon-stop.py`), and checks that `register` exits 1 with only the
  busy-port sentence.
- `ai.transcribe_cmd` for local, offline transcription: the command is run with
  `{wav}` replaced by the recording path and `{lang}` by `ai.language` (a
  command with no `{wav}` gets the path appended), and its stdout is stored as
  the call's transcript. No API key and no upload are involved, so
  `whisper-cli -m ggml-base.en.bin -f {wav} -l {lang}` is enough for
  transcripts; summaries still need the OpenAI-compatible endpoint.
- `ai.split_turns` (default `false`): cut each side of a recording at its own
  silences and transcribe every utterance, so the `Me:`/`Peer:` lines
  alternate the way the call did instead of printing one block per side. Each
  turn is one transcriber run (about a second with a local model), so it is
  opt-in; a recording with more than 60 turns is left to the block transcript.
- `ai.transcribe_timeout_secs` (default 900, `0` waits forever): a local
  transcriber that runs longer is sent `SIGTERM`, then `SIGKILL` a second
  later, and the call keeps no transcript. `doctor` shows the limit.
- `doctor --transcribe` times one run of `ai.transcribe_cmd` on a one-second
  scratch WAV and reports the rate, with a per-call estimate when
  `ai.split_turns` is on - one run per turn is what that setting costs. The AI
  section of any `doctor` run also says whether turn splitting is on. Plain
  `doctor` never runs the command, and a remote endpoint is never called.
- `voipdialer redial`, and `redial` / `r` in the interactive shell: call the
  peer of the most recent call record, incoming or missed included, the way a
  desk phone's redial key works. With no history it says so and exits 1.
- Call transcripts close with `Talk time: Me 12s, Peer 9s`, measured from the
  20 ms blocks above the speech floor on each channel, so a summary can weigh
  who dominated the call; the side that clearly spoke first is printed first
  (the far end on an answered call). A one-sided call keeps its short
  unlabelled text.
- `doctor` prints the capture and playback devices in an `audio` section and
  flags a `capture_device` that is a `.monitor` source, since those record what
  the machine plays rather than the microphone and make every transcript say
  `Me`. It also checks the configured names against `pactl list sources|sinks`
  and fails the run on a name the sound server does not have, which otherwise
  leaves a call with no microphone, and `doctor --capture` records one second
  from the configured source and reports its level (rms/peak, no audio, a
  silent second, or clipping). Plain `doctor` still never opens the microphone.
- `voipdialer inbox --find <words>` searches the message text: it prints the
  messages holding every word, newest first, above `N of M messages match
  '<words>'`, and leaves unread counts alone. `ipc` takes the same words on
  `threads`, which both panels send from a find box above the conversation
  list; a filtered row then shows the message that matched rather than the
  thread's newest line.
- `voipdialer calls <words>` searches the history: every word has to appear in
  the peer, the status, the summary or the stored transcript, and the listing
  says `N of M calls match '<words>'` before the table. Both panels put a find
  box above the call list and send `history <n> <words>`, so a word that was
  said at last finds its call; the transcript is filtered in the dialer and
  still only leaves it when a row is opened.
- A filtered call row shows `match: <line>`, read out of the summary or the
  stored transcript, so the listing says why the call is there; `history`
  carries it as `match` (`null` when no single line holds a word) and both
  panels draw it under the row with the searched-for words marked in it.
- `voipdialer calls` prints `talk time: Me 12s, Peer 9s` under a call once it
  has a transcript, read back from the stored text rather than kept a second
  time in the call record, and `turns: N` under a labelled one: the number of
  turns the transcript was cut into, which is the number of transcriber runs
  it cost (one per utterance with `ai.split_turns`, one per side without it).
  The `history` snapshot carries the same count as `turns` (`null` when the
  call has no transcript), so a panel can show it without reading the text.
  `voipdialer summarize` logs the same count after transcribing.
- The GUI call list (`gui/shell.qml` and `gui/panel.html`) shows that talk
  time under each call that has a transcript, from the same `talk` field the
  `history` snapshot now carries.
- The Setup tab has a `test microphone` button in both GUIs: it runs the
  `doctor --capture` one-second probe through a new `probe` command on the
  control channel and prints the level, the silence nudge, the missing device
  or the clipping warning under the button. Nothing opens the microphone
  unasked — the dialer records only because the button was pressed.
- `voipdialer transcript <id|last>` prints the transcript stored for a call
  without running a transcriber, and `transcript <id|last>` on the `ipc`
  channel answers `{type, id, peer, text}` for the GUI (`text` is null when the
  call has none). Each `history` item now carries the call's `id`, which the
  Calls tab of both GUIs sends back to fold the stored text out under the row.
- A call that is up now survives a dropped TCP/TLS signalling connection:
  the RTP socket and session are untouched, re-registration runs on the new
  connection, and the dialog is re-anchored there with an in-dialog re-INVITE.
  The transport suite drops a call's connection mid-call and checks that media
  keeps arriving and that the BYE travels on the new connection. A server that
  ended the dialog at its side rejects the re-INVITE, which is logged without
  ending the call.
- An in-dialog re-INVITE from the far end is now applied to the call it
  addresses instead of being refused with `488 Not Acceptable`: the offer's
  media address is taken, `sendonly`/`inactive` marks the call held (and shows
  as `held: yes` in `status`), `sendrecv` resumes it, an echoed
  `Session-Expires` re-arms the timer, and the Contact header becomes the
  dialog's new target. Either the active call or the one parked behind it can
  be addressed; only a re-offer that drops the codec the call settled on is
  still refused. If both sides re-INVITE at once, the far end's offer is
  answered `491 Request Pending` and ours is retried after a random 2-4 s
  wait with a new CSeq, as RFC 3261 asks. The fake servers hold the caller mid-call, and the transport
  and integration suites check the 200, the ACK, the parked call and that the
  call stays up.
- A re-INVITE that ends without `200` now says why: `408` or a transaction
  timeout and `487` report that the call was left as it was, `481` reports
  that the dialog is gone, and a retry that stays `491` reports that the far
  end never gave way instead of one generic rejection line.
- A re-INVITE the far end never answers is covered too: the transport suite
  drops the signalling connection and has the fake server swallow the
  re-anchor re-INVITE, so the client has to run into its own timeout, say the
  call was left as it was, and keep the call up.
- Typing into the GUI's new-conversation field is covered by the smoke test:
  the typed number has to replace the placeholder before Escape collapses the
  row.
- Both GUI call lists show `N turns` under the talk line, from the `history`
  snapshot's `turns` field.
- `packaging/.SRCINFO`, generated from `packaging/PKGBUILD` with
  `makepkg --printsrcinfo`, so publishing `voipdialer-bin` to the AUR is a copy
  of two files.
- Windows: the desktop app and the `daemon` transcribe calls with
  `ai.transcribe_cmd` and keep recordings stereo (microphone left, peer right)
  like the Linux build. `windows\integration-test.ps1` checks the stored
  transcript, the channel split and that the scratch copies are removed.
- `install-windows.ps1` installs the app for the current user: it builds, then
  mirrors `dist\VoIPDialer` into `%LOCALAPPDATA%\Programs\VoIPDialer`, keeps the
  installed `dialer.toml` across upgrades, adds a Start Menu entry (and a
  desktop one with `-DesktopShortcut`) plus an entry in Settings > Apps, and
  removes the app, shortcuts and Apps entry with `-Uninstall`, keeping the
  installed `dialer.toml` so a later install starts from your server settings.
- The panel's `test microphone` button and `doctor --capture` work on Windows:
  the one-second probe records through WASAPI (`src/win_audio.zig`) instead of
  reporting that it needs `parec`. It opens the default device, so
  `audio.capture_device` is ignored there as it is for calls, and the answer
  names it that way. The Windows suite has a `probe` scenario that sends the
  button's command through `ipc`, runs `doctor --capture`, and fails if either
  answer still mentions `parec`.

### Changed

- Windows picks audio devices by name: `audio.capture_device` and
  `audio.playback_device` are matched case-insensitively against the device
  friendly names Windows shows in Settings, so a microphone or speaker other
  than the default can be used. An empty name keeps the system default, and a
  name that matches nothing falls back to it with a warning instead of leaving
  a call without audio. `doctor` checks the names against the endpoints
  Windows lists and prints that list when one does not match, and `audio-test`
  names the devices it opens.
- Call recordings are now stereo: the microphone on the left, the far end on
  the right. Transcriptions are made per side and say who spoke (`Me: ...`,
  `Peer: ...`) when both sides had audio; a one-sided call keeps an unlabelled
  transcript, and older mono recordings are still transcribed in one piece.
  The single mono mix is gone, so `audio.record` files played back are the same
  call heard with the two sides on separate channels.
- The `inbox` conversation list and the panel's `threads` command build their
  rows in one pass over the message store (and copy one body per thread)
  instead of rescanning the whole list once per conversation. On a
  200-conversation, 200-message store `voipdialer inbox` went from about 1.42 s
  to 0.78 s (Debug build, five runs each); the JSON shape is unchanged.
- `inbox` rows and the thread header show the cached contact's name next to the
  number (`Ada Lovelace <1001>`); the lookup compares digits only, so numbers
  stored as `+1 (555) 010-0199` match `+15550100199`.
- The shared-allocator fix no longer rests on the stress suite alone: a unit
  test holds the heap's lock and checks that an allocation from another thread
  waits for it, which a heap wired to the bare arena fails every time.
- A refused registration says why instead of stopping at `registration
  failed`: the dialer keeps the reason (`the server rejected it (403
  Forbidden)`, `no answer from the server`, `the server kept asking for
  authentication - check account.username and account.password`) and the
  browser panel, the QML panel, `register` and the `daemon` all print it, also
  when the refusal happens at startup or right after a settings save. Before,
  the reason went to stderr only, which the Windows app never shows.

### Fixed

- `status` now prints `held: yes` for a call the far end put on hold; the flag
  was in the status snapshot but the text output only showed the parked call.
- The interactive shell and `ipc` printed `socket_error` after freeing it, so
  a dropped signalling connection showed mojibake instead of the reason; the
  message is now printed before its event is destroyed. The shell's incoming-SMS
  line had the same ordering bug.
- Windows sent call audio at half speed: Winsock gives a socket one lock, and the
  receive loop's `select` on it made every `sendto` from the capture thread wait
  20 to 45 ms for a 20 ms frame. The capture thread now leaves its packet in the
  session and the receive loop, which owns the socket, sends it on each pass, so
  a call puts its audio out in real time.
- Hanging up a call that received video panicked on Windows: the decoder
  closed ffplay's stdin and the child's cleanup closed the same pipe again.
  A video call now ends cleanly.
- A video call could lose its RTCP reports, and log `RTCP disabled, cannot
  bind port`, when the ephemeral RTP port chosen for video landed on the audio
  port + 1. RTCP is bound before the video socket now.
- `voipdialer ipc` threw away queued commands when its stdin closed. Its
  reader thread drains the pipe at once, so a piped script is already at EOF
  by the time the first command runs, and the loop stopped at the first check
  instead of running what the reader had queued: `printf 'history\ntranscript
  last\n' | voipdialer ipc` printed only the history. EOF now ends the loop
  once the queue is empty.
- `voipdialer ipc` wrote nothing until it had registered, and a server that
  never answers takes the 8 s transaction timeout, so the panel was a blank
  window for that long with the calls, messages and transcripts already in the
  store unreadable behind it. `ready` and the first state line now come out as
  the channel opens, the panel's opening commands are answered first, and the
  registration attempt runs on the first pass with nothing queued - 0.00 s to
  the first line against a silent server, 0.05 s to `"registered":true`
  against one that answers.
- A local transcription ran inside `endCall`, so a model that took minutes
  froze the dialer for that long: the `daemon` declined callers and stopped
  reading its control channel. It now runs on its own thread (bounded by
  `ai.transcribe_timeout_secs`), and `call`, `gui` and `daemon` wait for it
  only when they exit, so the transcript is still stored first.
- A recording whose two channels carry the same audio — a monitor or loopback
  capture device, or an open speaker the microphone also hears — was
  transcribed and labelled `Me`/`Peer` as if the sides were different voices.
  The split now also correlates the channels (in `audio.splitStereo`, on one
  frame in 64), and when both sides were audible and identical the dialer logs
  `both sides of … carry the same audio: check audio.capture_device …` before
  storing the transcript.
- A transcriber that writes timed output beside its input (`whisper-cli -oj`)
  left a `<copy>.json` next to each of the two scratch copies, and so in the
  recordings directory after the copies were deleted. The sidecar is now
  deleted with the copy it belongs to.
- `voipdialer summarize` required an API key even when a local transcriber was
  configured, and an empty transcript was still sent to the chat endpoint. The
  transcript is now stored and printed on its own, and a silent recording says
  so instead of summarizing nothing.
- `doctor` reported `ai.enabled is true but ai.api_key is empty` as a failure
  with `ai.transcribe_cmd` set, although that needs no key. It now reports the
  local command and only notes that summaries are skipped.
- `voipdialer inbox <peer>` marked every incoming message read, so reading one
  conversation cleared the unread count of all the others in `inbox` and on the
  panel's badge. It now marks only the thread that was shown.
- `voipdialer daemon` on a pinned `server.local_port` that another instance
  holds failed with `cannot bind SIP port …: AddressInUse` followed by
  `fatal: AddressInUse`. The bind now prints the sentence the frontends print
  (`… already in use - another voipdialer is probably running; stop it, or set
  server.local_port = 0 in <config>`) and the daemon exits 1 on it. Every
  command that binds the port - `daemon`, `register`, `call`, `sms`, `shell`
  and `ipc` - now exits 1 with just that sentence, instead of a generic line
  after it.
- `build-windows.ps1` stopped with `Cannot overwrite the item ...\ffmpeg.exe
  with itself` when `PATH` or `%FFMPEG_DIR%` already named the app folder (what
  an earlier build leaves behind). The copy is skipped when the source is the
  target.
- `windows/smoke-test.ps1` could report `the backend starts` and `the panel
  listens on loopback` as failures on a cold machine: it looked for the process
  and its listener the moment the window title appeared, while the host starts
  the backend in parallel. It waits for both now.
- `voipdialer gui` started quickshell on a pinned `server.local_port` that
  another instance already held, so the panel appeared with a dialer that had
  died of `AddressInUse`. It now names the busy port and exits 1 before
  spawning anything, the same way `voipdialer panel` does.

## [0.1.1] - 2026-12-06

`0.1.0` shipped the abort below; this tag ships the fix, so use it instead
of `v0.1.0`.

### Fixed

- The dialer could abort with `@memcpy arguments alias` or `incorrect alignment`
  because every thread allocated through one `ArenaAllocator`, which keeps its
  bump pointer without a lock, so two threads could be handed the same bytes.
  The arena is now shared behind a mutex. This is what made the panel suite
  fail intermittently.
- `voipdialer panel`, and therefore the `gui` fallback, on a pinned
  `server.local_port` that another instance already holds printed its URL and
  opened a browser tab before the dialer died of `AddressInUse`. It now names
  the busy port, points at `server.local_port = 0`, and exits 1 without
  starting anything.

## [0.1.0] - 2026-12-06

The first tag; `voipdialer version` reports `0.1.0`. Everything below is in it.

### Added

- Dialer: outbound and inbound calls, hold/resume, mute, DTMF (RFC 4733),
  recording on and off mid-call, automatic re-registration, NAT keepalives, and
  dialling rules (`dial.prefix`, `dial.strip`, `dial.area_code`).
- Call waiting: a second caller rings while a call is up, answering holds the
  first call (`a=sendonly`), and `swap` or hanging up resumes it. A third caller
  gets `486 Busy Here`, and a cancelled invitation is answered `487`.
- Blind transfer: `REFER` with `Refer-Sub: false` (RFC 4488) and `Referred-By`;
  the call ends once the server accepts, and a 4xx/6xx response is reported as
  rejected rather than silently ignored.
- Session timers (RFC 4028): every INVITE offers `Session-Expires` with
  `refresher=uac`, a `422` is retried with the server's `Min-SE`, the refresh is
  an in-dialog re-INVITE at half the interval, and a call the far end fails to
  refresh is ended. Reliable provisional responses are acknowledged with PRACK
  (RFC 3262).
- Audio: PCMU, PCMA, G.722 (spandsp) and Opus (libopus), 20 ms packetisation, a
  jitter buffer with reordering and loss tolerance, symmetric RTP latching, and
  call recording to WAV.
- RTCP sender/receiver reports every 5 s (RFC 3550), wrapped in SRTCP on an
  encrypted call, with `s` in a call showing loss, jitter and round trip time.
- Encrypted audio: opt-in SDES-SRTP (`AES_CM_128_HMAC_SHA1_80`) with replay
  protection in both directions.
- Signalling transports: SIP over UDP, TCP or TLS with RFC 3261 framing on one
  persistent connection, reconnected automatically with a fresh REGISTER after a
  drop, plus an optional outbound proxy.
- SIP text messages with local storage, per-peer threads and unread counts.
- AI call summaries: each recording is transcribed and summarised through any
  OpenAI-compatible endpoint, attached to the call record.
- Contacts: phone book sync from JSON, HTML or CSV into a local cache, used for
  `call`, `video` and `sms` by name.
- Quickshell panel (Wayland) and a browser panel that needs nothing but a
  browser, both driven through `voipdialer ipc`; `gui` falls back to the browser
  panel when Quickshell is missing, and the browser panel is the GUI on Windows.
- Experimental H.264 video over RTP (RFC 6184 single NAL and FU-A), off by
  default.
- Windows: WASAPI audio backend, the `%APPDATA%` config fallback, and a
  compile-only cross-build (`zig build check-windows`).
- `voipdialer daemon` — headless: stays registered, answers incoming calls
  (`dial.auto_answer`, one call at a time, `486` for a second caller) or
  declines them after `dial.ring_timeout_secs` (`480`), stores texts, and
  hangs up and unregisters on `SIGTERM`/`SIGINT`; with
  `packaging/voipdialer.service` as a systemd user unit for autostart.
- AUR packaging: `packaging/PKGBUILD` installs the released Linux tarball as
  `voipdialer-bin` (x86_64 and aarch64) — binary, GUI, desktop entries, icon,
  docs, license and the systemd user unit — with no build toolchain.
- Release tarballs: `packaging/make-dist.sh` builds ReleaseSafe binaries for
  `x86_64-linux-gnu`, `aarch64-linux-gnu`, `x86_64-windows-gnu` and
  `aarch64-macos` and packs one tarball each (binary, GUI, config template,
  docs, launcher entries, and the systemd user unit on Linux) plus
  `SHA256SUMS`; `.github/workflows/release.yml` publishes them for a `v*` tag
  after checking the tag against `src/cli.zig` and running the formatter and
  unit tests.
- `doctor --json` — the same checks as one JSON object on stdout (sections,
  `ok`/`missing`/`failed` verdicts, and exit status 1 when one failed) for
  scripts and bug reports — and `--log-level debug|info|warn|error` (default
  `info`; `-v` means `debug`) for quiet long-running installs.

### Security

- The browser panel serves its page under an unguessable per-launch
  `/<token>/` path and only answers requests whose `Host` is its own loopback
  address and whose `Origin`/`Sec-Fetch-Site` say they came from the page it
  opened. Another local process that finds the port, a hostile page posting
  cross-site, and a rebinding domain are all refused.

### Changed

- The frontend is no longer Quickshell-only: `voipdialer panel` serves the same
  UI on loopback and opens the default browser, so the GUI works on any platform.

### Known gaps

These are documented as limitations, not bugs: one active and one held call (no
conferencing), a far-end re-INVITE answered `488`, no `NOTIFY` progress after a
`REFER`, no DNS SRV/NAPTR, no ICE/STUN/TURN, SDES-only SRTP with unencrypted
video, a mono Opus decoder, and nothing verified on real Windows yet.
