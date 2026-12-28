# Called by the -Workspace isolated two-server fixture.
function Test-WuxWorkbenchNavigation {
    Assert-Fixture
    Show-FixtureHosts
    Wait-Review { (Get-Label Service) -like '*2 台主机*' } 'Local inventory did not load'
    $geometry = $window.Current.BoundingRectangle
    try {
        Invoke-Button ManagementTab
        Move-WuxFileWindow 970 700
        Wait-Review { Wux-Visible ManagementSectionPicker } 'Missing compact management picker'
        $picker = Get-Control ManagementSectionPicker
        $picker.SetFocus()
        Send-Keys '{END}'
        Wait-Review { Wux-Visible AgentMcpCopyCommand } 'Picker did not activate Agent integration'
        Move-WuxFileWindow 1380 840
        Wait-Review { !(Wux-Visible ManagementSectionPicker) -and (Wux-Visible AgentMcpCopyCommand) } 'Wide navigation lost the current section'
        $tabs = (Get-Control ManagementTabs).FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                [System.Windows.Automation.ControlType]::TabItem))
        Assert-View ($tabs.Count -eq 10) 'Wide management navigation lost a section'
        foreach ($tab in $tabs) {
            $select = $tab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
            $select.Select()
            Wait-Review { $select.Current.IsSelected } "Cannot select $($tab.Current.Name)"
        }
        Write-Host 'PASS WUX-23 one width-appropriate management selector, all ten sections'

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
        Invoke-Button PageMenu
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
