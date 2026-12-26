# WA01 fault fixture: lost POST response must be reconciled without a second write, and a
# daemon whose /health does not declare sftp.terminal.resume must not be sent a resume field.

function Get-Wa01FaultHash([string]$path) {
    (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant()
}

function Wa01-ProxyCall([string]$op, $body) {
    $payload = @{ op = $op }
    if ($body) { foreach ($key in $body.Keys) { $payload[$key] = $body[$key] } }
    Invoke-RestMethod -Uri "$script:wa01FaultProxyCtrl/$op" -Method Post -NoProxy -TimeoutSec 5 `
        -ContentType 'application/json' -Body ($payload | ConvertTo-Json -Depth 8 -Compress)
}

function Wa01-ProxyRequests {
    @((Invoke-RestMethod -Uri "$script:wa01FaultProxyCtrl/stats" -NoProxy -TimeoutSec 5).requests)
}

function Test-Wa01ResumeFault {
    Assert-Fixture
    if (!$script:wa01FaultProxyCtrl) { throw 'WA01 fault proxy was not started' }
    $work = Join-Path ([IO.Path]::GetFullPath($env:AGENT2SSH_CONFIG_DIR)) 'wa01-fault'
    [void](New-Item -ItemType Directory -Force -Path $work)
    $lossName = 'wa01-loss.bin'
    $oldName = 'wa01-old.bin'
    $lossPath = Join-Path $work $lossName
    $oldPath = Join-Path $work $oldName
    $lossBytes = [byte[]]::new(200000)
    [Random]::new(91).NextBytes($lossBytes)
    [IO.File]::WriteAllBytes($lossPath, $lossBytes)
    $oldBytes = [byte[]]::new(220000)
    [Random]::new(92).NextBytes($oldBytes)
    [IO.File]::WriteAllBytes($oldPath, $oldBytes)
    $lossHash = Get-Wa01FaultHash $lossPath
    $oldHash = Get-Wa01FaultHash $oldPath

    Open-FixtureHost 0
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'WA01 fault terminal'
    Invoke-Button ActivityTab
    $terminalId = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab
    Ensure-FilePanel
    Wait-Ui 500
    Wait-FileRemoteDirectory '/tmp'
    Wait-FileLocalDirectory $work
    Wait-Review { $null -ne (Find-FileEntry FileLocalList $lossName) } 'WA01 fault local listing' 20

    # ---- Lost response after the daemon finished the upload ----
    Wa01-ProxyCall 'reset' @{ rules = $true } | Out-Null
    Select-FileRows FileLocalList @($lossName)
    Wait-Review { (Get-Control FileUpload).Current.IsEnabled } 'WA01 fault upload disabled'
    [void](Wa01-ProxyCall 'set' @{ rules = @{
        "/sftp/terminal/$terminalId" = @{ mode = 'drop'; method = 'POST'; times = 1 }
    } })
    Invoke-Button FileUpload
    Wait-Wa01RowState 'file' $lossName @('Unconfirmed') 60
    # The row and batch summary are separate UIA elements updated during the same refresh.
    Wait-Wa01SummaryState 'Unconfirmed' 15
    $row = Find-Wa01Row 'file' $lossName
    $lossId = Get-Wa01Field $row.Help 'transfer_id'
    Assert-View ($lossId -match '^[a-f0-9-]{36}$') "WA01 fault transfer id: $($row.Help)"
    Assert-View ((Get-Label FileStatus) -like '*结果待确认*') "WA01 fault status: $(Get-Label FileStatus)"
    Assert-View ((Get-Wa01Field (Get-Wa01Summary).Help 'state') -eq 'Unconfirmed') 'WA01 fault batch not unconfirmed'
    Assert-View ((Get-Wa01Field $row.Help 'state') -eq 'Unconfirmed') 'WA01 fault row not unconfirmed'
    Assert-View ($null -ne (Get-Control FileVerify) -and !(Get-Control FileVerify).Current.IsOffscreen) 'WA01 fault check action missing'
    Assert-View (!(Get-Control FileResume) -or (Get-Control FileResume).Current.IsOffscreen) 'WA01 fault offered continue for unknown row'
    $remoteLoss = "/tmp/$lossName"
    $remoteHash = ((Check-RemoteSftp 'w3-one' "sha256sum '$remoteLoss'") -split '\s+')[0].ToLowerInvariant()
    Assert-View ($remoteHash -eq $lossHash) 'WA01 fault daemon-side upload did not finish before the reply was lost'
    $drops = @(Wa01-ProxyRequests | Where-Object { $_.mode -eq 'drop' })
    Assert-View ($drops.Count -eq 1) "WA01 fault expected exactly one dropped upload, got $($drops.Count)"
    Wait-Ui 800
    Assert-View ((Get-Wa01Field (Find-Wa01Row 'file' $lossName).Help 'state') -eq 'Unconfirmed') 'WA01 fault row changed without a check'
    Assert-View (@(Wa01-ProxyRequests | Where-Object { $_.mode -eq 'drop' }).Count -eq 1) 'WA01 fault retried a lost POST automatically'

    Invoke-Button FileVerify
    Wait-Wa01RowState 'file' $lossName @('Done') 30
    Wait-Wa01SummaryState 'Finished' 30
    Assert-View ((Get-Label FileStatus) -like '*核对完成*') "WA01 fault verify status: $(Get-Label FileStatus)"
    $verified = Find-Wa01Row 'file' $lossName
    Assert-View ((Get-Wa01Field $verified.Help 'transfer_id') -eq $lossId) 'WA01 fault check changed the transfer id'
    Assert-View ((Get-Wa01Field $verified.Help 'bytes') -eq '200000') "WA01 fault reconciled bytes: $($verified.Help)"
    Assert-View ((Get-Wa01Field $verified.Help 'sha256') -eq $lossHash) "WA01 fault reconciled sha256: $($verified.Help)"
    Assert-View (@(Wa01-ProxyRequests | Where-Object { $_.mode -eq 'drop' }).Count -eq 1) 'WA01 fault check re-sent the upload'
    $lookup = @(Wa01-ProxyRequests | Where-Object { $_.method -eq 'GET' -and $_.path -eq "/transfers/$lossId" })
    Assert-View ($lookup.Count -ge 1) 'WA01 fault check did not read the daemon transfer record'
    Write-Host "PASS WA01 lost reply: one dropped POST, no automatic retry, explicit check reconciled id $lossId bytes=200000 sha256=$lossHash"

    # ---- Old daemon without sftp.terminal.resume ----
    [void](Wa01-ProxyCall 'clear' @{})
    $health = Invoke-RestMethod "http://$env:AGENT2SSH_DAEMON_ADDR/health" -NoProxy -TimeoutSec 5
    $health.capabilities = @($health.capabilities | Where-Object { $_ -ne 'sftp.terminal.resume' })
    $healthJson = $health | ConvertTo-Json -Depth 6 -Compress
    [void](Wa01-ProxyCall 'set' @{ rules = @{
        '/health' = @{ mode = 'respond'; status = 200; body = $healthJson; content_type = 'application/json' }
    } })
    # One remote listing refreshes the client's capability snapshot through /health.
    Invoke-Button FileRemoteGo
    Wait-Ui 1200
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileLocalList @($oldName)
    Wait-Review { (Get-Control FileUpload).Current.IsEnabled } 'WA01 old-daemon upload disabled'
    Wait-Review { (Get-Control FileRemoteNew).Current.IsEnabled } 'WA01 old-daemon remote listing'
    Invoke-Button FileUpload
    Wait-Review {
        $row = Find-Wa01Row 'file' $oldName
        $row -and (Get-Wa01Field $row.Help 'state') -in @('Transferring', 'Resuming') -and
        [long](Get-Wa01Field $row.Help 'bytes') -gt 20000
    } "WA01 old-daemon upload did not start (status=[$(Get-Label FileStatus)])" 60
    $oldRow = Find-Wa01Row 'file' $oldName
    Assert-View ((Get-Wa01Field $oldRow.Help 'resume') -eq 'false') "WA01 old daemon snapshot still claims resume: $($oldRow.Help)"
    $oldId = Get-Wa01Field $oldRow.Help 'transfer_id'
    Invoke-Button FileCancel
    Wait-Review { (Get-Label FileStatus) -like '*传输已停止*' } "WA01 old-daemon cancel: $(Get-Label FileStatus)"
    Wait-Wa01RowState 'file' $oldName @('Cancelled') 30
    Assert-View ((Get-Label FileStatus) -notlike '*可继续*') "WA01 old-daemon cancel offered continue: $(Get-Label FileStatus)"
    Assert-View (!(Get-Control FileResume) -or (Get-Control FileResume).Current.IsOffscreen) 'WA01 old-daemon continue button visible'
    Assert-View (!(Get-Control FileRestart) -or (Get-Control FileRestart).Current.IsOffscreen) 'WA01 old-daemon restart button visible'
    [void](Check-RemoteSftp 'w3-one' "test ! -e '/tmp/$oldName'")
    [void](Check-RemoteSftp 'w3-one' "test ! -e '/tmp/.agent2ssh-$oldId.resume.part'")
    $staging = (Check-RemoteSftp 'w3-one' "ls -A /tmp | grep -c '^\.agent2ssh-' || true").Trim()
    Assert-View ($staging -eq '0') "WA01 old-daemon transfer left resume staging: $staging"
    [void](Wa01-ProxyCall 'clear' @{})
    Write-Host "PASS WA01 old-daemon capability: resume field omitted (snapshot resume=false), no resume partial for id $oldId, continue/restart hidden"
}
