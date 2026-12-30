#requires -Version 7.3
<#
.SYNOPSIS
Verify registered WinUI terminals through isolated daemons and Docker OpenSSH.
.DESCRIPTION
Use pwsh -STA for WinUI and keyboard checks. Use -FixtureOnly for the WebSocket
contract without starting WinUI. Pass an explicit -DockerPath for a nondefault CLI.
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
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for WinUI checks.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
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
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b18-terminal-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b18-terminal-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$containers = [Collections.Generic.List[hashtable]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$checks = [Collections.Generic.List[string]]::new()
$label = 'io.agent2ssh.b18-terminal'
$image = 'agent2ssh-windows-sshd:local'
$hostAlias = 'b18-shared-host'
$hiddenAlias = 'b18-hidden-host'
$east = 'b18-east'
$west = 'b18-west'
$legacy = 'b18-legacy'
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
    $fixture = @{ name = "a2s-b18-terminal-$run-$side"; port = (Port); key = (Join-Path $temp "ssh-$side") }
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
    if ($relay) { New-Relay $service }
    $service
}

function New-Relay($service) {
    $service.relay = "127.0.0.1:$(Port)"
    $service.control = "127.0.0.1:$(Port)"
    $null = Run-Process $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),
        '--listen',$service.relay.Split(':')[1],'--upstream',$service.address,
        '--control',$service.control.Split(':')[1],'--semantic-trace') -pipe
    $null = Await { Invoke-RestMethod "http://$($service.control)/stats" -NoProxy -TimeoutSec 2 } 'Peer relay not ready.'
}
function Register {
    $entries = foreach ($entry in @(
        @{ alias = $east; proxy = $peer }, @{ alias = $west; proxy = $peer }, @{ alias = $legacy; proxy = $oldProxy }
    )) {
        @"
[[remotes]]
alias = "$($entry.alias)"
url = "http://$($entry.proxy.relay)"
token = "$($peer.token)"
"@
    }
    $entries -join "`n`n" | Set-Content -LiteralPath (Join-Path $broker.config 'remotes.toml') -Encoding utf8NoBOM
    (Fixture-Cli $broker @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision
}
function Read-Binding([string]$alias) {
    Api $broker '/remote-workflow/bind' POST @{ alias = $alias; registry = $revision }
}
function Move-Host($server, $ssh) {
    $current = (Api $server '/hosts') | Where-Object name -CEQ $hostAlias
    $changed = $current | ConvertTo-Json -Depth 12 | ConvertFrom-Json
    $changed.port = $ssh.port
    $changed.user = $ssh.user
    $changed.key_path = $ssh.key
    $saved = Api $server '/hosts' PUT @{ intent = 'update'; original_name = $hostAlias; expected = $current; host = $changed }
    Check ($saved.port -eq $ssh.port) 'Fixture could not update the peer SSH route.'
}
function Login-Count($ssh) {
    Assert-Container $ssh
    [int](Docker @('exec',$ssh.name,'bash','/tmp/a2s-sftp-login-count'))
}
function Connection-Count($ssh) {
    Assert-Container $ssh
    [int](Docker @('exec',$ssh.name,'bash','-c',
        'logs=("$HOME"/agent2ssh-w3.*/sftp-sshd.log); grep -c "^Connection from " "${logs[0]}" || :'))
}
function State {
    [ordered]@{
        local_connections = Connection-Count $left
        peer_connections = Connection-Count $right
        local_logins = Login-Count $left
        peer_logins = Login-Count $right
        peer_upgrades = @((Trace $peer) | Where-Object { $_.path -ceq '/terminal' -and $_.semantic -ceq 'websocket' }).Count
        legacy_upgrades = @((Trace $oldProxy) | Where-Object { $_.path -ceq '/terminal' -and $_.semantic -ceq 'websocket' }).Count
        broker_sessions = @((Api $broker '/sessions/usage').sessions | Where-Object host -CEQ $hostAlias |
            Sort-Object id | ForEach-Object id)
        peer_sessions = @((Api $peer '/sessions/usage').sessions | Where-Object host -CEQ $hostAlias |
            Sort-Object id | ForEach-Object id)
    }
}
function Same-State($before, $after, [string]$message) {
    Check (($before | ConvertTo-Json -Compress) -ceq ($after | ConvertTo-Json -Compress)) $message
}
function New-Socket($binding, $route, [string]$alias) {
    $socket = [Net.WebSockets.ClientWebSocket]::new()
    $socket.Options.Proxy = $null
    $socket.Options.CollectHttpResponseDetails = $true
    $socket.Options.SetRequestHeader('Authorization', "Bearer $($broker.token)")
    $socket.Options.SetRequestHeader('x-agent2ssh-workflow-instance', $broker.health.instance_id)
    $data = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $route -Depth 12 -Compress))
    $socket.Options.SetRequestHeader('x-agent2ssh-terminal-route', [Convert]::ToBase64String($data))
    $address = "ws://$($broker.address)/remote-workflow/$alias/$revision/$($binding.health.instance_id)/terminal?host=$([Uri]::EscapeDataString($hostAlias))"
    try {
        $socket.ConnectAsync([Uri]$address, $wireBudget.Token).GetAwaiter().GetResult() | Out-Null
    } catch {
        $status = [int]$socket.HttpStatusCode
        $socket.Dispose()
        throw "Terminal upgrade returned HTTP $status."
    }
    $socket
}
function Invoke-WireRoundTrip($socket, [string]$side) {
    $bytes = [byte[]]::new(8192)
    $buffer = [ArraySegment[byte]]::new($bytes)
    $text = [Text.StringBuilder]::new()
    $reply = [Text.StringBuilder]::new()
    $id = $null
    while (!$id) {
        $message = $socket.ReceiveAsync($buffer, $wireBudget.Token).GetAwaiter().GetResult()
        if ($message.MessageType -ceq [Net.WebSockets.WebSocketMessageType]::Close) { throw 'PTY closed during handshake.' }
        if ($message.MessageType -cne [Net.WebSockets.WebSocketMessageType]::Text) { continue }
        [void]$text.Append([Text.Encoding]::UTF8.GetString($bytes, 0, $message.Count))
        if (!$message.EndOfMessage) { continue }
        $control = $text.ToString() | ConvertFrom-Json
        [void]$text.Clear()
        if ($control.type -ceq 'error') { throw "SSH fixture error: $($control.error)" }
        if ($control.type -ceq 'connected') { $id = $control.terminal_id }
    }
    $command = "test -t 0 && cat w8-server-$side.txt && printf '%s-%s\n' 'B18' '$run'`r"
    $inputBytes = [ArraySegment[byte]]::new([Text.Encoding]::UTF8.GetBytes($command))
    $socket.SendAsync($inputBytes,[Net.WebSockets.WebSocketMessageType]::Binary,$true,$wireBudget.Token).GetAwaiter().GetResult() | Out-Null
    try {
        while (!$reply.ToString().Contains("fixture $side") -or !$reply.ToString().Contains("B18-$run")) {
            $message = $socket.ReceiveAsync($buffer, $wireBudget.Token).GetAwaiter().GetResult()
            if ($message.MessageType -ceq [Net.WebSockets.WebSocketMessageType]::Close) { throw 'PTY closed before output.' }
            if ($message.MessageType -ceq [Net.WebSockets.WebSocketMessageType]::Binary) {
                [void]$reply.Append([Text.Encoding]::UTF8.GetString($bytes, 0, $message.Count))
            }
        }
    } finally {
        Evidence "wire-output-$side" @{ pty = $id; output = $reply.ToString() }
    }
    [string]$id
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
function Control([string]$id) {
    if ($item = Find $main $id) { return $item }
    foreach ($window in Windows) { if ($item = Find $window $id) { return $item } }
}
function Label([string]$id) {
    $item = Control $id
    if ($item) {
        $name = $item.Current.Name
        if (!$name) { $name = $item.Current.HelpText }
        $name
    }
}
function Click([string]$id) {
    $item = Await { $item = Control $id; if ($item.Current.IsEnabled) { $item } } "WinUI control $id unavailable."
    $item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
. "$PSScriptRoot/registered-selection.ps1"
function Select-Service([string]$prefix, [string]$alias) {
    $box = Await { $box = Control "${prefix}Service"; if ($box.Current.IsEnabled) { $box } } 'Service picker unavailable.'
    $existing = @($box.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection())
    if ($existing.Count -eq 1 -and $existing[0].Current.Name -ceq $alias) { return }
    $expand = $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    $item = Await {
        foreach ($window in @($box) + @(Windows)) {
            foreach ($row in $window.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) {
                if ($row.Current.Name -ceq $alias) { return $row }
            }
        }
    } "Service choice $alias unavailable."
    Select-RegisteredRow $box $item $expand $alias
}
function Set-Text([string]$id, [string]$text) {
    $item = Await { $item = Control $id; if ($item.Current.IsEnabled) { $item } } "WinUI input $id unavailable."
    $item.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($text)
}
function Show-ServiceWindow([string]$name) {
    Click TopMenuTools
    $entry = Await { if ($item = Control "MenuRegistered$name") { $item } else { Control MenuRegisteredActions } } 'Registered service menu unavailable.'
    if ($entry.Current.AutomationId -eq 'MenuRegisteredActions') { Expand-RegisteredActions $entry }
    Click "MenuRegistered$name"
    $null = Await { Control "Registered${name}Service" } "Registered $name did not open."
}
function Search-Host([string]$alias) {
    Set-Text RegisteredPaletteQuery $alias
    if ($alias -ceq $hostAlias) {
        $null = Await {
            $list = Control RegisteredPaletteHosts
            if ($list) {
                @($list.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) |
                    Where-Object { $_.Current.Name.StartsWith($hostAlias, [StringComparison]::Ordinal) } | Select-Object -First 1
            }
        } 'Exact registered host did not appear in search.'
    }
}
function Active-Pty([string]$alias) {
    $null = Await { (Label TitleLabel) -eq "$alias / $hostAlias" -and (Label Bytes) -eq '已收到远端输出' } "Terminal $alias never became active."
    Click ActivityTab
    try {
        $id = Await {
            $message = Label SessionInfo
            if ($message -like "$alias / $hostAlias*" -and $message -match 'PTY\s+([a-f0-9-]{36})' -and $Matches[1]) {
                $Matches[1]
            }
        } "No active PTY for $alias."
        return $id
    } finally { Click TerminalTab }
}
function Send-RealKeys([string]$command) {
    $editor = Await { $item = Control Input; if ($item.Current.IsEnabled) { $item } } 'Terminal keyboard input unavailable.'
    $handle = [IntPtr]$main.Current.NativeWindowHandle
    [void][B18TerminalDesktop]::SetForegroundWindow($handle)
    $null = Await { [B18TerminalDesktop]::GetForegroundWindow() -eq $handle } 'Windows did not grant foreground focus to the fixture app.'
    $editor.SetFocus()
    $null = Await { (Control Input).Current.HasKeyboardFocus } 'The real PTY did not receive keyboard focus.'
    Start-Sleep -Milliseconds 150
    Check ([B18TerminalDesktop]::GetForegroundWindow() -eq $handle) 'Foreground changed before typing.'
    [B18TerminalDesktop]::TypeText($handle, $command)
    Start-Sleep -Milliseconds 250
    Check ([B18TerminalDesktop]::GetForegroundWindow() -eq $handle) 'Foreground changed before Enter.'
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
}
function WinUI-RoundTrip($ssh, [string]$side) {
    $path = "/tmp/b18-$run-$side"
    Send-RealKeys "tty > $path; cat w8-server-$side.txt >> $path; cat $path"
    $null = Await {
        $value = (& $docker exec $ssh.name cat $path 2>$null | Out-String)
        if ($LASTEXITCODE -eq 0) { $value -match '(?m)^/dev/pts/\d+' -and $value -match "(?m)^fixture $side" }
    } "Real key input did not reach the expected SSH PTY $side."
}

try {
    $null = Docker @('image','inspect','--format','{{.Id}}',$image)
    $left = Start-SSH 'a'
    $right = Start-SSH 'b'
    $broker = Start-ServiceFixture 'broker' $left
    $peer = Start-ServiceFixture 'peer' $right -relay
    $oldProxy = @{ address = $peer.address }
    New-Relay $oldProxy
    $oldHealth = $peer.health | ConvertTo-Json -Depth 12 | ConvertFrom-Json
    $oldHealth.capabilities = @($oldHealth.capabilities | Where-Object { $_ -cne 'terminal.bound_route' })
    $rules = @{ op = 'set'; rules = @{ '/health' = @{ mode = 'respond'; exact = $true; status = 200
        body = $oldHealth | ConvertTo-Json -Depth 12 -Compress } } }
    $null = Invoke-RestMethod "http://$($oldProxy.control)/" -Method Post -NoProxy -ContentType 'application/json' -Body ($rules | ConvertTo-Json -Depth 12)
    $revision = Register
    $binding = Read-Binding $east
    $old = Read-Binding $legacy
    Check ($broker.health.instance_id -cne $peer.health.instance_id -and
        $binding.health.instance_id -ceq $peer.health.instance_id -and $binding.terminal -and $binding.terminal_bound_route -and
        !$old.terminal_bound_route) 'Two isolated daemons and the legacy capability fixture were not bound.'
    $before = State

    if ($FixtureOnly) {
        $route = $binding.routes | Where-Object { $_.profiles[0].name -ceq $hostAlias }
        $wireBudget = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(40))
        try {
            $socket = New-Socket $binding $route $east
            try {
                $id = Invoke-WireRoundTrip $socket b
                $null = Await { (State).peer_sessions -ccontains $id } 'Peer does not own the opened PTY.'
                $live = State
                Check ($live.peer_logins -eq $before.peer_logins + 1 -and $live.local_logins -eq $before.local_logins -and
                    $live.peer_connections -eq $before.peer_connections + 1 -and $live.local_connections -eq $before.local_connections -and
                    $live.peer_upgrades -eq $before.peer_upgrades + 1 -and !$live.broker_sessions.Count) 'One exact peer upgrade, PTY and SSH login expected.'
                Pass 'The registered wire route opened one real PTY and returned shell output from the peer.'
                Move-Host $peer $left
                $staleStatus = try { (New-Socket $binding $route $east).Dispose(); 'unexpected-success' } catch { $_.Exception.Message }
                Check ($staleStatus -like '*HTTP 409*') "The old route was not refused: $staleStatus"
                $stale = State
                Check ($stale.peer_sessions -ccontains $id -and $stale.peer_logins -eq $live.peer_logins -and
                    $stale.local_logins -eq $live.local_logins -and $stale.peer_connections -eq $live.peer_connections -and
                    $stale.local_connections -eq $live.local_connections -and $stale.peer_upgrades -eq $live.peer_upgrades + 1) 'Stale route changed live sessions or opened SSH.'
                $fresh = Read-Binding $east
                $updated = $fresh.routes | Where-Object { $_.profiles[0].name -ceq $hostAlias }
                $other = New-Socket $fresh $updated $east
                try {
                    $otherId = Invoke-WireRoundTrip $other a
                    $after = State
                    Check ($otherId -cne $id -and $after.local_logins -eq $stale.local_logins + 1 -and
                        $after.peer_logins -eq $stale.peer_logins -and $after.local_connections -eq $stale.local_connections + 1 -and
                        $after.peer_connections -eq $stale.peer_connections -and $after.peer_sessions -ccontains $otherId -and
                        !$after.broker_sessions.Count) 'Fresh route was not a distinct PTY on the moved SSH endpoint.'
                    Pass 'The stale route returned 409 without SSH, and an explicit fresh upgrade used the new endpoint.'
                    Evidence wire @{ initial_pty = $id; after_address_change_pty = $otherId; before = $before; active = $live; stale = $stale; after = $after }
                } finally { $other.Dispose() }
            } finally { $socket.Dispose() }
        } finally { $wireBudget.Dispose() }
    } else {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class B18TerminalDesktop
{
    // KEYEVENTF_UNICODE exercises real input dispatch without a physical
    // keyboard layout or an active IME changing the shell punctuation.
    [StructLayout(LayoutKind.Explicit, Size=40)]
    private struct Input {
        [FieldOffset(0)] public uint Kind;
        [FieldOffset(10)] public ushort Scan;
        [FieldOffset(12)] public uint Flags;
    }
    [DllImport("user32.dll", SetLastError=true)]
    private static extern uint SendInput(uint count, Input[] data, int size);
    public static void TypeText(IntPtr owner, string text) {
        if (IntPtr.Size != 8) throw new PlatformNotSupportedException();
        foreach (char c in text) {
            if (GetForegroundWindow() != owner) throw new InvalidOperationException("The test window lost focus.");
            var pair = new[] { new Input { Kind=1, Scan=c, Flags=4 }, new Input { Kind=1, Scan=c, Flags=6 } };
            if (SendInput(2, pair, Marshal.SizeOf<Input>()) != 2) throw new InvalidOperationException("Input failed.");
            System.Threading.Thread.Sleep(9);
        }
    }
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
"@
        $app = Run-Process $appPath @() $broker
        $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
        $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        $null = Await {
            (Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue) -match 'event stream client connected'
        } 'WinUI did not connect to the isolated broker.'
        Click TopMenuNav
        Click MenuRegisteredHub
        foreach ($card in @('Connections', 'Palette', 'Files', 'Activity', 'Credentials', 'Notifications',
                'Keys', 'Tunnels', 'Management', 'Team', 'Sync', 'Settings')) {
            $cardName = Await { Label "RegisteredHub$card" } "Registered service card $card has no accessible name."
            Check (![string]::IsNullOrWhiteSpace($cardName)) "Registered service card $card has an empty name."
        }
        $aliasButton = Await { Control "RegisteredHubSource-$east" } 'The hub did not expose an entry for the selected registration.'
        Check ($aliasButton.Current.Name -like "*$east*") 'The service source entry omitted the registration alias.'
        Click "RegisteredHubSource-$east"
        $eastHost = Await { Control "RegisteredConnectionsHost-$hostAlias" } 'The registration entry did not open its host list.'
        Check ($eastHost.Current.Name -like "*$east*$hostAlias*") 'The registered host row did not name its service.'
        Same-State $before (State) 'Browsing a registered source opened a connection.'
        Pass 'The service hub gave each of the 12 cards an accessible name and the alias opened its host list without SSH.'
        Show-ServiceWindow Palette
        Select-Service RegisteredPalette $east
        Search-Host 'b18-does-not-exist'
        Search-Host $hostAlias
        $null = Await { (Label RegisteredPaletteTerminal) -eq '打开主机终端' } 'Search did not expose an explicit terminal action.'
        Same-State $before (State) 'Searching or selecting a registered host opened a connection.'
        Click RegisteredPaletteTerminal
        $firstId = Active-Pty $east
        WinUI-RoundTrip $right b
        $one = State
        Check ($one.peer_sessions -ccontains $firstId -and !$one.broker_sessions.Count -and
            $one.peer_logins -eq $before.peer_logins + 1 -and $one.local_logins -eq $before.local_logins -and
            $one.peer_connections -eq $before.peer_connections + 1 -and $one.local_connections -eq $before.local_connections -and
            $one.peer_upgrades -eq $before.peer_upgrades + 1) 'First explicit WinUI open did not create exactly one peer PTY and SSH login.'
        Pass 'Selecting the registered host made no SSH connection; explicit open sent real keyboard input to one peer PTY.'
        Show-ServiceWindow Palette
        Search-Host $hostAlias
        $null = Await { (Label RegisteredPaletteTerminal) -eq '聚焦主机终端' } 'Existing PTY was not offered for focus.'
        Click RegisteredPaletteTerminal
        Check ((Active-Pty $east) -ceq $firstId) 'Second click did not focus the same PTY.'
        Same-State $one (State) 'Focus opened another connection.'
        Show-ServiceWindow Connections
        Select-Service RegisteredConnections $east
        $row = Await { Control "RegisteredConnectionsHost-$hostAlias" } 'Directory host was not shown.'
        $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
        $null = Await { (Label RegisteredConnectionsTerminal) -eq '聚焦主机终端' } 'Directory did not offer the live PTY for focus.'
        Same-State $one (State) 'Opening and locating the host directory created a connection.'
        Click RegisteredConnectionsTerminal
        Check ((Active-Pty $east) -ceq $firstId) 'Directory focus did not preserve the peer PTY.'
        Click FilesToggle
        $null = Await {
            $picker = Control RegisteredFilesHost
            if (!$picker -or (Label RegisteredFilesStatus) -notlike '*已定位*' -or (Label RegisteredFilesTarget) -notlike "*$east*") {
                return $false
            }
            $rows = @($picker.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection())
            $rows.Count -eq 1 -and $rows[0].Current.Name.StartsWith($hostAlias, [StringComparison]::Ordinal)
        } 'Terminal file action did not prefill the original service and SSH host.'
        Same-State $one (State) 'Prefilling terminal files changed SSH or attached to the broker.'
        Pass 'Palette and directory focus preserved PTY identity and file navigation selected the original service without connecting.'
        Show-ServiceWindow Palette
        Select-Service RegisteredPalette $west
        Search-Host $hostAlias
        $null = Await { (Label RegisteredPaletteTerminal) -eq '打开主机终端' } 'Different service alias inherited the east PTY.'
        Click RegisteredPaletteTerminal
        $westId = Active-Pty $west
        $westState = State
        Check ($westId -cne $firstId -and $westState.peer_sessions -ccontains $westId -and
            $westState.peer_upgrades -eq $one.peer_upgrades + 1 -and $westState.local_logins -eq $one.local_logins) 'Service switch did not keep distinct PTYs.'
        Show-ServiceWindow Palette
        Select-Service RegisteredPalette $east
        Search-Host $hostAlias
        $null = Await { (Label RegisteredPaletteTerminal) -eq '聚焦主机终端' } 'Switching back did not find the correct pane.'
        Move-Host $peer $left
        Click RegisteredPaletteTerminal
        $null = Await { (Label RegisteredPaletteStatus) -like '*已变化*' } 'Stale focus did not refuse the changed address.'
        Same-State $westState (State) 'A stale focus operation opened or replaced a PTY.'
        Select-Service RegisteredPalette $west
        Select-Service RegisteredPalette $east
        Search-Host $hostAlias
        $null = Await { (Label RegisteredPaletteTerminal) -eq '打开主机终端' } 'Fresh lookup incorrectly matched the old address.'
        Click RegisteredPaletteTerminal
        $changedId = Active-Pty $east
        WinUI-RoundTrip $left a
        $changedState = State
        Check ($changedId -cne $firstId -and $changedId -cne $westId -and
            $changedState.peer_sessions -ccontains $changedId -and !$changedState.broker_sessions.Count -and
            $changedState.local_logins -eq $westState.local_logins + 1 -and $changedState.peer_logins -eq $westState.peer_logins -and
            $changedState.local_connections -eq $westState.local_connections + 1 -and
            $changedState.peer_connections -eq $westState.peer_connections) 'Fresh open did not use the changed SSH route through the peer daemon.'
        Pass 'Switching registration isolated PTYs; stale focus refused address changes and explicit fresh open reached the new OpenSSH endpoint.'
        Show-ServiceWindow Palette
        Select-Service RegisteredPalette $legacy
        Search-Host $hostAlias
        $null = Await {
            $item = Control RegisteredPaletteTerminal
            $item -and !$item.Current.IsEnabled -and ((Label RegisteredPaletteStatus) + (Label RegisteredPaletteHostNotice) + $item.Current.HelpText) -match '路由|支持|daemon'
        } 'Legacy peer did not clearly disable bound terminal actions.'
        Same-State $changedState (State) 'The old peer capability fixture was contacted over WebSocket.'
        Pass 'A peer without terminal.bound_route showed a refusal and received no WebSocket upgrade.'
        Evidence winui @{ initial_pty = $firstId; other_registration_pty = $westId; changed_address_pty = $changedId
            before = $before; opened = $one; other_registration = $westState; changed = $changedState }
    }

} catch {
    $failure = $_
    throw
} finally {
    Evidence 'summary' @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks
        failure = if ($failure) { $failure.Exception.Message } else { $null }
        app_sha256 = (Get-FileHash -LiteralPath $appPath).Hash
        assembly_sha256 = (Get-FileHash -LiteralPath (Join-Path $packageRoot 'Agent2SSHNative.dll')).Hash
        check_location = if ($failure) { $failure.ScriptStackTrace } else { $null } }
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
    if ((Split-Path -Leaf $resolved) -like 'a2s-b18-terminal-*' -and
        (Split-Path -Parent $resolved).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Write-Host "Evidence at $evidence"
}
