# End-to-end test for TCP/TLS signalling on Windows: runs
# zig-out\bin\voipdialer.exe against tests\fake_sip_tcp.py, the same way
# tests\tcp_test.sh does on Linux.
#
# It covers a plain TCP call and a TLS one (registration, INVITE/ACK/BYE, RTP,
# the recording), the TCP reconnect paths (a dropped connection while idle and
# in the middle of a call, with the dialog re-anchored by a re-INVITE), an
# inbound re-INVITE applied or refused 488, re-INVITE glare and its retry, a
# session refresh refused 491 or crossed by a far-end offer, a call the far end
# refuses 486, a re-INVITE cancelled 487 and one that is never answered.
#
# The Linux suite also runs Opus and SRTP cases. Those need libopus and
# libcrypto, which a Windows Python does not ship (the fake server loads
# libcrypto.so.3 there); this script reports them as SKIP rather than failing.
# SRTP over UDP and the Opus codec are covered by windows\integration-test.ps1.
#
# TLS needs openssl to make a throwaway self-signed certificate (Git for Windows
# ships one); without it only the TLS case is skipped.
#
# Usage: .\windows\tcp-test.ps1 [-SkipBuild] [-Only reconnect]

[CmdletBinding()]
param(
    [switch]$SkipBuild,
    [string]$Only = ''
)

$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$bin = Join-Path $root 'zig-out\bin\voipdialer.exe'
$serverScript = Join-Path $root 'tests\fake_sip_tcp.py'
$tmp = Join-Path $env:TEMP 'voipdialer-tcp'
$rmsScript = Join-Path $tmp 'wav_rms.py'
$cert = Join-Path $tmp 'cert.pem'
$key = Join-Path $tmp 'key.pem'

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

# Polls a log for a line until it appears or the deadline passes. The fake
# servers flush as they write, but a line only lands once the process has read
# the request off the socket, and Stop-FakeTcpServer's Kill can win that race
# on a loaded runner: the client's last request is still in flight.
function Wait-Log([string]$path, [string]$text, [int]$TimeoutMs = 5000) {
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ($true) {
        if (Test-Log $path $text) { return $true }
        if ([DateTime]::UtcNow -ge $deadline) { return $false }
        Start-Sleep -Milliseconds 50
    }
}

function Get-Zig {
    $command = Get-Command zig -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    return Join-Path $env:LOCALAPPDATA 'Programs\zig-x86_64-windows-0.14.1\zig.exe'
}

function Get-Python {
    # Prefer a full install: the Microsoft Store alias on PATH is a stub that
    # cannot run a script.
    $known = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python313\python.exe'
    if (Test-Path -LiteralPath $known) { return $known }
    $command = Get-Command python -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    throw 'python is required to run tests\fake_sip_tcp.py'
}

function Get-OpenSsl {
    $command = Get-Command openssl -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $candidates = @(
        (Join-Path $env:ProgramFiles 'Git\usr\bin\openssl.exe'),
        (Join-Path $env:ProgramFiles 'Git\mingw64\bin\openssl.exe'),
        'C:\msys64\ucrt64\bin\openssl.exe'
    )
    foreach ($path in $candidates) {
        if ($path -and (Test-Path -LiteralPath $path)) { return $path }
    }
    return $null
}

function Test-Scenario([string]$Name) {
    if ($Only -and $Name -notlike $Only) { return $false }
    Write-Host "`n== $Name =="
    return $true
}

function New-ScenarioDir([string]$Name) {
    $dir = Join-Path $tmp $Name
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return $dir
}

