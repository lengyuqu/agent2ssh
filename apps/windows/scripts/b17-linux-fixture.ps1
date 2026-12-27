#requires -Version 7.3
# Set AGENT2SSH_TEST_WSL_DAEMON to an absolute Linux path to a matching daemon
# built with --no-default-features --features daemon. The peer lives only in a
# temporary HOME under WSL. Never use a normal profile for sync/export testing.
function Receive-LinuxFixtureLine($reader) {
    $next = $reader.ReadLineAsync()
    if (!$next.Wait(30000)) { throw 'Timed out waiting for the disposable Linux peer.' }
    $line = $next.GetAwaiter().GetResult()
    if (!$line) { throw 'Linux peer stopped before answering.' }
    $line | ConvertFrom-Json
}
function Start-LinuxFixture([int]$Port) {
    $exe = $env:AGENT2SSH_TEST_WSL_DAEMON
    if (!$exe -or !$exe.StartsWith('/') -or $Port -lt 1024 -or $Port -gt 65535) {
        throw 'Supply a Linux AGENT2SSH_TEST_WSL_DAEMON and an unprivileged test port.'
    }
    $distro = if ($env:AGENT2SSH_TEST_WSL_DISTRO) { $env:AGENT2SSH_TEST_WSL_DISTRO } else { 'Ubuntu' }
    $scriptFile = Join-Path $PSScriptRoot 'isolated-linux-peer.py'
    $linuxFile = (wsl.exe -d $distro --exec /usr/bin/wslpath -u $scriptFile).Trim()
    if ($LASTEXITCODE -or !$linuxFile) { throw 'Cannot resolve Linux fixture path.' }
    $start = [Diagnostics.ProcessStartInfo]::new('wsl.exe')
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $true
    $start.StandardInputEncoding = $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($arg in '-d',$distro,'--exec','/usr/bin/python3','-u',$linuxFile,$exe,[string]$Port) {
        $start.ArgumentList.Add($arg)
    }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $token = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
        $process.StandardInput.WriteLine($token)
        $report = Receive-LinuxFixtureLine $process.StandardOutput
        if (!$report.ready -or !$report.home.StartsWith('/tmp/a2s-isolated-')) { throw 'Unexpected Linux HOME.' }
        $address = "127.0.0.1:$Port"
        $peerHealth = Invoke-RestMethod "http://$address/health" -NoProxy -TimeoutSec 8
        if ($peerHealth.instance_id -cne $report.instance -or $peerHealth.config_dir -cne "$($report.home)/test-config") {
            throw 'WSL forwarding did not reach the disposable peer.'
        }
        return @{ process=$process; token=$token; address=$address; home=$report.home; instance=$report.instance; health=$peerHealth }
    } catch {
        Stop-LinuxFixture @{process=$process}
        throw
    }
}
function Read-LinuxFixture($Peer, [switch]$Change) {
    $command = if ($Change) { 'change' } else { 'state' }
    $Peer.process.StandardInput.WriteLine($command)
    Receive-LinuxFixtureLine $Peer.process.StandardOutput
}
function Stop-LinuxFixture($Peer) {
    if (!$Peer -or !$Peer.process) { return }
    $child = $Peer.process
    try {
        if (!$child.HasExited) {
            $child.StandardInput.WriteLine('stop')
            $child.StandardInput.Close()
            if (!$child.WaitForExit(15000)) { throw 'The disposable peer did not shut down.' }
        }
    } finally { $child.Dispose() }
}
