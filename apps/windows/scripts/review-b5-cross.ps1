#requires -Version 7.3
# Called by review-b4-hosts.ps1 -B5Cross inside the isolated two-sshd fixture.
# Exercise the real command palette, overview, topology, host filters and terminal attachment.
if (!$B5Cross -or !$app -or !$window -or !$left -or !$right) {
    throw 'Use review-b4-hosts.ps1 -Package <directory> -B5Cross'
}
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
function Get-TopologyHandle {
    $topologies = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)) |
        Where-Object { $_.Current.Name -like '*连接拓扑*' })
    Check ($topologies.Count -eq 1) 'Expected one topology window'
    return $topologies[0].Current.NativeWindowHandle
}

Set-Value Search 'prod-console'
Expect-Matches 1
Choose-Navigation 'overview 概览' 'nav-overview'
Wait-Until { (Visible OverviewTopology) -and (Label OverviewHostsValue) -match '9' } 'Missing full inventory overview'
Invoke-Ui OverviewTopology
Wait-Until { Visible TopologySearch } 'Overview did not open a usable topology search field'
$topologyHandle = Get-TopologyHandle
Set-Field TopologySearch 'stage-worker'
$nodeRowCondition = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
function Find-StageRow {
    (Ui TopologyNodes -popup).FindAll([System.Windows.Automation.TreeScope]::Descendants, $nodeRowCondition) |
        Where-Object { $_.Current.Name -like '*stage-worker*' } | Select-Object -First 1
}
Wait-Until { Find-StageRow } 'Topology search did not find stage-worker'
(Find-StageRow).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
Invoke-Ui TopologyLocateHost
Wait-Until { (Visible Search) -and (Selected-Alias 'stage-worker') } 'Topology did not reveal hidden alias'
Check ((Get-Value Search) -eq 'prod-console') 'Navigation overwrote the sidebar search'
Assert-Target 0
Check (@(Api '/audit?limit=100' | Where-Object { $_.action -in 'exec','terminal_send' }).Count -eq 0) 'Reading overview or locating a host executed a command'
Pass 'Palette and overview show full inventory; topology reveals a filtered-out alias with zero SSH logins'

# Give the two destinations distinct files so a wrong attachment cannot match by name.
foreach ($side in @($left, $right)) {
    $name = if ($side.Container -eq $right.Container) { 'selected' } else { 'other' }
    & $docker exec -u fixture $side.Container touch "/tmp/b5-$runId-$name 中文.txt"
    Check ($LASTEXITCODE -eq 0) 'Could not seed isolated remote file'
}
Invoke-Ui OpenHost
Wait-Until { (Label Bytes) -eq '已收到远端输出' -and (Label TitleLabel) -eq 'stage-worker' } 'Selected terminal did not connect' 30
$id = Assert-Target 1
Check (![string]::IsNullOrWhiteSpace($id)) 'No terminal identity'
if (!(Visible FileRemotePath)) { Invoke-Ui FilesToggle }
Wait-Until { (Visible FileRemotePath) -and (Ui FileRemotePath).Current.IsEnabled } 'No remote file panel'
Set-Field FileRemotePath '/tmp'
Invoke-Ui FileRemoteGo
Wait-Until { (Ui FileRemoteList).Current.IsEnabled -and (Get-Value FileRemotePath) -eq '/tmp' } 'Could not enter /tmp'
Invoke-Ui FileAdvancedMenu
Invoke-Ui FileAdvancedSearch
Set-Field FileAdvancedGlob "b5-$runId-*.txt"
Invoke-Ui FileAdvancedSearchRun
Wait-Until { (Label FileAdvancedResult-0) -ceq "/tmp/b5-$runId-selected 中文.txt" } 'Missing file on selected host'
Check (!(Visible FileAdvancedResult-1)) 'Search combined results from two different hosts'
Invoke-Ui FileAdvancedClose
Wait-Until { !(Visible FileAdvancedClose) -and (Visible FileAdvancedMenu) } 'Advanced overlay did not close'
Check ((Assert-Target 1) -ceq $id) 'Advanced SFTP opened another SSH login or switched the original PTY'
Pass 'Explicit target opened once; advanced SFTP searched Unicode paths on its existing PTY'

Choose-Navigation '拓扑 graph' 'nav-topology'
Wait-Until { Visible TopologySearch } 'Palette did not dispatch the topology route'
Check ((Get-TopologyHandle) -eq $topologyHandle) 'Palette did not reuse the overview topology window'
Check ((Assert-Target 1) -ceq $id) 'Returning to topology replaced the active PTY'
Write-Json 'b5-cross.json' @{ host = 'stage-worker'; session = $id; leftLogins = (Get-LoginCount $left); rightLogins = (Get-LoginCount $right) }
Pass 'Palette topology route preserves a single window and the same SSH session'
