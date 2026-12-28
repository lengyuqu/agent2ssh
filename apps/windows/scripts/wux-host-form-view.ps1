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

function Test-WuxNewHostForm {
    Show-FixtureHosts
    Invoke-Button HostCreate
    Wait-Control HostAliasInput
    Send-Keys '{ESC}'
    Wait-Review { $null -eq (Get-Control HostAliasInput) } 'An untouched host form did not close'

    Invoke-Button HostCreate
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

    Invoke-Button HostCreate
    Wait-Control HostAliasInput
    Assert-View ((Read-WuxHostField HostAliasInput) -eq '') 'WUX-07 discarded values are absent from a new form'
    Invoke-Button CloseButton
    Wait-Review { $null -eq (Get-Control HostAliasInput) } 'A second untouched host form did not close'
}

function Test-WuxEditHostForm([string]$alias) {
    Show-FixtureHosts
    Select-Row HostList "$alias *"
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