function New-TcpConfig {
    param(
        [string]$Path,
        [int]$Port,
        [int]$LocalPort,
        [string]$DataDir,
        [string]$Transport = 'tcp',
        [bool]$Audio = $true,
        [bool]$Capture = $false,
        [bool]$Record = $false,
        [string]$Codec = 'pcmu',
        [int]$Keepalive = 0
    )

    $data = $DataDir -replace '\\', '/'
    $audioText = if ($Audio) { 'true' } else { 'false' }
    $captureText = if ($Capture) { 'true' } else { 'false' }
    $recordText = if ($Record) { 'true' } else { 'false' }
    $lines = @(
        '[server]'
        'host = "127.0.0.1"'
        "port = $Port"
        "local_port = $LocalPort"
        'domain = "127.0.0.1"'
        "transport = `"$Transport`""
        'tls_verify = false'
    )
    if ($Keepalive -gt 0) { $lines += "keepalive_secs = $Keepalive" }
    $lines += @(
        ''
        '[account]'
        'username = "1001"'
        'password = "secret"'
        'number = "1001"'
        ''
        '[audio]'
        "enabled = $audioText"
        "capture = $captureText"
        'playback = false'
        "record = $recordText"
        "codec = `"$Codec`""
        ''
        '[storage]'
        "dir = `"$data`""
    )
    Set-Content -LiteralPath $Path -Value $lines -Encoding ascii
}

function Start-FakeTcpServer {
    param(
        [int]$Port,
        [string]$LogPath,
        [hashtable]$Environment = @{}
    )

    # `SetEnvironmentVariable(name, $null)` deletes the variable in Windows
    # PowerShell 5.1 but leaves it set to "" in PowerShell 7, which is what CI
    # runs. An empty `MEDIA_PORT` then reaches the fake server, whose `int()`
    # raises on "", so a variable is removed rather than blanked and an empty
    # value means "not set".
    $saved = @{}
    foreach ($name in $Environment.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
        $value = [string]$Environment[$name]
        if ($value) { [Environment]::SetEnvironmentVariable($name, $value) }
    }
    try {
        $process = Start-Process -FilePath (Get-Python) `
            -ArgumentList @($serverScript, $Port) `
            -NoNewWindow -PassThru `
            -RedirectStandardOutput $LogPath `
            -RedirectStandardError "$LogPath.err"
    } finally {
        foreach ($name in $Environment.Keys) {
            Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
            if ($saved[$name]) { [Environment]::SetEnvironmentVariable($name, [string]$saved[$name]) }
        }
    }
    $script:servers += $process
    Start-Sleep -Milliseconds 900
    if ($process.HasExited) {
        $err = ''
        if (Test-Path -LiteralPath "$LogPath.err") {
            $err = (Get-Content -LiteralPath "$LogPath.err" -Raw -ErrorAction SilentlyContinue)
        }
        throw "fake SIP/TCP server for port $Port exited: $err"
    }
    return $process
}

function Stop-FakeTcpServer([System.Diagnostics.Process]$Process) {
    if ($Process -and -not $Process.HasExited) {
        try { $Process.Kill() } catch {}
        try { $Process.WaitForExit(5000) | Out-Null } catch {}
    }
    Start-Sleep -Milliseconds 200
}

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

# Feeds keystrokes with delays, like `( sleep 3; echo s ) | voipdialer call`.
function Invoke-Interactive {
    param(
        [string]$LogPath,
        [string[]]$Arguments,
        [object[]]$Script,
        [int]$TimeoutSeconds = 45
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
        if ($step.DelayMs) { Start-Sleep -Milliseconds $step.DelayMs }
        if ($null -ne $step.Line) {
            $process.StandardInput.WriteLine([string]$step.Line)
            $process.StandardInput.Flush()
        }
    }

    $timedOut = -not $process.WaitForExit($TimeoutSeconds * 1000)
    if ($timedOut) {
        try { $process.Kill() } catch {}
        try { $process.WaitForExit(5000) | Out-Null } catch {}
    }
    $text = $out.Result + $err.Result
    Set-Content -LiteralPath $LogPath -Value $text -Encoding UTF8
    return @{ ExitCode = $process.ExitCode; TimedOut = $timedOut }
}

function Get-FirstWav([string]$DataDir) {
    $recordings = Join-Path $DataDir 'recordings'
    if (-not (Test-Path -LiteralPath $recordings)) { return $null }
    $file = Get-ChildItem -LiteralPath $recordings -Filter '*.wav' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $file) { return $null }
    return $file.FullName
}

function Test-WavTone([string]$WavPath, [string]$Label) {
    if (-not $WavPath -or -not (Test-Path -LiteralPath $WavPath)) {
        Fail "$Label - no recording file"
        return
    }
    $code = 1
    try {
        & (Get-Python) $rmsScript $WavPath
        $code = $LASTEXITCODE
    } catch {}
    Check ($code -eq 0) "$Label recorded remote audio"
}

# The fake server logs `TCP connected` once per connection; the BYE of a call
# that outlived a drop has to arrive on the second one.
function Test-ByeOnSecondConnection([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $connections = 0
    $byeOn = 0
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -like '*TCP connected*') { $connections++ }
        if ($line -like '*<- BYE*') { $byeOn = $connections }
    }
    return ($byeOn -ge 2)
}

# A first number for a regex capture in a log, or $null.
function Get-LogCapture([string]$Path, [string]$Pattern) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $match = Select-String -LiteralPath $Path -Pattern $Pattern -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $match) { return $null }
    return $match.Matches[0].Groups[1].Value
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

if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
New-Item -ItemType Directory -Path $tmp -Force | Out-Null

$rms = @'
import math, struct, sys

data = open(sys.argv[1], "rb").read()[44:]
samples = struct.unpack("<%dh" % (len(data) // 2), data)
rms = math.sqrt(sum(v * v for v in samples) / len(samples)) if samples else 0
print("  recording rms=%.0f" % rms)
sys.exit(0 if rms > 100 else 1)
'@
Set-Content -LiteralPath $rmsScript -Value $rms -Encoding ascii

$openssl = Get-OpenSsl
$tlsReady = $false
if ($openssl) {
    # openssl writes its key-generation progress to stderr, which PowerShell
    # turns into an error record under `Stop`; let that one command be loud
    # only through its exit code.
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $openssl req -x509 -newkey rsa:2048 -nodes -subj '/CN=localhost' `
            -keyout $key -out $cert -days 1 2>&1 | Out-Null
    } finally {
        $ErrorActionPreference = $previous
    }
    $tlsReady = ($LASTEXITCODE -eq 0) -and (Test-Path -LiteralPath $cert) -and (Test-Path -LiteralPath $key)
}
if (-not $tlsReady) {
    Write-Host 'openssl not found: the TLS case will be skipped'
}

