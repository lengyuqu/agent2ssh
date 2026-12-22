#requires -Version 7.3
<#
  Isolated driver for the Windows P3 feature acceptance run (PW18 F70, PW22, PW25).

  It starts a private daemon on a random loopback port with a throwaway config directory,
  seeds synthetic hosts and an approval policy, writes the import bundles, then runs
  test-view.ps1 -P3Fixture against the packaged WinUI app. Nothing touches the operator's
  real hosts, SSH config or daemon.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$OutputEncoding = [System.Text.UTF8Encoding]::new()
$pkg = (Resolve-Path -LiteralPath $Package).Path
$root = (Resolve-Path "$PSScriptRoot/..").Path
$cli = Join-Path $pkg 'tools/agent2ssh.exe'

function Get-LoopbackPort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}

$test = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-P3-').FullName
$port = Get-LoopbackPort
$addr = "127.0.0.1:$port"
$env:AGENT2SSH_CONFIG_DIR = $test
$env:AGENT2SSH_DAEMON_ADDR = $addr
$env:HOME = $test
$env:USERPROFILE = $test
$env:CODEBUDDY_CONFIG_DIR = Join-Path $test 'codebuddy'
if ($OutputDirectory) {
    $env:AGENT2SSH_TEST_P3_SCREENSHOT = (Join-Path $OutputDirectory 'shots')
}
$result = 1
try {
    # Synthetic hosts only. They are never connected to: the P3 tests do not open SSH sessions.
    $seed = @{
        schema_version = 1
        hosts = @(
            @{ name = 'p3-alpha'; host = '127.0.0.1'; port = 2202; user = 'p3user'; group = 'p3'; tags = @('p3') },
            @{ name = 'p3-beta'; host = '127.0.0.1'; port = 2203; user = 'p3user'; group = 'p3'; tags = @('p3') }
        )
    }
    $seed | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $test 'hosts.json') -Encoding utf8
    @'
[[policies]]
name = "P3 synthetic locate"
hosts = ["p3-alpha"]
command_pattern = "*P3APPROVE*"
requires_approval = true
ttl_secs = 60
'@ | Set-Content -LiteralPath (Join-Path $test 'approval_policies.toml') -Encoding utf8

    # Redirect the CLI output to files: a daemon that inherits the caller's stdout keeps that
    # pipe open for its whole life, so a caller that captures the output never sees it close.
    $cliStart = Start-Process -FilePath $cli -ArgumentList @('daemon', 'start') -WorkingDirectory (Split-Path $cli) `
        -RedirectStandardOutput (Join-Path $test 'cli-start.out.log') -RedirectStandardError (Join-Path $test 'cli-start.err.log') `
        -NoNewWindow -PassThru
    if (-not $cliStart.WaitForExit(20000)) { try { $cliStart.Kill() } catch { } }
    if ($cliStart.ExitCode -ne 0) { throw "daemon start failed ($($cliStart.ExitCode))" }
    $health = $null
    for ($i = 0; $i -lt 80 -and !$health; $i++) {
        Start-Sleep -Milliseconds 200
        try { $health = Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$health -or !$health.ok) { throw 'isolated daemon did not become healthy' }
    $token = (Get-Content -Raw -LiteralPath (Join-Path $test 'daemon.token')).Trim()
    $headers = @{ Authorization = "Bearer $token" }
    $export = Invoke-RestMethod "http://$addr/config/export" -NoProxy -TimeoutSec 10 -Headers $headers
    Write-Host "P3 fixture daemon pid=$($health.pid) config=$test"
    $alpha = $export.hosts | Where-Object { $_.name -eq 'p3-alpha' } | Select-Object -First 1
    if (!$alpha) { throw 'export did not return seeded host p3-alpha' }

    function Write-Bundle([string]$name, $hosts, $rules = $null, $playbooks = $null) {
        $bundle = [ordered]@{ hosts = @($hosts) }
        if ($null -ne $rules) { $bundle['risk_rules'] = [string]$rules }
        if ($null -ne $playbooks) { $bundle['playbooks'] = [string]$playbooks }
        $bundle | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $test $name) -Encoding utf8
    }
    function Clone-Host($h) { $h | ConvertTo-Json -Depth 12 | ConvertFrom-Json }
    $gamma = Clone-Host $alpha; $gamma.name = 'p3-gamma'
    $delta = Clone-Host $alpha; $delta.name = 'p3-delta'
    $echo = Clone-Host $alpha; $echo.name = 'p3-echo'
    $betaChanged = Clone-Host ($export.hosts | Where-Object { $_.name -eq 'p3-beta' } | Select-Object -First 1)
    $betaChanged.port = 2299
    Write-Bundle 'preview.json' @($alpha, $betaChanged, $gamma)
    Write-Bundle 'apply.json' @($delta)
    Write-Bundle 'partial.json' @($echo) "[high]`npatterns = [`"*a2s_p3_partial*`"]" "[[playbooks]]`nname = `"p3-check`"`ndescription = `"P3 synthetic`"`nsteps = [`"echo p3`"]"
    '{ "x": 1 }' | Set-Content -LiteralPath (Join-Path $test 'bad.json') -Encoding utf8

    $viewArgs = @('-NoProfile', '-File', "$PSScriptRoot/test-view.ps1", '-Package', $pkg, '-P3Fixture')
    # The view script starts the packaged app, and that app inherits the standard streams: the
    # pipe would stay open for the app's whole life and the caller would never see it close.
    # Send the child's output to a file instead.
    $viewLog = Join-Path $test 'p3-view.log'
    & pwsh @viewArgs *> $viewLog
    $result = $LASTEXITCODE
    Get-Content -LiteralPath $viewLog -Tail 40
    if ($result -ne 0) { throw "P3 view failed with exit code $result" }
    if (!(Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 3).ok) {
        throw 'the shared daemon did not survive closing the window'
    }
    Write-Host 'P3 DRIVER PASS'
}
finally {
    if (Test-Path -LiteralPath (Join-Path $test 'daemon.pid')) {
        $stopped = 1
        try { & $cli daemon stop; $stopped = $LASTEXITCODE } catch { }
        if ($stopped -ne 0) {
            $pidFile = Join-Path $test 'daemon.pid'
            if (Test-Path -LiteralPath $pidFile) {
                $daemonPid = [int](Get-Content -Raw -LiteralPath $pidFile).Trim()
                Stop-Process -Id $daemonPid -Force -ErrorAction SilentlyContinue
            }
        }
    }
    foreach ($file in Get-ChildItem -LiteralPath $test -File -Recurse -ErrorAction SilentlyContinue) {
        try { if ($file.IsReadOnly) { $file.IsReadOnly = $false } } catch { }
    }
    Remove-Item -LiteralPath $test -Recurse -Force -ErrorAction SilentlyContinue
}
exit $result
