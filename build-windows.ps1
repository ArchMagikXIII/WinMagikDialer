# Build the standalone Windows desktop app.
#
# Produces dist\VoIPDialer\ with the native window host, the voipdialer backend,
# the panel page and the WebView2 runtime DLLs. The host starts the backend
# without a console and shows the panel in its own window, so there is no
# browser tab to deal with.
#
#   .\build-windows.ps1            build only
#   .\build-windows.ps1 -Run       build and launch
#   .\build-windows.ps1 -SmokeTest build, launch, verify and close the app
#   .\build-windows.ps1 -NoFfmpeg  build without the bundled ffmpeg tools
#
# When ffmpeg is on PATH, or %FFMPEG_DIR% names the folder holding it, ffmpeg.exe
# and ffplay.exe are copied beside the backend. Video then works on a machine
# that never installed ffmpeg: the dialer runs a copy next to itself first.
# -NoFfmpeg skips that copy (and removes one an earlier build left) to keep the
# artifact small; video then needs ffmpeg and ffplay on PATH.

[CmdletBinding()]
param(
    [switch]$Run,
    [switch]$SmokeTest,
    [switch]$NoFfmpeg
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$dist = Join-Path $root 'dist\VoIPDialer'
$webView2Version = '1.0.4370.26'
$buildCache = Join-Path $env:LOCALAPPDATA 'VoIPDialer\build'

$running = @(Get-Process -Name 'VoIPDialer' -ErrorAction SilentlyContinue)
if ($running.Count -gt 0) {
    $pids = ($running | ForEach-Object { $_.Id }) -join ', '
    throw "VoIP Dialer is running (PID $pids). Close the app window before rebuilding."
}

function Find-Zig {
    $cmd = Get-Command zig -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\zig-x86_64-windows-0.14.1\zig.exe'),
        (Join-Path $root '.toolchain\zig\zig.exe')
    )
    foreach ($candidate in $candidates) {
        if (Test-Path $candidate) { return $candidate }
    }
    $installed = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Programs') -Filter 'zig-x86_64-windows-*\zig.exe' -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if ($installed) { return $installed.FullName }

    throw 'Zig was not found. Install Zig 0.14.1 or put zig.exe on PATH.'
}

function Get-WebView2Package {
    $packageDir = Join-Path $buildCache ('webview2-' + $webView2Version)
    $core = Join-Path $packageDir 'lib\net462\Microsoft.Web.WebView2.Core.dll'
    if (Test-Path $core) { return $packageDir }

    Write-Host 'Downloading Microsoft.Web.WebView2 SDK...'
    New-Item -ItemType Directory -Force -Path $packageDir | Out-Null
    $nupkg = Join-Path $buildCache ('webview2-' + $webView2Version + '.nupkg')
    $zip = Join-Path $buildCache ('webview2-' + $webView2Version + '.zip')
    $url = 'https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/' +
        $webView2Version + '/microsoft.web.webview2.' + $webView2Version + '.nupkg'
    Invoke-WebRequest -Uri $url -OutFile $nupkg -UseBasicParsing
    Copy-Item $nupkg $zip -Force
    Expand-Archive -Path $zip -DestinationPath $packageDir -Force
    return $packageDir
}

# A bundled ffmpeg has to run from where it is copied. Chocolatey's `bin`
# holds shims that resolve `..\lib\ffmpeg\...` relative to themselves, so a
# shim copied beside the app dies with "Cannot find file at '..\lib\...'".
function Test-FfmpegTool([string]$Path) {
    try {
        $first = (& $Path -version 2>&1 | Select-Object -First 1)
        return [bool]($first -match '(?i)^(ffmpeg|ffplay) version')
    } catch {
        return $false
    }
}

$zig = Find-Zig
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) {
    throw '.NET Framework 4.x csc.exe was not found; it ships with Windows.'
}

Write-Host 'Building voipdialer backend (ReleaseSafe)...'
Push-Location $root
try {
    & $zig build -Doptimize=ReleaseSafe
    if ($LASTEXITCODE -ne 0) { throw 'zig build failed.' }
}
finally {
    Pop-Location
}

$packageDir = Get-WebView2Package
$coreDll = Join-Path $packageDir 'lib\net462\Microsoft.Web.WebView2.Core.dll'
$winFormsDll = Join-Path $packageDir 'lib\net462\Microsoft.Web.WebView2.WinForms.dll'
$loaderDll = Join-Path $packageDir 'runtimes\win-x64\native\WebView2Loader.dll'
foreach ($file in @($coreDll, $winFormsDll, $loaderDll)) {
    if (-not (Test-Path $file)) { throw "WebView2 SDK file missing: $file" }
}

$icon = Join-Path $root 'windows\app.ico'
if (-not (Test-Path $icon)) {
    & (Join-Path $root 'windows\make-icon.ps1')
}

$framework = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
$references = @(
    (Join-Path $framework 'System.dll'),
    (Join-Path $framework 'System.Core.dll'),
    (Join-Path $framework 'System.Drawing.dll'),
    (Join-Path $framework 'System.Windows.Forms.dll'),
    $coreDll,
    $winFormsDll
)

New-Item -ItemType Directory -Force -Path $dist | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $dist 'gui') | Out-Null

Write-Host 'Compiling the Windows host...'
$hostExe = Join-Path $dist 'VoIPDialer.exe'
$cscArgs = @(
    '/nologo',
    '/target:winexe',
    '/platform:x64',
    '/optimize+',
    '/codepage:65001',
    ('/out:' + $hostExe),
    ('/win32icon:' + $icon),
    ('/win32manifest:' + (Join-Path $root 'windows\app.manifest')),
    ('/reference:' + ($references -join ',')),
    (Join-Path $root 'windows\AssemblyInfo.cs'),
    (Join-Path $root 'windows\VoIPDialerHost.cs')
)
& $csc $cscArgs
if ($LASTEXITCODE -ne 0) { throw 'csc failed.' }

