# The parent -Management fixture supplies the isolated daemon and the live window.
function Read-WuxHostField([string]$id) {
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
}

function Assert-WuxFieldError([string]$id, [string]$expected) {
    Wait-Review {
        $field = Get-Control $id
        $errorLabel = Get-Control "${id}Error"
        $field -and $errorLabel -and !$errorLabel.Current.IsOffscreen -and
            $errorLabel.Current.BoundingRectangle.Height -gt 0 -and $field.Current.HasKeyboardFocus -and
            $field.Current.HelpText -like "*$expected*" -and $errorLabel.Current.Name -like "*$expected*"
    } "Visible and focused validation for $id"
}

function Wux-Visible([string]$id) {
    $control = Get-Control $id
    $control -and !$control.Current.IsOffscreen -and $control.Current.BoundingRectangle.Height -gt 0
}

function Wux-HostAliasLabel([string]$alias) {
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'SidebarHostAlias')
    $row = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -like "$alias *" } | Select-Object -First 1
    if ($row) { $row.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition) }
}

function Open-WuxHostExpander([string]$id) {
    Wait-Control $id
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
}

function Open-ManagementNewHost {
    if (Wux-Visible WorkspaceAddHost) { Invoke-Button WorkspaceAddHost }
    else {
        Show-FixtureHosts
        Invoke-Button HostCreate
        Invoke-Button HostCreateItem
    }
}

function Test-WuxNewHostForm {
    Wait-Review {
        (Wux-Visible WorkspaceAddHost) -and (Wux-Visible WorkspaceImport) -and
            (Get-Control WorkspaceAddHost).Current.IsEnabled
    } 'First-use add and import controls are ready' 35
    try {
        Wait-Review { (Get-Control WorkspaceAddHost).Current.HasKeyboardFocus } 'First-use keyboard focus'
    } catch {
        $focused = [System.Windows.Automation.AutomationElement]::FocusedElement
        $id = if ($focused.Current.ProcessId -eq $app.Id) { $focused.Current.AutomationId } else { 'outside test window' }
        throw "First-use focus expected WorkspaceAddHost, actual $id"
    }
    Assert-View (!(Wux-Visible Input) -and !(Wux-Visible HostCreate) -and !(Wux-Visible PreviewStatus)) 'First-use has one welcome surface'
    Open-TestOfflineDemo
    Assert-View ((Wux-Visible OfflineDemoLabel) -and !(Wux-Visible WorkspaceAddHost)) 'Explicit demo shows a persistent offline label'
    Invoke-Button CloseOfflineDemo
    Wait-Review {
        (Get-Control WorkspaceAddHost).Current.HasKeyboardFocus -and !(Wux-Visible OfflineDemoLabel)
    } 'Leaving demo restores first use'
    Invoke-Button WorkspaceAddHost
    Wait-Control HostAliasInput
    Send-Keys '{ESC}'
    Wait-Review { $null -eq (Get-Control HostAliasInput) } 'An untouched host form did not close'

    Invoke-Button WorkspaceAddHost
    Field HostAliasInput 'wux-unsaved'
    Invoke-Button PrimaryButton
    Assert-WuxFieldError HostAddressInput '请输入主机地址'
    Field HostAddressInput '127.0.0.1'
    foreach ($invalid in @('0', '65536', 'abc')) {
        Field HostPortInput $invalid
        Invoke-Button PrimaryButton
        Assert-WuxFieldError HostPortInput '1 到 65535'
        Assert-View ((Read-WuxHostField HostPortInput) -eq $invalid) "WUX-06 retained invalid port $invalid"
    }

    Field HostPortInput '22'
    Assert-View (Wux-Visible HostKeyPathInputBrowse) 'Browse is visible before typing a key path'
    $browseBefore = (Get-Control HostKeyPathInputBrowse).Current.BoundingRectangle
    $separator = [IO.Path]::DirectorySeparatorChar
    $longPath = 'C:' + $separator + (('large-directory-name' + $separator) * 20) + 'fixture-key'
    Field HostKeyPathInput $longPath
    $browseAfter = (Get-Control HostKeyPathInputBrowse).Current.BoundingRectangle
    Assert-View ((Read-WuxHostField HostKeyPathInput) -eq $longPath) 'Long key path is retained in a single field'
    Assert-View ((Wux-Visible HostKeyPathInputBrowse) -and [Math]::Abs($browseBefore.Right - $browseAfter.Right) -lt 2) 'Long key path leaves Browse visible in the same column'
    $health = Read-ManagementFixture 'health'
    if ($health.capabilities -contains 'hosts.privilege.v1') {
        Assert-View ((Get-Control HostSuPassword).Current.IsPassword) 'Separate su credential editor is masked'
        if ($health.privilege_methods -contains 'su') {
            Assert-View ((Get-Label HostSuPasswordHint) -like '*托管 su*root*') 'Su hint matches the daemon'
        }
    } else {
        Assert-View ($null -eq (Get-Control HostSuPassword)) 'Legacy service does not show a su credential field'
    }
    Field HostAliasInput '.'
    Invoke-Button PrimaryButton
    Wait-Review {
        $errorLabel = Get-Control ManagementDialogMessage
        $errorLabel -and !$errorLabel.Current.IsOffscreen -and $errorLabel.Current.HelpText -like '*host alias*'
    } 'The service rejection did not remain visible in the dialog'
    Field HostAliasInput 'wux-unsaved'
    Send-Keys '{ESC}'
    Wait-Review { (Get-Control ManagementDialogKeepEditing).Current.HasKeyboardFocus } 'Continuing to edit is the default'
    Invoke-Button ManagementDialogKeepEditing
    Assert-View ((Read-WuxHostField HostAliasInput) -eq 'wux-unsaved') 'WUX-07 escape retained the form'
    Invoke-Button CloseButton
    Invoke-Button ManagementDialogDiscardDraft
    Wait-Review { $null -eq (Get-Control HostAliasInput) } 'Explicit discard did not close the form'
    Assert-View (!(@(Read-ManagementFixture 'hosts') | Where-Object name -eq 'wux-unsaved')) 'No discarded host saved'

    Invoke-Button WorkspaceAddHost
    Wait-Control HostAliasInput
    Assert-View ((Read-WuxHostField HostAliasInput) -eq '') 'WUX-07 discarded values are absent from a new form'
    Invoke-Button CloseButton
    Wait-Review { $null -eq (Get-Control HostAliasInput) } 'A second untouched host form did not close'
}

