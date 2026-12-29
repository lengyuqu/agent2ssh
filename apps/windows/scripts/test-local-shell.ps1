#requires -Version 7.3
# Run in a separate pwsh process on an interactive desktop.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [switch]$SshRegression, [switch]$PeerTransfer, [switch]$Named)
$ErrorActionPreference = 'Stop'
$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools/agent2ssh.exe'
$root = Join-Path ([IO.Path]::GetTempPath()) 'agent2ssh-l1'
[void][IO.Directory]::CreateDirectory($root)
$lock = Join-Path $root 'ui.lock'
$owner = "L1-E-$PID-" + [guid]::NewGuid().ToString('N')
New-Item -ItemType Directory -Path $lock -ErrorAction Stop | Out-Null
try {
    Set-Content -LiteralPath "$lock/owner" -Value $owner
    $dir = [IO.Directory]::CreateTempSubdirectory('l1-win-').FullName
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $addr = "127.0.0.1:$($listener.LocalEndpoint.Port)" } finally { $listener.Stop() }
    $view = [Diagnostics.ProcessStartInfo]::new('pwsh')
    $view.UseShellExecute = $false
    foreach ($arg in '-NoProfile','-File',"$PSScriptRoot/test-view.ps1",'-Package',$pkg,'-LocalShellFixture') {
        $view.ArgumentList.Add($arg)
    }
    if ($Named) {
        $view.ArgumentList.Add('-NamedShellFixture')
        $cwd = (New-Item -ItemType Directory -Path "$dir/工作 目录").FullName
        @"
[[environment]]
id = 'alpha'
base = 'cmd'
cwd = '$cwd'
prelude = 'echo init >> count'
[environment.env]
A2S_SLOT = 'first'
[[environment]]
id = 'alpha'
base = 'pwsh'
[[environment]]
id = 'beta'
base = 'cmd'
cwd = '$cwd'
[environment.env]
A2S_SLOT = 'second'
[[environment]]
id = 'broken'
base = 'cmd'
cwd = '$cwd/missing'
"@ | Set-Content -Encoding utf8 -LiteralPath "$dir/environments.toml"
    }
    $view.Environment['AGENT2SSH_CONFIG_DIR'] = $dir
    $view.Environment['AGENT2SSH_DAEMON_ADDR'] = $addr
    $view.Environment['HOME'] = $view.Environment['USERPROFILE'] = $dir
    try {
        $child = [Diagnostics.Process]::Start($view)
        $child.WaitForExit()
        if ($child.ExitCode) { throw "Local Shell check failed ($dir)" }
    } finally {
        if (Test-Path "$dir/daemon.pid") {
            $stop = [Diagnostics.ProcessStartInfo]::new($cli)
            $stop.UseShellExecute = $false
            $stop.Arguments = 'daemon stop'
            foreach ($key in 'HOME','USERPROFILE','AGENT2SSH_CONFIG_DIR','AGENT2SSH_DAEMON_ADDR') {
                $stop.Environment[$key] = $view.Environment[$key]
            }
            $child = [Diagnostics.Process]::Start($stop)
            $child.WaitForExit()
            if ($child.ExitCode) { throw "Fixture daemon stop failed ($dir)" }
        }
    }
    if ($PeerTransfer) {
        pwsh -NoProfile -File "$PSScriptRoot/test-pty.ps1" -Package $pkg -Container -LocalPeer
        if ($LASTEXITCODE) { throw "Local shell to SSH transfer regression failed" }
    }
    if ($SshRegression) {
        $failed = @()
        foreach ($case in '-Splits','-BroadcastUi','-Recording') {
            Write-Host "Running $case"
            pwsh -NoProfile -File "$PSScriptRoot/test-pty.ps1" -Package $pkg -Container $case
            if ($LASTEXITCODE) { $failed += $case }
        }
        if ($failed) { throw "SSH failures $failed" }
    }
} finally {
    if ((Get-Content -LiteralPath "$lock/owner") -eq $owner) {
        Remove-Item -LiteralPath "$lock/owner"
        [IO.Directory]::Delete($lock)
    }
}
