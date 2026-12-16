#requires -Version 7.3
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [switch]$Window, [switch]$ViewOnly)

$ErrorActionPreference = 'Stop'
$pkg = (Resolve-Path -LiteralPath $Package).Path
$root = (Resolve-Path "$PSScriptRoot/..").Path
$test=[IO.Directory]::CreateTempSubdirectory('Agent2SSH-W3-').FullName
function Get-LoopbackPort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
$sshPort = Get-LoopbackPort
do { $port = Get-LoopbackPort } while ($port -eq $sshPort)
$addr = "127.0.0.1:$port"
$cli = Join-Path $pkg 'tools/agent2ssh.exe'
function Invoke-FixtureProcess([string]$Program, [string[]]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new($Program)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $root
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $test
    $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $addr
    foreach ($arg in $Arguments) { $start.ArgumentList.Add($arg) }
    $child = [Diagnostics.Process]::Start($start)
    try { $child.WaitForExit(); return $child.ExitCode } finally { $child.Dispose() }
}
$linuxPath = wsl.exe -d Ubuntu --exec wslpath -a ($test.Replace('\','/'))
$info = [Diagnostics.ProcessStartInfo]::new('wsl.exe')
$info.WorkingDirectory = $root
$info.UseShellExecute = $false
$info.CreateNoWindow = $true
$info.RedirectStandardInput = $true
$info.RedirectStandardOutput = $true
foreach($arg in '-d','Ubuntu','--exec','bash','./scripts/fixture-sshd.sh',"$sshPort","$linuxPath/client") { $info.ArgumentList.Add($arg) }
$server = [Diagnostics.Process]::Start($info)
try {
    $greeting=$server.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(15)).GetAwaiter().GetResult()
    if ($greeting -notmatch '^READY (.+)$') { throw "OpenSSH did not start ($greeting)" }
    $userName = $Matches[1]
    $hosts = foreach ($name in 'w3-one','w3-two') {
        @{name=$name;host='127.0.0.1';port=$sshPort;user=$userName;key_path="$test\client";tags=@("demo")}
    }
    @{schema_version=1;hosts=$hosts} | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8 "$test/hosts.json"
    @'
[[policies]]
name = "W3 synthetic"
hosts = ["w3-one","w3-two"]
command_pattern = "*W3CHECK*"
requires_approval = true
ttl_secs = 5
'@ | Set-Content "$test/approval_policies.toml"
    Start-Sleep -Milliseconds 450
    if ($Window) {
        $result = Invoke-FixtureProcess 'pwsh' @('-NoProfile','-File',"$PSScriptRoot/test-view.ps1",'-Package',$pkg,'-RemoteFixture')
        if ($result -eq 0 -and !(Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 3).ok) {
            throw 'Shared daemon stopped when the window closed'
        }
    } else {
        & "$PSScriptRoot/prepare-ghostty.ps1"
        $suite = if ($ViewOnly) { '--pty-view' } else { '--pty' }
        $result = Invoke-FixtureProcess 'dotnet' @('run','--project','Tests/VtTests.csproj','-c','Release','--',$suite,"$pkg/tools")
    }
} finally {
    if (Test-Path -LiteralPath "$test/daemon.pid") {
        $stopped = Invoke-FixtureProcess $cli @('daemon','stop')
        if ($stopped -ne 0) { Write-Warning 'Fixture daemon did not stop cleanly' }
    }
    $server.StandardInput.Close()
    if (!$server.WaitForExit(5000)) { $server.Kill() }
    $server.Dispose()
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ([IO.Path]::GetDirectoryName($test) -eq $temp -and [IO.Path]::GetFileName($test) -like 'Agent2SSH-W3-*') {
        [IO.File]::Delete((Join-Path $test 'client'))
        if (!(Test-Path -LiteralPath "$test/daemon.pid")) { [IO.Directory]::Delete($test, $true) }
    }
}
if ($result -eq 2) { Write-Warning 'Approval/audit differs from the shell command. W3 remains blocked.' }
exit $result
