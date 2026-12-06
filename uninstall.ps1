#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Programs\delWork'),
    [switch]$RemoveData
)

$ErrorActionPreference = 'Stop'

$InstallDir = [System.IO.Path]::GetFullPath($InstallDir)
$normalized = $InstallDir.TrimEnd('\')

$startupShortcut = Join-Path ([Environment]::GetFolderPath('Startup')) 'delWork.lnk'
if (Test-Path -LiteralPath $startupShortcut -PathType Leaf) {
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($startupShortcut)
    if ($shortcut.TargetPath -and $shortcut.TargetPath.StartsWith($normalized + '\', [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $startupShortcut -Force
        Write-Output "Removed startup shortcut: $startupShortcut"
    }
}

$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if ($userPath) {
    $parts = @($userPath -split ';' | Where-Object { $_ -and $_.TrimEnd('\') -ine $normalized })
    [Environment]::SetEnvironmentVariable('Path', ($parts -join ';'), 'User')
}

$managedFiles = @(
    'delWork.ps1',
    'delWork.cmd',
    'delWork-tray.ps1',
    'delWork-tray.exe',
    'delWork-tray.ico'
)
foreach ($name in $managedFiles) {
    $path = Join-Path $InstallDir $name
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        Remove-Item -LiteralPath $path -Force
    }
}

if ((Test-Path -LiteralPath $InstallDir -PathType Container) -and @(Get-ChildItem -LiteralPath $InstallDir -Force).Count -eq 0) {
    Remove-Item -LiteralPath $InstallDir -Force
}

if ($RemoveData) {
    $stateDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'delWork'
    if (Test-Path -LiteralPath $stateDir -PathType Container) {
        Remove-Item -LiteralPath $stateDir -Recurse -Force
        Write-Output "Removed state directory: $stateDir"
    }
}

Write-Output "Uninstalled from: $InstallDir"
