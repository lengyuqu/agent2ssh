# WinUI disables and repopulates the service picker while binding. A selection can
# invalidate the original item peer before Select/Collapse returns. Read the exact
# selection back from the live picker instead of repeating the operation.
function Select-RegisteredRow($box, $item, $expand, [string]$name, [switch]$Contains, [switch]$Prefix) {
    $errorRecord = $null
    try { $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select() }
    catch { $errorRecord = $_ }
    $null = Await {
        $rows = $box.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        if ($rows.Count -ne 1) { return $false }
        $actual = $rows[0].Current.Name
        $actual -ceq $name -or ($Contains -and $actual.Contains($name)) -or ($Prefix -and $actual.StartsWith($name))
    } "The original choice was not selected: $name $errorRecord"
    if ($expand -and $box.Current.IsEnabled -and $expand.Current.ExpandCollapseState -eq 'Expanded') {
        try { $expand.Collapse() }
        catch { if ($box.Current.IsEnabled -and $expand.Current.ExpandCollapseState -eq 'Expanded') { throw } }
    }
}

# A WinUI MenuFlyoutSubItem exposes ExpandCollapse when its peer is available.
# Keyboard Right opens the submenu on WinUI builds that omit that pattern.
function Expand-RegisteredActions($submenu) {
    $pattern = $null
    if ($submenu.TryGetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$pattern)) {
        $pattern.Expand()
        return
    }
    $submenu.SetFocus()
    [System.Windows.Forms.SendKeys]::SendWait('{RIGHT}')
}
