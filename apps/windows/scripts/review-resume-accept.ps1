# WR01/WR02 + WA01 acceptance: real OpenSSH/SFTP SSA batch uploads/downloads, per-file
# transfer ids, repeated interrupts, recursive directories, source change, destination
# conflict and explicit restart, all through the product UI's own file panel path.

function Get-Wa01LocalHash([string]$path) {
    (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant()
}

function Assert-Wa01RemoteHash([string]$alias, [string]$path, [string]$expected, [string]$case) {
    $line = Check-RemoteSftp $alias "sha256sum '$path'"
    $actual = ($line -split '\s+')[0].ToLowerInvariant()
    Assert-View ($actual -eq $expected) "$case remote hash mismatch for $path ($actual vs $expected)"
}

function Get-Wa01LoginA([string]$counts) { [int](($counts -split '/')[0]) }
function Get-Wa01LoginB([string]$counts) { [int](($counts -split '/')[1]) }

function Test-Wa01BatchResume([string]$terminalId, [string]$work) {
    $suffix = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $remoteRoot = "/tmp/wa01-$suffix"
    [void](Resume-Api "sftp/terminal/$terminalId" @{ operation = 'mkdir'; path = $remoteRoot } 'Post')
    $sourceDir = Join-Path $work 'wa01-src'
    $downDir = Join-Path $work 'wa01-down-resume'
    [void](New-Item -ItemType Directory -Force -Path $sourceDir, $downDir)

    $names = @('01-done.txt', '02-big.bin', '03-tail.bin', '04-zero.bin', '05-last.bin')
    $sizes = @(8192, 1200000, 40960, 0, 20480)
    $hashes = @{}
    for ($i = 0; $i -lt $names.Count; $i++) {
        $path = Join-Path $sourceDir $names[$i]
        $bytes = [byte[]]::new($sizes[$i])
        if ($sizes[$i] -gt 0) { [Random]::new(300 + $i).NextBytes($bytes) }
        [IO.File]::WriteAllBytes($path, $bytes)
        $hashes[$names[$i]] = Get-Wa01LocalHash $path
    }

    # Split pane and switch host while an independent transfer is active.
    $switchDir = Join-Path $work 'wa01-switch'
    [void](New-Item -ItemType Directory -Force -Path $switchDir)
    $switchName = 'switch.bin'
    $switchPath = Join-Path $switchDir $switchName
    $swBytes = [byte[]]::new(1000000)
    [Random]::new(301).NextBytes($swBytes)
    [IO.File]::WriteAllBytes($switchPath, $swBytes)
    $switchHash = Get-Wa01LocalHash $switchPath
    Wait-FileRemoteDirectory $remoteRoot
    Wait-FileLocalDirectory $switchDir
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileLocalList @($switchName)
    Wait-Review { (Get-Control FileUpload).Current.IsEnabled } 'WA01 switch upload disabled'
    Invoke-Button FileUpload
    Wait-Review {
        $r = Find-Wa01Row 'file' $switchName
        $r -and (Get-Wa01Field $r.Help 'state') -eq 'Transferring' -and
        (Get-Wa01Bytes $r.Help) -gt 10000
    } 'WA01 switch transfer progress' 60
    $switchBatch = Get-Wa01Field (Get-Wa01Summary).Help 'batch_id'
    Activate-TestWindow
    (Get-Control Input).SetFocus()
    Wait-Ui 200
    Send-Keys '^+d'
    Wait-Review { $null -ne (Get-Control TerminalPaneSelect2) } 'WA01 split pane missing' 20
    Wait-Ui 300
    Assert-View ((Get-Label FilesToggle) -like '*(1)*') 'WA01 transfer stopped when splitting the pane'
    Wait-Review { @(Get-Wa01Queue).Count -eq 0 } 'WA01 split pane inherited the other pane batch' 10
    Invoke-Button TerminalPaneSelect1
    Wait-Review { (Get-Label FileTarget) -like '*w3-one · 1*' } 'WA01 original pane not focused after split'
    Assert-View ((Get-Wa01Field (Get-Wa01Summary).Help 'batch_id') -eq $switchBatch) 'WA01 batch changed after split'
    Open-FixtureHost 1
    $twoTerminal = Read-PtyId 'w3-two'
    Invoke-Button TerminalTab
    Wait-Review { (Get-Label FileTarget) -like '*w3-two*' } 'WA01 file panel did not follow new host'
    Wait-Ui 300
    Assert-View ((Get-Label FilesToggle) -like '*(1)*') "WA01 transfer count lost on another host: $(Get-Label FilesToggle)"
    Assert-View (@(Get-Wa01Queue).Count -eq 0) 'WA01 new host pane inherited another pane batch'
    Wait-Review { $null -ne (Get-Control TerminalSessionTab1) } 'WA01 original tab control missing' 15
    (Get-Control TerminalSessionTab1).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 900
    Wait-Review { (Get-Label FileTarget) -like '*w3-one · 1*' } 'WA01 did not return to original tab'
    Assert-View ((Get-Wa01Field (Get-Wa01Summary).Help 'batch_id') -eq $switchBatch) 'WA01 batch changed after tab switch'
    Wait-Wa01SummaryState 'Finished' 90
    Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/$switchName" $switchHash 'WA01 switch upload'
    [void](Check-RemoteSftp 'w3-two' "test ! -e '$remoteRoot/$switchName'")
    Write-Host 'PASS WA01 split/host switch during active transfer stayed on the original pane and connection'

    Wait-FileRemoteDirectory $remoteRoot
    Wait-FileLocalDirectory $sourceDir
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileLocalList $names
    Wait-Review { (Get-Control FileUpload).Current.IsEnabled } 'WA01 upload action disabled'
    $loginBefore = Sftp-LoginCounts
    Invoke-Button FileUpload

    Wait-Review { (Get-Wa01Summary) -and (Find-Wa01Row 'file' '02-big.bin') } 'WA01 batch rows missing' 20
    $summary0 = Get-Wa01Summary
    $batchId = Get-Wa01Field $summary0.Help 'batch_id'
    Assert-View ($batchId -match '^[a-f0-9-]{36}$') "WA01 no batch id: $($summary0.Help)"
    Assert-View ((Get-Wa01Field $summary0.Help 'host') -eq 'w3-one') 'WA01 summary host'
    Assert-View ((Get-Wa01Field $summary0.Help 'terminal') -eq $terminalId) 'WA01 summary terminal'
    Assert-View ((Get-Wa01Field $summary0.Help 'pane') -like 'w3-one*') 'WA01 summary pane'
    $uploadIds = @{}
    foreach ($name in $names) {
        $row = Find-Wa01Row 'file' $name
        Assert-View ($null -ne $row) "WA01 missing row $name"
        $uploadIds[$name] = Get-Wa01Field $row.Help 'transfer_id'
        Assert-View ($uploadIds[$name] -match '^[a-f0-9-]{36}$') "WA01 transfer id for $name"
        Assert-View ((Get-Wa01Field $row.Help 'resume') -eq 'true') "WA01 new daemon marks $name resume-capable"
    }
    Assert-View (($uploadIds.Values | Select-Object -Unique).Count -eq $names.Count) 'WA01 per-file ids are not unique'

    # Wait until file 01 is published and file 02 has moved real bytes.
    Wait-Review {
        $done = Find-Wa01Row 'file' '01-done.txt'
        $second = Find-Wa01Row 'file' '02-big.bin'
        $done -and $second -and (Get-Wa01Field $done.Help 'state') -eq 'Done' -and
        (Get-Wa01Field $second.Help 'state') -in @('Transferring', 'Resuming') -and
        (Get-Wa01Bytes $second.Help) -gt 10000
    } "WA01 upload did not reach file 02 (status=[$(Get-Label FileStatus)])" 60

    # First interruption at file 02.
    Invoke-Button FileCancel
    Wait-Review { (Get-Label FileStatus) -like '*传输已停止*' } "WA01 first cancel not acknowledged: $(Get-Label FileStatus)"
    Wait-Wa01RowState 'file' '02-big.bin' @('Cancelled') 30
    Wait-Wa01RowState 'file' '03-tail.bin' @('Waiting') 15
    Assert-View ((Get-Wa01Field (Find-Wa01Row 'file' '01-done.txt').Help 'state') -eq 'Done') 'WA01 file 01 not done before interruption'
    Assert-View ((Get-Wa01Field (Find-Wa01Row 'file' '04-zero.bin').Help 'state') -eq 'Waiting') 'WA01 file 04 should still wait'
    $id02 = $uploadIds['02-big.bin']
    Assert-View ((Get-Wa01Field (Find-Wa01Row 'file' '02-big.bin').Help 'transfer_id') -eq $id02) 'WA01 file 02 id changed on first cancel'
    $partialPath = "$remoteRoot/.agent2ssh-$id02.resume.part"
    $partial1 = Wait-SettledRemoteFileSize 'w3-one' $partialPath
    Assert-View ($partial1 -gt 0 -and $partial1 -lt $sizes[1]) "WA01 partial size $partial1"
    [void](Check-RemoteSftp 'w3-one' "test ! -e '$remoteRoot/02-big.bin'")
    Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/01-done.txt" $hashes['01-done.txt'] 'WA01 done file'
    Wait-Review { (Get-Control FileResume) -and !(Get-Control FileResume).Current.IsOffscreen } 'WA01 continue not offered after first cancel'

    # Change the already-completed source file: a continue must not write it again.
    [IO.File]::WriteAllBytes((Join-Path $sourceDir '01-done.txt'), [byte[]]::new(1024))

    # Continue file 02 from its partial, then interrupt a second time.
    Invoke-Button FileResume
    Wait-Review {
        $row = Find-Wa01Row 'file' '02-big.bin'
        $row -and (Get-Wa01Field $row.Help 'state') -in @('Resuming', 'Transferring') -and
        (Get-Wa01Bytes $row.Help) -gt ($partial1 + 40000)
    } "WA01 resumed file 02 did not progress (status=[$(Get-Label FileStatus)])" 60
    Assert-View ((Get-Wa01Field (Find-Wa01Row 'file' '02-big.bin').Help 'transfer_id') -eq $id02) 'WA01 continue changed file 02 id'
    Invoke-Button FileCancel
    Wait-Review { (Get-Label FileStatus) -like '*传输已停止*' } "WA01 second cancel not acknowledged: $(Get-Label FileStatus)"
    Wait-Wa01RowState 'file' '02-big.bin' @('Cancelled') 30
    Wait-Wa01RowState 'file' '03-tail.bin' @('Waiting') 15
    Wait-Wa01RowState 'file' '04-zero.bin' @('Waiting') 15
    Wait-Wa01RowState 'file' '05-last.bin' @('Waiting') 15
    $rowSecond = Find-Wa01Row 'file' '02-big.bin'
    Assert-View ((Get-Wa01Field $rowSecond.Help 'transfer_id') -eq $id02) 'WA01 second continue lost file 02 id'
    Assert-View ((Get-Wa01Field $rowSecond.Help 'resumed_from') -eq "$partial1") 'WA01 second continue lost resumed_from'
    $partial2 = Wait-SettledRemoteFileSize 'w3-one' $partialPath
    Assert-View ($partial2 -gt $partial1) "WA01 second partial $partial2 not beyond $partial1"
    Assert-View ($partial2 -lt $sizes[1]) "WA01 second partial reached full size $partial2"
    [void](Check-RemoteSftp 'w3-one' "test ! -e '$remoteRoot/02-big.bin'")
    Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/01-done.txt" $hashes['01-done.txt'] 'WA01 completed file after continues'
    Wait-Review { (Get-Control FileResume) -and !(Get-Control FileResume).Current.IsOffscreen } 'WA01 continue not offered after second cancel'

    # Third attempt completes file 02 and then runs the still-waiting files 03..05.
    Invoke-Button FileResume
    Wait-Wa01SummaryState 'Finished' 120
    Wait-Review { (Get-Label FileStatus) -like '*继续完成*' } "WA01 final continue status: $(Get-Label FileStatus)"
    $status = Get-Label FileStatus
    Write-Host "WA01 final continue status: $status"
    Assert-View ($status -like '*继续*' -and $status -notlike '*无法续传*') "WA01 final continue wording: $status"
    foreach ($name in $names) {
        $row = Find-Wa01Row 'file' $name
        Assert-View ($null -ne $row -and (Get-Wa01Field $row.Help 'state') -eq 'Done') "WA01 $name not done"
        Assert-View ((Get-Wa01Field $row.Help 'transfer_id') -eq $uploadIds[$name]) "WA01 $name id changed by continue"
    }
    $final02 = Find-Wa01Row 'file' '02-big.bin'
    Assert-View ((Get-Wa01Field $final02.Help 'resumed_from') -eq "$partial2") 'WA01 resumed_from not preserved'
    Assert-View ((Get-Wa01Field $final02.Help 'total') -eq "$($sizes[1])") 'WA01 file 02 total size'
    Assert-View ((Get-Wa01Field $final02.Help 'bytes') -eq "$($sizes[1])") 'WA01 file 02 byte count'
    Assert-View ((Get-Wa01Field (Get-Wa01Summary).Help 'batch_id') -eq $batchId) 'WA01 batch id changed across continues'

    Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/01-done.txt" $hashes['01-done.txt'] 'WA01 completed file was rewritten'
    foreach ($name in @('02-big.bin', '03-tail.bin', '05-last.bin')) {
        Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/$name" $hashes[$name] 'WA01 upload result'
    }
    Assert-View ((Check-RemoteSftp 'w3-one' "wc -c < '$remoteRoot/04-zero.bin'").Trim() -eq '0') 'WA01 zero-byte upload size'
    $staging = (Check-RemoteSftp 'w3-one' "ls -A '$remoteRoot' | grep -c '^\.agent2ssh-' || true").Trim()
    Assert-View ($staging -eq '0') "WA01 upload left staging files: $staging"
    [void](Check-RemoteSftp 'w3-two' "test ! -e '$remoteRoot/02-big.bin'")

    $loginAfter = Sftp-LoginCounts
    Assert-View ((Get-Wa01LoginA $loginAfter) -eq (Get-Wa01LoginA $loginBefore)) "WA01 upload added an SSH login: $loginBefore -> $loginAfter"
    Assert-View ((Get-Wa01LoginB $loginAfter) -eq (Get-Wa01LoginB $loginBefore)) "WA01 upload added an SSH login on the other host: $loginBefore -> $loginAfter"
    Write-Host 'PASS WA01 multi-file upload: five files, two interrupts, same transfer ids, done file not rewritten, sha256 verified'

    # ---- Multi-file download with one interruption (file 02) and a completed file kept ----
    Wait-FileRemoteDirectory $remoteRoot
    Wait-FileLocalDirectory $downDir
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    $downNames = @('01-done.txt', '02-big.bin', '03-tail.bin', '04-zero.bin')
    Select-FileRows FileRemoteList $downNames
    Wait-Review { (Get-Control FileDownload).Current.IsEnabled } 'WA01 download action disabled'
    Invoke-Button FileDownload
    Wait-Review { (Get-Wa01Summary) -and (Find-Wa01Row 'file' '02-big.bin') } 'WA01 download rows missing' 20
    $downloadBatch = Get-Wa01Field (Get-Wa01Summary).Help 'batch_id'
    Assert-View ($downloadBatch -ne $batchId) 'WA01 download reused upload batch id'
    Wait-Review {
        $done = Find-Wa01Row 'file' '01-done.txt'
        $second = Find-Wa01Row 'file' '02-big.bin'
        $done -and $second -and (Get-Wa01Field $done.Help 'state') -eq 'Done' -and
        (Get-Wa01Field $second.Help 'state') -in @('Transferring', 'Resuming') -and
        (Get-Wa01Bytes $second.Help) -gt 20000
    } "WA01 download did not reach file 02 (status=[$(Get-Label FileStatus)])" 60
    $downloadId02 = Get-Wa01Field (Find-Wa01Row 'file' '02-big.bin').Help 'transfer_id'
    Invoke-Button FileCancel
    Wait-Review { (Get-Label FileStatus) -like '*传输已停止*' } "WA01 download cancel not acknowledged: $(Get-Label FileStatus)"
    Wait-Wa01RowState 'file' '02-big.bin' @('Cancelled') 30
    Wait-Wa01RowState 'file' '03-tail.bin' @('Waiting') 15
    $localPartial = Join-Path $downDir ".agent2ssh-$downloadId02.resume.part"
    Assert-View (Test-Path -LiteralPath $localPartial) 'WA01 download partial missing after cancel'
    $downPartial = Wait-SettledFileSize $localPartial
    Assert-View ($downPartial -gt 0 -and $downPartial -lt $sizes[1]) "WA01 download partial size $downPartial"
    Assert-View (!(Test-Path -LiteralPath (Join-Path $downDir '02-big.bin'))) 'WA01 download published formal target early'
    # Modify the already-downloaded remote source; the done local copy must not be replaced.
    [void](Check-RemoteSftp 'w3-one' "printf 'changed-after-download-done' > '$remoteRoot/01-done.txt'")
    Wait-Review { (Get-Control FileResume) -and !(Get-Control FileResume).Current.IsOffscreen } 'WA01 download continue not offered'
    Invoke-Button FileResume
    Wait-Review {
        $row = Find-Wa01Row 'file' '02-big.bin'
        $row -and (Get-Wa01Field $row.Help 'state') -in @('Resuming', 'Transferring') -and
        (Get-Wa01Bytes $row.Help) -gt ($downPartial + 20000)
    } "WA01 download continue did not progress (status=[$(Get-Label FileStatus)])" 60
    Wait-Wa01SummaryState 'Finished' 120
    Assert-View ((Get-Wa01Field (Find-Wa01Row 'file' '02-big.bin').Help 'transfer_id') -eq $downloadId02) 'WA01 download continue changed id'
    Assert-View ((Get-Wa01Field (Find-Wa01Row 'file' '02-big.bin').Help 'resumed_from') -eq "$downPartial") 'WA01 download resumed_from lost'
    Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/02-big.bin" $hashes['02-big.bin'] 'WA01 source sanity'
    Assert-View ((Get-Wa01LocalHash (Join-Path $downDir '01-done.txt')) -eq $hashes['01-done.txt']) 'WA01 completed download was rewritten'
    Assert-View ((Get-Wa01LocalHash (Join-Path $downDir '02-big.bin')) -eq $hashes['02-big.bin']) 'WA01 resumed download hash'
    Assert-View ((Get-Wa01LocalHash (Join-Path $downDir '03-tail.bin')) -eq $hashes['03-tail.bin']) 'WA01 download file 03 hash'
    Assert-View ((Get-Item -LiteralPath (Join-Path $downDir '04-zero.bin')).Length -eq 0) 'WA01 zero-byte download'
    $left = @(Get-ChildItem -LiteralPath $downDir -Filter '.agent2ssh-*' -Force -ErrorAction SilentlyContinue)
    Assert-View ($left.Count -eq 0) "WA01 download left staging: $($left.Name -join ',')"
    Write-Host "PASS WA01 multi-file download: four files, interrupted file 02 reused id $downloadId02 from $downPartial bytes, done file untouched"

    Test-Wa01SourceChange $terminalId $work $remoteRoot $suffix
    Test-Wa01Conflict $terminalId $work $remoteRoot
    Test-Wa01Directories $work $remoteRoot
}

function Test-Wa01SourceChange([string]$terminalId, [string]$work, [string]$remoteRoot, [string]$suffix) {
    $dir = Join-Path $work 'wa01-changed'
    [void](New-Item -ItemType Directory -Force -Path $dir)
    $name = "changed-$suffix.bin"
    $path = Join-Path $dir $name
    $bytes = [byte[]]::new(800000)
    [Random]::new(71).NextBytes($bytes)
    [IO.File]::WriteAllBytes($path, $bytes)

    Wait-FileRemoteDirectory $remoteRoot
    Wait-FileLocalDirectory $dir
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileLocalList @($name)
    Wait-Review { (Get-Control FileUpload).Current.IsEnabled } 'WA01 changed source upload disabled'
    Invoke-Button FileUpload
    Wait-Review {
        $row = Find-Wa01Row 'file' $name
        $row -and (Get-Wa01Field $row.Help 'state') -in @('Transferring', 'Resuming') -and
        (Get-Wa01Bytes $row.Help) -gt 20000
    } "WA01 changed source did not start (status=[$(Get-Label FileStatus)])" 60
    $oldId = Get-Wa01Field (Find-Wa01Row 'file' $name).Help 'transfer_id'
    Invoke-Button FileCancel
    Wait-Review { (Get-Label FileStatus) -like '*传输已停止*' } 'WA01 changed source cancel'
    Wait-Wa01RowState 'file' $name @('Cancelled') 30
    $partial = "$remoteRoot/.agent2ssh-$oldId.resume.part"
    $partialBefore = [long](Check-RemoteSftp 'w3-one' "wc -c < '$partial'").Trim()
    Assert-View ($partialBefore -gt 0) 'WA01 changed source partial missing'

    # Append a byte and move the mtime: the daemon's resume metadata must reject it.
    $stream = [IO.File]::Open($path, [IO.FileMode]::Append, [IO.FileAccess]::Write)
    try { $stream.WriteByte(0x5A) } finally { $stream.Dispose() }
    (Get-Item -LiteralPath $path).LastWriteTimeUtc = [DateTime]::UtcNow.AddSeconds(5)
    $newHash = Get-Wa01LocalHash $path

    Invoke-Button FileResume
    Wait-Wa01RowState 'file' $name @('RestartRequired') 60
    $rejected = Find-Wa01Row 'file' $name
    Assert-View ((Get-Wa01Field $rejected.Help 'reason') -like '*resume_rejected*') "WA01 source change reason: $($rejected.Help)"
    Assert-View ((Get-Label FileStatus) -like '*需重新开始*') "WA01 source change status: $(Get-Label FileStatus)"
    Assert-View ($null -ne (Get-Control FileRestart) -and !(Get-Control FileRestart).Current.IsOffscreen) 'WA01 restart not offered'
    Assert-View (!(Get-Control FileResume) -or (Get-Control FileResume).Current.IsOffscreen) 'WA01 continue shown for refused row'
    [void](Check-RemoteSftp 'w3-one' "test ! -e '$remoteRoot/$name'")
    $partialAfter = [long](Check-RemoteSftp 'w3-one' "wc -c < '$partial'").Trim()
    Assert-View ($partialAfter -eq $partialBefore) 'WA01 rejection changed the partial'

    Invoke-Button FileRestart
    Wait-Wa01SummaryState 'Finished' 90
    $done = Find-Wa01Row 'file' $name
    Assert-View ((Get-Wa01Field $done.Help 'state') -eq 'Done') 'WA01 restarted file not done'
    $newId = Get-Wa01Field $done.Help 'transfer_id'
    Assert-View ($newId -ne $oldId -and $newId -match '^[a-f0-9-]{36}$') 'WA01 restart did not mint a new id'
    Assert-View ((Get-Wa01Field $done.Help 'resumed_from') -in @('-', '0')) "WA01 restart reported a resume offset: $($done.Help)"
    Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/$name" $newHash 'WA01 restarted source content'
    Write-Host "PASS WA01 changed source refused (resume_rejected), restart used new transfer id $newId and copied the new content"
}

function Test-Wa01Conflict([string]$terminalId, [string]$work, [string]$remoteRoot) {
    $seedDir = Join-Path $work 'wa01-seed'
    $srcDir = Join-Path $work 'wa01-conflict'
    [void](New-Item -ItemType Directory -Force -Path $seedDir, $srcDir)
    $name = 'conflict.bin'
    $remotePath = "$remoteRoot/$name"
    $seedPath = Join-Path $seedDir $name
    [IO.File]::WriteAllText($seedPath, 'seed-before-conflict')
    $seedId = [Guid]::NewGuid()
    [void](Resume-Api "sftp/terminal/$terminalId" @{ operation = 'upload'; path = $remotePath
        local_path = $seedPath; transfer_id = $seedId; replace = $false; resume = $true } 'Post')
    $seedHash = Get-Wa01LocalHash $seedPath
    Assert-Wa01RemoteHash 'w3-one' $remotePath $seedHash 'WA01 conflict seed'

    $local = Join-Path $srcDir $name
    $bytes = [byte[]]::new(800000)
    [Random]::new(79).NextBytes($bytes)
    [IO.File]::WriteAllBytes($local, $bytes)
    $localHash = Get-Wa01LocalHash $local

    Wait-FileRemoteDirectory $remoteRoot
    Wait-FileLocalDirectory $srcDir
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileLocalList @($name)
    Wait-Review { (Get-Control FileUpload).Current.IsEnabled } 'WA01 conflict upload disabled'
    Invoke-Button FileUpload
    Wait-Review { $null -ne (Get-Control PrimaryButton) } 'WA01 replace confirmation missing' 10
    Submit-FileDialog
    Wait-Review {
        $row = Find-Wa01Row 'file' $name
        $row -and (Get-Wa01Field $row.Help 'state') -in @('Transferring', 'Resuming') -and
        (Get-Wa01Bytes $row.Help) -gt 20000
    } "WA01 conflict upload did not start (status=[$(Get-Label FileStatus)])" 60
    $row0 = Find-Wa01Row 'file' $name
    Assert-View ((Get-Wa01Field $row0.Help 'replace') -eq 'true') 'WA01 replacement decision not frozen'
    $oldId = Get-Wa01Field $row0.Help 'transfer_id'
    Invoke-Button FileCancel
    Wait-Review { (Get-Label FileStatus) -like '*传输已停止*' } 'WA01 conflict cancel'
    Wait-Wa01RowState 'file' $name @('Cancelled') 30
    Assert-Wa01RemoteHash 'w3-one' $remotePath $seedHash 'WA01 seed target changed during partial'
    $partial = "$remoteRoot/.agent2ssh-$oldId.resume.part"
    $partialBefore = [long](Check-RemoteSftp 'w3-one' "wc -c < '$partial'").Trim()

    # Another writer changes the destination while the partial exists.
    [void](Check-RemoteSftp 'w3-one' "printf 'external-change' > '$remotePath'")
    $externalHash = ((Check-RemoteSftp 'w3-one' "sha256sum '$remotePath'") -split '\s+')[0].ToLowerInvariant()

    Invoke-Button FileResume
    Wait-Wa01RowState 'file' $name @('RestartRequired') 60
    $rejected = Find-Wa01Row 'file' $name
    Assert-View ((Get-Wa01Field $rejected.Help 'reason') -like '*resume_rejected*') "WA01 conflict reason: $($rejected.Help)"
    Assert-View ((Get-Label FileStatus) -like '*需重新开始*') "WA01 conflict status: $(Get-Label FileStatus)"
    Assert-Wa01RemoteHash 'w3-one' $remotePath $externalHash 'WA01 conflict overwrote the external target'
    Assert-View (([long](Check-RemoteSftp 'w3-one' "wc -c < '$partial'").Trim()) -eq $partialBefore) 'WA01 conflict rejection changed partial'
    Assert-View ($null -ne (Get-Control FileRestart) -and !(Get-Control FileRestart).Current.IsOffscreen) 'WA01 conflict restart not offered'

    Invoke-Button FileRestart
    Wait-Wa01SummaryState 'Finished' 90
    $done = Find-Wa01Row 'file' $name
    Assert-View ((Get-Wa01Field $done.Help 'state') -eq 'Done') 'WA01 conflict restart not done'
    $newId = Get-Wa01Field $done.Help 'transfer_id'
    Assert-View ($newId -ne $oldId) 'WA01 conflict restart reused old id'
    Assert-View ((Get-Wa01Field $done.Help 'replace') -eq 'true') 'WA01 conflict restart lost replace policy'
    Assert-Wa01RemoteHash 'w3-one' $remotePath $localHash 'WA01 conflict restarted content'
    Write-Host "PASS WA01 destination conflict refused with resume_rejected, external target kept, explicit restart $oldId -> $newId replaced it"
}

function Test-Wa01Directories([string]$work, [string]$remoteRoot) {
    $treeName = 'wa01-tree'
    $tree = Join-Path $work $treeName
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $tree 'dirA'), (Join-Path $tree 'dirB'),
        (Join-Path $tree 'empty'), (Join-Path $tree 'nested\empty2'))
    $a = [byte[]]::new(40000); [Random]::new(81).NextBytes($a)
    $b = [byte[]]::new(50000); [Random]::new(82).NextBytes($b)
    [IO.File]::WriteAllBytes((Join-Path $tree 'dirA\same.txt'), $a)
    [IO.File]::WriteAllBytes((Join-Path $tree 'dirB\same.txt'), $b)
    [IO.File]::WriteAllText((Join-Path $tree 'root.txt'), 'wa01 root')
    [IO.File]::WriteAllBytes((Join-Path $tree 'zero.bin'), [byte[]]::new(0))
    $hashA = Get-Wa01LocalHash (Join-Path $tree 'dirA\same.txt')
    $hashB = Get-Wa01LocalHash (Join-Path $tree 'dirB\same.txt')
    $hashRoot = Get-Wa01LocalHash (Join-Path $tree 'root.txt')
    Assert-View ($hashA -ne $hashB) 'WA01 same-named fixtures must differ'

    Wait-FileRemoteDirectory $remoteRoot
    Wait-FileLocalDirectory $work
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileLocalList @($treeName)
    Wait-Review { (Get-Control FileUpload).Current.IsEnabled } 'WA01 tree upload disabled'
    Invoke-Button FileUpload
    Wait-Wa01SummaryState 'Finished' 90
    Assert-View ((Get-Label FileStatus) -like '*上传完成*') "WA01 tree upload status: $(Get-Label FileStatus)"
    Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/$treeName/dirA/same.txt" $hashA 'WA01 tree dirA'
    Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/$treeName/dirB/same.txt" $hashB 'WA01 tree dirB'
    Assert-Wa01RemoteHash 'w3-one' "$remoteRoot/$treeName/root.txt" $hashRoot 'WA01 tree root'
    [void](Check-RemoteSftp 'w3-one' "test -d '$remoteRoot/$treeName/empty' && test -d '$remoteRoot/$treeName/nested/empty2'")
    Assert-View ((Check-RemoteSftp 'w3-one' "wc -c < '$remoteRoot/$treeName/zero.bin'").Trim() -eq '0') 'WA01 tree zero file'

    $down = Join-Path $work 'wa01-tree-down'
    [void](New-Item -ItemType Directory -Force -Path $down)
    Wait-FileRemoteDirectory $remoteRoot
    Wait-FileLocalDirectory $down
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileRemoteList @($treeName)
    Wait-Review { (Get-Control FileDownload).Current.IsEnabled } 'WA01 tree download disabled'
    Invoke-Button FileDownload
    Wait-Wa01SummaryState 'Finished' 90
    Assert-View ((Get-Label FileStatus) -like '*下载完成*') "WA01 tree download status: $(Get-Label FileStatus)"
    Assert-View ((Get-Wa01LocalHash (Join-Path $down "$treeName\dirA\same.txt")) -eq $hashA) 'WA01 tree download dirA'
    Assert-View ((Get-Wa01LocalHash (Join-Path $down "$treeName\dirB\same.txt")) -eq $hashB) 'WA01 tree download dirB'
    Assert-View ((Get-Wa01LocalHash (Join-Path $down "$treeName\root.txt")) -eq $hashRoot) 'WA01 tree download root'
    Assert-View (Test-Path -LiteralPath (Join-Path $down "$treeName\empty") -PathType Container) 'WA01 tree empty dir'
    Assert-View (Test-Path -LiteralPath (Join-Path $down "$treeName\nested\empty2") -PathType Container) 'WA01 tree nested empty dir'
    Assert-View ((Get-Item -LiteralPath (Join-Path $down "$treeName\zero.bin")).Length -eq 0) 'WA01 tree downloaded zero file'
    Assert-View (@(Get-ChildItem -LiteralPath $down -Filter '.agent2ssh-*' -Force -ErrorAction SilentlyContinue).Count -eq 0) 'WA01 tree download left staging'

    # Directory planning (listing) failure: an unreadable remote subdirectory creates no fake files.
    $lockedTop = "$remoteRoot/wa01-locked"
    [void](Check-RemoteSftp 'w3-one' "mkdir -p '$lockedTop/open' '$lockedTop/locked' && printf 'locked-a' > '$lockedTop/open/a.txt' && printf 'locked-b' > '$lockedTop/locked/b.txt' && chmod 000 '$lockedTop/locked'")
    $lockedDown = Join-Path $work 'wa01-locked-down'
    [void](New-Item -ItemType Directory -Force -Path $lockedDown)
    Wait-FileRemoteDirectory $remoteRoot
    Wait-FileLocalDirectory $lockedDown
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileRemoteList @('wa01-locked')
    Invoke-Button FileDownload
    Wait-Wa01RowState 'directory' 'wa01-locked' @('Failed') 60
    Assert-View ((Get-Label FileStatus) -like '*目录读取失败*') "WA01 plan failure status: $(Get-Label FileStatus)"
    $fileRows = @(Get-Wa01Queue | Where-Object { (Get-Wa01Field $_.Help 'kind') -eq 'file' })
    Assert-View ($fileRows.Count -eq 0) 'WA01 directory plan failure created fake file rows'
    [void](Check-RemoteSftp 'w3-one' "chmod 755 '$lockedTop/locked'")
    Invoke-Button FileResume
    Wait-Wa01SummaryState 'Finished' 90
    Assert-View ([IO.File]::ReadAllText((Join-Path $lockedDown 'wa01-locked\open\a.txt')) -ceq 'locked-a') 'WA01 planned file a'
    Assert-View ([IO.File]::ReadAllText((Join-Path $lockedDown 'wa01-locked\locked\b.txt')) -ceq 'locked-b') 'WA01 planned file b'

    # Directory creation failure: read-only remote parent, retry after the parent becomes writable.
    $readOnly = "$remoteRoot/wa01-readonly"
    [void](Check-RemoteSftp 'w3-one' "mkdir -p '$readOnly' && chmod 555 '$readOnly'")
    $failTree = 'wa01-failtree'
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $work "$failTree\sub"))
    [IO.File]::WriteAllText((Join-Path $work "$failTree\sub\child.txt"), 'wa01 child')
    Wait-FileRemoteDirectory $readOnly
    Wait-FileLocalDirectory $work
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileLocalList @($failTree)
    Invoke-Button FileUpload
    Wait-Wa01RowState 'directory' $failTree @('Failed') 60
    Assert-View ((Get-Label FileStatus) -like '*目录创建失败*') "WA01 mkdir failure status: $(Get-Label FileStatus)"
    $waiting = @(Get-Wa01Queue | Where-Object {
        (Get-Wa01Field $_.Help 'kind') -eq 'file' -and (Get-Wa01Field $_.Help 'state') -eq 'Waiting'
    })
    Assert-View ($waiting.Count -ge 1) 'WA01 mkdir failure dropped waiting file rows'
    [void](Check-RemoteSftp 'w3-one' "test ! -e '$readOnly/$failTree'")
    [void](Check-RemoteSftp 'w3-one' "chmod 755 '$readOnly'")
    Wait-Review { (Get-Control FileResume) -and !(Get-Control FileResume).Current.IsOffscreen } 'WA01 retry after mkdir failure not offered'
    Invoke-Button FileResume
    Wait-Wa01SummaryState 'Finished' 90
    Assert-View ((Check-RemoteSftp 'w3-one' "cat '$readOnly/$failTree/sub/child.txt'") -ceq 'wa01 child') 'WA01 retried directory content'
    Write-Host 'PASS WA01 recursive directories: same-named children separated, empty dirs and zero byte, plan and mkdir failure retried'
}

