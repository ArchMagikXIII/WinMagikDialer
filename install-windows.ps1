# Install the Windows desktop app for the current user.
#
# Builds (unless -SkipBuild), copies dist\VoIPDialer into
# %LOCALAPPDATA%\Programs\VoIPDialer, keeps the dialer.toml that is already
# there, and adds a Start Menu entry. The installed folder carries its own
# uninstall.ps1 and the app is listed in Settings > Apps.
#
#   .\install-windows.ps1                  build, install, Start Menu entry
#   .\install-windows.ps1 -Run             build, install and launch
#   .\install-windows.ps1 -SkipBuild       install the existing dist\ folder
#   .\install-windows.ps1 -DesktopShortcut also put a shortcut on the desktop
#   .\install-windows.ps1 -NoFfmpeg        build without the bundled ffmpeg tools
#   .\install-windows.ps1 -Uninstall       remove the app, shortcuts and entry
#                                          (keeps dialer.toml in the folder)
#
# Close the app first: a running VoIPDialer.exe locks the files being replaced.

[CmdletBinding()]
param(
    [switch]$SkipBuild,
    [switch]$Run,
    [switch]$DesktopShortcut,
    [switch]$NoFfmpeg,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$dist = Join-Path $root 'dist\VoIPDialer'
$target = Join-Path $env:LOCALAPPDATA 'Programs\VoIPDialer'
$appExe = Join-Path $target 'VoIPDialer.exe'
$startMenu = Join-Path ([Environment]::GetFolderPath('Programs')) 'VoIP Dialer.lnk'
$desktop = Join-Path ([Environment]::GetFolderPath('Desktop')) 'VoIP Dialer.lnk'
$uninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\VoIPDialer'

function Assert-NotRunning {
    $running = @(Get-Process -Name 'VoIPDialer', 'voipdialer-backend' -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        $pids = ($running | ForEach-Object { $_.Id }) -join ', '
        throw "VoIP Dialer is running (PID $pids). Close the app window first."
    }
}

function Remove-Shortcuts {
    foreach ($shortcut in @($startMenu, $desktop)) {
        Remove-Item -LiteralPath $shortcut -Force -ErrorAction SilentlyContinue
    }
}

function New-Shortcut {
    param([string]$Path)
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($Path)
    $link.TargetPath = $appExe
    $link.WorkingDirectory = $target
    $link.IconLocation = "$appExe,0"
    $link.Description = 'SIP softphone'
    $link.Save()
}

if ($Uninstall) {
    Assert-NotRunning
    Remove-Shortcuts
    Remove-Item -LiteralPath $uninstallKey -Recurse -Force -ErrorAction SilentlyContinue
    # The folder holds the server address and password the user filled in, so an
    # uninstall keeps that one file: a later install picks it up again. Delete
    # the folder yourself to remove the credentials from the disk too.
    $keptConfig = Join-Path $target 'dialer.toml'
    $savedConfig = $null
    if (Test-Path -LiteralPath $keptConfig) {
        $savedConfig = [System.IO.File]::ReadAllText($keptConfig)
    }
    Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    if ($null -ne $savedConfig) {
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        [System.IO.File]::WriteAllText($keptConfig, $savedConfig)
        Write-Host "Removed VoIP Dialer from $target; kept your dialer.toml there."
    } else {
        Write-Host "Removed $target, its shortcuts and its Apps entry."
    }
    return
}

Assert-NotRunning

if (-not $SkipBuild) {
    $buildArgs = @{}
    if ($NoFfmpeg) { $buildArgs['NoFfmpeg'] = $true }
    & (Join-Path $root 'build-windows.ps1') @buildArgs
}

foreach ($required in @('VoIPDialer.exe', 'voipdialer-backend.exe', 'dialer.toml', 'Microsoft.Web.WebView2.Core.dll', 'gui\panel.html')) {
    if (-not (Test-Path -LiteralPath (Join-Path $dist $required))) {
        throw "$dist is incomplete ($required is missing); run .\build-windows.ps1 first."
    }
}

Write-Host "Installing into $target..."
New-Item -ItemType Directory -Force -Path $target | Out-Null

# The install folder owns the working config: a re-install refreshes the app but
# never overwrites the server address and credentials the user put in.
$targetConfig = Join-Path $target 'dialer.toml'
$existingConfig = $null
if (Test-Path -LiteralPath $targetConfig) {
    $existingConfig = [System.IO.File]::ReadAllText($targetConfig)
}
Copy-Item -Path (Join-Path $dist '*') -Destination $target -Recurse -Force
if ($null -ne $existingConfig) {
    [System.IO.File]::WriteAllText($targetConfig, $existingConfig)
    Write-Host 'Kept the installed dialer.toml.'
}

$version = '0.0.0'
$assemblyInfo = Join-Path $root 'windows\AssemblyInfo.cs'
if (Test-Path -LiteralPath $assemblyInfo) {
    $match = Select-String -LiteralPath $assemblyInfo -Pattern 'AssemblyInformationalVersion\("([^"]+)"\)'
    if ($match) { $version = $match.Matches[0].Groups[1].Value }
}

Remove-Shortcuts
New-Shortcut -Path $startMenu
if ($DesktopShortcut) { New-Shortcut -Path $desktop }

# A copy of this script next to the app is what the Apps entry runs, so the
# uninstall keeps working when the checkout is gone or has moved.
$uninstallScript = Join-Path $target 'uninstall.ps1'
Copy-Item -LiteralPath (Join-Path $root 'install-windows.ps1') -Destination $uninstallScript -Force

$sizeKb = [int](((Get-ChildItem -LiteralPath $target -Recurse -File |
    Measure-Object -Property Length -Sum).Sum) / 1KB)
New-Item -Path $uninstallKey -Force | Out-Null
New-ItemProperty -Path $uninstallKey -Name 'DisplayName' -Value 'VoIP Dialer' -PropertyType String -Force | Out-Null
New-ItemProperty -Path $uninstallKey -Name 'DisplayVersion' -Value $version -PropertyType String -Force | Out-Null
New-ItemProperty -Path $uninstallKey -Name 'Publisher' -Value 'MagikXIII' -PropertyType String -Force | Out-Null
New-ItemProperty -Path $uninstallKey -Name 'DisplayIcon' -Value $appExe -PropertyType String -Force | Out-Null
New-ItemProperty -Path $uninstallKey -Name 'InstallLocation' -Value $target -PropertyType String -Force | Out-Null
New-ItemProperty -Path $uninstallKey -Name 'EstimatedSize' -Value $sizeKb -PropertyType DWord -Force | Out-Null
New-ItemProperty -Path $uninstallKey -Name 'NoModify' -Value 1 -PropertyType DWord -Force | Out-Null
New-ItemProperty -Path $uninstallKey -Name 'NoRepair' -Value 1 -PropertyType DWord -Force | Out-Null
New-ItemProperty -Path $uninstallKey -Name 'UninstallString' `
    -Value ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + $uninstallScript + '" -Uninstall') `
    -PropertyType String -Force | Out-Null

Write-Host ''
Write-Host ("Installed VoIP Dialer $version to $target")
Write-Host '  Start Menu: VoIP Dialer'
if ($DesktopShortcut) { Write-Host '  Desktop:    VoIP Dialer' }
Write-Host "  Config:     $targetConfig"
Write-Host 'Uninstall with .\install-windows.ps1 -Uninstall or Settings > Apps.'

if ($Run) {
    Start-Process -FilePath $appExe -WorkingDirectory $target
}
