#requires -Version 7.3
<#
.SYNOPSIS
Verify registered credentials with two disposable daemons and Docker OpenSSH.
.DESCRIPTION
Run in pwsh -STA for WinUI acceptance. FixtureOnly exercises the real protected
protocol without opening windows. Requires Python and agent2ssh-windows-sshd:local.
The disposable container installs Alpine openssh-server-pam.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$FixtureOnly,
    [string]$DockerPath = 'D:/workbuddy/tools/docker-cli/docker/docker.exe'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$appDll = Join-Path $packageRoot 'Agent2SSHNative.dll'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$daemon = Join-Path $packageRoot 'tools/agent2ssh-daemon.exe'
$hashFiles = $appPath, $appDll, $cli, $daemon
foreach ($file in $hashFiles) { if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" } }
if (!(Test-Path -LiteralPath $DockerPath -PathType Leaf)) { $DockerPath = (Get-Command docker.exe).Source }
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run WinUI acceptance using pwsh -STA.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class B18FixtureFocus {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr handle, out uint process);
}
'@
    . "$PSScriptRoot/registered-selection.ps1"
}

$run = [Guid]::NewGuid().ToString('N').Substring(0, 12)
$tmp = [IO.Directory]::CreateTempSubdirectory('a2s-b18-creds-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b18-credentials-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$checks = [Collections.Generic.List[string]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$cachePass, $promptPass, $master = 1..3 | ForEach-Object { [Guid]::NewGuid().ToString('N') }
$container = "a2s-b18-creds-$run"
$containerLabel = 'dev.agent2ssh.b18.credentials.fixture'
$peerAlias, $limitedAlias, $plainAlias, $otherAlias = 'b18-peer', 'b18-scope', 'b18-plain', 'b18-second-alias'
$keyAlias, $promptAlias = "b18-key-$run", "b18-prompt-$run"
$marker = "b18-confirmed-$run"
$failure = $app = $null
$savedEnvironment = @{}
$priorBase = [AppContext]::GetData('APP_CONTEXT_BASE_DIRECTORY')
$client = $clientType = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 25) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($result = & $condition) { return $result } }
        catch [Net.Http.HttpRequestException], [Threading.Tasks.TaskCanceledException] {}
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException','HttpResponseException','MethodInvocationException') { throw }
        }
        Start-Sleep -Milliseconds 125
    } while ($clock.Elapsed.TotalSeconds -lt $seconds)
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
function Launch([string]$file, [string[]]$arguments, $service = $null, [switch]$Pipe, [switch]$InputPipe) {
    $info = [Diagnostics.ProcessStartInfo]::new($file)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $file -cne $appPath
    $info.WorkingDirectory = $tmp
    $info.RedirectStandardOutput = $info.RedirectStandardError = $Pipe.IsPresent
    $info.RedirectStandardInput = $InputPipe.IsPresent
    if ($service) {
        foreach ($key in 'AGENT2SSH_CONFIG_DIR','APPDATA','LOCALAPPDATA','HOME','USERPROFILE') { $info.Environment[$key] = $service.config }
        $info.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $info.Environment['AGENT2SSH_DAEMON_ADDR'] = $service.address
        $info.Environment['AGENT2SSH_AUTO_UNLOCK'] = '0'
        $info.Environment['AGENT2SSH_AUTO_REUSE'] = '0'
        $info.Environment['AGENT2SSH_SECRETS_BACKEND'] = 'encrypted'
        foreach ($key in 'AGENT2SSH_DAEMON_TOKEN','AGENT2SSH_DAEMON_URL','AGENT2SSH_MASTER_PASSWORD','SSH_AUTH_SOCK','COMPLETE') {
            [void]$info.Environment.Remove($key)
        }
    }
    foreach ($argument in $arguments) { $info.ArgumentList.Add($argument) }
    $child = [Diagnostics.Process]::Start($info)
    $children.Add($child)
    $child
}
function Fixture-Cli($service, [string[]]$arguments, [switch]$Lifecycle) {
    $child = Launch $cli $arguments $service -Pipe:(!$Lifecycle)
    if (!$Lifecycle) { $stdout = $child.StandardOutput.ReadToEndAsync(); $stderr = $child.StandardError.ReadToEndAsync() }
    Check ($child.WaitForExit(15000) -and $child.ExitCode -eq 0) "Fixture CLI failed for $($arguments[0])."
    if (!$Lifecycle) { $stdout.GetAwaiter().GetResult() }
}
function Api($service, [string]$path, [string]$method = 'GET', $body = $null, [switch]$Raw) {
    $headers = @{ Authorization = "Bearer $($service.token)" }
    if ($service.health) { $headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    $request = @{ Uri = "http://$($service.address)$path"; Method = $method; NoProxy = $true; TimeoutSec = 55; Headers = $headers }
    if ($null -ne $body) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $body -Depth 9 -Compress }
    if ($Raw) { return Invoke-WebRequest @request -SkipHttpErrorCheck }
    Invoke-RestMethod @request
}
function Start-Daemon($service) {
    $service.health = $null
    Fixture-Cli $service @('daemon','start') -Lifecycle
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    $service.health = Await { $health = Api $service '/health'; if ($health.ok) { $health } } 'Fixture daemon did not start.'
    Check ($service.health.config_dir.EndsWith($service.config, [StringComparison]::OrdinalIgnoreCase)) 'Fixture daemon profile mismatch.'
}
function New-Daemon([string]$side, $hosts) {
    $service = @{ config = [IO.Directory]::CreateDirectory((Join-Path $tmp $side)).FullName; address = "127.0.0.1:$(Port)" }
    $services.Add($service)
    @{ schema_version = 1; hosts = @($hosts) } | ConvertTo-Json -Depth 6 |
        Set-Content -LiteralPath (Join-Path $service.config 'hosts.json') -Encoding utf8NoBOM
    Set-Content -LiteralPath (Join-Path $service.config 'known_hosts') -Value "[127.0.0.1]:$sshPort $hostKey" -Encoding utf8NoBOM
    Start-Daemon $service
    $service
}
function Docker([string[]]$arguments) {
    $lines = & $DockerPath @arguments
    Check ($LASTEXITCODE -eq 0) "Fixture Docker $($arguments[0]) failed."
    ($lines -join [Environment]::NewLine).Trim()
}
function Registry { (Fixture-Cli $broker @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision }
function Prefix([string]$alias) { "/remote-workflow/$alias/$revision/$($peer.health.instance_id)" }
function Relay([string]$operation, [hashtable]$body = @{}) {
    $json = ConvertTo-Json (@{ op = $operation } + $body) -Compress -Depth 8
    Invoke-RestMethod "http://127.0.0.1:$control/$operation" -Method POST -NoProxy -TimeoutSec 5 -ContentType 'application/json' -Body $json
}
$requestHandler = [Net.Http.HttpClientHandler]::new()
$requestHandler.UseProxy = $false
$execHttp = [Net.Http.HttpClient]::new($requestHandler)
function Start-Probe([string]$alias, [int]$seconds = 20) {
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, "http://$($peer.address)/exec")
    $request.Headers.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $peer.token)
    $body = ConvertTo-Json @{ host = $alias; command = "printf $marker"; timeout_secs = $seconds } -Compress
    $request.Content = [Net.Http.StringContent]::new($body, [Text.Encoding]::UTF8, 'application/json')
    @{ request = $request; task = $execHttp.SendAsync($request) }
}
function Read-Probe($probe, [bool]$expectSuccess, [string]$description) {
    try {
        $reply = $probe.task.WaitAsync([TimeSpan]::FromSeconds(30)).GetAwaiter().GetResult()
        try {
            $payload = $reply.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
            $success = $reply.IsSuccessStatusCode -and $payload.exit_code -eq 0 -and $payload.stdout -ceq $marker
            if ($success -ne $expectSuccess) {
                $detail = [string]$payload.error
                foreach ($secret in $cachePass, $promptPass, $master, $broker.token, $peer.token) { $detail = $detail.Replace($secret, '[redacted]') }
                throw "$description HTTP $([int]$reply.StatusCode). $detail"
            }
        } finally { $reply.Dispose() }
    } finally { $probe.request.Dispose() }
}
function Wait-Prompt($probe) {
    Await {
        $rows = @((Api $broker "$prefix/prompts/pending").pending)
        if ($rows.Count -eq 1) { return $rows[0] }
        if ($probe.task.IsCompleted) {
            $reply = $probe.task.GetAwaiter().GetResult()
            $payload = $reply.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
            $detail = [string]$payload.error
            foreach ($secret in $cachePass, $promptPass, $master, $broker.token, $peer.token) { $detail = $detail.Replace($secret, '[redacted]') }
            throw "SSH ended before a prompt. HTTP $([int]$reply.StatusCode). $detail"
        }
    } 'OpenSSH prompt was not published.' 12
}
function Start-HeadlessClient {
    $variables = @{
        AGENT2SSH_CONFIG_DIR = $broker.config
        AGENT2SSH_DAEMON_ADDR = $broker.address
        AGENT2SSH_DAEMON_URL = $null
        AGENT2SSH_DAEMON_TOKEN = $null
        AGENT2SSH_MASTER_PASSWORD = $null
    }
    foreach ($name in $variables.Keys) {
        $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        [Environment]::SetEnvironmentVariable($name, $variables[$name])
    }
    [AppContext]::SetData('APP_CONTEXT_BASE_DIRECTORY', $packageRoot + [IO.Path]::DirectorySeparatorChar)
    $script:clientType = [Reflection.Assembly]::LoadFrom($appDll).GetType('Agent2SSHNative.DaemonClient', $true)
    $script:client = Client-Call Discover @((Join-Path $packageRoot 'tools'), [Threading.CancellationToken]::None, $false)
}
function Client-Call([string]$name, [object[]]$arguments) {
    $flags = [Reflection.BindingFlags]'NonPublic,Static,Instance'
    $unwrapped = [object[]]::new($arguments.Length)
    for ($i = 0; $i -lt $arguments.Length; $i++) {
        if ($null -ne $arguments[$i]) { $unwrapped[$i] = $arguments[$i].PSObject.BaseObject }
    }
    $task = $clientType.GetMethod($name, $flags).Invoke($client, $unwrapped)
    $task.GetAwaiter().GetResult()
}

