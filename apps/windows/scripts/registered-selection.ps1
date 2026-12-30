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
    Add-Type -AssemblyName System.Windows.Forms
    $submenu.SetFocus()
    if ([Windows.Automation.AutomationElement]::FocusedElement.Current.ProcessId -ne $submenu.Current.ProcessId) {
        throw 'Registered submenu did not receive focus in the fixture.'
    }
    [System.Windows.Forms.SendKeys]::SendWait('{RIGHT}')
}

# Open the nested flyout only in the process that owns the test window.
function Expand-ReviewRegisteredMenu($mainWindow) {
    $sameProcess = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::ProcessIdProperty, $mainWindow.Current.ProcessId)
    $menuId = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::AutomationIdProperty, 'MenuRegisteredActions')
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        $windows = [Windows.Automation.AutomationElement]::RootElement.FindAll(
            [Windows.Automation.TreeScope]::Children, $sameProcess)
        foreach ($top in $windows) {
            $sub = $top.FindFirst([Windows.Automation.TreeScope]::Descendants, $menuId)
            if ($sub -and !$sub.Current.IsOffscreen) {
                Expand-RegisteredActions $sub
                return
            }
        }
        Start-Sleep -Milliseconds 80
    } while ($watch.Elapsed.TotalSeconds -lt 6)
    throw 'Registered service submenu is unavailable in the fixture.'
}
