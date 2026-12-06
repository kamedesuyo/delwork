#requires -Version 5.1
$ErrorActionPreference = 'Stop'
if ($env:OS -ne 'Windows_NT') { throw 'delWork is currently supported on Windows only.' }

$version = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'VERSION') -Raw).Trim()
$nativeArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
switch ($nativeArch) {
    'x64' { $arch = 'amd64' }
    'arm64' { $arch = 'arm64' }
    default { throw 'Unsupported CPU. delWork requires Windows x64 or ARM64.' }
}

$trackedFiles = @('delWork.ps1', 'delWork.cmd', 'delWork-tray.ps1', 'delWork-tray.exe', 'delWork-tray.ico')

function Assert-Checksum([string]$Path, [string]$Name) {
    $entries = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'checksums.txt') | ForEach-Object {
        $fields = $_ -split '\s+', 2
        if ($fields.Count -eq 2 -and $fields[1] -ceq $Name) { $fields[0] }
    })
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($entries.Count -ne 1 -or $actual -cne $entries[0]) { throw "SHA-256 mismatch: $Path" }
}

$cacheRoot = $env:DELWORK_CACHE_DIR
if (!$cacheRoot) { $cacheRoot = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'delWork\cache' }
$platform = "windows_$arch"
$cacheDir = [IO.Path]::GetFullPath((Join-Path $cacheRoot "$version\$platform"))
New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null

$allCached = $true
foreach ($name in $trackedFiles) {
    if (!(Test-Path -LiteralPath (Join-Path $cacheDir $name) -PathType Leaf)) {
        $allCached = $false
        break
    }
}

$entryPoint = Join-Path $cacheDir 'delWork.cmd'
if ($allCached) {
    foreach ($name in $trackedFiles) {
        Assert-Checksum (Join-Path $cacheDir $name) "$platform/$name"
    }
    Write-Output $entryPoint
    return
}

$tempDir = Join-Path $cacheDir ('.download.' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempDir | Out-Null
$archive = "delwork_${version}_${platform}.zip"
$archivePath = Join-Path $tempDir $archive
$previousProgress = $ProgressPreference
$previousTls = [Net.ServicePointManager]::SecurityProtocol
try {
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = $previousTls -bor [Net.SecurityProtocolType]::Tls12
    [Console]::Error.WriteLine("Downloading delWork v$version for $platform...")
    Invoke-WebRequest -UseBasicParsing -TimeoutSec 120 -Uri "https://github.com/kamedesuyo/delwork/releases/download/v$version/$archive" -OutFile $archivePath
    Assert-Checksum $archivePath $archive
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($archivePath)
    try {
        foreach ($name in $trackedFiles) {
            $entry = $zip.GetEntry($name)
            if (!$entry) { throw "Release archive does not contain $name." }
            $candidate = Join-Path $tempDir $name
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $candidate, $true)
            Assert-Checksum $candidate "$platform/$name"
        }
    } finally { $zip.Dispose() }
    foreach ($name in $trackedFiles) {
        $src = Join-Path $tempDir $name
        $dst = Join-Path $cacheDir $name
        if (Test-Path -LiteralPath $dst -PathType Leaf) {
            Remove-Item -LiteralPath $dst -Force
        }
        [IO.File]::Move($src, $dst)
        Assert-Checksum $dst "$platform/$name"
    }
} finally {
    $ProgressPreference = $previousProgress
    [Net.ServicePointManager]::SecurityProtocol = $previousTls
    if (Test-Path -LiteralPath $tempDir -PathType Container) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force
    }
}
Write-Output $entryPoint
