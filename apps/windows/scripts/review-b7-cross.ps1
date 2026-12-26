#requires -Version 7.3
# Invoked from the two isolated OpenSSH fixtures in review-b4-hosts.ps1.
if (!$B7Cross -or !$app -or !$window -or !$left -or !$right) {
    throw 'Use review-b4-hosts.ps1 -Package <directory> -B7Cross'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"

$aliasName = 'B7FixtureSnippet'
$null = Api '/snippets' POST @{ name=$aliasName; command='printf B7_FIXTURE'; description='B7 navigation fixture' }
$before = Read-Effects
$envFile = Join-Path $config 'environments.toml'
Check (!(Test-Path -LiteralPath $envFile)) 'Fixture must start without a custom environment file'
Assert-Target 0
$clipBefore = [Windows.Forms.Clipboard]::GetDataObject()
try {
    Open-ToolName 'ssh_health_snapshot'
    Wait-Until { Visible HealthSnapshotRefresh } 'Snapshot tool did not open the read-only snapshot section'
    Invoke-Ui HealthSnapshotRefresh
    Close-Tool HealthSnapshotRefresh
    Open-ToolName 'ssh_doctor'
    Wait-Until { Visible HealthDoctorRun } 'Doctor tool did not open the diagnostic section'
    Close-Tool HealthDoctorRun
} finally {
    if ([Windows.Forms.Clipboard]::GetText() -in 'ssh_health_snapshot','ssh_doctor') {
        if ($clipBefore) { [Windows.Forms.Clipboard]::SetDataObject($clipBefore, $true) }
        else { [Windows.Forms.Clipboard]::Clear() }
    }
}
Check-Effects $before
Assert-Target 0
Pass 'MCP health and doctor names opened the correct monitor sections without collecting over SSH'

Choose-Navigation 'environments 编辑' 'nav-environments'
Wait-Until { (Visible LocalEnvironmentEditorAdd) -and (Ui LocalEnvironmentEditorAdd -popup).Current.IsEnabled } 'Environment editor unavailable'
Close-Tool LocalEnvironmentEditorAdd
Check (!(Test-Path -LiteralPath $envFile)) 'Read-only editor navigation created a registry'
Check-Effects $before
Assert-Target 0
Pass 'Local environment editor opened without creating a registry or dispatching work'

Choose-Navigation "multi $aliasName" "multi-snippet:$aliasName"
Wait-Until { Visible SnippetRunSelectionSummary } 'No multi-host selection view'
Check (!(Ui SnippetRunExecute -popup).Current.IsEnabled) 'Opening a snippet armed execution without a preview'
Close-Tool SnippetRunSelectionSummary
Check-Effects $before
Assert-Target 0
Pass 'Palette opened the named multi-host snippet without executing it or selecting another alias'

Choose-Navigation '返回终端页' 'nav-terminal'
Ensure-Sidebar
Select-Host stage-worker
Invoke-Ui OpenHost
Wait-Until { (Label Bytes) -eq '已收到远端输出' -and (Label TitleLabel) -eq 'stage-worker' } 'Control terminal did not connect' 30
$session = Assert-Target 1
Choose-Navigation 'health 快照' 'nav-health-snapshot'
Wait-Until { Visible HealthSnapshotRefresh } 'Direct snapshot navigation failed'
Close-Tool HealthSnapshotRefresh
Check ((Assert-Target 1) -ceq $session) 'Reviewing service health replaced the terminal or opened another SSH channel'
Check-Effects $before
Write-Json 'b7-cross.json' @{ selected='stage-worker'; session=$session; initialLogins=@(0,0)
    leftLogins=(Get-LoginCount $left); rightLogins=(Get-LoginCount $right); environmentFile=(Test-Path -LiteralPath $envFile) }
Pass 'Opening the snapshot again preserves the active PTY and the single explicit login'
