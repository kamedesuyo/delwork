#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs\delWork'),
    [switch]$NoPathUpdate,
    [switch]$RegisterStartup,
    [switch]$StartTray
)

$ErrorActionPreference = 'Stop'

$InstallDir = [System.IO.Path]::GetFullPath($InstallDir)
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

$requiredScripts = @('delWork.ps1', 'delWork.cmd', 'delWork-tray.ps1')
foreach ($file in $requiredScripts) {
    $src = Join-Path $PSScriptRoot $file
    if (!(Test-Path -LiteralPath $src -PathType Leaf)) {
        throw "Required file is missing: $src"
    }
    $dst = Join-Path $InstallDir $file
    if ($src -ne $dst) { Copy-Item -LiteralPath $src -Destination $dst -Force }
}

$trayCandidates = @(
    (Join-Path $PSScriptRoot 'delWork-tray.exe'),
    (Join-Path $PSScriptRoot 'tray\target\release\delWork-tray.exe')
)
$traySource = $trayCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
$installedTray = $null
if ($traySource) {
    $installedTray = Join-Path $InstallDir 'delWork-tray.exe'
    if ($traySource -ne $installedTray) { Copy-Item -LiteralPath $traySource -Destination $installedTray -Force }
}

$iconCandidates = @(
    (Join-Path $PSScriptRoot 'delWork-tray.ico'),
    (Join-Path $PSScriptRoot 'assets\delWork-tray.ico')
)
$iconSource = $iconCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
if ($iconSource) {
    $installedIcon = Join-Path $InstallDir 'delWork-tray.ico'
    if ($iconSource -ne $installedIcon) { Copy-Item -LiteralPath $iconSource -Destination $installedIcon -Force }
}

if (!$NoPathUpdate) {
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $parts = @($userPath -split ';' | Where-Object { $_ })
    if (!($parts | Where-Object { $_.TrimEnd('\') -ieq $InstallDir.TrimEnd('\') })) {
        [Environment]::SetEnvironmentVariable('Path', (($parts + $InstallDir) -join ';'), 'User')
    }
}

$installedScript = Join-Path $InstallDir 'delWork.ps1'
& $installedScript -Init | Out-Null

if ($RegisterStartup) {
    if (!$installedTray) {
        throw 'delWork-tray.exe was not found. Build tray/ or use a release archive before using -RegisterStartup.'
    }
    $startupDir = [Environment]::GetFolderPath('Startup')
    $shortcutPath = Join-Path $startupDir 'delWork.lnk'
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = $installedTray
    $shortcut.WorkingDirectory = $InstallDir
    $shortcut.Description = 'delWork notification tray'
    if (Test-Path -LiteralPath (Join-Path $InstallDir 'delWork-tray.ico') -PathType Leaf) {
        $shortcut.IconLocation = (Join-Path $InstallDir 'delWork-tray.ico')
    }
    $shortcut.Save()
    Write-Output "Startup shortcut created: $shortcutPath"
}

if ($StartTray) {
    if (!$installedTray) {
        throw 'delWork-tray.exe was not found. Build tray/ or use a release archive before using -StartTray.'
    }
    Start-Process -FilePath $installedTray -WindowStyle Hidden
}

Write-Output "Installed: $InstallDir"
if ($installedTray) { Write-Output "Tray app: $installedTray" }
if (!$NoPathUpdate) { Write-Output 'Open a new terminal, then run: delWork -Version' }
