[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(ParameterSetName = 'List')][switch]$List,
    [Parameter(ParameterSetName = 'List')][switch]$Json,
    [Parameter(ParameterSetName = 'List')][switch]$Snapshot,
    [Parameter(ParameterSetName = 'List')][switch]$PruneMissing,
    [Parameter(ParameterSetName = 'List')][switch]$Delta,
    [Parameter(ParameterSetName = 'List')][string]$Known,
    [Parameter(ParameterSetName = 'List')][ValidatePattern('\A[a-f0-9]{12}\z')][string]$Id,
    [Parameter(Mandatory = $true, ParameterSetName = 'Add')][switch]$Add,
    [Parameter(Mandatory = $true, ParameterSetName = 'Add')][string]$Path,
    [Parameter(Mandatory = $true, ParameterSetName = 'Add')][string]$Reason,
    [Parameter(Mandatory = $true, ParameterSetName = 'Add')][string]$Evidence,
    [Parameter(Mandatory = $true, ParameterSetName = 'Apply')][switch]$Apply,
    [Parameter(ParameterSetName = 'Apply')][switch]$TrayApply,
    [Parameter(Mandatory = $true, ParameterSetName = 'Apply')][string]$QueueHash,
    [Parameter(Mandatory = $true, ParameterSetName = 'Apply')][ValidatePattern('^[a-f0-9]{12}(,[a-f0-9]{12})*$')][string]$SelectedIds,
    [Parameter(ParameterSetName = 'Init')][switch]$Init,
    [Parameter(ParameterSetName = 'Version')][switch]$Version,
    [Parameter(ParameterSetName = 'Help')][switch]$Help,
    [string]$QueuePath
)

$ErrorActionPreference = 'Stop'
$script:DelWorkVersion = '0.1.0'
$script:DelWorkScript = $PSCommandPath
$script:DWDefaultStateDir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'delWork'
$script:DWExplicitQueuePath = ![string]::IsNullOrWhiteSpace($QueuePath)
if (!$script:DWExplicitQueuePath) {
    # Windows PowerShell 5.1の-Fileではparamの既定値評価時にPSScriptRootが空になる。
    if (![string]::IsNullOrWhiteSpace($env:DELWORK_QUEUE_PATH)) {
        $QueuePath = $env:DELWORK_QUEUE_PATH
    } else {
        $portableQueue = Join-Path $PSScriptRoot 'delWork.pending.json'
        if (Test-Path -LiteralPath $portableQueue -PathType Leaf) {
            $QueuePath = $portableQueue
        } else {
            $QueuePath = Join-Path $script:DWDefaultStateDir 'delWork.pending.json'
        }
    }
}

