#requires -Version 7.3
<#
  Packaged-daemon behavior regression (68号 §4): runs the daemon binary that ships in the
  package (not a cargo test binary) for the shared U1 / U2 / U5 contracts.

  U1: authenticated POST /shutdown with expect_pid, normal exit, pid/instance records removed,
      restart on the same config/port keeps webhook config+revision.
  U2: container discovery failure diagnostics through a fake docker.exe on an isolated PATH
      (bad/non-zero list failure logged with runtime/stage/exit code/stderr summary; empty list
      is not logged as failure).
  U5: revision-guarded test delivery against a loopback receiver (204, 409 conflict, status,
      normal restart clearing in-memory records).

  Loopback only; isolated temp config dirs; never touches the real daemon or user Webhook.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$OutputEncoding = [System.Text.UTF8Encoding]::new()

$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
$daemonExe = Join-Path $pkg 'tools\agent2ssh-daemon.exe'
$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
if (!$OutputDirectory) { $OutputDirectory = Join-Path $pkg "..\Daemon behavior $ts" }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
[void](New-Item -ItemType Directory -Force -Path $outDir)
$lines = [System.Collections.Generic.List[string]]::new()
function Log([string]$m) { $script:lines.Add($m); Write-Host $m }
function Pass([string]$m) { Log "PASS $m" }

function Get-FreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start(); try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
$root = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-DaemonPkg-').FullName
$started = [System.Collections.Generic.List[object]]::new()
$webhookProc = $null
$result = 1

