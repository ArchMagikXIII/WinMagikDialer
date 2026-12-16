# voipdialer

[![CI](https://github.com/ArchMagikXIII/WinMagikDialer/actions/workflows/ci.yml/badge.svg)](https://github.com/ArchMagikXIII/WinMagikDialer/actions/workflows/ci.yml)
[![Windows app](https://github.com/ArchMagikXIII/WinMagikDialer/actions/workflows/windows.yml/badge.svg)](https://github.com/ArchMagikXIII/WinMagikDialer/actions/workflows/windows.yml)

A small SIP softphone in Zig: dial, talk, text, record, and get AI call
summaries. It talks plain SIP over UDP with G.711 audio, which means it works
with any standard PBX or SIP trunk that accepts a username/password — Asterisk
and FreePBX, 3CX, Kamailio, Twilio/Telnyx SIP trunks, or a hosted SIP panel.

One static binary, no third-party Zig packages. Audio capture/playback is
delegated to `parec`/`pacat` (PipeWire or PulseAudio), video to `ffmpeg`/
`ffplay`, and call transcription/summaries to any OpenAI-compatible HTTP API.

**Windows:** `.\build-windows.ps1` builds the desktop app into
`dist\VoIPDialer\VoIPDialer.exe`; see
[Windows and other targets](#windows-and-other-targets).

```
$ voipdialer call 5551234
$ voipdialer call sip:support@pbx.example.com --video
$ voipdialer sms 5551234 "running five minutes late"
$ voipdialer calls
```

## Features

- **Dialer** — outbound and inbound calls, hold/resume (re-INVITE with
  `a=sendonly`), blind transfer (`REFER` with `Refer-Sub: false`, ending the
  call once the server accepts), digest authentication (MD5, `qop=auth`),
  retransmission, CANCEL, in-dialog BYE, RFC 4733 DTMF, mute, recording
  on/off mid-call, automatic re-registration and NAT keepalives.
- **Calls in both directions** — answer/decline prompts, call waiting (a
  second caller rings while a call is up: answering puts the first call on
  hold behind it and `swap` or hanging up brings it back), `486 Busy Here`
  when both lines are taken, and 487 handling for cancelled invitations. An
  in-dialog re-INVITE from the far end (hold, resume, a new media address) is
  applied to the call it addresses, active or parked, and answered with SDP.
  When both sides re-INVITE at once, the far end's offer is answered
  `491 Request Pending` and ours is retried after a random wait.
- **Local call tones** — an outgoing call plays a configurable ringback
  (`dial.ringback`, cadence `ringback_on_secs`/`ringback_off_secs`) and an
  incoming call a shorter ring tone (`dial.ringtone`). `180 Ringing` carries no
  audio and a PBX often sends no early media, so without these the line is
  silent until someone answers. Both use the configured output device.
- **Session timers (RFC 4028)** — every INVITE offers `Session-Expires` with
  `refresher=uac` and honours the server's interval (raising ours after a
  `422`); the refresh is an in-dialog re-INVITE at half the interval, and a
  call the far end fails to refresh is ended. Reliable provisional responses
  are acknowledged with PRACK (RFC 3262).
- **Audio** — PCMU, PCMA, G.722 and Opus, negotiated in SDP with a G.711
  fallback, 20 ms packetisation, a jitter buffer with reordering and loss
  tolerance, symmetric RTP latching, and call recording to WAV (the microphone
  on the left channel and the far end on the right, at the codec's sample
  rate).
- **Media monitoring (RTCP)** — a compound sender/receiver report every 5 s
  (RFC 3550), so the peer learns our loss and jitter and `s` shows the loss,
  jitter and round trip time it reports back. On an SRTP call the reports
  are wrapped in SRTCP (RFC 3711 3.4) instead of being skipped.
- **Signalling transports** — SIP over UDP, TCP or TLS, chosen with
  `server.transport`. TCP/TLS use RFC 3261 framing over one persistent
  connection, which is re-established automatically (with a fresh REGISTER)
  after a drop or a run of missed keepalives; a call that is already up keeps
  its RTP socket and is re-anchored on the new connection with a re-INVITE.
  An optional `server.outbound_proxy` sends all signalling through a proxy or
  SBC.
- **Encrypted audio (SRTP)** — opt-in `audio.srtp` uses SDES keys in SDP
  (`a=crypto`, AES_CM_128_HMAC_SHA1_80) with replay protection, in both
  directions, for outbound and inbound calls.
- **Text messages** — SIP MESSAGE send/receive, stored locally, per-peer
  threads labelled with contact names, unread counts, a search over what was
  written, and an optional AI summary of a conversation.
- **AI call summaries** — each recorded call is transcribed
  (`/audio/transcriptions`, or a local command such as `whisper-cli` with
  `ai.transcribe_cmd`) and summarised (`/chat/completions`) as soon as it ends.
  Works with OpenAI or any compatible endpoint (self-hosted gateways included).
- **Panel GUI** — `voipdialer gui` (or the "VoIP Dialer" launcher) opens a
  Quickshell panel with a dial pad, contacts search and one-click sync,
  text-message threads with queued sending, a search over what was written
  and an AI thread summary, call
  history that opens each call's stored transcript and can be searched by
  number, summary or a word that was said, plus
  mute/hold/recording/DTMF, a transfer field, `swap` while a
  call waits, keyboard dialling and automatic restart of the dialer, driven by
  `voipdialer ipc`, a JSON-lines control
  channel. `voipdialer panel` serves the same panel on a loopback port: in a
  browser on Linux and macOS with nothing installed but the browser, and for
  the desktop app, `VoIPDialer.exe`, on Windows, where `gui` starts that window
  instead.
- **Headless mode** — `voipdialer daemon` stays registered and takes calls
  with nobody at the keyboard (one call at a time, per `dial.auto_answer`, or
  a decline after `dial.ring_timeout_secs`), under the systemd user unit in
  `packaging/voipdialer.service`.
- **Video calls (experimental)** — H.264 baseline offered/answered in SDP,
  encoded with ffmpeg, packetised per RFC 6184 (single NAL + FU-A), received
  into an ffplay window. Off by default.

## Requirements

- Zig 0.14.x (the test scripts use a `.toolchain/zig` copy when the checkout
  has one; otherwise install Zig yourself).
- Linux with PipeWire or PulseAudio (`parec`, `pacat`, and `pactl` to list
  devices).
- `ffmpeg` and `ffplay` only if you enable video.
- A local transcriber (`whisper-cli`, `vosk-transcriber`, ...) only if you set
  `ai.transcribe_cmd`; nothing of it is built into the binary.
- Optional: `libopus` and `libspandsp` (G.722). Both are loaded at runtime, so
  the build works without them; missing libraries just disable those codecs.
  `voipdialer doctor` shows what is available.
- Optional: `quickshell` 0.3+ (and its `qs` command) for the Wayland panel.
  `voipdialer panel` needs only a browser, so off Windows the GUI works without
  it; Windows has its own window.
- Network access to your SIP server (UDP/TCP 5060 or TLS 5061), directly or
  through a VPN such as WireGuard.

## Quick start

```bash
zig build                  # binary at zig-out/bin/voipdialer

voipdialer init --host sip.myprovider.com --user 1001 --password 'secret'
# or: cp dialer.toml.example dialer.toml  and edit it
# or, moving off MicroSIP on Windows: voipdialer init --from-microsip

voipdialer doctor          # checks config, tools, codecs, DNS, server reachability, login
voipdialer audio-test      # record 3s from the mic and play a test tone
voipdialer register        # verify the credentials once
voipdialer call 5551234    # dial
voipdialer call '*97'      # voicemail; quote feature codes so the shell leaves * alone
voipdialer shell           # interactive mode
```

`voipdialer init` writes `./dialer.toml`. The config is also read from
`$VOIPDIALER_CONFIG`, `./dialer.toml`, or `~/.config/voipdialer/dialer.toml`
(in that order); `--config PATH` overrides everything.

`--log-level debug|info|warn|error` sets how much goes to stderr (default
`info`, and `-v` is the same as `--log-level debug`). `doctor --json` prints
the same checks as one JSON object on stdout, for a bug report or a script:

```
$ voipdialer doctor --json | jq -r '.sections[] | select(.name == "network")'
$ voipdialer doctor --json > doctor.json; echo $?   # 1 when a check failed
```

### Installing

`./install.sh` builds and installs everything in one step: the binary into
`~/.local/bin`, the config into `~/.config/voipdialer/dialer.toml` (only when
that file does not exist yet), the GUI panel, an icon and the desktop entries
("VoIP Dialer" for the panel, "VoIP Dialer (Terminal)" for `voipdialer shell`)
so the dialer shows up in the app launcher. Re-run it after changing the source
to refresh the installed copy.

```bash
./install.sh                 # ReleaseSafe build
./install.sh --debug         # faster to compile, slower binary
./install.sh --prefix DIR    # install the binary somewhere else
./install.sh --force-config  # overwrite ~/.config/voipdialer/dialer.toml
```

A package installs the same layout under `/usr`, plus
`/usr/lib/systemd/user/voipdialer.service`; `packaging/PKGBUILD` (AUR name
`voipdialer-bin`) does exactly that from the released `x86_64`/`aarch64` Linux
tarball, so no Zig is needed to install it. The AUR reads
`packaging/.SRCINFO` - generated from the `PKGBUILD` with
`makepkg --printsrcinfo` - and the package is not published there yet.

Every tagged release also carries one tarball per target — `x86_64-linux-gnu`,
`aarch64-linux-gnu`, `x86_64-windows-gnu` (`voipdialer.exe`) and
`aarch64-macos` — with `SHA256SUMS` beside them. Each holds the binary, `gui/`
(the Quickshell panel and the browser page), `dialer.toml.example`, the
desktop entries, the icon and the docs; the Linux tarballs add the systemd
unit. So a machine without Zig can still install it:

```bash
tar -xzf voipdialer-0.2.7-x86_64-linux-gnu.tar.gz
install -m 0755 voipdialer-0.2.7-x86_64-linux-gnu/voipdialer ~/.local/bin/
install -d ~/.local/share/voipdialer/gui
cp voipdialer-0.2.7-x86_64-linux-gnu/gui/* ~/.local/share/voipdialer/gui/
voipdialer doctor
```

`packaging/make-dist.sh` builds the same tarballs from a checkout.

### Running headless (systemd user unit)

`voipdialer daemon` registers and stays up, so the machine takes calls with
no shell and no panel open, and logs what happens to stderr (the journal under
systemd). There is nobody there to ask, so the policy comes from the config:
with `dial.auto_answer = true` a call is answered at once, and a second caller
while a call is up is refused `486`; without it the call rings for
`dial.ring_timeout_secs` and is then declined `480`. Texts are stored and
logged, and `SIGTERM`/`SIGINT` hangs up a call in progress and unregisters
before exiting 0.

`packaging/voipdialer.service` is that unit:

```bash
systemctl --user enable --now voipdialer
journalctl --user -u voipdialer -f
```

With `./install.sh` the binary lives in `~/.local/bin`, so copy the unit with
that path first:

```bash
mkdir -p ~/.config/systemd/user
sed "s|/usr/bin/voipdialer|$HOME/.local/bin/voipdialer|" \
    packaging/voipdialer.service > ~/.config/systemd/user/voipdialer.service
systemctl --user daemon-reload && systemctl --user enable --now voipdialer
```

### GUI panel (Quickshell)

`voipdialer gui` opens the [Quickshell](https://quickshell.org) panel: a
floating dark card with five tabs. Drag any bare part of the card to move it
wherever you like on the screen; the position is remembered for next time
(`$XDG_STATE_HOME/voipdialer/panel.json`).

- **Dial** — number field (click it and type, or tap the keys), call/end, mute
  and DTMF while a call is active, plus `hold`/`resume`, `record` and a
  `transfer to` field once the call connects (the footer shows `held`, `rec`
  and `waiting <peer>`). `swap` appears when a second call is on hold behind
  the active one.
- **Contacts** — the cached phone book (up to 40000 entries) with incremental
  search; picking an entry fills the number field, and `sync` downloads
  `contacts.url` in the background without freezing the panel. The browser
  page renders the first 200 matches, says so and offers `show more contacts`
  for the next page, because one row per contact from a 40000-entry directory
  would stall the page.
- **Msgs** — a modern chat layout: each conversation row carries an avatar
  with the contact's initial, the contact's name when the phone book knows the
  number, a short time, the last line and an unread badge; the open thread
  shows date separators, rounded bubbles grouped by sender, a sent tick on
  outgoing messages and a pill composer with a round send button, plus a
  `call` shortcut and `ai` for a summary of the thread (produced off the UI
  thread). `+ New message` opens a conversation for a number or contact name
  that has none yet and suggests matching phone-book entries as you type;
  picking one opens that number's thread. Drafts stay with their own
  conversation while you look at another one, and the conversation list
  previews them as `Draft: …`. The thread header shows the number under a
  known contact's name and the send button stays dimmed until there is text.
  The find box above the list searches the message text - the dialer filters
  it, since the messages live in its store - and each row then shows the
  message that matched. Sent messages appear as a faded bubble until the
  server accepts them, and the composer stays usable while that is in flight.
  Opening a thread marks only that conversation read.
- **Calls** — recent calls with direction, duration, status, the AI summary
  when one exists and, under it, `talk Me 12s, Peer 9s` and `N turns` from the
  stored transcript, refreshed when a call ends. A filtered row also shows
  `match: …`, the line the words were found on.
- **Setup** — the whole working configuration: SIP server, account, audio
  (codec, devices, recording, SRTP), video, AI summaries, dialling rules,
  phone-book URL and data directory. The audio device rows list what the sound
  server reports (`pactl`) with `system default` first, and clicking one fills
  the field; without `pactl` they stay typable. `test mic` records one second
  from the configured input and prints the level, the same check
  `doctor --capture` runs, so a silent or wrong device is found here instead
  of in a transcript missing one side. `save and reconnect` writes
  `dialer.toml` and rebuilds the dialer's session in place without restarting
  the process, so every change takes effect at once and a call in progress
  ends. It rewrites the file, which means hand-written comments are not
  preserved (`voipdialer init` writes the commented template back). Changing
  the data directory is the exception: that restarts the dialer child, because
  the message store has the old directory open.

Clicking into a text field types with the real keyboard; with nothing focused,
`0-9`, `*` and `#` dial, Enter calls, Backspace deletes and Escape leaves a
thread. `Ctrl+Q` (or `Ctrl+W`) closes the panel from the keyboard; the `×` in
the header does the same, hanging up and unregistering first. If the dialer
process exits the panel restarts it after 1.5 s, up to five consecutive tries
(a dialer that stays up for 10 s refills the budget), so a crash does not need
a shell but a crash loop cannot spin forever.
`voipdialer gui` passes SIGTERM/SIGINT/SIGHUP on to the quickshell it started,
so killing the launcher closes the panel instead of leaving it behind. For the
signal it cannot catch, the launcher also exports its pid and the panel exits
by itself once that process is gone, so a `kill -9` of the launcher cannot
leave an orphaned panel respawning the dialer either. It is only a view — SIP,
audio and recording stay in the binary, driven through `voipdialer ipc` (one
JSON object per line on stdout, one command per line on stdin).

```bash
./install.sh              # binary, panel and launchers
voipdialer gui            # start the panel
```

The panel is installed to `<prefix>/share/voipdialer/gui/shell.qml` (with
`panel.html` beside it, for `voipdialer panel`) and
`voipdialer gui` runs `qs -p <that directory>` with `VOIPDIALER_BIN` pointing
back at itself, so the panel always drives the binary you launched. `install.sh`
also registers it as the quickshell config `voipdialer` for compositor
autostart (`qs -c voipdialer`) and installs two entries: "VoIP Dialer" opens
the panel, "VoIP Dialer (Terminal)" opens `voipdialer shell`.

Without installing, run it from the checkout:

```bash
VOIPDIALER_BIN=$PWD/zig-out/bin/voipdialer qs -p gui
```

`$VOIPDIALER_GUI` overrides the panel directory and `VOIPDIALER_CONFIG` the
config its dialer uses; otherwise the normal lookup applies. The panel keeps one
`voipdialer ipc` process alive and hangs up/unregisters when it exits.

On that channel, stdin takes one command per line — `call <target>`, `answer`,
`decline`, `hangup`, `mute`, `hold`, `swap`, `transfer <target>`, `record`,
`dtmf <digits>`, `register`, `contacts [query]`, `threads [words]`, `thread <peer>`,
`sms <peer> <text>`, `history [n] [words]`, `transcript <id|last>`, `probe`, `sync`,
`summary <peer>`, `settings`, `save-settings <json>`, `status`, `quit` — and
stdout carries
`state` snapshots (written on change only, with `muted`, `held`,
`recording`, `waiting` and the peer of the call on hold in `parked`), the
`settings` reply (the editable configuration, its path and
the detected audio devices), `settings_applied` with the new account/domain
after a save, the `contacts`/`threads`/`thread`/`history` snapshots (a thread
row is counted and labelled by the newest message holding the query words; a
call carries its `id`, its `talk` line - or `null` before it has a transcript -
its `turns` count (`null` without one) and its summary), the `transcript` reply
the Calls tab gets for one of those ids
(`text` is the stored transcript, or `null` when the call has none), the
`probe` reply from the Setup tab's mic test (`ok`, `silent`, `none` or
`failed`, and the message the tab shows), one `sms` acknowledgement per queued
message,
`sync`/`summary` progress, and `event` lines for incoming calls, messages,
delivery (`message_sent`, `message_failed`), registration and errors.
`message_sent` carries `delivered`, which is `false` when the server only
answered `202 Accepted`: the text left this dialer, but the server did not say
it reached anyone.

`ready` is written as soon as the channel opens, ahead of the first
registration attempt: a server that accepts the connection and never answers
holds that attempt for the whole 8 s transaction timeout, and the call list,
the messages and the stored transcripts are all readable without it. The
panel's opening commands are answered first and registration then runs on the
first idle pass, so a server that does answer still shows `registered` within
50 ms.

`sms` only queues the message: the MESSAGE transaction runs inside the dialer's
idle loop with its own retransmissions and digest retry, so the panel keeps
rendering and accepting input for the ~8 s a silent server can take to answer.
`sync` and `summary` run on a worker thread (HTTP download, AI request) and
report back when they finish; neither task touches the event loop.

### GUI panel without Quickshell (any platform)

`voipdialer panel` serves that same panel from the binary on a loopback port and
opens the default browser (`http://127.0.0.1:<port>/<token>/`). It needs nothing but a
browser — no Quickshell, no QML runtime, no toolkit — so it is the GUI on macOS
and on any Linux desktop, and `voipdialer gui` opens it automatically when `qs`
is not installed. On Windows the GUI is the desktop app instead —
`VoIPDialer.exe`, WebView2, its own window with no browser — and `gui` starts
it. `panel` there only serves the page that app shows: no browser is opened,
and a build without the window says the window is missing.

The page is only a view, exactly like the QML one: it polls `api/poll` for
state changes and posts each button to `api/command`, which is the same
JSON-lines channel (both relative, so they travel under the token path).
Server address, credentials and every other setting come from the dialer (the
Setup tab asks for `settings`), never from the page.

The port is not the boundary: the page is served under an unguessable
`/<token>/` path, and a request is only answered when its `Host` is our
loopback address and its `Origin`/`Sec-Fetch-Site` say it came from the page we
opened. Finding the port is therefore not enough to place a call, and another
page in the same browser cannot post button presses to the dialer.

- The address — token included — is printed on stderr and printed only once
  per launch. Treat it like a password: a restart prints a new URL, and the old
  one stops working. `VOIPDIALER_NO_BROWSER=1` skips opening the browser, for a
  headless box or a test, and the page can be opened by hand. On Windows no
  browser is opened at all: the page is served for the desktop app, which is
  the window there.
- On Windows, `build-windows.ps1` packages this panel in a standalone WebView2
  window instead of a browser tab; see [Windows and other targets](#windows-and-other-targets).
- It binds to 127.0.0.1 only, and a request without the token is a 404 while a
  cross-site `Origin` or a foreign `Host` (a rebinding domain) is a 403. It
  closes when the process stops, and killing the panel kills the dialer child,
  so a `kill` cannot leave a registration behind.
- Closing the tab does not stop the panel: the dialer keeps running until the
  process is stopped (Ctrl+C) or the dialer exits.
- `--config`/`VOIPDIALER_CONFIG` choose the config the panel's dialer uses, as
  for every other command.

### Dropping in your provider's details

Whatever your provider (an XBS-style SIP panel, an ISP trunk, a PBX) gives you
maps onto four fields:

| Provider says             | Config                                   |
| ------------------------- | ---------------------------------------- |
| SIP server / proxy / registrar | `server.host` (+ `server.port`, `server.transport`) |
| Public address ("auto")   | leave `server.local_ip` empty to auto-detect |
| SIP domain / realm        | `server.domain` (defaults to `host`)     |
| Username / extension      | `account.username` (`account.auth_id` if auth name differs) |
| Password / secret         | `account.password`                       |
| Caller ID your callees see | `account.caller_id` (empty = `account.number`) |

`account.caller_id` is what the far end is shown, and it exists because the
extension usually is not the number people should see: on a PBX, extension
`102` may have to present `3527821543`. It goes into the `From` URI of the
INVITE and MESSAGE and into a `P-Asserted-Identity` header, while
authentication and `REGISTER` keep using `username`, so setting it cannot
break registration. Whether the PBX passes it on depends on that PBX trusting
the identity you present; if it rewrites the number, the mapping has to be
fixed there instead.

If the provider requires you to be reachable on a known port (common for
inbound calls through NAT), set `server.local_port` and forward it. If another
program already holds that port, every command that binds it prints `SIP port
<port> is already in use - another voipdialer is probably running; stop it, or
set server.local_port = 0 in <config>` and exits 1; the default
`server.local_port = 0` lets the OS pick a free port instead.

If signalling goes through an SBC or outbound proxy, set
`server.outbound_proxy = "proxy.example.com:5060"`. Every request — REGISTER,
INVITE, BYE and keepalives — is then sent to the proxy, while the SIP domain
and the URIs inside requests stay `server.host`/`server.domain`. Without a port
the transport's default is used (`5061` for TLS). Leave it empty for direct
signalling.

## Commands

| Command | What it does |
| --- | --- |
| `init` | Write a starter `dialer.toml` (`--host --port --user --password --domain --number --force`); `--from-microsip [PATH]` imports the account from `%APPDATA%\MicroSIP\MicroSIP.ini` (`import-microsip` does the same) |
| `doctor [--json] [--capture] [--transcribe]` | Config problems, DNS, server ping, registration, tools, codecs, SRTP, AI settings; `--json` prints them on stdout, `--capture` also records one second from the capture device, `--transcribe` also times one run of `ai.transcribe_cmd` |
| `audio-test [--seconds N]` | Record from the microphone, report level/clipping, play a tone |
| `register` | Register and exit (credential check) |
| `daemon` | Stay registered and take incoming calls with nobody at the keyboard |
| `call <target> [--video]` | Place a call; interactive keys while connected |
| `video <target>` | Call with H.264 video (requires `video.enabled`) |
| `redial` | Call the peer of the most recent call again (also `redial` / `r` in the shell) |
| `sms <target> [text]` | Send a SIP text message |
| `contacts [list]` | Show the cached phone book |
| `contacts sync` | Download the phone book from `contacts.url` and cache it |
| `contacts find <name>` | Search names and numbers |
| `contacts add <number> [name]` | Save a contact here (the panel's contact row does the same); a number already there is renamed instead of added twice |
| `inbox [peer] [--find words] [--summarize]` | List conversations (contact names where known) or one thread; opening a thread clears only its unread count; `--find` prints the messages holding every word; AI summary optional |
| `calls [--limit N] [words]` | Call history, durations and one-line summaries, plus who spoke for how long once a call has a transcript; the words keep only the calls they appear in (number, status, summary or transcript) |
| `transcript <id\|last>` | Print the transcript stored for a call (`id` is the six-character one from `calls`) |
| `summarize <id\|last>` | Re-run transcription + summary for a recording |
| `shell` | Interactive mode (default with no command) |
| `gui` | Open the Quickshell panel, or the VoIP Dialer window on Windows — its only GUI there |
| `panel` | Serve the panel page: it opens a browser off Windows, and on Windows it is what the desktop app runs |
| `ipc` | JSON-lines control channel for the GUI (commands on stdin, state on stdout) |

In-call keys: `h` hang up, `m` mute/unmute, `d<digits>` send DTMF, `s` status
(call details plus the RTCP media line).

## Contacts

```toml
[contacts]
url = "https://10.0.0.150:8089/contacts"   # PBX or provider phone book
tls_verify = false                          # PBX web UI uses a self-signed cert
```

`voipdialer contacts sync` fetches the list once and caches it in
`storage.dir/contacts.jsonl`, so calls keep working when the PBX web UI is
unreachable. The parser accepts JSON (any nesting of objects with
name/number/phone fields), HTML (`tel:` links and two-column table rows) and
CSV/TSV exports, and ignores duplicate numbers. After a sync, `call`, `video`
and `sms` accept a name as well as a number:

```bash
./zig-out/bin/voipdialer contacts sync
./zig-out/bin/voipdialer contacts find alice
./zig-out/bin/voipdialer call alice
```

Anything containing digits, a `sip:`/`sips:` URI or `@` is dialled as-is, so
numbers and feature codes like `*97` are never looked up in the phone book.

A contact can be saved without the PBX book: `voipdialer contacts add <number>
[name]`, the name-and-number row above the panel's Contacts list, or the `save`
button in an open message thread, which saves the number being talked to.
Saving a number that is already there renames that entry instead of adding a
second line. The panel's snapshot carries up to 40,000 entries, so a
41,010-entry PBX directory arrives whole up to that cap; the Contacts tab paints
the first 200 matches, says so, and offers `show more contacts` for the next
page, and the search box narrows the list.

## AI summaries

```toml
[ai]
enabled = true
base_url = "https://api.openai.com/v1"
api_key = "sk-..."
model = "gpt-4o-mini"          # chat model
transcribe_model = "whisper-1" # speech-to-text model
transcribe_cmd = ""            # local transcriber instead (see below)
transcribe_timeout_secs = 900  # stop a local transcriber after this long
split_turns = false            # cut the call into turns, one model run each
```

Each call is recorded to `storage.dir/recordings/*.wav`; when the call ends the
recording is uploaded to `POST {base_url}/audio/transcriptions`, the text goes to
`POST {base_url}/chat/completions`, and the summary is attached to the call
record. Failures are logged and never block hanging up. `voipdialer calls` shows
summaries, `voipdialer summarize last` regenerates one.

The `base_url` must serve both endpoints. If you only have a chat provider, leave
`ai.enabled = false` and the dialer still records and stores call history.

To keep the audio on this machine, set `transcribe_cmd` instead. The command is
run with `{wav}` replaced by the recording path and `{lang}` by `ai.language`
(no `{wav}` appends the path), and its stdout becomes the transcript. It runs on
its own thread, so the dialer keeps answering calls while a model works, and a
command still running after `ai.transcribe_timeout_secs` (default 900, `0`
waits forever) is sent `SIGTERM` and then `SIGKILL`.

Calls are recorded as 16 kHz 16-bit stereo WAV, the microphone on the left and
the peer on the right, so the command is run once per side on a mono copy and
the transcript says who spoke:

```
Me: I will call you back

Peer: can you hear me now

Talk time: Me 12s, Peer 9s
```

`voipdialer calls` repeats those numbers under the call (`talk time: Me 12s,
Peer 9s`), read back from the stored transcript rather than kept a second time
in the call record, and prints `turns: 3` for a labelled transcript: the number
of turns it was cut into, which is also the number of transcriber runs behind
it (one per utterance with `ai.split_turns`, one per side without it).
`voipdialer summarize` logs how many turns it transcribed for the same reason
when it has to run the model again. `voipdialer transcript <id|last>` prints the whole stored
text, and the Calls tab of both panels does the same: the id in the listing is
what it asks for. Neither runs a model, so a transcript can be read on a
machine with no transcriber installed. `voipdialer calls <words>` searches that
stored text along with the number and the summary, and prints `match: <line>`
under a row so the reason it is in the list is visible, with the searched-over
words marked inside it; the Calls tab's find box asks the dialer the same
question and shows the same line, marked the same way.

By default the blocks are per side, not per turn: each side is transcribed in
one piece, so turns within a side are not separated, and the side that clearly
spoke first is printed first (the far end on an answered call, the local side
when you dial). `ai.split_turns = true` changes that: each side is cut at its
own silences (a turn ends after 350 ms of quiet, and anything under 250 ms is
a click) and every utterance is transcribed on its own, so the lines alternate
the way the call did. A call with more than 60 turns is not cut up at all -
that would be sixty model runs for one transcript - and falls back to the
blocks above.

Turning it on costs one model run per turn: a run takes about 0.9 s with
`whisper-cli` and `ggml-base.en` here whether the file is a 2 s utterance or a
12 s side, because starting the model dominates, so a 20-turn call is roughly
18 s instead of two runs. `voipdialer doctor --transcribe` times one run on
this machine and says what ten turns would cost, and the AI section of a plain
`doctor` run says whether the setting is on; the model is never started unless
that flag is given, and a remote transcription endpoint is never called. Segment timestamps look like they would give turns
for free, but `whisper-cli` starts a side that opens with silence at 0:00 and
reports whole 30 s windows, so joining on them would invent turn changes.

A side that never rises above the silence floor is skipped, so a call with one
voice in it gets an unlabelled transcript, and an older mono recording goes
through in one piece. The mono copies are scratch files next to the recording
and are deleted, with any JSON the transcriber wrote beside them, once the
commands have run. When both channels carry the same audio - a monitor or
loopback capture device, or an open speaker the microphone can hear - the
labels would name the wrong side, so the dialer says so in its log rather than
leaving the transcript to lie. Either way the audio is what `whisper-cli`
reads:

```toml
[ai]
enabled = true
auto_summarize = true
# no api_key: transcripts are stored, summaries are skipped
transcribe_cmd = "whisper-cli -m /home/you/ggml-base.en.bin -f {wav} -l {lang} -nt"
```

`voipdialer summarize last` then prints the transcript even without a key. A
small English model is enough: call audio is narrowband, so `ggml-base.en`
(142 MB, or 57 MB quantised) transcribes a few seconds per call on a laptop CPU
and larger models mostly add delay.

## Audio devices

By default the system default input/output is used. To pick specific devices:

```bash
pactl list short sources   # capture_device
pactl list short sinks     # playback_device
```

```toml
[audio]
capture_device = "alsa_input.usb-Plantronics_Blackwire_3320-00.mono-fallback"
playback_device = "alsa_output.usb-Plantronics_Blackwire_3320-00.analog-stereo"
```

If `parec`/`pacat` are missing, calls still connect and the far end is still
recorded — there is just no local microphone or speaker.

Run `voipdialer audio-test` to check the whole local path before blaming the
network: it records a few seconds, prints RMS/peak (and warns when the input is
clipping), then plays a 440 Hz tone on the speaker.

`voipdialer doctor` lists the capture and playback devices it will use and
flags a capture device whose name ends in `.monitor`. Those PulseAudio and
PipeWire sources record what the machine plays, not the microphone, so a call
recorded through one has the far end on both channels and every line of the
transcript says `Me`.

Device names are exact strings, and a stale one (a card that moved to another
slot, a typo from a copy-paste) makes `parec` exit at once, leaving a call with
no microphone and a transcript with one side. So `doctor` also looks the
configured names up in `pactl list sources` / `pactl list sinks` and fails the
run when they are not there; when no sound server answers, the lists are empty
and the check stays quiet. `doctor --capture` goes one step further and records
one second from the configured source, reporting the level (or that nothing
arrived, or that nobody spoke during it). Plain `doctor` never opens the
microphone.

### Codecs

```toml
[audio]
codec = "opus"      # ulaw | alaw | g722 | opus
```

Codec negotiation is normal SDP offer/answer, and G.711 mu-law is always
offered as a fallback, so a PBX that only supports PCMU still connects. Opus
runs wideband at 16 kHz; G.722 uses spandsp's ITU implementation at 8 kHz
interworking rate. Both are optional runtime dependencies. An encrypted call
negotiates the codec the same way — SRTP only wraps the RTP packets.

### Encrypted media (SRTP)

```toml
[audio]
srtp = true
```

When enabled, offers carry `RTP/SAVP` with an `a=crypto` line (tag 1,
`AES_CM_128_HMAC_SHA1_80`), and incoming SAVP offers are answered the same way
with a fresh key. Each direction uses its own master key and salt from SDES;
packets are encrypted with AES-128 counter mode and authenticated with
HMAC-SHA1 (10-byte tag), with a 64-packet replay window. RTCP reports are
sent as SRTCP on the same keys, so `s` keeps working on an encrypted call.
Leave it off unless the PBX or provider asks for it — a server that only does
plain RTP will not accept SAVP. DTLS-SRTP and re-keying are not implemented,
and video is never encrypted.

## Video (experimental)

```toml
[video]
enabled = true
source = "v4l2"        # testsrc | v4l2 | x11grab | pipewire
device = "/dev/video0"
width = 640
height = 480
fps = 15
display = true
```

Video is H.264 baseline via libx264, packetised as RFC 6184 single NAL/FU-A, and
displayed by piping the received stream into `ffplay`. Video is only started when
the far end offers/answers H.264. There is no SDP renegotiation, RTCP feedback,
ICE, or SRTP for the video stream; it is intended for simple LAN/PBX use and for
testing against your own server. `testsrc` is a synthetic pattern that needs no camera — useful to
confirm the signalling and RTP path.

## Testing

```bash
zig build test                 # 148 unit tests: codecs, SRTP/SRTCP, framing, SIP, SDP, RTP, RTCP, config, store, contacts, HTTP, WAV, IPC, settings, devices, panel
bash tests/integration_test.sh # 144 end-to-end checks against a fake UDP SIP server
bash tests/tcp_test.sh         # 124 end-to-end checks over TCP, TLS, Opus, SRTP and reconnect, including a mid-call drop (4 report SKIP without a capture source)
bash tests/panel_test.sh       # 89 checks driving the browser panel's HTTP API, token, origin, busy-port and 40000-contact checks included
bash tests/stress_test.sh      # 4 processes place 45 calls at once (180 calls) to catch allocator races
bash tests/gui_smoke.sh        # 20 checks that click and type into the panel, plus a call placed from the pad
bash tests/installed_panel_test.sh  # 11 checks on the installed panel: named config, baked binary path, layout, a killed dialer restarted, nothing left behind (needs ./install.sh and a session)
node tests/panel_js_test.js    # 149 checks on the browser page's script: parses, every element id exists, themes, panel version, the AAWS board frame and text buttons, contact paging, the calls list and find box, the settings form, the lines the dialer sends, dial hold, keypad tones, tab switching and polling (needs node)
node tests/qml_js_test.js      # 205 checks on the QML panel's script: parses, the settings form, dial pad, tabs, chat avatars and day labels, message suggestions and per-chat drafts, the calls list, panel position, the dialer's restart budget, and every line the dialer sends (needs node)
node tests/panel_browser_test.js  # 24 checks on the browser page in real headless Chromium: it loads, every tab switches and draws, the setup form matches the config, nothing overflows at 320/390/412 px, and a call placed from the pad reaches a fake SIP server, shows active with its clock, mutes and hangs up (needs node and a Chromium-family browser)
zig build check-windows        # compile-only: cross-compiles the binary for Windows
bash packaging/android/test-check-bundled-config.sh  # 23 checks on the APK config gate
```

The same list runs in CI (`.github/workflows/ci.yml`) on every push and pull
request, minus `gui_smoke.sh`, which needs a desktop session and skips itself.
The scripts use `.toolchain/zig/zig` when the checkout has it and `zig` on
`PATH` otherwise, which is what CI installs. The last line tests the gate that
rejects an Android APK carrying a filled-in `assets/dialer.toml`; it builds the
APKs it needs in a temp directory, so it needs only `python3`.

The integration suite (`tests/fake_sip_server.py`) speaks real SIP with MD5
digest verification, answers INVITEs with SDP, streams a 440 Hz PCMU tone, and
exercises REGISTER, OPTIONS, INVITE/ACK/BYE, MESSAGE in both directions,
inbound calls, CANCEL → 487, and duplicate INVITEs. It asserts that recordings
contain actual audio (RMS check), that H.264 RTP packets are sent, and that
messages and call history persist across processes. The media stream also drops
one frame on purpose: the fake PBX logs the RTCP report the dialer sends back
and `s` shows that loss next to the jitter figure. A second call negotiates
SRTP, and the fake PBX logs the SRTCP report that arrives instead.

Two further cases cover the new call features: a blind transfer (the dialer
sends `REFER` with `Refer-Sub: false` and `Referred-By`, the PBX answers 202,
and the call ends with BYE), and call waiting (the PBX sends a second INVITE
while the first call is up; answering it makes the dialer put the first call
on hold with a `sendonly` re-INVITE, and hanging up resumes it with
`sendrecv`). The PBX also echoes `Session-Expires`, so every call in these
tests runs with a session timer armed. A final case points
`server.outbound_proxy` at the fake server while `server.host` is unresolvable,
so registration can only succeed through the proxy route. A last case puts a
stand-in `parec` on `PATH` so the microphone channel carries a tone, then
asserts that the recording really is stereo with audio on both sides, that the
transcript read back from `calls.jsonl` is labelled `Me:`/`Peer:`, and that the
per-channel scratch copies are gone afterwards.

The transport suite (`tests/fake_sip_tcp.py`) serves SIP over a plain TCP socket
and over TLS with a throwaway self-signed certificate. It exercises REGISTER
(with a digest challenge), OPTIONS, INVITE/ACK/BYE and RTP audio for both
transports, so message framing and the TLS handshake are covered too. A third
case negotiates Opus, streams Opus RTP from a real libopus encoder, and checks
that the call sends microphone packets with PT 111 and records 16 kHz audio. A
fourth case negotiates SDES-SRTP and has the server encrypt its tone and
authenticate the caller's packets with its own SRTP implementation, so both
directions are verified end to end. A final case has the server drop the
connection mid-session and checks that the dialer reconnects and re-registers.

The GUI suites are the only ones that need a desktop. `tests/gui_smoke.sh`
starts the panel against a throwaway config with registration and audio off,
then uses `swaymsg` to place the cursor and `ydotool`/`wtype` to click and type.
It checks that the panel comes up, that `+ new message` opens and Escape
collapses the compose field, that the `×` and `Ctrl+Q` close the panel, and that
nothing is left running. It also starts `tests/fake_sip_server.py`, clicks
`1 0 0 2` on the dial pad and Call, checks the server answered the INVITE to
`1002` and the panel reports the call active, then clicks the same button (now
`end call`) and waits for the BYE and the panel back at idle. `tests/installed_panel_test.sh` checks the copy
`./install.sh` put on the machine rather than the checkout: `qs -c voipdialer`
with a scratch `XDG_CONFIG_HOME` and a loopback config has to load the installed
named config, spawn the binary path baked into it, report its first layout on
the Dial tab, replace a killed dialer with a different process, and leave no
child behind at exit. Without a session, `qs` or an install, both skip instead
of failing. How the tools are obtained is in `NOTES.md`.

The panel suite (`tests/panel_test.sh`) needs no desktop: it starts the fake PBX
and `voipdialer panel`, then drives the loopback HTTP API the page uses — the
served HTML, the poll stream, and the commands behind the buttons (call, mute,
hangup, transfer, sms, settings save) — checks that `gui` falls back to the
panel when `qs` is missing, that a second panel, a `gui`, the `daemon` and
`register` on a pinned port each say which port is busy and exit 1 instead of
opening an empty tab or a panel whose dialer died, that the frontends and the
daemon print the identical sentence, and that SIGTERM takes the dialer child
with it. The page's own JavaScript is covered by `tests/panel_dom_test.mjs`
(a stub DOM, run by the Windows suite when node is available), `tests/panel_js_test.js`
and `tests/panel_browser_test.js`, which loads it in headless Chromium, clicks
each tab, renders it at phone widths and places a call from the pad through to
the fake SIP server and back into the page.

The stress suite (`tests/stress_test.sh`) is about the allocator every thread
allocates through: four processes, each with its own fake PBX and SIP port,
place 45 calls at once. A call is hung up 0.4 s in so the next one starts
while the previous one's threads are still winding down. It is a stress check,
not a deterministic one: with the allocator shared without a lock it failed
both runs here (1 and 2 aborts in 180 calls), and it is how the abort the
panel suite hit once is kept from coming back. The deterministic half is the
unit test in `src/main.zig`: it takes the heap's lock and checks that an
allocation from another thread waits for it, which a heap wired to the bare
arena fails on every run.

## Windows and other targets

`zig build check-windows` cross-compiles the program for `x86_64-windows-gnu`
as a compile check (it does not install the result), and it is what keeps the
portability guards honest: signalling, SDP, RTP, SRTP, WAV, HTTP/TLS and the
contacts parser are plain Zig plus libc, so a Windows binary builds and starts
as a console program:

- **Audio** — capture and playback go through WASAPI in shared mode
  (`src/win_audio.zig`) instead of `parec`/`pacat`, and `audio-test`, the
  panel's `test microphone` button and `doctor --capture` use the same path
  (one second from the microphone). The audio engine converts and resamples to
  the device mix format, so 8 kHz G.711 and 16 kHz Opus are handed to it as
  they are. `audio.capture_device` and `audio.playback_device` are matched
  against the device names Windows shows in Settings (case-insensitively); an
  empty name is the system default, and a name that matches nothing falls back
  to it with a warning while `doctor` lists the names that would work.
  Recordings are stereo here too, the WASAPI microphone on the left and the
  peer on the right, so a transcript can label the two sides.
- **Transcription** — `ai.transcribe_cmd` runs as an ordinary child process, so
  a local model needs nothing Windows-specific. `ai.transcribe_timeout_secs`
  still bounds it: Windows has no `SIGTERM`, so the watchdog ends the process
  with `TerminateProcess` instead of the two-stage POSIX signal.
- **Desktop app** — `build-windows.ps1` builds `dist\VoIPDialer\`: a native
  WinForms window (`windows/VoIPDialerHost.cs`) that starts `voipdialer panel`
  without a console and hosts the page in WebView2. The window owns the backend
  process; closing the window minimizes it to the taskbar so the dialer keeps
  answering calls (Alt+F4 and the taskbar's Close do the same), and the window
  is resizable down to 360x520. A tray icon restores the window on double-click
  or Open and offers Quit, which stops the backend cleanly; `VoIPDialer.exe
  --quit` asks the running instance to quit the same way. The
  panel can raise and focus the window for an incoming call; a second launch
  hands its first argument (including a `tel:` link) to the running window and
  dials it once the page is ready. There is no browser tab, chrome or address
  bar. It needs the WebView2 runtime (installed with Edge on current
  Windows) and .NET Framework 4.x. When the WebView2 runtime is missing the
  window says so with Microsoft's download address, starts no backend and
  exits 1 instead of falling back to a browser tab. The folder keeps its own `dialer.toml`
  across rebuilds, and the Setup tab edits it. That file is never a copy of
  your checkout's `dialer.toml`: a config with a password in it is replaced in
  `dist\` by the starter `windows\dialer.toml`, and `windows\make-installer.ps1`
  refuses to pack a folder whose config still has one. `build-windows.ps1 -SmokeTest`
  launches the packaged app, checks the window, token refusal, close-to-minimize,
  `--quit` and clean tree shutdown, and closes it. The host carries product/version metadata, and the
  build refuses while the app is open so `dist\` is never half-updated. When
  ffmpeg is on `PATH` or `%FFMPEG_DIR%` names its folder, `ffmpeg.exe` and
  `ffplay.exe` are copied into the folder, so video works without installing
  them; `-NoFfmpeg` leaves them out for a smaller artifact, and the panel says
  on its notice line when video is enabled but ffmpeg cannot be found, and
  offers a `get video` button there that downloads both tools. `voipdialer gui`
  starts this window when `VoIPDialer.exe` sits beside the dialer; a build
  without it says the window is missing instead of opening a browser tab.

`install-windows.ps1` installs the built app for the current user: it builds
first (or installs the existing `dist\VoIPDialer` with `-SkipBuild`), copies it
to `%LOCALAPPDATA%\Programs\VoIPDialer`, keeps the installed `dialer.toml`
across upgrades, adds a Start Menu entry (and a desktop one with
`-DesktopShortcut`) next to an entry in Settings > Apps, and removes the app,
its shortcuts and its Apps entry again with `-Uninstall`. The installed
`dialer.toml` stays behind, so reinstalling keeps your server settings; delete
the folder to remove the credentials from the disk.

`MagikDialer.exe` in the repository root is that install as one file: copy it
to another x64 Windows machine and run it. It unpacks the app into
`%LOCALAPPDATA%\Programs\VoIPDialer`, keeps an existing `dialer.toml`, adds
the Start Menu and Apps entries, and starts the app; `MagikDialer.exe
-Uninstall` (or the Apps entry) removes it and keeps the config, and
`-NoLaunch` installs without starting it. `-Desktop` also puts a shortcut on
the desktop, and `-Dir "D:\Apps\VoIP Dialer"` installs somewhere other than
`%LOCALAPPDATA%\Programs\VoIPDialer`; an upgrade then lands in the folder the
Apps entry records, and a `-Dir` naming a different folder asks for an
uninstall first rather than leaving the old copy behind. `windows\make-installer.ps1`
rebuilds the file from `dist\VoIPDialer` (`-SkipBuild` reuses the folder you
have). Video needs `ffmpeg.exe` and `ffplay.exe`, about 213 MB together and too
big for a file GitHub will take, so the installer offers to download them from
the build the CI job already uses; answer no and the app installs as usual,
without video, while `-WithFfmpeg` downloads them without asking and
`-NoFfmpeg` never asks, for a scripted install. A fetched tool under 512 KB is
treated as a broken download and removed. The panel offers the same download
from its notice line with a `get video` button, which puts both tools into the
app folder without running the installer again; `VOIPDIALER_FFMPEG_URL` points
either download at a mirror or a local file. Running `windows\make-installer.ps1`
with `-WithFfmpeg` still embeds the two tools for a machine with no network.
The target machine needs the WebView2 runtime and .NET Framework 4.x, the same
as the app itself.

G.711 always works. G.722 and Opus are loaded at runtime and the Windows names
(`opus.dll`, `spandsp-2.dll`) are tried, but only if those libraries are
installed. The config is looked up in `%APPDATA%/voipdialer/dialer.toml` when
neither `--config`, `$VOIPDIALER_CONFIG` nor `./dialer.toml` applies. The
binary and the app window run on Windows, `windows\tcp-test.ps1` repeats the
TCP/TLS signalling suite (`tests/tcp_test.sh`) against that binary (100 checks,
with Opus, SRTP-over-TCP and the capture-source check reporting SKIP), and
`windows\integration-test.ps1`
covers the media paths end to end there against the fake PBX (signalling,
stereo recording, local transcription through `ai.transcribe_cmd`, H.264 in
both directions, and hold: a WAV stands in for the microphone, and the check
requires that no RTP leaves while held and that the peer is recorded as
silence until the resume), and drives `MagikDialer.exe` itself: it installs into a temp
folder with a stand-in ffmpeg download and uninstalls again, except on a
machine where the app is already installed. Microphone and speaker audio
through WASAPI still has not
been checked on real hardware, so treat local audio as untested.

## How it is put together

```
src/
  main.zig        arena allocator, entry point
  cli.zig         argv parsing, commands, interactive shell and call UI
  panel.zig       loopback HTTP server behind the panel page (ipc bridge)
  config.zig      typed config + validation
  toml.zig        small TOML subset parser
  sip.zig         SIP message parse/build, URIs, digest auth
  sdp.zig         SDP offer/answer
  rtp.zig         RTP header
  rtcp.zig        RTCP reports, loss/jitter/RTT accounting
  srtp.zig        SRTP (AES-CM + HMAC-SHA1) and SDES keys
  g711.zig        mu-law / A-law codecs
  codec.zig       codec abstraction and SDP mapping (G.711, G.722, Opus)
  g722.zig        runtime binding to spandsp G.722
  opus.zig        runtime binding to libopus
  transport.zig   TCP/TLS stream transport and SIP message framing
  audio.zig       frame conversion, jitter buffer, WAV writer
  video.zig       ffmpeg encode/decode, Annex-B splitting, RFC 6184
  endpoint.zig    registration, transactions, dialogs, media sessions/threads
  store.zig       JSON-lines history for calls and messages
  http.zig        JSON/multipart POST helper
  ai.zig          local transcription, API transcription, summarisation prompts
  util.zig        logging, time, paths
```

The signalling socket runs on its own thread: it answers in-dialog requests,
queues responses for the transaction layer, and pushes incoming calls,
messages and DTMF onto an event queue that the UI drains. Each call gets its own
RTP sockets and threads for capture, playback, recording, and optional video.

## Troubleshooting

| Symptom | Likely cause |
| --- | --- |
| `registration rejected: 403` | Wrong username/password, or the provider expects `auth_id` rather than `username` |
| `registration rejected: 404` | Wrong `server.host`/`domain`, or the account is not provisioned |
| No response to OPTIONS | UDP blocked or wrong port (many providers use 5060; some require 5080) |
| `TLS handshake failed` | Wrong port (5061), a self-signed certificate (`server.tls_verify = false`), or the server does not speak TLS |
| `signalling connection lost` over TCP/TLS | The PBX dropped the connection (idle timeout, restart, or network change). The dialer retries with backoff and re-registers; if it keeps happening, check the server's TCP idle timeout |
| Call connects but no audio | NAT: set `server.local_ip` to your LAN IP and forward the RTP ports; symmetric RTP latching helps outbound but not inbound |
| One-way audio | Microphone device missing (`pactl list short sources`) or the provider restricts RTP source ports |
| `call failed: incompatible media (SDP)` | Far end offered no codec this build supports (PCMU/PCMA/G.722/Opus) |
| No AI summary | `ai.enabled`, `ai.api_key` (or `ai.transcribe_cmd` for the transcript alone), or `storage.dir` not writable; check `voipdialer calls` for the recording path |
| Video window missing | `ffplay` not installed, or no display; set `video.display = false` to send only |

## Limitations (honest list)

- One signalling connection and at most two calls: an active one and one on
  hold behind it (call waiting). A third caller gets `486`, and there is no
  conferencing. Hold/resume and the session-timer refresh are sent as our own
  re-INVITE, and a re-INVITE *from the far end* is applied to whichever call
  it addresses, active or parked; only an offer that drops the codec the call
  settled on gets `488 Not Acceptable`. Hold is expressed only as
  `a=sendonly`/`a=sendrecv`, so music-on-hold from a PBX is not heard or
  recorded while the far end holds this side, and the peer we hold hears
  silence rather than music. Session timers are always driven from
  our side (we claim the refresher in both directions), and a transfer's
  progress is not followed: `Refer-Sub: false` means the final response to
  the `REFER` is the whole verdict, with no `NOTIFY` sipfrag reports.
- A SIP text is only as delivered as the server makes it. `200 OK` means the
  server handled the `MESSAGE`; `202 Accepted` (RFC 3261 21.3) only means it
  took it, and a PBX that cannot route the text - one with no SMS gateway for
  a PSTN number, or no message context for an extension - answers `202` and
  drops it. The dialer says so in its log rather than claiming delivery, but
  it cannot make a server deliver. On FreePBX/Asterisk the extension's
  **Message Context** (Advanced tab) decides where a text goes, and it falls
  back to the call context, whose dialplan only handles calls: set it to a
  context that calls `MessageSend`, or the text is accepted and discarded.
  Texting a PSTN number needs a provider that carries SIP `MESSAGE`, with the
  outbound side routed to that trunk. The log says which setting to change the
  first time a run sees a `202`, and `voipdialer sms <your own extension>
  test` is the quickest way to check a fix: on a server that delivers, that
  text comes back as an incoming message.
- No DNS SRV/NAPTR (A/AAAA only).
- A TCP/TLS reconnect re-registers and re-anchors an active call with a
  re-INVITE, and RTP keeps flowing because the media socket is separate. If
  the server ended the dialog when the connection dropped, its rejection of
  that re-INVITE is logged with the cause (`481` gone, `487` cancelled, `408`
  or a timeout) and the call is left up for the user to hang up.
- RTCP is audio-only and limited to SR/RR: `s` in a call shows loss, jitter
  and round trip time, wrapped in SRTCP when the call is encrypted, but there
  is no AVPF feedback (NACK/PLI/REMB) and the video stream has none.
- No ICE/STUN/TURN. SRTP is SDES-only (no DTLS-SRTP or re-keying) and leaves
  video unencrypted, so treat video as plain RTP.
- Opus is mono (stereo packets from the far end are rejected and played as
  silence); G.722 uses the 8 kHz interworking mode.
- Video is H.264 only and experimental; received video needs `ffplay`.
- Summaries still need an external chat API; only transcription can be local.
  `ai.transcribe_cmd` is generic in the careless sense (whatever it prints on
  stdout is the transcript). Speaker labels come from the two recording
  channels, not from the model: the sides are transcribed one after the other
  and joined as one block per side, the one that spoke first leading, with no
  word timestamps (`ai.split_turns` cuts them into turns instead, at one model
  run per turn). Talk time comes from 20 ms blocks above the speech floor, so
  it is time spent talking rather than words, and it is rounded to the second.
  With an open microphone the peer's voice arrives on the local channel too, so
  headphones or echo cancellation matter - the dialer warns when the two
  channels ended up identical. Two runs mean two passes over a call's length
  of audio, which on a laptop with `ggml-base.en` was about 6% slower than one
  pass over the mixed file. A local transcription runs on its own thread and
  is killed after `ai.transcribe_timeout_secs`, but a command still running
  when the process exits (`call` after hangup, `gui` or `daemon` on SIGTERM)
  is waited for, up to that timeout.
- Windows: the app and the console binary run, and `windows\integration-test.ps1`
  covers registration, calls, recorded audio and H.264 in both directions
  against the fake PBX, hold through the audio, a held call across a session
  timer refresh, a refused call ACKed before the refusal is retransmitted, a
  refresh refused `491` and retried, and call waiting with the parked call's
  re-INVITE applied. Microphone and speaker audio through WASAPI still has
  not been checked on real hardware and the default devices are always used,
  so treat local audio as untested.
- The panel page is a local web page guarded by a per-launch token in the
  printed URL, not by a login: whoever can read that URL can drive the dialer
  for as long as the process runs, so treat it as a capability, keep it out of
  screenshots and tickets, and do not expose the port.
