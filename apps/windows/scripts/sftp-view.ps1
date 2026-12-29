# Loaded by test-view.ps1 for the two-host real-SSH fixture.
. "$PSScriptRoot/wux-c-layout-view.ps1"

function Set-FileField([string]$id, [string]$text) {
    $node = Get-Control $id
    if (!$node) { throw "Missing file control $id" }
    $node.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text)
}

function Find-FileEntry([string]$listId, [string]$entryName) {
    $list = Get-Control $listId
    if (!$list) { return }
    # The list virtualizes, so only rows inside the viewport exist in the automation tree.
    # Scroll through the list until the wanted row is realized.
    $scroll = $null
    $scrollable = $list.TryGetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern,[ref]$scroll) -and
        $scroll.Current.VerticallyScrollable
    foreach ($percent in 0,25,50,75,100) {
        if ($scrollable) {
            try { $scroll.SetScrollPercent([System.Windows.Automation.ScrollPattern]::NoScroll, $percent) } catch {}
            Wait-Ui 120
        }
        $entries = $list.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
        foreach ($entry in $entries) {
            if ($entry.Current.Name -notlike "*$entryName*") { continue }
            $item = $entry
            for ($i=0; $item -and $i -lt 4; $i++) {
                $selection = $null
                if ($item.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern,[ref]$selection)) {
                    return $item
                }
                $item = $walker.GetParent($item)
            }
        }
        if (!$scrollable) { break }
    }
}

function Select-FileEntry([string]$listId, [string]$entryName) {
    Wait-Review { $null -ne (Find-FileEntry $listId $entryName) } "File entry unavailable: $entryName in $listId"
    $row = Find-FileEntry $listId $entryName
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 100
}

function Wait-FilePane([string]$alias, [string]$seed) {
    try {
        Wait-Review { (Get-Label FileTarget) -like "*$alias*" -and $null -ne (Find-FileEntry FileRemoteList $seed) } "Wrong files target for $alias"
    } catch {
        $target = if (Get-Control FileTarget) { Get-Label FileTarget } else { '<no FileTarget>' }
        $toggle = if (Get-Control FilesToggle) { Get-Label FilesToggle } else { '<no toggle>' }
        $list = Get-Control FileRemoteList
        $rows = if ($list) { $list.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition).Count } else { -1 }
        $rect = if ($list) { $list.Current.BoundingRectangle } else { 'none' }
        $names = if ($list) { ($list.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -notlike 'TerminalFileEntry*' } | ForEach-Object { $_.Current.Name }) -join ',' } else { '' }
        $remote = if (Get-Control FileRemotePath) { (Get-Control FileRemotePath).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value } else { '?' }
        $panel = Get-Control FileRemoteList
        $localRect = if (Get-Control FileLocalList) { (Get-Control FileLocalList).Current.BoundingRectangle } else { 'none' }
        throw "$($_.Exception.Message) / target=$target / rows=$rows / remoteRect=$rect / localRect=$localRect / path=$remote / names=$names"
    }
}

function Set-LocalDirectory([string]$path) {
    Set-FileField FileLocalPath $path
    # UIA SetValue returns before WinUI dispatches TextChanged. Wait for the browser
    # draft before invoking Go, including when a transfer has just refreshed the listing.
    Wait-Review {
        $hint = (Get-Control FileLocalPath).Current.HelpText
        $hint -ceq "目录尚待确认 · $path" -or $hint -ceq "当前目录 · $path"
    } "Local directory draft was not applied: $path"
    Invoke-Button FileLocalGo
    Wait-Review { Test-ConfirmedFilePath FileLocalPath $path } "Local directory did not load: $path"
}

function FilePathValue([string]$id) {
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
}

function Check-RemoteSftp([string]$alias, [string]$command) {
    $run = Fixture-Request 'exec' @{host=$alias;command=$command}
    if ($run.exit_code -ne 0) { throw "Remote verification failed on $alias : $($run.stderr)" }
    $run.stdout.Trim()
}

function Get-FixtureLoginCount([string]$container) {
    # A host Docker proxy may need a profile the isolated UI must never inherit.
    # Opt in only for the WSL distribution running these unique fixture containers.
    if ($env:AGENT2SSH_TEST_DOCKER_DISTRO) {
        wsl.exe -d $env:AGENT2SSH_TEST_DOCKER_DISTRO --exec docker exec $container bash /tmp/a2s-sftp-login-count
    } else {
        docker.exe exec $container bash /tmp/a2s-sftp-login-count
    }
}

function Sftp-LoginCounts {
    $a = Get-FixtureLoginCount $env:AGENT2SSH_TEST_SFTP_A
    if ($LASTEXITCODE -ne 0 -or $a -notmatch '^\d+$') { throw 'Could not inspect SSH log for first fixture' }
    $b = Get-FixtureLoginCount $env:AGENT2SSH_TEST_SFTP_B
    if ($LASTEXITCODE -ne 0 -or $b -notmatch '^\d+$') { throw 'Could not inspect SSH log for second fixture' }
    "$a/$b"
}

