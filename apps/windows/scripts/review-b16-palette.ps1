#requires -Version 7.3
<#
.SYNOPSIS
Review the registered MCP palette with isolated daemons and real Docker OpenSSH.
.DESCRIPTION
Use -FixtureOnly to run the broker contract without opening WinUI. Otherwise use pwsh -STA.
The packaged application must include MenuRegisteredPalette. Product read traces
are tracked separately from intentional fixture operations.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$FixtureOnly,
    [switch]$B19Operations,
    [string]$DockerPath = 'docker.exe'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for WinUI checks.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
foreach ($file in $appPath, $cli, (Join-Path $packageRoot 'tools/agent2ssh-daemon.exe')) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command $DockerPath -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [Guid]::NewGuid().ToString('N').Substring(0,12)
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b16-palette-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b16-palette-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$containers = [Collections.Generic.List[hashtable]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$checks = [Collections.Generic.List[string]]::new()
$label = 'io.agent2ssh.b16-palette'
$image = 'agent2ssh-windows-sshd:local'
$hostAlias = 'b16 stage worker'
$hiddenAlias = 'b16-hidden-host'
$fullAlias = 'b16-peer'
$limitedAlias = 'b16-limited'
$app = $main = $palette = $failure = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 24) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($value = & $condition) { return $value } }
        catch [System.Net.Http.HttpRequestException], [System.Management.Automation.MethodInvocationException] {
            if ($_.Exception.InnerException -and $_.Exception.InnerException.GetType().Name -notin
                'ElementNotAvailableException', 'HttpRequestException', 'InvalidOperationException', 'TaskCanceledException') { throw }
        }
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'WebException', 'TaskCanceledException') { throw }
        }
        Start-Sleep -Milliseconds 130
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $number = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($number))
    $number
}
function Evidence([string]$name, $value) {
    ConvertTo-Json -InputObject $value -Depth 18 |
        Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8NoBOM
}
function Run-Process([string]$file, [string[]]$arguments, $service = $null, [switch]$pipe) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -cne $appPath
    $start.WorkingDirectory = if ($file -in $appPath, $cli) { Split-Path -Parent $file } else { $temp }
    $start.RedirectStandardOutput = $start.RedirectStandardError = $pipe.IsPresent
    $start.RedirectStandardInput = $file -ceq $docker
    if ($service) {
        foreach ($key in 'AGENT2SSH_CONFIG_DIR','APPDATA','LOCALAPPDATA','HOME','USERPROFILE') {
            $start.Environment[$key] = $service.config
        }
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $service.address
        foreach ($key in 'AGENT2SSH_DAEMON_TOKEN','AGENT2SSH_DAEMON_URL','COMPLETE') {
            [void]$start.Environment.Remove($key)
        }
    }
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    $children.Add($process)
    $process
}
function Fixture-Cli($service, [string[]]$arguments, [switch]$lifecycle) {
    $process = Run-Process $cli $arguments $service -pipe:(!$lifecycle)
    if (!$lifecycle) { $stdOut = $process.StandardOutput.ReadToEndAsync(); $stdErr = $process.StandardError.ReadToEndAsync() }
    Check ($process.WaitForExit(20000) -and $process.ExitCode -eq 0) "Fixture CLI $($arguments -join ' ') failed."
    if (!$lifecycle) {
        Check ($stdOut.Wait(4000) -and $stdErr.Wait(4000)) 'Fixture CLI output did not close.'
        $stdOut.GetAwaiter().GetResult()
    }
}
function Docker([string[]]$arguments) {
    $output = & $docker @arguments
    Check ($LASTEXITCODE -eq 0) "Fixture Docker $($arguments[0]) failed."
    ($output -join "`n").Trim()
}
function Assert-Container($fixture) {
    $actual = Docker @('inspect','--format', ('{{index .Config.Labels "' + $label + '"}}'),$fixture.name)
    Check ($actual -ceq $run) 'The SSH container is not owned by this fixture.'
}
function Start-SSH([string]$side) {
    $fixture = @{ name = "a2s-b16-palette-$run-$side"; port = (Port); key = (Join-Path $temp "ssh-$side") }
    $containers.Add($fixture)
    $process = Run-Process $docker @('run','--pull=never','--rm','-i','--name',$fixture.name,
        '--label',"$label=$run",'--publish',"127.0.0.1:$($fixture.port):$($fixture.port)",
        '-e','A2S_FIXTURE_LISTEN=0.0.0.0',$image,"$($fixture.port)",'/tmp/fixture-client','sftp',$side) -pipe
    $ready = $process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(40)).GetAwaiter().GetResult()
    Check ($ready -match '^READY (.+)$') "OpenSSH $side did not start."
    $fixture.user = $ready.Substring(6)
    Assert-Container $fixture
    $null = Docker @('cp',"$($fixture.name):/tmp/fixture-client",$fixture.key)
    $fixture
}
function Api($service, [string]$path, [string]$method = 'GET', $data = $null, [switch]$raw) {
    $request = @{ Uri = "http://$($service.address)$path"; Method = $method; NoProxy = $true; TimeoutSec = 15
        Headers = @{ Authorization = "Bearer $($service.token)" } }
    if ($service.health) { $request.Headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    if ($null -ne $data) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $data -Depth 12 -Compress }
    if ($raw) { return Invoke-WebRequest @request -SkipHttpErrorCheck }
    Invoke-RestMethod @request
}
function Trace($service) {
    if ($service.control) { (Invoke-RestMethod "http://$($service.control)/stats" -NoProxy -TimeoutSec 3).requests }
}
function Start-ServiceFixture([string]$side, $ssh, [switch]$relay) {
    $service = @{
        config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        address = "127.0.0.1:$(Port)"; ssh = $ssh
    }
    $services.Add($service)
    $service.target = [ordered]@{ name = $hostAlias; host = '127.0.0.1'; port = $ssh.port; user = $ssh.user; key_path = $ssh.key }
    $hidden = [ordered]@{ name = $hiddenAlias; host = '127.0.0.1'; port = (Port); user = $ssh.user; key_path = $ssh.key }
    @{ schema_version = 1; hosts = @($service.target, $hidden) } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $service.config 'hosts.json') -Encoding utf8NoBOM
    $service.started = $true
    Fixture-Cli $service @('daemon','start') -lifecycle
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    $service.health = Await { $health = Api $service '/health'; if ($health.ok) { $health } } "Daemon $side not ready."
    Check (($service.health.config_dir -replace '^[\\]{2}\?[\\]', '') -ieq $service.config) "Daemon $side has the wrong configuration folder."
    if ($relay) {
        $service.relay = "127.0.0.1:$(Port)"
        $service.control = "127.0.0.1:$(Port)"
        $null = Run-Process $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),
            '--listen',$service.relay.Split(':')[1],'--upstream',$service.address,
            '--control',$service.control.Split(':')[1],'--semantic-trace') -pipe
        $null = Await { Invoke-RestMethod "http://$($service.control)/stats" -NoProxy -TimeoutSec 2 } "Peer relay not ready."
    }
    $service
}
function Register([switch]$Changed) {
    $registration = @"
[[remotes]]
alias = "$fullAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"

[[remotes]]
alias = "$limitedAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"
[remotes.scope]
allowed_hosts = ["$hostAlias"]

"@
    if ($Changed) { $registration = $registration.Replace("[[remotes]]", "# revision update" + [Environment]::NewLine + "[[remotes]]"); $registration = $registration.Replace('allowed_hosts = ["', 'allowed_hosts = ["not-the-original-host", "') }
    $registration | Set-Content -LiteralPath (Join-Path $broker.config 'remotes.toml') -Encoding utf8NoBOM
    (Fixture-Cli $broker @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision
}
function Prefix([string]$alias, [string]$revision, $service) { "/remote-workflow/$alias/$revision/$($service.health.instance_id)" }
function Read-Binding([string]$alias, [string]$revision) {
    Api $broker '/remote-workflow/bind' POST @{ alias = $alias; registry = $revision }
}
function Property([string]$kind, $value) {
    $element = [Windows.Automation.AutomationElement]
    $property = switch ($kind) {
        id { $element::AutomationIdProperty }
        pid { $element::ProcessIdProperty }
        selectable { $element::IsSelectionItemPatternAvailableProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Find($window, [string]$id) {
    if ($window) { $window.FindFirst([Windows.Automation.TreeScope]::Descendants, (Property id $id)) }
}
function Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Control([string]$id) { Find $palette "RegisteredPalette$id" }
function Read-Label([string]$id) {
    $control = Control $id
    if ($control) { $control.Current.Name }
}
function Activate-Control($control) { $control.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click([string]$id) {
    Activate-Control (Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Palette control $id unavailable.")
}
. "$PSScriptRoot/registered-selection.ps1"
function Select-Service([string]$alias) {
    $box = Await { $item = Control Service; if ($item -and $item.Current.IsEnabled) { $item } } 'Service picker unavailable.'
    $expand = $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    try {
        $item = Await {
            foreach ($window in @($box) + @(Windows)) {
                foreach ($row in $window.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) {
                    if ($row.Current.Name -ceq $alias) { return $row }
                }
            }
        } "Service choice $alias unavailable."
        Select-RegisteredRow $box $item $expand $alias
    } catch { throw }
}
function Text-Value([string]$id) {
    $control = Control $id
    $pattern = $null
    if ($control -and $control.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        return $pattern.Current.Value
    }
    if ($control) { return $control.Current.Name }
}
function Set-Text([string]$id, [string]$text) {
    $control = Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Palette input $id unavailable."
    $control.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($text)
}
function Open-Palette {
    $script:app = Run-Process $appPath @() $broker
    $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $script:main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    $null = Await {
        $info = Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue
        $info -match 'event stream client connected'
    } 'WinUI did not connect to the isolated broker.'
    Activate-Control (Await { Find $main 'TopMenuTools' } 'Main navigation menu unavailable.')
    Expand-ReviewRegisteredMenu $main
    Activate-Control (Await { Windows | ForEach-Object { Find $_ 'MenuRegisteredPalette' } | Select-Object -First 1 } 'Registered palette menu unavailable.')
    $script:palette = Await { Windows | Where-Object { Find $_ 'RegisteredPaletteService' } | Select-Object -First 1 } 'Registered palette window did not open.'
}
function Login-Count($ssh) {
    Assert-Container $ssh
    [int](Docker @('exec',$ssh.name,'bash','/tmp/a2s-sftp-login-count'))
}
function Api-Error($service, [string]$path, $body, [int]$status, [string]$message) {
    $reply = Api $service $path POST $body -raw
    Check ([int]$reply.StatusCode -eq $status) "$message HTTP $($reply.StatusCode) $($reply.Content)"
}
function Mutation-Count {
    @((Trace $peer) | Where-Object method -CEQ POST | Where-Object { $_.path -match '/(sftp/write|exec|tasks)$' }).Count
}

try {
    $null = Docker @('image','inspect','--format','{{.Id}}',$image)
    $left = Start-SSH 'a'
    $right = Start-SSH 'b'
    $broker = Start-ServiceFixture 'broker' $left
    $peer = Start-ServiceFixture 'peer' $right -relay
    Check ($peer.health.instance_id -cne $broker.health.instance_id) 'Daemons must have different instances.'
    $revision = Register
    $primaryPath = Prefix $fullAlias $revision $peer
    $limitedPath = Prefix $limitedAlias $revision $peer
    $first = Read-Binding $fullAlias $revision
    $limited = Read-Binding $limitedAlias $revision
    $remoteProfile = $first.hosts | Where-Object name -CEQ $hostAlias
    $boundRoute = $first.routes | Where-Object { $_.host -ceq $hostAlias }
    Check ($remoteProfile.port -eq $right.port -and $first.advanced -and !$limited.advanced -and
        $first.health.instance_id -ceq $peer.health.instance_id -and $boundRoute.profiles[0].name -ceq $hostAlias) 'Registered host alias was not bound to the peer.'
    $route = @{ profiles = @($boundRoute.profiles); proxies = @($boundRoute.proxies) }
    $wrong = @{ profiles = @($broker.target); proxies = @() }
    $file = "/tmp/B16 $run Palette file"
    $leftLogins = Login-Count $left
    $plan = Api $broker "$primaryPath/exec/preview" POST @{ host = $hostAlias; command = 'printf b16-placeholder' }
    Check ($plan.targets[0].host -ceq $hostAlias) 'Execution preview did not retain the exact host alias.'
    $response = Api $broker "$primaryPath/ping" POST @{
        hosts = @($hostAlias); expected_routes = @($route); timeout_secs = 10
    }
    Check (@($response)[0].host -ceq $hostAlias -and @($response)[0].reachable) 'Bound SSH ping failed.'
    Pass 'Real dual-daemon bind, execution preview and SSH ping preserved the exact spaced alias.'
    if ($B19Operations) {
        $execution = Api $broker "$primaryPath/exec" POST @{
            host = $hostAlias; expected_route = $route; command = 'printf B19-fixture-exec'; timeout_secs = 10
            request_id = [Guid]::NewGuid().ToString('D')
        }
        Check ($execution.host -ceq $hostAlias -and $execution.stdout -ceq 'B19-fixture-exec' -and $execution.exit_code -eq 0) `
            'Bound execution returned another target or result.'
        $encodedHost = [Uri]::EscapeDataString($hostAlias)
        $audit = Api $broker "$primaryPath/audit?host=$encodedHost&limit=100"
        $approvals = Api $broker "$primaryPath/approvals" -raw
        Check (($audit | ConvertTo-Json -Depth 12 -Compress) -match 'B19-fixture-exec' -and
            [int]$approvals.StatusCode -eq 200 -and $approvals.Content -match '^\s*\[') 'Default review reads did not return the selected service.'
        Pass 'Real bound command receipt, matching host-filtered audit and approval inventory.'
    }

    $start = Api $broker "$primaryPath/tasks" POST @{
        host = $hostAlias; expected_route = $route; command = 'printf b16-task'; timeout_secs = 15; force = $false
        request_id = [Guid]::NewGuid().ToString('D')
    }
    $id = $start.task_id
    Check ([bool]$id) 'Background task did not return its full ID.'
    $null = Await { (Api $broker "$primaryPath/tasks/$id").finished } 'Fixture task did not finish.'
    $task = Api $broker "$primaryPath/tasks/$id/result"
    Check ($task.result.stdout -ceq 'b16-task') 'Task result did not match the submitted command.'
    $outputPage = Api $broker "$primaryPath/tasks/$id/output" POST @{ stdout_offset = 0; stderr_offset = 0; max_bytes = 128 }
    Check ($outputPage.stdout.next_offset -eq 8) 'Task output cursor was not returned.'
    Pass 'Background task start, status, result and output cursors used the same full ID.'

    $content = 'REGISTERED-PALETTE'
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($content))
    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($content))).ToLowerInvariant()
    $explicitWrite = @{
        host = $hostAlias; path = $file; expected_route = $route; content_base64 = $payload; verify = $true; append = $false
    }
    $receipt = Api $broker "$primaryPath/sftp/write" POST $explicitWrite
    Check ($receipt.path -ceq $file -and $receipt.verified -and $receipt.sha256 -ceq $digest -and !$receipt.replaced) 'Exclusive write receipt mismatch.'
    $readRequest = @{ host = $hostAlias; path = $file; expected_route = $route; offset = 0; max_bytes = 4096 }
    $read = Api $broker "$primaryPath/sftp/read" POST $readRequest
    Check ($read.path -ceq $file -and $read.sha256 -ceq $digest -and $read.content_base64 -ceq $payload) 'File content or case-sensitive path mismatch.'
    $page = Api $broker "$primaryPath/sftp/entries" POST @{ host = $hostAlias; path = '/tmp'; expected_route = $route; offset = 0; limit = 100 }
    Check (@($page.entries | Where-Object path -CEQ $file).Count -eq 1) 'Directory list missed the exact path.'
    $replacement = [Text.Encoding]::UTF8.GetBytes('replacement')
    $replacementDigest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($replacement)).ToLowerInvariant()
    $replaceWrite = $explicitWrite.Clone()
    $replaceWrite.expected_sha256 = $digest
    $replaceWrite.content_base64 = [Convert]::ToBase64String($replacement)
    $replaceReceipt = Api $broker "$primaryPath/sftp/write" POST $replaceWrite
    Check ($replaceReceipt.verified -and $replaceReceipt.replaced -and $replaceReceipt.sha256 -ceq $replacementDigest) 'Replacement receipt mismatch.'
    $appendWrite = $explicitWrite.Clone()
    $appendWrite.expected_sha256 = $replacementDigest
    $appendWrite.append = $true
    $bytes = [Text.Encoding]::UTF8.GetBytes("replacement$content")
    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    $appendReceipt = Api $broker "$primaryPath/sftp/write" POST $appendWrite
    Check ($appendReceipt.verified -and $appendReceipt.replaced -and $appendReceipt.sha256 -ceq $digest) 'Append receipt mismatch.'
    $root = "/tmp/B16 $run Directory"
    $targetFile = "$root/Exact case.txt"
    $items = @(
        @{ operation = 'mkdir'; host = $hostAlias; path = $root; exclusive = $true; expected_route = $route }
        @{ operation = 'rename'; host = $hostAlias; path = $file; old_path = $file; new_path = $targetFile; expected_route = $route }
        @{ operation = 'stat'; host = $hostAlias; path = $targetFile; expected_route = $route }
        @{ operation = 'rename'; host = $hostAlias; path = $targetFile; old_path = $targetFile; new_path = $file; expected_route = $route }
        @{ operation = 'rmdir'; host = $hostAlias; path = $root; expected_route = $route }
    )
    $batchId = [Guid]::NewGuid().ToString('D')
    $batch = Api $broker "$primaryPath/sftp/batch" POST @{ batch_id = $batchId; items = $items; stop_on_error = $true }
    Check ($batch.finished -and $batch.successful -eq 5 -and $batch.results[2].result.path -ceq $targetFile) 'Ordered file batch failed.'
    $batchReceipt = Api $broker "$primaryPath/sftp/batch/$batchId"
    Check ($batchReceipt.batch_id -ceq $batchId -and $batchReceipt.successful -eq 5) 'Batch receipt lookup failed.'
    Pass 'Real SSH Base64 create, replace, append, read and ordered mkdir/rename/stat/rmdir completed with bound receipts.'

    $badWrite = @{
        host = $hostAlias; path = "$file unwanted"; expected_route = $wrong; content_base64 = $payload; verify = $true
    }
    $bad = Api $broker "$primaryPath/sftp/write" POST $badWrite -raw
    Check ([int]$bad.StatusCode -in 400,409,412 -and ($bad.Content -match 'route|host target')) 'Changed host route was not refused.'
    Api-Error $broker "$limitedPath/sftp/write" $explicitWrite 403 'Scoped write must be rejected.'
    $wrongPeer = "$primaryPath".Replace($peer.health.instance_id, [Guid]::NewGuid().ToString('D'))
    Api-Error $broker "$wrongPeer/sftp/write" $explicitWrite 409 'Different peer must be rejected.'
    $badLocal = $broker.Clone()
    $badLocal.health = @{ instance_id = [Guid]::NewGuid().ToString('D') }
    Api-Error $badLocal "$primaryPath/sftp/write" $explicitWrite 409 'Different broker must be rejected.'
    Pass 'Changed SSH route, scoped source and changed daemon identities refused writes.'

    $before = Mutation-Count
    Check ($before -ge 4) 'Trace did not capture intentional fixture activity.'
    if (!$FixtureOnly) {
        Open-Palette
        Select-Service $limitedAlias
        $null = Await { (Read-Label Status) -like "*$limitedAlias*" } 'Scoped registration not selected.'
        Set-Text Query ">ssh_sftp_write $hostAlias $file"
        $null = Await {
            (Read-Label Detail) -like '*不允许*' -and (Control Open) -and !(Control Open).Current.IsEnabled
        } 'Scoped registration did not refuse opening a write form.'
        Select-Service $fullAlias
        $null = Await { (Read-Label Status) -like "*$fullAlias*" -and (Control Open).Current.IsEnabled } 'Full registration unavailable.'
        Set-Text Query '>ssh_sftp_write no-such-host /tmp/Bad case'
        Click Open
        $null = Await { (Read-Label Status) -like '*没有这个完整主机别名*' } 'An unknown alias was not refused.'
        Set-Text Query ">ssh_sftp_write $hostAlias $file"
        Click Open
        $null = Await { (Text-Value Path) -ceq $file -and (Control Submit) -and (Read-Label Target) -match $fullAlias } 'Path prefill or service identity did not match.'
        Check ((Text-Value Base64) -eq '') 'Palette unexpectedly populated file contents.'
        Click Read
        $null = Await { (Text-Value Output) -match [regex]::Escape($digest) } 'Explicit WinUI read did not verify the actual peer file.'
        Pass 'WinUI scoped refusal, unknown alias, exact prefill and an explicit peer read were exercised.'
        if ($B19Operations) {
            $uiFile = "$file WinUI"
            Click Back
            function Pick-Confirmation([string]$name) {
                $element = [Windows.Automation.AutomationElement]
                $confirmationFilter = [Windows.Automation.AndCondition]::new(
                    [Windows.Automation.PropertyCondition]::new($element::NameProperty, $name),
                    [Windows.Automation.PropertyCondition]::new($element::IsInvokePatternAvailableProperty, $true))
                Activate-Control (Await {
                    Windows | ForEach-Object { $_.FindFirst([Windows.Automation.TreeScope]::Descendants, $confirmationFilter) } |
                        Select-Object -First 1
                } "Palette confirmation '$name' unavailable.")
            }
            Pick-Confirmation '舍弃草稿'
            Set-Text Query ">ssh_exec $hostAlias"
            Click Open
            $null = Await { (Read-Label Target) -like '*· ssh_exec' } 'Missing exact execution form.'
            Check ((Text-Value Command) -eq '' -and (Mutation-Count) -eq $before) 'Opening the execution form dispatched work.'
            Set-Text Command 'printf B19-WinUI-exec'
            Click Preview
            $null = Await { (Text-Value Output) -match 'overall_risk' } 'Missing execution preview.'
            Check ((Mutation-Count) -eq $before) 'Preview dispatched the command.'
            Click Submit
            Pick-Confirmation '取消'
            $null = Await { (Control Submit).Current.IsEnabled } 'Canceled execution did not restore the form.'
            Check ((Mutation-Count) -eq $before) 'Cancelling execution dispatched work.'
            Click Submit
            Pick-Confirmation '确认'
            $null = Await { (Text-Value Output) -match '"stdout"\s*:\s*"B19-WinUI-exec"' } 'Missing real execution result.'
            $null = Await { (Control Back).Current.IsEnabled } 'Execution did not settle.'
            Check ((Mutation-Count) -eq ($before + 1)) 'Execution was submitted more than once.'
            Click Back
            Set-Text Query ">ssh_sftp_write $hostAlias $uiFile"
            Click Open
            $null = Await { (Text-Value Path) -ceq $uiFile } 'Missing exact SFTP write form.'
            Set-Text Base64 $payload
            Click Submit
            Pick-Confirmation '确认'
            $null = Await { (Text-Value Output) -match '"verified"\s*:\s*true' } 'Missing verified SFTP write receipt.'
            $uiReadRequest = $readRequest.Clone()
            $uiReadRequest.path = $uiFile
            $uiRead = Api $broker "$primaryPath/sftp/read" POST $uiReadRequest
            Check ($uiRead.path -ceq $uiFile -and $uiRead.content_base64 -ceq $payload -and
                (Mutation-Count) -eq ($before + 2)) 'Confirmed SFTP write did not match its one dispatch and peer bytes.'
            $before += 2
            Pass 'WinUI explicit command preview, cancel, confirmed command, and confirmed SFTP create returned real peer receipts.'
            Evidence 'b19-ui-actions' @{
                readback_path_matches = $uiRead.path -ceq $uiFile
                readback_sha256 = $uiRead.sha256
                expected_mutations = 2
                preflight_mutations = 0
            }
        }
    }
    $after = Mutation-Count
    Check ($before -eq $after) 'Navigation issued an unexpected write or command.'
    $afterRead = Api $broker "$primaryPath/sftp/read" POST $readRequest
    Check ($afterRead.sha256 -ceq $digest -and (Login-Count $left) -eq $leftLogins) 'The original file or broker SSH endpoint was touched.'
    $nextRevision = Register -Changed
    Check ($nextRevision -cne $revision) 'Fixture did not update the registry revision.'
    Api-Error $broker "$primaryPath/sftp/write" $explicitWrite 409 'Changed registration must be rejected.'
    if (!$FixtureOnly) {
        Set-Text Base64 $payload
        $beforeRefusal = Mutation-Count
        Click Submit
        $null = Await { (Read-Label OperationStatus) -like '*已变化*' } 'WinUI accepted the stale registry.'
        Check ((Mutation-Count) -eq $beforeRefusal) 'A stale WinUI form dispatched a peer write.'
        Pass 'WinUI held the draft after a registry change and refused the submission.'
    }
    Check ((Login-Count $left) -eq $leftLogins) 'A refused operation fell back to the broker SSH endpoint.'
    Pass 'No implicit command or write, preserved file and broker host, and old registry revision refused.'
    Evidence 'palette' @{ before_writes = $before; after_writes = $after; file_digest = $digest; task_id = $id }
} catch {
    $failure = $_
    throw
} finally {
    Evidence 'summary' @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks
        failure = if ($failure) { $failure.Exception.Message } else { $null } }
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    foreach ($service in $services) {
        if ($service.started) {
            try { Fixture-Cli $service @('daemon','stop') -lifecycle } catch { Write-Warning 'Fixture daemon stop failed.' }
        }
    }
    foreach ($fixture in $containers) {
        $actual = & $docker inspect --format ('{{index .Config.Labels "' + $label + '"}}') $fixture.name 2>$null
        if ($LASTEXITCODE -eq 0 -and $actual -ceq $run) { & $docker rm -f $fixture.name 2>$null | Out-Null }
    }
    foreach ($process in $children) {
        if (!$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
        $process.Dispose()
    }
    $resolved = (Resolve-Path -LiteralPath $temp).Path
    if ((Split-Path -Leaf $resolved) -like 'a2s-b16-palette-*' -and
        (Split-Path -Parent $resolved).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Write-Host "Evidence at $evidence"
}
