# Run inside the isolated two-server test-pty.ps1 -Container -Workspace fixture.
# The selected sidebar host, the current terminal and the snippet target must remain distinct.
function Test-B4WorkspaceNavigation([string]$leftId, [string]$rightId) {
    Assert-Fixture
    $marker = "/tmp/b4-cross-$([Guid]::NewGuid().ToString('N'))"
    $name = 'B4PaneInsert'
    $saved = Fixture-Request 'snippets' @{
        name=$name; command=('echo "$WORKSPACE_SLOT" >> ' + $marker)
        description='only the active pane | 当前窗格'; favorite=$true
    }
    Assert-View (@($saved | Where-Object name -eq $name).Count -eq 1) 'Fixture snippet unavailable'
    function Choose-B4Row([string]$text,[string]$id) {
        Activate-TestWindow
        Check-Foreground
        Send-Keys '^+p'
        Wait-Review { Get-Control PaletteInput } 'Command palette missing'
        $inputBox = Get-Control PaletteInput
        $inputBox.SetFocus()
        Set-FileField PaletteInput $text
        Wait-Review { Get-Control "PaletteEntry-$id" } "Missing palette entry $id"
        $selection = (Get-Control PaletteResults).GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern)
        if ($selection.Current.GetSelection().Count -eq 0) { Send-Keys '{DOWN}' }
        Wait-Review {
            $selected = $selection.Current.GetSelection()
            $selected.Count -eq 1 -and $selected[0].Current.AutomationId -ceq "PaletteEntry-$id"
        } "Expected exact palette selection $id"
        Check-Foreground
        Send-Keys '{ENTER}'
        Wait-Review { !(Get-Control PaletteInput) } "Palette did not finish $id"
    }
    function Test-NoB4File([string]$container) {
        docker.exe exec -u fixture $container test ! -e $marker
        if ($LASTEXITCODE -ne 0) { throw "Unexpected write or fixture failure on $container" }
    }
    Click-PaneBody 1
    $logins = Sftp-LoginCounts
    $width = (Pane-Rectangle 1).Width
    Show-FixtureHosts
    Set-FileField Search 'w3-one'
    Wait-Review { (Sidebar-Row 'w3-one') -and !(Sidebar-Row 'w3-two') } 'Search did not hide host two'
    Choose-B4Row 'locate w3-two' 'host:w3-two'
    Wait-Review {
        $row = Sidebar-Row 'w3-two'
        $row -and !$row.Current.IsOffscreen -and
            $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected
    } 'Palette did not reveal and select the previously hidden host'
    Assert-View ([Math]::Abs((Pane-Rectangle 1).Width - $width) -le 2) 'Locating a host shrank the PTY'
    Invoke-Button HostsTab
    Wait-Review { !(Get-Control Search) -or (Get-Control Search).Current.IsOffscreen } 'Narrow sidebar did not hide'
    if ((Sftp-LoginCounts) -ne $logins) { throw 'Merely locating a host opened a connection' }
    Write-Host 'PASS B4 narrow sidebar reveals filtered host by alias without connecting or resizing the active pane'
    Choose-B4Row $name "snippet:$name"
    Wait-Ui 500
    Test-NoB4File $env:AGENT2SSH_TEST_SFTP_A
    Test-NoB4File $env:AGENT2SSH_TEST_SFTP_B
    Activate-TestWindow
    (Get-Control Input).SetFocus()
    Check-Foreground
    Send-Keys '{ENTER}'
    Wait-Review {
        $lines = @(docker.exe exec -u fixture $env:AGENT2SSH_TEST_SFTP_A cat $marker 2>$null)
        $LASTEXITCODE -eq 0 -and $lines.Count -eq 1 -and $lines[0] -ceq 'first'
    } 'Original PTY did not run the snippet exactly once'
    Test-NoB4File $env:AGENT2SSH_TEST_SFTP_B
    if ((Sftp-LoginCounts) -ne $logins -or (Read-PtyId 'w3-one') -ne $leftId -or
        !(Preview-Pty $rightId 'w3-two').authorized) { throw 'Active terminal identity changed during navigation' }
    Invoke-Button TerminalTab
    Write-Host 'PASS B4 insertion executed zero commands until Enter, then wrote one line on pane one and none on the selected sidebar host'
}
