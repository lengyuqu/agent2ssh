# Loaded by test-view.ps1 in a real WinUI window using test-pty.ps1's fixture.

function Select-TerminalTab([string]$id) {
    Invoke-Button TerminalTab
    Wait-Review { $null -ne (Get-Control $id) } "Missing terminal tab $id"
    $tab = Get-Control $id
    $tab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui
}

function Request-TabClose([string]$id) {
    $tab = Get-Control $id
    if (!$tab) { throw "Missing terminal tab $id" }
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    $close = $tab.FindFirst([System.Windows.Automation.TreeScope]::Descendants,$condition)
    if (!$close) { throw "Missing close button for $id" }
    $close.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui
}

function Read-ShellPid([string]$file) {
    $probe = Fixture-Request 'exec' @{host='w3-one';command="cat $file"}
    if ($probe.exit_code -ne 0 -or $probe.stdout.Trim() -notmatch '^\d+$') {
        throw "No shell PID marker for $file"
    }
    $probe.stdout.Trim()
}

function Test-TerminalTabs {
    Assert-Fixture
    Open-FixtureHost 0
    $first = Read-PtyId 'w3-one'
    Invoke-Button TerminalTab
    Send-PtyLine 'export W7_SLOT=first; echo $$ > w7-pid-first'
    $firstShell = Read-ShellPid 'w7-pid-first'
    $position = Get-Label CanvasInfo
    Set-PtyText 'echo "$W7_SLOT"'
    Wait-Review { (Get-Label CanvasInfo) -ne $position } 'First shell did not echo the partial line'

    Select-FixtureHost 0
    Invoke-Button OpenHostNewTab
    $second = Read-PtyId 'w3-one'
    if ($first -eq $second) { throw 'New tab reused the first PTY ID' }
    Invoke-Button TerminalTab
    Send-PtyLine 'export W7_SLOT=second; echo "$W7_SLOT" > w7-state-second; echo $$ > w7-pid-second'
    Assert-RemoteMarker 'w7-state-second' 'second' 'w3-one'
    $secondShell = Read-ShellPid 'w7-pid-second'
    if ($firstShell -eq $secondShell) { throw 'Same-host tabs shared a shell' }
    Open-FixtureHost 0
    if ((Read-PtyId 'w3-one') -ne $second -or (Get-Control TerminalSessionTab3)) {
        throw 'Ordinary host selection did not reuse the most recent live tab'
    }
    if (!(Preview-Pty $first 'w3-one').authorized -or !(Preview-Pty $second 'w3-one').authorized) {
        throw 'Same-host terminals did not stay registered together'
    }
    Write-Host 'PASS same-host tabs have independent SSH shells and ordinary opening returns to the latest tab'

    Open-FixtureHost 1
    $third = Read-PtyId 'w3-two'
    Invoke-Button TerminalTab
    Invoke-Button Larger
    if ((Get-Label CanvasInfo) -notmatch '(\d+) × (\d+)') { throw 'No viewport size after zoom' }
    $expectedSize = $Matches[2] + ' ' + $Matches[1]
    Open-FixtureHost 0
    if ((Read-PtyId 'w3-one') -ne $second) { throw 'Host selection after zoom did not return to the second tab' }
    Invoke-Button TerminalTab
    Send-PtyLine 'stty size > w7-resized'
    Assert-RemoteMarker 'w7-resized' $expectedSize 'w3-one'
    Select-TerminalTab TerminalSessionTab1
    Send-PtyLine ' > w7-state-first'
    Assert-RemoteMarker 'w7-state-first' 'first' 'w3-one'
    Send-PtyLine 'sleep 1; seq 1 310000; echo w7-stream-done > w7-stream'
    Select-TerminalTab TerminalSessionTab2
    Send-PtyLine 'echo "$W7_SLOT" > w7-while-running'
    Assert-RemoteMarker 'w7-while-running' 'second' 'w3-one'
    Assert-RemoteMarker 'w7-stream' 'w7-stream-done' 'w3-one'
    Wait-Review { (Get-Label TerminalSessionTab1) -like '*•*' } 'Background output did not mark its tab unread'
    Select-TerminalTab TerminalSessionTab1
    if ((Read-PtyId 'w3-one') -ne $first -or (Get-Label SessionInfo) -notmatch '接收  ([\d,]+) B' -or
        [long]($Matches[1].Replace(',','')) -le 2300000) {
        throw 'The original PTY lost its background output or identity'
    }
    Invoke-Button TerminalTab
    Wait-Review { (Get-Label TerminalSessionTab1) -notlike '*•*' } 'Unread marker did not clear on selection'
    Write-Host 'PASS switching preserves partial input, shell state, PTY identity and more than 2 MiB of background output'

    Select-TerminalTab TerminalSessionTab2
    Request-TabClose TerminalSessionTab1
    Invoke-Button CloseButton
    if (!(Preview-Pty $first 'w3-one').authorized) { throw 'Cancel closed a background terminal' }
    Request-TabClose TerminalSessionTab1
    Invoke-Button PrimaryButton
    Wait-Review { (Preview-Pty $first 'w3-one').error -eq 'terminal is not connected' } 'Closed first terminal still registered'
    if ((Read-PtyId 'w3-one') -ne $second -or !(Preview-Pty $third 'w3-two').authorized) {
        throw 'Closing the background tab affected a surviving terminal'
    }
    Invoke-Button TerminalTab
    Send-PtyLine 'echo "$$:$W7_SLOT" > w7-after-close'
    Assert-RemoteMarker 'w7-after-close' ($secondShell + ':second') 'w3-one'
    Send-Keys '^+w'
    Invoke-Button PrimaryButton
    Wait-Review { (Preview-Pty $second 'w3-one').error -eq 'terminal is not connected' } 'Closed second terminal still registered'
    if ((Read-PtyId 'w3-two') -ne $third) { throw 'Closing the current tab failed to activate the surviving tab' }
    Invoke-Button TerminalTab
    Send-PtyLine 'echo w7-third > w7-third'
    Assert-RemoteMarker 'w7-third' 'w7-third' 'w3-two'
    Send-Keys '^+t'
    $fourth = Read-PtyId 'w3-two'
    if ($fourth -eq $third -or !(Preview-Pty $third 'w3-two').authorized) {
        throw 'Ctrl+Shift+T did not open an independent session for the current host'
    }
    Invoke-Button TerminalTab
    Send-Keys '^+{TAB}'
    if ((Read-PtyId 'w3-two') -ne $third) { throw 'Ctrl+Shift+Tab did not select the previous tab' }
    Invoke-Button TerminalTab
    Send-Keys '^{TAB}'
    if ((Read-PtyId 'w3-two') -ne $fourth) { throw 'Ctrl+Tab did not select the next tab' }
    Select-TerminalTab TerminalOfflineTab
    [void]$app.CloseMainWindow()
    Wait-Ui 350
    Invoke-Button PrimaryButton
    if (!$app.WaitForExit(6000) -or $app.ExitCode) { throw 'Window did not wait for its background terminal to close' }
    Wait-Review { (Preview-Pty $third 'w3-two').error -eq 'terminal is not connected' } 'Background PTY survived window close'
    Wait-Review { (Preview-Pty $fourth 'w3-two').error -eq 'terminal is not connected' } 'Second background PTY survived window close'
    Write-Host 'PASS cancel, close background, close current, survivor input, shortcuts and complete window shutdown'
}
