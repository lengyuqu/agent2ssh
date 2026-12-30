#requires -Version 7.3
<#
.SYNOPSIS
Review registered Windows files against two isolated daemons and Docker OpenSSH.
.DESCRIPTION
Run with -FixtureOnly for the client, broker and SSH checks without any windows.
Omit -FixtureOnly in pwsh -STA for the same checks plus WinUI. That path expects
the integrated package with MenuRegisteredFiles. Supply DOCKER_HOST when needed.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [switch]$FixtureOnly,
    [switch]$B19Operations,
    [string]$DockerPath = 'docker.exe'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for WinUI checks.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    Add-Type -Name RegisteredFilesDpi -Namespace Review -MemberDefinition @"
[System.Runtime.InteropServices.DllImport("user32.dll")]
public static extern uint GetDpiForWindow(System.IntPtr window);
"@
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
foreach ($file in $appPath, $cli, (Join-Path $packageRoot 'tools/agent2ssh-daemon.exe')) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command $DockerPath -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$dotnet = (Get-Command dotnet.exe -CommandType Application | Select-Object -First 1).Source
$run = [Guid]::NewGuid().ToString('N').Substring(0, 12)
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b16-files-').FullName
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$containers = [Collections.Generic.List[hashtable]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$checks = [Collections.Generic.List[string]]::new()
$label = 'io.agent2ssh.b16-files'
$image = 'agent2ssh-windows-sshd:local'
$hostAlias = 'b16-same-host'
$app = $main = $window = $failure = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 25) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($value = & $condition) { return $value } }
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'HttpRequestException', 'MethodInvocationException', 'WebException', 'TaskCanceledException') { throw }
        }
        Start-Sleep -Milliseconds 120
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
function Run-Process([string]$file, [string[]]$arguments, $service = $null, [switch]$pipe) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -cne $appPath
    $start.WorkingDirectory = if ($file -in $appPath, $cli) { Split-Path -Parent $file } else { $temp }
    $start.RedirectStandardOutput = $start.RedirectStandardError = $pipe.IsPresent
    if ($pipe) { $start.StandardOutputEncoding = $start.StandardErrorEncoding = [Text.Encoding]::UTF8 }
    $start.RedirectStandardInput = $file -ceq $docker
    if ($service) {
        foreach ($key in 'AGENT2SSH_CONFIG_DIR','APPDATA','LOCALAPPDATA','HOME','USERPROFILE') {
            $start.Environment[$key] = $service.config
        }
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $service.address
        foreach ($key in 'AGENT2SSH_DAEMON_TOKEN','AGENT2SSH_DAEMON_URL','COMPLETE') { [void]$start.Environment.Remove($key) }
    }
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    $children.Add($process)
    $process
}
function Fixture-Cli($service, [string[]]$arguments, [switch]$lifecycle) {
    $process = Run-Process $cli $arguments $service -pipe:(!$lifecycle)
    if (!$lifecycle) { $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.ReadToEndAsync() }
    Check ($process.WaitForExit(20000) -and $process.ExitCode -eq 0) "Fixture CLI $($arguments -join ' ') failed."
    if (!$lifecycle) {
        Check ($stdout.Wait(4000) -and $stderr.Wait(4000)) 'Fixture CLI output did not close.'
        $stdout.GetAwaiter().GetResult()
    }
}
function Docker([string[]]$arguments) {
    $output = & $docker @arguments
    Check ($LASTEXITCODE -eq 0) "Fixture Docker $($arguments[0]) failed."
    ($output -join "`n").Trim()
}
function Assert-Container($fixture) {
    $actual = Docker @('inspect','--format', ('{{index .Config.Labels "' + $label + '"}}'), $fixture.name)
    Check ($actual -ceq $run) 'The SSH container is not owned by this fixture.'
}
function Start-SSH([string]$side) {
    $fixture = @{ name = "a2s-b16-files-$run-$side"; port = (Port); key = (Join-Path $temp "ssh-$side") }
    $containers.Add($fixture)
    $process = Run-Process $docker @('run','--pull=never','--rm','-i','--name',$fixture.name,
        '--label',"$label=$run",'--publish',"127.0.0.1:$($fixture.port):$($fixture.port)",
        '-e','A2S_FIXTURE_LISTEN=0.0.0.0',$image,"$($fixture.port)",'/tmp/fixture-client','sftp',$side) -pipe
    $ready = $process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(40)).GetAwaiter().GetResult()
    Check ($ready -match '^READY (.+)$') "OpenSSH $side did not start."
    $fixture.user = $ready.Substring(6)
    Assert-Container $fixture
    $null = Docker @('cp',"$($fixture.name):/tmp/fixture-client",$fixture.key)
    $marker = Docker @('exec',$fixture.name,'find','/home','-name',"w8-server-$side.txt")
    Check ($marker -match '^/home/[^\r\n]+/w8-server-[ab]\.txt$') "Could not identify the isolated SSH directory: $marker"
    $fixture.folder = $marker.Substring(0, $marker.LastIndexOf('/'))
    $fixture
}
function Api($service, [string]$path, [string]$method = 'GET', $data = $null) {
    $request = @{ Uri = "http://$($service.address)$path"; Method = $method; NoProxy = $true; TimeoutSec = 15
        Headers = @{ Authorization = "Bearer $($service.token)" } }
    if ($service.health) { $request.Headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    if ($null -ne $data) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $data -Depth 12 -Compress }
    Invoke-RestMethod @request
}
function Start-ServiceFixture([string]$side, $ssh, [switch]$relay) {
    $service = @{ config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName; address = "127.0.0.1:$(Port)" }
    $services.Add($service)
    @{ schema_version = 1; hosts = @(@{ name = $hostAlias; host = '127.0.0.1'; port = $ssh.port; user = $ssh.user; key_path = $ssh.key }) } |
        ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $service.config 'hosts.json') -Encoding utf8NoBOM
    @'