function Prop($property, $value) { [Windows.Automation.PropertyCondition]::new($property, $value) }
function Find($parent, [string]$id) {
    if ($parent) { $parent.FindFirst([Windows.Automation.TreeScope]::Descendants,
        (Prop ([Windows.Automation.AutomationElement]::AutomationIdProperty) $id)) }
}
function Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,
        (Prop ([Windows.Automation.AutomationElement]::ProcessIdProperty) $app.Id))
}
function Control([string]$id) { Find $window "RegisteredCredentials$id" }
function Control-Text([string]$id) {
    $item = Control $id
    if ($item) { if ($item.Current.HelpText) { $item.Current.HelpText } else { $item.Current.Name } }
}
function Invoke-Control($item) {
    $pattern = $null
    if ($item.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern,[ref]$pattern)) { $pattern.Invoke() }
    else { $item.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle() }
}
function Click([string]$id) {
    Invoke-Control (Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Control $id unavailable.")
}
function Select-Choice([string]$id, [string]$name, [switch]$Expand, [switch]$Contains) {
    $box = Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Selector $id unavailable."
    $pattern = if ($Expand) { $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern) }
    if ($pattern) { $pattern.Expand() }
    $item = Await {
        $selectable = Prop ([Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty) $true
        $parents = if ($Expand) { @($box) + @(Windows) } else { @($box) }
        foreach ($parent in $parents) {
            foreach ($row in $parent.FindAll([Windows.Automation.TreeScope]::Descendants, $selectable)) {
                if ($row.Current.Name -ceq $name -or ($Contains -and $row.Current.Name.Contains($name))) { return $row }
            }
        }
    } "Choice unavailable: $id."
    Select-RegisteredRow $box $item $pattern $name -Contains:$Contains
}
function Confirm([switch]$Cancel) {
    $popup = Await { Control Confirm } 'Credential confirmation did not appear.'
    $id = if ($Cancel) { 'CloseButton' } else { 'PrimaryButton' }
    Invoke-Control (Await { Find $popup $id } 'Confirmation action unavailable.')
}
function Secret-Input([string]$id, [string]$value) {
    Check ($value -cin @($cachePass, $promptPass)) 'Only newly generated fixture input is permitted.'
    $field = Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Secret field $id unavailable."
    Check ($field.Current.IsPassword -and $field.Current.ProcessId -eq $app.Id) 'Credential field is not an owned masked input.'
    $field.SetFocus()
    $null = Await {
        [uint32]$focusedProcess = 0
        $null = [B18FixtureFocus]::GetWindowThreadProcessId([B18FixtureFocus]::GetForegroundWindow(), [ref]$focusedProcess)
        $active = [Windows.Automation.AutomationElement]::FocusedElement
        $focusedProcess -eq $app.Id -and $active -and $active.Current.ProcessId -eq $app.Id -and $field.Equals($active)
    } 'Fixture password input did not own the foreground focus.' 4
    $pattern = $null
    if ($field.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        try { $pattern.SetValue($value); return } catch {}
    }
    [Windows.Forms.SendKeys]::SendWait("^a$value")
}

try {
    $null = Docker @('image','inspect','--format','{{.Id}}','agent2ssh-windows-sshd:local')
    $sshPort = Port
    $ssh = Launch $DockerPath @('run','--pull=never','--rm','-i','--name',$container,'--label',"$containerLabel=$run",
        '--publish',"127.0.0.1:${sshPort}:$sshPort",'--user','root','--entrypoint','/bin/bash',
        'agent2ssh-windows-sshd:local','-s') -Pipe -InputPipe
    $setup = @'
set -eu
apk add --no-cache openssh-server-pam >/dev/null
adduser -D -s /bin/bash promptuser
printf '%s\n' 'promptuser:{PROMPT_PASS}' | chpasswd
mkdir -p /run/sshd /fixture
chmod 755 /fixture
ssh-keygen -q -t ed25519 -N '' -f /fixture/host
ssh-keygen -q -t ed25519 -N '{CACHE_PASS}' -f /fixture/client
cat > /etc/pam.d/sshd <<'EOF'
auth required pam_unix.so
account required pam_unix.so
session required pam_unix.so
EOF
cat > /fixture/sshd_config <<'EOF'
Port {SSH_PORT}
ListenAddress 0.0.0.0
HostKey /fixture/host
AuthorizedKeysFile /fixture/client.pub
StrictModes yes
AllowUsers fixture promptuser
PasswordAuthentication no
KbdInteractiveAuthentication yes
UsePAM yes
SshdSessionPath /usr/lib/ssh/sshd-session.pam
SshdAuthPath /usr/lib/ssh/sshd-auth.pam
LogLevel ERROR
Match User fixture
    AuthenticationMethods publickey
Match User promptuser
    AuthenticationMethods keyboard-interactive:pam
EOF
/usr/sbin/sshd.pam -t -f /fixture/sshd_config
echo READY
exec /usr/sbin/sshd.pam -D -e -f /fixture/sshd_config
'@
    $setup = $setup.Replace('{PROMPT_PASS}', $promptPass).Replace('{CACHE_PASS}', $cachePass).Replace('{SSH_PORT}', "$sshPort")
    $lf = [string][char]10
    $ssh.StandardInput.Write($setup.Replace([string][char]13, '') + $lf)
    $ssh.StandardInput.Close()
    Check ($ssh.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(55)).GetAwaiter().GetResult() -ceq 'READY') 'Disposable OpenSSH/PAM did not start.'
    $key = Join-Path $tmp 'client-key'
    $null = Docker @('cp',"${container}:/fixture/client",$key)
    $hostKey = Docker @('exec',$container,'cat','/fixture/host.pub')
    $brokerHost = @{ name = $keyAlias; host = 'broker-fixture.invalid'; port = $sshPort; user = 'fixture' }
    $keyHost = @{ name = $keyAlias; host = '127.0.0.1'; port = $sshPort; user = 'fixture'; key_path = $key }
    $promptHost = @{ name = $promptAlias; host = '127.0.0.1'; port = $sshPort; user = 'promptuser' }
    $broker = New-Daemon broker @($brokerHost)
    $peer = New-Daemon peer @($keyHost, $promptHost)
    Check ($broker.health.instance_id -cne $peer.health.instance_id) 'Fixture services did not bind distinct instances.'
    $brokerHash = (Get-FileHash -LiteralPath (Join-Path $broker.config 'hosts.json')).Hash
    $relayPort = Port
    $control = Port
    $null = Launch $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),'--listen',"$relayPort",'--upstream',$peer.address,'--control',"$control") -Pipe
    $null = Await { Relay stats } 'Loopback relay did not start.'
    $registryPath = Join-Path $broker.config 'remotes.toml'
    $registered = @"
