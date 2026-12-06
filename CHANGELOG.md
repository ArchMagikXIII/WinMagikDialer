# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project aims
to follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

`voipdialer version` reports `0.1.0`. Nothing is tagged yet, so everything below
is unreleased: the section will be renamed to `0.1.0` when the first tag is cut.

## [Unreleased]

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
