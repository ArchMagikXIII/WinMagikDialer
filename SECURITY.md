# Security policy

## Supported versions

The project is pre-1.0 and versioned by the single number `voipdialer version`
currently reports (`0.1.0`). Fixes land on `main`; there are no maintenance
branches, so run a build from `main` (or a commit you can name) when reporting.

## Reporting a vulnerability

Please **do not open a public issue**. Use GitHub's private reporting instead:

1. Open <https://github.com/ArchMagikXIII/MagikDialer>.
2. Choose **Security** → **Report a vulnerability**.
3. Describe the problem, the version or commit, the platform, and — if you can —
   a minimal reproduction (a config snippet, a packet capture, or the commands
   you ran).

You will get an acknowledgement as soon as the report is seen, and a fix or a
written explanation of why it is not one. This is a spare-time project, so no
fixed response window is promised; a report that includes a reproduction is
answered much faster than one that does not.

## Scope

In scope:

- The `voipdialer` binary: signalling, SDP negotiation, RTP/SRTP, the panel and
  its HTTP API, config parsing, the message and contact stores.
- The shipped GUI files (`gui/shell.qml`, `gui/panel.html`) and `install.sh`.

Out of scope, or expected behaviour rather than a vulnerability:

- The browser panel is a local control channel guarded by a per-launch token in
  the printed URL. The token is a capability: anyone who reads it (a screenshot,
  a shell history, a process listing of the dialer's own output) can drive the
  dialer. Treat it like a password, and do not expose the port.
- Audio is plain RTP unless `audio.srtp = true`; video is never encrypted. An
  unencrypted call being readable on the network is the documented default.
- `server.tls_verify = false` and `contacts.tls_verify = false` accept any
  certificate, which is what a self-signed PBX web UI needs.
- `dialer.toml` contains the SIP password and is written `0600`; a config file
  made world-readable by hand is outside the dialer's control.
- The test-only servers in `tests/` (fake PBX, throwaway TLS certificate).
- A SIP server or provider that mishandles messages the dialer sends correctly.

## What the dialer does with secrets

- The SIP password is read from `dialer.toml` (or `voipdialer init`) and only
  ever used to compute digest responses; it is not logged.
- The AI summary sends the recording to the configured `ai.base_url`, and the
  contacts sync fetches `contacts.url`; both are off unless configured.
- No telemetry, analytics or update check: nothing leaves the machine except SIP
  to the configured server, the optional AI request, and the optional contacts
  download.
