#requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path $PSScriptRoot -Parent
$version = (Get-Content -LiteralPath (Join-Path $repoRoot 'VERSION') -Raw -Encoding UTF8).Trim()
$nativeArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
switch ($nativeArch) {
    'x64' { $arch = 'amd64' }
    'arm64' { $arch = 'arm64' }
    default { throw "Unsupported Windows architecture: $nativeArch" }
}
$platform = "windows_$arch"
$distDir = Join-Path $repoRoot 'dist'
$archiveName = "delwork_${version}_${platform}.zip"
$archivePath = Join-Path $distDir $archiveName
$checksumPath = Join-Path $distDir 'checksums.txt'

if (!(Test-Path -LiteralPath $archivePath -PathType Leaf)) {
    throw "Release archive not found. Run tools/package.ps1 first: $archivePath"
}

$expected = @{}
foreach ($line in (Get-Content -LiteralPath $checksumPath)) {
    $parts = $line -split '\s+', 2
    if ($parts.Count -eq 2) { $expected[$parts[1]] = $parts[0] }
}

$actualArchiveHash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
if ($expected[$archiveName] -cne $actualArchiveHash) {
    throw "Archive SHA-256 mismatch: $archivePath"
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('delwork-verify-' + [Guid]::NewGuid().ToString('N'))
$extractDir = Join-Path $tempRoot 'extract'
$installDir = Join-Path $tempRoot 'install'
$stateDir = Join-Path $tempRoot 'state'
$fixtureDir = Join-Path $tempRoot 'fixture\sample-temp'
$queueFile = Join-Path $stateDir 'delWork.pending.json'

$previousQueueEnv = $env:DELWORK_QUEUE_PATH
try {
    New-Item -ItemType Directory -Force -Path $extractDir, $installDir, $stateDir, $fixtureDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $fixtureDir 'dummy.txt'), 'verify', [Text.UTF8Encoding]::new($false))

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($archivePath, $extractDir)

    foreach ($tracked in @('delWork.ps1', 'delWork.cmd', 'delWork-tray.ps1', 'delWork-tray.exe', 'delWork-tray.ico')) {
        $extractedFile = Join-Path $extractDir $tracked
        $hash = (Get-FileHash -LiteralPath $extractedFile -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($expected["$platform/$tracked"] -cne $hash) {
            throw "Extracted file SHA-256 mismatch: $tracked"
        }
    }

    $env:DELWORK_QUEUE_PATH = $queueFile
    & (Join-Path $extractDir 'install.ps1') -InstallDir $installDir -NoPathUpdate | Out-Null
    if (!(Test-Path -LiteralPath $queueFile -PathType Leaf)) {
        throw "Queue was not initialized by install.ps1: $queueFile"
    }

    $cmd = Join-Path $installDir 'delWork.cmd'
    $reportedVersion = (& $cmd -Version).Trim()
    if ($reportedVersion -ne $version) {
        throw "Version mismatch: expected $version, got $reportedVersion"
    }

    & $cmd -Add -Path $fixtureDir -Reason 'Release verification fixture' -Evidence 'verify-release.ps1' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'delWork -Add failed in isolated install.' }

    $rows = @((& $cmd -List -Json) | ConvertFrom-Json)
    if ($LASTEXITCODE -ne 0 -or $rows.Count -ne 1 -or $rows[0].state -ne 'ready') {
        throw 'delWork -List -Json did not return the registered fixture as ready.'
    }

    Write-Output "Verified isolated release package: $archiveName (version $reportedVersion, queue ready=1)"
} finally {
    if ($null -eq $previousQueueEnv) {
        Remove-Item Env:DELWORK_QUEUE_PATH -ErrorAction SilentlyContinue
    } else {
        $env:DELWORK_QUEUE_PATH = $previousQueueEnv
    }
    if (Test-Path -LiteralPath $tempRoot -PathType Container) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}
