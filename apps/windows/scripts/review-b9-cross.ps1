#requires -Version 7.3
# Uses the isolated main window and two OpenSSH endpoints in review-b4-hosts.ps1.
if (!$B9Cross -or !$app -or !$window -or !$left -or !$right) {
    throw 'Use review-b4-hosts.ps1 -Package <directory> -B9Cross'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"
$before = Read-Effects
function Assert-B9ReadOnly {
    Check-Effects $before
    Check (!((Api '/recordings/config').enabled)) 'Changed the local recording setting'
    Check (!((Api '/config/snapshots') | Where-Object { $_.id })) 'Created a local snapshot'
}
Assert-Target 0
Assert-B9ReadOnly
Choose-Navigation '登记服务设置' 'nav-registered-settings'
Wait-Until { Visible RegisteredSettingsService } 'Missing registered settings service picker'
Check (!(Ui RegisteredSettingsSnapshotCreate -popup).Current.IsEnabled) 'Unbound snapshot creation was enabled'
Close-Tool RegisteredSettingsService
Assert-B9ReadOnly
Assert-Target 0
Pass 'Opening registered service settings without a peer caused no local action or SSH login'

Choose-Navigation '返回终端页' 'nav-terminal'
Ensure-Sidebar
Select-Host stage-worker
Invoke-Ui OpenHost
Wait-Until { (Label Bytes) -eq '已收到远端输出' -and (Label TitleLabel) -eq 'stage-worker' } 'Control terminal did not connect' 30
$session = Assert-Target 1
Choose-Navigation '文件标准输入' 'open-execution-input'
Wait-Until { (Visible ExecStdinUseFile) -and (Ui ExecStdinManual -popup) } 'Advanced execution input was not exposed'
Check (!(Visible ExecStdinPreview)) 'Navigation showed file contents before a file was chosen'
Close-Tool ExecStdinManual
Assert-B9ReadOnly
Check ((Assert-Target 1) -ceq $session) 'Input navigation replaced the terminal'
Pass 'File input opened without dispatch, file preview or a second SSH channel'

Choose-Navigation '目录合并' 'nav-files'
Wait-Until { (Visible FileMergeUpload) -and (Visible FileMergeDownload) } 'Directory merge actions are not visible'
Check (!(Ui FileMergeUpload).Current.IsEnabled -and !(Ui FileMergeDownload).Current.IsEnabled) 'Merge enabled without directory selection'
Assert-B9ReadOnly
Check ((Assert-Target 1) -ceq $session) 'File navigation replaced the SSH connection'
Write-Json 'b9-cross.json' @{ session=$session; leftLogins=(Get-LoginCount $left); rightLogins=(Get-LoginCount $right)
    unchanged=$true; recording=(Api '/recordings/config').enabled }
Pass 'Both SFTP merge controls opened on the active terminal and stayed idle'
