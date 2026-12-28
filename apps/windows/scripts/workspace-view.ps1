# Loaded by test-view.ps1 in the two-server OpenSSH workspace fixture.
. "$PSScriptRoot/wux2-navigation-view.ps1"
function Sidebar-Row([string]$alias) {
    $list = Get-Control HostList
    if (!$list) { return }
    $list.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -like "$alias *" } | Select-Object -First 1
}

function Open-HostContext([string]$alias) {
    $row = Sidebar-Row $alias
    if (!$row -or $row.Current.IsOffscreen) { throw "Host row is not visible: $alias" }
    $bounds = $row.Current.BoundingRectangle
    Activate-TestWindow
    Check-Foreground
    [void][WindowProbe]::SetCursorPos([int]($bounds.X + $bounds.Width / 2),[int]($bounds.Y + $bounds.Height / 2))
    Wait-Ui 100
    [WindowProbe]::mouse_event(0x0008,0,0,0,[UIntPtr]::Zero)
    [WindowProbe]::mouse_event(0x0010,0,0,0,[UIntPtr]::Zero)
    Wait-Ui
}

function Save-WorkspacePreview {
    $target = $env:AGENT2SSH_TEST_WORKSPACE_SCREENSHOT
    if (!$target) { return }
    Check-Foreground
    $frame = $window.Current.BoundingRectangle
    $inset = [int][Math]::Ceiling(9 * [WindowProbe]::GetDpiForWindow($hw) / 96.0)
    $bitmap = [System.Drawing.Bitmap]::new(([int]$frame.Width - 2*$inset),([int]$frame.Height - $inset - 3))
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen(([int]$frame.X + $inset),([int]$frame.Y + 3),0,0,$bitmap.Size)
        $bitmap.Save($target, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally { $graphics.Dispose(); $bitmap.Dispose() }
}

function Test-WorkspaceView {
    Assert-Fixture
    $dir = $env:AGENT2SSH_CONFIG_DIR
    $source = Join-Path $dir 'workspace-source'
    $downloads = Join-Path $dir 'workspace-downloads'
    $other = Join-Path $dir 'workspace-other'
    [void](New-Item -ItemType Directory -Path $source,$downloads,$other)
    $name = 'workspace 数据.bin'
    $payload = [byte[]]::new(2MB)
    [Random]::new(2026).NextBytes($payload)
    [IO.File]::WriteAllBytes((Join-Path $source $name), $payload)
    $hash = (Get-FileHash -LiteralPath (Join-Path $source $name)).Hash

    Test-WuxWorkbenchNavigation
    Select-FixtureHost 0
    Set-FileField Search 'w3-two'
    Wait-Review { (Sidebar-Row 'w3-two') -and !(Sidebar-Row 'w3-one') } 'Sidebar filtering did not narrow the host list'
    Set-FileField Search ''
    Select-FixtureHost 0
    Invoke-Button OpenHostNewTab
    $leftId = Read-PtyId 'w3-one'
    Invoke-Button TerminalTab
    $docked = Pane-Rectangle 1
    Invoke-Button HostsTab
    Wait-Review { (Pane-Rectangle 1).Width -gt ($docked.Width + 180) } 'Collapsing the sidebar did not expand the terminal'
    Show-FixtureHosts
    Wait-Review { [Math]::Abs((Pane-Rectangle 1).Width - $docked.Width) -lt 2 } 'Reopening the sidebar changed its dock width'
    Send-PtyLine 'export WORKSPACE_SLOT=first'

    # The other host comes from its own row context menu, not the selected row.
    Select-FixtureHost 0
    Open-HostContext 'w3-two'
    Invoke-Button SidebarContextRight
    $rightId = Read-PtyId 'w3-two'
    Invoke-Button TerminalTab
    $left = Pane-Rectangle 1
    $right = Pane-Rectangle 2
    if ($leftId -eq $rightId -or $right.Left -lt $left.Right -or (Get-Control TerminalSessionTab2)) {
        throw 'Sidebar did not open the second host as a right-hand pane of the same tab'
    }
    Send-PtyLine 'export WORKSPACE_SLOT=second'
    Write-Host 'PASS sidebar filtering and collapse, new tab, and another host split from its row'

    Invoke-Button FilesToggle
    Wait-FilePane 'w3-two' 'w8-server-b.txt'
    Set-LocalDirectory $other
    Invoke-Button TerminalPaneSelect1
    Wait-FilePane 'w3-one' 'w8-server-a.txt'
    Set-LocalDirectory $source
    Select-FileEntry FileLocalList $name
    $loginCount = Sftp-LoginCounts
    Save-WorkspacePreview
    Invoke-Button FileUpload
    Wait-ActualCopy
    Invoke-Button TerminalPaneSelect2
    Wait-FilePane 'w3-two' 'w8-server-b.txt'
    if ((Get-Label FilesToggle) -notlike '*(1)*') { throw 'Focusing the other pane stopped the upload' }
    Wait-Review { (Get-Label FilesToggle) -notlike '*(1)*' } 'Workspace upload did not finish' 35
    if ((Sftp-LoginCounts) -ne $loginCount) { throw 'Upload opened another SSH login' }
    if ((Check-RemoteSftp 'w3-one' "sha256sum '$name'") -notlike "$hash *") { throw 'Wrong uploaded content on the source pane' }
    [void](Check-RemoteSftp 'w3-two' "test ! -e '$name'")

    Invoke-Button TerminalPaneSelect1
    Set-LocalDirectory $downloads
    Select-FileEntry FileRemoteList $name
    $loginCount = Sftp-LoginCounts
    Invoke-Button FileDownload
    Wait-ActualCopy
    Invoke-Button TerminalPaneSelect2
    Wait-FilePane 'w3-two' 'w8-server-b.txt'
    $command = 'echo W4CHECK_workspace > workspace-approved'
    Send-PtyLine $command
    Wait-Review { (Get-Label ApprovalsTab) -eq '审批 (1)' } 'The approval count did not update while working in the terminal'
    $token = (Get-Content -Raw -LiteralPath "$dir/daemon.token").Trim()
    $requests = Invoke-RestMethod "http://$env:AGENT2SSH_DAEMON_ADDR/approvals" -NoProxy -TimeoutSec 5 -Headers @{Authorization="Bearer $token"}
    $pending = @($requests | Where-Object { $_.command -ceq $command -and $_.host -eq 'w3-two' -and $_.status -eq 'pending' })
    if ($pending.Count -ne 1 -or (Get-Label FilesToggle) -notlike '*(1)*') { throw 'Expected one approval on the focused pane during download' }
    docker.exe exec $env:AGENT2SSH_TEST_SFTP_B test ! -e /home/fixture/workspace-approved
    if ($LASTEXITCODE) { throw 'The command reached SSH before UI approval' }
    $id = $pending[0].id
    Invoke-Button ApprovalsTab
    Wait-Review { (Get-Label "Command-$id") -ceq $command } 'Approval card is missing from the review page'
    Invoke-Button "Approve-$id"
    Wait-Review { (Get-Label "Decision-$id") -eq '已批准' } 'Approval result was not read back'
    Invoke-Button TerminalTab
    Wait-Review { (Get-Label FilesToggle) -notlike '*(1)*' } 'Workspace download did not finish' 35
    if ((Sftp-LoginCounts) -ne $loginCount) { throw 'Download or approval opened another SSH login' }
    $received = Join-Path $downloads $name
    if (!(Test-Path -LiteralPath $received) -or (Get-FileHash -LiteralPath $received).Hash -ne $hash -or
        (Test-Path -LiteralPath (Join-Path $other $name))) { throw 'Download lost its original pane or destination' }
    Assert-RemoteMarker 'workspace-approved' 'W4CHECK_workspace' 'w3-two'
    Send-PtyLine 'echo "$WORKSPACE_SLOT" > workspace-current'
    Assert-RemoteMarker 'workspace-current' 'second' 'w3-two'
    Click-PaneBody 1
    Send-PtyLine 'echo "$WORKSPACE_SLOT" > workspace-original'
    Assert-RemoteMarker 'workspace-original' 'first' 'w3-one'
    Write-Host 'PASS real SFTP upload and download retained the original pane while a PTY command was approved in the same window'

    $scale = [WindowProbe]::GetDpiForWindow($hw) / 96.0
    $geometry = $window.Current.BoundingRectangle
    [void][WindowProbe]::MoveWindow($hw,[int]$geometry.X,[int]$geometry.Y,[int](830*$scale),[int]$geometry.Height,$true)
    Wait-Ui 600
    Invoke-Button HostsTab
    Wait-Review { !(Get-Control Search) -or (Get-Control Search).Current.IsOffscreen } 'Narrow sidebar did not collapse'
    $width = (Pane-Rectangle 1).Width
    Show-FixtureHosts
    if ([Math]::Abs((Pane-Rectangle 1).Width - $width) -gt 2) { throw 'Narrow sidebar squeezed the terminal instead of overlaying it' }
    Select-FixtureHost 1
    Invoke-Button OpenHost
    Wait-Review { !(Get-Control Search) -or (Get-Control Search).Current.IsOffscreen } 'Narrow sidebar did not close after returning to a pane'
    if ((Read-PtyId 'w3-two') -ne $rightId -or !(Preview-Pty $leftId 'w3-one').authorized) {
        throw 'Sidebar and width changes replaced a live SSH session'
    }
    Invoke-Button TerminalTab
    if ($env:AGENT2SSH_TEST_B4_CROSS -eq '1') {
        . "$PSScriptRoot/b4-cross-view.ps1"
        Test-B4WorkspaceNavigation $leftId $rightId
    }
    [void]$app.CloseMainWindow()
    Invoke-Button PrimaryButton
    if (!$app.WaitForExit(6000) -or $app.ExitCode) { throw 'Workspace window did not close normally' }
    Write-Host 'PASS compact overlay, restoration of both PTYs, and clean window close'
}
