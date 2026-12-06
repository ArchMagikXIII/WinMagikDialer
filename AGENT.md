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

- `origin` — this fork, over HTTPS:
  <https://github.com/ArchMagikXIII/WinMagikDialer.git>
- `upstream` — the Linux version, over HTTPS:
  <https://github.com/ArchMagikXIII/MagikDialer.git>
- `main` — the only long-lived branch; it must always build and run on Windows.

Never push to `upstream`. Never force-push `main`.

## GitHub authentication

`gh` is logged in as **ArchMagikXIII** on this machine (keyring token with
`gist`, `read:org` and `repo` scopes) and `gh auth setup-git` installed the
credential helper, so `git push` and `gh` work over HTTPS without a token in
the shell. Verify with:

```powershell
gh auth status
git ls-remote origin HEAD
```

### SSH key (present, but not registered)

The Windows machine's key is at `%USERPROFILE%\.ssh\id_ed25519`, loaded in the
Windows OpenSSH Authentication Agent:

```text
ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOmOn5JSj3cnTPbLGcwTbkG9NM8D1vd6eP1Fj85ySztX magik@magikxiii
SHA256:qpokAw1mtUoyhADZ+CrUueEWY8higkW6ixDYts7dAVI (ED25519)
```

> Verified 2026-12-06: `ssh -T git@github.com` returns
> `Permission denied (publickey)`. This key is **not** one of the six keys on
> <https://github.com/settings/keys>, so `origin` must stay HTTPS until it is
> added. To switch to SSH later, with the key-management scope:
>
> ```powershell
> gh auth refresh -h github.com -s admin:public_key
> gh ssh-key add "$HOME\.ssh\id_ed25519.pub" --title "Windows MagikDialer"
> ssh -T git@github.com
> git remote set-url origin git@github.com:ArchMagikXIII/WinMagikDialer.git
> ```
>
> Do not log or commit the private key.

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
| `windows/VoIPDialerHost.cs` | Native WinForms window. Starts `voipdialer-backend.exe panel` hidden, waits for the tokenized loopback URL, hosts it in WebView2, and sends `quit` when the window closes. The token is parsed but redacted from the host log. |
| `windows/app.manifest` | Per-monitor DPI awareness and supported-OS declarations. |
| `windows/app.ico`, `windows/make-icon.ps1` | App/taskbar icon matching `packaging/voipdialer.svg`. |
| `windows/dialer.toml` | Starter config used when the repo has no `dialer.toml`: loopback and `register = false` so the app opens before a PBX is configured. |
| `gui/panel.html` | Cross-platform panel. The black theme and `?app=1` standalone layout are fork-specific; upstream logic, DOM ids and protocol handling must be preserved during merges. |
| `README.md` Windows section | Keep the Windows build/host documentation accurate when upstream edits nearby text. |
| `.gitignore` | `dist/` is ignored; the build output never goes into Git. |

## UI invariants

The Windows app should stay pure black, minimal and professional:

- Background `#000000`, near-black surfaces, hairline `#1b1b1f` borders.
- Teal accent `#14b8a6` (`#2dd4bf` on hover), white primary text.
- Tab labels stay at **13.5px** (and the active tab keeps its 2px teal
  underline).
- The dial pad fills the vertical space instead of leaving a gap under the Call
  button; keypad letters are part of the design.
- Browser mode keeps the 400x660 floating card. `?app=1` switches to the
  full-bleed `html.standalone` layout used by the native window.
- Keep the native title bar; do not replace it with custom window chrome.

## Build and test

Prerequisites: Zig 0.14.1, Windows 10/11, .NET Framework 4.x (`csc.exe`) and the
WebView2 runtime (ships with Edge). The build script also looks for Zig in
`%LOCALAPPDATA%\Programs\zig-x86_64-windows-0.14.1\zig.exe`.

```powershell
zig build test                  # core unit tests
zig build check-windows         # compile-only Windows cross-check
.\build-windows.ps1             # standalone app in dist\VoIPDialer
.\build-windows.ps1 -Run        # build and launch
```

Smoke test after any panel or host change:

- the window opens with the black UI, 13.5px tab labels and no browser chrome;
- the backend runs without a console window;
- closing the window leaves no `voipdialer-backend.exe` or `ipc` processes;
- `dist\VoIPDialer\dialer.toml` survives rebuilds.

## Windows-specific behaviour

- Plain `voipdialer gui` still falls back to the browser panel; the packaged
  app uses `voipdialer-backend.exe panel` plus WebView2.
- The host captures the full printed URL, including the per-launch
  `/<token>/` path, then appends `?app=1`; `gui/panel.html` uses that for the
  full-bleed standalone layout. The browser panel keeps the floating card.
  The host must never log the token: `LogLine` replaces it with
  `http://127.0.0.1:<port>/<token>/`.
- The panel only answers its own `Host` and same-origin requests. The host's
  `quit` POST needs no `Origin` header, but do not move the page or API off the
  token path; both are security boundaries upstream maintains.
- Audio uses WASAPI (`src/win_audio.zig`) and the default devices; config
  `capture_device`/`playback_device` are PipeWire/PulseAudio names and are
  ignored with a warning.
- Config precedence stays `--config`, `$VOIPDIALER_CONFIG`, `./dialer.toml`,
  then `%APPDATA%\voipdialer\dialer.toml`.
- The panel binds to `127.0.0.1` only. Do not change that to a public bind.
- `build-windows.ps1` compiles the host with the .NET Framework compiler; do
  not introduce a requirement for the .NET SDK.

## Upstream areas that need care

- `gui/panel.html` — upstream UI logic and fork-specific styling live in the
  same file. Re-apply the black theme and UI invariants if upstream rewrites
  the stylesheet or markup.
- `src/cli.zig` (`cmdGui`, `cmdPanel`, `cmdIpc`) — upstream may change the
  panel/IPC contract; keep the host's URL parsing and `quit` shutdown working.
- `src/panel.zig` — endpoint paths, the per-launch token URL and
  `VOIPDIALER_NO_BROWSER` must remain compatible with the host. If the URL
  shape changes, update the host regex and the redaction pattern together.
- `build.zig` — `check-windows` and native Windows builds must keep working.
- `README.md` — preserve the Windows section when upstream edits nearby text.

## Committing

- Use the repository's configured `user.name`/`user.email`; do not change
  global Git config.
- Fork-only changes: prefix `Windows: ...`.
- Upstream imports: prefix `Upstream sync: ...`.
- Keep `dist/`, `.zig-cache/`, `zig-out/`, `dialer.toml`, recordings and API
  keys out of commits.

## Sync log

| Date | Upstream commit | Notes |
| --- | --- | --- |
| 2026-12-06 | `28aae0d` | Fork created from MagikDialer `main`; added the standalone WebView2 host, black panel theme, Windows build script and this file. |
| 2026-12-06 | `373e612` | Merged call transfer, call waiting and RFC 4028 session timers. Core (`src/`), tests and QML came in unchanged; the panel gained the Swap button, transfer row and `waiting`/`parked` state without changing the black theme. `zig build test` and `zig build check-windows` pass, and the Windows app was rebuilt and relaunched. |
| 2026-12-06 | `8f401fe` | Merged the per-launch panel token (`4a4572e`), CI (`101d5c6`, `8f401fe`), and the docs/security/contributing files (`0bf8e0d`). The panel now serves under `/<token>/` with relative API calls; the host regex captures the token path, still appends `?app=1`, and redacts the token from `host.log`. |
