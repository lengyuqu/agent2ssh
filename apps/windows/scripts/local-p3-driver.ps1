#requires -Version 7.3
# Local driver: run the P3 feature suite against a fresh isolated fixture.
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory = 'D:\vibercodeing\agent2ssh\apps\windows\artifacts\P3 clean shots')

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
$test = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-P3CLEAN-').FullName
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = $listener.LocalEndpoint.Port
$listener.Stop()
$addr = "127.0.0.1:$port"
$env:AGENT2SSH_CONFIG_DIR = $test
$env:AGENT2SSH_DAEMON_ADDR = $addr
$env:HOME = $test
$env:USERPROFILE = $test
$env:CODEBUDDY_CONFIG_DIR = Join-Path $test 'codebuddy'
$env:AGENT2SSH_TEST_P3_SCREENSHOT = $OutputDirectory
try {
    @{ schema_version = 8; hosts = @(
        @{ name = 'p3-alpha'; host = '127.0.0.1'; port = 2202; user = 'p3user'; group = 'p3'; tags = @('p3') },
        @{ name = 'p3-beta'; host = '127.0.0.1'; port = 2203; user = 'p3user'; group = 'p3'; tags = @('p3') }
    ) } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $test 'hosts.json') -Encoding utf8
    @'
[[policies]]
name = "P3 synthetic locate"
hosts = ["p3-alpha"]
command_pattern = "*P3APPROVE*"
requires_approval = true
ttl_secs = 60
'@ | Set-Content -LiteralPath (Join-Path $test 'approval_policies.toml') -Encoding utf8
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
    Write-Host "P3 fixture dir=$test port=$port pid=$($health.pid)"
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
    $viewLog = Join-Path $test 'p3-view.log'
    & pwsh -NoProfile -File "$PSScriptRoot/test-view.ps1" -Package $pkg -P3Fixture *> $viewLog
    $code = $LASTEXITCODE
    Get-Content -LiteralPath $viewLog -Tail 45
    Write-Host "VIEW_EXIT=$code"
    if ($code -ne 0) { throw "P3 view failed with exit code $code" }
}
finally {
    try { & $cli daemon stop | Out-Null } catch { }
    Write-Host "TESTDIR=$test"
}
