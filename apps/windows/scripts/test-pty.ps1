#requires -Version 7.3
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [switch]$Window, [switch]$ViewOnly,
      [switch]$Review, [switch]$Container, [switch]$Lifecycle, [string]$TauriExecutable,
      [ValidateRange(1,20)][int]$LifecycleRounds=20, [switch]$Management, [string]$ManagementPython='python.exe',
      [switch]$Tabs, [switch]$LocalPeer, [switch]$SftpTabs, [switch]$Splits, [switch]$Workspace, [switch]$Switch,
      [switch]$P1, [switch]$Resume, [switch]$ResumeFault, [switch]$Large, [switch]$Broadcast, [switch]$BroadcastUi, [switch]$Session, [switch]$Recording, [switch]$Diagnostics, [switch]$Posture, [switch]$Playbook, [switch]$LocalEnv, [switch]$Agent, [switch]$Speed, [switch]$ApprovalPath, [switch]$ReviewFaultsOnly, [string]$SwitchOutput, [string]$P1Output)

$ErrorActionPreference = 'Stop'
$pkg = (Resolve-Path -LiteralPath $Package).Path
$root = (Resolve-Path "$PSScriptRoot/..").Path
if ($Management -and !$Container) { throw '-Management uses the isolated rotatable OpenSSH container' }
if ($Switch -and !$Container) { throw '-Switch uses two isolated OpenSSH containers' }
$twoServers = $LocalPeer -or $SftpTabs -or $Splits -or $Workspace -or $Switch -or $P1 -or $Resume -or $ResumeFault -or $Large -or $Broadcast -or $BroadcastUi -or $Session -or $Recording -or $Diagnostics -or $Posture -or $Playbook -or $LocalEnv -or $Agent -or $Speed -or $ApprovalPath
if ($twoServers -and !$Container) { throw '-SftpTabs, -Splits and -Workspace use two isolated OpenSSH containers' }
if ($Lifecycle) {
    if (!$TauriExecutable) { throw '-Lifecycle requires a Tauri Release executable for the handoff check' }
    $TauriExecutable = (Resolve-Path -LiteralPath $TauriExecutable).Path
    # Tauri Release allows the stock daemon endpoint in its WebView CSP.
    if (Get-NetTCPConnection -State Listen -LocalPort 7722 -ErrorAction SilentlyContinue) {
        throw 'The isolated handoff needs port 7722 to be free'
    }
}
$test=[IO.Directory]::CreateTempSubdirectory('Agent2SSH-W3-').FullName
function Get-LoopbackPort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
$sshPort = Get-LoopbackPort
if ($Lifecycle) { $port = 7722 }
else { do { $port = Get-LoopbackPort } while ($port -eq $sshPort) }
$addr = "127.0.0.1:$port"
$cli = Join-Path $pkg 'tools/agent2ssh.exe'
function Invoke-FixtureProcess([string]$Program, [string[]]$Arguments) {
    $start = [Diagnostics.ProcessStartInfo]::new($Program)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $root
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $test
    $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $test 'layout'
    $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $addr
    if ($Management) { $start.Environment['AGENT2SSH_TEST_MANAGEMENT_CONTAINER'] = $containerName }
    # The daemon resolves the user home through `dirs::home_dir()`, which reads USERPROFILE on
    # Windows — not HOME. Both are pinned so no test can reach the real user profile.
    $start.Environment['HOME'] = $test
    $start.Environment['USERPROFILE'] = $test
    if ($twoServers) {
        $start.Environment['AGENT2SSH_TEST_SFTP_A'] = $containerName
        $start.Environment['AGENT2SSH_TEST_SFTP_B'] = $otherContainer
    }
    foreach ($arg in $Arguments) { $start.ArgumentList.Add($arg) }
    $child = [Diagnostics.Process]::Start($start)
    try { $child.WaitForExit(); return $child.ExitCode } finally { $child.Dispose() }
}
function New-SshInfo([string]$program) {
    $info = [Diagnostics.ProcessStartInfo]::new($program)
    $info.WorkingDirectory = $root
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info
}
$program = if ($Container) { 'docker.exe' } else { 'wsl.exe' }
$info = New-SshInfo $program
$server = $null
$otherServer = $null
$managementFixture = $null
$containerName = "agent2ssh-pty-$([Guid]::NewGuid().ToString('N'))"
$otherContainer = "agent2ssh-pty-$([Guid]::NewGuid().ToString('N'))"
try {
    if ($Container) {
        docker.exe build -f "$PSScriptRoot/fixture-sshd.Dockerfile" -t agent2ssh-windows-sshd:local $PSScriptRoot
        if ($LASTEXITCODE -ne 0) { throw 'Could not build the isolated OpenSSH fixture' }
        # docker cp also works when the engine uses a different mount root.
        $arguments = @('run','--rm','-i','--name',$containerName,'--publish',"127.0.0.1:${sshPort}:$sshPort",
            '-e','A2S_FIXTURE_LISTEN=0.0.0.0','agent2ssh-windows-sshd:local',"$sshPort",'/tmp/fixture-client')
        if ($Management) { $arguments += 'management' }
        if ($twoServers) { $arguments += @('sftp','a') }
    } else {
        $linuxPath = wsl.exe -d Ubuntu --exec wslpath -a ($test.Replace('\','/'))
        if ($LASTEXITCODE -ne 0) { throw 'Could not resolve the WSL fixture path' }
        $arguments = @('-d','Ubuntu','--exec','bash','./scripts/fixture-sshd.sh',"$sshPort","$linuxPath/client")
    }
    foreach ($arg in $arguments) { $info.ArgumentList.Add($arg) }
    $server = [Diagnostics.Process]::Start($info)
    # Docker proxies on WSL can take >20 seconds before sshd even starts.
    # Only extend container startup, not any of the actual UI or SSH assertions.
    $readyTimeout = [TimeSpan]::FromSeconds($(if ($Container) { 60 } else { 15 }))
    $greeting=$server.StandardOutput.ReadLineAsync().WaitAsync($readyTimeout).GetAwaiter().GetResult()
    if ($greeting -notmatch '^READY (.+)$') { throw "OpenSSH did not start ($greeting)" }
    $userName = $Matches[1]
    if ($Container) {
        docker.exe cp "${containerName}:/tmp/fixture-client" "$test/client"
        if ($LASTEXITCODE -ne 0) { throw 'Could not copy the one-time SSH key from the fixture' }
    }
    if ($Management) {
        docker.exe cp "${containerName}:/tmp/fixture-client.encrypted" "$test/encrypted-client"
        if ($LASTEXITCODE -ne 0) { throw 'Could not copy the fixture encrypted key' }
        docker.exe cp "${containerName}:/tmp/fixture-client.hostpub" "$test/fixture-host.pub"
        if ($LASTEXITCODE -ne 0) { throw 'Could not copy the fixture host public key' }
    }
    $hosts = foreach ($name in 'w3-one','w3-two') {
        @{name=$name;host='127.0.0.1';port=$sshPort;user=$userName;key_path="$test\client";tags=@("demo")}
    }
    if ($twoServers) {
        do { $otherPort = Get-LoopbackPort } while ($otherPort -in @($sshPort,$port))
        $other = New-SshInfo 'docker.exe'
        foreach ($arg in 'run','--rm','-i','--name',$otherContainer,'--publish',"127.0.0.1:${otherPort}:$otherPort",
            '-e','A2S_FIXTURE_LISTEN=0.0.0.0','agent2ssh-windows-sshd:local',"$otherPort",'/tmp/fixture-client','sftp','b') {
            $other.ArgumentList.Add($arg)
        }
        $otherServer = [Diagnostics.Process]::Start($other)
        $otherGreeting = $otherServer.StandardOutput.ReadLineAsync().WaitAsync($readyTimeout).GetAwaiter().GetResult()
        if ($otherGreeting -notmatch '^READY (.+)$') { throw "Second OpenSSH did not start ($otherGreeting)" }
        $hosts[1].user = $Matches[1]
        docker.exe cp "${otherContainer}:/tmp/fixture-client" "$test/client-other"
        if ($LASTEXITCODE -ne 0) { throw 'Could not copy second fixture key' }
        $hosts[1].port = $otherPort
        $hosts[1].key_path = "$test\client-other"
    }
    $startingHosts = @($hosts)
    if ($Management) { $startingHosts = @() }
    @{schema_version=1;hosts=$startingHosts} | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8 "$test/hosts.json"
    @'
[[policies]]
name = "W3 synthetic"
hosts = ["w3-one","w3-two"]
command_pattern = "*W3CHECK*"
requires_approval = true
ttl_secs = 5
'@ | Set-Content "$test/approval_policies.toml"
    if ($Review -or $ReviewFaultsOnly -or $Workspace) {
        @'

[[policies]]
name = "W4 short expiry"
hosts = ["w3-one","w3-two"]
command_pattern = "*W4EXPIRE*"
requires_approval = true
ttl_secs = 3

[[policies]]
name = "W4 synthetic"
hosts = ["w3-one","w3-two"]
command_pattern = "*W4CHECK*"
requires_approval = true
ttl_secs = 15
'@ | Add-Content "$test/approval_policies.toml"
    }
    Start-Sleep -Milliseconds 450
    if ($Management) {
        $python = [Diagnostics.ProcessStartInfo]::new($ManagementPython)
        $python.UseShellExecute = $false
        $python.CreateNoWindow = $true
        $python.RedirectStandardInput = $true
        $python.RedirectStandardOutput = $true
        $python.ArgumentList.Add("$PSScriptRoot/fixture-management.py")
        $python.ArgumentList.Add("$sshPort")
        $managementFixture = [Diagnostics.Process]::Start($python)
        $ports = $managementFixture.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(15)).GetAwaiter().GetResult()
        if (!$ports) { throw 'Management fixture failed to start; install Paramiko for the selected Python' }
        $metadata = $ports | ConvertFrom-Json -AsHashtable
        $metadata.sshPort = $sshPort
        $metadata.sshUser = $userName
        $metadata | ConvertTo-Json | Set-Content -LiteralPath "$test/management-fixture.json"
        $result = Invoke-FixtureProcess 'pwsh' @('-NoProfile','-File',"$PSScriptRoot/test-view.ps1",'-Package',$pkg,'-ManagementFixture')
    } elseif ($Tabs -or $twoServers) {
        # The P1 cards open and close several terminals across six feature checks, so that run
        # gets a higher session ceiling than the tab-focused suites.
        $maxSessions = if ($P1 -or $Broadcast -or $BroadcastUi -or $Session -or $Recording -or $Diagnostics -or $Posture -or $Playbook -or $LocalEnv -or $Agent -or $Speed -or $ApprovalPath) { 8 } else { 3 }
        @"
default_source_max_sessions = $maxSessions
default_source_per_minute = 120
default_host_per_minute = 120
default_tag_per_minute = 120
"@ | Set-Content "$test/execution_limits.toml"
        if ($P1 -and $P1Output) { $env:AGENT2SSH_TEST_P1_SCREENSHOT = $P1Output }
        $mode = if ($LocalPeer) { '-LocalPeerFixture' } elseif ($Switch) { '-SwitchFixture' } elseif ($ApprovalPath) { '-ApprovalPathFixture' } elseif ($Speed) { '-SpeedFixture' } elseif ($Agent) { '-AgentFixture' } elseif ($LocalEnv) { '-LocalEnvFixture' } elseif ($Playbook) { '-PlaybookFixture' } elseif ($Posture) { '-PostureFixture' } elseif ($Diagnostics) { '-DiagnosticsFixture' } elseif ($Recording) { '-RecordingFixture' } elseif ($BroadcastUi) { '-BroadcastUiFixture' } elseif ($Broadcast) { '-BroadcastFixture' } elseif ($Session) { '-SessionFixture' } elseif ($Large) { '-LargeFixture' } elseif ($ResumeFault) { '-ResumeFaultFixture' } elseif ($Resume) { '-ResumeFixture' } elseif ($P1) { '-P1Fixture' } elseif ($Workspace) { '-WorkspaceFixture' } elseif ($Splits) { '-SplitFixture' } elseif ($SftpTabs) { '-SftpFixture' } else { '-TabsFixture' }
        $viewArgs = @('-NoProfile','-File',"$PSScriptRoot/test-view.ps1",'-Package',$pkg,$mode)
        if ($Switch -and $SwitchOutput) { $viewArgs += @('-SwitchOutput', $SwitchOutput) }
        $result = Invoke-FixtureProcess 'pwsh' $viewArgs
        if ($result -eq 0 -and !(Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 3).ok) {
            throw 'Shared daemon stopped when the tabs window closed'
        }
    } elseif ($Lifecycle) {
        '{"closeWindowAction":"quit_application"}' | Set-Content "$test/app_preferences.json"
        @'
default_source_max_sessions = 2
default_source_per_minute = 120
default_host_per_minute = 120
default_tag_per_minute = 120
'@ | Set-Content "$test/execution_limits.toml"
        $started = Invoke-FixtureProcess $cli @('daemon','start')
        if ($started -ne 0) { throw 'Could not start the shared fixture daemon' }
        $healthUrl = "http://$addr/health"
        $expectedPid = (Invoke-RestMethod $healthUrl -NoProxy -TimeoutSec 3).pid
        $viewArgs = @('-NoProfile','-File',"$PSScriptRoot/test-view.ps1",'-Package',$pkg)
        foreach ($round in 1..$LifecycleRounds) {
            $result = Invoke-FixtureProcess 'pwsh' ($viewArgs + @('-LifecycleRound',"$round"))
            if ($result -ne 0) { throw "Lifecycle round $round failed with code $result" }
            if ((Invoke-RestMethod $healthUrl -NoProxy -TimeoutSec 3).pid -ne $expectedPid) {
                throw "Shared daemon changed after round $round"
            }
        }
        $result = Invoke-FixtureProcess 'pwsh' ($viewArgs + @('-TauriExecutable',$TauriExecutable))
        if ($result -ne 0) { throw "Tauri handoff check failed with code $result" }
        if ((Invoke-RestMethod $healthUrl -NoProxy -TimeoutSec 3).pid -ne $expectedPid) {
            throw 'Tauri handoff did not preserve the shared daemon'
        }
    } elseif ($Review -or $ReviewFaultsOnly) {
        # WR07: this suite drives approvals against a daemon on a non-default port. The app only
        # starts a daemon it can reach through its own discovery, which does not cover a pinned
        # AGENT2SSH_DAEMON_ADDR, so the fixture has to start one first — without it the window
        # reports "daemon 状态 stale" and every approval assertion waits out its timeout.
        $started = Invoke-FixtureProcess $cli @('daemon','start')
        if ($started -ne 0) { throw 'Could not start the shared fixture daemon' }
        for ($i = 0; $i -lt 40; $i++) {
            try { if ((Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 2).ok) { break } } catch { }
            Start-Sleep -Milliseconds 250
        }
        $reviewViewArgs = @('-NoProfile','-File',"$PSScriptRoot/test-view.ps1",'-Package',$pkg,'-ReviewFixture')
        if ($ReviewFaultsOnly) { $reviewViewArgs += '-ReviewFaultsOnly' }
        $result = Invoke-FixtureProcess 'pwsh' $reviewViewArgs
        if ($result -eq 0 -and !(Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 3).ok) {
            throw 'Shared daemon stopped when the console closed'
        }
    } elseif ($Window) {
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
    if ($managementFixture) {
        $managementFixture.StandardInput.Close()
        if (!$managementFixture.WaitForExit(5000)) { $managementFixture.Kill(); $managementFixture.WaitForExit() }
        $managementFixture.Dispose()
    }
    if (Test-Path -LiteralPath "$test/daemon.pid") {
        $stopped = Invoke-FixtureProcess $cli @('daemon','stop')
        if ($stopped -ne 0) { Write-Warning 'Fixture daemon did not stop cleanly' }
    }
    foreach ($fixture in @(@{process=$server;name=$containerName},@{process=$otherServer;name=$otherContainer})) {
        $child = $fixture.process
        if ($child) {
            $child.StandardInput.Close()
            if (!$child.WaitForExit(5000)) {
                if ($Container) { docker.exe stop --time 1 $fixture.name | Out-Null }
                if (!$child.HasExited) { $child.Kill() }
            }
            $child.Dispose()
        }
    }
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ([IO.Path]::GetDirectoryName($test) -eq $temp -and [IO.Path]::GetFileName($test) -like 'Agent2SSH-W3-*') {
        [IO.File]::Delete((Join-Path $test 'client'))
        [IO.File]::Delete((Join-Path $test 'client-other'))
        [IO.File]::Delete((Join-Path $test 'encrypted-client'))
        if (!(Test-Path -LiteralPath "$test/daemon.pid")) {
            for ($attempt=1; $attempt -le 5; $attempt++) {
                try { [IO.Directory]::Delete($test, $true); break }
                catch [IO.IOException] {
                    if ($attempt -eq 5) { throw }
                    Start-Sleep -Milliseconds 300
                }
            }
        }
    }
}
if ($result -eq 2) { Write-Warning 'Approval/audit differs from the shell command. W3 remains blocked.' }
exit $result
