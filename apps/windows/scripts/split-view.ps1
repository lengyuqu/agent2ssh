# One WinUI tab with two independent shells on A and a nested shell on B.
. "$PSScriptRoot/wux-terminal-headers.ps1"

function Pane-Rectangle([int]$number) {
    $id = "TerminalPaneView$number"
    try {
        Wait-Review { $null -ne (Get-Control $id) -and (Get-Control $id).Current.BoundingRectangle.Width -gt 0 } "No terminal canvas for pane $number"
    } catch {
        $window.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object {
                $node = $_.Current
                if ($node.AutomationId -like '*Pane*' -or $node.ControlType -eq [System.Windows.Automation.ControlType]::Text) {
                    Write-Host "$($node.AutomationId) $($node.Name) $($node.BoundingRectangle)"
                }
            }
        throw
    }
    (Get-Control $id).Current.BoundingRectangle
}

function Click-PaneBody([int]$number) {
    $rect = Pane-Rectangle $number
    Activate-TestWindow
    Check-Foreground
    [void][WindowProbe]::SetCursorPos([int]($rect.X + $rect.Width / 2),[int]($rect.Y + $rect.Height / 2))
    [WindowProbe]::mouse_event(0x0002,0,0,0,[UIntPtr]::Zero)
    [WindowProbe]::mouse_event(0x0004,0,0,0,[UIntPtr]::Zero)
    Wait-Ui
}

function Check-PaneSize([string]$alias, [string]$marker) {
    $grid = Get-Label CanvasInfo
    if ($grid -notmatch '(\d+) × (\d+)') { throw "No viewport dimensions in $grid" }
    $expected = "$($Matches[2]) $($Matches[1])"
    Send-PtyLine "stty size > $marker"
    Assert-RemoteMarker $marker $expected $alias
}

