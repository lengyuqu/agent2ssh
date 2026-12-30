#requires -Version 7.3
<#
.SYNOPSIS
Verify Windows registered workspace boundaries using isolated daemons and Docker OpenSSH.
.DESCRIPTION
Use pwsh -STA for WinUI and pointer checks. Use -FixtureOnly for the WebSocket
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
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b19-workspace-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b19-workspace-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$containers = [Collections.Generic.List[hashtable]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$checks = [Collections.Generic.List[string]]::new()
$label = 'io.agent2ssh.b19-workspace'
$image = 'agent2ssh-windows-sshd:local'
$hostAlias = 'same'
$secondAlias = 'second'
$east = 'east'
$west = 'west'

$app = $main = $failure = $null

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
    $fixture = @{ name = "a2s-b19-workspace-$run-$side"; port = (Port); key = (Join-Path $temp "ssh-$side") }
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
    $target = @{ name = $hostAlias; host = '127.0.0.1'; port = $ssh.port; user = $ssh.user; key_path = $ssh.key
        group = 'stage'; env = 'Stage'; role = 'worker'; owner = 'Alice'; tags = @('Blue') }
    $second = @{ name = $secondAlias; host = '127.0.0.1'; port = $ssh.port; user = $ssh.user; key_path = $ssh.key
        group = 'prod'; env = 'Prod'; role = 'api'; owner = 'Bob'; tags = @('Green') }
    $groups = @(@{ id = 'stage'; name = "$side Staging"; sort_order = 1 },
        @{ id = 'prod'; name = "$side Production"; sort_order = 2 })
    @{ schema_version = 1; hosts = @($target, $second); groups = $groups } | ConvertTo-Json -Depth 8 |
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
        '--control',$service.control.Split(':')[1],'--semantic-trace','--count-terminal-frames') -pipe
    $null = Await { Invoke-RestMethod "http://$($service.control)/stats" -NoProxy -TimeoutSec 2 } 'Peer relay not ready.'
}
function Register([switch]$newRevision) {
    $entries = @(@{ alias = $east; service = $eastPeer }, @{ alias = $west; service = $westPeer })
    if ($newRevision) { $entries += @{ alias = 'revision-marker'; service = $eastPeer } }
    $config = foreach ($entry in $entries) {
        @"
[[remotes]]
alias = "$($entry.alias)"
url = "http://$($entry.service.relay)"
token = "$($entry.service.token)"
"@
    }
    $config -join "`n`n" | Set-Content -LiteralPath (Join-Path $broker.config 'remotes.toml') -Encoding utf8NoBOM
    (Fixture-Cli $broker @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision
}
function Read-Binding([string]$alias) {
    Api $broker '/remote-workflow/bind' POST @{ alias = $alias; registry = $revision }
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
    $peers = foreach ($service in $services) {
        $trace = @(Trace $service)
        [ordered]@{
            instance = $service.health.instance_id
            sessions = @((Api $service '/sessions/usage').sessions | Sort-Object id | Select-Object host,id,kind,pending)
            terminal_sends = @(Api $service '/audit?limit=100' | Where-Object action -CEQ 'terminal_send').Count
            terminal_binary_input = @($trace | Where-Object semantic -CEQ 'terminal-binary-input').Count
            websocket_upgrades = @($trace | Where-Object { $_.path -clike '*/terminal' -and
                $_.semantic -ceq 'websocket' }).Count
        }
    }
    [ordered]@{
        connections = @(Connection-Count $left; Connection-Count $right)
        logins = @(Login-Count $left; Login-Count $right)
        daemons = @($peers)
    }
}
function Same-State($before, $after, [string]$message) {
    Check (($before | ConvertTo-Json -Depth 12 -Compress) -ceq ($after | ConvertTo-Json -Depth 12 -Compress)) $message
}
function New-Socket($binding, $route, [string]$alias) {
    $socket = [Net.WebSockets.ClientWebSocket]::new()
    $socket.Options.Proxy = $null
    $socket.Options.CollectHttpResponseDetails = $true
    $socket.Options.SetRequestHeader('Authorization', "Bearer $($broker.token)")
    $socket.Options.SetRequestHeader('x-agent2ssh-workflow-instance', $broker.health.instance_id)
    $data = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $route -Depth 12 -Compress))
    $socket.Options.SetRequestHeader('x-agent2ssh-terminal-route', [Convert]::ToBase64String($data))
    $address = "ws://$($broker.relay)/remote-workflow/$alias/$revision/$($binding.health.instance_id)/terminal?host=$([Uri]::EscapeDataString($hostAlias))"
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
    $command = "test -t 0 && cat w8-server-$side.txt && printf '%s-%s\n' 'B19' '$run'`r"
    $inputBytes = [ArraySegment[byte]]::new([Text.Encoding]::UTF8.GetBytes($command))
    $socket.SendAsync($inputBytes,[Net.WebSockets.WebSocketMessageType]::Binary,$true,$wireBudget.Token).GetAwaiter().GetResult() | Out-Null
    try {
        while (!$reply.ToString().Contains("fixture $side") -or !$reply.ToString().Contains("B19-$run")) {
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
    Expand-ReviewRegisteredMenu $main
    Click "MenuRegistered$name"
    $null = Await { Control "Registered${name}Service" } "Registered $name did not open."
}
function Search-Host([string]$alias) {
    Set-Text RegisteredPaletteQuery $alias
    $null = Await {
        $list = Control RegisteredPaletteHosts
        if ($list) {
            $selected = @($list.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection())
            $selected.Count -eq 1 -and $selected[0].Current.Name.StartsWith("$alias · ", [StringComparison]::Ordinal)
        }
    } 'Exact registered host was not selected in the palette.'
}
function Active-Pty([string]$label) {
    $null = Await { (Label TitleLabel) -eq $label -and (Label Bytes) -eq '已收到远端输出' } "No active terminal for $label."
    Click ActivityTab
    try {
        Await {
            $message = Label SessionInfo
            if ($message -like "$label*" -and $message -match 'PTY\s+([a-f0-9-]{36})') { $Matches[1] }
        } "No active PTY ID for $label."
    } finally { Click TerminalTab }
}
function Send-RealKeys([string]$command) {
    $editor = Await { $item = Control Input; if ($item.Current.IsEnabled) { $item } } 'Terminal keyboard input unavailable.'
    $handle = [IntPtr]$main.Current.NativeWindowHandle
    [void][B19TerminalDesktop]::SetForegroundWindow($handle)
    $null = Await { [B19TerminalDesktop]::GetForegroundWindow() -eq $handle } 'Windows did not grant foreground focus to the fixture app.'
    $editor.SetFocus()
    $null = Await { (Control Input).Current.HasKeyboardFocus } 'The real PTY did not receive keyboard focus.'
    Start-Sleep -Milliseconds 150
    Check ([B19TerminalDesktop]::GetForegroundWindow() -eq $handle) 'Foreground changed before typing.'
    [B19TerminalDesktop]::TypeText($handle, $command)
    Start-Sleep -Milliseconds 250
    Check ([B19TerminalDesktop]::GetForegroundWindow() -eq $handle) 'Foreground changed before Enter.'
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
}
function WinUI-RoundTrip($ssh, [string]$side, [string]$case = $side) {
    $path = "/tmp/b19-$run-$case"
    Send-RealKeys "tty > $path; cat w8-server-$side.txt >> $path; cat $path"
    $null = Await {
        $value = (& $docker exec $ssh.name cat $path 2>$null | Out-String)
        if ($LASTEXITCODE -eq 0) { $value -match '(?m)^/dev/pts/\d+' -and $value -match "(?m)^fixture $side" }
    } "Real key input did not reach the expected SSH PTY $side."
}

function Foreground($window = $main) {
    Check (!$app.HasExited -and $window.Current.ProcessId -eq $app.Id) 'The fixture window closed.'
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    if ([B19TerminalDesktop]::GetForegroundWindow() -ne $handle) {
        try { $window.SetFocus() } catch {}
        [void][B19TerminalDesktop]::SetForegroundWindow($handle)
    }
    $null = Await { [B19TerminalDesktop]::GetForegroundWindow() -eq $handle } 'The fixture window did not receive foreground focus.' 5
}
function Key([string]$key) {
    Foreground
    [System.Windows.Forms.SendKeys]::SendWait($key)
}
function Visible([string]$id) {
    ($node = Control $id) -and !$node.Current.IsOffscreen -and !$node.Current.BoundingRectangle.IsEmpty
}
function Point([string]$id) {
    $null = Await { Visible $id } "No visible target $id."
    $bounds = (Control $id).Current.BoundingRectangle
    Check ($bounds.Width -gt 20) "No usable bounds for $id."
    @([int]($bounds.Left + $bounds.Width * .34), [int]($bounds.Top + $bounds.Height * .5))
}
function Tab-Menu([string]$id) {
    Foreground
    $point = Point $id
    [B19TerminalDesktop]::Move($point[0], $point[1])
    Start-Sleep -Milliseconds 90
    [B19TerminalDesktop]::Button(0x08)
    Start-Sleep -Milliseconds 55
    [B19TerminalDesktop]::Button(0x10)
    $null = Await { (Visible TabContextMoveLeft) -and (Visible TabContextMoveRight) } 'No movement menu appeared.'
}
function Select-Tab([string]$id) {
    Foreground
    $point = Point $id
    [B19TerminalDesktop]::Move($point[0], $point[1])
    Start-Sleep -Milliseconds 90
    [B19TerminalDesktop]::Button(0x02)
    Start-Sleep -Milliseconds 55
    [B19TerminalDesktop]::Button(0x04)
    $null = Await { Selected $id } "Tab $id was not selected."
}
function Drag([string]$source, [string]$destination, [switch]$crossWindow) {
    Foreground
    $from = Point $source
    $to = Point $destination
    $handle = [IntPtr]$main.Current.NativeWindowHandle
    $cover = [IntPtr]::Zero
    [B19TerminalDesktop]::Move($from[0], $from[1])
    Start-Sleep -Milliseconds 90
    [B19TerminalDesktop]::Button(0x02)
    try {
        Start-Sleep -Milliseconds 130
        for ($step = 1; $step -le 12; $step++) {
            Check ([B19TerminalDesktop]::GetForegroundWindow() -eq $handle) 'Fixture lost the foreground during drag.'
            [B19TerminalDesktop]::Move([int]($from[0] + ($to[0] - $from[0]) * $step / 12),
                [int]($from[1] + ($to[1] - $from[1]) * $step / 12))
            Start-Sleep -Milliseconds 35
        }
        if ($crossWindow) {
            $cover = [B19TerminalDesktop]::Cover($to[0], $to[1])
            [System.Windows.Forms.Application]::DoEvents()
            $null = Await { [B19TerminalDesktop]::OwnsPoint($cover, $to[0], $to[1]) } 'Independent HWND did not cover drop point.' 4
            Check ([B19TerminalDesktop]::GetForegroundWindow() -eq $handle) 'Cover activated instead of testing pointer capture.'
        }
    } finally {
        [B19TerminalDesktop]::Button(0x04)
        Start-Sleep -Milliseconds 220
        if ($cover -ne [IntPtr]::Zero) { [void][B19TerminalDesktop]::DestroyWindow($cover) }
    }
}
function Order([string[]]$ids) {
    $null = Await {
        $leftEdge = [double]::NegativeInfinity
        foreach ($id in $ids) {
            if (!(Visible $id)) { return $false }
            $bounds = (Control $id).Current.BoundingRectangle
            if ($bounds.Left -le $leftEdge) { return $false }
            $leftEdge = $bounds.Left
        }
        return $true
    } "Tab order differs from $($ids -join ', ')."
}
function Selected([string]$id) {
    $tab = Control $id
    $tab -and $tab.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected
}
function Open-Registered([string]$service, [string]$hostName) {
    Show-ServiceWindow Palette
    Select-Service RegisteredPalette $service
    Search-Host $hostName
    Click RegisteredPaletteTerminal
    Active-Pty "$service / $hostName"
}
function Check-FileTarget {
    Click FilesToggle
    $null = Await {
        $picker = Control RegisteredFilesHost
        if (!$picker -or (Label RegisteredFilesStatus) -notlike '*已定位*' -or
            (Label RegisteredFilesTarget) -notlike "*$east*") { return $false }
        $selected = @($picker.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection())
        $selected.Count -eq 1 -and $selected[0].Current.Name.StartsWith($hostAlias, [StringComparison]::Ordinal)
    } 'The split group lost the original file service or host.'
    Foreground
}
function Window-Of([string]$id) {
    foreach ($window in Windows) { if (Find $window $id) { return $window } }
}
function Directory-Reveal {
    Show-ServiceWindow Connections
    Select-Service RegisteredConnections $east
    $directory = Await { Window-Of RegisteredConnectionsService } 'The directory window did not open.'
    $directoryHandle = [IntPtr]$directory.Current.NativeWindowHandle
    $dpi = [B19TerminalDesktop]::GetDpiForWindow($directoryHandle)
    Check ([B19TerminalDesktop]::Resize($directoryHandle, 565, 635)) 'Could not resize the fixture directory.'
    $null = Await { (Visible RegisteredConnectionsSearch) -and (Visible RegisteredConnectionsSort) -and
        (Visible RegisteredConnectionsFilter) -and (Visible RegisteredConnectionsDisplay) } 'Directory controls clipped at narrow width.'
    Evidence directory_view @{ dpi = $dpi; width = $directory.Current.BoundingRectangle.Width
        height = $directory.Current.BoundingRectangle.Height }

    Click RegisteredConnectionsGroup-stage
    $null = Await { (Label RegisteredConnectionsGroup-stage) -like '展开分组*east*' -and !(Control "RegisteredConnectionsHost-$hostAlias") } 'The recorded stage group did not fold.'
    Set-Text RegisteredConnectionsSearch $secondAlias
    $null = Await { Visible "RegisteredConnectionsHost-$secondAlias" } 'Filtered original directory selection is missing.'
    (Control "RegisteredConnectionsHost-$secondAlias").GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Check (Selected "RegisteredConnectionsHost-$secondAlias") 'Could not select the original row before navigating.'

    Foreground
    Show-ServiceWindow Palette
    Select-Service RegisteredPalette $east
    Search-Host $hostAlias
    Click RegisteredPaletteLocate
    $null = Await { (Visible RegisteredConnectionsRestoreDirectory) -and (Visible RegisteredConnectionsReturnOrigin) -and
        (Selected "RegisteredConnectionsHost-$hostAlias") -and (Label RegisteredConnectionsMatchCount) -like '匹配 1 / 2 台*已临时显示*' } 'Palette locate did not select the one excluded host with its filter intact.'
    Click RegisteredConnectionsReturnOrigin
    $origin = Await { Window-Of RegisteredPaletteQuery } 'Original palette window closed unexpectedly.'
    $originHandle = [IntPtr]$origin.Current.NativeWindowHandle
    $null = Await { [B19TerminalDesktop]::GetForegroundWindow() -eq $originHandle -and
        !(Visible RegisteredConnectionsReturnOrigin) -and (Selected "RegisteredConnectionsHost-$secondAlias") -and
        !(Control "RegisteredConnectionsHost-$hostAlias") } 'Returning to origin did not restore the prior exact row and filter.'
    $query = (Control RegisteredConnectionsSearch).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value
    Check ($query -ceq $secondAlias) 'Revealing and returning changed the search.'
    Click RegisteredPaletteLocate
    $null = Await { (Visible RegisteredConnectionsRestoreDirectory) -and (Selected "RegisteredConnectionsHost-$hostAlias") } 'Repeated exact locate failed.'
    Click RegisteredConnectionsRestoreDirectory
    $null = Await { (Selected "RegisteredConnectionsHost-$secondAlias") -and !(Control "RegisteredConnectionsHost-$hostAlias") } 'Restoring in place changed the original selection.'
    Click RegisteredConnectionsClearFilters
    $null = Await { (Label RegisteredConnectionsGroup-stage) -like '展开分组*east*' } 'Temporary navigation changed the stored fold.'
    Pass 'Narrow directory reveals one exact host, restores search, row, and group fold, and returns to the original palette.'
}

try {
    $null = Docker @('image','inspect','--format','{{.Id}}',$image)
    $left = Start-SSH 'a'
    $right = Start-SSH 'b'
    $broker = Start-ServiceFixture 'broker' $left -relay
    $eastPeer = Start-ServiceFixture 'east' $right -relay
    $westPeer = Start-ServiceFixture 'west' $left -relay
    $appService = $broker.Clone()
    $appService.address = $broker.relay
    $status = Fixture-Cli $appService @('daemon','status','--json') | ConvertFrom-Json
    Check ($status.verdict -ceq 'healthy') 'The broker relay does not preserve isolated app discovery.'
    $revision = Register
    $eastBinding = Read-Binding $east
    $westBinding = Read-Binding $west
    Check (@($services.health.instance_id | Sort-Object -Unique).Count -eq 3 -and
        $eastBinding.health.instance_id -ceq $eastPeer.health.instance_id -and
        $westBinding.health.instance_id -ceq $westPeer.health.instance_id -and
        $eastBinding.terminal_bound_route -and $westBinding.terminal_bound_route) 'The three isolated daemons or peer bindings could not be confirmed.'
    $initial = State

    if ($FixtureOnly) {
        $wireBudget = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(45))
        try {
            $eastRoute = $eastBinding.routes | Where-Object { $_.profiles[0].name -ceq $hostAlias }
            $westRoute = $westBinding.routes | Where-Object { $_.profiles[0].name -ceq $hostAlias }
            $eastSocket = New-Socket $eastBinding $eastRoute $east
            try {
                $eastId = Invoke-WireRoundTrip $eastSocket b
                $westSocket = New-Socket $westBinding $westRoute $west
                try {
                    $westId = Invoke-WireRoundTrip $westSocket a
                    $both = State
                    Check ($eastId -cne $westId -and $both.daemons[1].sessions.id -ccontains $eastId -and
                        $both.daemons[2].sessions.id -ccontains $westId -and !$both.daemons[0].sessions.Count -and
                        ($both.connections -join ',') -ceq '1,1' -and ($both.logins -join ',') -ceq '1,1' -and
                        ($both.daemons.terminal_binary_input -join ',') -ceq '2,1,1') 'Wire routes did not each reach one exact remote PTY or frame counts differ.'
                    Evidence fixture @{ initial = $initial; connected = $both }
                    Pass 'Both registration aliases opened distinct real PTYs on the two isolated OpenSSH fixtures.'
                } finally { $westSocket.Dispose() }
            } finally { $eastSocket.Dispose() }
        } finally { $wireBudget.Dispose() }
    } else {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class B19TerminalDesktop
{
    [StructLayout(LayoutKind.Sequential)] private struct Point { public int X, Y; }
    [StructLayout(LayoutKind.Explicit, Size=40)] private struct Input {
        [FieldOffset(0)] public uint Kind;
        [FieldOffset(10)] public ushort Scan;
        [FieldOffset(12)] public uint Flags;
    }
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] private static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Point point);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr CreateWindowEx(int exStyle,
        string type, string title, uint style, int x, int y, int width, int height, IntPtr parent, IntPtr menu,
        IntPtr instance, IntPtr param);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr handle, IntPtr after, int x, int y, int w, int h, uint flags);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool DestroyWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int show);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", SetLastError=true)] private static extern uint SendInput(uint count, Input[] data, int size);

    public static void Move(int x, int y) {
        uint dx = (uint)Math.Round((x - GetSystemMetrics(76) + 0.5) * 65536 / GetSystemMetrics(78));
        uint dy = (uint)Math.Round((y - GetSystemMetrics(77) + 0.5) * 65536 / GetSystemMetrics(79));
        mouse_event(0xC001, dx, dy, 0, UIntPtr.Zero);
    }
    public static void Button(uint flags) => mouse_event(flags, 0, 0, 0, UIntPtr.Zero);
    public static IntPtr Cover(int x, int y) => CreateWindowEx(0x08000088, "BUTTON", "B19 fixture", 0x90800000,
        x - 22, y - 14, 44, 28, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
    public static bool OwnsPoint(IntPtr window, int x, int y) => window != IntPtr.Zero &&
        WindowFromPoint(new Point { X = x, Y = y }) == window;
    public static bool Resize(IntPtr window, int width, int height) => SetWindowPos(window, IntPtr.Zero, 0, 0, width, height, 0x0016);
    public static void TypeText(IntPtr owner, string text) {
        foreach (char c in text) {
            if (GetForegroundWindow() != owner) throw new InvalidOperationException("The fixture window lost focus.");
            var pair = new[] { new Input { Kind=1, Scan=c, Flags=4 }, new Input { Kind=1, Scan=c, Flags=6 } };
            if (SendInput(2, pair, Marshal.SizeOf<Input>()) != 2) throw new InvalidOperationException("Input failed.");
            System.Threading.Thread.Sleep(9);
        }
    }
}
'@
        $app = Run-Process $appPath @() $appService
        $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'Isolated WinUI did not start.'
        $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        $null = Await {
            (Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue) -match 'event stream client connected'
        } 'WinUI did not connect to the isolated broker.'
        [void][B19TerminalDesktop]::ShowWindow($app.MainWindowHandle, 3)
        $offline, $localTab, $eastOne, $splitTab, $westTab, $eastFar = @('TerminalOfflineTab') + @(1..5 | ForEach-Object { "TerminalSessionTab$_" })
        $originalOrder = @($offline, $localTab, $eastOne, $splitTab, $westTab, $eastFar)
        $movedOrder = @($offline, $localTab, $splitTab, $eastOne, $westTab, $eastFar)
        Click NewTerminalButton
        Click "NewTerminalHost-$hostAlias"
        $localId = Active-Pty $hostAlias
        WinUI-RoundTrip $left a 'broker'
        $eastId = Open-Registered $east $hostAlias
        WinUI-RoundTrip $right b
        Click NewTerminalButton
        Click NewTerminalCurrentHost
        $null = Await { (Selected $splitTab) -and (Label Bytes) -eq '已收到远端输出' } 'Second east tab did not open.'
        $splitFirst = Active-Pty "$east / $hostAlias"
        Click SplitTerminal
        Click SplitRight
        $null = Await { (Visible TerminalPaneSelect3) -and (Visible TerminalPaneSelect4) -and
            (Label Bytes) -eq '已收到远端输出' } 'East group did not split into two live panes.'
        $splitSecond = Active-Pty "$east / $hostAlias"
        $westId = Open-Registered $west $hostAlias
        WinUI-RoundTrip $left a
        $farId = Open-Registered $east $secondAlias
        Order $originalOrder

        Select-Tab $eastOne
        Send-RealKeys 'sleep 3; echo B19_BACKGROUND_OUTPUT'
        Select-Tab $splitTab
        Tab-Menu $splitTab
        Click TabContextRename
        Set-Text TabRenameInput 'B19 split'
        Click PrimaryButton
        $null = Await { (Label $splitTab) -like 'B19 split*2 格*' -and (Label $eastOne) -like '*•*' } 'Rename, split, or unread output did not appear.'
        Check-FileTarget
        (Control Input).SetFocus()
        $null = Await { (Control Input).Current.HasKeyboardFocus } 'Terminal input did not take focus.'
        $inputId = (Control Input).GetRuntimeId() -join ','
        $before = State
        Check ($before.daemons[0].sessions.id -ccontains $localId -and $before.daemons[1].sessions.Count -eq 4 -and
            $before.daemons[2].sessions.id -ccontains $westId -and
            @($eastId, $splitFirst, $splitSecond, $farId | Sort-Object -Unique).Count -eq 4 -and
            @($before.daemons[1].sessions | Where-Object pending).Count -eq 0 -and
            @($before.connections | Where-Object { $_ -gt 0 }).Count -eq 2 -and
            @($before.daemons.terminal_binary_input | Where-Object { $_ -gt 0 }).Count -eq 3) 'Live terminal fixtures did not settle with observed PTYs and outbound binary input.'
        Evidence before $before

        Drag $splitTab $eastOne
        Order $movedOrder
        Check ((Selected $splitTab) -and (Control Input).Current.HasKeyboardFocus -and
            ((Control Input).GetRuntimeId() -join ',') -eq $inputId -and (Visible TerminalPaneSelect3) -and
            (Visible TerminalPaneSelect4) -and (Label $splitTab) -like 'B19 split*2 格*' -and
            (Label $eastOne) -like '*•*') 'Drag changed focus, selection, unread output, tab name, or split.'

        Drag $splitTab $localTab
        Order $movedOrder
        Drag $eastOne $westTab
        Order $movedOrder
        Drag $eastOne $eastFar
        Order $movedOrder
        Drag $eastOne $splitTab -crossWindow
        Order $movedOrder

        Tab-Menu $eastOne
        Check ((Control TabContextMoveLeft).Current.IsEnabled -and !(Control TabContextMoveRight).Current.IsEnabled) 'Adjacent foreign service was not blocked.'
        Click TabContextMoveLeft
        Order $originalOrder
        Tab-Menu $eastOne
        Check (!(Control TabContextMoveLeft).Current.IsEnabled -and (Control TabContextMoveRight).Current.IsEnabled) 'Adjacent local tab was not blocked.'
        Click TabContextMoveRight
        Order $movedOrder
        Check ((Selected $splitTab) -and (Label $eastOne) -like '*•*') 'Moving with the menu activated a background tab.'
        Check ((Active-Pty "$east / $hostAlias") -ceq $splitSecond) 'The current split pane did not retain its PTY.'
        Check-FileTarget
        Key '^{TAB}'
        $null = Await { Selected $eastOne } 'Ctrl+Tab did not follow reordered tabs.'
        Check ((Active-Pty "$east / $hostAlias") -ceq $eastId) 'Keyboard traversal selected the wrong PTY.'
        Key '^+{TAB}'
        $null = Await { Selected $splitTab } 'Ctrl+Shift+Tab did not return to the split.'
        $afterMoves = State
        Evidence after_moves $afterMoves
        Same-State $before $afterMoves 'Tab moves or keyboard focus changed TCP, SSH, PTY, WebSocket, or terminal-send counts.'
        Pass 'Physical drag and both menu moves preserved selection, focus, split, file context, PTYs, unread output, and counts.'

        Directory-Reveal
        Same-State $afterMoves (State) 'Temporary directory navigation opened SSH or sent terminal data.'
        Foreground
        Tab-Menu $splitTab
        Check ((Control TabContextMoveRight).Current.IsEnabled) 'Same-service menu did not offer the candidate before the registry update.'
        Check ((Register -newRevision) -cne $revision) 'Unable to change the fixture registry revision.'
        # The broker checks the registry every second and ends the previous
        # revision's relays independently of the menu. Observe this BEFORE
        # clicking so closure cannot hide any side effect from the stale item.
        $null = Await {
            $eastUsage = (Api $eastPeer '/sessions/usage').sessions
            $westUsage = (Api $westPeer '/sessions/usage').sessions
            !$eastUsage.Count -and !$westUsage.Count
        } 'Registry change did not retire the five registered peer PTYs.'
        $retired = State
        Evidence after_registry_change $retired
        $expected = $afterMoves | ConvertTo-Json -Depth 12 | ConvertFrom-Json -AsHashtable
        $expected.daemons[1].sessions = @()
        $expected.daemons[2].sessions = @()
        Same-State $expected $retired 'Registry change altered the local PTY, input counts, login or connection counts.'
        Check (Visible TabContextMoveRight) 'Pending move menu closed before the stale click.'
        Click TabContextMoveRight
        $null = Await { (Label Bytes) -like '*已变化*' } 'The stale move did not report the changed registration.'
        Order $movedOrder
        $final = State
        Evidence after_stale $final
        Same-State $retired $final 'Stale move or refused drops touched a connection or PTY.'
        Pass 'Local, foreign, intervening-service, cross-window, and stale registry targets could not move a tab.'
    }
} catch {
    $failure = $_
    throw
} finally {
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
    if ((Split-Path -Leaf $resolved) -like 'a2s-b19-workspace-*' -and
        (Split-Path -Parent $resolved).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Evidence summary @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks
        assembly_sha256 = (Get-FileHash -LiteralPath (Join-Path $packageRoot 'Agent2SSHNative.dll')).Hash
        failure = if ($failure) { $failure.Exception.Message } else { $null }
        check_location = if ($failure) { $failure.ScriptStackTrace } else { $null } }
    Write-Host "Evidence at $evidence"
}
