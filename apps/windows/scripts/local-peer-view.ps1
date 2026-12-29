# Run via test-local-shell.ps1 -PeerTransfer after assembling W3 and W4.
function Test-LocalPeer {
    Assert-Fixture
    $dir = $env:AGENT2SSH_CONFIG_DIR
    if ($env:USERPROFILE -ne $dir -or $env:HOME -ne $dir) { throw 'Expected isolated home' }
    $src = Join-Path $dir '本机 文件'
    $dst = Join-Path $dir '接收 目录'
    New-Item -ItemType Directory -Path $src,$dst | Out-Null
    $file = 'L2 测试.bin'
    $data = [byte[]]::new(768KB)
    [Random]::new(443).NextBytes($data)
    [IO.File]::WriteAllBytes("$src/$file", $data)
    $hash = (Get-FileHash -LiteralPath "$src/$file").Hash
    Open-FixtureHost 0
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'SSH ready before navigation'
    $id = Read-PtyId 'w3-one'
    Invoke-Button TerminalTab
    Show-FixtureHosts
    if ($identity.capabilities -contains 'terminal.local.environments') {
        Open-NamedEnvironment 'local:cmd' 2
        Send-PtyLine 'cd /d "%AGENT2SSH_CONFIG_DIR%"'
        Send-PtyLine 'echo ready > mixed-ready'
        Wait-Review { Test-Path "$dir/mixed-ready" } 'Local working directory was not pinned'
        Invoke-Button BroadcastButton
        Wait-Review { Get-Control BroadcastCommand } 'No mixed broadcast dialog'
        Set-FileField BroadcastCommand 'echo L2-mixed >> mixed-result'
        Invoke-Button BroadcastPreviewButton
        Wait-Review { (Get-Control BroadcastConfirm).Current.IsEnabled } 'Mixed broadcast preview'
        $preview = (Get-Control BroadcastPreview).Current.HelpText
        Assert-View ($preview.Contains('local:cmd') -and $preview.Contains('w3-one')) 'Preview lost an endpoint'
        Assert-View (!(Test-Path "$dir/mixed-result")) 'Preview executed input'
        Invoke-Button BroadcastConfirm
        Wait-Review { Test-Path "$dir/mixed-result" } 'No local broadcast output'
        Assert-RemoteMarker 'mixed-result' 'L2-mixed' 'w3-one'
        Invoke-Button CloseButton
        Assert-View ((Get-Content "$dir/mixed-result" -Raw).Trim() -ceq 'L2-mixed') 'Wrong local broadcast count'
        Write-Host 'PASS mixed local:cmd and w3-one broadcast, actual outputs once per target'
    } else {
        Invoke-Toggle LocalShellRow
        Invoke-Button OpenHost
        Wait-Review { (Get-Label Bytes) -like '*命令在本机运行*' } 'Local PTY ready'
    }
    if (!(Get-Control LocalShellConnectPeer)) { Invoke-Button FilesToggle }
    Wait-Review { Get-Control LocalShellConnectPeer } 'Missing local file picker'
    Assert-View (!(Get-Control LocalPeerList)) 'A peer was selected implicitly'
    Set-LocalDirectory $src
    $initial = Sftp-LoginCounts

    function Connect-Peer([string]$item, [string]$seed) {
        Invoke-Button LocalShellConnectPeer
        Wait-Review { Get-Control $item } "Missing choice $item"
        Invoke-Button $item
        Wait-Review { (Get-Control LocalPeerList).Current.IsEnabled -and (Find-FileEntry LocalPeerList $seed) } "Missing $seed"
        Write-Host "Connected $item at $(FilePathValue LocalPeerPath)"
    }
    function Start-PeerCopy([string]$button, [string]$summary) {
        Invoke-Button $button
        Wait-Review { Get-Control $summary } "No preview for $button / $(Get-Label FileStatus)"
        Write-Host "Preview $((Get-Label $summary) -replace '\s+', ' ')"
        Invoke-Button PrimaryButton
        Wait-Review { !(Get-Control $summary) } "Did not submit $button"
    }

    Connect-Peer 'LocalPeerBorrow-1' 'w8-server-a.txt'
    Select-FileEntry FileLocalList $file
    Start-PeerCopy LocalPeerUpload FileSerialTransferSummary
    Wait-ActualCopy
    Write-Host "Borrow progress $(Get-Label FileStatus)"
    Select-TerminalTab TerminalSessionTab1
    Wait-Review { (Get-Label FilesToggle) -notlike '*(1)*' } 'Borrowed upload did not finish' 40
    Select-TerminalTab TerminalSessionTab2
    Wait-Review { Find-FileEntry LocalPeerList $file } 'Borrowed upload destination'
    Set-LocalDirectory $dst
    Select-FileEntry LocalPeerList $file
    Start-PeerCopy LocalPeerDownload FileSerialTransferSummary
    Wait-Review { (Test-Path -LiteralPath "$dst/$file") -and (Get-Label FilesToggle) -notlike '*(1)*' } 'Borrowed download' 40
    if ((Get-FileHash -LiteralPath "$dst/$file").Hash -ne $hash) { throw 'Borrowed bytes differ' }
    $after = Sftp-LoginCounts
    if ($after -ne $initial) { throw "Unexpected SSH login $initial -> $after" }
    Write-Host "PASS borrowed upload and download, unchanged logins $initial, SHA256 $hash"
    Select-FileEntry LocalPeerList $file
    Invoke-Button LocalPeerDownload
    Wait-Review { Get-Control FileSerialTransferSummary } 'Missing collision preview'
    Invoke-Button CloseButton
    Assert-View ((Get-FileHash -LiteralPath "$dst/$file").Hash -eq $hash) 'Cancel changed the destination'

    # B has no SSH terminal tab. Both directions must use its configured route.
    Set-LocalDirectory $src
    Connect-Peer 'LocalPeerIndependent-w3-two' 'w8-server-b.txt'
    Select-FileEntry FileLocalList $file
    Start-PeerCopy LocalPeerUpload ManagedBatchSummary
    Wait-Ui 500
    Send-Keys '{ESC}'
    Wait-Review { Find-FileEntry LocalPeerList $file } 'Independent upload did not refresh B' 45
    $another = Join-Path $dir '独立下载'
    New-Item -ItemType Directory -Path $another | Out-Null
    Set-LocalDirectory $another
    Select-FileEntry LocalPeerList $file
    Start-PeerCopy LocalPeerDownload ManagedBatchSummary
    Wait-Review { (Test-Path -LiteralPath "$another/$file") -and
        (Get-FileHash -LiteralPath "$another/$file").Hash -eq $hash } 'Independent download bytes differ' 45
    Send-Keys '{ESC}'
    foreach ($alias in 'w3-one','w3-two') {
        if ((Check-RemoteSftp $alias "sha256sum '$file'") -notlike "$hash *") { throw "Wrong bytes on $alias" }
    }
    Write-Host "PASS independent upload and download, both remote SHA256 match $hash"
    Connect-Peer 'LocalPeerBorrow-1' 'w8-server-a.txt'
    # Cancel a real upload after byte progress. The final destination must not
    # appear, and the SSH pane that lent its attachment must remain usable.
    $cancel = 'L2-cancel.bin'
    [IO.File]::WriteAllBytes("$src/$cancel", [byte[]]::new(2MB))
    Set-LocalDirectory $src
    Select-FileEntry FileLocalList $cancel
    Start-PeerCopy LocalPeerUpload FileSerialTransferSummary
    Wait-ActualCopy
    Invoke-Button FileCancel
    Wait-Review { (Get-Label FilesToggle) -notlike '*(1)*' } 'Cancellation did not settle' 30
    [void](Check-RemoteSftp 'w3-one' "test ! -e '$cancel'")
    Write-Host 'PASS cancelled a live upload without publishing the target'
    Request-TabClose TerminalSessionTab2
    Invoke-Button PrimaryButton
    Wait-Review { !(Get-Control TerminalSessionTab2) } 'Owner failed to close'
    if ((Read-PtyId 'w3-one') -ne $id) { throw 'Closing borrower destroyed or replaced the original SSH connection' }
    Write-Host "PASS original SSH terminal $id survived borrower close"
    Invoke-Button TerminalTab
    Show-FixtureHosts
    Invoke-Toggle LocalShellRow
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -like '*命令在本机运行*' } 'Reopened local PTY'
    if (!(Get-Control LocalShellConnectPeer)) { Invoke-Button FilesToggle }
    Connect-Peer 'LocalPeerBorrow-1' 'w8-server-a.txt'
    Request-TabClose TerminalSessionTab1
    Invoke-Button PrimaryButton
    Wait-Review { !(Get-Control TerminalSessionTab1) -and !(Get-Control LocalPeerList).Current.IsEnabled } 'Stale borrowed endpoint remained enabled'
    Assert-View ((Get-Control FileLocalGo).Current.IsEnabled) 'Remote close disabled local browsing'
    Open-FixtureHost 0
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'Reopened SSH ready before navigation'
    $newId = Read-PtyId 'w3-one'
    if ($newId -eq $id) { throw 'New SSH terminal reused the old id' }
    Select-TerminalTab TerminalSessionTab3
    Wait-Review { Get-Control LocalPeerTarget } 'Original file panel did not return'
    Assert-View (!(Get-Control LocalPeerList).Current.IsEnabled -and !(Get-Control LocalPeerUpload).Current.IsEnabled) 'Followed a same-name reconnect'
    Write-Host 'PASS remote loss leaves local browser active, reconnect cannot replace the borrowed terminal'
}
