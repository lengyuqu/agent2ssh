# Navigation and connection checks shared by the isolated two-sshd UI suites.
function Choose-Navigation([string]$query, [string]$route) {
    Keys '^+p'
    # Visible checks popups too. During a flyout transition, that does not
    # guarantee a second lookup in the main window will find the same element.
    # Wait for the editable main-window peer and use that very instance.
    Wait-Until {
        $field = Ui PaletteInput
        $edit = $null
        if (!$field -or $field.Current.IsOffscreen -or !$field.Current.IsEnabled -or
            !$field.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$edit) -or
            $edit.Current.IsReadOnly) { return $false }
        $field.SetFocus()
        if ($edit.Current.Value -cne $query) { $edit.SetValue($query) }
        return $edit.Current.Value -ceq $query
    } "Palette input was not ready for $route"
    Wait-Until {
        $list = Ui PaletteResults
        $field = Ui PaletteInput
        if (!$list -or !$field -or $field.Current.IsOffscreen) { return $false }
        $items = $list.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        if ($items.Count -ne 1 -or $items[0].Current.AutomationId -cne "PaletteEntry-$route") { return $false }
        $field.SetFocus()
        return $field.Current.HasKeyboardFocus
    } "Navigation route not selected: $route"
    Keys '{ENTER}'
    Wait-Until { !(Visible PaletteInput) } "Palette did not dispatch $route"
}
function Set-Field([string]$id, [string]$value) {
    Wait-Until { Visible $id } "Missing input $id"
    (Ui $id -popup).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}
function Assert-Target([int]$count) {
    $logins = @(Get-LoginCount $left; Get-LoginCount $right)
    $sessions = @((Api '/sessions/usage').sessions)
    Check ($logins[0] -eq 0 -and $logins[1] -eq $count) "Unexpected SSH login counts: $logins"
    Check ($sessions.Count -eq $count) "Expected $count active sessions"
    if ($count) {
        Check ($sessions[0].host -ceq 'stage-worker' -and !$sessions[0].pending) 'Wrong session host'
        return $sessions[0].id
    }
}
