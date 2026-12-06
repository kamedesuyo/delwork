param([Parameter(Mandatory=$true)][string]$ScratchParent)
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'delWork.ps1')
$checks = New-Object 'Collections.Generic.List[string]'
function Assert-True($Value, [string]$Name) {
    if (!$Value) { throw "FAIL: $Name" }
    $checks.Add($Name)
}
function Assert-Throws([scriptblock]$Action, [string]$Name) {
    $caught = $false
    try { & $Action | Out-Null } catch { $caught = $true }
    Assert-True $caught $Name
}
$plan = @(
    [pscustomobject]@{id='aaaaaaaaaaaa';path='D:\fixture\削除候補';bytes=100;state='ready'},
    [pscustomobject]@{id='bbbbbbbbbbbb';path='D:\fixture\残す候補';bytes=200;state='ready'},
    [pscustomobject]@{id='cccccccccccc';path='D:\fixture\使用中';bytes=300;state='held'}
)
function Show-DWChoiceFrame($Plan, $Selected, [int]$Focus) {}
function Get-DWChoiceKey { return $script:Keys.Dequeue() }
function Choose([string[]]$Keys) {
    $script:Keys = [Collections.Generic.Queue[string]]::new()
    foreach ($key in $Keys) { $script:Keys.Enqueue($key) }
    return Select-DWPlan $plan
}
$choice = Choose @('Enter')
Assert-True (!$choice.cancelled -and ($choice.ids -join ',') -eq 'aaaaaaaaaaaa,bbbbbbbbbbbb') '最初のEnterはreadyだけを削除対象にする'
$choice = Choose @('DownArrow','DownArrow','Enter','Home','Enter')
Assert-True (($choice.ids -join ',') -eq 'aaaaaaaaaaaa') '矢印とEnterで選んだ1件を除外する'
$choice = Choose @('DownArrow','Enter','Enter','Home','Enter')
Assert-True ($choice.ids.Count -eq 2) 'もう一度Enterで除外を取り消せる'
$choice = Choose @('End','Enter','Home','Enter')
Assert-True ($choice.ids.Count -eq 2 -and 'cccccccccccc' -notin $choice.ids) 'heldをEnterで削除対象にできない'
$choice = Choose @('DownArrow','Enter','DownArrow','Enter','Home','Enter')
Assert-True (!$choice.cancelled -and $choice.ids.Count -eq 0) '全件除外は削除対象ゼロで終了する'
$choice = Choose @('Escape')
Assert-True ($choice.cancelled -and $choice.ids.Count -eq 0) 'Escは全体をキャンセルする'
$choice = Choose @('PageDown','PageUp','Home','Enter')
Assert-True ($choice.ids.Count -eq 2) 'ページ移動で削除対象は変わらない'

$testRoot = Join-Path (Resolve-Path -LiteralPath $ScratchParent).Path ('selection-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $testRoot)
$queueFile = Join-Path $testRoot 'queue.json'
$entries = @($plan | ForEach-Object { [pscustomobject]@{id=$_.id;path=$_.path;status='pending';lastResult=$null} })
$queue = [pscustomobject]@{version=1;protectedPaths=@();entries=$entries}
Write-DWQueue $queueFile $queue
$hash = Get-DWFileHash $queueFile
function Test-DWInteractive { return $true }
function Test-DWAdmin { return $true }
function Get-DWPlan($Queue) { return $plan }
$script:Deleted = @()
function Remove-DWChecked($Entry, $ProtectedPaths) { $script:Deleted += $Entry.id }

Invoke-DWApply $queueFile $hash 'aaaaaaaaaaaa'
$result = Read-DWQueue $queueFile
Assert-True (($script:Deleted -join ',') -eq 'aaaaaaaaaaaa') '管理者側も選択したIDだけを削除関数へ渡す'
Assert-True ($result.entries[0].status -eq 'deleted' -and $result.entries[1].status -eq 'pending') '今回は残す対象はpendingに残る'
Assert-True ($result.entries[2].status -eq 'pending') '保留対象を消去済みにしない'
Assert-Throws { Invoke-DWApply $queueFile $hash 'bbbbbbbbbbbb' } 'UAC中の一覧変更は適用を拒否する'
$hash = Get-DWFileHash $queueFile
Assert-Throws { Invoke-DWApply $queueFile $hash 'dddddddddddd' } '一覧にないIDは適用を拒否する'
Assert-Throws { Invoke-DWApply $queueFile $hash '' } '選択情報なしでは全件削除にフォールバックしない'
Assert-Throws { Invoke-DWApply $queueFile $hash 'bbbbbbbbbbbb,bbbbbbbbbbbb' } '重複IDの適用を拒否する'
Assert-True ($script:Deleted.Count -eq 1) '失敗した適用では削除関数を呼ばない'

[pscustomobject]@{passed=$checks.Count;checks=$checks.ToArray();powershell=$PSVersionTable.PSVersion.ToString();productionDeletion=$false;fixture=$testRoot} | ConvertTo-Json -Depth 4
