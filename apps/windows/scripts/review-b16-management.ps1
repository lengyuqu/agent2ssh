#requires -Version 7.3
<#
.SYNOPSIS
Exercise isolated registered management, Docker OpenSSH, and loopback WebDAV.
.DESCRIPTION
- FixtureOnly omits WinUI. Full UI review requires the integrated package and pwsh -STA.
- The OpenSSH image must already exist as agent2ssh-windows-sshd:local.
- Use DOCKER_HOST and -DockerPath for an alternate Docker endpoint and CLI.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$FixtureOnly,
    [string]$DockerPath = 'docker.exe'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for WinUI review.' }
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
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b16-management-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b16-management-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$checks = [Collections.Generic.List[string]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$label = 'io.agent2ssh.b16-management'
$container = "a2s-b16-management-$run"
$image = 'agent2ssh-windows-sshd:local'
$hostAlias = 'b16-same-host'
$peerAlias = 'b16-peer'
$limitedAlias = 'b16-limited'
$plainAlias = 'b16-plain'
$otherAlias = 'b16-other'
$syncPassword = 'b16-fixture-encryption'
$originalPath = 'b16-original.backup'
$changedPath = 'b16-changed.backup'
$otherPath = 'b16-other.backup'
$localPath = 'b16-broker.backup'
$app = $window = $failure = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 24) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($value = & $condition) { return $value } }
        catch [Net.Http.HttpRequestException], [Net.WebException], [Threading.Tasks.TaskCanceledException] {}
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'TaskCanceledException', 'MethodInvocationException') { throw }
        }
        Start-Sleep -Milliseconds 110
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
function Evidence([string]$name, $data) {
    $data | ConvertTo-Json -Depth 18 | Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8NoBOM
}
function Launch([string]$file, [string[]]$arguments, $service = $null, [switch]$pipe) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -cne $appPath
    $start.WorkingDirectory = $temp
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
    $child = [Diagnostics.Process]::Start($start)
    $children.Add($child)
    $child
}
function Fixture-Cli($service, [string[]]$arguments, [switch]$lifecycle) {
    $child = Launch $cli $arguments $service -pipe:(!$lifecycle)
    if (!$lifecycle) { $stdout = $child.StandardOutput.ReadToEndAsync(); $stderr = $child.StandardError.ReadToEndAsync() }
    Check ($child.WaitForExit(20000) -and $child.ExitCode -eq 0) "Fixture CLI $($arguments -join ' ') failed."
    if (!$lifecycle) {
        Check ($stdout.Wait(4000) -and $stderr.Wait(4000)) 'Fixture CLI output did not close.'
        $stdout.GetAwaiter().GetResult()
    }
}
function Docker([string[]]$arguments) {
    $lines = & $docker @arguments
    Check ($LASTEXITCODE -eq 0) "Fixture Docker $($arguments[0]) failed."
    ($lines -join "`n").Trim()
}
function Assert-Container {
    $actual = Docker @('inspect','--format', ('{{index .Config.Labels "' + $label + '"}}'),$container)
    Check ($actual -ceq $run) 'SSH container ownership check failed.'
}
function Api($service, [string]$path, [string]$method = 'GET', $data = $null, [switch]$Raw,
    [string]$LocalInstance) {
    $headers = @{ Authorization = "Bearer $($service.token)" }
    if ($LocalInstance) { $headers['x-agent2ssh-workflow-instance'] = $LocalInstance }
    elseif ($service.health) { $headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    $request = @{ Uri = "http://$($service.address)$path"; Method = $method; NoProxy = $true; TimeoutSec = 25; Headers = $headers }
    if ($null -ne $data) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $data -Depth 16 -Compress }
    if ($Raw) { return Invoke-WebRequest @request -SkipHttpErrorCheck }
    Invoke-RestMethod @request
}
function Start-Service([string]$side, [int]$endpoint, [string]$user, [string]$key) {
    $service = @{ config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName; address = "127.0.0.1:$(Port)" }
    $services.Add($service)
    @{ schema_version = 1; hosts = @(@{ name = $hostAlias; host = '127.0.0.1'; port = $endpoint;
        user = $user; key_path = $key; tags = @("$side-$run") }) } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $service.config 'hosts.json') -Encoding utf8NoBOM
    Fixture-Cli $service @('daemon','start') -lifecycle
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    $service.health = Await { $health = Api $service '/health'; if ($health.ok) { $health } } "Daemon $side not ready."
    Check (($service.health.config_dir -replace '^[\\]{2}\?[\\]', '') -ieq $service.config) "Daemon $side profile mismatch."
    $service
}
function Prefix([string]$alias, [string]$revision, $service) {
    "/remote-workflow/$alias/$revision/$($service.health.instance_id)"
}
function Relay([string]$operation, [hashtable]$body = @{}) {
    Invoke-RestMethod "http://127.0.0.1:$control/$operation" -Method POST -NoProxy -TimeoutSec 5 -ContentType 'application/json' `
        -Body (ConvertTo-Json (@{ op = $operation } + $body) -Compress -Depth 12)
}

function Property([string]$control, $value) {
    $property = switch ($control) {
        pid { [Windows.Automation.AutomationElement]::ProcessIdProperty }
        id { [Windows.Automation.AutomationElement]::AutomationIdProperty }
        selectable { [Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Find($parent, [string]$id) {
    if ($parent) { $parent.FindFirst([Windows.Automation.TreeScope]::Descendants, (Property id $id)) }
}
function Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Control([string]$id) { Find $window "RegisteredManagement$id" }
function Text([string]$id) { (Control $id).Current.Name }
function Invoke-Control($item) { $item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click([string]$id) {
    Invoke-Control (Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Control $id unavailable.")
}
function Set-Field([string]$id, [string]$text) {
    $field = Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Field $id unavailable."
    $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($text)
}
. "$PSScriptRoot/registered-selection.ps1"
function Select-Item([string]$id, [string]$name, [switch]$Expand, [switch]$Contains) {
    $box = Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Selector $id unavailable."
    $pattern = if ($Expand) { $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern) }
    if ($pattern) { $pattern.Expand() }
    try {
        $item = Await {
            foreach ($parent in @($box) + @(Windows)) {
                foreach ($item in $parent.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) {
                    if ($item.Current.Name -ceq $name -or ($Contains -and $item.Current.Name.Contains($name))) { return $item }
                }
            }
        } "Choice $name unavailable in $id."
        Select-RegisteredRow $box $item $pattern $name -Contains:$Contains
    } catch { throw }
}
function Dialog([string]$id) {
    Await { Windows | ForEach-Object { Find $_ "RegisteredManagement$id" } | Select-Object -First 1 } "Dialog $id did not appear."
}
function Confirm([string]$dialog, [switch]$Cancel) {
    $popup = Dialog $dialog
    $id = if ($Cancel) { 'CloseButton' } else { 'PrimaryButton' }
    Invoke-Control (Await { Find $popup $id } "Dialog action $id did not appear.")
}
function Open-Management {
    $script:app = Launch $appPath @() $broker
    $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    $null = Await { (Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue) -match
        'event stream client connected' } 'WinUI did not connect to the isolated broker.'
    Invoke-Control (Await { Find $main 'TopMenuTools' } 'Main navigation menu unavailable.')
    Expand-ReviewRegisteredMenu $main
    Invoke-Control (Await { Windows | ForEach-Object { Find $_ 'MenuRegisteredManagement' } |
        Select-Object -First 1 } 'Management menu unavailable.')
    $script:window = Await { Windows | Where-Object { Find $_ 'RegisteredManagementService' } |
        Select-Object -First 1 } 'Management window did not open.'
    $null = Await { (Text Status) -like '*请选择登记服务*' } 'A registration was selected implicitly.'
}

try {
    $null = Docker @('image','inspect','--format','{{.Id}}',$image)
    $sshPort = Port
    $key = Join-Path $temp 'ssh-key'
    $ssh = Launch $docker @('run','--pull=never','--rm','-i','--name',$container,'--label',"$label=$run",
        '--publish',"127.0.0.1:${sshPort}:$sshPort",'-e','A2S_FIXTURE_LISTEN=0.0.0.0',$image,"$sshPort",
        '/tmp/fixture-client','sftp','b') -pipe
    $ready = $ssh.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(40)).GetAwaiter().GetResult()
    if ($ready -notmatch '^READY (.+)$') {
        $diagnostic = if ($ssh.HasExited) { $ssh.StandardError.ReadToEnd() } else { $ready }
        throw "Docker OpenSSH did not start. $diagnostic"
    }
    $sshUser = $ready.Substring(6)
    Assert-Container
    $null = Docker @('cp',"${container}:/tmp/fixture-client",$key)
    $broker = Start-Service 'broker' (Port) $sshUser $key
    $peer = Start-Service 'peer' $sshPort $sshUser $key
    $other = Start-Service 'other' (Port) $sshUser $key
    Check (@($services | ForEach-Object { $_.health.instance_id } | Sort-Object -Unique).Count -eq 3) 'Fixture instances must differ.'

    $relayPort = Port
    $control = Port
    $null = Launch $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),'--listen',"$relayPort",
        '--upstream',$peer.address,'--control',"$control") -pipe
    $null = Await { Invoke-RestMethod "http://127.0.0.1:$control/stats" -NoProxy -TimeoutSec 2 } 'Peer relay did not start.'

    $registryFile = Join-Path $broker.config 'remotes.toml'
    @"
[[remotes]]
alias = "$peerAlias"
url = "http://127.0.0.1:$relayPort"
token = "$($peer.token)"

[[remotes]]
alias = "$limitedAlias"
url = "http://127.0.0.1:$relayPort"
token = "$($peer.token)"
[remotes.scope]
allowed_hosts = ["$hostAlias"]

[[remotes]]
alias = "$plainAlias"
url = "http://localhost:$relayPort"
token = "$($peer.token)"

[[remotes]]
alias = "$otherAlias"
url = "http://$($other.address)"
token = "$($other.token)"
"@ | Set-Content -LiteralPath $registryFile -Encoding utf8NoBOM
    $revision = (Fixture-Cli $broker @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision
    $path = Prefix $peerAlias $revision $peer
    $limited = Prefix $limitedAlias $revision $peer
    $plain = Prefix $plainAlias $revision $peer
    $otherRoute = Prefix $otherAlias $revision $other
    $bound = Api $broker '/remote-workflow/bind' POST @{ alias = $peerAlias; registry = $revision }
    $scope = Api $broker '/remote-workflow/bind' POST @{ alias = $limitedAlias; registry = $revision }
    $clear = Api $broker '/remote-workflow/bind' POST @{ alias = $plainAlias; registry = $revision }
    Check ($bound.service_settings -and $bound.trusted_service_management -and !$scope.service_settings -and
        !$clear.trusted_service_management -and $bound.health.instance_id -ceq $peer.health.instance_id) 'Management capability, scope or trust mismatch.'
    Check (($bound.hosts | Where-Object name -CEQ $hostAlias).port -eq $sshPort) 'Wrong SSH endpoint for shared alias.'
    $route = $bound.routes | Where-Object { $_.profiles[0].name -ceq $hostAlias } | Select-Object -First 1
    $held = Api $broker "$path/connections/$hostAlias/connect" POST @{ expected_route = $route }
    Check ($held.connected -or $held.ok) 'Registered connection did not reach real OpenSSH.'
    $sshSession = Api $broker "$path/sessions" POST @{ host = $hostAlias; expected_route = $route }
    Check ($sshSession.id -and @((Api $other '/sessions') | Where-Object id -eq $sshSession.id).Count -eq 0 -and
        @((Api $broker '/sessions') | Where-Object id -eq $sshSession.id).Count -eq 0) 'SSH session was not isolated to the peer.'
    Pass 'Same alias reaches the bound peer OpenSSH session only.'

    $resident = Api $peer '/resident-sessions' POST @{ host = 'local' }
    Check ($resident.id -and @((Api $broker "$path/resident-sessions") | Where-Object id -ceq $resident.id).Count -eq 1 -and
        @((Api $broker "$otherRoute/resident-sessions") | Where-Object id -ceq $resident.id).Count -eq 0) 'Resident inventory leaked across services.'
    $probe = Api $broker "$path/resident-sessions/$($resident.id)"
    Check ($probe.id -ceq $resident.id -and $probe.host -ceq 'local') 'Resident detail identity mismatch.'
    Pass 'Resident list and non-consuming detail stay on their selected instance.'

    if (!$FixtureOnly) {
        Open-Management
        Select-Item Service $limitedAlias -Expand
        $null = Await { (Text Source) -like "*$limitedAlias*" } 'Restricted registration did not bind.'
        Check (!(Control WebDavV2).Current.IsEnabled -and !(Control Resident).Current.IsEnabled) 'Restricted UI actions were enabled.'
        Select-Item Service $plainAlias -Expand
        $null = Await { (Text Source) -like "*$plainAlias*" } 'Plain registration did not bind.'
        Check (!(Control WebDavV2).Current.IsEnabled) 'Untrusted UI upload was enabled.'
        Select-Item Service $peerAlias -Expand
        $null = Await { (Text Source) -like "*$peerAlias*" } 'Unrestricted registration did not bind.'

        Click Resident
        Select-Item ResidentList $resident.id.Substring(0,8) -Contains
        Click ResidentRead
        $null = Await { (Control ResidentOutput).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value -like 'local*' } 'Resident read did not render.'
        Click ResidentPrefill
        $null = Await { (Control ExecEnvironment).Current.Name -and (Control ExecCommand) } 'Resident did not prefill the selected service environment.'
        Set-Field ExecCommand "echo b16-ui-$run"
        $null = Await { (Control ExecSubmit).Current.IsEnabled } 'Prefilled execution environment is unavailable.'
        Check (@((Api $peer '/audit?limit=100') | Where-Object command -CEQ "echo b16-ui-$run").Count -eq 0) 'Prefill or input executed automatically.'
        Click ExecSubmit
        Confirm ExecConfirm
        $null = Await { (Control ExecOutput).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value -like "*b16-ui-$run*" } 'One-shot execution did not return output.'
        Check (@((Api $broker '/audit?limit=100') | Where-Object command -CEQ "echo b16-ui-$run").Count -eq 0) 'Execution fell back to the broker.'
        Pass 'WinUI resident detail and exact prefill lead to explicit peer-only execution and output.'

    } else {
        $request = @{ host = 'local'; command = "echo b16-fixture-$run"; force = $false; change_id = "b16-$run" }
        $execution = Api $broker "$path/local-exec" POST $request
        Check ($execution.exit_code -eq 0 -and $execution.stdout -like "*b16-fixture-$run*" -and
            @((Api $broker '/audit?limit=100') | Where-Object change_id -CEQ $request.change_id).Count -eq 0 -and
            @((Api $broker "$path/audit?host=local&limit=100") | Where-Object change_id -CEQ $request.change_id).Count -ge 1) 'Peer-only exec or audit binding failed.'
        Pass 'Bound one-shot execution returned peer output and a matching read-only audit entry.'
    }

} catch {
    $failure = $_
} finally {
    if ($app -and !$app.HasExited) { $app.Kill(); $null = $app.WaitForExit(5000) }
    foreach ($service in $services) {
        if ($service.token) {
            try { Fixture-Cli $service @('daemon','stop') -lifecycle } catch { Write-Warning 'Fixture daemon stop failed.' }
        }
    }
    $actual = & $docker inspect --format ('{{index .Config.Labels "' + $label + '"}}') $container 2>$null
    if ($LASTEXITCODE -eq 0 -and $actual -ceq $run) { & $docker rm -f $container 2>$null | Out-Null }
    foreach ($child in $children) {
        if (!$child.HasExited) { $child.Kill(); $null = $child.WaitForExit(5000) }
        $child.Dispose()
    }
    Evidence 'summary' @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks; error = if ($failure) { $failure.ToString() } }
    $checkedTemp = [IO.Path]::GetFullPath($temp)
    if ([IO.Path]::GetDirectoryName($checkedTemp) -ieq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($checkedTemp).StartsWith('a2s-b16-management-')) {
        Remove-Item -LiteralPath $checkedTemp -Recurse -Force
    }
}
if ($failure) { throw $failure }
Write-Host "Evidence $evidence"
