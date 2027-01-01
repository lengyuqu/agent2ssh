# Called by the -Workspace isolated two-server fixture.
function Test-WuxWorkbenchNavigation {
    Assert-Fixture
    Show-FixtureHosts
    Wait-Review { (Get-Label Service) -like '*2 台主机*' } 'Local inventory did not load'
    $geometry = $window.Current.BoundingRectangle
    try {
        Move-WuxFileWindow 970 700
        Invoke-Button SettingsTab
        Wait-Review { Wux-Visible SettingsSearch } 'Settings did not open'
        Test-SettingsNavigation
        Invoke-Button SettingsClose
        Wait-Review { !(Get-Control SettingsSearch) } 'Settings did not close'
        Move-WuxFileWindow 1380 840

        Invoke-Button AuditTab
        Wait-Review { Wux-Visible AuditHost } 'Audit rail destination unavailable'
        Set-FileField AuditHost 'w3-one'
        Invoke-Button TerminalTab
        Invoke-Button ActivityTab
        Wait-Review { (Wux-Visible AuditHost) -and (FilePathValue AuditHost) -ceq 'w3-one' } 'Activity did not resume the filtered audit'
        $jobs = Get-Control JobsPane
        $jobs.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Wait-Review { Wux-Visible TaskBatchId } 'Jobs pane unavailable'
        Set-FileField TaskBatchId 'wux-navigation-draft'
        Invoke-Button TerminalTab
        Invoke-Button ActivityTab
        Wait-Review { (Wux-Visible TaskBatchId) -and (FilePathValue TaskBatchId) -ceq 'wux-navigation-draft' } 'Activity did not resume the jobs pane'
        Invoke-Button TopMenuNav
        Invoke-Button MenuActivityEvents
        Wait-Review { Wux-Visible ActivityFilter } 'Explicit navigation did not open Events'
        Write-Host 'PASS WUX-24 audit filter, jobs query, explicit event destination'

        Invoke-Button CredentialsTab
        Wait-Review { Wux-Visible VaultStatus } 'Credentials rail destination unavailable'
        Invoke-Button SettingsTab
        Wait-Review { Wux-Visible SettingsClose } 'Rail settings did not open'
        Invoke-Button SettingsClose
        Invoke-Button TerminalTab
        Assert-View ((Get-Label IndependentFilesTab) -eq '独立文件管理') 'Missing independent files rail entry'
        Assert-View (Wux-Visible LayoutButton) 'Missing layout recovery entry'
        Write-Host 'PASS WUX-25 rail, settings and title menu'
    } finally {
        [void][WindowProbe]::MoveWindow($hw,[int]$geometry.Left,[int]$geometry.Top,[int]$geometry.Width,[int]$geometry.Height,$true)
        Wait-Ui 350
    }
}
# Real WinUI checks in test-pty.ps1 -Container -Workspace. Only the fixture CodeBuddy directory may receive writes.
function Test-SettingsNavigation {
    Assert-Fixture
    function Search-Setting([string]$query, [string]$control) {
        $inputBox = Get-Control SettingsSearch
        $inputBox.SetFocus()
        Set-FileField SettingsSearch $query
        Wait-Review { Wux-Visible SettingsSearchResults } "No results for $query"
        Check-Foreground
        Send-Keys '{ENTER}'
        Wait-Review { (Get-Control $control) -and (FilePathValue SettingsSearch) -eq '' } "Cannot navigate to $query ($control)"
    }
    function Capture-Settings([string]$name) {
        if (!$env:AGENT2SSH_TEST_SETTINGS_SCREENSHOTS) { return }
        $previous = $env:AGENT2SSH_TEST_WORKSPACE_SCREENSHOT
        try {
            $env:AGENT2SSH_TEST_WORKSPACE_SCREENSHOT = Join-Path $env:AGENT2SSH_TEST_SETTINGS_SCREENSHOTS "$name.png"
            Wait-Ui 400
            Save-WorkspacePreview
        } finally { $env:AGENT2SSH_TEST_WORKSPACE_SCREENSHOT = $previous }
    }
    Assert-View (!(Get-Control ManagementTab)) 'Old management tab is still present'
    $pages = [ordered]@{
        lifecycle='SettingsMinimizeOnClose'; appearance='SettingsTerminalFontSize'; terminal='HighlightAdd'; notifications='WebhookUrl'
        connection='AlgoKex'; security='RedactAdd'; review='SettingsApprovalMode'; keys='KeyGenerate'; groups='GroupCreate'
        proxies='ProxyCreate'; trust='TrustImport'; snippets='SnippetSearch'; integrations='AgentMcpSearch'; configSync='SettingsWebDavTab'
        recordings='RecordingToggle'; netcatty='SettingsImportNetcatty'; diagnostics='DiagnosticsRefresh'
        maintenance='SettingsMaintenanceOpenProfile'; about='HelpVersion'
    }
    foreach ($entry in $pages.GetEnumerator()) {
        $nav = "SettingsNav_$($entry.Key)"
        Wait-Review { Get-Control $nav } "Missing settings item $nav"
        $row = Get-Control $nav
        $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Wait-Review { Get-Control $entry.Value } "Page $nav missing $($entry.Value)"
        if ($entry.Key -eq 'appearance') { Capture-Settings appearance }
        if ($entry.Key -eq 'maintenance') {
            Invoke-Button SettingsMaintenanceListSnapshots
            Wait-Review { (Get-Label SettingsMaintenanceSnapshotStatus) -match '没有记录到|快照 [0-9]' } 'Snapshot preview unavailable'
        }
    }
    Write-Host 'PASS all 19 settings pages and read-only maintenance preview'
    Search-Setting 'MCP' AgentMcpSearch
    Wait-Review { (Get-Control AgentMcpRefresh).Current.IsEnabled } 'MCP did not load'
    Capture-Settings mcp
    Assert-View (Wux-Visible AgentMcpInstall) 'MCP action is below the initial 970x700 viewport'
    Set-FileField AgentMcpSearch 'no-matching-client-xyz'
    Wait-Review { Wux-Visible AgentMcpEmpty } 'MCP empty state missing'
    Set-FileField AgentMcpSearch 'Codex'
    Wait-Review { Wux-Visible AgentMcpList } 'Could not find Codex'
    Move-WuxFileWindow 760 530
    Wait-Review { (Wux-Visible AgentMcpSearch) -and (FilePathValue AgentMcpSearch) -eq 'Codex' } 'Resize lost client search'
    Capture-Settings narrow
    Move-WuxFileWindow 1270 880
    Search-Setting 'Skills' AgentSkillList
    Capture-Settings skills
    Search-Setting 'CLI' AgentCliState
    Search-Setting 'Agent 集成' AgentMcpSearch
    Assert-View ((FilePathValue AgentMcpSearch) -eq 'Codex') 'Lost MCP search'
    Set-FileField AgentMcpSearch ''
    Test-IsolatedAgentSettings
    Write-Host 'PASS MCP, client filter, resize, Skills, CLI and Agent navigation'
    $draft = 'https://settings-draft.example.invalid/test'
    Search-Setting 'webdav' WebDavV2Url
    Wait-Review { (Get-Control WebDavV2Refresh).Current.IsEnabled } 'WebDAV not ready'
    Set-FileField WebDavV2Url $draft
    Search-Setting 'Webhook' WebhookUrl
    Wait-Review { (Get-Control WebhookRefresh).Current.IsEnabled } 'Webhook not ready'
    Set-FileField WebhookUrl $draft
    Search-Setting 'SSH 算法' AlgoKex
    Wait-Review { (Get-Control AlgoRefresh).Current.IsEnabled } 'Algorithms not ready'
    Set-FileField AlgoKex 'draft-only'
    Search-Setting '脱敏' RedactAdd
    Search-Setting 'WebDAV' WebDavV2Url
    Assert-View ((FilePathValue WebDavV2Url) -eq $draft) 'Lost WebDAV draft'
    Search-Setting '通知' WebhookUrl
    Assert-View ((FilePathValue WebhookUrl) -eq $draft) 'Lost Webhook draft'
    Search-Setting '连接' AlgoKex
    Assert-View ((FilePathValue AlgoKex) -eq 'draft-only') 'Lost algorithm draft'
    (Get-Control SettingsSearch).SetFocus()
    Set-FileField SettingsSearch 'does-not-exist-xyz'
    Wait-Review { Wux-Visible SettingsSearchEmpty } 'Settings empty state missing'
    Check-Foreground
    Send-Keys '{ESC}'
    Wait-Review { (Wux-Visible SettingsSearch) -and (FilePathValue SettingsSearch) -eq '' } 'Esc did not clear search'
    Write-Host 'PASS WebDAV, webhook and SSH drafts, search empty state and Escape'
}

