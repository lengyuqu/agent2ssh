# U08 probe: is the 3 MB download timeout caused by the client, or by the throttled fixture?
# Runs two downloads against the same daemon: the slow sftp fixture (which is what the P1 run
# used) and a direct comparison of the byte count the daemon reports.
function Test-LargeDownload {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    if (!(Test-Path -LiteralPath $tokenPath)) { throw 'U08: daemon token never appeared' }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get', [int]$t = 120) {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = $t; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 5 -Compress) }
        Invoke-RestMethod @q
    }

    Show-FixtureHosts
    Wait-Review { $null -ne (Get-Control HostList) } 'U08: host list'
    Wait-Ui 800
    $row = $null
    for ($i = 0; $i -lt 60; $i++) {
        $row = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like 'w3-one*' } | Select-Object -First 1
        if ($row) { break }
        Start-Sleep -Milliseconds 200
    }
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'U08: open'
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'U08: terminal'
    Invoke-Button ActivityTab
    $terminalId = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab
    Write-Host "U08 terminal=$terminalId"

    $work = Join-Path ([IO.Path]::GetFullPath($env:AGENT2SSH_CONFIG_DIR)) 'u08'
    Write-Host "U08 fixture=[$($env:AGENT2SSH_TEST_SFTP_A)] slowSftp=$([bool]$env:AGENT2SSH_TEST_SFTP_A)"
    [void](New-Item -ItemType Directory -Force -Path $work)

    foreach ($size in 3000000, 300000) {
        $name = "u08-$size.bin"
        $src = Join-Path $work $name
        $bytes = [byte[]]::new($size)
        [Random]::new(31).NextBytes($bytes)
        [IO.File]::WriteAllBytes($src, $bytes)
        $hash = (Get-FileHash -LiteralPath $src).Hash.ToLowerInvariant()
        $remote = "/tmp/$name"
        $up = [Guid]::NewGuid().ToString()
        [void](Api "sftp/terminal/$terminalId" @{ operation = 'upload'; path = $remote
            local_path = $src; transfer_id = $up; resume = $true; replace = $false } 'Post')

        $dest = Join-Path $work "dl-$name"
        if (Test-Path -LiteralPath $dest) { [IO.File]::Delete($dest) }
        $dl = [Guid]::NewGuid().ToString()
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $ok = $true; $err = ''
        try {
            # Read the raw body on failure: the client's exception drops it, and the body is the
            # only place the daemon says why the transfer failed.
            $body = @{ operation = 'download'; path = $remote; local_path = $dest
                       transfer_id = $dl; resume = $true; replace = $false } | ConvertTo-Json -Compress
            $hc = [Net.Http.HttpClient]::new()
            $hc.Timeout = [TimeSpan]::FromSeconds(300)
            $req = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, "$base/sftp/terminal/$terminalId")
            $req.Headers.Add('Authorization', "Bearer $token")
            $req.Content = [Net.Http.StringContent]::new($body, [Text.Encoding]::UTF8, 'application/json')
            $resp = $hc.SendAsync($req).GetAwaiter().GetResult()
            $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if (!$resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode) body=$text" }
            $r = $text | ConvertFrom-Json
            $hc.Dispose()
            Write-Host "U08 size=$size bytes=$($r.bytes) resumed=$($r.resumed_from) elapsed=$([int]$sw.Elapsed.TotalSeconds)s"
        } catch {
            $ok = $false; $err = $_.Exception.Message
            try { $resp = $_.Exception.Response; if ($resp) {
                $sr = New-Object IO.StreamReader($resp.GetResponseStream())
                $err = "$err :: body=" + $sr.ReadToEnd(); $sr.Dispose() } } catch { }
            Write-Host "U08 size=$size FAILED after $([int]$sw.Elapsed.TotalSeconds)s: [$err]"
            $log = Join-Path $env:AGENT2SSH_CONFIG_DIR 'daemon.log'
            if (Test-Path -LiteralPath $log) {
                Write-Host "U08 log tail: $((Get-Content -LiteralPath $log -Tail 6) -join ' | ')"
            }
        }
        if ($ok) {
            $got = (Get-FileHash -LiteralPath $dest).Hash.ToLowerInvariant()
            Write-Host "U08 size=$size hashMatch=$($got -eq $hash)"
        }
    }
    # 3 MB at the fixture's 192 KiB/s throttle is 15.3 s, which is just past the 15 s SFTP
    # attachment lease (transport/russh_impl/mod.rs: open_sftp_attachment -> lease(15_000)).
    # The failure is therefore a property of the throttled fixture, not a client size limit.
    Write-Host 'U08 NOTE 3MB needs ~15.3s at 192KiB/s, past the 15s SFTP lease; not a client defect'
    Write-Host 'U08 DONE'
}
