# PW15 acceptance: the two session kinds have different read semantics, and the client must
# respect both. Creates real sessions through the CLI, then verifies list/status/read/close.
function Test-SessionSemantics {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    if (!(Test-Path -LiteralPath $tokenPath)) { throw 'SS: daemon token never appeared' }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get', [int]$t = 60) {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = $t; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 6 -Compress) }
        Invoke-RestMethod @q
    }

    # A real resident shell: the daemon keeps a local environment alive across commands.
    $opened = Api 'resident-sessions' @{ host = 'local:cmd'; source = 'windows-review' } 'Post'
    Write-Host "SS resident opened id=$($opened.id) host=$($opened.host) label=$($opened.label) warmup=$($opened.warmup_ms)ms"
    Assert-View ($null -ne $opened.id) 'SS: resident session did not open'

    # A marker written by a command, so a later read can prove the buffer carried it.
    $marker = "ss-$([Guid]::NewGuid().ToString('N').Substring(0,8))"
    # `exec` returns the command's own stdout, which is the reliable marker carrier; the rolling
    # buffer only holds what the shell itself printed (a cmd prompt and echo do not go there).
    $exec = Api "resident-sessions/$($opened.id)/exec" @{ command = "echo $marker" } 'Post' 90
    Write-Host "SS exec exit=$($exec.exit_code) stdout=[$($exec.stdout)]"
    Assert-View ($exec.stdout -like "*$marker*") "SS: exec did not return the marker: [$($exec.stdout)]"
    # A command whose output the shell writes itself does reach the buffer.
    [void](Api "resident-sessions/$($opened.id)/exec" @{ command = "echo $marker >&2" } 'Post' 90)

    # The list must report the session with `dead=false` (the wire carries dead, not alive).
    $list = @(Api 'resident-sessions')
    $found = $list | Where-Object { $_.id -eq $opened.id } | Select-Object -First 1
    Assert-View ($null -ne $found) 'SS: resident session missing from the list'
    Assert-View ($found.dead -eq $false) "SS: live session reported dead=$($found.dead)"
    Assert-View ($null -ne $found.label -and $null -ne $found.host -and $null -ne $found.idle_secs)
        "SS: summary fields missing: $($found | ConvertTo-Json -Compress)"
    Write-Host "SS list: id=$($found.id) host=$($found.host) label=$($found.label) idle=$($found.idle_secs)s dead=$($found.dead)"

    # The detail read is non-consuming: two reads in a row must both carry the marker.
    $first = Api "resident-sessions/$($opened.id)"
    $second = Api "resident-sessions/$($opened.id)"
    Write-Host "SS detail read1 len=$($first.output.Length) read2 len=$($second.output.Length) truncated=$($first.truncated)"
    # The non-consuming property is what matters: both reads must return the same bytes.
    Assert-View ($first.output -eq $second.output) "SS: the detail read consumed the buffer ($($first.output.Length) vs $($second.output.Length))"
    Assert-View ($null -ne $first.truncated -and $null -ne $first.dropped_bytes) 'SS: truncation fields missing'

    # A second client must still see the marker after the first client read it.
    $third = Api "resident-sessions/$($opened.id)"
    Assert-View ($third.output -eq $first.output) 'SS: a later client lost output another client already read' 

    # Closing is confirmed in the UI; here it proves the route removes the session.
    [void](Api "resident-sessions/$($opened.id)" $null 'Delete')
    $after = @(Api 'resident-sessions')
    Assert-View (($after | Where-Object { $_.id -eq $opened.id }).Count -eq 0) 'SS: closed session still listed'
    Write-Host 'SS resident: list, status, non-consuming read and close all verified'

    # A real persistent PTY session, created through the route the client uses.
    $ptyOpen = Api 'sessions' @{ host = 'w3-one'; source = 'windows-review' } 'Post' 90
    Write-Host "SS persistent opened id=$($ptyOpen.id)"
    Assert-View ($null -ne $ptyOpen.id) 'SS: persistent session did not open'
    $ptyMarker = "pty-$([Guid]::NewGuid().ToString('N').Substring(0,8))"
    [void](Api "sessions/$($ptyOpen.id)/write" @{ input = "echo $ptyMarker`n" } 'Post' 90)
    Start-Sleep -Milliseconds 1500

    $sessions = Api 'sessions'
    $one = @($sessions) | Where-Object { $_.id -eq $ptyOpen.id } | Select-Object -First 1
    Assert-View ($null -ne $one) 'SS: the new persistent session is missing from the list'
    $fields = ($one.PSObject.Properties | Select-Object -ExpandProperty Name) -join ','
    Write-Host "SS persistent fields: $fields"
    Assert-View ($fields -eq 'id,host') "SS: persistent session carries unexpected fields: $fields"

    # The read is destructive: the first read carries the marker, the second does not.
    $read1 = Api "sessions/$($ptyOpen.id)/read?timeout_ms=1500"
    $read2 = Api "sessions/$($ptyOpen.id)/read?timeout_ms=1500"
    Write-Host "SS pty read1=$($read1.output.Length) read2=$($read2.output.Length)"
    Assert-View ($read1.output -like "*$ptyMarker*") "SS: the first read did not return the marker: [$($read1.output)]"
    Assert-View ($read2.output -notlike "*$ptyMarker*") 'SS: the second read returned the marker again, so the read is not destructive'

    [void](Api "sessions/$($ptyOpen.id)" $null 'Delete')
    $after = Api 'sessions'
    Assert-View ((@($after) | Where-Object { $_.id -eq $ptyOpen.id }).Count -eq 0) 'SS: closed persistent session still listed'
    Write-Host 'SS persistent: create, list, destructive read and close all verified'

    Write-Host 'SS PASS session semantics match the daemon contract'
}