# Only CodeBuddy resolves both locations through CODEBUDDY_CONFIG_DIR. Verify the actual
# target reported in the UI and the daemon before submitting any confirmation.
function Test-IsolatedAgentSettings {
    Assert-Fixture
    $isolated = [IO.Path]::GetFullPath((Join-Path $env:AGENT2SSH_CONFIG_DIR 'codebuddy'))
    if ($isolated -ne $env:CODEBUDDY_CONFIG_DIR -or !(Test-Path -LiteralPath $isolated -PathType Container)) {
        throw 'Missing isolated CodeBuddy path'
    }
    $path = Join-Path $isolated '.mcp.json'
    $skillFile = Join-Path $isolated 'skills/agent2ssh/SKILL.md'
    if ((Test-Path -LiteralPath $path) -or (Test-Path -LiteralPath $skillFile)) { throw 'Expected a fresh fixture' }
    function Read-CodeBuddy {
        $token = (Get-Content -Raw -LiteralPath "$env:AGENT2SSH_CONFIG_DIR/daemon.token").Trim()
        $clients = Invoke-RestMethod "http://$env:AGENT2SSH_DAEMON_ADDR/integrations/mcp" -NoProxy -TimeoutSec 5 -Headers @{Authorization="Bearer $token"}
        $target = $clients | Where-Object id -eq 'codebuddy'
        if (!$target -or [IO.Path]::GetFullPath($target.config_path) -ne $path) { throw 'Unexpected CodeBuddy destination' }
        $target
    }
    function Select-CodeBuddyRow([string]$id) {
        Wait-Review {
            $list = Get-Control $id
            if (!$list) { return $false }
            foreach ($item in $list.FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition)) {
                if ($item.Current.Name -like 'CodeBuddy*') {
                    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
                    return $true
                }
            }
        } "Missing CodeBuddy in $id"
    }
    function Confirm-FixtureAction([string]$action,[string]$expected,[switch]$cancel) {
        [void](Read-CodeBuddy)
        Invoke-Button $action
        Wait-Review { Get-Control ManagementDialogBody } "Missing confirmation for $action"
        $body = (Get-Control ManagementDialogBody).Current.HelpText
        if (!$body.Contains($expected,[StringComparison]::OrdinalIgnoreCase)) {
            Invoke-Button CloseButton
            throw "Unexpected target in $action confirmation"
        }
        if ($cancel) { Invoke-Button CloseButton } else { Invoke-Button PrimaryButton }
        Wait-Review { !(Get-Control ManagementDialogBody) } "Confirmation remained open for $action"
    }
    Assert-View (!(Read-CodeBuddy).configured) 'Unexpected initial MCP state'
    Set-FileField AgentMcpSearch 'CodeBuddy'
    Select-CodeBuddyRow AgentMcpList
    Confirm-FixtureAction AgentMcpInstall $path -cancel
    Assert-View (!(Test-Path -LiteralPath $path)) 'Cancel wrote a client file'
    Confirm-FixtureAction AgentMcpInstall $path
    Assert-View ((Test-Path -LiteralPath $path) -and (Read-CodeBuddy).configured) 'MCP configuration was not applied'
    Confirm-FixtureAction AgentMcpRemove $path
    Assert-View (!(Read-CodeBuddy).configured) 'MCP removal did not persist'
    Set-FileField AgentMcpSearch ''
    Search-Setting 'Skills' AgentSkillList
    Select-CodeBuddyRow AgentSkillList
    Confirm-FixtureAction AgentSkillInstall 'CodeBuddy'
    Assert-View (Test-Path -LiteralPath $skillFile) 'Skill not installed in fixture'
    Confirm-FixtureAction AgentSkillRemove $isolated
    Assert-View (!(Test-Path -LiteralPath $skillFile)) 'Skill uninstall did not remove the fixture file'
    Write-Host 'PASS CodeBuddy MCP cancel, configure and remove plus Skill install and uninstall in isolated profile'
}
