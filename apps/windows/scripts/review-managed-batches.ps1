#requires -Version 7.3
<#
  Live acceptance for Windows F25 managed parallel transfer and F29 cross-host copy.

  Starts two independent OpenSSH fixtures (separate containers, ports and host keys), two
  TCP cut relays and an isolated daemon behind the shared fault proxy, then runs the
  managed-batch-live harness built from the same Daemon/*.cs client code and the same
  ManagedFileBatches model/queue the WinUI app uses. No real user config or host is touched.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$B10
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
if (!(Test-Path -LiteralPath $cli)) { throw "package CLI missing: $cli" }
$root = Split-Path -Parent $PSScriptRoot
$repo = Split-Path -Parent (Split-Path -Parent $root)
$python = (Get-Command python -ErrorAction Stop).Source
$relayScript = Join-Path $PSScriptRoot 'managed-batch-relay.py'
$proxyScript = Join-Path $PSScriptRoot 'fixture-proxy.py'
$harnessProject = Join-Path $PSScriptRoot 'managed-batch-live\LiveCheck.csproj'
$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $pkg) "managed-batches-live-$ts" }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
[void](New-Item -ItemType Directory -Force -Path $outDir)

function Get-FreePort {
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $l.Start(); try { return $l.LocalEndpoint.Port } finally { $l.Stop() }
}

function Get-FileHashSafe([string]$path) {
    if (!(Test-Path -LiteralPath $path)) { return '' }
    (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant()
}

function Invoke-Quick([string]$exe, [string[]]$arguments, [int]$seconds = 45) {
    $p = Start-Process -FilePath $exe -ArgumentList $arguments -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $testRoot 'quick.out') -RedirectStandardError (Join-Path $testRoot 'quick.err')
    if (!$p.WaitForExit($seconds * 1000)) { try { $p.Kill() } catch { } ; return -1 }
    return $p.ExitCode
}

$testRoot = [IO.Directory]::CreateTempSubdirectory('a2sb-').FullName
$cfg = Join-Path $testRoot 'cfg'
$work = Join-Path $testRoot 'work'
$evidence = Join-Path $testRoot 'evidence'
foreach ($dir in $cfg, $work, $evidence) { [void](New-Item -ItemType Directory -Force -Path $dir) }

$runId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$containerA = "a2sb-$runId-a"
$containerB = "a2sb-$runId-b"
$sshPortA = Get-FreePort
$sshPortB = Get-FreePort
$relayPortA = Get-FreePort
$relayPortB = Get-FreePort
$ctrlRelayA = Get-FreePort
$ctrlRelayB = Get-FreePort
$daemonPort = Get-FreePort
$proxyPort = Get-FreePort
$proxyCtrlPort = Get-FreePort
$realAddr = "127.0.0.1:$daemonPort"
$proxyAddr = "127.0.0.1:$proxyPort"

$sshA = $null; $sshB = $null; $relayA = $null; $relayB = $null; $proxy = $null
$script:exit = 1
$started = $false

function Wait-Url([string]$url, [int]$seconds = 20) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        try { return Invoke-RestMethod $url -NoProxy -TimeoutSec 2 } catch { Start-Sleep -Milliseconds 150 }
    }
    return $null
}

function Start-FixtureSshd([string]$container, [int]$port, [string]$letter, [string]$keyOut) {
    $out = Join-Path $testRoot "$container.out"
    $err = Join-Path $testRoot "$container.err"
    $proc = Start-Process -FilePath 'docker.exe' -ArgumentList @(
        'run', '--rm', '-i', '--name', $container,
        '--publish', "127.0.0.1:${port}:${port}",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        'agent2ssh-windows-sshd:local', "$port", '/tmp/fixture-client', 'sftp', $letter
    ) -RedirectStandardOutput $out -RedirectStandardError $err -PassThru -WindowStyle Hidden
    $user = $null
    for ($i = 0; $i -lt 300 -and !$user; $i++) {
        Start-Sleep -Milliseconds 150
        if (Test-Path $out) {
            $first = Get-Content -LiteralPath $out -TotalCount 1 -ErrorAction SilentlyContinue
            if ($first -match '^READY (.+)$') { $user = $Matches[1] }
        }
    }
    if (!$user) {
        throw "SSH fixture $container did not start: [out=$(Get-Content -Raw $out -ErrorAction SilentlyContinue)] [err=$(Get-Content -Raw $err -ErrorAction SilentlyContinue)]"
    }
    $code = Invoke-Quick 'docker.exe' @('cp', "${container}:/tmp/fixture-client", $keyOut) 60
    if ($code -ne 0 -or !(Test-Path -LiteralPath $keyOut)) { throw "could not copy fixture client key for $container (exit=$code)" }
    return @{ Proc = $proc; User = $user }
}

function Stop-All {
    try {
        $env:AGENT2SSH_CONFIG_DIR = $cfg
        $env:AGENT2SSH_DAEMON_ADDR = $realAddr
        [void](Invoke-Quick $cli @('daemon', 'stop') 20)
    } catch { }
    foreach ($p in @($proxy, $relayA, $relayB)) {
        try { if ($p -and !$p.HasExited) { $p.Kill() } } catch { }
    }
    foreach ($container in @($containerA, $containerB)) {
        try { [void](Invoke-Quick 'docker.exe' @('rm', '-f', $container) 60) } catch { }
    }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -like 'a2sb-*') {
        try { [System.IO.Directory]::Delete($resolved, $true) } catch { }
    }
}

try {
    $infoA = Start-FixtureSshd $containerA $sshPortA 'a' (Join-Path $cfg 'clientA')
    $infoB = Start-FixtureSshd $containerB $sshPortB 'b' (Join-Path $cfg 'clientB')
    Write-Host "fixture sshd A port=$sshPortA user=$($infoA.User) container=$containerA; B port=$sshPortB user=$($infoB.User) container=$containerB (independent containers/ports/host keys)"

    $relayA = Start-Process -FilePath $python -ArgumentList @('-u', $relayScript,
        '--listen', "$relayPortA", '--target', "$sshPortA", '--control', "$ctrlRelayA") `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $testRoot 'relayA.out') `
        -RedirectStandardError (Join-Path $testRoot 'relayA.err')
    $relayB = Start-Process -FilePath $python -ArgumentList @('-u', $relayScript,
        '--listen', "$relayPortB", '--target', "$sshPortB", '--control', "$ctrlRelayB") `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $testRoot 'relayB.out') `
        -RedirectStandardError (Join-Path $testRoot 'relayB.err')
    if (!$(Wait-Url "http://127.0.0.1:$ctrlRelayA/stats" 10)) { throw 'relay A not ready' }
    if (!$(Wait-Url "http://127.0.0.1:$ctrlRelayB/stats" 10)) { throw 'relay B not ready' }

    $hosts = @(
        @{ name = 'live-a'; host = '127.0.0.1'; port = $relayPortA; user = $infoA.User; key_path = (Join-Path $cfg 'clientA'); tags = @('live'); group = 'default' },
        @{ name = 'live-b'; host = '127.0.0.1'; port = $relayPortB; user = $infoB.User; key_path = (Join-Path $cfg 'clientB'); tags = @('live'); group = 'default' }
    )
    @{ schema_version = 1; hosts = $hosts } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    @'
enabled = true
window_secs = 60
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
default_source_max_sessions = 16
default_host_max_sessions = 16
default_tag_max_sessions = 16
'@ | Set-Content -LiteralPath (Join-Path $cfg 'execution_limits.toml') -Encoding utf8

    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = $realAddr
    $env:HOME = $work
    $env:USERPROFILE = $work
    $daemonOut = Join-Path $testRoot 'daemon-start.out'
    $daemonErr = Join-Path $testRoot 'daemon-start.err'
    $daemonStart = Start-Process -FilePath $cli -ArgumentList @('daemon', 'start') -WorkingDirectory (Split-Path $cli) `
        -RedirectStandardOutput $daemonOut -RedirectStandardError $daemonErr -PassThru -WindowStyle Hidden
    if (!$daemonStart.WaitForExit(20000)) { try { $daemonStart.Kill() } catch { } ; throw 'daemon start timed out' }
    if ($daemonStart.ExitCode -ne 0) { throw "daemon start failed ($($daemonStart.ExitCode)): $(Get-Content -Raw $daemonErr -ErrorAction SilentlyContinue)" }
    $health = Wait-Url "http://$realAddr/health" 20
    if (!$health -or !$health.ok) { throw 'isolated daemon did not become healthy' }
    Write-Host "daemon ready pid=$($health.pid) version=$($health.version) endpoint=$realAddr"

    $proxy = Start-Process -FilePath $python -ArgumentList @('-u', $proxyScript,
        '--listen', "$proxyPort", '--upstream', $realAddr, '--control', "$proxyCtrlPort") `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $testRoot 'proxy.out') `
        -RedirectStandardError (Join-Path $testRoot 'proxy.err')
    if (!$(Wait-Url "http://$proxyAddr/health" 15)) {
        throw "fault proxy not ready: $(Get-Content -Raw (Join-Path $testRoot 'proxy.err') -ErrorAction SilentlyContinue)"
    }

    $env:AGENT2SSH_DAEMON_ADDR = $proxyAddr
    $env:LIVE_WORK = $work
    $env:LIVE_EVIDENCE = $evidence
    $env:LIVE_HOST_A = 'live-a'
    $env:LIVE_HOST_B = 'live-b'
    $env:LIVE_REMOTE_ROOT = '/tmp'
    $env:LIVE_PROXY_CTRL = "http://127.0.0.1:$proxyCtrlPort"
    $env:LIVE_RELAY_CTRL_A = "http://127.0.0.1:$ctrlRelayA"
    $env:LIVE_RELAY_CTRL_B = "http://127.0.0.1:$ctrlRelayB"
    $env:LIVE_REAL_DAEMON_ADDR = $realAddr
    $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'

    $runOut = Join-Path $testRoot 'live.out'
    $runErr = Join-Path $testRoot 'live.err'
    $dotnet = (Get-Command dotnet -ErrorAction Stop).Source
    $liveArgs = @('run', '--project', ('"{0}"' -f $harnessProject), '-c', 'Release', '--artifacts-path', ('"{0}"' -f (Join-Path $testRoot 'build')), '--', ('"{0}"' -f $pkg))
    if ($B10) { $liveArgs += '--b10' }
    $live = Start-Process -FilePath $dotnet -ArgumentList $liveArgs `
        -WorkingDirectory $repo -RedirectStandardOutput $runOut -RedirectStandardError $runErr -PassThru -WindowStyle Hidden
    $finished = $live.WaitForExit(420000)
    if (!$finished) { try { $live.Kill() } catch { } ; throw 'managed-batch live harness timed out' }
    $text = (Get-Content -Raw $runOut -ErrorAction SilentlyContinue) + (Get-Content -Raw $runErr -ErrorAction SilentlyContinue)
    $liveLog = Join-Path $outDir 'managed-batches-live.log'
    $text | Set-Content -LiteralPath $liveLog -Encoding utf8
    Write-Host $text
    foreach ($name in @('live-result.json')) {
        $source = Join-Path $evidence $name
        if (Test-Path -LiteralPath $source) { Copy-Item -LiteralPath $source -Destination (Join-Path $outDir $name) -Force }
    }
    $summary = [ordered]@{
        package = $pkg
        daemon_pid = $health.pid
        daemon_version = $health.version
        ssh_a_port = $sshPortA
        ssh_b_port = $sshPortB
        relay_a_port = $relayPortA
        relay_b_port = $relayPortB
        containers = @($containerA, $containerB)
        harness_exit = $live.ExitCode
        live_log = $liveLog
        live_log_sha256 = (Get-FileHashSafe $liveLog)
        finished_at = (Get-Date).ToString('o')
    }
    $summary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $outDir 'summary.json') -Encoding utf8
    $script:exit = if ($live.ExitCode -eq 0) { 0 } else { 1 }
    Write-Host "LIVE_EXIT=$($live.ExitCode) log=$liveLog"
}
finally {
    Stop-All
}
exit $script:exit