enabled = true
window_secs = 60
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
default_source_max_sessions = 16
default_host_max_sessions = 16
default_tag_max_sessions = 16
'@ | Set-Content -LiteralPath (Join-Path $service.config 'execution_limits.toml') -Encoding utf8NoBOM
    Fixture-Cli $service @('daemon','start') -lifecycle
    $service.started = $true
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    $service.health = Await { $health = Api $service '/health'; if ($health.ok) { $health } } "Daemon $side not ready."
    Check (($service.health.config_dir -replace '^[\\]{2}\?[\\]', '') -ieq $service.config) "Daemon $side has the wrong config."
    if ($relay) {
        $service.relay = "127.0.0.1:$(Port)"
        $service.control = "127.0.0.1:$(Port)"
        $null = Run-Process $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),
            '--listen',$service.relay.Split(':')[1],'--upstream',$service.address,
            '--control',$service.control.Split(':')[1],'--semantic-trace') -pipe
        $null = Await { Invoke-RestMethod "http://$($service.control)/stats" -NoProxy -TimeoutSec 2 } 'Peer relay not ready.'
    }
    $service
}
function Login-Count($ssh) {
    Assert-Container $ssh
    [int](Docker @('exec',$ssh.name,'bash','/tmp/a2s-sftp-login-count'))
}
function Find($root, [string]$property, [string]$value) {
    if (!$root) { return }
    $id = if ($property -eq 'id') { [Windows.Automation.AutomationElement]::AutomationIdProperty } else { [Windows.Automation.AutomationElement]::NameProperty }
    $root.FindFirst([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.PropertyCondition]::new($id,$value))
}
function Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty,$app.Id))
}
function Control([string]$id) { Find $window 'id' "RegisteredFiles$id" }
function Invoke-Control($element) { $element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click([string]$id) {
    Invoke-Control (Await { $control = Control $id; if ($control -and $control.Current.IsEnabled) { $control } } "Control $id unavailable.")
}
function Read-Label([string]$id) { (Control $id).Current.Name }
function Set-Path([string]$side, [string]$value) {
    (Control "${side}Path").GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($value)
    Click "${side}Go"
    $null = Await { (Control "${side}Go").Current.IsEnabled -and (Read-Label 'Status') -like '*已读取*' } "$side did not browse $value."
}
. "$PSScriptRoot/registered-selection.ps1"
function Select-Combo([string]$id, [string]$prefix) {
    $combo = Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Picker $id unavailable."
    $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    try {
        $selected = Await {
            foreach ($scope in @($combo) + @(Windows)) {
                foreach ($row in $scope.FindAll([Windows.Automation.TreeScope]::Descendants,
                    [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty,$true))) {
                    if ($row.Current.Name -like "$prefix*") { return $row }
                }
            }
        } "Cannot select $prefix in $id."
        Select-RegisteredRow $combo $selected $expand $prefix -Prefix
    } catch { throw }
}
function Select-Files([string]$side, [string[]]$prefixes) {
    $list = Control "${side}Entries"
    $index = 0
    foreach ($prefix in $prefixes) {
        $row = Await {
            $list.FindAll([Windows.Automation.TreeScope]::Descendants,
                [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,[Windows.Automation.ControlType]::ListItem)) |
                Where-Object { $_.Current.Name -like "$prefix*" } | Select-Object -First 1
        } "Cannot select $side file $prefix."
        $pattern = $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern)
        if ($index++ -eq 0) { $pattern.Select() } else { $pattern.AddToSelection() }
    }
}
function Open-Files {
    Invoke-Control (Await { Find $main 'id' 'TopMenuTools' } 'Main navigation is unavailable.')
    Expand-ReviewRegisteredMenu $main
    Invoke-Control (Await { Windows | ForEach-Object { Find $_ 'id' 'MenuRegisteredFiles' } | Select-Object -First 1 } 'Registered files menu unavailable.')
    $script:window = Await { Windows | Where-Object { Find $_ 'id' 'RegisteredFilesService' } | Select-Object -First 1 } 'Registered files did not open.'
}
function Confirm([string]$caption) {
    $button = Await { Find $window 'name' $caption } "Confirmation button missing: $caption."
    Invoke-Control $button
}

