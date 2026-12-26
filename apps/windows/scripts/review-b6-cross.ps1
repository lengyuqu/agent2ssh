#requires -Version 7.3
# Exercise all three B6 entry points against two isolated OpenSSH fixtures.
if (!$B6Cross -or !$window -or !$app -or !$left -or !$right) {
    throw 'Use review-b4-hosts.ps1 -Package <directory> -B6Cross'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"

. "$PSScriptRoot/review-window-helpers.ps1"

$before = Read-Effects
Check (![string]::IsNullOrEmpty($before.revision)) 'Expected a live editor revision'
Choose-Navigation 'overview 概览' 'nav-overview'
Invoke-Ui OverviewMonitor
Wait-Until { Visible ServiceMonitorRefresh } 'No monitor opened from the overview'
Close-Tool ServiceMonitorRefresh
Choose-Navigation 'policies 审批策略' 'nav-policies'
Wait-Until { Visible ApprovalPoliciesAdd } 'No policy editor opened from the palette'
Close-Tool ApprovalPoliciesAdd
Assert-Target 0
Check-Effects $before
Pass 'Overview and palette open read-only monitor and policy views without connecting or writing'

$previousClipboard = [Windows.Forms.Clipboard]::GetDataObject()
try {
    Open-ToolName 'ssh_metrics_trend'
    Wait-Until { Visible ServiceMonitorTrendLocal } 'MCP metrics trend did not land on the trend view'
    Close-Tool ServiceMonitorRefresh
    Open-ToolName 'ssh_approval_check'
    Wait-Until { (Visible ApprovalPoliciesPreviewCommand) -and (Ui ApprovalPoliciesPreviewCommand -popup).Current.HasKeyboardFocus } 'Approval check did not focus the preview command'
    Close-Tool ApprovalPoliciesPreviewCommand
} finally {
    if ($previousClipboard) { [Windows.Forms.Clipboard]::SetDataObject($previousClipboard, $true) }
    else { [Windows.Forms.Clipboard]::Clear() }
}
Check-Effects $before
Assert-Target 0
Pass 'MCP tool names route to the chosen sections, with zero command dispatch or policy writes'

Choose-Navigation '返回终端页' 'nav-terminal'
Ensure-Sidebar
$filename = "b6-$runId.txt"
$target = "/tmp/$filename"
foreach ($side in @($left, $right)) {
    $words = if ($side.Container -eq $right.Container) { 'B6Needle b6needle' } else { 'other side' }
    & $docker exec -u fixture $side.Container python3 -c 'import pathlib,sys;pathlib.Path(sys.argv[1]).write_text(sys.argv[2])' $target $words
    Check ($LASTEXITCODE -eq 0) 'Could not seed isolated files'
}
Select-Host stage-worker
Invoke-Ui OpenHost
Wait-Until { (Label Bytes) -eq '已收到远端输出' -and (Label TitleLabel) -eq 'stage-worker' } 'No output from selected SSH fixture' 30
$session = Assert-Target 1
if (!(Visible FileRemotePath)) { Invoke-Ui FilesToggle }
Set-Field FileRemotePath '/tmp'
Invoke-Ui FileRemoteGo
Wait-Until { (Ui FileRemoteList).Current.IsEnabled -and (Get-Value FileRemotePath) -eq '/tmp' } 'SFTP directory not ready'
Invoke-Ui FileAdvancedMenu
Invoke-Ui FileAdvancedSearch
Set-Field FileAdvancedGlob $filename
Invoke-Ui FileAdvancedSearchRun
Wait-Until { (Label FileAdvancedResult-0) -ceq $target } 'Advanced search target missing'
Invoke-Ui FileAdvancedResult-0
Wait-Until { (Ui PreviewRemoteFile).Current.IsEnabled } 'Search result was not selected'
# The current daemon audits this exact read-only advanced search as "exec".
# Account for that one row only, before opening the file, and reject any
# further execution or terminal input during preview and in-document search.
$searchRows = @(Api '/audit?limit=100' | Where-Object {
    $_.host -ceq 'stage-worker' -and $_.command -ceq 'sftp search /tmp' -and $_.outcome -eq 'success'
})
Check ($searchRows.Count -eq 1) 'Expected one successful search on the selected host'
if ($searchRows[0].action -eq 'exec') { $before.commands += $searchRows[0].id }
Check-Effects $before
Invoke-Ui PreviewRemoteFile
Wait-Until { (Label FilePreviewTitle) -ceq $filename -and (Visible FilePreviewFind) } 'Preview did not open for the located file'
Invoke-Ui FilePreviewFind
Set-Field FilePreviewFindField 'B6Needle'
Wait-Until { (Label FilePreviewFindCount) -match '1\D+2' } 'Wrong preview source or literal match count'
Invoke-Ui FilePreviewFindNext
Wait-Until { (Label FilePreviewFindCount) -match '2\D+2' } 'Did not navigate to the second match'
Invoke-Ui FilePreviewClose
Check ((Assert-Target 1) -ceq $session) 'File preview changed SSH or PTY identity'
Check-Effects $before
$reads = @(Api '/audit?limit=100' | Where-Object { $_.action -eq 'sftp_read' })
Check ($reads.Count -eq 1 -and $reads[0].host -ceq 'stage-worker' -and $reads[0].command -ceq "sftp read $target") 'Find or next reloaded the file or read another target'
Write-Json 'b6-cross.json' @{ session = $session; leftLogins = (Get-LoginCount $left); rightLogins = (Get-LoginCount $right)
    file = $filename; unchanged = $true; matches = 2; reads = $reads.Count; searches = $searchRows.Count }
Pass 'Advanced SFTP search and preview use the same PTY, exact host, and one SSH login'
