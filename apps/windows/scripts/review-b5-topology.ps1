#requires -Version 7.3
<#
Run on the interactive Windows desktop with pwsh -STA -File review-b5-topology.ps1
-Package <unpacked Release directory> -OutputDirectory <evidence directory>.
Requires the existing agent2ssh-windows-sshd:local image and Docker.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TopologyReviewWindow {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr window, int x, int y, int width, int height, bool repaint);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr window);
}
'@

$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$image = 'agent2ssh-windows-sshd:local'
$run = [Guid]::NewGuid().ToString('N').Substring(0, 10)
$network = "a2s-b5-topology-$run"
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "topology-review-$run" }
$output = [IO.Path]::GetFullPath($OutputDirectory)
[void][IO.Directory]::CreateDirectory($output)
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-topology-review-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$checks = [Collections.Generic.List[string]]::new()
$fixtures = [Collections.Generic.List[object]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$daemonStarted = $networkStarted = $false
$app = $main = $topology = $failure = $null

function Check($condition, [string]$message) {
    if (!$condition) { throw $message }
}
function Pass([string]$message) {
    $checks.Add($message)
    Write-Host "PASS $message"
}
function Wait-Until([scriptblock]$condition, [string]$message, [int]$seconds = 18) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } }
        catch [System.Windows.Automation.ElementNotAvailableException], [System.Net.Http.HttpRequestException],
            [System.Net.WebException], [Microsoft.PowerShell.Commands.HttpResponseException] {}
        Start-Sleep -Milliseconds 130
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Get-Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($port))
    return $port
}
function Write-Json([string]$name, $value) {
    ConvertTo-Json -InputObject $value -Depth 16 |
        Set-Content -LiteralPath (Join-Path $output $name) -Encoding utf8
}
function Start-Isolated([string]$file, [string[]]$arguments, [switch]$redirect, [switch]$fixture) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = if ($file -eq $exe) { $packageRoot } elseif ($file -eq $cli) { Split-Path -Parent $cli } else { $temp }
    $start.CreateNoWindow = $redirect.IsPresent
    $start.RedirectStandardInput = $redirect.IsPresent
    $start.RedirectStandardOutput = $redirect.IsPresent
    $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if (!$fixture) {
        $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $daemonAddress
        $start.Environment['HOME'] = $temp
        $start.Environment['USERPROFILE'] = $temp
    }
    [Diagnostics.Process]::Start($start)
}
function Invoke-Cli([string[]]$arguments) {
    $process = Start-Isolated $cli $arguments -redirect
    try {
        $process.StandardInput.Close()
        Check ($process.WaitForExit(30000)) "CLI timed out [$arguments]"
        if ($process.ExitCode -ne 0) { throw "CLI [$arguments] exited $($process.ExitCode): $($process.StandardError.ReadToEnd())" }
    } finally {
        if (!$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
function Api([string]$route, [string]$method = 'GET', $body = $null) {
    $request = @{ Uri = "$daemonUrl$route"; Headers = @{ Authorization = "Bearer $token" }
        Method = $method; NoProxy = $true; TimeoutSec = 15 }
    if ($null -ne $body) {
        $request.ContentType = 'application/json'
        $request.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $body -Depth 14 -Compress))
    }
    foreach ($item in (Invoke-RestMethod @request)) { $item }
}
function Start-Daemon {
    $script:daemonStarted = $true
    Invoke-Cli @('daemon', 'start')
    Wait-Until { (Invoke-RestMethod "$daemonUrl/health" -NoProxy -TimeoutSec 2).ok } 'Isolated daemon did not become healthy'
    $script:token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
}

$sshd = @'
set -euo pipefail
umask 077
# Keep the authorized key below the fixture account's own home. OpenSSH
# checks the parent directories and rejects the world-writable /tmp.
folder=/home/fixture/topology-sshd
mkdir "$folder"
cd "$folder"
ssh-keygen -q -t ed25519 -N '' -f host
ssh-keygen -q -t ed25519 -N '' -f client
touch sshd.log
/usr/sbin/sshd -D -f /dev/null -E "$folder/sshd.log" -h "$folder/host" -p "$1" \
    -o ListenAddress=0.0.0.0 -o "PidFile=$folder/pid" -o "AuthorizedKeysFile=$folder/client.pub" \
    -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o "AllowUsers=$(id -un)" \
    -o AllowTcpForwarding=local -o PermitTTY=yes -o LogLevel=VERBOSE &
pid=$!
for ((i=0; i<80; i++)); do
    kill -0 "$pid"
    if [[ -s "$folder/pid" ]]; then
        echo "READY $(id -un)"
        wait "$pid"
        exit
    fi
    sleep .05
done
exit 1
'@

$httpRelay = @'
import selectors
import socket
import socketserver
import sys
from pathlib import Path

port, target = map(int, sys.argv[1:])

class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(12)
        line = self.rfile.readline(1024).split()
        while self.rfile.readline(1024) not in (b"\r\n", b""):
            pass
        if len(line) != 3 or line[0] != b"CONNECT" or line[1] != f"127.0.0.1:{target}".encode():
            self.request.sendall(b"HTTP/1.1 403 Forbidden\r\n\r\n")
            return
        with socket.create_connection(("127.0.0.1", target), timeout=6) as upstream:
            with open("/tmp/topology-proxy-requests", "a", encoding="ascii") as evidence:
                evidence.write("CONNECT\n")
            self.request.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
            with selectors.DefaultSelector() as watcher:
                watcher.register(self.request, selectors.EVENT_READ, upstream)
                watcher.register(upstream, selectors.EVENT_READ, self.request)
                while True:
                    for event, _ in watcher.select():
                        data = event.fileobj.recv(16384)
                        if not data:
                            return
                        event.data.sendall(data)

with socketserver.ThreadingTCPServer(("0.0.0.0", port), Handler) as server:
    Path("/tmp/topology-proxy-requests").touch()
    server.serve_forever()
'@

function Start-Fixture([string]$role, [int]$proxyPort = 0) {
    $port = Get-Port
    $name = "$network-$role"
    $key = Join-Path $config "$role.key"
    $arguments = @('run', '--rm', '-i', '--name', $name, '--network', $network, '-p', ('127.0.0.1:{0}:{0}' -f $port))
    if ($proxyPort) { $arguments += @('-p', ('127.0.0.1:{0}:{0}' -f $proxyPort)) }
    $arguments += @('--entrypoint', 'bash', $image, '-s', '--', "$port")
    $process = Start-Isolated $docker $arguments -redirect -fixture
    $fixture = [ordered]@{ Name = $name; Port = $port; Key = $key; Process = $process; User = ''; Ip = '' }
    $fixtures.Add($fixture)
    $process.StandardInput.Write(($sshd.Replace([string][char]13, '') + [char]10))
    $process.StandardInput.Close()
    $ready = $process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($ready -match '^READY (.+)$') "OpenSSH fixture $name did not start [$ready]"
    $fixture.User = $Matches[1]
    & $docker cp ('{0}:/home/fixture/topology-sshd/client' -f $name) $key
    Check ($LASTEXITCODE -eq 0) "Could not copy a fixture private key for $name"
    $fixture.Ip = (& $docker inspect --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $name | Out-String).Trim()
    Check ($LASTEXITCODE -eq 0 -and $fixture.Ip -match '^\d+(\.\d+){3}$') "No private fixture IP for $name"
    return $fixture
}
function Get-Logins($fixture) {
    $number = (& $docker exec $fixture.Name sh -c 'grep -c "Accepted publickey" /home/fixture/topology-sshd/sshd.log || true' | Out-String).Trim()
    Check ($LASTEXITCODE -eq 0 -and $number -match '^\d+$') "Invalid SSH login count for $($fixture.Name) [$number]"
    return [int]$number
}
function Get-ProxyHits {
    $number = (& $docker exec $target.Name sh -c 'wc -l < /tmp/topology-proxy-requests' | Out-String).Trim()
    Check ($LASTEXITCODE -eq 0 -and $number -match '^\d+$') "Invalid proxy request count [$number]"
    return [int]$number
}
function New-Profile([string]$alias, $sshdFixture, [string]$address = '127.0.0.1', [string]$jump = '', [string]$proxy = '') {
    $row = @{ name = $alias; host = $address; port = $sshdFixture.Port; user = $sshdFixture.User; key_path = $sshdFixture.Key }
    if ($jump) { $row.jump_host = $jump }
    if ($proxy) { $row.proxy_id = $proxy }
    return $row
}

function Get-Window([string]$title) {
    $ae = [System.Windows.Automation.AutomationElement]
    $byProcess = [System.Windows.Automation.PropertyCondition]::new($ae::ProcessIdProperty, $app.Id)
    $byTitle = [System.Windows.Automation.PropertyCondition]::new($ae::NameProperty, $title)
    $ae::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.AndCondition]::new($byProcess, $byTitle))
}
function Ui($window, [string]$id, [switch]$popup) {
    if (!$window) { return $null }
    $ae = [System.Windows.Automation.AutomationElement]
    $condition = [System.Windows.Automation.PropertyCondition]::new($ae::AutomationIdProperty, $id)
    $node = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
    if ($node -or !$popup) { return $node }
    $sameApp = [System.Windows.Automation.PropertyCondition]::new($ae::ProcessIdProperty, $app.Id)
    $ae::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.AndCondition]::new($condition, $sameApp))
}
function Name-Of($window, [string]$id) {
    $element = Ui $window $id
    if ($element) { return $element.Current.Name }
    return ''
}
function Invoke-Ui($window, [string]$id) {
    Wait-Until { ($node = Ui $window $id -popup) -and !$node.Current.IsOffscreen -and $node.Current.IsEnabled } "Unavailable control $id"
    $node = Ui $window $id -popup
    $pattern = $null
    if ($node.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) { $pattern.Invoke() }
    else { $node.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle() }
}
function Set-Value($window, [string]$id, [string]$value) {
    (Ui $window $id).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}
