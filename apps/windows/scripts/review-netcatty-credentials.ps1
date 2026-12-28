#requires -Version 7.3
# Run with pwsh -STA. Uses the local agent2ssh-windows-sshd:local test image.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$pkg = (Resolve-Path -LiteralPath $Package).ProviderPath
$work = [IO.Directory]::CreateTempSubdirectory('a2s-netcatty-').FullName
$config = Join-Path $work 'profile'
[void][IO.Directory]::CreateDirectory($config)
$backup = Join-Path $work '模拟备份.json'
$id = [guid]::NewGuid().ToString('N')
$container = "a2s-netcatty-$id"
$token = [guid]::NewGuid().ToString('N')
$marker = [guid]::NewGuid().ToString('N')
[IO.File]::WriteAllText("$config/daemon.token", $token)
$checks = [Collections.Generic.List[string]]::new()
function Pass([string]$text) { $checks.Add($text); Write-Host "PASS $text" }
function Require($condition, [string]$message) { if (!$condition) { throw $message } }
function Free-Port {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
function Await([scriptblock]$predicate, [string]$message) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($result = & $predicate) { return $result } }
        catch [Windows.Automation.ElementNotAvailableException], [Net.Http.HttpRequestException] {}
        Start-Sleep -Milliseconds 150
    } while ($watch.Elapsed.TotalSeconds -lt 30)
    throw $message
}
function Spawn([string]$relative, [string[]]$arguments = @(), [string]$profileDir = $config) {
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $pkg $relative))
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.WorkingDirectory = $pkg
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $profileDir
    $start.Environment['AGENT2SSH_LAYOUT_DIR'] = "$work/layout"
    $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $addr
    $start.Environment['AGENT2SSH_SECRETS_BACKEND'] = 'encrypted'
    foreach ($name in 'AGENT2SSH_AUTO_UNLOCK','AGENT2SSH_MASTER_PASSWORD','AGENT2SSH_DAEMON_TOKEN','AGENT2SSH_DAEMON_URL') {
        [void]$start.Environment.Remove($name)
    }
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    [Diagnostics.Process]::Start($start)
}
function Api([string]$path, $body = $null) {
    $request = @{ Uri="http://$addr/$path"; NoProxy=$true; TimeoutSec=15; Headers=@{Authorization="Bearer $token"} }
    if ($body) { $request.Method='POST'; $request.Body=($body|ConvertTo-Json -Compress); $request.ContentType='application/json' }
    Invoke-RestMethod @request
}
function Start-Fixture {
    $script:addr = "127.0.0.1:$(Free-Port)"
    $script:daemon = Spawn 'tools/agent2ssh-daemon.exe'
    $null = Await { (Api 'health').pid -eq $daemon.Id } 'Isolated daemon failed to start'
    $script:app = Spawn 'Agent2SSHNative.exe'
    $sidebar = Await { Node HostsTab } 'WinUI did not start'
    if ($sidebar.Current.HelpText -ne '主机侧栏已展开') { Click HostsTab }
    $null = Await { (Node HostCreate).Current.IsEnabled } 'Host inventory unavailable'
}
function Stop-Fixture {
    if ($app -and !$app.HasExited) {
        [void]$app.CloseMainWindow()
        if (!$app.WaitForExit(8000)) { $app.Kill(); [void]$app.WaitForExit(5000) }
    }
    if ($daemon -and !$daemon.HasExited) {
        $stop = Spawn 'tools/agent2ssh.exe' @('daemon','stop')
        Require ($stop.WaitForExit(20000) -and $stop.ExitCode -eq 0 -and $daemon.WaitForExit(5000)) 'Fixture daemon failed to stop'
    }
}
function Node([string]$name) {
    $condition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty,$name)
    $process = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty,$app.Id)
    $windows = [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,$process)
    foreach ($window in $windows) {
        $node = $window.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
        if ($node) { return $node }
    }
}
function Click([string]$name) {
    $node = Await { $item = Node $name; if ($item.Current.IsEnabled) { $item } } "Unavailable $name"
    $node.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Import-Fixture([string]$alias, [switch]$Cancel) {
    $entry = @{ id=$alias; label=$alias; hostname='127.0.0.1'; port=$sshPort; username='fixture'; password=$marker; protocol='ssh' }
    @{ hosts=@($entry) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $backup -Encoding utf8NoBOM
    $before = (Api 'secrets/status').initialized
    Click HostActions
    Click HostImportNetcatty
    $field = Await { Node NetcattyPath } 'Missing backup path input'
    $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($backup)
    Require ((Node NetcattyIncremental).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -eq 'On') 'Expected default incremental mode'
    Require ((Node PrimaryButton).Current.Name -eq '预览') 'First step must be preview'
    Click PrimaryButton
    $detail = Await { Node NetcattyConfirmDetail } 'No Netcatty confirmation'
    Require ($detail.Current.Name.Contains($alias) -and !$detail.Current.Name.Contains($marker)) 'Wrong preview or password disclosure'
    Require ((Api 'secrets/status').initialized -eq $before) 'Preview created a vault'
    if ($Cancel) {
        Click CloseButton
        $null = Await { !(Node NetcattyConfirmDetail) } 'Cancel did not dismiss the preview'
        Require (!(Test-Path "$config/secrets.enc") -and !(Test-Path "$config/hosts.json")) 'Cancel wrote configuration'
        return
    }
    Require ((Node PrimaryButton).Current.Name -eq '确认导入') 'Explicit confirmation missing'
    Click PrimaryButton
    $null = Await { (Node PrimaryButton).Current.Name -eq '完成' } 'Import did not produce a receipt'
    Click PrimaryButton
    $null = Await { !(Node PrimaryButton) } 'Result dialog did not close'
    $disk = Get-Content -LiteralPath "$config/hosts.json" -Raw
    $row = ($disk | ConvertFrom-Json).hosts | Where-Object name -CEQ $alias
    Require (!$disk.Contains($marker) -and $row.password.StartsWith('$agent2ssh-secret$:')) 'Missing sealed reference'
    $status = Api 'secrets/status'
    Require ($status.automatic -and $status.initialized -and $status.unlocked) 'Automatic vault not ready'
}
function Verify-Login([string]$alias) {
    $response = Api 'exec' @{host=$alias; command='printf netcatty-login-ok'}
    Require ($response.exit_code -eq 0 -and $response.stdout -ceq 'netcatty-login-ok') 'Password authentication failed'
}

$sshPort = Free-Port
$started = $false
try {
    $null = docker run --pull=never --rm -d --name $container --label "a2s.netcatty=$id" -p "127.0.0.1:$($sshPort):22" --user root --entrypoint /bin/sh agent2ssh-windows-sshd:local -c 'mkdir -p /run/sshd && ssh-keygen -A && exec /usr/sbin/sshd -D -e -o AuthenticationMethods=password -o PasswordAuthentication=yes -o PubkeyAuthentication=no -o AllowUsers=fixture'
    $started = $true
    # Strip the Windows pipeline's carriage return from this Linux input line.
    "fixture:$marker" | docker exec -i $container sh -c 'tr -d "\r" | chpasswd'
    $key = Await { docker exec $container sh -c 'if test -f /etc/ssh/ssh_host_ed25519_key.pub; then cat /etc/ssh/ssh_host_ed25519_key.pub; fi' } 'Missing fixture host key'
    Set-Content -LiteralPath "$config/known_hosts" -Value "[127.0.0.1]:$sshPort $key" -Encoding utf8NoBOM
    Start-Fixture
    Import-Fixture 'cancel' -Cancel
    Pass 'Preview and cancellation created neither vault nor host records'
    Import-Fixture 'first'
    Verify-Login 'first'
    Pass 'WinUI confirmation initialized an automatic encrypted vault and real password-only SSH worked'
    Import-Fixture 'second'
    Stop-Fixture
    Start-Fixture
    Verify-Login 'first'
    Verify-Login 'second'
    Pass 'Both imported hosts authenticated after restarting WinUI and daemon without any manual unlock'

    # Restore a second complete, locally generated profile under the same
    # running daemon. Only disposable files from this test are used.
    $seed = Join-Path $work 'restored'
    $init = Spawn 'tools/agent2ssh.exe' @('host','add','restored','--host','127.0.0.1','--password','fixture-only') $seed
    Require ($init.WaitForExit(20000) -and $init.ExitCode -eq 0) 'Could not create the replacement fixture'
    Get-ChildItem -LiteralPath $seed -File | Where-Object {
        $_.Name -in 'hosts.json','secrets.enc' -or $_.Name -like 'autounlock-*.bin' -or $_.Name -like 'secrets-*.key'
    } | Copy-Item -Destination $config -Force
    Import-Fixture 'after-restore'
    Require ((Api 'health').pid -eq $daemon.Id) 'Unexpected daemon restart'
    $names = (Get-Content -LiteralPath "$config/hosts.json" -Raw | ConvertFrom-Json).hosts.name
    Require ($names.Count -eq 2 -and $names -ccontains 'restored') 'Import did not preserve the restored profile'
    Verify-Login 'after-restore'
    Pass 'WinUI confirmed a password import into the restored vault without restarting the daemon'
    if ($OutputDirectory) {
        [void][IO.Directory]::CreateDirectory($OutputDirectory)
        @{checks=$checks; commit=(Get-Content "$pkg/versions.json" -Raw | ConvertFrom-Json).baseCommit;
          daemonSha256=(Get-FileHash "$pkg/tools/agent2ssh-daemon.exe").Hash;
          appSha256=(Get-FileHash "$pkg/Agent2SSHNative.dll").Hash} | ConvertTo-Json -Depth 5 |
          Set-Content -LiteralPath "$OutputDirectory/netcatty.json" -Encoding utf8NoBOM
    }
} finally {
    Stop-Fixture
    if ($started -and (docker inspect --format '{{index .Config.Labels "a2s.netcatty"}}' $container) -ceq $id) {
        $null = docker rm -f $container
    }
    if ([IO.Path]::GetDirectoryName($work) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($work).StartsWith('a2s-netcatty-')) {
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}
