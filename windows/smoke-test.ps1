# Smoke test the packaged Windows app: window startup, backend lifecycle,
# token redaction, unauthenticated HTTP refusal and clean shutdown.
#
# Run after build-windows.ps1; it leaves no app or backend process behind.

[CmdletBinding()]
param(
    [int]$TimeoutSeconds = 20
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$dist = Join-Path $root 'dist\VoIPDialer'
$hostExe = Join-Path $dist 'VoIPDialer.exe'
$log = Join-Path $env:LOCALAPPDATA 'VoIPDialer\host.log'

$script:failures = 0
function Pass([string]$message) { Write-Host "  PASS  $message" -ForegroundColor Green }
function Fail([string]$message) {
    Write-Host "  FAIL  $message" -ForegroundColor Red
    $script:failures++
}
function Check([bool]$condition, [string]$message) {
    if ($condition) { Pass $message } else { Fail $message }
}

function Get-AppProcesses {
    @(Get-Process -Name 'VoIPDialer' -ErrorAction SilentlyContinue)
}

function Get-BackendProcesses {
    @(Get-Process -Name 'voipdialer-backend' -ErrorAction SilentlyContinue)
}

function Get-PanelPort([int[]]$backendPids) {
    if (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) {
        $listener = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object {
                $backendPids -contains $_.OwningProcess -and
                $_.LocalAddress -eq '127.0.0.1'
            } |
            Select-Object -First 1
        if ($listener) { return [int]$listener.LocalPort }
    }

    # Fallback for systems without the NetTCPIP module.
    foreach ($line in (netstat -ano -p tcp 2>$null)) {
        if ($line -match '^\s*TCP\s+127\.0\.0\.1:(\d+)\s+\S+\s+LISTENING\s+(\d+)\s*$' -and
            $backendPids -contains [int]$matches[2]) {
            return [int]$matches[1]
        }
    }
    return 0
}

function Get-HttpCode([string]$url, [string[]]$curlOptions = @()) {
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        $arguments = @('-s', '-o', 'NUL', '-w', '%{http_code}', '--max-time', '3') +
            $curlOptions + @($url)
        return (& $curl.Source @arguments 2>$null)
    }

    try {
        $request = [System.Net.WebRequest]::Create($url)
        $request.Method = 'GET'
        $request.Timeout = 3000
        $response = $request.GetResponse()
        $code = [int]$response.StatusCode
        $response.Close()
        return [string]$code
    } catch {
        if ($_.Exception.Response) {
            return [string][int]$_.Exception.Response.StatusCode
        }
        return '000'
    }
}

if ((Get-AppProcesses).Count -gt 0) {
    throw 'VoIP Dialer is already running; close it before the smoke test.'
}
if ((Get-BackendProcesses).Count -gt 0) {
    throw 'A voipdialer backend is already running; stop it before the smoke test.'
}
if (-not (Test-Path $hostExe)) {
    throw "Build the app first: $hostExe is missing."
}