function Open-Topology {
    [void][TopologyReviewWindow]::SetForegroundWindow([IntPtr]$main.Current.NativeWindowHandle)
    if ((Ui $main HostsTab).Current.HelpText -ne '主机侧栏已展开') { Invoke-Ui $main HostsTab }
    Invoke-Ui $main HostActions
    Invoke-Ui $main HostTopology
    Wait-Until { $script:topology = Get-Window '连接拓扑 · Agent2SSH'; Ui $topology TopologyStatus } 'Topology window did not open'
}
function Select-Node([string]$kind, [string]$key, [string]$query = $key) {
    Set-Value $topology TopologySearch $query
    $id = 'TopologyRow-{0}:{1}' -f $kind, $key
    Wait-Until { Ui $topology $id } "Node $id did not render"
    (Ui $topology $id).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Until { (Name-Of $topology TopologyDetails).Contains("ID $key") } "Details were not selected for $id"
    return (Name-Of $topology TopologyDetails)
}
function Close-UiWindow($window) {
    $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
}
function Resize-Topology {
    $hwnd = [IntPtr]$topology.Current.NativeWindowHandle
    $scale = [TopologyReviewWindow]::GetDpiForWindow($hwnd) / 96.0
    $screen = [System.Windows.Forms.Screen]::FromHandle($hwnd).WorkingArea
    $width = [int](560 * $scale)
    $height = [Math]::Min($screen.Height, [int](560 * $scale))
    Check ($screen.Width -ge $width -and [TopologyReviewWindow]::MoveWindow($hwnd, $screen.X, $screen.Y, $width, $height, $true)) 'Could not resize topology'
}
function Transport-Receipt {
    @{ bastion = Get-Logins $bastion; target = Get-Logins $target; proxy = Get-ProxyHits
        sessions = @((Api '/sessions/usage').sessions); audit = @(Api '/audit?limit=200' | ForEach-Object id) }
}

