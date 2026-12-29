#requires -Version 7.3
# Test the staged files before making any installer or archive. Only the
# child launched here receives the temporary profile and loopback address.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package)
$ErrorActionPreference = 'Stop'
$tools = (Resolve-Path -LiteralPath (Join-Path $Package 'tools')).Path
$binary = Join-Path $tools 'agent2ssh-daemon.exe'
$dll = Join-Path $tools 'conpty.dll'
$console = Join-Path $tools 'OpenConsole.exe'
$manifest = Get-Content -LiteralPath "$Package/versions.json" -Raw | ConvertFrom-Json
$lock = Get-Content -LiteralPath "$PSScriptRoot/../App/packages.lock.json" -Raw | ConvertFrom-Json
$version = $lock.dependencies.'net10.0-windows10.0.26100'.'Microsoft.Windows.Console.ConPTY'.resolved
if (!$version -or $manifest.conpty -ne $version -or
    (Get-FileHash -LiteralPath $dll).Hash -ne $manifest.conptyDllSha256 -or
    (Get-FileHash -LiteralPath $console).Hash -ne $manifest.openConsoleSha256) {
    throw 'Expected the locked conpty.dll and OpenConsole.exe pair in tools'
}
$dir = [IO.Directory]::CreateTempSubdirectory('a2s-conpty-check-').FullName
$tcp = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$tcp.Start()
try { $addr = "127.0.0.1:$($tcp.LocalEndpoint.Port)" } finally { $tcp.Stop() }
$start = [Diagnostics.ProcessStartInfo]::new($binary)
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
$start.WorkingDirectory = $dir
foreach ($key in 'HOME','USERPROFILE','AGENT2SSH_CONFIG_DIR','AGENT2SSH_LAYOUT_DIR') {
    $start.Environment[$key] = $dir
}
$start.Environment['AGENT2SSH_DAEMON_ADDR'] = $addr
$proof = [guid]::NewGuid().ToString('N')
$start.Environment['A2S_PACKAGE_TEST'] = $proof
$socket = [Net.WebSockets.ClientWebSocket]::new()
$child = [Diagnostics.Process]::Start($start)
$budget = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(30))
$auth = $null
try {
    $health = $null
    while (!$health -and !$child.HasExited) {
        $budget.Token.ThrowIfCancellationRequested()
        try { $health = Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 2 }
        catch { Start-Sleep -Milliseconds 120 }
    }
    if (!$health.ok -or $child.HasExited -or $child.Path -ne $binary -or $health.pid -ne $child.Id -or
        $health.config_dir.Replace('\\?\','') -ne $dir -or !$health.instance_id) {
        throw 'Packaged daemon identity did not match this check'
    }
    $auth = 'Bearer ' + (Get-Content -Raw -LiteralPath "$dir/daemon.token").Trim()
    if ($health.capabilities -notcontains 'terminal.local' -or
        $health.capabilities -notcontains 'terminal.local.environments') {
        throw "Packaged daemon cannot use ConPTY. $($health.local_terminal_problem)"
    }
    $socket.Options.Proxy = $null
    $socket.Options.SetRequestHeader('Authorization',$auth)
    $socket.Options.SetRequestHeader('X-Agent2SSH-Workflow-Instance',$health.instance_id)
    $socket.ConnectAsync("ws://$addr/local-terminal?host=local%3Acmd",$budget.Token).GetAwaiter().GetResult() | Out-Null
    $buf = [ArraySegment[byte]]::new([byte[]]::new(8192))
    $data = [IO.MemoryStream]::new()
    do {
        $read = $socket.ReceiveAsync($buf,$budget.Token).GetAwaiter().GetResult()
        if ($read.MessageType -ne 'Text') { throw 'Expected local terminal ready frame' }
        $data.Write($buf.Array,0,$read.Count)
    } until ($read.EndOfMessage)
    $event = [Text.Encoding]::UTF8.GetString($data.ToArray()) | ConvertFrom-Json
    if ($event.type -ne 'connected' -or $event.target_kind -ne 'local' -or $event.host -cne 'local:cmd' -or
        $event.shell -ne 'cmd.exe' -or !$event.terminal_id) { throw "ConPTY startup failed. $($event.error)" }
    $child.Refresh()
    if ($child.Modules.FileName -notcontains $dll) { throw 'Daemon did not load the staged ConPTY library' }
    $consoleHost = Get-CimInstance Win32_Process -Filter "ParentProcessId=$($child.Id) AND Name='OpenConsole.exe'"
    if ($consoleHost.ExecutablePath -notcontains $console) { throw 'Daemon did not start the staged OpenConsole.exe' }
    $line = 'echo %A2S_PACKAGE_TEST%>"%AGENT2SSH_CONFIG_DIR%\proof.txt"' + [char]13
    $payload = [ArraySegment[byte]]::new([Text.Encoding]::UTF8.GetBytes($line))
    $socket.SendAsync($payload,'Binary',$true,$budget.Token).GetAwaiter().GetResult() | Out-Null
    while (!(Test-Path -LiteralPath "$dir/proof.txt") -or
        [IO.File]::ReadAllText("$dir/proof.txt").Trim() -cne $proof) {
        $budget.Token.ThrowIfCancellationRequested()
        Start-Sleep -Milliseconds 80
    }
    Write-Host "PASS packaged ConPTY $version · $dll · pid=$($child.Id) instance=$($health.instance_id) · local:cmd"
} finally {
    $socket.Dispose()
    $budget.Dispose()
    if (!$child.HasExited -and $auth) {
        try {
            Invoke-RestMethod "http://$addr/shutdown" -NoProxy -TimeoutSec 5 -Method Post -Headers @{Authorization=$auth} -ContentType 'application/json' -Body (@{expect_pid=$child.Id} | ConvertTo-Json) | Out-Null
        } catch { Write-Warning 'Isolated daemon did not confirm shutdown' }
    }
    if (!$child.WaitForExit(6000)) { $child.Kill($true); $child.WaitForExit() }
    $child.Dispose()
    if ([IO.Path]::GetDirectoryName($dir) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($dir) -like 'a2s-conpty-check-*') { [IO.Directory]::Delete($dir,$true) }
}