# `doctor` probes a SIP port nobody may be listening on. It used to pass a
# POSIX timeval to Winsock's SO_RCVTIMEO, which reads as "no timeout" and made
# the endpoint wait forever when it shut its receive thread down.
$backendExe = Join-Path $dist 'voipdialer-backend.exe'
$doctorOut = Join-Path $env:TEMP 'voipdialer-doctor.out'
$doctorErr = Join-Path $env:TEMP 'voipdialer-doctor.err'
$doctor = $null
try {
    Remove-Item $doctorOut, $doctorErr -ErrorAction SilentlyContinue
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $doctor = Start-Process -FilePath $backendExe -ArgumentList 'doctor' `
        -WorkingDirectory $dist -NoNewWindow -PassThru `
        -RedirectStandardOutput $doctorOut -RedirectStandardError $doctorErr
    $finished = $doctor.WaitForExit(15000)
    $sw.Stop()
    Check $finished ("doctor exits without a SIP server ({0:N1}s)" -f $sw.Elapsed.TotalSeconds)

    $doctorText = ''
    if (Test-Path $doctorOut) { $doctorText += Get-Content $doctorOut -Raw }
    if (Test-Path $doctorErr) { $doctorText += Get-Content $doctorErr -Raw }
    Check ($doctorText -match 'all good|some checks need attention') `
        'doctor reaches its summary'
}
finally {
    if ($doctor -and -not $doctor.HasExited) {
        & taskkill /PID $doctor.Id /T /F 2>$null | Out-Null
    }
    Remove-Item $doctorOut, $doctorErr -ErrorAction SilentlyContinue
}

# A machine without the WebView2 runtime must say so, start no backend and
# exit 1. VOIPDIALER_TEST_NO_WEBVIEW2 takes that path without the modal box,
# which would wait for a click, so it can be checked on a machine that has it.
Remove-Item $log -ErrorAction SilentlyContinue
$savedNoRuntime = $env:VOIPDIALER_TEST_NO_WEBVIEW2
$env:VOIPDIALER_TEST_NO_WEBVIEW2 = '1'
$noRuntime = $null
try {
    $noRuntime = Start-Process -FilePath $hostExe -WorkingDirectory $dist -PassThru
    $noRuntimeExited = $noRuntime.WaitForExit($TimeoutSeconds * 1000)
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
Check $noRuntimeExited 'without the WebView2 runtime the host exits'
Check ($noRuntimeExited -and $noRuntime.ExitCode -eq 1) 'without the runtime the host exits 1'
$noRuntimeLog = ''
if (Test-Path $log) { $noRuntimeLog = Get-Content $log -Raw }
Check ($noRuntimeLog -match 'WebView2 runtime not found') 'the host log names the missing runtime'
Check ((Get-BackendProcesses).Count -eq 0) 'without the runtime no backend starts'

Remove-Item $log -ErrorAction SilentlyContinue

$app = $null
try {
    $app = Start-Process -FilePath $hostExe -WorkingDirectory $dist -PassThru
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Start-Sleep -Milliseconds 250
        $app.Refresh()
    } while (-not $app.HasExited -and
             $app.MainWindowTitle -ne 'VoIP Dialer' -and
             (Get-Date) -lt $deadline)

    Check (-not $app.HasExited) 'the app stays running'
    Check ($app.MainWindowTitle -eq 'VoIP Dialer') 'the window opens'

    # The window opens and the backend starts in parallel, so on a cold machine
    # neither the process nor its listener is there the instant the title does.
    $backends = @()
    $deadline = (Get-Date).AddSeconds(10)
    do {
        $backends = Get-BackendProcesses
        if ($backends.Count -gt 0) { break }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $deadline)
    Check ($backends.Count -ge 1) 'the backend starts'

    $backendCount = (Get-BackendProcesses).Count
    $backendPids = @($backends | ForEach-Object { $_.Id })
    $port = 0
    $deadline = (Get-Date).AddSeconds(10)
    do {
        $port = if ($backendPids.Count -gt 0) { Get-PanelPort $backendPids } else { 0 }
        if ($port -gt 0) { break }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $deadline)
    Check ($port -gt 0) 'the panel listens on loopback'

    $deadline = (Get-Date).AddSeconds(10)
    $text = ''
    do {
        Start-Sleep -Milliseconds 250
        if (Test-Path $log) { $text = Get-Content $log -Raw }
    } while ($text -notmatch 'panel:' -and (Get-Date) -lt $deadline)

    Check ($text -match 'panel: http://127\.0\.0\.1:<port>/<token>/') `
        'the log redacts the capability'
    Check ($text -notmatch '127\.0\.0\.1:\d+/[0-9a-f]{32}/') `
        'the log contains no full token'

    if ($port -gt 0) {
        Check ((Get-HttpCode "http://127.0.0.1:$port/") -eq '404') `
            'the page needs the token'
        Check ((Get-HttpCode "http://127.0.0.1:$port/api/command" `
                    @('-X', 'POST', '--data-binary', 'call 1002')) -eq '404') `
            'commands need the token'
        Check ((Get-HttpCode "http://127.0.0.1:$port/" `
                    @('-H', 'Host: evil.example')) -eq '403') `
            'a foreign Host is refused'
    }

    # The window is the phone: closing it minimizes to the taskbar and keeps
    # the dialer running so an incoming call can still ring. The host is the
    # only window, and a second launch hands off to it instead of opening one.
    if (-not $app.HasExited) { $null = $app.CloseMainWindow() }
    Start-Sleep -Milliseconds 600
    $app.Refresh()
    Check (-not $app.HasExited) 'closing the window minimizes instead of quitting'
    Check ((Get-BackendProcesses).Count -eq $backendCount) 'the backend keeps running while minimized'
    if (-not ('VoipDialerSmoke.Win32' -as [type])) {
        Add-Type -Namespace VoipDialerSmoke -Name Win32 -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
'@
    }
    if ($app.MainWindowHandle -ne 0) {
        Check ([VoipDialerSmoke.Win32]::IsIconic($app.MainWindowHandle)) 'the window is minimized'
    } else {
        Check $false 'the window is minimized (no main window handle)'
    }

    $second = $null
    try {
        $second = Start-Process -FilePath $hostExe -WorkingDirectory $dist -PassThru
        $secondExited = $second.WaitForExit(10000)
        Check $secondExited 'a second launch hands off to the running window and exits'
        Check ($secondExited -and $second.ExitCode -eq 0) 'the second launch exits 0'
    } finally {
        if ($second -and -not $second.HasExited) {
            & taskkill /PID $second.Id /T /F 2>$null | Out-Null
        }
    }
    Start-Sleep -Milliseconds 800
    $app.Refresh()
    Check ((Get-Process -Name 'VoIPDialer' -ErrorAction SilentlyContinue).Count -eq 1) 'only one host is running'
    Check ((Get-BackendProcesses).Count -eq $backendCount) 'no second backend starts'
    if ($app.MainWindowHandle -ne 0) {
        Check (-not [VoipDialerSmoke.Win32]::IsIconic($app.MainWindowHandle)) 'the second launch restores the window'
    } else {
        Check $false 'the second launch restores the window (no main window handle)'
    }

    # A second launch with --quit asks the running window to exit cleanly,
    # which is what the tray icon's Quit menu calls too.
    $quit = $null
    try {
        $quit = Start-Process -FilePath $hostExe -ArgumentList '--quit' -WorkingDirectory $dist -PassThru
        $quitExited = $quit.WaitForExit(10000)
        Check $quitExited '--quit hands off to the running window and exits'
        Check ($quitExited -and $quit.ExitCode -eq 0) '--quit exits 0'
    } finally {
        if ($quit -and -not $quit.HasExited) {
            & taskkill /PID $quit.Id /T /F 2>$null | Out-Null
        }
    }
    $hostExited = $app.WaitForExit(15000)
    Check $hostExited '--quit closes the running host'
    Start-Sleep -Milliseconds 500
    Check ((Get-BackendProcesses).Count -eq 0) 'the backend stops with the host'

    # Stopping the host the way Task Manager does still takes the tree with it.
    $app = Start-Process -FilePath $hostExe -WorkingDirectory $dist -PassThru
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Start-Sleep -Milliseconds 250
        $app.Refresh()
    } while (-not $app.HasExited -and
             $app.MainWindowTitle -ne 'VoIP Dialer' -and
             (Get-Date) -lt $deadline)
    Check ($app.MainWindowTitle -eq 'VoIP Dialer') 'the window opens again for the tree stop'
    $backends = @()
    $deadline = (Get-Date).AddSeconds(10)
    do {
        $backends = Get-BackendProcesses
        if ($backends.Count -gt 0) { break }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $deadline)
    Check ($backends.Count -ge 1) 'the backend starts again for the tree stop'
    if (-not $app.HasExited) {
        & taskkill /PID $app.Id /T /F 2>$null | Out-Null
    }
    $stopped = $app.WaitForExit(10000)
    Check $stopped 'stopping the host ends it'
    Start-Sleep -Milliseconds 500
    Check ((Get-BackendProcesses).Count -eq 0) 'the backend goes with the host tree'
}
finally {
    if ($app -and -not $app.HasExited) {
        & taskkill /PID $app.Id /T /F 2>$null | Out-Null
    }
    foreach ($process in (Get-BackendProcesses)) {
        & taskkill /PID $process.Id /T /F 2>$null | Out-Null
    }
}

Write-Host ''
if ($script:failures -eq 0) {
    Write-Host 'smoke test passed' -ForegroundColor Green
    exit 0
}
Write-Host ("smoke test failed: {0} check(s)" -f $script:failures) -ForegroundColor Red
exit 1
