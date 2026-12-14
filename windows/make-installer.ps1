# Build MagikDialer.exe: one file that installs the Windows desktop app.
#
# The payload is the built dist\VoIPDialer folder, embedded in a small C#
# installer (windows\MagikDialerInstaller.cs). The result can be copied to a
# machine that has never seen the checkout: run it and it installs into
# %LOCALAPPDATA%\Programs\VoIPDialer, keeps an existing dialer.toml, adds the
# Start Menu entry and the Apps entry, and starts the app. MagikDialer.exe
# -Uninstall removes all of that and keeps the config; -NoLaunch, -Desktop and
# -Dir <folder> are the installer's own options (see MagikDialerInstaller.cs).
#
# ffmpeg.exe and ffplay.exe are left out by default: they are ~213 MB together
# and GitHub refuses any file over 100 MB, so the installer offers to download
# them into the install folder instead (MagikDialer.exe -WithFfmpeg does that
# without asking, -NoFfmpeg never does). -WithFfmpeg here embeds the copies in
# dist\VoIPDialer for a machine with no network, at the price of a file too big
# to commit.
#
#   .\windows\make-installer.ps1               build the app, then package it
#   .\windows\make-installer.ps1 -SkipBuild    package the existing dist\ folder
#   .\windows\make-installer.ps1 -WithFfmpeg   also embed ffmpeg (offline only)
#   .\windows\make-installer.ps1 -Out path.exe write it somewhere else

[CmdletBinding()]
param(
    [switch]$SkipBuild,
    [switch]$WithFfmpeg,
    [string]$Out = ''
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$dist = Join-Path $root 'dist\VoIPDialer'
if (-not $Out) { $Out = Join-Path $root 'MagikDialer.exe' }

if (-not $SkipBuild) {
    & (Join-Path $root 'build-windows.ps1')
    if ($LASTEXITCODE -ne 0) { throw 'build-windows.ps1 failed.' }
}

foreach ($required in @('VoIPDialer.exe', 'voipdialer-backend.exe', 'dialer.toml',
        'Microsoft.Web.WebView2.Core.dll', 'gui\panel.html')) {
    if (-not (Test-Path -LiteralPath (Join-Path $dist $required))) {
        throw "$dist is incomplete ($required is missing); run .\build-windows.ps1 first."
    }
}

# This payload is what people download and pass around, so it must not carry a
# working account. The build already swaps a config with a password for the
# starter; this catches a `dist` edited by hand after that.
if (Select-String -LiteralPath (Join-Path $dist 'dialer.toml') -Pattern '^\s*password\s*=\s*"[^"]+"' -Quiet) {
    throw 'dist\VoIPDialer\dialer.toml holds a real account password; run .\build-windows.ps1 to replace it with the starter config before packing.'
}

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (-not (Test-Path $csc)) {
    throw '.NET Framework 4.x csc.exe was not found; it ships with Windows.'
}

$staging = Join-Path ([System.IO.Path]::GetTempPath()) ('magikdialer-' + [guid]::NewGuid().ToString('N'))
$payload = Join-Path $staging 'payload'
$zip = Join-Path $staging 'payload.zip'
New-Item -ItemType Directory -Force -Path $payload | Out-Null

try {
    Write-Host 'Collecting the app folder...'
    foreach ($file in Get-ChildItem -LiteralPath $dist -Recurse -File) {
        $relative = $file.FullName.Substring($dist.Length + 1)
        if ($relative -eq 'MagikDialer.exe') { continue }
        if (-not $WithFfmpeg -and ($file.Name -eq 'ffmpeg.exe' -or $file.Name -eq 'ffplay.exe')) { continue }
        $destination = Join-Path $payload $relative
        $parent = Split-Path -Parent $destination
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        Copy-Item -LiteralPath $file.FullName -Destination $destination -Force
    }

    Write-Host 'Packing the payload...'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::CreateFromDirectory($payload, $zip)

    $icon = Join-Path $root 'windows\app.ico'
    if (-not (Test-Path -LiteralPath $icon)) { & (Join-Path $root 'windows\make-icon.ps1') }

    $framework = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
    $references = @(
        (Join-Path $framework 'System.dll'),
        (Join-Path $framework 'System.Core.dll'),
        (Join-Path $framework 'System.Windows.Forms.dll'),
        (Join-Path $framework 'System.IO.Compression.dll'),
        (Join-Path $framework 'System.IO.Compression.FileSystem.dll')
    )

    Write-Host 'Compiling MagikDialer.exe...'
    $cscArgs = @(
        '/nologo',
        '/target:winexe',
        '/platform:x64',
        '/optimize+',
        '/codepage:65001',
        ('/out:' + $Out),
        ('/win32icon:' + $icon),
        ('/win32manifest:' + (Join-Path $root 'windows\app.manifest')),
        ('/reference:' + ($references -join ',')),
        ('/resource:' + $zip + ',payload.zip'),
        (Join-Path $root 'windows\AssemblyInfo.cs'),
        (Join-Path $root 'windows\MagikDialerInstaller.cs')
    )
    & $csc $cscArgs
    if ($LASTEXITCODE -ne 0) { throw 'csc failed.' }
}
finally {
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
}

$sizeMb = [math]::Round((Get-Item -LiteralPath $Out).Length / 1MB, 1)
Write-Host ''
Write-Host "Wrote $Out ($sizeMb MB)"
if (-not $WithFfmpeg) {
    Write-Host '  No ffmpeg inside: the installer offers to download it for video.'
}
else {
    Write-Host '  ffmpeg is inside: this file is too big to commit, keep it off the repo.'
}
Write-Host 'Copy it to the other machine and run it; uninstall from Settings > Apps.'