function Test-ResumeNonZero {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    if (!(Test-Path -LiteralPath $tokenPath)) { throw 'WR: daemon token never appeared' }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get') {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = 60; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 5 -Compress) }
        Invoke-RestMethod @q
    }

    Show-FixtureHosts
    Wait-Review { $null -ne (Get-Control HostList) } 'WR: host list'
    Wait-Ui 800
    $row = $null
    for ($i = 0; $i -lt 60; $i++) {
        $row = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like 'w3-one*' } | Select-Object -First 1
        if ($row) { break }
        Start-Sleep -Milliseconds 200
    }
    Assert-View ($null -ne $row) 'WR: w3-one row'
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'WR: open action'
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'WR: terminal'
    Invoke-Button ActivityTab
    $terminalId = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab
    Write-Host "WR terminal=$terminalId"

    # A source big enough that the slow sftp fixture gives us time to interrupt it.
    $size = 600000
    $work = Join-Path ([IO.Path]::GetFullPath($env:AGENT2SSH_CONFIG_DIR)) 'wr-resume'
    [void](New-Item -ItemType Directory -Force -Path $work)
    $src = Join-Path $work 'src.bin'
    $bytes = [byte[]]::new($size)
    [Random]::new(23).NextBytes($bytes)
    [IO.File]::WriteAllBytes($src, $bytes)
    $srcHash = (Get-FileHash -LiteralPath $src).Hash.ToLowerInvariant()
    $remoteName = "wr-resume-$([Guid]::NewGuid().ToString('N').Substring(0,8)).bin"
    $remotePath = "/tmp/$remoteName"

    # Seed the remote through the terminal's own attachment (upload also runs in resume mode now).
    $up = [Guid]::NewGuid().ToString()
    [void](Api "sftp/terminal/$terminalId" @{ operation = 'upload'; path = $remotePath
        local_path = $src; transfer_id = $up; resume = $true; replace = $false } 'Post')
    $entry = (Api "sftp/terminal/$terminalId" @{ operation = 'list'; path = '/tmp' } 'Post').entries |
        Where-Object { $_.name -eq $remoteName } | Select-Object -First 1
    Assert-View ($entry.size -eq $size) "WR: remote seed size $($entry.size)"
    Write-Host "WR seed ok size=$($entry.size) sha=$srcHash"

    # First download through the product UI, cancelled part-way.
    $dest = Join-Path $work $remoteName
    if (Test-Path -LiteralPath $dest) { [IO.File]::Delete($dest) }
    # The file panel is a layout region and can start collapsed; open it before using its fields.
    Ensure-FilePanel
    Wait-Ui 600
    Set-FileField FileRemotePath '/tmp'
    Invoke-Button FileRemoteGo
    Wait-Ui 900
    Set-FileField FileLocalPath $work
    Invoke-Button FileLocalGo
    Wait-Review { $null -ne (Get-Control FileLocalList) } 'WR: local list'
    Select-FileEntry FileRemoteList $remoteName
    Wait-Ui 300
    Wait-Review { (Get-Control FileDownload).Current.IsEnabled } 'WR: download action'
    Invoke-Button FileDownload
    # Cancel as soon as bytes exist. The partial only lives during the transfer, so waiting for
    # a size threshold risks missing it entirely on a fast link.
    $partial = $null
    for ($i = 0; $i -lt 120; $i++) {
        Start-Sleep -Milliseconds 30
        $all = @(Get-ChildItem -LiteralPath $work -Force -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        $p = Get-ChildItem -LiteralPath $work -Filter '*.part' -Force -ErrorAction SilentlyContinue |
            Sort-Object Length -Descending | Select-Object -First 1
        if ($p) { $partial = $p; break }
        if ($i -eq 60) { Write-Host "WR poll $i files=[$($all -join ',')] status=[$(Get-Label FileStatus)]" }
    }
    Assert-View ($null -ne $partial) 'WR: no partial appeared, so the transfer never started in resume mode'
    $partialBefore = $partial.Length
    Write-Host "WR partial at cancel: $partialBefore bytes"
    Invoke-Button FileCancel
    Wait-Ui 1200
    $partialAfter = if (Test-Path -LiteralPath $partial.FullName) { (Get-Item -LiteralPath $partial.FullName).Length } else { 0 }
    Write-Host "WR partial after cancel: $partialAfter bytes"
    Assert-View ($partialAfter -gt 0) 'WR: cancel deleted the partial, so a continue cannot resume'

    # Continue through the product's own button.
    $resumeBtn = Get-Control FileResume
    Write-Host "WR resume btn exists=$($null -ne $resumeBtn) visible=$(if($resumeBtn){$resumeBtn.Current.IsOffscreen}) status=[$(Get-Label FileStatus)]"
    Wait-Review { (Get-Control FileResume) -and !(Get-Control FileResume).Current.IsOffscreen } 'WR: continue button did not appear'
    Invoke-Button FileResume
    Wait-Review { (Get-Label FileStatus) -like '*继续完成*' } "WR: continue did not finish: $(Get-Label FileStatus)" 90
    $status = Get-Label FileStatus
    Write-Host "WR continue status: $status"

    # The status must name a non-zero offset, not just "done".
    Assert-View ($status -like '*继续*') "WR: status did not report a resumed offset: $status"
    Assert-View ($status -notlike '*无法续传*') "WR: the client fell back to a full transfer: $status"

    Assert-View (Test-Path -LiteralPath $dest) 'WR: destination missing after continue'
    $hash = (Get-FileHash -LiteralPath $dest).Hash.ToLowerInvariant()
    Assert-View ($hash -eq $srcHash) "WR: hash mismatch after resume ($hash vs $srcHash)"
    $left = Get-ChildItem -LiteralPath $work -Filter '.agent2ssh-*' -Force -ErrorAction SilentlyContinue
    Assert-View ($left.Count -eq 0) "WR: resume left staging files: $($left.Name -join ',')"
    Write-Host 'WR PASS resume continued from a non-zero offset, hash matched and no staging was left'

    Test-Wa01BatchResume $terminalId $work
}
