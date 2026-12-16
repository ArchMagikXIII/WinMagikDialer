# End-to-end test for Windows: runs zig-out\bin\voipdialer.exe against
# tests\fake_sip_server.py, the same way tests\integration_test.sh does on Linux.
#
# It covers registration and digest auth, SMS, an outgoing call with RTP, the
# recording (stereo, transcribed with ai.transcribe_cmd), a two-sided call whose
# microphone is a WAV (`ai.split_turns` and the `turns: N` line it produces),
# inbox and history,
# SRTP, an incoming call, video in both
# directions, CANCEL, outbound-proxy routing, IPC save-settings, a call cancelled
# while it rings and a 202 text arriving as not delivered, transfer, call
# waiting (including the parked call's re-INVITE), hold with the peer silenced
# and outgoing RTP stopped, a session timer refreshed while held, a refused
# call ACKed over UDP, a 491 refresh retried, reading a stored transcript back
# (`transcript <id|last>`, and a piped burst of `ipc` commands that used to be
# dropped), the daemon, a busy `local_port` for every command that binds it, the
# panel's video notice and its
# ffmpeg download, the single-file installer, the microphone probe behind the
# Setup tab's `test mic` button, `doctor --json`, and the timed `--transcribe`
# probe. Each scenario gets its own
# temp directory and port.
#
# Windows has no SIGTERM for a native process: the daemon stops on Ctrl+Break,
# which daemon-stop.py sends because the event has to go to a process group.
#
# The video checks need ffmpeg, on PATH or bundled in dist\VoIPDialer (which
# this script puts on PATH, so the dialer under test finds it too), and are
# skipped without one; the receive side decodes with ffplay on SDL's dummy video
# driver, so no window opens.
#
# Usage: .\windows\integration-test.ps1 [-SkipBuild] [-Only core] [-Installer <exe>]

