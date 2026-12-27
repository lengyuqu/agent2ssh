# Reuse the two same-name SSH fixtures from -B16Cross for new settings routes.
B16-Click Team
Wait-Until {
    (Label RegisteredTeamSource) -like "*$peerAlias*" -and (Visible RegisteredTeamImportPath)
} 'Management did not bind the team window to the original service'
$teamHandle = (Tool-Window RegisteredTeamService).Current.NativeWindowHandle
$draftPath = Join-Path $temp 'b17-unsaved-team.json'
Set-Field RegisteredTeamImportPath $draftPath
B16-Click Templates
Wait-Until {
    (Label RegisteredManagementStatus) -like '*草稿*' -and (B16-Value RegisteredTeamImportPath) -ceq $draftPath
} 'A cross-window template request lost a pending team import draft'
Set-Field RegisteredTeamImportPath ''
Wait-Until { (Ui RegisteredTeamTemplates -popup).Current.IsEnabled } 'Cleared draft did not release the team window'
B16-Click Templates
Wait-Until {
    (Tool-Window RegisteredTeamService).Current.NativeWindowHandle -eq $teamHandle -and
        (Label RegisteredTeamSource) -like "*$peerAlias*" -and (Visible RegisteredTeamTemplateList)
} 'Template navigation changed the target or duplicated the team window'
Close-Tool RegisteredTeamService
B16-CheckSelection
Pass 'B17 team and template navigation retained the service and protected an unsaved path'

B16-Click Sync
Wait-Until {
    (Label RegisteredSyncSource) -like "*$peerAlias*" -and (Visible RegisteredSyncExport) -and
        !(Ui RegisteredSyncExport -popup).Current.IsEnabled
} 'Selecting SSH sync bypassed the required diff'
$syncHandle = (Tool-Window RegisteredSyncService).Current.NativeWindowHandle
B16-Click Doctor
Wait-Until {
    (Tool-Window RegisteredSyncService).Current.NativeWindowHandle -eq $syncHandle -and
        (Label RegisteredSyncSource) -like "*$peerAlias*" -and (Label RegisteredSyncDoctorReport) -like '*服务版本*已运行*'
} 'The selected service Doctor did not appear in the same window'
Foreground
Choose-Navigation '登记服务 SSH 同步与诊断' 'nav-registered-sync'
Check ((Tool-Window RegisteredSyncService).Current.NativeWindowHandle -eq $syncHandle -and
    (Label RegisteredSyncSource) -like "*$peerAlias*") 'Palette reset the selected service'
Close-Tool RegisteredSyncService
B16-CheckSelection
Pass 'B17 SSH sync and Doctor used the same registered session without exporting or creating a login'
Write-Json 'b17-cross.json' @{ service=$peerAlias; teamDraft=$true; sameTeam=$true; sameDoctor=$true; exportDisabled=$true }
