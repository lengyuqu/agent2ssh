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
function Dav-State { Invoke-RestMethod "$davUrl/__ctl/state" -NoProxy -TimeoutSec 4 }
function Uploads { @((Dav-State).requests | Where-Object { $_[0] -ceq 'PUT' }) }
function Target([string]$path) { @{ enabled = $true; url = $davUrl; username = 'davuser'; remote_path = $path } }
function Set-Target($service, [string]$path, [switch]$Secrets) {
    $body = Target $path
    if ($Secrets) { $body.password = 'davpass'; $body.sync_password = $syncPassword }
    Api $service '/webdav/config' PUT $body
}
function Prefix([string]$alias, [string]$revision, $service) {
    "/remote-workflow/$alias/$revision/$($service.health.instance_id)"
}
function Relay([string]$operation, [hashtable]$body = @{}) {
    Invoke-RestMethod "http://127.0.0.1:$control/$operation" -Method POST -NoProxy -TimeoutSec 5 -ContentType 'application/json' `
        -Body (ConvertTo-Json (@{ op = $operation } + $body) -Compress -Depth 12)
}
function Assert-Encrypted([string]$path) {
    $file = Join-Path $temp 'verified.backup'
    Invoke-WebRequest "$davUrl/__ctl/dump?path=$([uri]::EscapeDataString("/$path"))" -NoProxy -TimeoutSec 8 -OutFile $file
    $blob = [IO.File]::ReadAllBytes($file)
    $magic = 'AGENT2SSH_ENCRYPTED_BACKUP_V1'
    Check ($blob.Length -gt $magic.Length -and [Text.Encoding]::ASCII.GetString($blob, 0, $magic.Length) -ceq $magic) 'Backup was not encrypted.'
    Check (![Text.Encoding]::UTF8.GetString($blob).Contains($hostAlias)) 'Backup exposed the fixture host in plaintext.'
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
        $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    } finally {
        if ($pattern -and $pattern.Current.ExpandCollapseState -eq 'Expanded') { $pattern.Collapse() }
    }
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
    Invoke-Control (Await { Find $main 'PageMenu' } 'Main navigation menu unavailable.')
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
    $davPort = Port
    $davUrl = "http://127.0.0.1:$davPort"
    $null = Launch $python @('-u',(Join-Path $PSScriptRoot 'fixture-webdav.py'),'--port',"$davPort") -pipe
    $null = Await { Dav-State } 'Loopback WebDAV did not start.'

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

    foreach ($item in @(@($broker,$localPath), @($peer,$originalPath), @($other,$otherPath))) {
        $configured = Set-Target $item[0] $item[1] -Secrets
        Check ($configured.sync_password_configured -and $configured.remote_path -ceq $item[1]) 'Fixture WebDAV config failed.'
    }
    $fromPeer = Api $broker "$path/webdav/config"
    $fromOther = Api $broker "$otherRoute/webdav/config"
    Check ($fromPeer.remote_path -ceq $originalPath -and $fromOther.remote_path -ceq $otherPath -and
        (Api $broker '/webdav/config').remote_path -ceq $localPath) 'WebDAV service reads were misrouted.'

    $oldTarget = @{ expected_target = Target $originalPath }
    Check ((Api $broker "$limited/webdav/push" POST $oldTarget -Raw).StatusCode -eq 403) 'Restricted registration can upload.'
    Check ((Api $broker "$plain/webdav/push" POST $oldTarget -Raw).StatusCode -eq 403) 'Plain non-IP registration can upload.'
    Check ((Api $broker "$path/webdav/push" POST @{} -Raw).StatusCode -eq 412) 'Unbound upload accepted.'
    Check ((Api $broker "$path/webdav/push" POST $oldTarget -Raw -LocalInstance ([Guid]::NewGuid())).StatusCode -ge 400) 'Wrong local instance accepted.'
    $wrongPeer = "/remote-workflow/$peerAlias/$revision/$($other.health.instance_id)"
    Check ((Api $broker "$wrongPeer/webdav/push" POST $oldTarget -Raw).StatusCode -ge 400) 'Wrong peer instance accepted.'
    $wrongVersion = Prefix $peerAlias ('f' * 64) $peer
    Check ((Api $broker "$wrongVersion/webdav/push" POST $oldTarget -Raw).StatusCode -ge 400) 'Wrong registry revision accepted.'
    $changed = Set-Target $peer $changedPath
    Check ((Api $broker "$path/webdav/push" POST $oldTarget -Raw).StatusCode -eq 412) 'Changed saved target accepted.'
    Check (@(Uploads).Count -eq 0 -and @((Dav-State).requests).Count -eq 0) 'A refused submission contacted WebDAV.'
    Pass 'Restricted scope, insecure registration, missing target, wrong instances or revision, and stale target produce zero DAV requests.'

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
        Check (!(Control WebDavPush).Current.IsEnabled -and !(Control Resident).Current.IsEnabled) 'Restricted UI actions were enabled.'
        Select-Item Service $plainAlias -Expand
        $null = Await { (Text Source) -like "*$plainAlias*" } 'Plain registration did not bind.'
        Check (!(Control WebDavPush).Current.IsEnabled) 'Untrusted UI upload was enabled.'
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

        Click WebDav
        Set-Field WebDavRemotePath 'b16-unsaved.backup'
        Click WebDavPush
        $null = Await { (Text Status) -like '*未保存*' } 'WebDAV draft did not block quick sync.'
        Check (@(Uploads).Count -eq 0 -and (Api $peer '/webdav/config').remote_path -ceq $changedPath) 'A draft changed WebDAV state.'
        Set-Field WebDavRemotePath $changedPath
        Click WebDavPush
        Confirm WebDavConfirm -Cancel
        $null = Await { (Text Status) -like '*已取消*' } 'Cancel did not complete.'
        Check (@(Uploads).Count -eq 0) 'Cancel uploaded a backup.'
        Click WebDavPush
        $null = Dialog WebDavConfirm
        $null = Set-Target $peer $originalPath
        Confirm WebDavConfirm
        $null = Await { (Text Status) -like '*已变化*' } 'Changed target was not refused by WinUI.'
        Check (@(Uploads).Count -eq 0) 'Changing the saved configuration during confirmation uploaded a backup.'
        Pass 'WinUI draft, cancel and mid-confirmation target change produce zero PUTs.'

        $null = Set-Target $peer $changedPath
        $null = Relay reset
        Click WebDavPush
        Confirm WebDavConfirm
        $null = Await { (Text Result) -like '*已上传对端加密备份*' } 'WinUI upload did not finish.'
    } else {
        $request = @{ host = 'local'; command = "echo b16-fixture-$run"; force = $false; change_id = "b16-$run" }
        $execution = Api $broker "$path/local-exec" POST $request
        Check ($execution.exit_code -eq 0 -and $execution.stdout -like "*b16-fixture-$run*" -and
            @((Api $broker '/audit?limit=100') | Where-Object change_id -CEQ $request.change_id).Count -eq 0 -and
            @((Api $broker "$path/audit?host=local&limit=100") | Where-Object change_id -CEQ $request.change_id).Count -ge 1) 'Peer-only exec or audit binding failed.'
        Pass 'Bound one-shot execution returned peer output and a matching read-only audit entry.'
        $null = Relay reset
        $upload = Api $broker "$path/webdav/push" POST @{ expected_target = Target $changedPath }
        Check ($upload.last_success -and $upload.last_remote_path -ceq $changedPath) 'Broker did not confirm the bound upload.'
    }

    Check (@(Uploads).Count -eq 1 -and @((Relay stats).requests | Where-Object path -CEQ '/webdav/push').Count -eq 1) 'Confirmed upload did not produce exactly one PUT and one forwarded request.'
    Assert-Encrypted $changedPath
    Check (!(Dav-State).objects.PSObject.Properties["/$localPath"] -and !(Dav-State).objects.PSObject.Properties["/$otherPath"]) 'Other service destination was written.'
    Pass 'One bound submission writes one encrypted backup at the selected peer destination.'

    $saved = @{ expected_target = Target $changedPath }
    if (!$FixtureOnly) {
        Click WebDavTest
        Confirm WebDavConfirm
        $null = Await { (Text Result) -like '*测试通过*' } 'WinUI WebDAV test did not finish.'
        Click WebDavPull
        Confirm WebDavConfirm
        $null = Await { (Text Result) -like '*已校验备份*' } 'WinUI WebDAV download did not finish.'
        Click WebDavRestoreDownload
        Confirm WebDavConfirm
        $null = Await { (Text Result) -like '*已从已下载备份*' } 'WinUI bound download restore did not finish.'
    } else {
        $tested = Api $broker "$path/webdav/test" POST $saved
        $pull = Api $broker "$path/webdav/pull" POST $saved
        Check ($tested.last_success -and $pull.id -and $pull.remote_path -ceq $changedPath -and
            (Test-Path -LiteralPath $pull.path)) 'Bound test or pull did not produce a valid result.'
        $restored = Api $broker "$path/webdav/restore" POST ($saved + @{ download_id = $pull.id })
        Check ($restored.source -ceq 'download' -and $restored.download_id -ceq $pull.id -and $restored.backup_id) 'Bound restore missed its exact download.'
    }
    Check (@(Uploads).Count -eq 1 -and (Api $broker '/webdav/config').remote_path -ceq $localPath -and
        (Api $other '/webdav/config').remote_path -ceq $otherPath) 'Test or restore caused a cross-service write.'
    Pass 'Test, validated download and restore use the original registered service and exact download ID.'

    $null = Relay reset
    $null = Relay set @{ rules = @{ '/webdav/push' = @{ mode = 'drop'; method = 'POST'; times = 1; exact = $true } } }
    if (!$FixtureOnly) {
        Click WebDavPush
        Confirm WebDavConfirm
        $null = Await { (Text Result) -like '*只读核对*' -and (Text Status) -like '*待核对*' } 'Lost receipt was not left pending.'
        Check (!(Control Service).Current.IsEnabled -and !(Control WebDavPush).Current.IsEnabled) 'Pending upload allowed selection or resend.'
        Click Readback
        $null = Await { (Text Result) -like '*缺少可关联的回执*' } 'Readback incorrectly confirmed the lost upload.'
    } else {
        $lost = Api $broker "$path/webdav/push" POST $saved -Raw
        Check ($lost.StatusCode -eq 502 -and ($lost.Content | ConvertFrom-Json).code -ceq 'remote_service_receipt_unknown') 'Lost reply failed to surface as an unknown receipt.'
        $after = Api $broker "$path/webdav/config"
        Check ($after.status.last_action -ceq 'upload' -and $after.status.last_success) 'Read-only lookup missed peer status.'
    }
    $trace = @((Relay stats).requests)
    $pushes = @($trace | Where-Object { $_.path -ceq '/webdav/push' -and $_.method -ceq 'POST' })
    Check ($pushes.Count -eq 1 -and $pushes[0].mode -ceq 'drop' -and @(Uploads).Count -eq 2) 'Lost reply produced a duplicate upload.'
    Check (@($trace | Where-Object { $_.path -ceq '/webdav/config' -and $_.method -ceq 'GET' -and
        $_.at -gt $pushes[0].at }).Count -gt 0) 'No read-only check followed the lost reply.'
    Check (!(Dav-State).objects.PSObject.Properties["/$localPath"] -and !(Dav-State).objects.PSObject.Properties["/$otherPath"]) 'Lost reply fell back to a different destination.'
    Assert-Encrypted $changedPath
    Evidence 'relay-readback' $trace
    Evidence 'dav' (Dav-State)
    Pass 'Lost reply causes one real PUT and read-only checking without resend or fallback.'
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