function Start-IsolatedDaemon([string]$Name, [string]$PathPrefix = '') {
    $dir = Join-Path $root $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    @{ schema_version = 1; hosts = @(@{ name = "$Name-host"; host = '127.0.0.2'; port = 22; user = 'u'; tags = @('pkg') }) } |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dir 'hosts.json') -Encoding utf8
    $port = Get-FreePort
    $addr = "127.0.0.1:$port"
    $psi = [Diagnostics.ProcessStartInfo]::new($cli)
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = (Split-Path $cli)
    $psi.Environment['AGENT2SSH_CONFIG_DIR'] = $dir
    $psi.Environment['AGENT2SSH_DAEMON_ADDR'] = $addr
    $psi.Environment['HOME'] = $dir
    $psi.Environment['USERPROFILE'] = $dir
    if ($PathPrefix) { $psi.Environment['PATH'] = "$PathPrefix;$($env:PATH)" }
    $psi.ArgumentList.Add('daemon'); $psi.ArgumentList.Add('start')
    $start = [Diagnostics.Process]::Start($psi)
    if (-not $start.WaitForExit(20000)) { try { $start.Kill() } catch { } }
    if ($start.ExitCode -ne 0) { throw "daemon start failed for $Name ($($start.ExitCode))" }
    $health = $null
    for ($i = 0; $i -lt 100 -and !$health; $i++) {
        Start-Sleep -Milliseconds 150
        try { $health = Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$health -or !$health.ok) { throw "daemon $Name did not become healthy" }
    $token = (Get-Content -Raw -LiteralPath (Join-Path $dir 'daemon.token')).Trim()
    $entry = @{ Name = $Name; Dir = $dir; Addr = $addr; Token = $token; Pid = [int]$health.pid; PathPrefix = $PathPrefix }
    $started.Add($entry)
    return $entry
}
function Api-Raw($D, [string]$Method, [string]$Route, $Body = $null) {
    $p = @{ Uri = "http://$($D.Addr)/$Route"; Method = $Method; NoProxy = $true; TimeoutSec = 30; SkipHttpErrorCheck = $true
            Headers = @{ Authorization = "Bearer $($D.Token)" } }
    if ($null -ne $Body) {
        $p.ContentType = 'application/json; charset=utf-8'
        $p.Body = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 10 -Compress }
    }
    Invoke-WebRequest @p
}
function Api($D, [string]$Method, [string]$Route, $Body = $null) {
    $r = Api-Raw $D $Method $Route $Body
    if ($r.StatusCode -ge 400) { throw "HTTP $($r.StatusCode) $Route : $($r.Content)" }
    if ($r.Content.Length -gt 0) { $r.Content | ConvertFrom-Json } else { $null }
}
function Stop-IsolatedDaemon($D) {
    try {
        $psi = [Diagnostics.ProcessStartInfo]::new($cli)
        $psi.UseShellExecute = $false
        $psi.WorkingDirectory = (Split-Path $cli)
        $psi.Environment['AGENT2SSH_CONFIG_DIR'] = $D.Dir
        $psi.Environment['AGENT2SSH_DAEMON_ADDR'] = $D.Addr
        $psi.Environment['HOME'] = $D.Dir
        $psi.Environment['USERPROFILE'] = $D.Dir
        if ($D.PathPrefix) { $psi.Environment['PATH'] = "$($D.PathPrefix);$($env:PATH)" }
        $psi.ArgumentList.Add('daemon'); $psi.ArgumentList.Add('stop')
        $sp = [Diagnostics.Process]::Start($psi)
        if (-not $sp.WaitForExit(8000)) { try { $sp.Kill() } catch { } }
    } catch { }
}
function Restart-IsolatedDaemon($D) {
    $psi = [Diagnostics.ProcessStartInfo]::new($cli)
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = (Split-Path $cli)
    $psi.Environment['AGENT2SSH_CONFIG_DIR'] = $D.Dir
    $psi.Environment['AGENT2SSH_DAEMON_ADDR'] = $D.Addr
    $psi.Environment['HOME'] = $D.Dir
    $psi.Environment['USERPROFILE'] = $D.Dir
    if ($D.PathPrefix) { $psi.Environment['PATH'] = "$($D.PathPrefix);$($env:PATH)" }
    $psi.ArgumentList.Add('daemon'); $psi.ArgumentList.Add('start')
    $start = [Diagnostics.Process]::Start($psi)
    if (-not $start.WaitForExit(20000)) { try { $start.Kill() } catch { } }
    if ($start.ExitCode -ne 0) { throw "daemon restart failed for $($D.Name) ($($start.ExitCode))" }
    $health = $null
    for ($i = 0; $i -lt 120 -and !$health; $i++) {
        Start-Sleep -Milliseconds 150
        try { $health = Invoke-RestMethod "http://$($D.Addr)/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$health -or !$health.ok) { throw "restarted daemon $($D.Name) did not become healthy" }
    return [int]$health.pid
}

try {
    if (!(Test-Path -LiteralPath $daemonExe)) { throw "packaged daemon binary missing: $daemonExe" }
    Log "package=$pkg daemon_sha256=$((Get-FileHash -LiteralPath $daemonExe).Hash)"

    # ---- U5 + U1 on packaged daemon with a loopback webhook receiver ----
    $dA = Start-IsolatedDaemon 'u1u5'
    $health = Invoke-RestMethod "http://$($dA.Addr)/health" -NoProxy -TimeoutSec 3
    $caps = @($health.capabilities)
    Log "U1/U5 daemon pid=$($health.pid) version=$($health.version) caps=$($caps.Count)"
    foreach ($cap in 'webhook.test', 'webhook.status', 'webdav.expected_target') {
        if ($caps -notcontains $cap) { throw "packaged daemon missing capability $cap" }
    }
    $webhookPort = Get-FreePort
    $webhookOut = Join-Path $root 'webhook.out'; $webhookErr = Join-Path $root 'webhook.err'
    $webhookProc = Start-Process -FilePath 'python' -ArgumentList @('-u', "`"$PSScriptRoot/fixture-webhook.py`"", '--port', "$webhookPort") `
        -RedirectStandardOutput $webhookOut -RedirectStandardError $webhookErr -PassThru -WindowStyle Hidden
    $whBase = "http://127.0.0.1:$webhookPort"
    $whReady = $false
    for ($i = 0; $i -lt 60 -and !$whReady; $i++) {
        Start-Sleep -Milliseconds 120
        try { $st = Invoke-RestMethod "$whBase/__ctl/state" -NoProxy -TimeoutSec 2; if ($null -ne $st.count) { $whReady = $true } } catch { }
    }
    if (!$whReady) { throw 'webhook receiver fixture not ready' }

    $st0 = Api $dA 'Get' 'webhook/status'
    if ($st0.last_test -ne $null -or $st0.last_business -ne $null) { throw 'initial webhook status not empty' }
    $secret = 'whsec-pkg-check'
    $saved = Api $dA 'Put' 'webhook/config' @{ url = "$whBase/hook"; events = @('exec_completed'); secret = $secret }
    if ($saved.revision.Length -ne 32) { throw "webhook revision missing: $($saved.revision)" }
    if ((Invoke-RestMethod "$whBase/__ctl/state" -NoProxy).count -ne 0) { throw 'save triggered a webhook delivery' }
    $test = Api $dA 'Post' 'webhook/test' @{ expected_revision = $saved.revision }
    if ($test.delivery.result -ne 'delivered' -or $test.delivery.http_status -ne 204 -or $test.delivery.kind -ne 'test' -or $test.delivery.event -ne 'webhook_test') {
        throw "packaged daemon test delivery mismatch: $($test | ConvertTo-Json -Compress -Depth 6)"
    }
    $whState = Invoke-RestMethod "$whBase/__ctl/state" -NoProxy
    if ($whState.count -ne 1) { throw "receiver count $($whState.count) expected 1" }
    $req = $whState.requests[0]
    $expectedSig = 'sha256=' + [Convert]::ToHexString([System.Security.Cryptography.HMACSHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes($secret), [Text.Encoding]::UTF8.GetBytes($req.body))).ToLowerInvariant()
    if ($req.headers.'x-agent2ssh-signature' -ne $expectedSig) { throw 'packaged daemon test signature mismatch' }
    $payload = $req.body | ConvertFrom-Json
    if ($payload.event -ne 'webhook_test' -or $payload.test -ne $true) { throw "packaged daemon synthetic payload mismatch: $($req.body)" }
    $st1 = Api $dA 'Get' 'webhook/status'
    if ($st1.last_test.result -ne 'delivered' -or $st1.last_test.http_status -ne 204 -or $st1.last_business -ne $null) { throw 'packaged daemon status mismatch after test' }
    Log "U5 packaged daemon: 204 test delivery signed with HMAC-SHA256, synthetic webhook_test payload, status last_test=delivered/204 last_business=null"

    $savedB = Api $dA 'Put' 'webhook/config' @{ url = "$whBase/hook-b"; events = @('exec_completed'); secret = $secret }
    $conflict = Api-Raw $dA 'Post' 'webhook/test' @{ expected_revision = $saved.revision }
    if ($conflict.StatusCode -ne 409 -or $conflict.Content -notlike '*webhook_config_changed*') { throw "conflict expected 409 webhook_config_changed, got $($conflict.StatusCode) $($conflict.Content)" }
    if ((Invoke-RestMethod "$whBase/__ctl/state" -NoProxy).count -ne 1) { throw 'stale confirmation sent a delivery' }
    $stB = Api $dA 'Get' 'webhook/status'
    if ($stB.revision -ne $savedB.revision -or $stB.last_test -ne $null) { throw 'config change did not clear old test record' }
    Log "U5 packaged daemon: stale revision refused 409 webhook_config_changed with 0 new deliveries; new revision has no record"

    # U1: authenticated /shutdown with expect_pid, normal exit, records removed, restart keeps config+revision.
    $oldPid = [int]$health.pid
    $shutdown = Api-Raw $dA 'Post' 'shutdown' @{ expect_pid = $oldPid }
    if ($shutdown.StatusCode -ne 200) { throw "packaged daemon /shutdown failed: $($shutdown.StatusCode) $($shutdown.Content)" }
    $receipt = $shutdown.Content | ConvertFrom-Json
    if ($receipt.ok -ne $true -or $receipt.checked_pid -ne $oldPid) { throw "shutdown receipt mismatch: $($shutdown.Content)" }
    $gone = $false
    for ($i = 0; $i -lt 80 -and !$gone; $i++) {
        Start-Sleep -Milliseconds 100
        try { Get-Process -Id $oldPid -ErrorAction Stop | Out-Null } catch { $gone = $true }
    }
    if (!$gone) { throw "packaged daemon pid $oldPid did not exit after /shutdown" }
    foreach ($file in 'daemon.pid', 'daemon.instance.json') {
        if (Test-Path -LiteralPath (Join-Path $dA.Dir $file)) { throw "normal shutdown left $file" }
    }
    $newPid = Restart-IsolatedDaemon $dA
    if ($newPid -eq $oldPid) { throw 'restart produced the same pid' }
    $cfgAfter = Api $dA 'Get' 'webhook/config'
    if ($cfgAfter.revision -ne $savedB.revision -or $cfgAfter.url -ne "$whBase/hook-b" -or $cfgAfter.secret -ne $secret) {
        throw "webhook config/revision did not survive restart: $($cfgAfter | ConvertTo-Json -Compress -Depth 5)"
    }
    $stAfter = Api $dA 'Get' 'webhook/status'
    if ($stAfter.last_test -ne $null -or $stAfter.last_business -ne $null) { throw 'restart did not clear in-memory delivery records' }
    Pass "U1 packaged daemon normal shutdown/restart: pid $oldPid -> $newPid, receipt ok/checked_pid, pid+instance records removed, webhook config+revision preserved, in-memory records cleared"

    # ---- U2: container discovery diagnostics with fake docker.exe on an isolated PATH ----
    $gcc = Get-Command gcc -ErrorAction SilentlyContinue
    if ($gcc) {
        $failDir = Join-Path $root 'fake-docker-fail'; $emptyDir = Join-Path $root 'fake-docker-empty'
        New-Item -ItemType Directory -Force -Path $failDir, $emptyDir | Out-Null
        $failSrc = Join-Path $root 'fail.c'; $emptySrc = Join-Path $root 'empty.c'
        'int main(void){ return 0; }' | Set-Content -LiteralPath $emptySrc -Encoding ascii
        '#include <stdio.h>
int main(void){ fputs("FAKE_DOCKER_FAIL secret=marker-redact-me", stderr); return 7; }' | Set-Content -LiteralPath $failSrc -Encoding ascii
        & gcc -o (Join-Path $failDir 'docker.exe') $failSrc 2>$null
        & gcc -o (Join-Path $emptyDir 'docker.exe') $emptySrc 2>$null
        if ($LASTEXITCODE -ne 0 -or !(Test-Path (Join-Path $failDir 'docker.exe')) -or !(Test-Path (Join-Path $emptyDir 'docker.exe'))) {
            Log 'U2 SKIP: gcc could not build fake docker.exe fixtures'
        } else {
            $dB = Start-IsolatedDaemon 'u2fail' $failDir
            $rFail = Api-Raw $dB 'Get' 'containers?runtime=docker'
            if ($rFail.StatusCode -ne 400) { throw "U2 fail: expected 400, got $($rFail.StatusCode) $($rFail.Content)" }
            if ($rFail.Content -notlike '*exited with code 7*' -or $rFail.Content -notlike '*list*' -or $rFail.Content -notlike '*FAKE_DOCKER_FAIL*') {
                throw "U2 fail response lacks diagnostics: $($rFail.Content)"
            }
            if ($rFail.Content -like '*marker-redact-me*') { throw 'U2 fail response leaked raw secret marker' }
            $logText = ''
            foreach ($lf in 'app.log', 'daemon.log') {
                $lp = Join-Path $dB.Dir $lf
                if (Test-Path -LiteralPath $lp) { $logText += (Get-Content -Raw -LiteralPath $lp) }
            }
            if ($logText -notlike '*"runtime":"docker"*' -or $logText -notlike '*"stage":"list"*' -or $logText -notlike '*"exit_code":7*' -or $logText -notlike '*FAKE_DOCKER_FAIL*') {
                throw "U2 fail app.log lacks structured failure fields: $($logText.Substring([Math]::Max(0, $logText.Length - 800)))"
            }
            if ($logText -like '*marker-redact-me*') { throw 'U2 fail app.log leaked raw secret marker' }
            Log "U2 packaged daemon failure: HTTP 400 [$($rFail.Content -replace '\s+',' ')]; app.log has runtime=docker stage=list exit_code=7 stderr summary with redaction"
            Stop-IsolatedDaemon $dB

            $dC = Start-IsolatedDaemon 'u2empty' $emptyDir
            $rEmpty = Api-Raw $dC 'Get' 'containers?runtime=docker'
            if ($rEmpty.StatusCode -ne 200) { throw "U2 empty: expected 200, got $($rEmpty.StatusCode) $($rEmpty.Content)" }
            $emptyBody = $rEmpty.Content | ConvertFrom-Json
            if (@($emptyBody.containers).Count -ne 0 -or $null -ne $emptyBody.reason) { throw "U2 empty response mismatch: $($rEmpty.Content)" }
            $logEmpty = ''
            foreach ($lf in 'app.log', 'daemon.log') {
                $lp = Join-Path $dC.Dir $lf
                if (Test-Path -LiteralPath $lp) { $logEmpty += (Get-Content -Raw -LiteralPath $lp) }
            }
            if ($logEmpty -like '*"stage":"list"*') { throw 'U2 empty list was logged as a failure' }
            Log "U2 packaged daemon empty list: HTTP 200 containers=[] reason=null; no failure record in app.log"
            Stop-IsolatedDaemon $dC
            Pass 'U2 packaged daemon container diagnostics: non-zero list failure has structured runtime/stage/exit-code/stderr summary with redaction; empty list is clean'
        }
    } else {
        Log 'U2 SKIP: gcc not found; fake docker.exe fixtures were not built'
    }

    Pass 'Packaged daemon U1/U2/U5 behavior checks completed'
    $result = 0
}
catch {
    Log "FAILED: $($_.Exception.Message)"
    Log $_.ScriptStackTrace
    $result = 1
}
finally {
    try {
        if ($webhookProc -and !$webhookProc.HasExited) {
            & taskkill.exe /PID $webhookProc.Id /T /F 2>$null | Out-Null
            if (!$webhookProc.HasExited) { $webhookProc.Kill() }
            $webhookProc.WaitForExit(2000) | Out-Null
        }
    } catch { }
    foreach ($d in $started) { try { Stop-IsolatedDaemon $d } catch { } }
    Start-Sleep -Milliseconds 500
    $logPath = Join-Path $outDir 'daemon-package-behavior.log'
    $lines | Set-Content -LiteralPath $logPath -Encoding utf8
    Write-Host "daemon package behavior log: $logPath"
    foreach ($file in Get-ChildItem -LiteralPath $root -File -Recurse -ErrorAction SilentlyContinue) {
        try { if ($file.IsReadOnly) { $file.IsReadOnly = $false } } catch { }
    }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
exit $result
