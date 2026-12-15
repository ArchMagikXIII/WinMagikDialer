# Android handoff

This repository is the desktop `voipdialer` tree. It has no Android project:
no `MainActivity`, `DialerService`, `AndroidManifest.xml`, `res/`, JNI glue,
Gradle files, APK, or `assets/dialer.toml` in any commit, branch or tag. The
newest version here is `0.2.5` (prepared), and the newest tag is `v0.2.4`.
The `0.2.20` Android sources are not recoverable from an APK; only the original
build tree can supply them.

The APK `voipdialer-0.2.20.apk` was audited to answer what can be answered.

## APK facts

| Property | Value |
| --- | --- |
| Package | `com.magikdialer.voipdialer` |
| versionName / versionCode | `0.2.20` / `20` |
| compileSdk | 35 |
| minSdk / targetSdk | 29 / 29 |
| ABI | `arm64-v8a` only |
| Native library | `lib/arm64-v8a/libvoipdialer.so`, 2.7 MB |
| JNI entry point | `Java_com_magikdialer_voipdialer_MainActivity_runNative` |
| Android Zig modules | `android_main`, `android_audio` (AAudio) |
| Java sources named in dex | `MainActivity.java`, `DialerService.java` |
| Zig version (binary string) | `0.14.1` |
| NDK | r27c (`27.2.12479018`) |
| NDK clang | 18.0.3 |
| Dex version | 039 |
| Signature | `CN=Android Debug` (v1 + v2 + v3), `debuggable=true` |
| Cleartext traffic | `usesCleartextTraffic=true` |
| Bundled asset | `assets/dialer.toml` with a live PBX, extension and password |

The JDK used for the Java/dex build is not recorded in the APK. The usual
requirement for compileSdk 35 is JDK 17 or newer, but that is not evidence of
what built `0.2.20`.

## What is missing to build it

The APK proves these exist somewhere but are not in this repository:

- `MainActivity.java` and `DialerService.java`, plus the manifest and any
  resources. The APK has a 40-byte `resources.arsc` and no `res/` files, so the
  label, permissions and theme are all declared in the manifest.
- `android_main.zig` (JNI entry, Java callbacks, fatal-signal tracing) and
  `android_audio.zig` (AAudio capture/render).
- The `build.zig` target that produces `libvoipdialer.so` for
  `aarch64-linux-android`, and the APK build/sign script.
- The keystore. The shipped APK uses the standard Android debug certificate,
  which is local to the machine that generated it. No release key exists here,
  so a rebuild starts a new signature and must be uninstalled/reinstalled.

## Answers to the four questions

1. **Toolchain:** Zig `0.14.1`, NDK r27c (`27.2.12479018`, clang 18.0.3),
   compileSdk 35, min/target SDK 29, dex 039. JDK cannot be determined from the
   binary.
2. **Signing:** the APK is debug-signed, not release-signed. There is no
   keystore in this repository to hand over. Treat future builds as
   uninstall/reinstall, or create a release keystore for `0.2.21` and keep it
   outside the repository.
3. **Not in the script:** only `arm64-v8a` is packaged, the APK is debuggable,
   cleartext is allowed for the PBX's HTTP phone book, and the live
   `assets/dialer.toml` was embedded at build time. The rest of the manual steps
   cannot be known without the build script.
4. **HTTP limit:** this tree already fixes the contacts case. `src/http.zig`
   defaults to 4 MiB, but `src/cli.zig` sets `contacts_response_max = 32 MiB`
   for both contact fetch paths, so a 5.2 MB directory is accepted. No
   `http.zig` change is needed; the caller must use that limit. The `0.2.20`
   binary is newer than this tree in Android-specific ways (AAudio, phone UI,
   volume controls, log tab), but those sources are not here.

## What the Android panel expects

The APK's `assets/gui/panel.html` is a phone build of `gui/panel.html`, not a
drop-in replacement for it. It speaks the same command vocabulary as the
desktop panel (`call`, `hangup`, `hold`, `swap`, `transfer`, `dtmf`, `sms`,
`thread`, `summary`, `transcript`, `sync`, `settings`, `contacts`, `probe`,
`record`, `redial`, `mute`, `answer`, `decline`), and adds an interface the
Android tree has to provide. Rebuilding it here would leave dead controls, so
the contract is recorded instead:

- A JavaScript interface named `Phone` on the WebView (`addJavascriptInterface`)
  with `unrestricted()` (is the app exempt from battery optimization),
  `tail()` (the dialer's recent console output, for the Log tab),
  `inCall(boolean)` (hold/release the phone's call audio mode), `speaker(boolean)`
  (earpiece or loudspeaker) and `openBatterySettings()`.
- Commands `mic <0-200>` and `speaker <0-200>` from the page, and `mic`,
  `speaker` and `loud` in the state the server returns. The desktop server has
  none of these; `grep` for `micvol` in `src/panel.zig` returns nothing.

That is the whole difference in practice: the phone layout, the two volume
sliders, the Log tab and the battery row. If a shared panel is ever wanted,
those two commands and three state fields are what `src/cli.zig` and
`src/panel.zig` would have to grow, and the desktop could drive them with
`pactl set-source-volume` and `pactl set-sink-volume`.

## Bundled configuration gate

`check-bundled-config.sh` rejects an APK whose `assets/dialer.toml` is not the
blank example. It does not carry a list of interesting keys: it parses the
asset and `dialer.toml.example` the same way and reports every key whose value
differs, plus every key the example does not have. A list would miss the key
nobody thought of, which is how a password ships. Formatting is ignored
(comments, blank lines, CRLF, order), and only key names are printed, never
values.

```bash
bash packaging/android/check-bundled-config.sh voipdialer-0.2.20.apk
```

On the `0.2.20` APK that reports 15 keys, including `server.host`,
`account.password`, `account.caller_id`, `audio.codec` and `contacts.url`.

`test-check-bundled-config.sh` checks the gate itself: it builds APKs in a temp
directory (only `python3` is needed, an APK is a zip) carrying the example, the
same settings reformatted, a filled-in config, a key the example does not have
and a changed default, then asserts which pass, that failures name their keys,
and that no configured value reaches the output. CI runs it, so the gate keeps
working even though no APK is built there.

```bash
bash packaging/android/test-check-bundled-config.sh
```

The released `0.2.20` APK fails this gate. The live password is the immediate
problem, and rotating it is the only mitigation until a rebuild; the APK itself
cannot be edited and re-signed here because neither the source nor a signing key
is available.