[[remotes]]
alias = "$peerAlias"
url = "http://127.0.0.1:$relayPort"
token = "$($peer.token)"
[[remotes]]
alias = "$otherAlias"
url = "http://127.0.0.1:$relayPort"
token = "$($peer.token)"
[[remotes]]
alias = "$limitedAlias"
url = "http://127.0.0.1:$relayPort"
token = "$($peer.token)"
[remotes.scope]
allowed_hosts = ["$keyAlias"]
[[remotes]]
alias = "$plainAlias"
url = "http://localhost:$relayPort"
token = "$($peer.token)"
"@
    Set-Content -LiteralPath $registryPath -Value $registered -Encoding utf8NoBOM
    $revision = Registry
    $prefix = Prefix $peerAlias
    $initial = Api $broker "$prefix/secrets/status"
    Check (!$initial.initialized -and !$initial.unlocked -and !$initial.automatic) 'Bound initial status did not come from the peer.'
    foreach ($alias in $limitedAlias, $plainAlias) {
        foreach ($path in 'secrets/status','prompts/pending') {
            Check ((Api $broker "$(Prefix $alias)/$path" -Raw).StatusCode -eq 403) 'Ineligible registration exposed credential status or prompts.'
        }
        Check ((Api $broker "$(Prefix $alias)/passphrase-cache/$keyAlias" PUT @{ passphrase = $cachePass } -Raw).StatusCode -eq 403) 'Ineligible registration changed the cache.'
    }
    foreach ($path in 'secrets/unlock','secrets/change-password') {
        Check ((Api $broker "$prefix/$path" POST @{} -Raw).StatusCode -in 400,403,404,405) 'Broker forwarded a store mutation.'
    }
    $wrong = "/remote-workflow/$peerAlias/$revision/$([Guid]::NewGuid())"
    Check ((Api $broker "$wrong/secrets/status" -Raw).StatusCode -eq 409) 'Wrong peer instance was accepted.'
    $null = Api $peer '/secrets/unlock' POST @{ intent = 'initialize'; password = $master }
    Check (Api $broker "$prefix/secrets/status").unlocked 'Peer-only initialization was not reflected.'
    Fixture-Cli $peer @('daemon','stop') -Lifecycle
    Start-Daemon $peer
    Check ((Api $broker "$prefix/secrets/status" -Raw).StatusCode -eq 409) 'Stale peer binding remained usable.'
    $prefix = Prefix $peerAlias
    $locked = Api $broker "$prefix/secrets/status"
    Check ($locked.initialized -and !$locked.unlocked) 'Restart did not produce the expected locked store.'
    Pass 'Bound peer status, scoped access, untrusted transport and remote store mutation refusal.'

    $ct = [Threading.CancellationToken]::None
    if ($FixtureOnly) {
        Start-HeadlessClient
        $view = Client-Call OpenRegisteredCredentials @($peerAlias, $null, $ct)
        $credentialBinding = $view.Binding
        $cacheHost = @($view.Hosts | Where-Object { $_.Host.Name -ceq $keyAlias }) | Select-Object -First 1
        Check ($cacheHost.Host.Host -ceq '127.0.0.1' -and !$view.Summary.Unlocked) 'Packaged client did not bind peer route and locked state.'
    }

    if (!$FixtureOnly) {
        $app = Launch $appPath @() $broker
        $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
        $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        $null = Await { (Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue) -match
            'event stream client connected' } 'WinUI did not connect to the isolated broker.'
        Invoke-Control (Await { Find $main 'TopMenuTools' } 'Main menu unavailable.')
        Expand-ReviewRegisteredMenu $main
        Invoke-Control (Await { Windows | ForEach-Object { Find $_ 'MenuRegisteredCredentials' } | Select-Object -First 1 } 'Credential menu unavailable.')
        $window = Await { Windows | Where-Object { Find $_ 'RegisteredCredentialsService' } | Select-Object -First 1 } 'Credential window unavailable.'
        $null = Await { (Control-Text Status) -like '*请选择登记服务*' } 'Initial UI selected a service implicitly.'
        Select-Choice Service $peerAlias -Expand
        $null = Await { (Control-Text Recovery) -like '*所在设备解锁*' } 'Missing service-device unlock guide.'
        Check (!(Control Remember).Current.IsEnabled -and !(Control Passphrase).Current.IsEnabled) 'Cache host was preselected.'
    }

    $null = Api $peer '/secrets/unlock' POST @{ intent = 'unlock'; password = $master }
    Check (Api $broker "$prefix/secrets/status").unlocked 'Peer-local unlock was not reflected.'
    Read-Probe (Start-Probe $keyAlias) $false 'Encrypted key worked before remembering a passphrase.'
    if (!$FixtureOnly) {
        Click Refresh
        $null = Await { (Control-Text CredentialStatus) -like '*已解锁*' } 'WinUI did not refresh unlocked status.'
        Select-Choice Host $keyAlias -Expand -Contains
        Check ((Control-Text Route) -like '*127.0.0.1*' -and (Control-Text Route) -notlike '*broker-fixture.invalid*') 'WinUI used a broker host route.'
        Secret-Input Passphrase $cachePass
        Click Remember
        $null = Await { (Control-Text Result) -like '*设置临时口令*' } 'WinUI did not acknowledge the cache write.'
    } else {
        $summary = Client-Call ReadRegisteredCredentialSummary @($credentialBinding.Connection, $ct)
        Check $summary.Unlocked 'Packaged client did not refresh peer-local unlock.'
        $null = Client-Call ChangeRegisteredPassphrase @($credentialBinding, $cacheHost, $cachePass, $ct)
    }
    Read-Probe (Start-Probe $keyAlias) $true 'Encrypted-key SSH did not work with a remembered passphrase.'
    if (!$FixtureOnly) {
        Click Clear
        Confirm -Cancel
        Read-Probe (Start-Probe $keyAlias) $true 'Canceling the all-cache clear evicted the key.'
        Click Forget
        Confirm
        $null = Await { (Control-Text Result) -like '*已清除*' } 'WinUI did not acknowledge per-host clear.'
        Read-Probe (Start-Probe $keyAlias) $false 'Host cache clear left the key accessible.'
        Secret-Input Passphrase $cachePass
        Click Remember
        $null = Await { (Control-Text Result) -like '*设置临时口令*' } 'WinUI could not refill the cache.'
        Click Clear
        Confirm
        $null = Await { (Control-Text Result) -like '*已清空*' } 'WinUI did not acknowledge full clear.'
        Secret-Input Passphrase $cachePass
        Select-Choice Service $otherAlias -Expand
        $null = Await { (Control-Text Source) -like "*$otherAlias*" -and (Control Host).Current.IsEnabled } 'Could not switch credential service.'
        Select-Choice Host $keyAlias -Expand -Contains
        Check (!(Control Remember).Current.IsEnabled) 'Changing service preserved a secret draft.'
        Select-Choice Service $peerAlias -Expand
    } else {
        $null = Client-Call ChangeRegisteredPassphrase @($credentialBinding, $cacheHost, $null, $ct)
        Read-Probe (Start-Probe $keyAlias) $false 'Host cache clear left the key accessible.'
        $null = Client-Call ChangeRegisteredPassphrase @($credentialBinding, $cacheHost, $cachePass, $ct)
        $null = Client-Call ChangeRegisteredPassphrase @($credentialBinding, $null, $null, $ct)
    }
    Read-Probe (Start-Probe $keyAlias) $false 'Full cache clear left the key accessible.'
    Pass 'Real OpenSSH encrypted key validated remember, per-host clear and full clear on the registered peer.'

    if (!$FixtureOnly) { Click PromptsTab }
    $first = Start-Probe $promptAlias
    $original = Wait-Prompt $first
    if (!$FixtureOnly) {
        Select-Choice PromptList $original.nonce.Substring(0,8) -Contains
        Secret-Input Answer $promptPass
        Click Respond
        $null = Await { (Control-Text Result) -like '*已提交应答*' } 'WinUI did not show a one-time answer receipt.'
    } else {
        $originalRow = @(Client-Call ReadRegisteredCredentialPrompts @($credentialBinding, $ct)) | Where-Object { $_.Nonce -eq [Guid]$original.nonce }
        Check (Client-Call AnswerRegisteredCredentialPrompt @($credentialBinding, $originalRow, $promptPass, $ct)) 'Packaged client did not obtain the answer receipt.'
    }
    Read-Probe $first $true 'Real OpenSSH keyboard-interactive auth did not succeed after the answer.'

    $expiring = Start-Probe $promptAlias 8
    $expired = Wait-Prompt $expiring
    if (!$FixtureOnly) {
        Select-Choice PromptList $expired.nonce.Substring(0,8) -Contains
        Secret-Input Answer $promptPass
    } else {
        $expiredRow = @(Client-Call ReadRegisteredCredentialPrompts @($credentialBinding, $ct)) | Where-Object { $_.Nonce -eq [Guid]$expired.nonce }
    }
    Read-Probe $expiring $false 'Unanswered challenge succeeded or did not expire.'
    $null = Await { @((Api $broker "$prefix/prompts/pending").pending | Where-Object nonce -CEQ $expired.nonce).Count -eq 0 } 'Expired challenge remained listed.'
    if (!$FixtureOnly) {
        $null = Await { !(Control Respond).Current.IsEnabled -and (Control-Text PromptCount) -like '*0 条*' } 'Expired prompt stayed actionable in WinUI.'
    } else {
        $null = Relay reset
        Check (!(Client-Call AnswerRegisteredCredentialPrompt @($credentialBinding, $expiredRow, $promptPass, $ct))) 'Packaged client accepted an expired nonce.'
        Check (@((Relay stats).requests | Where-Object path -CEQ '/prompts/respond').Count -eq 0) 'Packaged client forwarded an expired nonce.'
    }
    Pass 'Real PAM prompt accepted a manual answer and an unanswered prompt expired without authenticating.'

    $lost = Start-Probe $promptAlias
    $lostPrompt = Wait-Prompt $lost
    $null = Relay reset
    $null = Relay set @{ rules = @{ '/prompts/respond' = @{ mode = 'drop'; method = 'POST'; exact = $true; times = 1 } } }
    if (!$FixtureOnly) {
        Select-Choice PromptList $lostPrompt.nonce.Substring(0,8) -Contains
        Secret-Input Answer $promptPass
        Click Respond
        $null = Await { (Control-Text Result) -like '*结果待确认*' } 'Lost receipt did not become unknown in WinUI.'
        Check (!(Control Respond).Current.IsEnabled -and !(Control Service).Current.IsEnabled) 'Unknown result left submission or switching enabled.'
        Click Review
        $null = Await { (Control Acknowledge).Current.IsEnabled -and (Control-Text Result) -like '*已无该提示*' } 'Read-only prompt review failed.'
        Click Acknowledge
        Check (!(Control Respond).Current.IsEnabled) 'Finishing review reopened the attempted answer.'
    } else {
        $lostRow = @(Client-Call ReadRegisteredCredentialPrompts @($credentialBinding, $ct)) | Where-Object { $_.Nonce -eq [Guid]$lostPrompt.nonce }
        $unknown = $false
        try { $null = Client-Call AnswerRegisteredCredentialPrompt @($credentialBinding, $lostRow, $promptPass, $ct) }
        catch { $unknown = $_.Exception.GetBaseException().GetType().Name -ceq 'ManagementResultUnknownException' -or
            $_.Exception.InnerException.GetType().Name -ceq 'ManagementResultUnknownException' }
        Check $unknown 'Packaged client did not classify dropped prompt reply as unknown.'
        $remaining = @(Client-Call ReadRegisteredCredentialPrompts @($credentialBinding, $ct))
        Check (@($remaining | Where-Object { $_.Nonce -eq [Guid]$lostPrompt.nonce }).Count -eq 0) 'Read-back still lists the consumed prompt.'
        $blocked = $false
        try { $null = Client-Call AnswerRegisteredCredentialPrompt @($credentialBinding, $lostRow, $promptPass, $ct) }
        catch { $blocked = $_.Exception.GetBaseException() -is [ArgumentException] }
        Check $blocked 'Packaged client did not preserve the one-attempt guard across read-back.'
    }
    Read-Probe $lost $true 'The one forwarded answer did not authenticate when its reply was lost.'
    $trace = @((Relay stats).requests)
    $writes = @($trace | Where-Object { $_.path -ceq '/prompts/respond' -and $_.method -ceq 'POST' })
    Check ($writes.Count -eq 1 -and $writes[0].mode -ceq 'drop') 'Lost receipt caused a repeat write or never reached the peer.'
    Check (@($trace | Where-Object { $_.path -ceq '/prompts/pending' -and $_.method -ceq 'GET' -and $_.at -gt $writes[0].at }).Count -gt 0) 'Lost receipt was not followed by a read-only check.'
    Pass 'Lost prompt receipt produced one forwarded answer and a read-only check.'

    Set-Content -LiteralPath $registryPath -Value ($registered.Replace($otherAlias, "$otherAlias-moved")) -Encoding utf8NoBOM
    Check ((Api $broker "$prefix/secrets/status" -Raw).StatusCode -eq 409) 'Stale registry revision remained usable.'
    if (!$FixtureOnly) {
        $null = Await { (Control-Text Status) -like '*已变化*' -and !(Control Answer).Current.IsEnabled } 'WinUI kept the old registration.'
        Select-Choice Service $limitedAlias -Expand
        $null = Await { (Control-Text Status) -like '*完整管理权限*' } 'WinUI did not explain scoped access refusal.'
        Select-Choice Service $plainAlias -Expand
        $null = Await { (Control-Text Status) -like '*HTTPS*' } 'WinUI did not explain untrusted transport refusal.'
    }

    Check ((Get-FileHash -LiteralPath (Join-Path $broker.config 'hosts.json')).Hash -ceq $brokerHash) 'Registered operations changed broker hosts.'
    Check (!(Test-Path -LiteralPath (Join-Path $broker.config 'secrets.enc'))) 'Registered operations opened a local credential store.'
    foreach ($service in $services) {
        foreach ($file in Get-ChildItem -LiteralPath $service.config -File | Where-Object { $_.Name -match '^(app[.]log|audit.*[.](jsonl|json)|hosts[.]json)$' }) {
            $contents = Get-Content -LiteralPath $file.FullName -Raw
            foreach ($secret in $cachePass, $promptPass, $master, $broker.token, $peer.token) {
                Check (!$contents -or !$contents.Contains($secret)) 'Fixture logs or host config retained credential material.'
            }
        }
    }
    Pass 'Stale registry invalidated the selection and inspected logs and host config contained no fixture secrets.'
} catch { $failure = $_ }
finally {
    if ($client) { $client.Dispose() }
    foreach ($name in $savedEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name]) }
    [AppContext]::SetData('APP_CONTEXT_BASE_DIRECTORY', $priorBase)
    $execHttp.Dispose()
    if ($app -and !$app.HasExited) { $app.Kill(); $null = $app.WaitForExit(5000) }
    foreach ($service in $services) {
        if ($service.token) { try { Fixture-Cli $service @('daemon','stop') -Lifecycle } catch { Write-Warning 'Fixture daemon stop failed.' } }
    }
    $ownership = & $DockerPath inspect --format ('{{index .Config.Labels "' + $containerLabel + '"}}') $container 2>$null
    if ($LASTEXITCODE -eq 0 -and $ownership -ceq $run) { & $DockerPath rm -f $container *> $null }
    foreach ($child in $children) {
        if (!$child.HasExited) { $child.Kill(); $null = $child.WaitForExit(5000) }
        $child.Dispose()
    }
    $hashes = foreach ($path in $hashFiles) { @{ file = [IO.Path]::GetFileName($path); sha256 = (Get-FileHash -LiteralPath $path).Hash } }
    $summary = @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks; sha256 = @($hashes) }
    if ($failure) { $summary.failure_line = $failure.InvocationInfo.ScriptLineNumber; $summary.failure_type = $failure.Exception.GetType().Name }
    ConvertTo-Json -InputObject $summary -Depth 5 | Set-Content -LiteralPath (Join-Path $evidence 'summary.json') -Encoding utf8NoBOM
    $resolvedTemp = [IO.Path]::GetFullPath($tmp)
    if ([IO.Path]::GetDirectoryName($resolvedTemp) -ieq [IO.Path]::GetTempPath().TrimEnd([char]92) -and
        [IO.Path]::GetFileName($resolvedTemp).StartsWith('a2s-b18-creds-')) {
        Remove-Item -LiteralPath $resolvedTemp -Recurse -Force
    }
}
if ($failure) { throw $failure }
Write-Host "Evidence $evidence"