function Get-DWHash([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

function Get-DWFileHash([string]$File) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($File)
    try { return ([BitConverter]::ToString($sha.ComputeHash($stream))).Replace('-', '').ToLowerInvariant() }
    finally { $stream.Dispose(); $sha.Dispose() }
}

function Get-DWCanonical([string]$Value) {
    if ($Value -notmatch '^[A-Za-z]:[\\/]' -or $Value.Substring(2) -match '[:*?"\r\n]' -or $Value -match '(^|[\\/])\.\.?([\\/]|$)') {
        throw "ローカルの絶対パスを指定してください（ワイルドカード・..・UNC不可）: $Value"
    }
    return [IO.Path]::GetFullPath($Value).TrimEnd([char[]]'\/')
}

function Test-DWWithin([string]$Child, [string]$Parent) {
    return $Child.Equals($Parent, [StringComparison]::OrdinalIgnoreCase) -or $Child.StartsWith($Parent.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Get-DWOneDriveRoots {
    if ($null -ne $script:DWOneDriveRoots) { return $script:DWOneDriveRoots }
    $accounts = Get-ChildItem -LiteralPath 'HKCU:\Software\Microsoft\OneDrive\Accounts' -ErrorAction SilentlyContinue
    $shellFolders = Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' -ErrorAction SilentlyContinue
    $knownFolder = $shellFolders.'{A52BBA46-E9E1-435F-B3D9-28DAA648C0F6}'
    if (!$knownFolder -and $env:USERPROFILE) { $knownFolder = Join-Path $env:USERPROFILE 'OneDrive' }
    $candidates = @($env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial, $knownFolder) + @($accounts | ForEach-Object { $_.GetValue('UserFolder') })
    $script:DWOneDriveRoots = @(foreach ($candidate in $candidates) {
        if ($candidate) {
            try { Get-DWCanonical ([Environment]::ExpandEnvironmentVariables($candidate)) }
            catch { }
        }
    }) | Sort-Object -Unique
    return $script:DWOneDriveRoots
}

function Test-DWOneDrivePath([string]$Full) {
    foreach ($root in @(Get-DWOneDriveRoots)) {
        if ($root -and (Test-DWWithin $Full $root)) { return $true }
    }
    return $false
}

function Initialize-DWFileMetadata {
    if ('DelWork.FileMetadata' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace DelWork {
    public static class FileMetadata {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct FindData {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, Access, Write;
            public uint SizeHigh, SizeLow, Tag, Reserved;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string AlternateName;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr FindFirstFileW(string path, out FindData data);
        [DllImport("kernel32.dll")]
        private static extern bool FindClose(IntPtr handle);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFileW(string path, uint access, uint share,
            IntPtr security, uint disposition, uint flags, IntPtr template);

        public static bool IsCloudPlaceholder(string path) {
            FindData data;
            IntPtr handle = FindFirstFileW(@"\\?\" + path, out data);
            if (handle == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error());
            FindClose(handle);
            const uint reparsePoint = 0x400;
            const uint cloudTag = 0x9000001A;
            const uint variantBits = 0xF000;
            return (data.Attributes & reparsePoint) != 0 && (data.Tag & ~variantBits) == cloudTag;
        }

        public static void CheckCloudFileIdle(string path) {
            const uint readData = 1, openExisting = 3, openReparsePoint = 0x00200000;
            using (var handle = CreateFileW(@"\\?\" + path, readData, 0, IntPtr.Zero,
                openExisting, openReparsePoint, IntPtr.Zero)) {
                if (handle.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error());
            }
        }
    }
}
'@
}

function Test-DWCloudPlaceholder([string]$Full) {
    if (!(Test-DWOneDrivePath $Full)) { return $false }
    Initialize-DWFileMetadata
    return [DelWork.FileMetadata]::IsCloudPlaceholder($Full)
}

function Assert-DWPath([string]$Target, $ProtectedPaths) {
    $full = Get-DWCanonical $Target
    if ($full.Length -le 3 -or $full -match '^[A-Za-z]:\\[^\\]+$') { throw "ドライブ直下の対象は登録できません: $full" }
    foreach ($systemRoot in @($env:WINDIR, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $PSScriptRoot, $script:DWDefaultStateDir)) {
        if ($systemRoot -and (Test-DWWithin $full $systemRoot)) { throw "保護領域です: $full" }
    }
    if ($QueuePath) {
        try {
            $canonicalQueue = Get-DWCanonical $QueuePath
            if (Test-DWWithin $full $canonicalQueue) { throw "保護領域です: $full" }
        } catch {
            if ($_.Exception.Message -like '保護領域です:*') { throw }
        }
    }
    foreach ($protected in @($ProtectedPaths) + @($env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA)) {
        if ($protected -and (Test-DWWithin $protected $full)) { throw "保護対象を含むパスです: $full" }
    }
    foreach ($protected in @($ProtectedPaths)) {
        if (Test-DWWithin $full $protected) { throw "保護対象です: $full" }
    }
    foreach ($root in @(Get-DWOneDriveRoots)) {
        if ($root -and (Test-DWWithin $root $full)) { throw "OneDriveの同期ルートを含むパスは登録できません: $full" }
    }
    $parent = $full
    while ($parent) {
        try { $attributes = [IO.File]::GetAttributes($parent) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
            $parent = [IO.Path]::GetDirectoryName($parent)
            continue
        }
        if (($attributes -band [IO.FileAttributes]::ReparsePoint) -and !(Test-DWCloudPlaceholder $parent)) {
            throw "リンクまたは未対応の再解析ポイントを経由する対象は扱いません: $parent"
        }
        $parent = [IO.Path]::GetDirectoryName($parent)
    }
    return $full
}

function Get-DWInventory([string]$Target, $ProtectedPaths) {
    $full = Assert-DWPath $Target $ProtectedPaths
    $root = Get-Item -LiteralPath $full -Force
    $cloudSync = Test-DWOneDrivePath $full
    $items = New-Object 'Collections.Generic.List[IO.FileSystemInfo]'
    $links = New-Object 'Collections.Generic.List[IO.FileSystemInfo]'
    $directories = New-Object 'Collections.Generic.List[string]'
    $pending = New-Object 'Collections.Generic.Stack[IO.FileSystemInfo]'
    $pending.Push($root)
    while ($pending.Count -gt 0) {
        $item = $pending.Pop()
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and !($cloudSync -and (Test-DWCloudPlaceholder $item.FullName))) {
            if ($cloudSync) { throw "OneDriveフォルダー内にリンクまたは未対応の再解析ポイントがあります: $($item.FullName)" }
            if ($item.LinkType -notin @('Junction', 'SymbolicLink')) { throw "種類不明のreparse pointです: $($item.FullName)" }
            $links.Add($item)
            continue
        }
        if ($item.Name -eq '.git') { throw "Git本体/worktreeを含むため保留: $($item.FullName)" }
        $items.Add($item)
        if ($item.PSIsContainer -or $item -is [IO.DirectoryInfo]) {
            $directories.Add($item.FullName)
            foreach ($child in @(Get-ChildItem -LiteralPath $item.FullName -Force)) { $pending.Push($child) }
        }
    }
    $lines = New-Object 'Collections.Generic.List[string]'
    $files = New-Object 'Collections.Generic.List[IO.FileInfo]'
    [long]$bytes = 0
    foreach ($item in @($items.ToArray() | Sort-Object FullName)) {
        $relative = $item.FullName.Substring($full.Length)
        if ($item -is [IO.DirectoryInfo]) {
            $lines.Add("D`t$relative`t$($item.CreationTimeUtc.Ticks)")
        } else {
            $bytes += $item.Length
            $files.Add($item)
            $lines.Add("F`t$relative`t$($item.Length)`t$($item.CreationTimeUtc.Ticks)`t$($item.LastWriteTimeUtc.Ticks)")
        }
    }
    foreach ($link in $links) {
        $relative = $link.FullName.Substring($full.Length)
        $lines.Add("R`t$relative`t$($link.LinkType)`t$($link.Target -join '|')`t$($link.CreationTimeUtc.Ticks)")
    }
    # .NET Frameworkと.NETの照合順序差を、ファイルの変更と誤認しない。
    $lines.Sort([StringComparer]::Ordinal)
    $content = @($lines | Where-Object { !$_.StartsWith("R`t") }) -join "`n"
    return [pscustomobject]@{path=$full;bytes=$bytes;fileCount=$files.Count;linkCount=$links.Count;fingerprint=(Get-DWHash ($lines -join "`n"));contentFingerprint=(Get-DWHash $content);files=$files.ToArray();links=$links.ToArray();directories=$directories.ToArray();cloudSync=$cloudSync}
}

function Get-DWProcesses {
    $all = @(Get-CimInstance Win32_Process)
    $self = @($all | Where-Object { $_.ProcessId -eq $PID })[0]
    $wrapperPid = $null
    if ($self -and $self.ParentProcessId) {
        $parent = @($all | Where-Object { $_.ProcessId -eq $self.ParentProcessId })[0]
        # delWork.cmd 経由の呼び出しで、引数に同じパスを持つ自身の親 cmd.exe を使用中と誤認しない。
        if ($parent -and $parent.Name -ieq 'cmd.exe' -and $parent.CommandLine -match '(?i)delWork(?:\.cmd)?\b') {
            $wrapperPid = $parent.ProcessId
        }
    }
    return @($all | Where-Object { $_.ProcessId -ne $PID -and $_.ProcessId -ne $wrapperPid })
}

function Assert-DWIdle($Inventory, $Processes) {
    $needle = $Inventory.path.Replace('/', '\')
    foreach ($process in $Processes) {
        foreach ($value in @($process.CommandLine, $process.ExecutablePath)) {
            if ($value -and $value.Replace('/', '\').IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                throw "使用中の可能性: PID $($process.ProcessId) $($process.Name)"
            }
        }
    }
    foreach ($file in $Inventory.files) {
        try {
            if ($Inventory.cloudSync) {
                # 内容を開くと、オンライン専用ファイルが取得されることがある。
                Initialize-DWFileMetadata
                [DelWork.FileMetadata]::CheckCloudFileIdle($file.FullName)
                continue
            }
            $stream = [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
            $stream.Dispose()
        } catch { throw "排他確認できないファイル: $($file.FullName)" }
    }
}

function Read-DWQueue([string]$File) {
    if (!(Test-Path -LiteralPath $File -PathType Leaf)) { throw "削除待ち一覧がありません: $File" }
    return ConvertFrom-DWQueue (Get-Content -LiteralPath $File -Raw -Encoding UTF8)
}

function ConvertFrom-DWQueue([string]$JsonText) {
    $queue = ConvertFrom-Json -InputObject $JsonText
    if ($queue.version -ne 1) { throw '未対応の削除待ち一覧です。' }
    return $queue
}

function Write-DWQueue([string]$File, $Queue) {
    $full = Get-DWCanonical $File
    $parent = [IO.Path]::GetDirectoryName($full)
    if ($parent -and !(Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $parent | Out-Null
    }
    $temporary = $full + ".tmp-$PID"
    [IO.File]::WriteAllText($temporary, ($Queue | ConvertTo-Json -Depth 8) + "`r`n", [Text.UTF8Encoding]::new($true))
    Move-Item -LiteralPath $temporary -Destination $full -Force
}

function Initialize-DWQueueFile([string]$File) {
    $full = Get-DWCanonical $File
    Invoke-DWLocked {
        if (!(Test-Path -LiteralPath $full -PathType Leaf)) {
            $empty = [pscustomobject]@{version=1;protectedPaths=@();entries=@()}
            Write-DWQueue $full $empty
        }
    }
    return $full
}

function Invoke-DWLocked([scriptblock]$Action) {
    $mutex = [Threading.Mutex]::new($false, 'Local\delWork-queue')
    $taken = $false
    try {
        try { $taken = $mutex.WaitOne(1000) } catch [Threading.AbandonedMutexException] { $taken = $true }
        if (!$taken) { throw '別のdelWorkが一覧を更新しています。少し待って再実行してください。' }
        & $Action
    } finally {
        if ($taken) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Add-DWEntry([string]$File, [string]$Target, [string]$Why, [string]$Source) {
    if ([string]::IsNullOrWhiteSpace($Why) -or [string]::IsNullOrWhiteSpace($Source)) { throw '不要と判断した理由（-Reason）と確認根拠（-Evidence）を指定してください。' }
    Invoke-DWLocked {
        $queue = Read-DWQueue $File
        $inventory = Get-DWInventory $Target $queue.protectedPaths
        Assert-DWIdle $inventory (Get-DWProcesses)
        foreach ($entry in $queue.entries) {
            if ($entry.status -eq 'pending' -and $entry.path -ne $inventory.path -and ((Test-DWWithin $entry.path $inventory.path) -or (Test-DWWithin $inventory.path $entry.path))) {
                throw "既存の削除待ち対象と重複しています: $($entry.path)"
            }
        }
        $entry = [pscustomobject]@{id=(Get-DWHash $inventory.path.ToLowerInvariant()).Substring(0,12);path=$inventory.path;reason=$Why;evidence=$Source;bytes=$inventory.bytes;fileCount=$inventory.fileCount;linkCount=$inventory.linkCount;fingerprint=$inventory.fingerprint;registeredAt=(Get-Date).ToString('o');status='pending';lastResult=$null}
        if ($inventory.cloudSync) { $entry | Add-Member -NotePropertyName cloudSync -NotePropertyValue $true }
        $queue.entries = @($queue.entries | Where-Object { $_.path -ne $inventory.path }) + @($entry)
        Write-DWQueue $File $queue
        return $entry
    }
}

function Test-DWAbsent([string]$Target) {
    $full = Get-DWCanonical $Target
    $path = $full
    while ($path) {
        try { $attributes = [IO.File]::GetAttributes($path) }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] {
            $path = [IO.Path]::GetDirectoryName($path)
            continue
        }
        if ($path -eq $full) { return $false }
        if (($attributes -band [IO.FileAttributes]::ReparsePoint) -and !(Test-DWCloudPlaceholder $path)) {
            throw 'リンク先を確認できません。'
        }
        return $true
    }
    throw 'ドライブにアクセスできません。'
}

function Get-DWSnapshotBytes([string]$File, [switch]$Prune) {
    if (!$Prune) { return ,([IO.File]::ReadAllBytes($File)) }
    Invoke-DWLocked {
        $bytes = [IO.File]::ReadAllBytes($File)
        $queue = ConvertFrom-DWQueue ([Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF))
        $kept = @(foreach ($entry in $queue.entries) {
            if ($entry.status -eq 'pending') {
                try { if (Test-DWAbsent $entry.path) { continue } }
                catch { }
            }
            $entry
        })
        if ($kept.Count -lt @($queue.entries).Count) {
            $queue.entries = $kept
            Write-DWQueue $File $queue
            $bytes = [IO.File]::ReadAllBytes($File)
        }
        return ,$bytes
    }
}

function Get-DWPlan($Queue, [string]$EntryId) {
    $entries = @($Queue.entries | Where-Object status -eq 'pending')
    if ($EntryId) {
        $entries = @($entries | Where-Object id -eq $EntryId)
        if ($entries.Count -eq 0) { throw "削除待ちに該当するIDがありません: $EntryId" }
    }
    Get-DWRows $Queue $entries
}

function Get-DWRows($Queue, $Entries) {
    if (@($Entries).Count -eq 0) { return }
    $processes = Get-DWProcesses
    foreach ($entry in $Entries) {
        $state = 'ready'
        $detail = ''
        $current = $null
        try {
            if (Test-DWAbsent $entry.path) { $state = 'missing'; $detail = '既に存在しません' }
            else {
                $inventory = Get-DWInventory $entry.path $Queue.protectedPaths
                $current = [pscustomobject]@{bytes=$inventory.bytes;files=$inventory.fileCount;links=$inventory.linkCount}
                if ($inventory.cloudSync -ne [bool]$entry.cloudSync) { throw 'OneDriveの同期範囲が変わっています。確認して再登録してください。' }
                if ($inventory.fingerprint -ne $entry.fingerprint) { throw '登録後に内容が変わっています。確認して再登録してください。' }
                Assert-DWIdle $inventory $processes
            }
        } catch { $state = 'held'; $detail = $_.Exception.Message }
        [pscustomobject]@{
            id=$entry.id;path=$entry.path;bytes=$entry.bytes;files=$entry.fileCount;links=$entry.linkCount
            state=$state;detail=$detail;reason=$entry.reason;cloudSync=[bool]$entry.cloudSync
            current=$current;registeredAt=$entry.registeredAt;evidence=$entry.evidence
        }
    }
}

function Get-DWDelta($Queue, [string]$Prior) {
    $knownById = @{}
    if ($Prior) {
        foreach ($key in (ConvertFrom-Json -InputObject $Prior)) {
            $knownById[$key.id] = $key.stamp
        }
    }
    $protection = ConvertTo-Json -InputObject @($Queue.protectedPaths) -Compress
    $syncRoots = @(Get-DWOneDriveRoots) -join "`n"
    $changed = [Collections.Generic.List[object]]::new()
    $keys = @(foreach ($entry in $Queue.entries) {
        if ($entry.status -ne 'pending') { continue }
        try {
            if (Test-DWAbsent $entry.path) { continue }
            $item = Get-Item -LiteralPath $entry.path -Force
            $observed = '{0}:{1}:{2}' -f $item.Attributes, $item.LastWriteTimeUtc.Ticks, $item.Length
        } catch { $observed = 'unavailable' }
        $registration = ConvertTo-Json -InputObject $entry -Depth 8 -Compress
        $stamp = Get-DWHash "$protection`n$syncRoots`n$registration`n$observed"
        if ($knownById[$entry.id] -ne $stamp) { $changed.Add($entry) }
        [pscustomobject]@{id=$entry.id;stamp=$stamp}
    })
    $rows = @(Get-DWRows $Queue $changed.ToArray())
    $missing = @($rows | Where-Object state -eq 'missing' | ForEach-Object id)
    [pscustomobject]@{
        keys=@($keys | Where-Object { $_.id -notin $missing })
        rows=@($rows | Where-Object state -ne 'missing')
    }
}

function Show-DWPlan($Plan, [switch]$ShowRegistration) {
    foreach ($row in $Plan) {
        Write-Host ('[{0}] {1}  {2}  {3}' -f $row.state, $row.id, (Format-DWSize $row.bytes), $row.path)
        if ($row.detail) { Write-Host "  $($row.detail)" -ForegroundColor Yellow }
        if ($row.links) { Write-Host "  内部リンク $($row.links) 件はリンク自体だけを削除します。" }
        if ($ShowRegistration -or ($row.state -eq 'held' -and $null -ne $row.current)) {
            Write-Host ('  登録時  {0:N0} B / ファイル {1} 件 / 内部リンク {2} 件' -f $row.bytes, $row.files, $row.links)
            if ($null -eq $row.current) { Write-Host '  現在    未取得' }
            else { Write-Host ('  現在    {0:N0} B / ファイル {1} 件 / 内部リンク {2} 件' -f $row.current.bytes, $row.current.files, $row.current.links) }
        }
        if ($ShowRegistration) {
            Write-Host "  登録日時  $($row.registeredAt)"
            Write-Host ('  登録理由  ' + ($row.reason -replace '[\p{Cc}]', ' '))
            Write-Host ('  確認根拠  ' + ($row.evidence -replace '[\p{Cc}]', ' '))
        }
    }
    $ready = @($Plan | Where-Object state -eq 'ready')
    $bytes = ($ready | Measure-Object -Property bytes -Sum).Sum
    $heldCount = @($Plan | Where-Object state -eq 'held').Count
    $missingCount = @($Plan | Where-Object state -eq 'missing').Count
    Write-Host ('削除可能 {0} 件 / {1}、保留 {2} 件、実体なし {3} 件。' -f $ready.Count, (Format-DWSize $bytes), $heldCount, $missingCount)
    if ($Plan.Count -gt 0 -and !$ShowRegistration) { Write-Host '登録理由・確認根拠の確認は delWork -List -Id <ID>。' }
}

function Get-DWChoiceKey {
    $key = [Console]::ReadKey($true)
    if ($key.Key -eq [ConsoleKey]::C -and ($key.Modifiers -band [ConsoleModifiers]::Control)) { return 'Escape' }
    return $key.Key.ToString()
}

function Get-DWDisplayText([string]$Value, [int]$Width) {
    $text = $Value -replace '[\x00-\x1f\x7f]', ' '
    if ($Width -lt 2) { return '' }
    $elements = [Globalization.StringInfo]::GetTextElementEnumerator($text)
    $result = [Text.StringBuilder]::new()
    $cells = 0
    while ($elements.MoveNext()) {
        $element = $elements.GetTextElement()
        $length = $Host.UI.RawUI.LengthInBufferCells($element)
        if ($cells + $length -gt $Width - 1) { return $result.ToString() + '…' }
        [void]$result.Append($element)
        $cells += $length
    }
    return $result.ToString()
}

function Get-DWPageSize {
    try { return [Math]::Max(1, [Console]::WindowHeight - 12) }
    catch [IO.IOException] { return 13 }
}

function Format-DWSize([long]$Bytes) {
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KiB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

function Show-DWChoiceFrame($Plan, $Selected, [int]$Focus) {
    $width = [Math]::Max(20, [Console]::WindowWidth - 1)
    $pageSize = Get-DWPageSize
    $start = if ($Focus -eq 0) { 0 } else { [int]([Math]::Floor(($Focus - 1) / $pageSize) * $pageSize) }
    $end = [Math]::Min($Plan.Count, $start + $pageSize)
    $bytes = ($Plan | Where-Object { $Selected.Contains($_.id) } | Measure-Object bytes -Sum).Sum
    [Console]::Clear()
    Write-Host 'delWork — 削除前の確認' -ForegroundColor Cyan
    Write-Host (Get-DWDisplayText '↑↓ 移動 / Enter 残す・戻す / Home 実行行へ / Esc 中止' $width)
    Write-Host (Get-DWDisplayText '→ 詳細 / PgUp・PgDn ページ移動。残した対象は削除待ちに残ります。' $width)
    Write-Host ''
    $action = if ($Selected.Count) { 'この内容で削除へ進む — {0}件 / {1}' -f $Selected.Count, (Format-DWSize $bytes) } else { '全件を残して終了（削除しません）' }
    if ($Focus -eq 0) { Write-Host (' > ' + (Get-DWDisplayText $action ($width - 3))) -ForegroundColor White -BackgroundColor DarkBlue }
    else { Write-Host ('   ' + (Get-DWDisplayText $action ($width - 3))) }
    Write-Host ('対象 {0}〜{1} / {2}' -f ($start + 1), $end, $Plan.Count) -ForegroundColor DarkGray
    for ($i = $start; $i -lt $end; $i++) {
        $row = $Plan[$i]
        $label = if ($row.state -ne 'ready') { '保留' } elseif ($Selected.Contains($row.id)) { '削除' } else { '残す' }
        $line = '[{0}] {1}  {2}' -f $label, (Format-DWSize $row.bytes), $row.path
        if ($Focus -eq $i + 1) { Write-Host (' > ' + (Get-DWDisplayText $line ($width - 3))) -ForegroundColor White -BackgroundColor DarkBlue }
        else {
            $color = if ($label -eq '残す') { 'Cyan' } elseif ($label -eq '保留') { 'Yellow' } else { 'Gray' }
            Write-Host ('   ' + (Get-DWDisplayText $line ($width - 3))) -ForegroundColor $color
        }
    }
    Write-Host ''
    if ($Focus -gt 0) {
        $row = $Plan[$Focus - 1]
        Write-Host (Get-DWDisplayText $row.path $width)
        Write-Host (Get-DWDisplayText $(if ($row.detail) { $row.detail } else { $row.reason }) $width) -ForegroundColor DarkGray
        Write-Host (Get-DWDisplayText 'パス・理由の全文は → で確認できます。' $width)
    } else {
        Write-Host (Get-DWDisplayText '一覧の [削除] だけを処理します。変更・使用中の対象は削除直前にも再確認します。' $width)
        Write-Host (Get-DWDisplayText '除外がなければEnter。管理者でなければWindowsの確認が開きます。' $width)
    }
}

function Show-DWChoiceDetail($Row) {
    [Console]::Clear()
    Write-Host $Row.path -ForegroundColor Cyan
    Write-Host ('容量: {0:N3} GiB / ファイル: {1} / 内部リンク: {2}' -f ($Row.bytes / 1GB), $Row.files, $Row.links)
    Write-Host ('状態: ' + $Row.state)
    Write-Host ('理由: ' + $Row.reason)
    if ($Row.detail) { Write-Host $Row.detail -ForegroundColor Yellow }
    Write-Host ''
    Write-Host '何かキーを押すと一覧へ戻ります。'
    [void](Get-DWChoiceKey)
}

function Select-DWPlan($Plan) {
    $selected = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $Plan) { if ($row.state -eq 'ready') { [void]$selected.Add($row.id) } }
    $focus = 0
    while ($true) {
        Show-DWChoiceFrame $Plan $selected $focus
        $key = Get-DWChoiceKey
        switch ($key) {
            'Escape' { return [pscustomobject]@{cancelled=$true; ids=@()} }
            'Q' { return [pscustomobject]@{cancelled=$true; ids=@()} }
            'UpArrow' { $focus = [Math]::Max(0, $focus - 1) }
            'DownArrow' { $focus = [Math]::Min($Plan.Count, $focus + 1) }
            'Home' { $focus = 0 }
            'End' { $focus = $Plan.Count }
            'PageUp' { $focus = [Math]::Max(0, $focus - (Get-DWPageSize)) }
            'PageDown' { $focus = [Math]::Min($Plan.Count, $focus + (Get-DWPageSize)) }
            'RightArrow' { if ($focus -gt 0) { Show-DWChoiceDetail $Plan[$focus - 1] } }
            { $_ -in @('Enter', 'Spacebar') } {
                if ($focus -eq 0 -and $key -eq 'Enter') {
                    return [pscustomobject]@{cancelled=$false; ids=@($Plan | Where-Object { $selected.Contains($_.id) } | ForEach-Object id)}
                }
                if ($focus -gt 0 -and $Plan[$focus - 1].state -eq 'ready') {
                    $id = $Plan[$focus - 1].id
                    if (!$selected.Remove($id)) { [void]$selected.Add($id) }
                }
            }
        }
    }
}

function Test-DWInteractive {
    return [Environment]::UserInteractive -and ![Console]::IsInputRedirected -and ![Console]::IsOutputRedirected -and [Environment]::GetCommandLineArgs() -notcontains '-NonInteractive'
}

function Test-DWAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Remove-DWChecked($Entry, $ProtectedPaths) {
    $inventory = Get-DWInventory $Entry.path $ProtectedPaths
    if ($inventory.cloudSync -ne [bool]$Entry.cloudSync) { throw 'OneDriveの同期範囲が変わっています。確認して再登録してください。' }
    if ($inventory.fingerprint -ne $Entry.fingerprint) { throw '削除直前に対象が変わりました。保留します。' }
    Assert-DWIdle $inventory (Get-DWProcesses)
    if ($inventory.cloudSync -and $inventory.directories.Count) {
        # 新しく同期された項目を巻き込まないよう、検査済みのファイルと空フォルダーだけを処理する。
        foreach ($file in $inventory.files) {
            $filePath = Assert-DWPath $file.FullName $ProtectedPaths
            [IO.File]::Delete($filePath)
        }
        for ($i = $inventory.directories.Count - 1; $i -ge 0; $i--) {
            $directoryPath = Assert-DWPath $inventory.directories[$i] $ProtectedPaths
            [IO.Directory]::Delete($directoryPath, $false)
        }
        return
    }
    # 再帰削除へリンクを渡すと、PowerShellの版によりリンク先まで扱うため先に外す。
    foreach ($link in $inventory.links) {
        $linkPath = Get-DWCanonical $link.FullName
        if ($linkPath -eq $inventory.path -or !(Test-DWWithin $linkPath $inventory.path)) { throw 'リンクの削除範囲が変わりました。' }
        if ($link -is [IO.DirectoryInfo]) { [IO.Directory]::Delete($linkPath) }
        else { [IO.File]::Delete($linkPath) }
    }
    if ($inventory.links.Count) {
        $afterUnlink = Get-DWInventory $Entry.path $ProtectedPaths
        if ($afterUnlink.links.Count -or $afterUnlink.contentFingerprint -ne $inventory.contentFingerprint) { throw 'リンク除去中に内容が変わりました。残りは保留します。' }
    }
    # 別シェルへの受け渡しでLiteralPathの境界を失わないようにする。
    Remove-Item -LiteralPath $inventory.path -Recurse:(!$inventory.cloudSync) -Force -ErrorAction Stop
    if (Test-Path -LiteralPath $inventory.path) { throw '対象が残っています。' }
}

function Invoke-DWApply([string]$File, [string]$ExpectedHash, [string]$Selection) {
    if (!(Test-DWInteractive) -or !(Test-DWAdmin)) { throw '削除は人間の対話的な管理者ターミナルからだけ実行できます。' }
    Invoke-DWLocked {
        if ((Get-DWFileHash $File) -ne $ExpectedHash) { throw 'UAC表示中に一覧が変わりました。delWorkを再実行してください。' }
        $queue = Read-DWQueue $File
        $plan = @(Get-DWPlan $queue)
        if ($Selection -notmatch '^[a-f0-9]{12}(,[a-f0-9]{12})*$') { throw '削除対象の選択がありません。delWorkを再実行してください。' }
        $ids = @($Selection.Split(','))
        if (@($ids | Select-Object -Unique).Count -ne $ids.Count -or @($ids | Where-Object { $_ -notin @($plan.id) }).Count) { throw '選択した対象が一覧と一致しません。' }
        foreach ($row in $plan) {
            if ($row.id -notin $ids) { Write-Host "残した: $($row.path)"; continue }
            $entry = @($queue.entries | Where-Object id -eq $row.id)[0]
            if ($row.state -eq 'missing') { $entry.status = 'missing'; $entry.lastResult = '既に存在しないためスキップ' }
            elseif ($row.state -eq 'held') {
                $entry.lastResult = $row.detail
                $script:DWTrayPartial = $true
                Write-Warning "$($row.path): $($row.detail)"
            }
            else {
                try {
                    Remove-DWChecked $entry $queue.protectedPaths
                    $entry.status = 'deleted'
                    $entry.lastResult = (Get-Date).ToString('o')
                    Write-Host "削除完了: $($entry.path)"
                } catch {
                    $entry.lastResult = $_.Exception.Message
                    $script:DWTrayPartial = $true
                    Write-Warning "$($entry.path): $($entry.lastResult)"
                }
            }
            Write-DWQueue $File $queue
        }
        Write-Host '処理が終わりました。残りは delWork -List で確認できます。'
    }
}

function Invoke-DelWork {
    if (($Json -or $Id) -and !$List) { throw '-Json と -Id は -List と一緒に指定してください。' }
    if ($Snapshot -and (!$List -or !$Json -or $Id)) { throw '-Snapshot は -List -Json と一緒に指定してください。' }
    if ($PruneMissing -and !$Snapshot) { throw '-PruneMissing は -List -Json -Snapshot と一緒に指定してください。' }
    if (($Delta -and !$PruneMissing) -or ($Known -and !$Delta)) { throw '-Delta は -List -Json -Snapshot -PruneMissing と一緒に指定してください。' }
    if ($Version) {
        Write-Output $script:DelWorkVersion
        return
    }
    if ($Init) {
        $initialized = Initialize-DWQueueFile $QueuePath
        Write-Output "Initialized: $initialized"
        return
    }
    if ($Help) {
        Write-Host 'delWork             ↑↓＋Enterで今回は残す対象を選び、実行行のEnterで削除へ進む'
        Write-Host 'delWork -List       現在の削除可能/保留一覧だけを見る（昇格・削除なし）'
        Write-Host 'delWork -List -Json 機械可読の一覧を返す'
        Write-Host 'delWork -List -Id <ID>  1件の状態・登録理由・確認根拠を確認する（-Json 併用可）'
        Write-Host 'delWork -Add -Path <絶対パス> -Reason <不要な理由> -Evidence <確認根拠>'
        Write-Host 'delWork -Init       削除待ちキューを初期化する（既存キューは維持）'
        Write-Host 'delWork -Version    バージョンを表示する'
        Write-Host 'AIは -Add / -List まで。人間がいるときに delWork（または通知領域トレイ）を実行してください。'
        return
    }
    if (!$script:DWExplicitQueuePath -and !(Test-Path -LiteralPath $QueuePath -PathType Leaf)) {
        [void](Initialize-DWQueueFile $QueuePath)
    }
    if ($Add) {
        $entry = Add-DWEntry $QueuePath $Path $Reason $Evidence
        Write-Host ('削除待ちに登録: {0} ({1})' -f $entry.path, (Format-DWSize $entry.bytes))
        Write-Host '人間が確認して削除するときは delWork（または通知領域の delWork トレイ）を実行してください。'
        return
    }
    if ($Apply) {
        Invoke-DWApply $QueuePath $QueueHash $SelectedIds
        return
    }
    if ($Snapshot) {
        # 管理者に渡すハッシュと画面の候補が別々の版にならないよう、一度読んだバイト列を使う。
        $bytes = Get-DWSnapshotBytes $QueuePath -Prune:$PruneMissing
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $hash = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
        $snapshotQueue = ConvertFrom-DWQueue ([Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF))
        if ($Delta) {
            $changes = Get-DWDelta $snapshotQueue $Known
            [pscustomobject]@{hash=$hash;keys=$changes.keys;rows=$changes.rows} | ConvertTo-Json -Depth 6
            return
        }
        $snapshotRows = @(Get-DWPlan $snapshotQueue)
        if ($PruneMissing) { $snapshotRows = @($snapshotRows | Where-Object state -ne 'missing') }
        [pscustomobject]@{hash=$hash;rows=$snapshotRows} | ConvertTo-Json -Depth 6
        return
    }
    $previewHash = Get-DWFileHash $QueuePath
    $queue = Read-DWQueue $QueuePath
    $plan = @(Get-DWPlan $queue $Id)
    if ($List -and $Json) { ConvertTo-Json -InputObject $plan -Depth 5; return }
    if ($List -or @($plan | Where-Object state -eq 'ready').Count -eq 0) { Show-DWPlan $plan -ShowRegistration:([bool]$Id); return }
    if (!(Test-DWInteractive)) { throw '人間がいるターミナルで delWork を実行してください。自動実行では昇格・削除しません。' }
    $selection = Select-DWPlan $plan
    if ($selection.cancelled) { Write-Host 'キャンセルしました。削除していません。'; return }
    if (!$selection.ids.Count) { Write-Host '全件を残しました。削除待ち一覧は変更していません。'; return }
    $hash = Get-DWFileHash $QueuePath
    if ($hash -ne $previewHash) { throw '一覧表示中に登録内容が変わりました。delWorkを再実行してください。' }
    if (Test-DWAdmin) {
        Invoke-DWApply $QueuePath $hash ($selection.ids -join ',')
    } else {
        Write-Host ('選択した{0}件を削除します。Windowsの確認で「はい」を選ぶと実行します。' -f $selection.ids.Count)
        $shell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $scriptFile = Get-DWCanonical $script:DelWorkScript
        $queueFile = Get-DWCanonical $QueuePath
        $arguments = '-NoProfile -File "{0}" -Apply -QueueHash {1} -SelectedIds {2} -QueuePath "{3}"' -f $scriptFile, $hash, ($selection.ids -join ','), $queueFile
        try {
            $child = Start-Process -FilePath $shell -ArgumentList $arguments -Verb RunAs -WindowStyle Normal -Wait -PassThru
            $script:DWCompletionAcknowledged = $true
            if ($child.ExitCode -ne 0) { Write-Warning '管理者側の処理を確認してください。削除できなかった対象は一覧に残ります。' }
        } catch {
            if ($_.Exception.NativeErrorCode -eq 1223 -or $_.Exception.InnerException.NativeErrorCode -eq 1223) { Write-Host 'キャンセルしました。削除していません。' }
            else { throw }
        }
    }
}

function Test-DWOwnWindow([string[]]$ProcessArguments) {
    for ($i = 0; $i -lt $ProcessArguments.Count - 1; $i++) {
        if ($ProcessArguments[$i] -ieq '-File') {
            try { return [IO.Path]::GetFullPath($ProcessArguments[$i + 1]).Equals($script:DelWorkScript, [StringComparison]::OrdinalIgnoreCase) }
            catch { return $false }
        }
    }
    return $false
}

function Invoke-DWCommand {
    $ownWindow = Test-DWOwnWindow ([Environment]::GetCommandLineArgs())
    $closeWindow = $ownWindow -and !$List -and !$Add -and !$Help -and !$Init -and !$Version -and (Test-DWInteractive)
    $script:DWCompletionAcknowledged = $false
    $script:DWTrayPartial = $false
    $exitCode = 0
    try {
        Invoke-DelWork
        if ($TrayApply -and $script:DWTrayPartial) { $exitCode = 2 }
    }
    catch {
        if (!$closeWindow -and !$TrayApply) { throw }
        $exitCode = 1
        Write-Error -ErrorRecord $_ -ErrorAction Continue
    }
    finally {
        # -File内のexitは-NoExitを打ち消せない。専用hostだけを終了し、普段のターミナルへ伝播させない。
        if ($closeWindow -and !$TrayApply) {
            if (!$script:DWCompletionAcknowledged) { [void](Read-Host 'EnterでdelWorkのウィンドウを閉じる') }
            [Environment]::Exit($exitCode)
        }
    }
    if ($TrayApply) { exit $exitCode }
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-DWCommand }
