param([Parameter(Mandatory=$true)][string]$ScratchParent)
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'delWork.ps1')

$parent = (Resolve-Path -LiteralPath $ScratchParent).Path
$testRoot = Join-Path $parent ('delwork-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $testRoot)
$checks = New-Object 'Collections.Generic.List[string]'

function Assert-True($Value, [string]$Name) {
    if (!$Value) { throw "FAIL: $Name" }
    $checks.Add($Name)
}

function Assert-Throws([scriptblock]$Action, [string]$Name) {
    $thrown = $false
    try { & $Action | Out-Null } catch { $thrown = $true }
    Assert-True $thrown $Name
}

function New-Fixture([string]$Name) {
    $folder = Join-Path $testRoot $Name
    [void](New-Item -ItemType Directory -Path $folder)
    [IO.File]::WriteAllText((Join-Path $folder 'データ.txt'), 'before', [Text.UTF8Encoding]::new($false))
    return $folder
}

try {
    $sentinel = New-Fixture '保持する隣のフォルダ'
    $queueFile = Join-Path $testRoot 'queue.json'
    $queue = [pscustomobject]@{version=1;protectedPaths=@($sentinel);entries=@()}
    Write-DWQueue $queueFile $queue
    $target = New-Fixture '削除対象 [1]'
    foreach ($name in @('a-b.txt', 'a_b.txt', 'a.b.txt', 'ab.txt')) { [IO.File]::WriteAllText((Join-Path $target $name), $name) }
    $entry = Add-DWEntry $queueFile $target '試験用' 'synthetic-test'
    Assert-True ((Read-DWQueue $queueFile).entries.Count -eq 1) '日本語・空白・角括弧をLiteralPathで登録'
    $command = Join-Path (Split-Path $PSScriptRoot -Parent) 'delWork.cmd'
    $cmdQueueFile = Join-Path $testRoot 'cmd-queue.json'
    Write-DWQueue $cmdQueueFile ([pscustomobject]@{version=1;protectedPaths=@($sentinel);entries=@()})
    $cmdTarget = New-Fixture 'cmd経由登録対象'
    & $command -Add -Path $cmdTarget -Reason 'cmd経由試験' -Evidence 'synthetic-test' -QueuePath $cmdQueueFile | Out-Null
    Assert-True ($LASTEXITCODE -eq 0 -and (Read-DWQueue $cmdQueueFile).entries.Count -eq 1) 'cmd入口からの-Addが自身の親cmd.exeを使用中と誤認しない'
    $cliPlan = & $command -List -Json -QueuePath $queueFile
    Assert-True ($LASTEXITCODE -eq 0 -and @($cliPlan | ConvertFrom-Json)[0].state -eq 'ready') 'cmd入口からWindows PowerShell 5.1で一覧を取得'
    [void](Add-DWEntry $queueFile $target '更新' 'synthetic-test')
    Assert-True ((Read-DWQueue $queueFile).entries.Count -eq 1) '再登録は同じ対象を重複させない'
    Assert-Throws { Assert-DWPath $testRoot @($sentinel) } '保護対象を含む親の削除を拒否'
    Assert-Throws { Assert-DWPath $sentinel @($sentinel) } '保護対象そのものの削除を拒否'
    Assert-Throws { Get-DWCanonical ($testRoot + '\..\elsewhere') } '親移動を含むパスを拒否'
    Assert-Throws { Get-DWCanonical ($testRoot + '\*') } 'ワイルドカードを拒否'
    Assert-Throws { Assert-DWPath 'C:\' @() } 'ドライブルートを拒否'
    $originalFingerprint = $entry.fingerprint
    $data = Join-Path $target 'データ.txt'
    [IO.File]::WriteAllText($data, 'changed content')
    $plan = @(Get-DWPlan (Read-DWQueue $queueFile))
    Assert-True ($plan[0].state -eq 'held') '登録後に内容が変わった対象を保留'
    Assert-Throws { Remove-DWChecked $entry @($sentinel) } '削除直前の再検査でも変更を拒否'
    Assert-True (Test-Path -LiteralPath $data) '変更したファイルは残る'
    $entry = Add-DWEntry $queueFile $target '更新後を確認' 'synthetic-test'
    $locked = [IO.File]::Open($data, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    try {
        $plan = @(Get-DWPlan (Read-DWQueue $queueFile))
        Assert-True ($plan[0].state -eq 'held' -and $plan[0].detail -match '排他確認') '実ファイルのロックを検出して保留'
    } finally { $locked.Dispose() }
    $inventory = Get-DWInventory $target @($sentinel)
    Assert-Throws { Assert-DWIdle $inventory @([pscustomobject]@{ProcessId=999999;Name='fixture-worker';CommandLine=('worker "' + $target + '"');ExecutablePath=''}) } '対象を参照するプロセスを保留'
    $gitTarget = New-Fixture 'worktree'
    [IO.File]::WriteAllText((Join-Path $gitTarget '.git'), 'gitdir: synthetic')
    Assert-Throws { Get-DWInventory $gitTarget @() } 'Git worktreeを自動削除対象にしない'
    $link = Join-Path $testRoot 'junction'
    [void](New-Item -ItemType Junction -Path $link -Target $sentinel)
    try { Assert-Throws { Get-DWInventory $link @() } 'junctionの先を削除対象にしない' }
    finally {
        if ([IO.Path]::GetDirectoryName($link) -ne $testRoot) { throw 'Unexpected fixture link' }
        [IO.Directory]::Delete($link)
    }
    $linkContainer = New-Fixture 'リンクを含む削除対象'
    $nestedLink = Join-Path $linkContainer '外へのリンク'
    [void](New-Item -ItemType Junction -Path $nestedLink -Target $sentinel)
    $linkEntry = Add-DWEntry $queueFile $linkContainer 'リンクの実体は対象外' 'synthetic-test'
    Assert-True ($linkEntry.linkCount -eq 1 -and $linkEntry.fileCount -eq 1) '内部リンクをたどらず一覧化'
    Remove-DWChecked $linkEntry @($sentinel)
    Assert-True (!(Test-Path -LiteralPath $linkContainer) -and (Test-Path -LiteralPath (Join-Path $sentinel 'データ.txt'))) '内部junctionはリンクだけを外しリンク先を保持'
    Remove-DWChecked $entry @($sentinel)
    Assert-True (!(Test-Path -LiteralPath $target)) '登録済みの合成対象だけを実削除'
    Assert-True ((Get-Content -LiteralPath (Join-Path $sentinel 'データ.txt') -Raw) -eq 'before') '隣の保護対象を保持'
    $plan = @(Get-DWPlan (Read-DWQueue $queueFile))
    Assert-True (@($plan | Where-Object state -ne 'missing').Count -eq 0) '削除済み対象を再削除しない'
    if (!(Test-DWInteractive)) {
        Assert-Throws { Invoke-DWApply $queueFile 'unused' } '非対話実行では管理者削除へ進まない'
    }
    [pscustomobject]@{passed=$checks.Count;checks=$checks.ToArray();powershell=$PSVersionTable.PSVersion.ToString();productionDeletion=$false} | ConvertTo-Json -Depth 4
} finally {
    $resolved = (Resolve-Path -LiteralPath $testRoot).Path
    if ([IO.Path]::GetDirectoryName($resolved) -ne $parent -or [IO.Path]::GetFileName($resolved) -notmatch '^delwork-test-[a-f0-9]{32}$') { throw 'Unexpected fixture cleanup path' }
    if (@(Get-ChildItem -LiteralPath $resolved -Force -Recurse | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count -gt 0) { throw 'Fixture contains an unexpected link' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
}