try {
    $null = Docker @('image','inspect','--format','{{.Id}}',$image)
    $left = Start-SSH 'a'
    $right = Start-SSH 'b'
    $broker = Start-ServiceFixture 'broker' $left
    $peer = Start-ServiceFixture 'peer' $right -relay
    Check ($broker.health.instance_id -cne $peer.health.instance_id) 'Expected two live daemon instances.'
    $registration = @"
[[remotes]]
alias = "b16-peer"
url = "http://$($peer.relay)"
token = "$($peer.token)"

[[remotes]]
alias = "b16-limited"
url = "http://$($peer.relay)"
token = "$($peer.token)"
[remotes.scope]
allowed_hosts = ["$hostAlias"]
"@
    $registration | Set-Content -LiteralPath (Join-Path $broker.config 'remotes.toml') -Encoding utf8NoBOM
    $inputFolder = [IO.Directory]::CreateDirectory((Join-Path $temp 'input')).FullName
    $outputFolder = [IO.Directory]::CreateDirectory((Join-Path $temp 'download')).FullName
    $harness = Join-Path $temp 'harness'
    & $dotnet build (Join-Path $PSScriptRoot 'registered-files-live/RegisteredFilesLive.csproj') -c Release -o $harness --nologo -v:minimal
    Check ($LASTEXITCODE -eq 0) 'Registered files client harness failed to build.'
    Copy-Item -LiteralPath (Join-Path $packageRoot 'tools') -Destination $harness -Recurse
    $localLogins = Login-Count $left
    $live = Run-Process $dotnet @((Join-Path $harness 'RegisteredFilesLive.dll'), (Join-Path $packageRoot 'tools'),
        $inputFolder,$outputFolder,$right.folder,"http://$($peer.control)/", "$($right.port)") $broker -pipe
    $liveOut = $live.StandardOutput.ReadToEndAsync()
    $liveErr = $live.StandardError.ReadToEndAsync()
    Check ($live.WaitForExit(320000)) 'Registered files client timed out.'
    $liveText = $liveOut.GetAwaiter().GetResult() + $liveErr.GetAwaiter().GetResult()
    $liveText | Set-Content -LiteralPath (Join-Path $evidence 'windows-client.txt') -Encoding utf8NoBOM
    Write-Host $liveText
    Check ($live.ExitCode -eq 0) 'Registered files client contract failed.'
    Check ((Login-Count $left) -eq $localLogins -and (Login-Count $right) -gt 0) 'Same-named local SSH host unexpectedly received a login.'
    Pass 'Peer-only login count, bidirectional hashes, directory preview, concurrency, resume, ordered receipts, and lost reply recovery.'

    if (!$FixtureOnly) {
        $uiInput = [IO.Directory]::CreateDirectory((Join-Path $temp 'ui-input')).FullName
        $uiOutput = [IO.Directory]::CreateDirectory((Join-Path $temp 'ui-output')).FullName
        $names = 1..3 | ForEach-Object { "ui-b16-$_.bin" }
        foreach ($name in $names) { [IO.File]::WriteAllBytes((Join-Path $uiInput $name), [Security.Cryptography.RandomNumberGenerator]::GetBytes(1048900)) }
        $app = Run-Process $appPath @() $broker
        $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'Packaged WinUI did not open.'
        $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        $null = Await {
            (Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue) -match 'event stream client connected'
        } 'The Windows client has not connected to the isolated local broker.'
        Open-Files
        $peerLogins = Login-Count $right
        Select-Combo Service 'b16-limited'
        $null = Await { (Read-Label Status) -like '*缺少文件权限*' } 'Scoped registration did not surface refusal.'
        Select-Combo Service 'b16-peer'
        $null = Await { (Read-Label Status) -like '*请选择 SSH 主机*' } 'Peer inventory did not load.'
        Select-Combo Host $hostAlias
        Check ((Login-Count $right) -eq $peerLogins) 'Selection opened SSH before explicit connect.'
        Click 'Connect'
        $null = Await { (Read-Label Status) -like '*已连接文件主机*' } 'WinUI did not attach to registered SSH.'
        Set-Path Local $uiInput
        Set-Path Remote $right.folder
        (Control Parallel).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
        Select-Files Local $names
        Click Upload
        Confirm '加入后台队列'
        $null = Await { (Read-Label QueueStatus) -like '*峰值 3*' } 'WinUI did not start three file workers.'
        Click Close
        Open-Files
        $null = Await { (Read-Label QueueStatus) -like '*文件 3/3*' } 'Reopened WinUI did not show completed queue.' 120
        Pass 'WinUI upload, three-file parallel queue, close and reopen.'
        # A non-empty list must have a complete visible row after the toolbar wraps.
        $transform = $window.GetCurrentPattern([Windows.Automation.TransformPattern]::Pattern)
        $originalSize = $window.Current.BoundingRectangle
        $scale = [Review.RegisteredFilesDpi]::GetDpiForWindow($window.Current.NativeWindowHandle) / 96.0
        Check ($scale -gt 0) 'Could not determine window scale.'
        $transform.Resize([Math]::Round(780 * $scale), [Math]::Round(570 * $scale))
        $null = Await {
            $bounds = $window.Current.BoundingRectangle
            $queue = Control QueueRows
            if (!$queue -or [Math]::Abs($bounds.Width / $scale - 780) -gt 2 -or
                [Math]::Abs($bounds.Height / $scale - 570) -gt 2) { return $false }
            $visible = $queue.FindAll([Windows.Automation.TreeScope]::Descendants,
                [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,
                    [Windows.Automation.ControlType]::ListItem)) |
                Where-Object { !$_.Current.IsOffscreen -and $_.Current.BoundingRectangle.Height -ge 24 * $scale -and
                    $queue.Current.BoundingRectangle.Contains($_.Current.BoundingRectangle) }
            $queue.Current.BoundingRectangle.Height -ge 42 * $scale -and @($visible).Count -gt 0
        } 'Non-empty queue has no readable row at 780 x 570.'
        Pass "Queue viewport at 780 x 570: $((Control QueueRows).Current.BoundingRectangle.Height) px at scale $scale"
        $transform.Resize($originalSize.Width, $originalSize.Height)

        Select-Combo Service 'b16-peer'
        $null = Await { (Read-Label Status) -like '*请选择 SSH 主机*' } 'Peer inventory did not reload.'
        Select-Combo Host $hostAlias
        Click Connect
        $null = Await { (Read-Label Status) -like '*已连接文件主机*' } 'WinUI reconnect failed.'
        Set-Path Local $uiOutput
        Set-Path Remote $right.folder
        Select-Files Remote $names
        Click Download
        Confirm '加入后台队列'
        $null = Await { $present = @($names | Where-Object { Test-Path -LiteralPath (Join-Path $uiOutput $_) }); $present.Count -eq 3 } 'WinUI downloads did not publish.' 120
        foreach ($name in $names) {
            $srcHash = (Get-FileHash -LiteralPath (Join-Path $uiInput $name)).Hash
            $dstHash = (Get-FileHash -LiteralPath (Join-Path $uiOutput $name)).Hash
            $remoteHash = (Docker @('exec',$right.name,'sha256sum',"$($right.folder)/$name")).Split(' ')[0]
            Check ($srcHash -ieq $dstHash -and $remoteHash -ieq $srcHash) "WinUI hash differs for $name."
        }
        $null = Await { (Read-Label QueueStatus) -like '*文件 3/3*' } 'Download completion was not reported.'
        Click Batch
        if ($B19Operations) { Select-Combo BatchItem0 '校验 SHA-256' }
        Confirm '执行所选操作'
        Click QueueMore
        Click BatchReport
        $null = Await { Find $window 'name' '查询原批次' } 'Batch receipt lookup was unavailable.'
        if ($B19Operations) {
            $receiptText = Read-Label BatchReceiptText
            Check ($receiptText -match '成功 3.+失败 0' -and $receiptText -match '"sha256"\s*:\s*"[a-f0-9]{64}"') `
                'WinUI did not return the expected mixed batch receipt.'
            Pass 'WinUI selected a per-file checksum and received an ordered mixed batch result.'
        }
        Confirm '查询原批次'
        Check ((Login-Count $left) -eq $localLogins) 'WinUI contacted the same-named local SSH host.'
        Pass 'WinUI download and byte hashes on both Windows and SSH, ordered stat submission and receipt lookup.'
    }

    $trace = (Invoke-RestMethod "http://$($peer.control)/stats" -NoProxy -TimeoutSec 3).requests
    $pages = @($trace | Where-Object { $_.path -like '*/client-stream' })
    $dropped = @($pages | Where-Object { $_.mode -eq 'drop' })
    Check ($pages.Count -gt 10 -and $dropped.Count -eq 1) 'Missing page transfer or repeated lost write.'
    Check (@($pages | Where-Object { $_.sha256 -eq $dropped[0].sha256 }).Count -eq 1) 'The lost publication request body was replayed.'
    Pass 'Relay saw exactly one submission of the lost publication request body.'
    $trace | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $evidence 'peer-wire.json') -Encoding utf8NoBOM
} catch {
    $failure = $_
    throw
} finally {
    @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks
        failure = if ($failure) { $failure.Exception.Message } else { $null } } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $evidence 'summary.json') -Encoding utf8NoBOM
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    foreach ($service in $services) {
        if ($service.started) { try { Fixture-Cli $service @('daemon','stop') -lifecycle } catch { Write-Warning 'Fixture daemon stop failed.' } }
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
    if ((Split-Path -Leaf $resolved) -like 'a2s-b16-files-*' -and
        (Split-Path -Parent $resolved).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Write-Host "Evidence at $evidence"
}
