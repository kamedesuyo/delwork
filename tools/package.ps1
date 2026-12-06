#requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$SkipBuild,
    [switch]$SyncSkill
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path $PSScriptRoot -Parent
$version = (Get-Content -LiteralPath (Join-Path $repoRoot 'VERSION') -Raw -Encoding UTF8).Trim()
if ($version -notmatch '^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?$') {
    throw "Invalid VERSION value: $version"
}

$nativeArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
switch ($nativeArch) {
    'x64' { $arch = 'amd64' }
    'arm64' { $arch = 'arm64' }
    default { throw "Unsupported Windows architecture: $nativeArch" }
}
$platform = "windows_$arch"

$cargoToml = Join-Path $repoRoot 'tray\Cargo.toml'
if (!$SkipBuild) {
    & cargo build --release --locked --manifest-path $cargoToml
    if ($LASTEXITCODE -ne 0) { throw 'cargo build failed.' }
}

$trayExe = Join-Path $repoRoot 'tray\target\release\delWork-tray.exe'
if (!(Test-Path -LiteralPath $trayExe -PathType Leaf)) {
    throw "Built tray binary not found: $trayExe"
}

$distDir = Join-Path $repoRoot 'dist'
New-Item -ItemType Directory -Force -Path $distDir | Out-Null

$stageDir = Join-Path $distDir ('.stage-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $stageDir | Out-Null

$archiveName = "delwork_${version}_${platform}.zip"
$archivePath = Join-Path $distDir $archiveName
$payloadFiles = @(
    @{ Source = (Join-Path $repoRoot 'delWork.ps1'); Name = 'delWork.ps1' },
    @{ Source = (Join-Path $repoRoot 'delWork.cmd'); Name = 'delWork.cmd' },
    @{ Source = (Join-Path $repoRoot 'delWork-tray.ps1'); Name = 'delWork-tray.ps1' },
    @{ Source = $trayExe; Name = 'delWork-tray.exe' },
    @{ Source = (Join-Path $repoRoot 'assets\delWork-tray.ico'); Name = 'delWork-tray.ico' },
    @{ Source = (Join-Path $repoRoot 'install.ps1'); Name = 'install.ps1' },
    @{ Source = (Join-Path $repoRoot 'uninstall.ps1'); Name = 'uninstall.ps1' },
    @{ Source = (Join-Path $repoRoot 'LICENSE'); Name = 'LICENSE' },
    @{ Source = (Join-Path $repoRoot 'README.md'); Name = 'README.md' }
)

function Get-LowerSha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

try {
    foreach ($item in $payloadFiles) {
        if (!(Test-Path -LiteralPath $item.Source -PathType Leaf)) {
            throw "Missing release payload file: $($item.Source)"
        }
        Copy-Item -LiteralPath $item.Source -Destination (Join-Path $stageDir $item.Name) -Force
    }
    if (Test-Path -LiteralPath $archivePath -PathType Leaf) {
        Remove-Item -LiteralPath $archivePath -Force
    }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::CreateFromDirectory($stageDir, $archivePath, [IO.Compression.CompressionLevel]::Optimal, $false)

    $checksumLines = New-Object 'Collections.Generic.List[string]'
    $checksumLines.Add(('{0}  {1}' -f (Get-LowerSha256 $archivePath), $archiveName))
    foreach ($tracked in @('delWork.ps1', 'delWork.cmd', 'delWork-tray.ps1', 'delWork-tray.exe', 'delWork-tray.ico')) {
        $stagedFile = Join-Path $stageDir $tracked
        $checksumLines.Add(('{0}  {1}/{2}' -f (Get-LowerSha256 $stagedFile), $platform, $tracked))
    }

    $checksumPath = Join-Path $distDir 'checksums.txt'
    [IO.File]::WriteAllText($checksumPath, ($checksumLines -join "`n") + "`n", [Text.UTF8Encoding]::new($false))

    if ($SyncSkill) {
        $skillScripts = Join-Path $repoRoot 'skills\delwork\scripts'
        New-Item -ItemType Directory -Force -Path $skillScripts | Out-Null
        [IO.File]::WriteAllText((Join-Path $skillScripts 'VERSION'), $version + "`n", [Text.UTF8Encoding]::new($false))
        Copy-Item -LiteralPath $checksumPath -Destination (Join-Path $skillScripts 'checksums.txt') -Force
    }

    Write-Output "Archive: $archivePath"
    Write-Output "Checksums: $checksumPath"
} finally {
    if (Test-Path -LiteralPath $stageDir -PathType Container) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force
    }
}