Write-Host 'Assembling the app folder...'
Copy-Item (Join-Path $root 'zig-out\bin\voipdialer.exe') (Join-Path $dist 'voipdialer-backend.exe') -Force

$ffmpegSource = $env:FFMPEG_DIR
if ($NoFfmpeg) {
    # A build asked not to bundle must not keep the copies the last one made.
    foreach ($tool in @('ffmpeg.exe', 'ffplay.exe')) {
        Remove-Item -LiteralPath (Join-Path $dist $tool) -Force -ErrorAction SilentlyContinue
    }
    Write-Host 'ffmpeg not bundled (-NoFfmpeg); video needs it on PATH.'
} else {
    if (-not $ffmpegSource) {
        $ffmpeg = Get-Command 'ffmpeg.exe' -ErrorAction SilentlyContinue
        if ($ffmpeg) { $ffmpegSource = Split-Path -Parent $ffmpeg.Source }
    }
    $bundled = 0
    if ($ffmpegSource) {
        foreach ($tool in @('ffmpeg.exe', 'ffplay.exe')) {
            $candidate = Join-Path $ffmpegSource $tool
            $target = Join-Path $dist $tool
            if (-not (Test-Path -LiteralPath $candidate)) { continue }
            # A PATH that already carries the app folder finds the copy an
            # earlier build made; copying a file onto itself fails.
            if ([System.IO.Path]::GetFullPath($candidate) -ne [System.IO.Path]::GetFullPath($target)) {
                Copy-Item -LiteralPath $candidate -Destination $target -Force
            }
            # A package-manager shim (Chocolatey's `bin\ffmpeg.exe` is one) only
            # works from the folder that holds its `lib\` tree: copied beside
            # the app it dies with "Cannot find file at '..\lib\...'". Ask the
            # copy itself, so neither a broken tool nor a stale one from an
            # earlier build is shipped and silently breaks video.
            if (-not (Test-FfmpegTool $target)) {
                Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
                Write-Host ("$tool at $candidate is not a standalone build (a package-manager shim?); not bundled. Set `$env:FFMPEG_DIR to a real ffmpeg folder.")
                continue
            }
            $bundled++
        }
    }
    # A copy an earlier build made is checked too, even when no source is
    # found now: a shim that was bundled once would otherwise stay and shadow
    # the working ffmpeg on PATH for every later run.
    foreach ($tool in @('ffmpeg.exe', 'ffplay.exe')) {
        $target = Join-Path $dist $tool
        if ((Test-Path -LiteralPath $target) -and -not (Test-FfmpegTool $target)) {
            Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
            Write-Host ("Removed the $tool in dist that does not run from there.")
        }
    }
    if ($bundled -gt 0) {
        Write-Host ('Bundled ' + $bundled + ' ffmpeg tool(s) from ' + $ffmpegSource)
    } else {
        Write-Host 'ffmpeg not bundled; video needs ffmpeg.exe and ffplay.exe on PATH, or the panel''s get video button.'
    }
}
Copy-Item $coreDll $dist -Force
Copy-Item $winFormsDll $dist -Force
Copy-Item $loaderDll $dist -Force
Copy-Item (Join-Path $root 'gui\panel.html') (Join-Path $dist 'gui\panel.html') -Force

# A starter config ships beside the app so a first run has fields to fill. A
# config with a password in it is somebody's live account, and `dist` is the
# folder an installer packs and a zip would pass around, so it never travels:
# the starter replaces it and the build says why.
function Test-LiveCredential([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    return [bool](Select-String -LiteralPath $path -Pattern '^\s*password\s*=\s*"[^"]+"' -Quiet)
}

$distConfig = Join-Path $dist 'dialer.toml'
$starterConfig = Join-Path $root 'windows\dialer.toml'
if (Test-LiveCredential $distConfig) {
    Copy-Item $starterConfig $distConfig -Force
    Write-Host 'dist\dialer.toml held a real account password; replaced it with the starter config.'
}
if (-not (Test-Path $distConfig)) {
    $sourceConfig = Join-Path $root 'dialer.toml'
    if (-not (Test-Path $sourceConfig)) {
        $sourceConfig = $starterConfig
    }
    if (-not (Test-Path $sourceConfig)) {
        throw 'No starter config found (dialer.toml or windows\dialer.toml).'
    }
    if (Test-LiveCredential $sourceConfig) {
        $sourceConfig = $starterConfig
        Write-Host 'The checkout''s dialer.toml holds a real account password; dist gets windows\dialer.toml instead.'
    }
    Copy-Item $sourceConfig $distConfig
}

Write-Host ''
Write-Host ('Built ' + $hostExe)
Write-Host ('Config ' + $distConfig + ' (kept across rebuilds)')

if ($SmokeTest) {
    & (Join-Path $root 'windows\smoke-test.ps1')
    if ($LASTEXITCODE -ne 0) { throw 'Smoke test failed.' }
}

if ($Run) {
    Start-Process -FilePath $hostExe -WorkingDirectory $dist
}

# An earlier probe (the ffmpeg `-version` check, the WebView2 SDK lookup) can
# leave `$LASTEXITCODE` at -1 even though every step here succeeded, and
# `make-installer.ps1` reads it to decide whether to package the folder. Every
# step above throws on failure, so reaching this line is a successful build.
exit 0
