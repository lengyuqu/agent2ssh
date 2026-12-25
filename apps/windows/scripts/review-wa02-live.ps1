param([Parameter(Mandatory)][string]$Daemon, [Parameter(Mandatory)][string]$Key,
      [int]$SshPort = 24891, [int]$DaemonPort = 24892,
      [Parameter(Mandatory)][string]$Marker)
$ErrorActionPreference = 'Stop'
$dir = [IO.Directory]::CreateTempSubdirectory('a2s-wa02-live-').FullName
$token = [Guid]::NewGuid().ToString('N') + [Guid]::NewGuid().ToString('N')
[IO.File]::WriteAllText((Join-Path $dir 'daemon.token'), $token)
@{schema_version=1;hosts=@(@{name='wa02';host='127.0.0.1';port=$SshPort;user='a2stest';key_path=$Key;tags=@('test')})} |
    ConvertTo-Json -Depth 8 | Set-Content -Encoding utf8 (Join-Path $dir 'hosts.json')
$policy = @('[[policies]]', 'name = "WA02 reject"', 'hosts = ["wa02"]',
    'command_pattern = "*WA02DENY*"', 'requires_approval = true', 'ttl_secs = 30')
$policy | Set-Content -Encoding utf8 (Join-Path $dir 'approval_policies.toml')
$legacySeed = @('[[playbooks]]', 'name = "wa02-legacy"', 'description = "before"',
    'steps = ["  printf legacy  "]', 'custom = "legacy-extension"')