[CmdletBinding()]
param(
    [switch]$SkipBuild,
    [string]$Only = '',
    # The installer to round-trip; CI passes the copy it just built.
    [string]$Installer = ''
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$bin = Join-Path $root 'zig-out\bin\voipdialer.exe'
$serverScript = Join-Path $root 'tests\fake_sip_server.py'
$tmp = Join-Path $env:TEMP 'voipdialer-integration'
$rmsScript = Join-Path $tmp 'wav_rms.py'
$stereoScript = Join-Path $tmp 'wav_stereo.py'

$script:passed = 0
$script:failed = 0
$script:skipped = 0
$script:servers = @()

function Pass([string]$message) {
    Write-Host "  PASS  $message" -ForegroundColor Green
    $script:passed++
}

function Fail([string]$message) {
    Write-Host "  FAIL  $message" -ForegroundColor Red
    $script:failed++
}

function Skip([string]$message) {
    Write-Host "  SKIP  $message" -ForegroundColor Yellow
    $script:skipped++
}

function Check([bool]$condition, [string]$message) {
    if ($condition) { Pass $message } else { Fail $message }
}

function Test-Log([string]$path, [string]$text) {
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    return [bool](Select-String -LiteralPath $path -SimpleMatch -Pattern $text -Quiet -ErrorAction SilentlyContinue)
}

function Test-LogRegex([string]$path, [string]$pattern) {
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    return [bool](Select-String -LiteralPath $path -Pattern $pattern -Quiet -ErrorAction SilentlyContinue)
}

function Get-LogCount([string]$path, [string]$text) {
    if (-not (Test-Path -LiteralPath $path)) { return 0 }
    return @(Select-String -LiteralPath $path -SimpleMatch -Pattern $text -ErrorAction SilentlyContinue).Count
}

function Get-Zig {
    $command = Get-Command zig -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return Join-Path $env:LOCALAPPDATA 'Programs\zig-x86_64-windows-0.14.1\zig.exe'
}

function Get-Python {
    # Prefer a full install: the Microsoft Store alias on PATH is a stub that
    # cannot run a script (it prints "Python was not found").
    $known = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python313\python.exe'
    if (Test-Path -LiteralPath $known) { return $known }
    $command = Get-Command python -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    throw 'python is required to run tests\fake_sip_server.py'
}

function New-DialerConfig {
    param(
        [string]$Path,
        [int]$Port,
        [int]$LocalPort,
        [string]$DataDir,
        [bool]$Record = $false,
        [bool]$Srtp = $false,
        [bool]$AutoAnswer = $false,
        [int]$RingTimeout = 8,
        [bool]$Video = $false,
        [bool]$VideoDisplay = $false,
        [string]$ServerHost = '127.0.0.1',
        [string]$Proxy = '',
        [bool]$Register = $true,
        [string]$TranscribeCmd = '',
        [string]$Transport = '',
        [bool]$SplitTurns = $false,
        [bool]$Capture = $false,
        [string]$CallerId = '',
        [string]$Username = '1001',
        [string]$Number = ''
    )

    $accountNumber = if ($Number) { $Number } else { $Username }
    $data = $DataDir -replace '\\', '/'
    $registerText = if ($Register) { 'true' } else { 'false' }
    $autoText = if ($AutoAnswer) { 'true' } else { 'false' }
    $recordText = if ($Record) { 'true' } else { 'false' }
    $captureText = if ($Capture) { 'true' } else { 'false' }
    $aiText = if ($TranscribeCmd) { 'true' } else { 'false' }

    $lines = @(
        '[server]'
        "host = `"$ServerHost`""
        "port = $Port"
        "local_port = $LocalPort"
        "register = $registerText"
        'expiry = 60'
        'keepalive_secs = 30'
        'ring_timeout_secs = 10'
    )
    if ($Proxy) { $lines += "outbound_proxy = `"$Proxy`"" }
    if ($Transport) { $lines += "transport = `"$Transport`"" }
    $lines += @(
        ''
        '[account]'
        "username = `"$Username`""
        'password = "secret"'
        'display_name = "Test Phone"'
        "number = `"$accountNumber`""
    )
    if ($CallerId) { $lines += "caller_id = `"$CallerId`"" }
    $lines += @(
        ''
        '[audio]'
        'enabled = true'
        "capture = $captureText"
        'playback = false'
        "record = $recordText"
    )
    if ($Srtp) { $lines += 'srtp = true' }
    $lines += @(
        ''
        '[ai]'
        "enabled = $aiText"
    )
    if ($TranscribeCmd) { $lines += "transcribe_cmd = `"$TranscribeCmd`"" }
    if ($SplitTurns) { $lines += 'split_turns = true' }
    $lines += @(
        ''
        '[dial]'
        "ring_timeout_secs = $RingTimeout"
        "auto_answer = $autoText"
    )
    if ($Video) {
        $display = if ($VideoDisplay) { 'true' } else { 'false' }
        $lines += @(
            ''
            '[video]'
            'enabled = true'
            'source = "testsrc"'
            "display = $display"
            'width = 320'
            'height = 240'
            'fps = 10'
        )
    }
    $lines += @('', '[storage]', "dir = `"$data`"")
    Set-Content -LiteralPath $Path -Value $lines -Encoding ascii
}

function Start-FakeServer {
    param(
        [int]$Port,
        [string]$LogPath,
        [hashtable]$Environment = @{}
    )

    # `SetEnvironmentVariable(key, $null)` deletes the variable in Windows
    # PowerShell 5.1 but leaves it set to "" in PowerShell 7, which is what CI
    # runs, so a variable is removed rather than blanked and an empty value
    # means "not set".
    $saved = @{}
    foreach ($key in $Environment.Keys) {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key)
        Remove-Item -LiteralPath "Env:$key" -ErrorAction SilentlyContinue
        $value = [string]$Environment[$key]
        if ($value) { [Environment]::SetEnvironmentVariable($key, $value) }
    }
    try {
        $process = Start-Process -FilePath (Get-Python) `
            -ArgumentList @($serverScript, $Port) `
            -NoNewWindow -PassThru `
            -RedirectStandardOutput $LogPath `
            -RedirectStandardError "$LogPath.err"
    } finally {
        foreach ($key in $Environment.Keys) {
            Remove-Item -LiteralPath "Env:$key" -ErrorAction SilentlyContinue
            if ($saved[$key]) { [Environment]::SetEnvironmentVariable($key, [string]$saved[$key]) }
        }
    }
    $script:servers += $process
    Start-Sleep -Milliseconds 800
    return $process
}

function Stop-FakeServer([System.Diagnostics.Process]$Process) {
    if ($Process -and -not $Process.HasExited) {
        try { $Process.Kill() } catch {}
    }
}

# Runs a command without stdin and returns its exit code; stdout and stderr
# both land in $LogPath.
function Invoke-Cli {
    param([string]$LogPath, [string[]]$Arguments = @())

    if (Test-Path -LiteralPath $LogPath) { Remove-Item -LiteralPath $LogPath -Force }
    $process = Start-Process -FilePath $bin -ArgumentList $Arguments -NoNewWindow -PassThru -Wait `
        -RedirectStandardOutput $LogPath -RedirectStandardError "$LogPath.err"
    if (Test-Path -LiteralPath "$LogPath.err") {
        $errorText = Get-Content -LiteralPath "$LogPath.err" -Raw -ErrorAction SilentlyContinue
        if ($errorText) { Add-Content -LiteralPath $LogPath -Value $errorText }
    }
    return $process.ExitCode
}

# Polls a condition every 100 ms until it holds or the deadline passes.
function Wait-Until {
    param([scriptblock]$Condition, [int]$TimeoutMs = 20000)
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ($true) {
        if (& $Condition) { return $true }
        if ([DateTime]::UtcNow -ge $deadline) { return $false }
        Start-Sleep -Milliseconds 100
    }
}

# Waits for a line in the fake server's log, which it flushes as it writes.
function Wait-ServerLog {
    param([string]$Path, [string]$Pattern, [int]$TimeoutMs = 20000)
    return (Wait-Until -TimeoutMs $TimeoutMs -Condition {
            if (-not (Test-Path -LiteralPath $Path)) { return $false }
            $text = Get-Content -LiteralPath $Path -Raw -ErrorAction SilentlyContinue
            return [bool]($text -and $text -match $Pattern)
        })
}

# Feeds keystrokes with delays, like `( sleep 3; echo s ) | voipdialer call`.
# The script is a list of hashtables: @{ DelayMs = 3000; Line = 's' }.
#
# A fixed sleep assumes the machine keeps up, which a loaded CI runner does not
# always do: here a call connects in a second, there it can take five, and a key
# sent too early is read as "no call" (answering nothing, hanging up nothing)
# instead of waiting. So a step can name a line to wait for in the fake server's
# log before its own delay: `WaitFile` and `WaitFilePattern`, with `TimeoutMs`
# as the longest it will wait (the default is 20 s). The log is the right place
# to look because it records what the client actually put on the wire - the
# INVITE answered, the hold accepted, the parked call re-INVITEd. A step whose
# line never arrives sends its key anyway after the timeout, so a real product
# bug still fails a check rather than hanging the suite.
function Invoke-Interactive {
    param(
        [string]$LogPath,
        [string[]]$Arguments,
        [object[]]$Script,
        [int]$TimeoutSeconds = 60,
        # Closes stdin after the script, like a pipe that is written at once:
        # the run has to finish on EOF with nothing left queued.
        [switch]$CloseStdin
    )

    $quoted = @($Arguments | ForEach-Object { if ($_ -match '\s') { "`"$_`"" } else { $_ } })
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $bin
    $info.Arguments = $quoted -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true

    $process = [System.Diagnostics.Process]::Start($info)
    $out = $process.StandardOutput.ReadToEndAsync()
    $err = $process.StandardError.ReadToEndAsync()

    foreach ($step in $Script) {
        if ($step.WaitFile -and $step.WaitFilePattern) {
            $timeout = if ($step.TimeoutMs) { [int]$step.TimeoutMs } else { 20000 }
            if (-not (Wait-ServerLog -Path $step.WaitFile -Pattern $step.WaitFilePattern -TimeoutMs $timeout)) {
                Write-Host "  [harness] $($step.WaitFile) never showed '$($step.WaitFilePattern)' in $timeout ms; sending '$($step.Line)' anyway"
            }
        }
        if ($step.DelayMs) { Start-Sleep -Milliseconds $step.DelayMs }
        if ($null -ne $step.Line) {
            $process.StandardInput.WriteLine([string]$step.Line)
            $process.StandardInput.Flush()
        }
    }

    if ($CloseStdin) { $process.StandardInput.Close() }

    $timedOut = -not $process.WaitForExit($TimeoutSeconds * 1000)
    if ($timedOut) {
        try { $process.Kill() } catch {}
        try { $process.WaitForExit(5000) | Out-Null } catch {}
    }
    $text = $out.Result + $err.Result
    Set-Content -LiteralPath $LogPath -Value $text -Encoding UTF8
    return @{ ExitCode = $process.ExitCode; TimedOut = $timedOut }
}

# Runs the daemon for a while, then stops it the way a console user does, with
# Ctrl+Break, and returns its exit code. Windows has no SIGTERM, and a console
# control event can only reach a process group, which is why the helper is a
# Python script: PowerShell can neither create the group nor send the event.
function Invoke-Daemon {
    param(
        [string]$Config,
        [string]$LogPath,
        [double]$Seconds
    )

    if (Test-Path -LiteralPath $LogPath) { Remove-Item -LiteralPath $LogPath -Force }
    $helper = Join-Path $PSScriptRoot 'daemon-stop.py'
    $output = & (Get-Python) $helper $LogPath $Seconds $bin '--config' $Config 'daemon' 2>&1
    $code = $LASTEXITCODE
    if ($output) { Add-Content -LiteralPath $LogPath -Value ($output -join "`n") }
    return @{ ExitCode = $code; Output = $output }
}

function New-ScenarioDir([string]$Name) {
    $dir = Join-Path $tmp $Name
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return $dir
}

function Get-FirstRecording([string]$DataDir) {
    $recordings = Join-Path $DataDir 'recordings'
    if (-not (Test-Path -LiteralPath $recordings)) { return $null }
    $file = Get-ChildItem -LiteralPath $recordings -Filter '*.wav' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $file) { return $null }
    return $file.FullName
}

function Test-RecordingTone([string]$WavPath, [string]$Label) {
    if (-not $WavPath -or -not (Test-Path -LiteralPath $WavPath)) {
        Check $false "$Label - no recording file"
        return
    }
    $size = (Get-Item -LiteralPath $WavPath).Length
    Check ($size -gt 2000) "$Label written ($([System.IO.Path]::GetFileName($WavPath)), $size bytes)"
    $code = 1
    try {
        $python = Get-Python
        & $python $rmsScript $WavPath
        $code = $LASTEXITCODE
    } catch {}
    Check ($code -eq 0) "$Label contains the received tone"
}

function Test-Scenario([string]$Name) {
    if ($Only -and $Name -notlike $Only) { return $false }
    Write-Host "`n== $Name =="
    return $true
}

# --- setup -----------------------------------------------------------------

if (-not $SkipBuild) {
    Write-Host '== building =='
    $zigPath = Get-Zig
    if (-not (Test-Path -LiteralPath $zigPath) -and -not (Get-Command zig -ErrorAction SilentlyContinue)) {
        throw "zig not found (looked for $zigPath)"
    }
    Push-Location $root
    try {
        & $zigPath build
        if ($LASTEXITCODE -ne 0) { throw 'zig build failed' }
    } finally {
        Pop-Location
    }
}

if (-not (Test-Path -LiteralPath $bin)) { throw "missing $bin - run build-windows.ps1 or drop -SkipBuild" }
if (-not (Test-Path -LiteralPath $serverScript)) { throw "missing $serverScript" }

# build-windows.ps1 copies ffmpeg.exe and ffplay.exe into the app folder, not
# beside the backend this script runs, so put that folder on PATH: the dialer
# then finds the bundled copies the same way it does when installed.
$bundledTools = Join-Path $root 'dist\VoIPDialer'
if (Test-Path -LiteralPath (Join-Path $bundledTools 'ffmpeg.exe')) {
    $env:PATH = (Get-Item -LiteralPath $bundledTools).FullName + ';' + $env:PATH
}

# The transcriber checks write `python <script> {wav}` as `ai.transcribe_cmd`,
# and the dialer runs that by name, inheriting this PATH. When `python` is only
# the Microsoft Store alias it prints "Python was not found" and every
# transcription check fails, so the interpreter this script found goes first.
$env:PATH = (Split-Path -Parent (Get-Python)) + ';' + $env:PATH

Get-Process -Name 'voipdialer' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

$rms = @'
import struct, sys, wave

w = wave.open(sys.argv[1])
frames = w.readframes(w.getnframes())
samples = struct.unpack("<%dh" % (len(frames) // 2), frames)
rms = (sum(s * s for s in samples) / max(len(samples), 1)) ** 0.5
print("  recording rms=%.0f frames=%d" % (rms, len(samples)))
sys.exit(0 if rms > 300 else 1)
'@
Set-Content -LiteralPath $rmsScript -Value $rms -Encoding ascii

$stereo = @'
import struct, sys, wave

w = wave.open(sys.argv[1])
frames = w.readframes(w.getnframes())
samples = struct.unpack("<%dh" % (len(frames) // 2), frames)
left = max((abs(s) for s in samples[0::2]), default=0)
right = max((abs(s) for s in samples[1::2]), default=0)
print("  channels=%d left peak=%d right peak=%d" % (w.getnchannels(), left, right))
sys.exit(0 if w.getnchannels() == 2 and right > 300 else 1)
'@
Set-Content -LiteralPath $stereoScript -Value $stereo -Encoding ascii

# A held call has to write the peer's incoming tone as silence for the length
# of the hold, then carry on recording it. The right channel holds the peer.
$holdScript = Join-Path $tmp 'wav_hold_silence.py'
$silence = @'
import struct, sys, wave

w = wave.open(sys.argv[1])
if w.getnchannels() != 2:
    print("  not stereo")
    sys.exit(1)
rate = w.getframerate()
frames = w.readframes(w.getnframes())
samples = struct.unpack("<%dh" % (len(frames) // 2), frames)
peer = samples[1::2]
block = max(rate // 10, 1)
peaks = [max(abs(s) for s in peer[i:i + block]) for i in range(0, len(peer) - block + 1, block)]
best_start, best_len, run = 0, 0, 0
for i, p in enumerate(peaks):
    run = run + 1 if p < 100 else 0
    if run > best_len:
        best_start, best_len = i - run + 1, run
before = any(p > 1000 for p in peaks[:best_start])
after = any(p > 1000 for p in peaks[best_start + best_len:])
print("  peer blocks=%d longest silence=%.1fs at %.1fs tone before=%s after=%s"
      % (len(peaks), best_len / 10, best_start / 10, before, after))
sys.exit(0 if best_len >= 10 and before and after else 1)
'@
Set-Content -LiteralPath $holdScript -Value $silence -Encoding ascii

try {
    # --- registration, sms, call, recording, inbox, history -----------------
    if (Test-Scenario 'core') {
        $dir = New-ScenarioDir 'core'
        $cfg = Join-Path $dir 'dialer.toml'
        $data = Join-Path $dir 'data'
        # A stand-in local model: same shape as `whisper-cli ... {wav}`, but its
        # stdout is fixed so the stored transcript is easy to check.
        $transcriber = Join-Path $dir 'transcribe.py'
        Set-Content -LiteralPath $transcriber -Value 'print("a recorded call")' -Encoding ascii
        $transcriberPath = $transcriber.Replace('\', '/')
        New-DialerConfig -Path $cfg -Port 25060 -LocalPort 25070 -DataDir $data -Record $true `
            -TranscribeCmd "python $transcriberPath {wav}"
        $server = Start-FakeServer -Port 25060 -LogPath (Join-Path $dir 'server.log')

        Write-Host '-- register'
        $code = Invoke-Cli -LogPath (Join-Path $dir 'register.log') -Arguments @('--config', $cfg, 'register')
        Check ($code -eq 0) 'registration succeeds'
        Check (Test-Log (Join-Path $dir 'server.log') 'digest check: ok') 'digest auth verified by server'

        Write-Host '-- outbound sms'
        $code = Invoke-Cli -LogPath (Join-Path $dir 'sms.log') -Arguments @('--config', $cfg, 'sms', '1002', 'hello from the dialer')
        Check ($code -eq 0) 'sms command succeeds'
        $null = Invoke-Cli -LogPath (Join-Path $dir 'sms2.log') -Arguments @('--config', $cfg, 'sms', '1002', 'second line')
        Start-Sleep -Milliseconds 400
        Check (Test-Log (Join-Path $dir 'server.log') 'MESSAGE received: hello from the dialer') 'server received the sms'

        Write-Host '-- outbound call with RTP'
        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ WaitFile = (Join-Path $dir 'server.log'); WaitFilePattern = 'INVITE answered'; TimeoutMs = 20000; DelayMs = 3000; Line = 's' },
            @{ DelayMs = 1000; Line = 'h' }
        )
        Check ($run.ExitCode -eq 0) 'call command exits cleanly'
        Check (Test-Log (Join-Path $dir 'server.log') 'INVITE answered') 'server answered the invite'
        Check (Test-Log $callLog 'call connected') 'dialer reports a connected call'
        Check (Test-Log (Join-Path $dir 'server.log') 'BYE') 'dialer sent BYE on hangup'
        Check (Test-Log (Join-Path $dir 'server.log') 'RTCP RR from client') 'dialer sends RTCP receiver reports'
        Check (Test-LogRegex $callLog 'media: +in [1-9][0-9]* out 0 lost 1 jitter [0-9]+ ms rtt unknown') 'status shows the RTCP media statistics'

        Start-Sleep -Milliseconds 800
        Test-RecordingTone (Get-FirstRecording $data) 'call recording'

        Write-Host '-- stereo recording and local transcription'
        $wav = Get-FirstRecording $data
        $code = 1
        try {
            & (Get-Python) $stereoScript $wav
            $code = $LASTEXITCODE
        } catch {}
        Check ($code -eq 0) 'the recording is stereo, with the peer on the right channel'
        Check (Test-Log (Join-Path $data 'calls.jsonl') '"transcript":"a recorded call"') `
            'hangup transcribed the recording with ai.transcribe_cmd'
        Check (Test-Log $callLog 'call transcript saved (no ai.api_key') `
            'no api key: transcript stored, summary skipped'
        $leftovers = @(Get-ChildItem -LiteralPath (Join-Path $data 'recordings') -File -ErrorAction SilentlyContinue).Count
        Check ($leftovers -eq 1) 'the channel copies are cleaned up after transcription'

        # Opt-in `ai.split_turns`: the recording is cut at each side's own
        # silences and the transcriber runs once per turn. A runner has no
        # audio endpoint, so a WAV stands in for the microphone through
        # `VOIPDIALER_CAPTURE_WAV`: two 600 ms bursts of 660 Hz with half a
        # second of quiet between them are two turns, and the server's
        # continuous 440 Hz tone is a third on the peer side.
        Write-Host '-- turns interleaved by silence'
        $micScript = Join-Path $dir 'microphone.py'
        $micText = @'
import math, struct, sys, wave

w = wave.open(sys.argv[1], "wb")
w.setnchannels(1)
w.setsampwidth(2)
w.setframerate(8000)
frames = bytearray()
for ms in range(8000):
    loud = 400 <= ms < 1000 or 1500 <= ms < 2100
    for n in range(8):
        t = ms * 8 + n
        sample = int(6000 * math.sin(2 * math.pi * 660 * t / 8000)) if loud else 0
        frames += struct.pack("<h", sample)
w.writeframes(bytes(frames))
w.close()
'@
        Set-Content -LiteralPath $micScript -Value $micText -Encoding ascii
        $micWav = Join-Path $dir 'microphone.wav'
        & (Get-Python) $micScript $micWav
        Check ((Test-Path -LiteralPath $micWav) -and ((Get-Item -LiteralPath $micWav).Length -gt 100000)) 'a WAV stands in for the microphone'

        $turnModel = Join-Path $dir 'turns.py'
        $turnScript = @'
import os, sys
name = os.path.basename(sys.argv[1])
if ".turn." in name:
    print("turn " + name.rsplit(".", 2)[1], end="")
else:
    print("one block", end="")
'@
        Set-Content -LiteralPath $turnModel -Value $turnScript -Encoding ascii
        $turnCfg = Join-Path $dir 'dialer-turns.toml'
        $turnModelPath = $turnModel.Replace('\', '/')
        New-DialerConfig -Path $turnCfg -Port 25060 -LocalPort 25072 -DataDir (Join-Path $dir 'turns-data') `
            -Record $true -SplitTurns $true -Capture $true -TranscribeCmd "python $turnModelPath {wav}"
        $turnLog = Join-Path $dir 'call-turns.log'
        $savedCaptureWav = $env:VOIPDIALER_CAPTURE_WAV
        try {
            $env:VOIPDIALER_CAPTURE_WAV = $micWav
            $run = Invoke-Interactive -LogPath $turnLog -Arguments @('--config', $turnCfg, 'call', '1002') -Script @(
                @{ WaitFile = (Join-Path $dir 'server.log'); WaitFilePattern = 'INVITE answered'; TimeoutMs = 20000; DelayMs = 3000; Line = 's' },
                @{ DelayMs = 1000; Line = 'h' }
            )
        } finally {
            $env:VOIPDIALER_CAPTURE_WAV = $savedCaptureWav
        }
        Check ($run.ExitCode -eq 0) 'the split-turns call exits cleanly'
        Check (Test-Log $turnLog 'microphone: reading') 'the call reads its microphone from the WAV'
        Start-Sleep -Milliseconds 800
        $turnCalls = Join-Path $dir 'turns-data\calls.jsonl'
        Check (-not (Test-Log $turnCalls '"transcript":"one block"')) 'a two-sided call is cut into turns, not one block'
        $turnText = [string](Get-Content -LiteralPath $turnCalls -Raw -ErrorAction SilentlyContinue)
        Check (([regex]::Matches($turnText, 'Me: turn')).Count -eq 2) 'both microphone bursts are transcribed as Me'
        Check (([regex]::Matches($turnText, 'Peer: turn')).Count -eq 1) 'the peer tone is a single Peer turn'
        $turnDir = Join-Path $dir 'turns-data\recordings'
        $turnWavs = @(Get-ChildItem -LiteralPath $turnDir -Filter '*.turn.*.wav' -File -ErrorAction SilentlyContinue).Count
        Check ($turnWavs -eq 0) 'the turn WAVs are scratch, not recordings'
        $turnList = Join-Path $dir 'calls-turns.log'
        $code = Invoke-Cli -LogPath $turnList -Arguments @('--config', $turnCfg, 'calls')
        Check ($code -eq 0) 'calls lists the split-turns call'
        Check (Test-Log $turnList 'turns: 3') 'calls counts the three turns it transcribed'
        # The turn count reaches the panel through `ipc`'s `history` (there is no
        # `history` CLI command: `calls` is the console's listing).
        $turnHistory = Join-Path $dir 'history-turns.log'
        $historyRun = Invoke-Interactive -LogPath $turnHistory -Arguments @('--config', $turnCfg, 'ipc') -CloseStdin -Script @(
            @{ DelayMs = 0; Line = 'history 20' },
            @{ DelayMs = 0; Line = 'quit' }
        )
        Check ($historyRun.ExitCode -eq 0) 'history lists the split-turns call'
        Check (Test-Log $turnHistory '"turns":3') 'the panel history carries the turn count too'

        # The conversation list shows one line per thread, so a word written
        # earlier is only findable through `--find`.
        Write-Host '-- finding a message by what was written'
        $findLog = Join-Path $dir 'inbox-find.log'
        $code = Invoke-Cli -LogPath $findLog -Arguments @('--config', $cfg, 'inbox', '--find', 'server')
        Check ($code -eq 0) 'inbox --find exits 0'
        Check (Test-Log $findLog "messages match 'server'") 'it says how many messages match'
        Check (Test-Log $findLog 'hello from server') 'the matching message is printed'
        Check (-not (Test-Log $findLog 'hello from the dialer')) 'a message without the word is left out'
        $findNoneLog = Join-Path $dir 'inbox-find-none.log'
        $code = Invoke-Cli -LogPath $findNoneLog -Arguments @('--config', $cfg, 'inbox', '--find', 'nosuchword')
        Check ($code -eq 0) 'a message search with no match still exits 0'
        Check (Test-Log $findNoneLog "No messages match 'nosuchword'") 'and says that nothing matched'

        Write-Host '-- inbox'
        $code = Invoke-Cli -LogPath (Join-Path $dir 'inbox.log') -Arguments @('--config', $cfg, 'inbox', '1002')
        Check ($code -eq 0) 'inbox lists messages'
        Check (Test-Log (Join-Path $dir 'inbox.log') 'hello from server') 'inbound message stored'
        Check (Test-Log (Join-Path $dir 'inbox.log') 'hello from the dialer') 'outbound message stored'

        Write-Host '-- call history'
        $code = Invoke-Cli -LogPath (Join-Path $dir 'calls.log') -Arguments @('--config', $cfg, 'calls')
        Check ($code -eq 0) 'calls lists history'
        Check (Test-Log (Join-Path $dir 'calls.log') '1002') 'call record has the peer'

        # Reading the transcript back is a store lookup, not a transcription:
        # the command prints what hangup already saved and needs no model.
        Write-Host '-- reading a stored transcript back'
        $readLog = Join-Path $dir 'transcript.log'
        $code = Invoke-Cli -LogPath $readLog -Arguments @('--config', $cfg, 'transcript', 'last')
        Check ($code -eq 0) 'transcript last exits 0'
        $readText = ''
        if (Test-Path -LiteralPath $readLog) {
            $readText = (Get-Content -LiteralPath $readLog -Raw).Trim()
        }
        Check ($readText -eq 'a recorded call') 'it prints the text stored at hangup'

        # The listing's six-character id names the same call again.
        $callId = ''
        $jsonl = Join-Path $data 'calls.jsonl'
        if (Test-Path -LiteralPath $jsonl) {
            $match = [regex]::Match((Get-Content -LiteralPath $jsonl -Raw), '"id":"([^"]+)"')
            if ($match.Success) {
                $fullId = $match.Groups[1].Value
                $callId = $fullId.Substring(0, [Math]::Min(6, $fullId.Length))
            }
        }
        Check ($callId -ne '') "each stored call carries an id ($callId)"
        if ($callId -ne '') {
            $idLog = Join-Path $dir 'transcript-id.log'
            $code = Invoke-Cli -LogPath $idLog -Arguments @('--config', $cfg, 'transcript', $callId)
            Check ($code -eq 0 -and (Test-Log $idLog 'a recorded call')) 'transcript <id> reads the call the listing names'
        } else {
            Check $false 'transcript <id> reads the call the listing names'
        }
        $badLog = Join-Path $dir 'transcript-bad.log'
        $code = Invoke-Cli -LogPath $badLog -Arguments @('--config', $cfg, 'transcript', 'nosuchcall')
        Check ($code -eq 1) 'an unknown call exits 1'
        Check (Test-Log $badLog 'no such call') 'an unknown call is named'

        # `calls <words>` keeps the calls whose peer, status, summary or stored
        # transcript holds every word, so a word that was said finds its call.
        $searchLog = Join-Path $dir 'calls-search.log'
        $code = Invoke-Cli -LogPath $searchLog -Arguments @('--config', $cfg, 'calls', 'recorded')
        Check ($code -eq 0) 'calls <words> exits 0'
        Check (Test-Log $searchLog "1 of 1 calls match 'recorded'") 'a word from the transcript finds the call'
        Check (Test-Log $searchLog 'match: a recorded call') 'the listing names the line that matched'
        $missLog = Join-Path $dir 'calls-miss.log'
        $code = Invoke-Cli -LogPath $missLog -Arguments @('--config', $cfg, 'calls', 'nosuchword')
        Check ($code -eq 0) 'a search with no match still exits 0'
        Check (Test-Log $missLog "No calls match 'nosuchword'") 'and says that nothing matched'

        # `ipc` registers before it reads stdin, so a piped script is already at
        # EOF when the loop starts. It used to stop there and run only what it
        # had dequeued; every queued command has to run first.
        Write-Host '-- a piped burst of ipc commands'
        $burstLog = Join-Path $dir 'burst.log'
        $run = Invoke-Interactive -LogPath $burstLog -Arguments @('--config', $cfg, 'ipc') -CloseStdin -Script @(
            @{ DelayMs = 0; Line = 'transcript last' },
            @{ DelayMs = 0; Line = 'transcript last' },
            @{ DelayMs = 0; Line = 'history 20 nosuchword' },
            @{ DelayMs = 0; Line = 'history 20 recorded' },
            @{ DelayMs = 0; Line = 'threads server' },
            @{ DelayMs = 0; Line = 'quit' }
        )
        Check ($run.ExitCode -eq 0) 'a piped ipc burst exits cleanly'
        $burstAnswers = Get-LogCount $burstLog '"type":"transcript"'
        Check ($burstAnswers -eq 2) "both piped transcript commands answer ($burstAnswers of 2)"
        $historyAnswers = Get-LogCount $burstLog '"type":"history"'
        Check ($historyAnswers -eq 2) "both filtered history commands answer ($historyAnswers of 2)"
        Check (Test-Log $burstLog '"type":"history","items":[]}') 'a word nobody said matches nothing'
        Check (Test-Log $burstLog '"type":"history","items":[{"id"') 'a word from the transcript finds the call'
        Check (Test-Log $burstLog '"match":"a recorded call"') 'a filtered call row carries the line that matched'
        Check (Test-Log $burstLog '"turns":null') 'a call with no labelled transcript carries a null turn count'
        Check (Test-LogRegex $burstLog '"type":"threads","items":\[\{"peer":"1002"[^}]*"last":"hello from server"') 'a filtered thread row shows the message that matched'

        Write-Host '-- encrypted call with SRTCP'
        $srtpCfg = Join-Path $dir 'dialer-srtp.toml'
        New-DialerConfig -Path $srtpCfg -Port 25060 -LocalPort 25071 -DataDir (Join-Path $dir 'srtp-data') -Record $true -Srtp $true
        $srtpLog = Join-Path $dir 'call-srtp.log'
        $run = Invoke-Interactive -LogPath $srtpLog -Arguments @('--config', $srtpCfg, 'call', '1002') -Script @(
            @{ WaitFile = (Join-Path $dir 'server.log'); WaitFilePattern = 'INVITE answered'; TimeoutMs = 20000; DelayMs = 3000; Line = 's' },
            @{ DelayMs = 1000; Line = 'h' }
        )
        Check ($run.ExitCode -eq 0) 'encrypted call exits cleanly'
        Check (Test-Log $srtpLog 'SRTP enabled') 'dialer enabled SRTP on the encrypted call'
        Check (Test-Log (Join-Path $dir 'server.log') 'SRTCP report from client (index 0') 'encrypted call sends SRTCP reports'

        # Last in core, because it adds a stored text and a call record. A clean
        # server and log prove that extension 102 authenticates and registers as
        # itself while calls and texts present 3527821543 in From and
        # P-Asserted-Identity and keep the extension in Contact.
        Write-Host '-- caller id: extension 102 presents 3527821543'
        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
        $callerServerLog = Join-Path $dir 'server-caller.log'
        $callerServer = Start-FakeServer -Port 25060 -LogPath $callerServerLog -Environment @{ SIP_USER = '102' }
        $callerCfg = Join-Path $dir 'dialer-caller.toml'
        New-DialerConfig -Path $callerCfg -Port 25060 -LocalPort 25073 -DataDir (Join-Path $dir 'caller-data') `
            -CallerId '3527821543' -Username '102' -Number '102'
        $callerSmsLog = Join-Path $dir 'sms-caller.log'
        $code = Invoke-Cli -LogPath $callerSmsLog -Arguments @('--config', $callerCfg, 'sms', '1002', 'from the did')
        Check ($code -eq 0) 'sms with a caller id succeeds'
        $callerCallLog = Join-Path $dir 'call-caller.log'
        $run = Invoke-Interactive -LogPath $callerCallLog -Arguments @('--config', $callerCfg, 'call', '1002') -Script @(
            @{ WaitFile = $callerServerLog; WaitFilePattern = 'INVITE answered'; TimeoutMs = 20000; DelayMs = 3000; Line = 'h' }
        )
        Check ($run.ExitCode -eq 0) 'call with a caller id succeeds'
        Check ((Get-LogCount $callerServerLog 'From: "Test Phone" <sip:3527821543@') -ge 2) `
            'a call and a text both present the caller id'
        Check (Test-Log $callerServerLog 'P-Asserted-Identity: "Test Phone" <sip:3527821543@') `
            'the caller id is also sent as P-Asserted-Identity'
        Check ((Get-LogCount $callerServerLog '  Contact: <sip:102@') -ge 2) `
            'a call and a text still address the extension in Contact'
        Check (Test-Log $callerServerLog 'digest check: ok') `
            'extension 102 authenticated with its own credentials'
        Check (Test-Log $callerServerLog '  From: "Test Phone" <sip:102@') `
            'registration stays on extension 102'
        Check (-not (Test-Log $callerServerLog '  Contact: <sip:3527821543@')) `
            'the public number never appears in Contact'
        Check (Test-LogRegex $callerServerLog 'registered.*sip:102@') `
            'the registered contact is extension 102'

        Stop-FakeServer $callerServer
        Start-Sleep -Milliseconds 500
    }

    # --- incoming call answered with SDP ------------------------------------
    if (Test-Scenario 'incoming') {
        $dir = New-ScenarioDir 'incoming'
        $cfg = Join-Path $dir 'dialer.toml'
        $data = Join-Path $dir 'data'
        New-DialerConfig -Path $cfg -Port 25160 -LocalPort 25170 -DataDir $data -Record $true -AutoAnswer $true
        $server = Start-FakeServer -Port 25160 -LogPath (Join-Path $dir 'server.log') -Environment @{ INVITE_AFTER_REGISTER = '1' }

        $shellLog = Join-Path $dir 'shell.log'
        $run = Invoke-Interactive -LogPath $shellLog -Arguments @('--config', $cfg, 'shell') -Script @(
            @{ WaitFile = (Join-Path $dir 'server.log'); WaitFilePattern = 'client answered incoming call'; TimeoutMs = 25000; DelayMs = 0; Line = $null },
            @{ WaitFile = (Join-Path $dir 'server.log'); WaitFilePattern = 'sent BYE to client'; TimeoutMs = 20000; DelayMs = 500; Line = 'quit' }
        )
        Check ($run.ExitCode -eq 0) 'shell exits cleanly'
        Check (Test-Log (Join-Path $dir 'server.log') 'client answered incoming call') 'dialer answered the incoming INVITE with SDP'
        Check (Test-Log $shellLog 'call answered') 'shell reports the answered call'
        Check (Test-Log $shellLog 'remote party hung up') 'shell handles remote BYE'
        Start-Sleep -Milliseconds 800
        Test-RecordingTone (Get-FirstRecording $data) 'incoming call audio'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- video send ---------------------------------------------------------
    if (Test-Scenario 'video') {
        $dir = New-ScenarioDir 'video'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25260 -LocalPort 25270 -DataDir (Join-Path $dir 'data') -Video $true
        $server = Start-FakeServer -Port 25260 -LogPath (Join-Path $dir 'server.log') -Environment @{ VIDEO = '1' }

        $videoLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $videoLog -Arguments @('--config', $cfg, 'video', '1002') -Script @(
            @{ WaitFile = (Join-Path $dir 'server.log'); WaitFilePattern = 'INVITE answered'; TimeoutMs = 20000; DelayMs = 3500; Line = 'h' }
        )
        Check ($run.ExitCode -eq 0) 'video call exits cleanly'
        Start-Sleep -Milliseconds 1000
        $packets = 0
        $match = Select-String -LiteralPath (Join-Path $dir 'server.log') -Pattern 'video packets: (\d+)' -ErrorAction SilentlyContinue |
            Select-Object -Last 1
        if ($match) { $packets = [int]$match.Matches[0].Groups[1].Value }
        # The H.264 sender shells out to ffmpeg; without it the call still runs
        # but no video leaves the dialer, so the media check is skipped.
        $disabled = Select-String -LiteralPath $videoLog -SimpleMatch -Pattern 'video send disabled' -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($disabled) {
            Skip "dialer sent H.264 RTP packets ($($disabled.Line.Trim()))"
        } else {
            Check ($packets -gt 10) "dialer sent H.264 RTP packets ($packets packets)"
        }

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- video receive ------------------------------------------------------
    if (Test-Scenario 'recv-video') {
        $dir = New-ScenarioDir 'recv-video'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25566 -LocalPort 25576 -DataDir (Join-Path $dir 'data') `
            -Video $true -VideoDisplay $true

        # Here the fake server is the sender: it streams a real H.264 file at
        # the video port the dialer offered, so the receive path - depacketize,
        # decode with ffplay - runs against a peer, not a mock.
        $ffmpeg = Get-Command ffmpeg -ErrorAction SilentlyContinue
        if (-not $ffmpeg) {
            Skip 'the server streamed H.264 to the dialer (ffmpeg is not installed)'
            Skip 'the dialer received the H.264 stream (ffmpeg is not installed)'
        } else {
            $stream = Join-Path $dir 'testsrc.h264'
            & $ffmpeg.Source -hide_banner -loglevel error -nostdin -f lavfi `
                -i 'testsrc=size=160x120:rate=10' -frames:v 10 -c:v libx264 `
                -preset ultrafast -tune zerolatency -profile:v baseline -pix_fmt yuv420p `
                -f h264 $stream
            $encoded = (Test-Path -LiteralPath $stream) -and ((Get-Item -LiteralPath $stream).Length -gt 0)
            if (-not $encoded) {
                Skip 'the server streamed H.264 to the dialer (ffmpeg has no libx264)'
                Skip 'the dialer received the H.264 stream (ffmpeg has no libx264)'
            } else {
                $server = Start-FakeServer -Port 25566 -LogPath (Join-Path $dir 'server.log') `
                    -Environment @{ VIDEO = '1'; VIDEO_SEND = $stream }

                # Displaying remote video starts ffplay; the dummy SDL driver
                # decodes it without opening a window on the runner.
                $savedDriver = $env:SDL_VIDEODRIVER
                $env:SDL_VIDEODRIVER = 'dummy'
                try {
                    $callLog = Join-Path $dir 'call.log'
                    $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'video', '1002') -Script @(
                        @{ WaitFile = (Join-Path $dir 'server.log'); WaitFilePattern = 'INVITE answered'; TimeoutMs = 20000; DelayMs = 3500; Line = 'h' }
                    )
                } finally {
                    $env:SDL_VIDEODRIVER = $savedDriver
                }
                Check ($run.ExitCode -eq 0) 'video receive call exits cleanly'
                # The received-video summary is written as the session tears
                # down, which can land just after the process exits on a loaded
                # runner, so poll for it rather than sleeping a guessed time.
                Wait-Until -TimeoutMs 5000 -Condition {
                    Test-LogRegex $callLog 'video received \([1-9][0-9]* NAL units\)'
                } | Out-Null
                Check (Test-LogRegex (Join-Path $dir 'server.log') 'video sent: [1-9][0-9]* packets') 'the server streamed H.264 to the dialer'
                Check (Test-LogRegex $callLog 'video received \([1-9][0-9]* NAL units\)') 'the dialer received the H.264 stream'

                Stop-FakeServer $server
                Start-Sleep -Milliseconds 500
            }
        }
    }

    # --- the panel says video is unavailable --------------------------------
    if (Test-Scenario 'panel-notice') {
        $dir = New-ScenarioDir 'panel-notice'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25567 -LocalPort 25577 -DataDir (Join-Path $dir 'data') `
            -Video $true -Register $false

        # `get video` runs the download the installer offers. Point it at a
        # stand-in zip so the fetch and the extract are checked without 213 MB:
        # PowerShell reads the same file:// URI the installer's check uses.
        $stage = Join-Path $dir 'stage'
        New-Item -ItemType Directory -Force -Path (Join-Path $stage 'bin') | Out-Null
        foreach ($name in 'ffmpeg.exe', 'ffplay.exe') {
            [System.IO.File]::WriteAllBytes((Join-Path $stage "bin\$name"), (New-Object byte[] 1MB))
        }
        $tools = Join-Path $dir 'tools.zip'
        Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $tools -Force
        # The download writes beside the dialer under test, which is the build
        # folder: remember what was there, so only the fetched copies go away.
        $binDir = Split-Path -Parent $bin
        $hadTools = @{}
        foreach ($name in 'ffmpeg.exe', 'ffplay.exe') {
            $hadTools[$name] = Test-Path -LiteralPath (Join-Path $binDir $name)
        }

        # The app hides the backend log, so the notice the page renders is the
        # only place a user learns that video cannot run. Start the panel with
        # no ffmpeg reachable and read what it serves and sends the page.
        $savedPath = $env:PATH
        $savedNoBrowser = $env:VOIPDIALER_NO_BROWSER
        $savedToolsUrl = $env:VOIPDIALER_FFMPEG_URL
        $outLog = Join-Path $dir 'panel.out'
        $errLog = Join-Path $dir 'panel.err'
        $panel = $null
        try {
            $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot"
            $env:VOIPDIALER_NO_BROWSER = '1'
            $env:VOIPDIALER_FFMPEG_URL = ([uri]$tools).AbsoluteUri
            $panel = Start-Process -FilePath $bin -ArgumentList @('--config', $cfg, 'panel') `
                -NoNewWindow -PassThru -RedirectStandardOutput $outLog -RedirectStandardError $errLog
        } finally {
            $env:PATH = $savedPath
            $env:VOIPDIALER_NO_BROWSER = $savedNoBrowser
            $env:VOIPDIALER_FFMPEG_URL = $savedToolsUrl
        }

        $url = ''
        $deadline = (Get-Date).AddSeconds(10)
        do {
            Start-Sleep -Milliseconds 250
            $text = ''
            if (Test-Path -LiteralPath $errLog) { $text += Get-Content -LiteralPath $errLog -Raw }
            if (Test-Path -LiteralPath $outLog) { $text += Get-Content -LiteralPath $outLog -Raw }
        } while ($text -notmatch 'panel: (http://127\.0\.0\.1:\d+/[0-9a-f]{32}/)' -and
                 (Get-Date) -lt $deadline)
        if ($text -match 'panel: (http://127\.0\.0\.1:\d+/[0-9a-f]{32}/)') { $url = $Matches[1] }
        Check ($url -ne '') 'the panel prints its tokenised URL'

        $page = ''
        $poll = ''
        if ($url) {
            try { $page = (Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 5).Content } catch {}
            $deadline = (Get-Date).AddSeconds(5)
            do {
                try {
                    $poll = (Invoke-WebRequest -UseBasicParsing -Uri ($url + 'api/poll?since=0') -TimeoutSec 5).Content
                } catch { $poll = '' }
                if ($poll -match 'video_unavailable') { break }
                Start-Sleep -Milliseconds 250
            } while ((Get-Date) -lt $deadline)

            Check ($page -match 'case "video_unavailable"') 'the served page renders the video notice'
            Check ($poll -match '"event":"video_unavailable"') 'the dialer hands the video notice to the page'
            Check ($poll -match '"event":"video_unavailable","message":"[^"]+","fetch":true') 'the notice offers to fetch the tools'
            Check ($page -match 'id="getvideo"') 'the served page has the get-video button'
            Check ($page -match 'send\("video-tools"\)') 'the button asks the dialer for the tools'
            Check ($page -match 'downloadPercent') 'the served page draws the download percentage'

            # Then the button itself, as the page drives it: the command goes to
            # api/command and the verdict arrives in the poll stream.
            try {
                Invoke-WebRequest -UseBasicParsing -Method POST -Uri ($url + 'api/command') `
                    -Body 'video-tools' -TimeoutSec 10 | Out-Null
            } catch {}
            $toolsPoll = ''
            $deadline = (Get-Date).AddSeconds(60)
            do {
                try {
                    $toolsPoll = (Invoke-WebRequest -UseBasicParsing -Uri ($url + 'api/poll?since=0') -TimeoutSec 5).Content
                } catch { $toolsPoll = '' }
                if ($toolsPoll -match '"type":"video_tools","state":"(done|failed)"') { break }
                Start-Sleep -Milliseconds 250
            } while ((Get-Date) -lt $deadline)
            Check ($toolsPoll -match '"type":"video_tools","state":"progress","bytes":[0-9]+,"total":[0-9]+') 'the download reports its progress while it runs'
            Check ($toolsPoll -match '"type":"video_tools","state":"done"') 'the dialer fetched the video tools'
            foreach ($name in 'ffmpeg.exe', 'ffplay.exe') {
                $path = Join-Path $binDir $name
                Check ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path).Length -gt 0)) "the fetched $name is beside the dialer"
                if (-not $hadTools[$name]) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
            }
            try {
                Invoke-WebRequest -UseBasicParsing -Method POST -Uri ($url + 'api/command') `
                    -Body 'quit' -TimeoutSec 5 | Out-Null
            } catch {}
        }

        if ($panel) {
            Check ($panel.WaitForExit(10000) -or $panel.HasExited) 'the panel exits after quit'
            if (-not $panel.HasExited) { try { $panel.Kill() } catch {} }
        }
        Start-Sleep -Milliseconds 500
    }

    # --- invite retransmission + CANCEL -------------------------------------
    if (Test-Scenario 'cancel') {
        $dir = New-ScenarioDir 'cancel'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25360 -LocalPort 25370 -DataDir (Join-Path $dir 'data')
        $server = Start-FakeServer -Port 25360 -LogPath (Join-Path $dir 'server.log') -Environment @{ INVITE_AFTER_REGISTER = '1'; RETRANSMIT = '1' }

        $shellLog = Join-Path $dir 'shell.log'
        $run = Invoke-Interactive -LogPath $shellLog -Arguments @('--config', $cfg, 'shell') -Script @(
            @{ DelayMs = 4000; Line = 'quit' }
        )
        Check ($run.ExitCode -eq 0) 'shell exits after cancelled invite'
        Check (Test-Log $shellLog 'incoming call cancelled by caller') 'client handled CANCEL'
        Check (Test-Log (Join-Path $dir 'server.log') 'response 487') 'client answered pending INVITE with 487'
        Check (-not (Test-Log (Join-Path $dir 'server.log') 'client answered incoming call')) 'cancelled call was not answered'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- outbound proxy routing ---------------------------------------------
    if (Test-Scenario 'proxy') {
        $dir = New-ScenarioDir 'proxy'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25960 -LocalPort 25970 -DataDir (Join-Path $dir 'data') `
            -ServerHost 'sip.invalid' -Proxy '127.0.0.1:25960'
        $server = Start-FakeServer -Port 25960 -LogPath (Join-Path $dir 'server.log')

        $code = Invoke-Cli -LogPath (Join-Path $dir 'register.log') -Arguments @('--config', $cfg, 'register')
        Check ($code -eq 0) 'registration through the outbound proxy'
        Check (Test-Log (Join-Path $dir 'server.log') 'digest check: ok') 'proxy verified the digest'

        $directCfg = Join-Path $dir 'direct.toml'
        New-DialerConfig -Path $directCfg -Port 25960 -LocalPort 25971 -DataDir (Join-Path $dir 'data-direct') `
            -ServerHost 'sip.invalid'
        $code = Invoke-Cli -LogPath (Join-Path $dir 'direct.log') -Arguments @('--config', $directCfg, 'register')
        Check ($code -ne 0) 'registration fails without the proxy (host is unresolvable)'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- ipc save-settings applies without a restart ------------------------
    if (Test-Scenario 'ipc') {
        $dir = New-ScenarioDir 'ipc'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25460 -LocalPort 25470 -DataDir (Join-Path $dir 'data')
        $server = Start-FakeServer -Port 25460 -LogPath (Join-Path $dir 'server.log')

        $ipcLog = Join-Path $dir 'ipc.log'
        $run = Invoke-Interactive -LogPath $ipcLog -Arguments @('--config', $cfg, 'ipc') -Script @(
            @{ DelayMs = 1500; Line = 'settings' },
            @{ DelayMs = 500; Line = 'save-settings {"audio.codec":"alaw","dial.dial_prefix":"9","video.fps":"12","account.display_name":"Renamed Phone"}' },
            @{ DelayMs = 1500; Line = 'settings' },
            @{ DelayMs = 500; Line = 'quit' }
        )
        Check ($run.ExitCode -eq 0) 'ipc exits cleanly after saving'
        Check (Test-Log $ipcLog '"event":"settings_applied"') 'save produced settings_applied'
        $replies = Get-LogCount $ipcLog '"type":"settings"'
        Check ($replies -ge 2) "the dialer kept answering after the save ($replies replies)"
        $saved = Get-Content -LiteralPath $cfg -Raw
        Check ($saved -match 'codec = "alaw"' -and $saved -match 'dial_prefix = "9"' -and $saved -match 'fps = 12') 'the config file carries the new values'
        Check ($saved -match 'display_name = "Renamed Phone"') 'text values are written too'

        # The app hides the log, so a registration the server refuses has to
        # arrive on the page with the reason instead of a bare `registration
        # failed` the user cannot act on.
        $wrongCfg = Join-Path $dir 'wrong.toml'
        New-DialerConfig -Path $wrongCfg -Port 25460 -LocalPort 25471 -DataDir (Join-Path $dir 'wrong-data')
        (Get-Content -LiteralPath $wrongCfg -Raw) -replace 'password = "secret"', 'password = "wrong"' |
            Set-Content -LiteralPath $wrongCfg -NoNewline
        $badLog = Join-Path $dir 'ipc-wrong-password.log'
        $bad = Invoke-Interactive -LogPath $badLog -Arguments @('--config', $wrongCfg, 'ipc') -Script @(
            @{ DelayMs = 4000; Line = 'quit' }
        )
        Check ($bad.ExitCode -eq 0) 'ipc with a wrong password still exits cleanly'
        Check (Test-Log $badLog '"event":"register_failed"') 'a refused registration reaches the page'
        Check (Test-Log $badLog '"event":"register_failed","message":"the server kept asking for authentication') 'the event names the reason'
        Check (Test-Log $badLog 'check account.username and account.password') 'the reason says what to fix'

        # Registration waits on the server, and that wait used to sit in front
        # of the first line `ipc` wrote: a server that accepts the connection
        # and never answers left the panel blank for the whole 8 s timeout.
        # `ready`, the call state and the opening commands have to come out
        # while the connection is still silent.
        $silentPort = 25479
        $listener = New-Object System.Net.Sockets.TcpListener(
            [System.Net.IPAddress]::Loopback, $silentPort)
        $listener.Start()
        try {
            $silentCfg = Join-Path $dir 'dialer-silent.toml'
            New-DialerConfig -Path $silentCfg -Port $silentPort -LocalPort 25480 `
                -DataDir (Join-Path $dir 'silent-data') -Transport 'tcp'
            $silentLog = Join-Path $dir 'ipc-silent.log'
            $silentRun = Invoke-Interactive -LogPath $silentLog `
                -Arguments @('--config', $silentCfg, 'ipc') -CloseStdin -TimeoutSeconds 4 -Script @(
                    @{ DelayMs = 0; Line = 'status' },
                    @{ DelayMs = 0; Line = 'quit' }
                )
            Check (-not $silentRun.TimedOut) 'ipc exits without waiting for the silent server'
            Check ($silentRun.ExitCode -eq 0) 'ipc exits 0 against a silent server'
            Check (Test-Log $silentLog '"event":"ready"') 'the panel hears ready while the server is silent'
            Check (Test-Log $silentLog '"type":"state"') 'and gets call state before the registration attempt'
        } finally {
            $listener.Stop()
        }

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- the browser panel's own logic --------------------------------------
    # `tests/panel_dom_test.mjs` runs the page's script against a stub DOM: the
    # panel version shows in the header, contact and call rows carry text
    # buttons that open the AAWS Messages board at the number, the board frame
    # loads only when the Msgs tab is opened, and a ring switches to Dial and
    # posts "ring" to the Windows host. It needs only node, which every Windows
    # runner has.
    if (Test-Scenario 'panel-page') {
        $dir = New-ScenarioDir 'panel-page'
        $node = Get-Command node -ErrorAction SilentlyContinue
        if (-not $node) {
            Skip 'the panel page frames the board and shows its version (node is not installed)'
        } else {
            $pageLog = Join-Path $dir 'panel-page.log'
            $output = & $node.Source (Join-Path $root 'tests\panel_dom_test.mjs') (Join-Path $root 'gui\panel.html') 2>&1
            $code = $LASTEXITCODE
            $output | Set-Content -LiteralPath $pageLog
            $output | Write-Host
            Check ($code -eq 0) 'the panel page frames the board and shows its version'
        }
    }

    # --- the panel sees a ringing call and a 202 text -----------------------
    # 0.2.3 made a call publish `dialing` before its INVITE wait and let a
    # hangup cancel the parked transaction; 0.2.4 made a `202` arrive as
    # `delivered:false`. `ipc` is the panel's channel, so this drives the same
    # events the page reads, with `NO_ANSWER_FLAG`/`ACCEPT_ONLY_FLAG` making
    # the fake PBX behave like one that rings out and one that cannot route.
    if (Test-Scenario 'panel-events') {
        $dir = New-ScenarioDir 'panel-events'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25660 -LocalPort 25670 -DataDir (Join-Path $dir 'data')
        $noAnswer = Join-Path $dir 'no-answer'
        $acceptOnly = Join-Path $dir 'accept-only'
        New-Item -ItemType File -Path $noAnswer -Force | Out-Null
        $server = Start-FakeServer -Port 25660 -LogPath (Join-Path $dir 'server.log') `
            -Environment @{ NO_ANSWER_FLAG = $noAnswer; ACCEPT_ONLY_FLAG = $acceptOnly }
        $serverLog = Join-Path $dir 'server.log'

        Write-Host '-- cancelling a call that is still ringing'
        $cancelLog = Join-Path $dir 'ipc-cancel.log'
        $run = Invoke-Interactive -LogPath $cancelLog -Arguments @('--config', $cfg, 'ipc') -Script @(
            @{ DelayMs = 2000; Line = 'call 1003' },
            @{ DelayMs = 1500; Line = 'hangup' },
            @{ DelayMs = 1500; Line = 'sms 1002 hello from the panel' },
            @{ DelayMs = 2500; Line = 'quit' }
        )
        Check ($run.ExitCode -eq 0) 'the call can be cancelled while it rings'
        Check (Test-Log $cancelLog '"state":"dialing","registered":true,"peer":"1003"') `
            'the panel is told the call is going out'
        Check (Test-Log $serverLog 'ringing, no answer') 'the PBX left the call ringing'
        Check (Test-Log $serverLog 'INVITE answered 487 after CANCEL') 'the ring ended with 487 after the CANCEL'
        Check (Test-LogRegex $cancelLog '"event":"message_sent".*"delivered":true') `
            'a 200 is still reported as delivered'

        Write-Host '-- a text the server only accepts (202)'
        New-Item -ItemType File -Path $acceptOnly -Force | Out-Null
        $acceptLog = Join-Path $dir 'ipc-accept.log'
        $run = Invoke-Interactive -LogPath $acceptLog -Arguments @('--config', $cfg, 'ipc') -Script @(
            @{ DelayMs = 2000; Line = 'sms 1003 text nobody can route' },
            @{ DelayMs = 2500; Line = 'quit' }
        )
        Check ($run.ExitCode -eq 0) 'ipc still exits cleanly after a 202'
        Check (Test-LogRegex $acceptLog '"event":"message_sent".*"delivered":false') `
            'a 202 arrives as accepted, not delivered'
        Check (Test-Log $serverLog 'MESSAGE accepted but not delivered: text nobody can route') `
            'the PBX took the text without delivering it'
        Check (Test-Log $acceptLog 'give the endpoint a message context') `
            'the log names the setting that would deliver texts'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- blind transfer (REFER) ---------------------------------------------
    if (Test-Scenario 'transfer') {
        $dir = New-ScenarioDir 'transfer'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25560 -LocalPort 25570 -DataDir (Join-Path $dir 'data')
        $server = Start-FakeServer -Port 25560 -LogPath (Join-Path $dir 'server.log')

        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ WaitFile = (Join-Path $dir 'server.log'); WaitFilePattern = 'INVITE answered'; TimeoutMs = 20000; DelayMs = 1500; Line = 't 1099' },
            @{ DelayMs = 1500; Line = $null }
        )
        Check ($run.ExitCode -eq 0) 'transfer command exits cleanly'
        Check (Test-Log (Join-Path $dir 'server.log') 'REFER to <sip:1099@') 'server received the REFER'
        Check (Test-Log (Join-Path $dir 'server.log') 'refer-sub: false') 'REFER asks for no implicit subscription'
        Check (Test-Log (Join-Path $dir 'server.log') 'referred-by: <sip:1001@') 'REFER carries Referred-By'
        Check (Test-Log $callLog 'call transferred to 1099') 'dialer reports the transfer'
        Check (Test-Log (Join-Path $dir 'server.log') 'BYE') 'dialer ends the call after the transfer'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- call waiting -------------------------------------------------------
    if (Test-Scenario 'waiting') {
        $dir = New-ScenarioDir 'waiting'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25561 -LocalPort 25571 -DataDir (Join-Path $dir 'data')
        $server = Start-FakeServer -Port 25561 -LogPath (Join-Path $dir 'server.log') -Environment @{ SECOND_INCOMING = '1' }

        # The server places the second call 1.5 s after it answers the first, so
        # `a` waits for the notice in the server's log rather than guessing when
        # it lands; the repeat is kept as a harmless fallback (answering nothing
        # is refused).
        $serverLog = Join-Path $dir 'server.log'
        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ WaitFile = $serverLog; WaitFilePattern = 'sent second INVITE'; TimeoutMs = 30000; DelayMs = 500; Line = 'a' },
            @{ WaitFile = $serverLog; WaitFilePattern = 'sent parked re-INVITE \(hold\)'; TimeoutMs = 15000; DelayMs = 500; Line = 'a' },
            @{ WaitFile = $serverLog; WaitFilePattern = 'parked re-INVITE answered 200'; TimeoutMs = 15000; DelayMs = 500; Line = 'h' },
            @{ WaitFile = $serverLog; WaitFilePattern = 'direction sendrecv'; TimeoutMs = 15000; DelayMs = 500; Line = 'x' },
            @{ DelayMs = 1000; Line = 'h' }
        )
        Check ($run.ExitCode -eq 0) 'call waiting exits cleanly'
        Check (Test-Log $callLog 'call waiting from 1004') 'the second INVITE rings as call waiting'
        Check (Test-Log (Join-Path $dir 'server.log') 're-INVITE in dialog, direction sendonly') 'answering puts the first call on hold'
        Check (Test-Log (Join-Path $dir 'server.log') 'sent parked re-INVITE (hold)') 'the server re-INVITEs the parked call'
        Check (Test-Log (Join-Path $dir 'server.log') 'parked re-INVITE answered 200') 'the parked call re-INVITE is answered, not refused'
        Check (Test-Log $callLog 're-INVITE accepted: call on hold') 'the dialer applies the hold to the parked call'
        Check (Test-Log (Join-Path $dir 'server.log') 're-INVITE in dialog, direction sendrecv') 'hanging up resumes the first call'
        Check (Test-Log $callLog 'call resumed (1002)') 'the dialer reports the resumed call'
        Check (Test-Log $callLog 'cannot swap: no call waiting') 'swap refuses when nothing waits'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- hold silences the peer and stops outgoing audio --------------------
    # The fake server counts what the client sends and streams a tone that the
    # recorder writes to the right channel. Both halves have to change while
    # held, not just the signalling: no RTP leaves, and the peer sounds silent.
    if (Test-Scenario 'hold') {
        $dir = New-ScenarioDir 'hold'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25880 -LocalPort 25890 -DataDir (Join-Path $dir 'data') `
            -Record $true -Capture $true
        $server = Start-FakeServer -Port 25880 -LogPath (Join-Path $dir 'server.log') `
            -Environment @{ COUNT_CLIENT_RTP = '1' }

        # A continuous tone stands in for the microphone, so capture keeps
        # running during the hold; the stand-in is in place for the whole call.
        $micScript = Join-Path $dir 'microphone.py'
        Set-Content -LiteralPath $micScript -Value @'
import math, struct, sys, wave

w = wave.open(sys.argv[1], "wb")
w.setnchannels(1)
w.setsampwidth(2)
w.setframerate(8000)
frames = bytearray()
for i in range(12 * 8000):
    frames += struct.pack("<h", int(6000 * math.sin(2 * math.pi * 660 * i / 8000)))
w.writeframes(bytes(frames))
w.close()
'@ -Encoding ascii
        $micWav = Join-Path $dir 'microphone.wav'
        & (Get-Python) $micScript $micWav

        # `hold` is a toggle on the IPC channel, which is also where the panel
        # reads its `held` state from.
        $serverLog = Join-Path $dir 'server.log'
        $ipcLog = Join-Path $dir 'ipc.log'
        $savedCaptureWav = $env:VOIPDIALER_CAPTURE_WAV
        try {
            $env:VOIPDIALER_CAPTURE_WAV = $micWav
            $run = Invoke-Interactive -LogPath $ipcLog -Arguments @('--config', $cfg, 'ipc') -Script @(
                @{ DelayMs = 1000; Line = 'call 1002' },
                @{ WaitFile = $serverLog; WaitFilePattern = 'INVITE answered'; TimeoutMs = 20000; DelayMs = 1500; Line = 'hold' },
                @{ WaitFile = $serverLog; WaitFilePattern = 'direction sendonly'; TimeoutMs = 15000; DelayMs = 500; Line = 'status' },
                @{ WaitFile = $serverLog; WaitFilePattern = 're-INVITE accepted'; TimeoutMs = 15000; DelayMs = 4500; Line = 'hold' },
                @{ WaitFile = $serverLog; WaitFilePattern = 'direction sendrecv'; TimeoutMs = 20000; DelayMs = 500; Line = 'hangup' },
                @{ DelayMs = 1500; Line = 'quit' }
            )
        } finally {
            $env:VOIPDIALER_CAPTURE_WAV = $savedCaptureWav
        }
        Check ($run.ExitCode -eq 0) 'the hold call exits cleanly'
        Check (Test-Log $ipcLog 'call on hold') 'the dialer reports the hold'
        Check (Test-Log $ipcLog 'call resumed') 'the dialer reports the resume'
        $sawHeld = $false
        $droppedHeld = $false
        foreach ($line in (Get-Content -LiteralPath $ipcLog)) {
            if ($line -match '"state":"active".*"held":true') { $sawHeld = $true }
            elseif ($sawHeld -and $line -match '"state":"active".*"held":false') { $droppedHeld = $true }
        }
        Check $sawHeld 'the state line the panel reads carries held'
        Check $droppedHeld 'the state line drops held again on resume'
        Check (Test-Log $serverLog 're-INVITE in dialog, direction sendonly') 'hold is a sendonly re-INVITE'
        Check (Test-Log $serverLog 're-INVITE in dialog, direction sendrecv') 'resume is a sendrecv re-INVITE'

        $bounds = @{}
        foreach ($match in [regex]::Matches((Get-Content -LiteralPath $serverLog -Raw),
                'client RTP (before hold|during hold|total): (\d+)')) {
            $bounds[$match.Groups[1].Value] = [int]$match.Groups[2].Value
        }
        $counts = if ($bounds.Count -eq 3) {
            "before=$($bounds['before hold']) held=$($bounds['during hold'] - $bounds['before hold']) " +
                "resumed=$($bounds['total'] - $bounds['during hold'])"
        } else { 'missing counts' }
        # A count alone cannot carry this check here. Upstream's `parec`
        # stand-in runs unpaced, so thousands of frames arrive before a hold and
        # only a handful are in flight when it lands; the Windows WAV is paced
        # by the call clock instead, and Windows' timer tick makes its rate vary
        # run to run (14 to 690 frames arrived before the hold across runs on
        # this machine), so any absolute count is a guess. What does not vary is
        # the gap: the fake server logs how long the client had been quiet when
        # the resume offer arrived, and a stream that ran through the hold
        # cannot have gone quiet for most of a five-second one. The counts are
        # kept only to show the stream was running before and came back after.
        $idle = 0
        $idleMatch = [regex]::Match((Get-Content -LiteralPath $serverLog -Raw),
            'client RTP during hold: \d+; idle (\d+)ms')
        if ($idleMatch.Success) { $idle = [int]$idleMatch.Groups[1].Value }
        Check ($bounds.Count -eq 3 -and $bounds['before hold'] -ge 10 -and $idle -ge 3000 -and
            ($bounds['total'] - $bounds['during hold']) -ge 5) `
            "no RTP goes out while held, and it comes back on resume (idle $idle ms, $counts)"

        Start-Sleep -Milliseconds 800
        $wav = Get-FirstRecording (Join-Path $dir 'data')
        $silenceCode = 1
        if ($wav) {
            try {
                & (Get-Python) $holdScript $wav
                $silenceCode = $LASTEXITCODE
            } catch {}
        }
        Check ($silenceCode -eq 0) "the peer's audio is recorded as silence while held, and comes back ($silenceCode)"

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- a session timer refreshes a held call without resuming it ----------
    if (Test-Scenario 'timer') {
        $dir = New-ScenarioDir 'timer'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25900 -LocalPort 25910 -DataDir (Join-Path $dir 'data')
        $server = Start-FakeServer -Port 25900 -LogPath (Join-Path $dir 'server.log') `
            -Environment @{ SESSION_TIMER = '4' }

        # The timer fires at half its interval: one refresh before the hold,
        # then the hold, then another refresh that must repeat `sendonly`.
        # The steps wait for those events in the server log rather than
        # sleeping long enough for them: the hold is sent only after the first
        # refresh, so it cannot race it on a slow start, and it is kept long
        # enough for a second refresh to land inside it.
        $serverLog = Join-Path $dir 'server.log'
        $ipcLog = Join-Path $dir 'ipc.log'
        $run = Invoke-Interactive -LogPath $ipcLog -Arguments @('--config', $cfg, 'ipc') -Script @(
            @{ DelayMs = 1000; Line = 'call 1002' },
            @{ WaitFile = $serverLog; WaitFilePattern = 're-INVITE in dialog, direction sendrecv'; TimeoutMs = 25000; DelayMs = 500; Line = 'hold' },
            @{ WaitFile = $serverLog; WaitFilePattern = 're-INVITE in dialog, direction sendonly'; TimeoutMs = 15000; DelayMs = 5000; Line = 'hangup' },
            @{ DelayMs = 1500; Line = 'quit' }
        )
        Check ($run.ExitCode -eq 0) 'the timed call exits cleanly'
        Check (Test-Log $serverLog 'session timer: 4;refresher=uac') 'the server answered with the short timer'
        $directions = @([regex]::Matches((Get-Content -LiteralPath $serverLog -Raw),
            're-INVITE in dialog, direction (\w+)') | ForEach-Object { $_.Groups[1].Value })
        $ok = $false
        $firstHold = [Array]::IndexOf($directions, 'sendonly')
        if ($firstHold -gt 0 -and $directions.Count -gt $firstHold + 1) {
            $before = $directions[0..($firstHold - 1)]
            $after = $directions[($firstHold + 1)..($directions.Count - 1)]
            $ok = ($before -contains 'sendrecv') -and ($after -contains 'sendonly') -and
                (-not ($after -contains 'sendrecv'))
        }
        Check $ok "a refresh runs before the hold, repeats sendonly while held, never resumes ($($directions -join ' '))"
        Check (-not (Test-Log $ipcLog 'session timer expired')) 'the timer never expires the held call'
        Check (Test-Log $serverLog 'BYE') 'the held call still ends with a BYE'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- a refused call is ACKed so the refusal stops being retransmitted ----
    if (Test-Scenario 'refused') {
        $dir = New-ScenarioDir 'refused'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25920 -LocalPort 25930 -DataDir (Join-Path $dir 'data')
        # T1 is stretched from 500 ms to 2 s. With a loaded machine the client
        # can go unscheduled for longer than half a second, which made "the ACK
        # beat the first retransmission" close to a coin toss (1 retransmission
        # in one run). The check proves the ACK ends the transaction either way;
        # the longer timer just stops it measuring scheduler luck.
        $server = Start-FakeServer -Port 25920 -LogPath (Join-Path $dir 'server.log') `
            -Environment @{ REJECT_CALL = '486'; REFUSAL_T1 = '2' }

        $callLog = Join-Path $dir 'call.log'
        $code = Invoke-Cli -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002')
        Check ($code -eq 1) 'the refused call exits 1'
        Check (Test-Log $callLog 'call rejected: 486 Busy Here') 'the client names the refusal'
        $serverLog = Join-Path $dir 'server.log'
        Check (Test-Log $serverLog 'call refused 486 Busy Here') 'the server refused the call'
        Check (Test-Log $serverLog 'ACK for the refused INVITE (cseq') 'the refusal was ACKed'
        Check ((Test-Log $serverLog 'retransmissions: 0') -and
            (-not (Test-Log $serverLog 'retransmitted the refusal'))) `
            'the ACK arrived before any retransmission'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- a session refresh refused 491 is retried, not lost ------------------
    if (Test-Scenario 'refresh-491') {
        $dir = New-ScenarioDir 'refresh-491'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25940 -LocalPort 25950 -DataDir (Join-Path $dir 'data')
        $server = Start-FakeServer -Port 25940 -LogPath (Join-Path $dir 'server.log') `
            -Environment @{ REFRESH_491 = '1'; SESSION_TIMER = '4' }

        $serverLog = Join-Path $dir 'server.log'
        $ipcLog = Join-Path $dir 'ipc.log'
        $run = Invoke-Interactive -LogPath $ipcLog -Arguments @('--config', $cfg, 'ipc') -Script @(
            @{ DelayMs = 1000; Line = 'call 1002' },
            @{ WaitFile = $serverLog; WaitFilePattern = 're-INVITE accepted'; TimeoutMs = 30000; DelayMs = 500; Line = 'status' },
            @{ DelayMs = 500; Line = 'hangup' },
            @{ DelayMs = 1500; Line = 'quit' }
        )
        Check ($run.ExitCode -eq 0) 'the retried call exits cleanly'
        $serverText = Get-Content -LiteralPath $serverLog -Raw
        Check (Test-Log $serverLog 'refresh answered 491') 'the server refused the refresh'
        Check (Test-Log $ipcLog 're-INVITE glare: retrying in') 'the client waits and retries'
        Check (Test-Log $serverLog 'ACK for the refused INVITE (cseq') 'the refused refresh was ACKed'
        $refused = [regex]::Match($serverText, 'refresh answered 491 \(cseq (\d+)\)')
        $retried = [regex]::Match($serverText, 're-INVITE accepted \(cseq (\d+)\)')
        Check ($refused.Success -and $retried.Success -and
            [int]$retried.Groups[1].Value -gt [int]$refused.Groups[1].Value) `
            "the retry used a fresh CSeq ($($refused.Groups[1].Value) -> $($retried.Groups[1].Value))"
        Check (-not (Test-Log $ipcLog 'session timer expired')) 'the timer never expired the call'
        Check (Test-Log $serverLog 'BYE') 'BYE still ended the call'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- daemon (answer, then stopped) -------------------------------------
    if (Test-Scenario 'daemon') {
        $dir = New-ScenarioDir 'daemon'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25563 -LocalPort 25573 -DataDir (Join-Path $dir 'data') -AutoAnswer $true -RingTimeout 5
        $server = Start-FakeServer -Port 25563 -LogPath (Join-Path $dir 'server.log') -Environment @{ INVITE_AFTER_REGISTER = '1' }

        $daemonLog = Join-Path $dir 'daemon.log'
        $run = Invoke-Daemon -Config $cfg -LogPath $daemonLog -Seconds 8

        Check (Test-Log (Join-Path $dir 'server.log') 'client answered incoming call') 'the daemon answers a call'
        Check (Test-Log $daemonLog 'daemon: call with 1003 is up') 'the daemon logs the call'
        Check ($run.ExitCode -eq 0) 'the daemon exits 0 on Ctrl+Break'
        Check (Test-Log $daemonLog 'daemon: stopped') 'the daemon logs its shutdown'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- daemon (no auto_answer: decline 480) ------------------------------
    if (Test-Scenario 'decline') {
        $dir = New-ScenarioDir 'decline'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25564 -LocalPort 25574 -DataDir (Join-Path $dir 'data') -AutoAnswer $false -RingTimeout 2
        $server = Start-FakeServer -Port 25564 -LogPath (Join-Path $dir 'server.log') -Environment @{ INVITE_AFTER_REGISTER = '1' }

        $daemonLog = Join-Path $dir 'daemon.log'
        $run = Invoke-Daemon -Config $cfg -LogPath $daemonLog -Seconds 6

        Check ($run.ExitCode -eq 0) 'the declining daemon exits 0 on Ctrl+Break'
        Check (Test-Log (Join-Path $dir 'server.log') 'response 480') 'the ring timeout declines with 480'
        Check (Test-Log $daemonLog 'daemon: nothing here to answer') 'the daemon says why it declined'

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 500
    }

    # --- a busy server.local_port ------------------------------------------
    if (Test-Scenario 'ports') {
        $dir = New-ScenarioDir 'ports'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25565 -LocalPort 25575 -DataDir (Join-Path $dir 'data')

        # Hold the pinned port the way a second dialer would, then run every
        # command that binds it: each names the port and exits 1, without a
        # trailing `fatal: AddressInUse` that only repeats the sentence.
        $holder = New-Object System.Net.Sockets.UdpClient 25575
        try {
            $commands = @(
                @('register'),
                @('call', '1002'),
                @('sms', '1002', 'hello'),
                @('shell'),
                @('ipc')
            )
            foreach ($command in $commands) {
                $name = $command[0]
                $log = Join-Path $dir ($name + '.log')
                $code = Invoke-Cli -LogPath $log -Arguments (@('--config', $cfg) + $command)
                Check ($code -eq 1) "$name exits 1 on a busy local_port"
                Check (Test-Log $log 'SIP port 25575 is already in use') "$name names the busy port"
                Check (-not (Test-Log $log 'fatal: AddressInUse')) "$name does not end on fatal: AddressInUse"
            }
        } finally {
            $holder.Close()
        }
    }

    # --- the Setup tab's test-microphone button -----------------------------
    if (Test-Scenario 'probe') {
        $dir = New-ScenarioDir 'probe'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25568 -LocalPort 25578 -DataDir (Join-Path $dir 'data') -Register $false
        $server = Start-FakeServer -Port 25568 -LogPath (Join-Path $dir 'server.log')

        # WASAPI devices are picked by the friendly name Windows shows, so the
        # config carries one that cannot exist: `doctor` is where a user finds
        # out that a name matches nothing, while the call still works.
        $raw = Get-Content -LiteralPath $cfg -Raw
        ($raw -replace '\[audio\]', "[audio]`ncapture_device = `"alsa_input.fake`"") |
            Set-Content -LiteralPath $cfg -NoNewline

        # The panel's `test mic` button sends `probe`, and `doctor --capture`
        # runs the same measurement. Windows has no parec, so both have to come
        # back from WASAPI, and the Windows device list has to reject a name it
        # does not know. Whether anyone is talking decides the state - the
        # checks are about the shape of the answer, not its verdict.
        $probeLog = Join-Path $dir 'probe.log'
        $run = Invoke-Interactive -LogPath $probeLog -Arguments @('--config', $cfg, 'ipc') -Script @(
            @{ DelayMs = 1500; Line = 'probe' },
            @{ DelayMs = 5000; Line = 'quit' }
        )
        Check ($run.ExitCode -eq 0) 'ipc exits cleanly after the microphone probe'
        $text = ''
        if (Test-Path -LiteralPath $probeLog) { $text = Get-Content -LiteralPath $probeLog -Raw }
        $state = ''
        if ($text -match '"type":"probe","state":"([a-z]+)"') { $state = $Matches[1] }
        Check ($state -ne '') 'the probe answers the page'
        Check ($state -in @('ok', 'silent', 'none', 'failed')) "the probe state is one the page knows ($state)"
        Check ($text -match '"type":"probe","state":"[a-z]+","message":"[^"]+') 'the probe answer carries a message for the notice line'
        Check (-not ($text -match 'needs parec|cannot start parec')) 'the Windows probe does not ask for parec'

        $doctorLog = Join-Path $dir 'doctor.log'
        $null = Invoke-Cli -LogPath $doctorLog -Arguments @('--config', $cfg, 'doctor', '--capture')
        Check (Test-Log $doctorLog 'capture probe: ') 'doctor --capture records a second from the microphone'
        Check (-not (Test-Log $doctorLog 'needs `parec`')) 'doctor --capture does not ask for parec on Windows'
        Check (-not (Test-Log $doctorLog 'cannot start parec')) 'doctor --capture does not start parec on Windows'
        # A machine with no audio endpoint - a CI runner - leaves Windows with
        # no list to check the configured name against, and doctor stays quiet
        # about it rather than inventing a failure.
        if (Test-Log $doctorLog 'Windows lists ') {
            Check (Test-Log $doctorLog "capture device 'alsa_input.fake' is not one of the Windows microphones") 'doctor rejects a device name Windows does not list'
            Check (Test-Log $doctorLog 'Windows lists ') 'doctor lists the names that would work'
        } else {
            Check (-not (Test-Log $doctorLog 'is not one of the Windows')) 'doctor does not reject a name against an empty device list'
            Skip 'doctor rejects a device name Windows does not list (this machine lists no microphones)'
            Skip 'doctor lists the names that would work (this machine lists no microphones)'
        }

        # The button itself goes through the page: `send("probe")` POSTs to
        # api/command, and the answer arrives in the poll stream. Drive exactly
        # that against a real panel, since the app window hides the log.
        $savedNoBrowser = $env:VOIPDIALER_NO_BROWSER
        $outLog = Join-Path $dir 'panel.out'
        $errLog = Join-Path $dir 'panel.err'
        $panel = $null
        try {
            $env:VOIPDIALER_NO_BROWSER = '1'
            $panel = Start-Process -FilePath $bin -ArgumentList @('--config', $cfg, 'panel') `
                -NoNewWindow -PassThru -RedirectStandardOutput $outLog -RedirectStandardError $errLog
        } finally {
            $env:VOIPDIALER_NO_BROWSER = $savedNoBrowser
        }

        $url = ''
        $panelText = ''
        $deadline = (Get-Date).AddSeconds(10)
        do {
            Start-Sleep -Milliseconds 250
            $panelText = ''
            if (Test-Path -LiteralPath $errLog) { $panelText += Get-Content -LiteralPath $errLog -Raw }
            if (Test-Path -LiteralPath $outLog) { $panelText += Get-Content -LiteralPath $outLog -Raw }
        } while ($panelText -notmatch 'panel: (http://127\.0\.0\.1:\d+/[0-9a-f]{32}/)' -and
                 (Get-Date) -lt $deadline)
        if ($panelText -match 'panel: (http://127\.0\.0\.1:\d+/[0-9a-f]{32}/)') { $url = $Matches[1] }
        Check ($url -ne '') 'the panel prints its tokenised URL'

        if ($url) {
            $page = ''
            try { $page = (Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 5).Content } catch {}
            Check ($page -match 'id="probe"') 'the served page has the test-mic button'
            Check ($page -match 'send\("probe"\)') 'the button sends the probe command'
            Check ($page -match 'id="textnum"') 'the Dial tab has a text button'
            Check ($page -match 'id="boardframe"') 'the messages tab frames the AAWS Messages board'
            Check ($page -match 'const BOARD_URL = "http://10\.0\.0\.150:8089/m"') 'the frame points at the board'
            Check ($page -match 'const PANEL_VERSION = "\d+\.\d+"') 'the page carries its panel version'
            Check ($page -match 'button\[data-text\]') 'contacts and calls rows offer a text button'
            Check ($page -match 'id="callfind"') 'the calls tab has the find box'
            Check ($page -match 'class="hit"') 'a filtered call row draws the line that matched'

            try {
                Invoke-WebRequest -UseBasicParsing -Method POST -Uri ($url + 'api/command') `
                    -Body 'probe' -TimeoutSec 10 | Out-Null
            } catch {}
            $poll = ''
            $deadline = (Get-Date).AddSeconds(10)
            do {
                try {
                    $poll = (Invoke-WebRequest -UseBasicParsing -Uri ($url + 'api/poll?since=0') -TimeoutSec 5).Content
                } catch { $poll = '' }
                if ($poll -match '"type":"probe"') { break }
                Start-Sleep -Milliseconds 250
            } while ((Get-Date) -lt $deadline)
            Check ($poll -match '"type":"probe","state":"[a-z]+","message":"[^"]+') 'the panel hands the probe answer to the page'

            try {
                Invoke-WebRequest -UseBasicParsing -Method POST -Uri ($url + 'api/command') `
                    -Body 'quit' -TimeoutSec 5 | Out-Null
            } catch {}
        }

        if ($panel) {
            Check ($panel.WaitForExit(10000) -or $panel.HasExited) 'the panel exits after the probe'
            if (-not $panel.HasExited) { try { $panel.Kill() } catch {} }
        }

        Stop-FakeServer $server
        Start-Sleep -Milliseconds 300
    }

    # --- the single-file installer ------------------------------------------
    if (Test-Scenario 'installer') {
        $dir = New-ScenarioDir 'installer'
        $installer = if ($Installer) { $Installer } else { Join-Path $root 'MagikDialer.exe' }
        $entry = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\VoIPDialer'

        # The installer records its folder in the Apps entry and refuses -Dir
        # while that entry stands, so on a machine where the app is installed
        # this scenario could only fail or disturb a real install.
        if (-not (Test-Path -LiteralPath $installer)) {
            Skip 'the tracked MagikDialer.exe installs into a chosen folder'
        } elseif (Test-Path -LiteralPath $entry) {
            Skip 'the tracked MagikDialer.exe installs into a chosen folder (VoIPDialer is already installed)'
        } else {
            $stage = Join-Path $dir 'stage'
            New-Item -ItemType Directory -Force -Path (Join-Path $stage 'bin') | Out-Null
            foreach ($name in 'ffmpeg.exe', 'ffplay.exe') {
                [System.IO.File]::WriteAllBytes((Join-Path $stage "bin\$name"), (New-Object byte[] 1MB))
            }
            # The installer downloads ffmpeg from the build CI uses; a stand-in
            # zip keeps the round trip off the network.
            $tools = Join-Path $dir 'tools.zip'
            Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $tools -Force
            $target = Join-Path $dir 'app'

            $savedToolsUrl = $env:VOIPDIALER_FFMPEG_URL
            try {
                $env:VOIPDIALER_FFMPEG_URL = ([uri]$tools).AbsoluteUri
                $run = Start-Process -FilePath $installer -Wait -PassThru `
                    -ArgumentList @('-NoLaunch', '-WithFfmpeg', '-Dir', $target)
            } finally {
                $env:VOIPDIALER_FFMPEG_URL = $savedToolsUrl
            }
            Check ($run.ExitCode -eq 0) 'the installer exits 0'
            Check (Test-Path -LiteralPath (Join-Path $target 'voipdialer-backend.exe')) 'it unpacks the app into the chosen folder'
            foreach ($name in 'ffmpeg.exe', 'ffplay.exe') {
                $path = Join-Path $target $name
                Check ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path).Length -gt 0)) "the installer fetched $name"
            }
            $recorded = $null
            try { $recorded = (Get-ItemProperty -LiteralPath $entry).InstallLocation } catch {}
            # The installer records the folder as its own GetFullPath resolves it,
            # which expands an 8.3 name - and a CI runner's %TEMP% is one
            # (C:\Users\RUNNER~1\...). Compare the resolved forms, not the text.
            $recordedFull = if ($recorded) { [System.IO.Path]::GetFullPath($recorded) } else { '' }
            Check ($recordedFull -eq [System.IO.Path]::GetFullPath($target)) 'the Apps entry records the chosen folder'

            # The installed copy must take the missing-runtime path too: exit 1,
            # log the reason in host.log and start no backend. The hook only
            # skips the modal box, so this runs unattended on a machine with
            # the runtime installed.
            $installedHost = Join-Path $target 'VoIPDialer.exe'
            $hostLog = Join-Path $env:LOCALAPPDATA 'VoIPDialer\host.log'
            Remove-Item -LiteralPath $hostLog -ErrorAction SilentlyContinue
            $savedNoRuntime = $env:VOIPDIALER_TEST_NO_WEBVIEW2
            $env:VOIPDIALER_TEST_NO_WEBVIEW2 = '1'
            $noRuntime = $null
            $noRuntimeExited = $false
            try {
                $noRuntime = Start-Process -FilePath $installedHost -WorkingDirectory $target -PassThru
                $noRuntimeExited = $noRuntime.WaitForExit(30000)
            } finally {
                if ($null -eq $savedNoRuntime) {
                    Remove-Item Env:VOIPDIALER_TEST_NO_WEBVIEW2 -ErrorAction SilentlyContinue
                } else {
                    $env:VOIPDIALER_TEST_NO_WEBVIEW2 = $savedNoRuntime
                }
            }
            if (-not $noRuntimeExited) {
                try { $noRuntime.Kill(); $noRuntime.WaitForExit(5000) | Out-Null } catch {}
            }
            Check $noRuntimeExited 'the installed host exits without the WebView2 runtime'
            Check ($noRuntimeExited -and $noRuntime.ExitCode -eq 1) 'the installed host exits 1 without the runtime'
            $hostLogText = ''
            if (Test-Path -LiteralPath $hostLog) { $hostLogText = Get-Content -LiteralPath $hostLog -Raw }
            Check ($hostLogText -match 'WebView2 runtime not found') 'the installed host log names the missing runtime'
            Check (@(Get-Process -Name 'voipdialer-backend' -ErrorAction SilentlyContinue).Count -eq 0) 'the installed host starts no backend without the runtime'

            Start-Process -FilePath $installer -Wait -ArgumentList @('-Uninstall')
            Check (-not (Test-Path -LiteralPath $entry)) 'the uninstall removes the Apps entry'
            $left = @(Get-ChildItem -LiteralPath $target -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne 'dialer.toml' })
            Check ($left.Count -eq 0) 'the uninstall keeps only dialer.toml'
        }
    }

    # --- doctor --json ------------------------------------------------------
    if (Test-Scenario 'doctor') {
        $dir = New-ScenarioDir 'doctor'
        $cfg = Join-Path $dir 'dialer.toml'
        New-DialerConfig -Path $cfg -Port 25562 -LocalPort 25572 -DataDir (Join-Path $dir 'data') -Register $false
        $server = Start-FakeServer -Port 25562 -LogPath (Join-Path $dir 'server.log')

        $jsonPath = Join-Path $dir 'doctor.json'
        $errorPath = Join-Path $dir 'doctor.err'
        $process = Start-Process -FilePath $bin -ArgumentList @('--config', $cfg, 'doctor', '--json') -NoNewWindow -PassThru -Wait `
            -RedirectStandardOutput $jsonPath -RedirectStandardError $errorPath
        Check ($process.ExitCode -eq 0) 'doctor --json exits 0'

        $ok = $false
        try {
            $doc = Get-Content -LiteralPath $jsonPath -Raw | ConvertFrom-Json
            # A released version number, not a pinned one: it follows upstream.
            $ok = ($doc.ok -eq $true) -and
                ($doc.version -match '^\d+\.\d+\.\d+$') -and
                ($doc.sections[0].name -eq 'config') -and
                ($doc.sections[1].name -eq 'network') -and
                ($doc.sections[1].checks[0].status -eq 'ok') -and
                ($doc.sections[1].checks[0].message -match '25562')
            foreach ($section in $doc.sections) {
                foreach ($check in $section.checks) {
                    if ($check.status -notin @('ok', 'missing', 'failed')) { $ok = $false }
                    if (-not $check.message) { $ok = $false }
                }
            }
        } catch {
            $ok = $false
        }
        Check $ok 'the JSON report has the sections and verdicts'
        $errSize = 0
        if (Test-Path -LiteralPath $errorPath) { $errSize = (Get-Item -LiteralPath $errorPath).Length }
        Check ($errSize -eq 0) 'doctor --json prints nothing on stderr'

        # `doctor --transcribe` times one run of `ai.transcribe_cmd`, which is
        # what `ai.split_turns` multiplies by the number of turns. The model is
        # a stand-in here, so this checks the plumbing and the sentences, not
        # how fast a real model starts.
        $transcriber = Join-Path $dir 'doctor-transcribe.py'
        Set-Content -LiteralPath $transcriber -Value 'print("probe text", end="")' -Encoding ascii
        $aiCfg = Join-Path $dir 'dialer-ai.toml'
        $aiModel = $transcriber.Replace('\', '/')
        New-DialerConfig -Path $aiCfg -Port 25562 -LocalPort 25574 -DataDir (Join-Path $dir 'ai-data') `
            -Register $false -SplitTurns $true -TranscribeCmd "python $aiModel {wav}"
        $plainLog = Join-Path $dir 'doctor-plain.log'
        $null = Invoke-Cli -LogPath $plainLog -Arguments @('--config', $aiCfg, 'doctor')
        Check (Test-Log $plainLog 'turn splitting: on') 'doctor says turn splitting is on'
        Check (-not (Test-Log $plainLog 'transcriber probe')) 'a plain doctor run starts no transcriber'
        $aiLog = Join-Path $dir 'doctor-transcribe.log'
        $null = Invoke-Cli -LogPath $aiLog -Arguments @('--config', $aiCfg, 'doctor', '--transcribe')
        Check (Test-Log $aiLog 'transcriber probe: one run took ') 'doctor --transcribe times one transcriber run'
        Check (Test-Log $aiLog 'at that rate a 10-turn call is about ') 'and turns that timing into a per-call estimate'
        Check (-not (Test-Log $aiLog 'no ai.transcribe_cmd to time')) 'the probe found the command to time'

        Stop-FakeServer $server
    }
} finally {
    foreach ($server in $script:servers) { Stop-FakeServer $server }
    Get-Process -Name 'voipdialer' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "passed: $($script:passed)   failed: $($script:failed)   skipped: $($script:skipped)"
Write-Host "logs: $tmp"
if ($script:failed -ne 0) { exit 1 }
Write-Host 'integration test passed' -ForegroundColor Green
exit 0