function Wait-ActualCopy {
    Wait-Review {
        (Get-Control FileCancel).Current.IsEnabled -and (Get-Label FileStatus) -match '\d B$'
    } 'The selected transfer did not reach the SFTP data channel'
}

function Submit-FileDialog {
    Invoke-Button PrimaryButton
    Wait-Review {
        $null -eq (Get-Control PrimaryButton)
    } 'File dialog did not close'
}

function Test-SftpView {
    Assert-Fixture
    $dir = $env:AGENT2SSH_CONFIG_DIR
    $source = Join-Path $dir 'w8-source'
    $downloads = Join-Path $dir 'w8-downloads'
    $other = Join-Path $dir 'w8-target-b'
    [void](New-Item -ItemType Directory -Path $source,$downloads,$other)
    $name = 'w8 upload 测试.bin'
    $payload = [byte[]]::new(1536KB)
    [Random]::new(2026).NextBytes($payload)
    [IO.File]::WriteAllBytes((Join-Path $source $name), $payload)
    $expected = (Get-FileHash -LiteralPath (Join-Path $source $name)).Hash

    Open-FixtureHost 0
    $firstId = Read-PtyId 'w3-one'
    Invoke-Button TerminalTab
    Invoke-Button FilesToggle
    Wait-FilePane 'w3-one' 'w8-server-a.txt'
    # Each lookup can scroll the virtualized list. Wait for the literal row
    # to be realized after the preceding search, just like the seed row.
    Wait-Review { $null -ne (Find-FileEntry FileRemoteList 'w8 literal\name.txt') } 'Missing POSIX filename with a literal backslash'
    $homeA = FilePathValue FileRemotePath
    Set-WuxFileReviewEntries $source
    Set-LocalDirectory $source
    Test-WuxTerminalFileLayout $source $homeA
    Test-WuxUnconfirmedTarget $homeA
    Send-PtyLine 'mkdir w8-cwd; cd w8-cwd; printf "\033]7;file://localhost%s\007" "$PWD"'
    Wait-Review { (Get-Control FileTerminalDirectory).Current.IsEnabled } 'OSC 7 working directory was not recognized'
    Invoke-Button FileTerminalDirectory
    Wait-Review { Test-ConfirmedFilePath FileRemotePath "$homeA/w8-cwd" } 'Terminal working directory did not open'
    Invoke-Button FileRemoteUp
    Wait-FilePane 'w3-one' 'w8-server-a.txt'

    Open-FixtureHost 1
    $secondId = Read-PtyId 'w3-two'
    Invoke-Button TerminalTab
    Wait-FilePane 'w3-two' 'w8-server-b.txt'
    $homeB = FilePathValue FileRemotePath
    Set-LocalDirectory $other
    $beforeUpload = Sftp-LoginCounts
    if ($beforeUpload -ne '1/1') { throw "Unexpected SSH logins before transfer: $beforeUpload" }

    Select-TerminalTab TerminalSessionTab1
    Wait-FilePane 'w3-one' 'w8-server-a.txt'
    if ((FilePathValue FileLocalPath) -ne $source) { throw 'The first tab lost its local path' }
    Select-FileEntry FileLocalList $name
    Invoke-Button FileUpload
    Wait-ActualCopy
    # Edit the next path while the upload is live, without navigating yet.
    Set-FileField FileLocalPath $downloads
    Wait-Review { (Get-Control FileLocalPath).Current.HelpText -ceq "目录尚待确认 · $downloads" } 'Pending directory edit was not captured'
    Select-TerminalTab TerminalSessionTab2
    Wait-FilePane 'w3-two' 'w8-server-b.txt'
    if ((FilePathValue FileRemotePath) -ne $homeB -or (FilePathValue FileLocalPath) -ne $other -or
        (Get-Label FilesToggle) -notlike '*(1)*') { throw 'Switching tabs changed the file target or stopped the upload' }
    Wait-Review { (Get-Label FilesToggle) -notlike '*(1)*' } 'Upload did not finish' 30
    if ((Sftp-LoginCounts) -ne $beforeUpload) { throw 'Upload opened another SSH login' }
    if ((Check-RemoteSftp 'w3-one' "sha256sum '$name'") -notlike "$expected *") { throw 'Uploaded bytes do not match on the first host' }
    [void](Check-RemoteSftp 'w3-two' "test ! -e '$name'")
    Write-Host 'PASS upload continued on the original SSH terminal while browsing another host'

    Select-TerminalTab TerminalSessionTab1
    Assert-View ((FilePathValue FileLocalPath) -ceq $downloads -and
        (Get-Control FileLocalPath).Current.HelpText -ceq "目录尚待确认 · $downloads") 'Upload completion replaced or committed the pending path'
    Set-WuxFileLocalEntries $downloads
    Set-LocalDirectory $downloads
    Select-FileEntry FileRemoteList $name
    $beforeDownload = Sftp-LoginCounts
    Invoke-Button FileDownload
    Wait-ActualCopy
    Select-TerminalTab TerminalSessionTab2
    Wait-FilePane 'w3-two' 'w8-server-b.txt'
    if ((Get-Label FilesToggle) -notlike '*(1)*') { throw 'The download stopped when switching tabs' }
    Wait-Review { (Get-Label FilesToggle) -notlike '*(1)*' } 'Download did not finish' 30
    if ((Sftp-LoginCounts) -ne $beforeDownload) { throw 'Download opened another SSH login' }
    $received = Join-Path $downloads $name
    if (!(Test-Path -LiteralPath $received) -or (Get-FileHash -LiteralPath $received).Hash -ne $expected -or
        (Test-Path -LiteralPath (Join-Path $other $name))) { throw 'Downloaded bytes or destination did not match the original tab' }
    if ((Read-PtyId 'w3-two') -ne $secondId) { throw 'The second tab lost its PTY during SFTP' }
    Select-TerminalTab TerminalSessionTab1
    if ((Read-PtyId 'w3-one') -ne $firstId) { throw 'The originating tab lost its PTY during SFTP' }
    Invoke-Button TerminalTab
    Test-WuxTransferQueue $name
    Write-Host 'PASS download kept the original local directory; hashes matched and neither transfer added an SSH login'

    Invoke-FileMoreAction FileRemoteNew
    Set-FileField SftpNewDirectoryName 'w8 directory'
    Submit-FileDialog
    Select-FileEntry FileRemoteList 'w8 directory'
    Invoke-FileMoreAction FileRemoteRename
    Set-FileField SftpRenameName 'w8 renamed'
    Submit-FileDialog
    Wait-Review { $null -ne (Find-FileEntry FileRemoteList 'w8 renamed') } 'Remote rename not visible'
    [void](Check-RemoteSftp 'w3-one' "test -d 'w8 renamed'")
    Set-FileField FileRemotePath "$homeA/w8 renamed"
    Invoke-Button FileRemoteGo
    Wait-Review { Test-ConfirmedFilePath FileRemotePath "$homeA/w8 renamed" } 'Renamed directory did not open'
    Select-FixtureHost 0
    Invoke-Button OpenHostNewTab
    Wait-FilePane 'w3-one' 'w8-server-a.txt'
    if ((FilePathValue FileRemotePath) -ne $homeA) { throw 'New same-host tab inherited the old tab directory' }
    Select-TerminalTab TerminalSessionTab1
    if ((FilePathValue FileRemotePath) -ne "$homeA/w8 renamed") { throw 'Opening another same-host tab changed the saved directory' }
    Invoke-Button FileRemoteUp
    Select-FileEntry FileRemoteList $name
    Invoke-FileMoreAction FileRemoteDelete
    Submit-FileDialog
    Wait-Review { $null -eq (Find-FileEntry FileRemoteList $name) } 'Remote file still listed after deletion'
    [void](Check-RemoteSftp 'w3-one' "test ! -e '$name'")
    Write-Host 'PASS OSC 7 directory, remote mkdir/rename/delete and separate directories for same-host tabs'

    $tree = Join-Path $source 'w8 tree'
    [void](New-Item -ItemType Directory -Path (Join-Path $tree 'empty') -Force)
    [IO.File]::WriteAllText((Join-Path $tree 'a.txt'), 'w8 file')
    Set-LocalDirectory $source
    Select-FileEntry FileLocalList 'w8 tree'
    Invoke-Button FileUpload
    Wait-Review { (Get-Label FileStatus) -like '上传完成*' } 'Directory upload did not finish'
    [void](Check-RemoteSftp 'w3-one' "test -d 'w8 tree/empty' && test -f 'w8 tree/a.txt'")
    Set-LocalDirectory $downloads
    Select-FileEntry FileRemoteList 'w8 tree'
    Invoke-Button FileDownload
    Wait-Review { (Get-Label FileStatus) -like '下载完成*' } 'Directory download did not finish'
    if (!(Test-Path -LiteralPath "$downloads/w8 tree/empty" -PathType Container) -or
        [IO.File]::ReadAllText("$downloads/w8 tree/a.txt") -cne 'w8 file') {
        throw 'Directory round-trip lost a file or an empty directory'
    }

    Set-LocalDirectory $source
    Select-FileEntry FileLocalList $name
    Invoke-Button FileUpload
    Wait-ActualCopy
    Invoke-Button FileCancel
    Wait-Review { (Get-Label FileStatus) -like '*传输已停止*' } 'Cancellation was not acknowledged'
    [void](Check-RemoteSftp 'w3-one' "test ! -e '$name'")
    Write-Host 'PASS recursive round-trip and cancelled upload did not publish a partial file'

    Assert-View ((Check-RemoteSftp 'w3-one' "cat '$homeA/wux-01.txt'") -ceq 'remote 01') 'Conflict cancellation changed the remote file'
    Test-WuxIndependentLayout $source $homeA
    Invoke-Button TerminalTab
    [void]$app.CloseMainWindow()
    Wait-Ui 350
    Invoke-Button PrimaryButton
    if (!$app.WaitForExit(6000) -or $app.ExitCode) { throw 'WinUI did not close cleanly after SFTP' }
}