$daemonAddress = "127.0.0.1:$(Get-Port)"
$daemonUrl = "http://$daemonAddress"
try {
    foreach ($file in $exe, $cli) { Check (Test-Path -LiteralPath $file -PathType Leaf) "Missing package file $file" }
    & $docker image inspect $image *> $null
    Check ($LASTEXITCODE -eq 0) "Required fixture image $image is unavailable"
    & $docker network create $network *> $null
    Check ($LASTEXITCODE -eq 0) 'Could not create the isolated Docker network'
    $networkStarted = $true
    $proxyPort = Get-Port
    $bastion = Start-Fixture bastion
    $target = Start-Fixture target $proxyPort
    & $docker exec -d $target.Name python3 -c $httpRelay "$proxyPort" "$($target.Port)"
    Check ($LASTEXITCODE -eq 0) 'Could not start the fixture-only HTTP relay'
    Wait-Until {
        & $docker exec $target.Name test -f /tmp/topology-proxy-requests *> $null
        $LASTEXITCODE -eq 0
    } 'HTTP CONNECT relay did not become ready'

    $hostRows = @(
        (New-Profile bastion $bastion)
        (New-Profile 'target-through-jump' $target $target.Ip bastion)
        (New-Profile 'target-through-proxy' $target -proxy 'relay-a')
        (New-Profile '显式目标' $target)
        (New-Profile '不连目标' $target)
        (New-Profile 'cycle-a' $target -jump 'cycle-b')
        (New-Profile 'cycle-b' $target -jump 'cycle-a')
        (New-Profile 'self-loop' $target -jump 'self-loop')
        (New-Profile 'broken-reference' $target -jump 'absent-bastion')
    )
    @{ schema_version = 1; hosts = $hostRows; proxies = @(
            @{ id = 'relay-a'; name = '共享标签'; protocol = 'http'; host = '127.0.0.1'; port = $proxyPort }
            @{ id = 'relay-unused'; name = '共享标签'; protocol = 'http'; host = '127.0.0.1'; port = $proxyPort }
        ) } | ConvertTo-Json -Depth 12 |
        Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    Start-Daemon
    Check (@(Api '/hosts').Count -eq $hostRows.Count) 'Fixture host inventory is incomplete'
    $null = Api '/connections/target-through-jump/connect' POST
    $null = Api '/connections/target-through-proxy/connect' POST
    $bindPort = Get-Port
    $forward = Api '/forwards?via=bastion' POST @{
        id = [Guid]::NewGuid(); host = 'target-through-jump'; direction = 'local'; bind_port = $bindPort
        target_host = '127.0.0.1'; target_port = $target.Port
    }
    Wait-Until {
        @(Api '/forwards/stats' | Where-Object { $_.id -eq $forward.id -and $_.listening -and $_.effective_port -eq $bindPort }).Count -eq 1
    } 'Fixture forward did not listen' 25
    $bannerClient = [Net.Sockets.TcpClient]::new()
    try {
        [void]$bannerClient.ConnectAsync('127.0.0.1', $bindPort).WaitAsync([TimeSpan]::FromSeconds(8)).GetAwaiter().GetResult()
        $bannerReader = [IO.StreamReader]::new($bannerClient.GetStream())
        $banner = $bannerReader.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(8)).GetAwaiter().GetResult()
        Check ($banner -like 'SSH-2.0-OpenSSH*') "Forward did not carry real OpenSSH bytes [$banner]"
    } finally { $bannerClient.Dispose() }
    $retained = @(Api '/connections')
    Check (@($retained | Where-Object { $_.host -like 'target-through-*' -and $_.connected -and $_.healthy }).Count -eq 2) 'Real jump and proxy fixture connections did not stay retained'
    $baseline = Transport-Receipt
    Check ($baseline.bastion -ge 1 -and $baseline.target -ge 2 -and $baseline.proxy -ge 1 -and $baseline.sessions.Count -eq 0) 'Fixture baseline lacks real transport evidence'
    Write-Json 'fixture-before.json' @{ baseline = $baseline; connections = $retained; forwards = @(Api '/forwards/stats'); banner = $banner }

    $app = Start-Isolated $exe @()
    Wait-Until {
        $app.Refresh()
        if ($app.HasExited) { throw "Candidate exited with code $($app.ExitCode)" }
        $app.MainWindowHandle -ne [IntPtr]::Zero
    } 'Candidate WinUI window did not open'
    $main = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Wait-Until { (Name-Of $main PreviewStatus) -like '*回读成功*' } 'Candidate did not initialize'
    Open-Topology
    $firstWindow = $topology.Current.NativeWindowHandle
    Open-Topology
    Check ($topology.Current.NativeWindowHandle -eq $firstWindow) 'Repeated opening did not reuse the singleton'
    Wait-Until { (Name-Of $topology TopologyStatus) -like '实时快照*' } 'No live topology snapshot'
    $details = [ordered]@{}
    $details.jump = Select-Node Host 'target-through-jump'
    $details.proxy = Select-Node Host 'target-through-proxy'
    # Runtime forwards get an ID from the daemon and have no saved display name.
    Check ($forward.via -ceq 'bastion') 'Forward did not retain the configured jump'
    $details.tunnel = Select-Node Tunnel $forward.id
    $details.orphan = Select-Node Proxy 'relay-unused' '共享标签'
    $details.cycle = Select-Node Host 'cycle-a'
    $details.self = Select-Node Host 'self-loop'
    $details.missing = Select-Node Host 'broken-reference'
    $details.disconnected = Select-Node Host '不连目标'
    Check ($details.jump.Contains('经跳板访问') -and $details.jump.Contains('显式保持 · 已连接') -and $details.jump.Contains('bastion')) 'Jump edge or retained state missing'
    Check ($details.proxy.Contains('经代理访问') -and $details.proxy.Contains('relay-a')) 'Proxy edge did not refer to the configured ID'
    Check ($details.tunnel.Contains('监听中') -and $details.tunnel.Contains("实际监听端口：$bindPort") -and
        $details.tunnel.Contains('隧道经跳板') -and $details.tunnel.Contains('转发到目标端点')) 'Forward details did not match live listener and edges'
    Check ($details.orphan.Contains('孤立节点') -and $details.orphan.Contains('状态未知') -and
        $details.cycle.Contains('跳板循环') -and $details.self.Contains('跳板指向自身') -and
        $details.missing.Contains('缺少跳板：absent-bastion') -and $details.disconnected.Contains('未连接')) 'Graph issues or distinct runtime labels are missing'
    Write-Json 'topology-details.json' $details
    Pass 'Singleton, stable identities, jump/proxy/forward edges, listening, retained, disconnected and unknown'

    Resize-Topology
    Invoke-Ui $topology TopologyReset
    Wait-Until { (Name-Of $topology TopologyZoomLevel) -match '100' } 'Reset did not restore native scale'
    Invoke-Ui $topology TopologyZoomIn
    Wait-Until { (Name-Of $topology TopologyZoomLevel) -match '125' } 'Zoom did not increase in narrow window'
    Invoke-Ui $topology TopologyFit
    Wait-Until { (Name-Of $topology TopologyZoomLevel) -notmatch '125' } 'Fit did not update the zoom'
    Invoke-Ui $topology TopologyRefresh
    Set-Value $main Search 'no-match-for-topology'
    $null = Select-Node Host '显式目标'
    Invoke-Ui $topology TopologyLocateHost
    Wait-Until {
        $selection = (Ui $main HostList).GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        $selection.Count -eq 1 -and $selection[0].Current.Name.StartsWith('显式目标  ', [StringComparison]::Ordinal)
    } 'Locate did not reveal and select the sidebar host outside the filter'
    $searchValue = (Ui $main Search).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
    Check ($searchValue -eq 'no-match-for-topology') 'Locate modified the existing host search'
    Invoke-Ui $topology TopologyPrefillExecution
    Wait-Until {
        $script:execution = Get-Window '执行 · Agent2SSH'
        $picker = Ui $execution SingleTarget
        if (!$picker) { return $false }
        $selection = $picker.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        $selection.Count -eq 1 -and $selection[0].Current.Name -ceq '显式目标'
    } 'Execution host was not prefilled'
    Close-UiWindow $execution
    $navigated = Transport-Receipt
    $auditEqual = [string]::Join(',', $baseline.audit) -eq [string]::Join(',', $navigated.audit)
    Check ($navigated.bastion -eq $baseline.bastion -and $navigated.target -eq $baseline.target -and
        $navigated.proxy -eq $baseline.proxy -and $navigated.sessions.Count -eq 0 -and $auditEqual) 'Read-only navigation caused a login, PTY, proxy hit or audit write'
    Write-Json 'read-only-navigation.json' @{ before = $baseline; after = $navigated }
    Pass 'Narrow zoom and fit, filtered host reveal and execution target prefill with zero additional logins or audit writes'

    $prior = @(Api '/hosts' | Where-Object name -CEQ '显式目标')[0]
    $changed = $prior | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    $changed.port = $bastion.Port
    $null = Api '/hosts' PUT @{ intent = 'update'; original_name = '显式目标'; expected = $prior; host = $changed }
    $oldButton = Ui $topology TopologyOpenTerminal
    if ($oldButton.Current.IsEnabled) { $oldButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
    Invoke-Ui $topology TopologyRefresh
    Wait-Until { !(Ui $topology TopologyOpenTerminal).Current.IsEnabled } 'Old selection survived the same-name route change'
    Check ((Get-Logins $bastion) -eq $baseline.bastion -and (Get-Logins $target) -eq $baseline.target) 'Old selection connected after a route change'
    $current = @(Api '/hosts' | Where-Object name -CEQ '显式目标')[0]
    $null = Api '/hosts' PUT @{ intent = 'update'; original_name = '显式目标'; expected = $current; host = $prior }
    Pass 'Stale host selection blocked after a same-name route change'

    Close-UiWindow $topology
    Wait-Until { !(Get-Window '连接拓扑 · Agent2SSH') } 'Topology did not close'
    Open-Topology
    Wait-Until { (Name-Of $topology TopologyStatus) -like '实时快照*' } 'Reopened topology did not load'
    $null = Select-Node Host '显式目标'
    Invoke-Ui $topology TopologyOpenTerminal
    Wait-Until {
        $sessions = @((Api '/sessions/usage').sessions)
        $sessions.Count -eq 1 -and $sessions[0].host -ceq '显式目标' -and !$sessions[0].pending
    } 'Explicit terminal did not open one ready PTY' 30
    $afterOpen = Transport-Receipt
    Check ($afterOpen.target -eq $baseline.target + 1 -and $afterOpen.bastion -eq $baseline.bastion -and
        $afterOpen.proxy -eq $baseline.proxy) 'Explicit terminal added an incorrect number of logins'
    Write-Json 'explicit-ssh.json' @{ before = $baseline; after = $afterOpen }
    Pass 'Closed/reopened topology and one explicit target SSH login with one matching PTY'

    $oldPid = (Api '/health').pid
    Invoke-Cli @('daemon', 'stop')
    $daemonStarted = $false
    Invoke-Ui $topology TopologyRefresh
    Wait-Until { (Name-Of $topology TopologyStatus) -like '离线快照*' -and !(Ui $topology TopologyOpenTerminal).Current.IsEnabled } 'Offline snapshot was not marked or remained actionable'
    $offline = Name-Of $topology TopologyStatus
    Start-Daemon
    Wait-Until {
        (Name-Of $topology TopologyStatus) -like '实时快照*' -and
        (Api '/health').pid -ne $oldPid -and !(Ui $topology TopologyOpenTerminal).Current.IsEnabled
    } 'Topology did not refresh without keeping the prior instance selection' 45
    Write-Json 'instance-replacement.json' @{ offline = $offline; oldPid = $oldPid; newPid = (Api '/health').pid
        replacement = Name-Of $topology TopologyStatus }
    Pass 'Offline snapshot and replacement instance without old host selection'
}
catch {
    $failure = "$($_.Exception.Message) $($_.ScriptStackTrace)"
    Write-Host "FAIL $failure"
    if ($_.ErrorDetails.Message) { Write-Host $_.ErrorDetails.Message }
    if ($topology -and !$app.HasExited) {
        try {
            Write-Host "Topology status $(Name-Of $topology TopologyStatus), action $(Name-Of $topology TopologyActionStatus)"
            Write-Host (Name-Of $topology TopologyDetails)
        } catch { Write-Host 'Topology window no longer available' }
    }
}
finally {
    if ($app -and !$app.HasExited) {
        $app.Kill()
        [void]$app.WaitForExit(5000)
    }
    if ($daemonStarted) {
        try { Invoke-Cli @('daemon', 'stop') } catch { Write-Host "Fixture daemon cleanup: $($_.Exception.Message)" }
    }
    foreach ($fixture in $fixtures) {
        & $docker rm -f $fixture.Name *> $null
        if (!$fixture.Process.WaitForExit(5000)) { $fixture.Process.Kill() }
        $fixture.Process.Dispose()
    }
    if ($networkStarted) { & $docker network rm $network *> $null }
    $absoluteTemp = [IO.Path]::GetFullPath($temp)
    $systemTemp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($absoluteTemp.StartsWith($systemTemp, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($absoluteTemp) -like 'a2s-topology-review-*') {
        Remove-Item -LiteralPath $absoluteTemp -Recurse -Force -ErrorAction SilentlyContinue
    }
    $versionsPath = Join-Path $packageRoot 'versions.json'
    $versions = if (Test-Path -LiteralPath $versionsPath) { Get-Content -Raw -LiteralPath $versionsPath | ConvertFrom-Json }
    Write-Json 'result.json' ([ordered]@{ package = $packageRoot; commit = $versions.baseCommit
        exe_sha256 = if (Test-Path -LiteralPath $exe) { (Get-FileHash -LiteralPath $exe).Hash }
        checks = $checks.ToArray(); failure = $failure })
}
if ($failure) { throw $failure }
