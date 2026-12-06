param([ValidateSet('prompt','acknowledged','error','existing')][string]$Scenario = 'prompt')
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'delWork.ps1')
$source = $script:DelWorkScript
if (!(Test-DWOwnWindow @('powershell.exe','-NoExit','-File',$source))) { throw '専用hostを識別できない' }
if (Test-DWOwnWindow @('powershell.exe','-NoExit')) { throw '通常のterminalを専用hostと誤認した' }
if (Test-DWOwnWindow @('powershell.exe','-File','C:\different.ps1')) { throw '別scriptのhostを誤認した' }
if ($Scenario -ne 'existing') { $script:DelWorkScript = $PSCommandPath }
function Invoke-DelWork {
    Write-Host '合成確認は完了。実ファイルの削除はありません。'
    if ($Scenario -eq 'error') { throw '合成エラー: Enterで閉じる前に表示されること' }
    if ($Scenario -eq 'acknowledged') { $script:DWCompletionAcknowledged = $true }
}
Invoke-DWCommand
if ($Scenario -eq 'existing') { Write-Host 'PASS: 既存ターミナルへ戻りました'; return }
throw '完了後も専用hostが継続しています'
