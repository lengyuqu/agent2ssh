# WR01/WR02 acceptance: a real interruption must resume from a non-zero offset.
# This drives the product's own code path (TransferFiles → CopyFile) rather than the API, so
# it proves the client reuses the transfer id and reports the offset the daemon returned.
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
    # The file panel is a layout region and starts collapsed; open it before using its fields.
    if (!(Get-Control FileRemotePath)) { Invoke-Button FilesToggle }
    Wait-Review { $null -ne (Get-Control FileRemotePath) } 'WR: file panel did not open'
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
    Wait-Review { (Get-Label FileStatus) -like '*完成*' } "WR: continue did not finish: $(Get-Label FileStatus)" 90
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
}