Get-Process -Name 'voipdialer' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

try {
    # --- plain TCP and TLS: register, call, media, recording ----------------
    foreach ($case in @(
        @{ Label = 'tcp'; Port = 25170; Local = 25270; Media = 26000; Tls = $false },
        @{ Label = 'tls'; Port = 25171; Local = 25271; Media = 26010; Tls = $true }
    )) {
        if (-not (Test-Scenario $case.Label)) { continue }
        if ($case.Tls -and -not $tlsReady) {
            Skip 'tls: no openssl to make a certificate'
            continue
        }

        $dir = New-ScenarioDir $case.Label
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port $case.Port -LocalPort $case.Local `
            -DataDir (Join-Path $dir 'data') -Transport $(if ($case.Tls) { 'tls' } else { 'tcp' }) -Record $true
        $envs = @{ MEDIA_PORT = "$($case.Media)"; LOG = $slog }
        if ($case.Tls) {
            $envs.TLS = '1'
            $envs.CERT = $cert
            $envs.KEY = $key
        }
        $server = Start-FakeTcpServer -Port $case.Port -LogPath (Join-Path $dir 'server.out') -Environment $envs

        $regLog = Join-Path $dir 'register.log'
        $code = Invoke-Cli -LogPath $regLog -Arguments @('--config', $cfg, 'register')
        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ DelayMs = 1200; Line = 'status' },
            @{ DelayMs = 1200; Line = 'hangup' }
        )
        Start-Sleep -Milliseconds 400
        Stop-FakeTcpServer $server

        $label = $case.Label
        Check ($code -eq 0) "$label registration succeeded"
        Check (Test-Log $regLog 'Registered') "$label registration was acknowledged"
        Check (-not $run.TimedOut) "$label call finished before its timeout"
        Check (Test-Log $callLog 'call connected') "$label call connected"
        Check ($run.ExitCode -eq 0) "$label call ended cleanly"
        Check (Test-Log $slog 'INVITE') "$label server saw INVITE"
        Check (Test-Log $slog 'ACK received') "$label server saw ACK"
        Check (Test-Log $slog 'BYE') "$label server saw BYE"
        if ($case.Tls) {
            Check (Test-Log $slog 'TLS handshake ok') "$label TLS handshake completed"
        }
        Check (Test-LogRegex $slog 'media target 127\.0\.0\.1:[1-9]') "$label parsed the client's media port"
        Test-WavTone (Get-FirstWav (Join-Path $dir 'data')) "$label recording"
    }

    # --- the Opus/SRTP media cases need libraries Windows Python lacks -----
    if (Test-Scenario 'media-codecs') {
        Skip 'opus over TCP: the fake server needs libopus (covered over UDP on Windows)'
        Skip 'SRTP over TCP: the fake server needs libcrypto (covered over UDP on Windows)'
    }

    # --- a dropped connection while idle: reconnect and re-register --------
    if (Test-Scenario 'reconnect') {
        $dir = New-ScenarioDir 'reconnect'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25174 -LocalPort 25274 -DataDir (Join-Path $dir 'data') -Audio $false
        # Four seconds, not the Linux suite's two: registering again after a
        # drop costs a round trip here, and a two-second window can close before
        # the client has sent anything.
        $server = Start-FakeTcpServer -Port 25174 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ DROP_AFTER = '4'; LOG = $slog }

        $shellLog = Join-Path $dir 'shell.log'
        $run = Invoke-Interactive -LogPath $shellLog -Arguments @('--config', $cfg, 'shell') -Script @(
            @{ DelayMs = 9000; Line = 'quit' }
        )
        Stop-FakeTcpServer $server

        Check ($run.ExitCode -eq 0) 'reconnect shell exited cleanly'
        Check (Test-Log $shellLog 'signalling connection lost') 'reconnect: drop detected'
        Check (Test-Log $shellLog 'signalling reconnected') 'reconnect: connection re-established'
        Check ((Get-LogCount $slog 'TCP connected') -ge 2) 'reconnect: server saw a second connection'
        Check ((Get-LogCount $slog 'digest accepted') -ge 2) 'reconnect: re-registered automatically'
    }

    # --- a call outlives a dropped connection: the dialog is re-anchored ---
    if (Test-Scenario 'reconnect-call') {
        $dir = New-ScenarioDir 'reconnect-call'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25175 -LocalPort 25275 -DataDir (Join-Path $dir 'data') -Keepalive 5
        $server = Start-FakeTcpServer -Port 25175 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ DROP_AFTER = '3'; DROP_ONCE = '1'; MEDIA_PORT = '26040'; LOG = $slog }

        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ DelayMs = 9000; Line = 'hangup' }
        )
        Stop-FakeTcpServer $server

        Check ($run.ExitCode -eq 0) 'mid-call reconnect exited cleanly'
        Check (Test-Log $callLog 'signalling connection lost') 'mid-call: drop detected'
        Check (Test-Log $callLog 'signalling reconnected') 'mid-call: connection re-established'
        Check ((Test-Log $callLog 'call connected') -and -not (Test-Log $callLog 'remote party hung up')) `
            'mid-call: call stayed up'
        Check (Test-Log $callLog 'call re-established') 'mid-call: dialog re-anchored with a re-INVITE'
        Check ((Get-LogCount $slog 'INVITE sip') -ge 2) 'mid-call: server saw the re-INVITE'
        Check ((Get-LogCount $slog 'ACK received') -ge 2) 'mid-call: server saw the ACK for it'
        Check (Test-ByeOnSecondConnection $slog) 'mid-call: BYE arrived on the new connection'
        Skip 'mid-call: media kept flowing across the drop (no capture source on this runner)'
    }

    # --- inbound re-INVITE: applied as hold, bad codec refused 488 ---------
    if (Test-Scenario 'reinvite') {
        $dir = New-ScenarioDir 'reinvite'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25176 -LocalPort 25276 -DataDir (Join-Path $dir 'data') -Audio $false
        $server = Start-FakeTcpServer -Port 25176 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ REINVITE_AFTER = '2'; REINVITE_BAD_CODEC_AFTER = '3'; MEDIA_PORT = '26050'; LOG = $slog }

        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ DelayMs = 6000; Line = 'status' },
            @{ DelayMs = 1000; Line = 'hangup' }
        )
        Stop-FakeTcpServer $server

        Check ($run.ExitCode -eq 0) 're-INVITE call exited cleanly'
        Check (Test-Log $slog 'sending re-INVITE') 're-INVITE: server sent one'
        Check (Test-Log $slog 're-INVITE answered 200') 're-INVITE: answered 200 with SDP'
        Check (Test-Log $callLog 're-INVITE accepted: call on hold') 're-INVITE: client accepted and applied the hold'
        Check (Test-Log $callLog 'held:       yes') 're-INVITE: status says the call is held'
        Check (Test-Log $slog 'ACK sent for re-INVITE') 're-INVITE: ACK sent for the answer'
        Check (Test-Log $slog 'sending re-INVITE (bad codec)') 're-INVITE: a codec-dropping offer was sent'
        Check (Test-Log $slog 'codec re-INVITE answered 488') 're-INVITE: codec-dropping offer answered 488'
        Check (Test-Log $callLog "re-INVITE refused: offer drops the call's codec") `
            're-INVITE: client says why it refused'
        Check ((Test-Log $callLog 'call connected') -and -not (Test-Log $callLog 'remote party hung up')) `
            're-INVITE: call stayed up'
        Check ((Test-Log $slog 'BYE') -and ($run.ExitCode -eq 0)) 're-INVITE: BYE still ended the call'
    }

    # --- both sides re-INVITE at once: 491, retry, both offers settled -----
    if (Test-Scenario 'glare') {
        $dir = New-ScenarioDir 'glare'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25177 -LocalPort 25277 -DataDir (Join-Path $dir 'data') -Audio $false
        $server = Start-FakeTcpServer -Port 25177 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ GLARE = '1'; DROP_AFTER = '3'; DROP_ONCE = '1'; MEDIA_PORT = '26055'; LOG = $slog }

        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ DelayMs = 10000; Line = 'status' },
            @{ DelayMs = 1000; Line = 'hangup' }
        ) -TimeoutSeconds 60
        Stop-FakeTcpServer $server

        Check ($run.ExitCode -eq 0) 'glare: call exited cleanly'
        Check (Test-Log $slog "glare: crossing the caller's re-INVITE") "glare: the server crossed the caller's re-INVITE"
        Check (Test-Log $slog "answered the caller's re-INVITE 491") "glare: the caller's offer was answered 491"
        Check (Test-Log $slog 'our glare re-INVITE answered 491') 'glare: the caller refused our overlapping offer with 491'
        Check (Test-Log $slog 'ACK for the refused INVITE (cseq') 'glare: the caller ACKed the 491 it got'
        Check (Test-Log $callLog 're-INVITE glare: retrying in') 'glare: the caller retried after a random wait'
        Check (Test-Log $slog 're-INVITE accepted') 'glare: the retry was accepted'
        Check (Test-Log $callLog 'call re-established on the new signalling connection') `
            'glare: the call was re-anchored after the retry'
        Check ((Test-Log $callLog 'call connected') -and -not (Test-Log $callLog 'remote party hung up')) `
            'glare: the call stayed up'
    }

    # --- a far-end offer crosses a session refresh -------------------------
    if (Test-Scenario 'refresh-glare') {
        $dir = New-ScenarioDir 'refresh-glare'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25179 -LocalPort 25279 -DataDir (Join-Path $dir 'data') -Audio $false
        $server = Start-FakeTcpServer -Port 25179 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ SESSION_TIMER = '4'; REFRESH_GLARE = '1'; MEDIA_PORT = '26065'; LOG = $slog }

        $callLog = Join-Path $dir 'call.log'
        # The hold retry lands about 2 s in; the next refresh after it is the
        # sendonly one this checks, so the window has to cover three beats of
        # the 4 s timer (they fire every 2 s).
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ DelayMs = 8000; Line = 'status' },
            @{ DelayMs = 1000; Line = 'hangup' }
        ) -TimeoutSeconds 60
        Stop-FakeTcpServer $server

        Check ($run.ExitCode -eq 0) 'refresh glare: call exited cleanly'
        Check (Test-Log $slog "refresh glare: crossing it with our own offer") "refresh glare: the server crossed the caller's refresh"
        Check (Test-Log $slog 'our glare re-INVITE answered 491') 'refresh glare: the caller refused our offer with 491'
        Check (Test-Log $callLog 're-INVITE refused as glare (ours is pending)') `
            'refresh glare: the caller says its own offer was pending'
        Check (Test-Log $slog "caller's refresh answered after our offer backed out") `
            'refresh glare: the withheld refresh was answered after ours backed out'
        Check ((Test-Log $slog 'hold retry answered 200') -and
            (Test-Log $callLog 're-INVITE accepted: call on hold')) `
            "refresh glare: the far end's retry was accepted"
        Check ((Get-LogCount $slog "caller's re-INVITE (sendonly)") -ge 1) `
            'refresh glare: the timer kept refreshing the now-held call'
        Check (Test-Log $callLog 'held:       yes') 'refresh glare: status says the call is held'
        Check ((Test-Log $callLog 'call connected') -and -not (Test-Log $callLog 'remote party hung up')) `
            'refresh glare: the call stayed up'
        Check (Test-Log $slog 'BYE') 'refresh glare: BYE still ended the call'
    }

    # --- a refresh refused 491: back out, retry with a fresh CSeq ----------
    if (Test-Scenario 'refresh-retry') {
        $dir = New-ScenarioDir 'refresh-retry'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25181 -LocalPort 25281 -DataDir (Join-Path $dir 'data') -Audio $false
        $server = Start-FakeTcpServer -Port 25181 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ REFRESH_491 = '1'; SESSION_TIMER = '4'; MEDIA_PORT = '26080'; LOG = $slog }

        $callLog = Join-Path $dir 'call.log'
        # The retry waits 2.1-4 s and call setup can take a few more, so leaving
        # room for a third refresh costs only a few seconds here.
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ DelayMs = 20000; Line = 'status' },
            @{ DelayMs = 1000; Line = 'hangup' }
        ) -TimeoutSeconds 60
        Stop-FakeTcpServer $server

        $refused = Get-LogCapture $slog 'answered the caller.s refresh 491 \(cseq ([0-9]+)'
        $retried = Get-LogCapture $slog 're-INVITE accepted \(cseq ([0-9]+)'

        Check ($run.ExitCode -eq 0) 'refresh 491: call exited cleanly'
        Check (Test-Log $slog "answered the caller's refresh 491") "refresh 491: the server refused the caller's refresh"
        Check (Test-Log $callLog 're-INVITE glare: retrying in') 'refresh 491: the client says it will retry after a wait'
        Check (Test-Log $slog 're-INVITE accepted') 'refresh 491: the retry was accepted'
        Check ($refused -and $retried -and ([int]$retried -gt [int]$refused)) `
            "refresh 491: the retry carried a fresh CSeq ($refused -> $retried)"
        Check ($refused -and (Test-Log $slog "ACK for the refused INVITE (cseq $refused)")) `
            'refresh 491: the refused refresh was ACKed'
        Check (-not (Test-Log $callLog 'session refresh failed')) 'refresh 491: the refresh did not fail'
        Check ((Get-LogCount $slog "caller's re-INVITE (sendrecv") -ge 3) `
            'refresh 491: the timer kept refreshing after the retry'
        Check ((Test-Log $callLog 'state:      active') -and
            -not (Test-Log $callLog 'held:       yes') -and
            -not (Test-Log $callLog 'session timer expired')) `
            'refresh 491: the call stayed up and unheld'
        Check (Test-Log $slog 'BYE') 'refresh 491: BYE still ended the call'
    }

    # --- every refresh refused: name the collision and back off ------------
    if (Test-Scenario 'refresh-collision') {
        $dir = New-ScenarioDir 'refresh-collision'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25182 -LocalPort 25282 -DataDir (Join-Path $dir 'data') -Audio $false
        $server = Start-FakeTcpServer -Port 25182 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ REFRESH_491 = '99'; SESSION_TIMER = '4'; MEDIA_PORT = '26081'; LOG = $slog }

        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ DelayMs = 9000; Line = 'status' },
            @{ DelayMs = 1000; Line = 'hangup' }
        ) -TimeoutSeconds 60
        Stop-FakeTcpServer $server

        Check ($run.ExitCode -eq 0) 'refresh collision: call exited cleanly'
        Check ((Get-LogCount $slog "answered the caller's refresh 491") -eq 2) `
            'refresh collision: both attempts were refused'
        Check (Test-Log $callLog 're-INVITE still colliding after the retry (491 Request Pending)') `
            'refresh collision: the client names the second collision'
        Check (Test-Log $callLog 'session refresh failed: CallRejected; retrying in a minute') `
            'refresh collision: the client backs off instead of hanging up'
        Check ((Get-LogCount $slog 'ACK for the refused INVITE') -eq 2) `
            'refresh collision: both refusals were ACKed'
        Check ((Test-Log $callLog 'state:      active') -and
            -not (Test-Log $callLog 'held:       yes') -and
            -not (Test-Log $callLog 'session timer expired')) `
            'refresh collision: the call stayed up and unheld'
        Check (Test-Log $slog 'BYE') 'refresh collision: BYE still ended the call'
    }

    # --- a call refused outright: the refusal is ACKed in the transaction --
    if (Test-Scenario 'refused') {
        $dir = New-ScenarioDir 'refused'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25183 -LocalPort 25283 -DataDir (Join-Path $dir 'data') -Audio $false
        $server = Start-FakeTcpServer -Port 25183 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ REJECT_CALL = '486'; MEDIA_PORT = '26082'; LOG = $slog }

        $callLog = Join-Path $dir 'call.log'
        $code = Invoke-Cli -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002')
        # The ACK for the 486 goes out as the client exits, so give the server
        # time to read it before the kill takes its log with it.
        Wait-Log $slog 'ACK for the refused INVITE (cseq' 5000 | Out-Null
        Stop-FakeTcpServer $server

        Check ($code -ne 0) 'refused call: the command failed'
        Check (Test-Log $slog 'call refused 486 Busy Here') 'refused call: the server refused it'
        Check (Test-Log $callLog 'call rejected: 486 Busy Here') 'refused call: the client names the status'
        Check (Test-Log $slog 'ACK for the refused INVITE (cseq') 'refused call: the refusal was ACKed'
        Check (-not (Test-Log $callLog 'call connected')) 'refused call: no dialog was reported'
    }

    # --- a re-INVITE cancelled 487: report it and leave the call up --------
    if (Test-Scenario 'reinvite-reject') {
        $dir = New-ScenarioDir 'reinvite-reject'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25178 -LocalPort 25278 -DataDir (Join-Path $dir 'data') -Audio $false
        $server = Start-FakeTcpServer -Port 25178 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ REJECT_REINVITE = '487'; DROP_AFTER = '3'; DROP_ONCE = '1'; MEDIA_PORT = '26060'; LOG = $slog }

        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ DelayMs = 6000; Line = 'status' },
            @{ DelayMs = 1000; Line = 'hangup' }
        )
        Stop-FakeTcpServer $server

        Check ($run.ExitCode -eq 0) '487: call exited cleanly'
        Check (Test-Log $slog "caller's re-INVITE answered 487") '487: the server refused the re-INVITE'
        Check (Test-Log $callLog 're-INVITE cancelled by the far end (487 Request Terminated)') `
            '487: the client names the cancellation'
        Check (Test-Log $callLog 'call not re-established after reconnect: CallRejected') `
            '487: the re-anchor was reported as failed'
        Check (Test-Log $slog 'ACK for the refused INVITE (cseq') '487: the rejection was ACKed'
        Check ((Test-Log $callLog 'call connected') -and -not (Test-Log $callLog 'remote party hung up')) `
            '487: the call stayed up'
        Check (Test-Log $slog 'BYE') '487: BYE still ended the call'
    }

    # --- a re-INVITE never answered: time out and leave the call as it was -
    if (Test-Scenario 'reinvite-timeout') {
        $dir = New-ScenarioDir 'reinvite-timeout'
        $cfg = Join-Path $dir 'dialer.toml'
        $slog = Join-Path $dir 'server.log'
        New-TcpConfig -Path $cfg -Port 25180 -LocalPort 25280 -DataDir (Join-Path $dir 'data') -Audio $false
        $server = Start-FakeTcpServer -Port 25180 -LogPath (Join-Path $dir 'server.out') `
            -Environment @{ IGNORE_REINVITE = '1'; DROP_AFTER = '3'; DROP_ONCE = '1'; MEDIA_PORT = '26070'; LOG = $slog }

        # The re-INVITE waits 8 s for an answer, so the hangup comes after that.
        $callLog = Join-Path $dir 'call.log'
        $run = Invoke-Interactive -LogPath $callLog -Arguments @('--config', $cfg, 'call', '1002') -Script @(
            @{ DelayMs = 14000; Line = 'status' },
            @{ DelayMs = 1000; Line = 'hangup' }
        ) -TimeoutSeconds 60
        Stop-FakeTcpServer $server

        Check ($run.ExitCode -eq 0) 'timeout: call exited cleanly'
        Check (Test-Log $slog "ignoring the caller's re-INVITE: no answer") `
            'timeout: the server saw the re-INVITE and stayed silent'
        Check (Test-Log $callLog 're-INVITE timed out: no answer, call left as it was') `
            'timeout: the client reports the missing answer'
        Check (Test-Log $callLog 'call not re-established after reconnect: Timeout') `
            'timeout: the re-anchor was reported as failed'
        Check (-not (Test-Log $callLog 'call re-established on the new signalling connection')) `
            'timeout: the client did not claim a re-anchor'
        Check ((Test-Log $callLog 'state:      active') -and
            -not (Test-Log $callLog 'held:       yes') -and
            -not (Test-Log $callLog 'remote party hung up')) `
            'timeout: the call stayed up and unheld'
        Check (Test-Log $slog 'BYE') 'timeout: BYE still ended the call'
    }
} finally {
    foreach ($server in $script:servers) { Stop-FakeTcpServer $server }
    Get-Process -Name 'voipdialer' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "passed: $($script:passed)   failed: $($script:failed)   skipped: $($script:skipped)"
Write-Host "logs: $tmp"
if ($script:failed -ne 0) { exit 1 }
Write-Host 'tcp test passed' -ForegroundColor Green
