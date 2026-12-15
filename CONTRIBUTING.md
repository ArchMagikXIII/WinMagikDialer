# Contributing

Thanks for taking a look. This is a small project with a narrow set of rules,
and they exist so the binary stays one file you can copy onto a box and run.

## Building

Zig 0.14.x, nothing else:

```bash
zig build                        # binary at zig-out/bin/voipdialer
zig build -Doptimize=ReleaseSafe # the build install.sh uses
```

The repository may ship a toolchain in `.toolchain/zig` (used by the test
scripts); the scripts fall back to `zig` on `PATH` when it is not there.

Rules the build depends on:

- **No third-party Zig packages.** `build.zig` has no dependencies, and adding
  one needs a very good reason.
- **Optional codecs are `dlopen`ed at runtime** (`src/opus.zig`, `src/g722.zig`),
  so the build needs libc but no codec development packages.
- **Keep the Windows cross-build working.** `zig build check-windows` compiles
  `src/main.zig` for `x86_64-windows-gnu`; platform-specific code belongs
  behind an explicit `builtin.os.tag` guard, with the other branch written out
  rather than stubbed away.

## Testing

```bash
zig build test                 # 141 unit tests
bash tests/integration_test.sh # 139 end-to-end checks over UDP
bash tests/tcp_test.sh         # 124 checks over TCP, TLS, Opus, SRTP, reconnect
                               # (4 skip when there is no capture source)
bash tests/panel_test.sh       # 88 checks against the browser panel's HTTP API
bash tests/gui_smoke.sh        # 20 checks that click, type and place a call (needs a desktop)
bash tests/installed_panel_test.sh # 11 checks on the installed panel (needs both)
node tests/panel_js_test.js    # 157 checks on the browser page's script
node tests/panel_browser_test.js # 24 checks on that page in real Chromium, including a call placed from the pad
node tests/qml_js_test.js      # 184 checks on the QML panel's script
zig build check-windows
```

The same list runs in CI (`.github/workflows/ci.yml`) on every push and pull
request; the two panel suites skip themselves without a desktop session and
the tools they need, so a green CI run does not cover the panel's look or its
clicks.

Test conventions:

- Bash and Python only, with no packages beyond the standard library. The fake
  SIP servers (`tests/fake_sip_server.py`, `tests/fake_sip_tcp.py`) are the
  peers, not mocks: they parse real SIP, verify digest authentication, answer
  with SDP and stream RTP.
- One line per check, printed by the `check` helper, and a final count. A test
  that needs a tool that is not installed prints `SKIP` and does not fail.
- Each suite takes its own ports; reusing one leaves a server that fails with
  `Address already in use` and hides the real result.
- When you fix a bug, add the check that would have caught it rather than only
  changing the code.
- Do not stop a fake server with `pkill -f fake_sip_server.py`: the pattern
  matches the shell command itself. `pkill -f 'fake_sip_[s]erver.py'` matches
  only the server.

## Style

- `zig fmt --check build.zig src/` must pass; run `zig fmt src/` before
  committing.
- Comments explain why, not what. A short block at the top of a module says what
  the file is for and where the protocol comes from (an RFC number, a provider's
  quirk); a comment inside a function explains a decision that is not obvious
  from the code.
- Errors are reported through `util.err` with a message a user can act on, not
  an error name alone.
- Warnings are printed by `util.warn`; nothing is silently dropped.
- Keep `README.md` and `NOTES.md` in sync with the behaviour: features, commands,
  test counts, and the limitations list. A limitation that stops being true is a
  bug in the docs.
- New settings go in `config.zig` with a default, validation, a commented entry
  in `dialer.toml.example`, and a row in the README's config tables (and in the
  panel's Setup tab when a user would want to change it).

## Commits and pull requests

Commit messages are one imperative sentence, sentence case, no prefix:
`Add call transfer, call waiting and session timers`. Say why the change was
made in the body when the title does not make it obvious.

A pull request should say what changed, why, and what you ran. The checklist:

- [ ] `zig fmt --check build.zig src/`
- [ ] `zig build test`
- [ ] `zig build check-windows`
- [ ] the end-to-end suites for the area you touched
- [ ] `README.md`/`NOTES.md` updated if behaviour or features changed

## Reporting bugs

Include `voipdialer version`, `voipdialer doctor` output, the platform, the SIP
server or provider you are talking to, and the steps to reproduce. For a call
problem, say whether it was UDP, TCP or TLS, which codec was negotiated (`s` in
a call shows it), and whether SRTP was on. Security issues go to
[SECURITY.md](SECURITY.md), not the public issue tracker.