function Test-WuxEditHostForm([string]$alias) {
    Show-FixtureHosts
    Select-Row HostList "$alias *"
    Wait-Review {
        $label = Wux-HostAliasLabel $alias
        $label -and !$label.Current.IsOffscreen -and $label.Current.Name -eq $alias
    } 'A short host alias fits without being shortened'
    Invoke-HostAction HostEdit
    Wait-Control HostUserInput
    $original = Read-WuxHostField HostUserInput
    Field HostUserInput 'wux-unsaved-user'
    [void]$app.CloseMainWindow()
    Wait-Control ManagementDialogKeepEditing
    Invoke-Button ManagementDialogKeepEditing
    Assert-View ((Read-WuxHostField HostUserInput) -eq 'wux-unsaved-user') 'WUX-07 main window close retained the edit'
    Field HostUserInput $original
    Invoke-Button CloseButton
    Wait-Review { $null -eq (Get-Control HostUserInput) } 'Restoring the initial value did not return the form to clean'
    Assert-View ((@(Read-ManagementFixture 'hosts') | Where-Object name -eq $alias).user -eq $original) 'Stored host was preserved'
}


function Test-WuxPasswordHost([int]$port, [string]$key) {
    Invoke-Button TerminalTab
    Wait-Control TerminalOfflineTab
    $tab = Get-Control TerminalOfflineTab
    $tab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { Wux-Visible WorkspaceBrowseHosts } 'Return to workspace'
    Open-ManagementNewHost
    Field HostAddressInput '127.0.0.1'
    Field HostUserInput 'fixture-password'
    Field HostPortInput "$port"
    Field HostAliasInput 'wux-password'
    Field HostKeyPathInput $key
    Wait-Control HostPassword
    Assert-View ((Get-Control HostPassword).Current.IsPassword) 'Login password editor is masked'
    Password HostPassword 'fixture-saved-pass'
    Management-Submit 'Save the combined key and password profile'
    Assert-View ((@(Read-ManagementFixture 'hosts') | Where-Object name -eq 'wux-password').key_path -eq $key) 'Create retained the key alongside the login password'
    Wait-Review { (Get-Label WorkspaceHostAlias) -eq 'wux-password' } 'Saved password profile selected'
    Assert-View (!(Wux-Visible Input)) 'Saving a password profile did not focus terminal input'
    Invoke-Button WorkspaceConnectHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'Saved SSH password opened a real authenticated PTY'
    $null = Read-PtyId 'wux-password'
    Invoke-Button TerminalTab
    Invoke-Button Disconnect
    Invoke-Button PrimaryButton
    Wait-Review { (Get-Label Bytes) -like '已关闭*' } 'Password terminal did not disconnect'
    Show-FixtureHosts
    Select-Row HostList 'wux-password *'
    Invoke-HostAction HostEdit
    Assert-View ((Read-WuxHostField HostKeyPathInput) -eq $key) 'Edit opens with the saved key intact'
    Select-Index HostPasswordAction 1
    Wait-Control HostPassword
    Assert-View ((Get-Control HostPassword).Current.IsPassword) 'Edit replacement is masked'
    Password HostPassword 'fixture-saved-pass'
    Select-Index HostPasswordAction 0
    Select-Index HostPasswordAction 1
    Management-Submit 'Save the retained password draft after switching keep and replace'
    Assert-View ((@(Read-ManagementFixture 'hosts') | Where-Object name -eq 'wux-password').key_path -eq $key) 'Edit did not remove the private key'
    Write-Host 'PASS create with a key and login password, authenticated PTY, and edit draft preservation'
}

function Test-WuxLongHostAliases([int]$port, [string]$user) {
    $prefix = 'production-europe-central-cluster-db-'
    $suffixes = @('primary-01', 'replica-02')
    foreach ($suffix in $suffixes) {
        Add-ManagementHost "$prefix$suffix" $port $user ''
    }
    Show-FixtureHosts
    Field Search $prefix
    foreach ($suffix in $suffixes) {
        $alias = "$prefix$suffix"
        Select-Row HostList "$alias *"
        Wait-Review {
            (Get-Label HostSelectionAlias) -eq $alias -and
                (Get-Label HostSelectionAddress) -eq ('{0}@127.0.0.1:{1}' -f $user, $port)
        } "Full alias and address for $alias"
        $label = Wux-HostAliasLabel $alias
        Assert-View ($label.Current.Name -like "*$suffix" -and !$label.Current.IsOffscreen) "Visible differing alias suffix $suffix"
    }
    Field Search ''
    Write-Host 'PASS distinct visible alias suffixes and full keyboard/UIA selection details at the same address'
}