function Test-SplitView {
    Assert-Fixture
    $dir = $env:AGENT2SSH_CONFIG_DIR
    $source = Join-Path $dir 'w9-upload'
    $downloads = Join-Path $dir 'w9-download'
    $other = Join-Path $dir 'w9-other'
    [void](New-Item -ItemType Directory -Path $source,$downloads,$other)
    $name = 'w9 split 测试.bin'
    $payload = [byte[]]::new(1536KB)
    [Random]::new(2026).NextBytes($payload)
    [IO.File]::WriteAllBytes((Join-Path $source $name), $payload)
    $hash = (Get-FileHash -LiteralPath (Join-Path $source $name)).Hash

    Open-FixtureHost 0
    $leftId = Read-PtyId 'w3-one'
    Invoke-Button TerminalTab
    Test-WuxSingleTerminalHeader $leftId
    Send-PtyLine 'export W9_SLOT=left; echo $$ > w9-pid-left'
    Set-PtyText 'echo "$W9_SLOT"'
    Send-Keys '^+d'
    $rightId = Read-PtyId 'w3-one'
    if ($leftId -eq $rightId) { throw 'Horizontal split reused the left PTY' }
    Invoke-Button TerminalTab
    Send-PtyLine 'export W9_SLOT=right; echo $$ > w9-pid-right; echo "$W9_SLOT" > w9-right'
    Assert-RemoteMarker 'w9-right' 'right' 'w3-one'
    if ((Read-ShellPid 'w9-pid-left') -eq (Read-ShellPid 'w9-pid-right')) { throw 'Both A panes share a shell' }
    $left = Pane-Rectangle 1
    $right = Pane-Rectangle 2
    if ($right.Left -lt $left.Right -or [Math]::Abs($left.Top - $right.Top) -gt 2) { throw 'Right split was not laid out as two columns' }
    Assert-WuxSplitTerminalHeaders @(1, 2)
    $dpiScale = [WindowProbe]::GetDpiForWindow($hw) / 96.0
    $x = [int]($left.Right + 18.5 * $dpiScale)
    $y = [int]($left.Y + $left.Height / 2)
    Activate-TestWindow
    Check-Foreground
    [void][WindowProbe]::SetCursorPos($x,$y)
    Wait-Ui 100
    [WindowProbe]::mouse_event(0x0002,0,0,0,[UIntPtr]::Zero)
    try {
        Wait-Ui 100
        foreach ($step in 1..5) {
            [WindowProbe]::mouse_event(0x0001,12,0,0,[UIntPtr]::Zero)
            Wait-Ui 40
        }
    } finally { [WindowProbe]::mouse_event(0x0004,0,0,0,[UIntPtr]::Zero) }
    Wait-Review { (Pane-Rectangle 1).Width -gt $left.Width + 25 } 'Dragging the divider did not resize the panes'

    Select-FixtureHost 1
    Invoke-Button OpenHostSplit
    Invoke-Button SplitSelectedBelow
    $bottomId = Read-PtyId 'w3-two'
    if ($bottomId -in @($leftId,$rightId)) { throw 'Vertical split reused an existing PTY' }
    Invoke-Button TerminalTab
    $right = Pane-Rectangle 2
    $bottom = Pane-Rectangle 3
    if ($bottom.Top -lt $right.Bottom -or [Math]::Abs($bottom.Left - $right.Left) -gt 2 -or (Get-Control TerminalSessionTab2)) {
        throw 'Vertical split did not nest in the right column of the existing tab'
    }
    Assert-WuxSplitTerminalHeaders @(1, 2, 3)
    Send-PtyLine 'export W9_SLOT=bottom; echo "$W9_SLOT" > w9-bottom'
    Assert-RemoteMarker 'w9-bottom' 'bottom' 'w3-two'
    Click-PaneBody 1
    Send-PtyLine ' > w9-left'
    Assert-RemoteMarker 'w9-left' 'left' 'w3-one'
    Send-Keys '^%{RIGHT}'
    Send-PtyLine 'echo "$W9_SLOT" > w9-after-cycle'
    Assert-RemoteMarker 'w9-after-cycle' 'right' 'w3-one'
    Write-Host 'PASS two split axes, draggable divider, independent same-host shells, preserved partial input and click/keyboard focus'

    Invoke-Button Larger
    Check-PaneSize 'w3-one' 'w9-size-right'
    Invoke-Button TerminalPaneSelect1
    Check-PaneSize 'w3-one' 'w9-size-left'
    Send-PtyLine 'sleep 1; seq 1 310000; echo done > w9-output'
    Invoke-Button TerminalPaneSelect3
    Check-PaneSize 'w3-two' 'w9-size-bottom'
    Assert-RemoteMarker 'w9-output' 'done' 'w3-one'
    Invoke-Button TerminalPaneSelect1
    if ((Read-PtyId 'w3-one') -ne $leftId -or (Get-Label SessionInfo) -notmatch '接收  ([\d,]+) B' -or
        [long]($Matches[1].Replace(',','')) -le 2000000) { throw 'The unfocused pane lost output or changed PTY' }
    Invoke-Button TerminalTab

    Invoke-Button FilesToggle
    Wait-FilePane 'w3-one' 'w8-server-a.txt'
    Set-LocalDirectory $source
    Invoke-Button TerminalPaneSelect2
    Wait-FilePane 'w3-one' 'w8-server-a.txt'
    if ((FilePathValue FileLocalPath) -eq $source) { throw 'Same-host pane inherited local browsing state' }
    Invoke-Button TerminalPaneSelect3
    Wait-FilePane 'w3-two' 'w8-server-b.txt'
    Set-LocalDirectory $other
    Invoke-Button TerminalPaneSelect1
    Wait-FilePane 'w3-one' 'w8-server-a.txt'
    if ((FilePathValue FileLocalPath) -ne $source) { throw 'First pane lost its local directory' }
    Select-FileEntry FileLocalList $name
    $loginCount = Sftp-LoginCounts
    Invoke-Button FileUpload
    Wait-ActualCopy
    Invoke-Button TerminalPaneSelect3
    Wait-FilePane 'w3-two' 'w8-server-b.txt'
    if ((Get-Label FilesToggle) -notlike '*(1)*' -or (FilePathValue FileLocalPath) -ne $other) {
        throw 'Upload stopped or the file panel did not follow the focused pane'
    }
    Invoke-Button TerminalPaneClose2
    Invoke-Button PrimaryButton
    Wait-Review { $null -eq (Get-Control TerminalPaneSelect2) } 'Closing the right pane did not collapse its branch'
    Wait-Review { (Get-Label FilesToggle) -notlike '*(1)*' } 'Upload did not finish' 30
    if ((Sftp-LoginCounts) -ne $loginCount) { throw 'Upload added an SSH login' }
    if ((Check-RemoteSftp 'w3-one' "sha256sum '$name'") -notlike "$hash *") { throw 'Wrong upload on A' }
    [void](Check-RemoteSftp 'w3-two' "test ! -e '$name'")
    if (!(Preview-Pty $leftId 'w3-one').authorized -or !(Preview-Pty $bottomId 'w3-two').authorized -or
        (Preview-Pty $rightId 'w3-one').error -ne 'terminal is not connected') { throw 'Closing one pane affected the wrong SSH session' }
    $bottom = Pane-Rectangle 3
    if ([Math]::Abs($bottom.Top - (Pane-Rectangle 1).Top) -gt 2) { throw 'Sibling pane did not fill the closed branch' }

    Invoke-Button TerminalPaneSelect1
    Set-LocalDirectory $downloads
    Select-FileEntry FileRemoteList $name
    $loginCount = Sftp-LoginCounts
    Invoke-Button FileDownload
    Wait-ActualCopy
    Click-PaneBody 3
    Wait-FilePane 'w3-two' 'w8-server-b.txt'
    if ((Get-Label FilesToggle) -notlike '*(1)*') { throw 'Switching panes stopped the download' }
    Send-PtyLine 'echo "$W9_SLOT" > w9-during-download'
    Wait-Review { (Get-Label FilesToggle) -notlike '*(1)*' } 'Download did not finish' 30
    if ((Sftp-LoginCounts) -ne $loginCount) { throw 'Download added an SSH login' }
    $received = Join-Path $downloads $name
    if (!(Test-Path -LiteralPath $received) -or (Get-FileHash -LiteralPath $received).Hash -ne $hash -or
        (Test-Path -LiteralPath (Join-Path $other $name))) { throw 'Download did not use the original local target' }
    Assert-RemoteMarker 'w9-during-download' 'bottom' 'w3-two'
    Write-Host 'PASS SFTP follows focus, upload and download kept their original session, and closing the neighboring pane left both running'

    Invoke-Button TerminalPaneClose1
    Invoke-Button CloseButton
    if (!(Preview-Pty $leftId 'w3-one').authorized) { throw 'Cancelling close ended the SSH session' }
    Invoke-Button TerminalPaneSelect1
    Send-Keys '^+w'
    Invoke-Button PrimaryButton
    Wait-Review { (Preview-Pty $leftId 'w3-one').error -eq 'terminal is not connected' } 'Closed active pane survived'
    if ((Read-PtyId 'w3-two') -ne $bottomId) { throw 'The last pane lost its SSH session' }
    Invoke-Button TerminalTab
    Send-PtyLine 'echo "$W9_SLOT" > w9-last'
    Assert-RemoteMarker 'w9-last' 'bottom' 'w3-two'
    Send-Keys '^+e'
    $newId = Read-PtyId 'w3-two'
    if ($newId -eq $bottomId) { throw 'Splitting the last pane reused its connection' }
    Invoke-Button TerminalTab
    Request-TabClose TerminalSessionTab1
    Invoke-Button PrimaryButton
    Wait-Review { (Preview-Pty $bottomId 'w3-two').error -eq 'terminal is not connected' -and
        (Preview-Pty $newId 'w3-two').error -eq 'terminal is not connected' } 'Closing the tab did not close every pane'
    [void]$app.CloseMainWindow()
    if (!$app.WaitForExit(6000) -or $app.ExitCode) { throw 'WinUI did not exit cleanly after closing the split tab' }
    Write-Host 'PASS resize and background output, cancel close, active pane close, reopening a split and closing the whole tab'
}