$legacySeed | Set-Content -Encoding utf8 (Join-Path $dir 'playbooks.toml')
$info = [Diagnostics.ProcessStartInfo]::new((Resolve-Path $Daemon).Path)
$info.UseShellExecute = $false
$info.CreateNoWindow = $true
$info.Environment['AGENT2SSH_CONFIG_DIR'] = $dir
$info.Environment['AGENT2SSH_DAEMON_ADDR'] = "127.0.0.1:$DaemonPort"
$info.Environment['HOME'] = $dir
$info.Environment['USERPROFILE'] = $dir
$child = [Diagnostics.Process]::Start($info)
$base = "http://127.0.0.1:$DaemonPort"
$headers = @{Authorization="Bearer $token"}
function Request([string]$method, [string]$path, $body = $null) {
    $options = @{Uri="$base/$path"; Method=$method; Headers=$headers; NoProxy=$true; TimeoutSec=20; SkipHttpErrorCheck=$true}
    if ($null -ne $body) { $options.ContentType='application/json'; $options.Body=ConvertTo-Json -InputObject $body -Depth 30 -Compress }
    $r = Invoke-WebRequest @options
    $value = if ($r.Content) { $r.Content | ConvertFrom-Json -AsHashtable } else { $null }
    @{status=[int]$r.StatusCode;value=$value}
}
function Assert-Wa02([bool]$condition,[string]$message) { if (!$condition) { throw $message }; Write-Host "PASS $message" }
try {
    $health = $null
    for ($i=0; $i -lt 100 -and !$health; $i++) { Start-Sleep -Milliseconds 150; try { $health = Invoke-RestMethod "$base/health" -NoProxy -TimeoutSec 1 } catch {} }
    Assert-Wa02 ($null -ne $health -and @($health.capabilities) -contains 'playbooks.documents_checked') 'real daemon advertises raw checked saves'
    $legacyBefore = (Request Get 'playbooks').value | Where-Object name -eq 'wa02-legacy'
    Assert-Wa02 ($legacyBefore.custom -eq 'legacy-extension') 'legacy TOML extension is visible before migration'
    $legacyTyped = @{name='wa02-legacy';description='after';steps=@('  printf legacy  ');tags=@();risk_override=$null;advanced_steps=$null}
    Assert-Wa02 ((Request Post 'playbooks' $legacyTyped).status -eq 200) 'legacy typed client edits description'
    $legacyAfter = (Request Get 'playbooks').value | Where-Object name -eq 'wa02-legacy'
    Assert-Wa02 ($legacyAfter.custom -eq 'legacy-extension' -and $legacyAfter.steps[0] -ceq '  printf legacy  ') 'typed write preserves legacy extension and unchanged command'
    $doc = @{ name='wa02-live'; description='中文'; steps=@(); tags=@('live'); risk_override=$null; extra=@{nested=$null}; advanced_steps=@(
        @{command='printf %s {{x}}';description=$null;params=@(@{name='x';description=$null;default='captured';required=$true;extra=$null});capture_stdout_as='first'},
        @{command="printf '%s' {{first}} >> $Marker";description='变量';params=@()}) }
    $save = Request Post 'playbooks/documents' @{document=$doc; expected=$null}
    Assert-Wa02 ($save.status -eq 200) "create advanced-only definition ($($save.status))"
    $loaded = (Request Get 'playbooks/documents').value | Where-Object name -eq 'wa02-live'
    Assert-Wa02 ($loaded.extra.ContainsKey('nested') -and $null -eq $loaded.extra.nested -and $loaded.advanced_steps[0].params[0].default -eq 'captured') 'unknown fields and null survive daemon storage'
    $legacy = (Request Get 'playbooks').value | Where-Object name -eq 'wa02-live'
    Assert-Wa02 ($legacy.extra.ContainsKey('nested') -and $null -eq $legacy.extra.nested) 'standard list also exposes the exact definition'
    $changed = $loaded | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable
    $changed.description = '仅修改描述'
    $saved = Request Post 'playbooks/documents' @{document=$changed;expected=$loaded}
    Assert-Wa02 ($saved.status -eq 200) 'description-only atomic update'
    Assert-Wa02 ((Request Post 'playbooks/documents' @{document=$doc;expected=$loaded}).status -eq 409) 'stale save returns 409'
    Assert-Wa02 ((Request Post 'playbooks/wa02-live/dry-run' @{expected_playbook=$loaded;params=@{}}).status -eq 409) 'stale preview returns 409'
    Assert-Wa02 ((Request Post 'playbooks/wa02-live/dry-run' @{expected_playbook=$changed;params=@{}}).status -eq 200) 'valid preview'
    wsl.exe -d Ubuntu -- test ! -e $Marker
    Assert-Wa02 ($LASTEXITCODE -eq 0) 'preview executes no remote steps'
    $id = [Guid]::NewGuid().ToString()
    $start = Request Post 'playbooks/runs' @{run_id=$id;playbook='wa02-live';host='wa02';force=$false;params=@{};expected_playbook=$changed;source='native'}
    Assert-Wa02 ($start.status -eq 200 -or $start.status -eq 202) "background run accepted ($($start.status))"
    $run = $null
    for ($i=0; $i -lt 120; $i++) { Start-Sleep -Milliseconds 250; $run = Request Get "playbooks/runs/$id"; if ($run.value.finished) { break } }
    Assert-Wa02 ($run.status -eq 200 -and $run.value.finished -and $run.value.outcome.result.success) "same run_id completes ($id)"
    $contents = wsl.exe -d Ubuntu -- cat $Marker
    Assert-Wa02 ($contents -eq 'captured') 'first-step runtime variable reaches second step exactly once'
    # Forward the start to the real daemon, then reset the response. Query only
    # the original run id; count POSTs and remote marker writes independently.
    $proxyPort = $DaemonPort + 1
    $controlPort = $DaemonPort + 2
    $proxyScript = Join-Path $PSScriptRoot 'fixture-proxy.py'
    $proxy = Start-Process -FilePath 'python.exe' -ArgumentList @($proxyScript, '--listen', "$proxyPort",
        '--upstream', "127.0.0.1:$DaemonPort", '--control', "$controlPort") -PassThru -WindowStyle Hidden
    try {
        $control = "http://127.0.0.1:$controlPort"
        $ready = $false
        for ($i=0; $i -lt 60 -and !$ready; $i++) {
            Start-Sleep -Milliseconds 100
            try { $null = Invoke-RestMethod "$control/stats" -NoProxy -TimeoutSec 1; $ready = $true } catch {}
        }
        Assert-Wa02 $ready 'fault proxy ready'
        $rules = @{op='set';rules=@{'/playbooks/runs'=@{mode='drop';method='POST';exact=$true;times=1}}}
        $null = Invoke-RestMethod "$control/" -Method Post -NoProxy -ContentType 'application/json' -Body (ConvertTo-Json $rules -Depth 8)
        $lostId = [Guid]::NewGuid().ToString()
        $lostBody = @{run_id=$lostId;playbook='wa02-live';host='wa02';force=$false;params=@{};expected_playbook=$changed;source='native'}
        $lost = $false
        try {
            $null = Invoke-WebRequest "http://127.0.0.1:$proxyPort/playbooks/runs" -Method Post -NoProxy -TimeoutSec 15 -Headers $headers -ContentType 'application/json' -Body (ConvertTo-Json $lostBody -Depth 30 -Compress)
        } catch { $lost = $true }
        Assert-Wa02 $lost 'start response was deliberately lost'
        for ($i=0; $i -lt 120; $i++) { Start-Sleep -Milliseconds 250; $recovered = Request Get "playbooks/runs/$lostId"; if ($recovered.value.finished) { break } }
        Assert-Wa02 ($recovered.status -eq 200 -and $recovered.value.finished -and $recovered.value.outcome.result.success) 'original run id recovers the result'
        $stats = Invoke-RestMethod "$control/stats" -NoProxy
        Assert-Wa02 (@($stats.requests | Where-Object { $_.path -eq '/playbooks/runs' -and $_.method -eq 'POST' }).Count -eq 1) 'lost start was sent once'
        $contents = wsl.exe -d Ubuntu -- cat $Marker
        Assert-Wa02 ($contents -eq 'capturedcaptured') 'lost response caused exactly one additional remote execution'
        # Repeat with the actual Windows DaemonClient implementation. Reset the
        # one-shot fault and observe its status reads through the same proxy.
        $null = Invoke-RestMethod "$control/" -Method Post -NoProxy -ContentType 'application/json' -Body (ConvertTo-Json $rules -Depth 8)
        $env:WA02_PROXY = "http://127.0.0.1:$proxyPort/"
        $env:WA02_PID = "$($health.pid)"
        $env:WA02_CONFIG = $dir
        $env:WA02_TOKEN = $token
        $clientProject = Join-Path $PSScriptRoot 'wa02-client-live/Wa02ClientLive.csproj'
        & dotnet run --project $clientProject -c Release
        Assert-Wa02 ($LASTEXITCODE -eq 0) 'Windows daemon client recovered the dropped start response'
        $stats = Invoke-RestMethod "$control/stats" -NoProxy
        Assert-Wa02 (@($stats.requests | Where-Object { $_.path -eq '/playbooks/runs' -and $_.method -eq 'POST' }).Count -eq 2) 'Windows client did not resend the start'
        $reads = @($stats.requests | Where-Object { $_.method -eq 'GET' -and $_.path -match '^/playbooks/runs/[0-9a-f-]+$' } | ForEach-Object path | Select-Object -Unique)
        Assert-Wa02 ($reads.Count -eq 1) 'Windows client polled one original run id'
        $contents = wsl.exe -d Ubuntu -- cat $Marker
        Assert-Wa02 ($contents -eq 'capturedcapturedcaptured') 'Windows client lost-response run executed exactly once'
        $cancelRules = @{op='set';rules=@{
            '/playbooks/runs'=@{mode='drop';method='POST';exact=$true;times=1};
            '/playbooks/runs/'=@{mode='delay';method='GET';seconds=8;times=1}}}
        $null = Invoke-RestMethod "$control/" -Method Post -NoProxy -ContentType 'application/json' -Body (ConvertTo-Json $cancelRules -Depth 8)
        $env:WA02_CANCEL_DURING_POLL = '1'
        & dotnet run --project $clientProject -c Release
        Remove-Item Env:WA02_CANCEL_DURING_POLL
        Assert-Wa02 ($LASTEXITCODE -eq 0) 'cancelled status read retains the original run id'
        $stats = Invoke-RestMethod "$control/stats" -NoProxy
        $reads = @($stats.requests | Where-Object { $_.method -eq 'GET' -and $_.path -match '^/playbooks/runs/[0-9a-f-]+$' } | ForEach-Object path | Select-Object -Unique)
        Assert-Wa02 ($reads.Count -eq 2) 'cancelled run used one additional original run id'
        $cancelRun = Request Get ($reads[1].TrimStart('/'))
        for ($i=0; $i -lt 120 -and !$cancelRun.value.finished; $i++) { Start-Sleep -Milliseconds 250; $cancelRun = Request Get ($reads[1].TrimStart('/')) }
        Assert-Wa02 ($cancelRun.value.finished -and $cancelRun.value.outcome.result.success) 'cancelled status request did not rerun or lose daemon result'
        $contents = wsl.exe -d Ubuntu -- cat $Marker
        Assert-Wa02 ($contents -eq 'capturedcapturedcapturedcaptured') 'cancelled status query did not repeat execution'
    } finally { if (!$proxy.HasExited) { $proxy.Kill(); $proxy.WaitForExit() } }
    $simple = @{name='wa02-simple';description='ordinary';steps=@("printf simple >> $Marker");tags=@('simple');risk_override=$null;advanced_steps=$null}
    Assert-Wa02 ((Request Post 'playbooks/documents' @{document=$simple;expected=$null}).status -eq 200) 'ordinary playbook saved'
    Assert-Wa02 ((Request Post 'playbooks/wa02-simple/dry-run' @{expected_playbook=$simple;params=@{}}).status -eq 200) 'ordinary playbook previewed'
    $simpleId = [Guid]::NewGuid().ToString()
    Assert-Wa02 ((Request Post 'playbooks/runs' @{run_id=$simpleId;playbook='wa02-simple';host='wa02';force=$false;params=@{};expected_playbook=$simple;source='native'}).status -eq 200) 'ordinary playbook started'
    for ($i=0; $i -lt 120; $i++) { Start-Sleep -Milliseconds 250; $simpleRun = Request Get "playbooks/runs/$simpleId"; if ($simpleRun.value.finished) { break } }
    Assert-Wa02 ($simpleRun.value.finished -and $simpleRun.value.outcome.result.success) 'ordinary playbook finished'
    $contents = wsl.exe -d Ubuntu -- cat $Marker
    Assert-Wa02 ($contents -eq 'capturedcapturedcapturedcapturedsimple') 'ordinary playbook executed exactly once'
    $denied = @{name='wa02-denied';description='approval';steps=@("printf WA02DENY >> $Marker");tags=@();risk_override=$null;advanced_steps=$null}
    Assert-Wa02 ((Request Post 'playbooks/documents' @{document=$denied;expected=$null}).status -eq 200) 'create approval definition'
    $denyId = [Guid]::NewGuid().ToString()
    $start = Request Post 'playbooks/runs' @{run_id=$denyId;playbook='wa02-denied';host='wa02';force=$false;params=@{};expected_playbook=$denied;source='native'}
    Assert-Wa02 ($start.status -eq 200 -or $start.status -eq 202) 'approval run accepted'
    $card = $null
    for ($i=0; $i -lt 100 -and !$card; $i++) { Start-Sleep -Milliseconds 200; $card = @((Request Get 'approvals').value | Where-Object { $_.status -eq 'pending' }) | Select-Object -First 1 }
    Assert-Wa02 ($null -ne $card) 'real approval created'
    Assert-Wa02 ((Request Post "approvals/$($card.id)/reject" @{}).status -eq 200) 'real approval rejected'
    for ($i=0; $i -lt 100; $i++) { Start-Sleep -Milliseconds 200; $r = Request Get "playbooks/runs/$denyId"; if ($r.value.finished) { break } }
    Assert-Wa02 ($r.value.finished) 'rejected run completed'
    $contents = wsl.exe -d Ubuntu -- cat $Marker
    Assert-Wa02 ($contents -eq 'capturedcapturedcapturedcapturedsimple') 'approval rejection executes zero additional steps'
    $env:WA02_PROXY = "$base/"
    $env:WA02_PID = "$($health.pid)"
    $env:WA02_CONFIG = $dir
    $env:WA02_TOKEN = $token
    $env:WA02_DENIED_RUN = '1'
    $clientOut = Join-Path $dir 'denied-client.out'
    $clientErr = Join-Path $dir 'denied-client.err'
    $deniedClient = Start-Process -FilePath 'dotnet.exe' -ArgumentList @('run','--project',$clientProject,'-c','Release') -RedirectStandardOutput $clientOut -RedirectStandardError $clientErr -WindowStyle Hidden -PassThru
    try {
        $card = $null
        for ($i=0; $i -lt 150 -and !$card; $i++) {
            Start-Sleep -Milliseconds 200
            $card = @((Request Get 'approvals').value | Where-Object { $_.status -eq 'pending' }) | Select-Object -First 1
            if ($deniedClient.HasExited -and !$card) { break }
        }
        Assert-Wa02 ($null -ne $card) 'Windows client run created a real approval'
        Assert-Wa02 ((Request Post "approvals/$($card.id)/reject" @{}).status -eq 200) 'Windows client approval rejected'
        Assert-Wa02 ($deniedClient.WaitForExit(30000)) 'Windows client received terminal failure'
        $clientText = (Get-Content -Raw -LiteralPath $clientOut) + (Get-Content -Raw -LiteralPath $clientErr)
        Assert-Wa02 ($deniedClient.ExitCode -eq 0 -and $clientText -like '*known terminal failure with its run_id*') 'Windows client classifies rejected run as known failure'
        $contents = wsl.exe -d Ubuntu -- cat $Marker
        Assert-Wa02 ($contents -eq 'capturedcapturedcapturedcapturedsimple') 'Windows client rejection dispatched no command'
    } finally {
        if (!$deniedClient.HasExited) { $deniedClient.Kill(); $deniedClient.WaitForExit() }
        Remove-Item Env:WA02_DENIED_RUN -ErrorAction SilentlyContinue
    }
}
finally {
    if (!$child.HasExited) { $child.Kill(); $child.WaitForExit() }
    $resolved = [IO.Path]::GetFullPath($dir)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if (!$resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolved) -notlike 'a2s-wa02-live-*') { throw 'Refusing to remove an unexpected fixture path' }
    Remove-Item -LiteralPath $resolved -Recurse -Force
    Write-Host 'Isolated daemon config removed'
}
