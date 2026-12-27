#requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string]$DockerExe = 'docker.exe',
    [string]$SshdImage = 'agent2ssh-windows-sshd:local',
    [switch]$DefaultLimits
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class MergeReviewWindow {
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
}
"@

$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$docker = (Get-Command $DockerExe -CommandType Application | Select-Object -First 1).Source
foreach ($binary in $exe, $cli) { if (!(Test-Path -LiteralPath $binary -PathType Leaf)) { throw "Missing package executable $binary" } }
$run = [Guid]::NewGuid().ToString('N').Substring(0, 10)
$alias = "b9-merge-$run"
$container = "a2s-$alias"
$out = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b9-merge-review-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$local = [IO.Directory]::CreateDirectory((Join-Path $temp 'local')).FullName
$remote = "/tmp/$alias"
$key = Join-Path $config 'fixture-key'
$portSet = [Collections.Generic.HashSet[int]]::new()
$checks = [Collections.Generic.List[string]]::new()
$evidence = [ordered]@{ scenario = 'Windows B9 terminal directory merge'; run = $run; status = 'running'; checks = $checks
    defaultLimits = $DefaultLimits.IsPresent; candidate = (Get-FileHash -LiteralPath $exe).Hash }
$fixture = $app = $window = $token = $user = $null
$daemonStarted = $false
$scope = [System.Windows.Automation.TreeScope]::Descendants
$element = [System.Windows.Automation.AutomationElement]

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Wait-Until([scriptblock]$test, [string]$message, [int]$seconds = 20) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($app -and $app.HasExited) { throw "Candidate exited with $($app.ExitCode)" }
        try { if (& $test) { return } }
        catch [System.Windows.Automation.ElementNotAvailableException], [System.Net.Http.HttpRequestException], [System.Net.WebException] {}
        Start-Sleep -Milliseconds 140
    } while ($timer.Elapsed.TotalSeconds -lt $seconds)
    throw "$message [status: $(Label FileStatus)]"
}
function Get-Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($portSet.Add($port))
    return $port
}
function Start-Isolated([string]$binary, [string[]]$arguments, [switch]$redirect, [switch]$dockerClient) {
    $start = [Diagnostics.ProcessStartInfo]::new($binary)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = if ($dockerClient) { $temp } elseif ($binary -eq $cli) { Split-Path -Parent $cli } else { $packageRoot }
    $start.RedirectStandardOutput = $start.RedirectStandardError = $redirect.IsPresent
    $start.RedirectStandardInput = $dockerClient.IsPresent
    $start.CreateNoWindow = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if (!$dockerClient) {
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
        Check ($process.WaitForExit(25000)) "CLI timed out [$arguments]"
        if ($process.ExitCode -ne 0) {
            $stderr = $process.StandardError.ReadToEndAsync()
            $details = if ($stderr.Wait(1000)) { $stderr.Result } else { 'diagnostic unavailable' }
            throw "CLI failed [$arguments] $details"
        }
    } finally {
        if (!$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
function Docker-Command([string[]]$arguments) {
    $result = & $docker @arguments
    Check ($LASTEXITCODE -eq 0) "Docker failed [$arguments]"
    $result
}
function Remote([string]$script) { Docker-Command @('exec', '-u', $user, $container, 'sh', '-ec', $script) }
function Write-Audit {
    Invoke-RestMethod -Uri "$daemonUrl/audit?limit=300" -Headers @{ Authorization = "Bearer $token" } -NoProxy -TimeoutSec 10 |
        ForEach-Object { $_ } | Where-Object { $_.host -ceq $alias -and $_.command -cmatch '^sftp (mkdir|upload|download) ' }
}
function Write-Requests {
    # A 429 is audited during preflight, before a transfer worker is started.
    # Count it separately and continue to reject any other failed or duplicate write.
    $all = @(Write-Audit)
    $limits = @($all | Where-Object { $_.exit_code -eq $null -and $_.risk_level -eq 'blocked' -and
        $_.reason -like 'execution limit exceeded:*' })
    $evidence.limitRejections = @($limits | Select-Object id, command, reason)
    $evidence.attempts = @($all | Select-Object id, command, outcome, risk_level, reason)
    foreach ($item in $all) {
        if ($DefaultLimits -and $item.id -in $limits.id) { continue }
        Check ($item.outcome -eq 'success') "Unexpected SFTP outcome: $($item.outcome)"
        $item
    }
}
function Local-File([string]$relativePath, [byte[]]$bytes) {
    $path = Join-Path $local $relativePath
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $path))
    [IO.File]::WriteAllBytes($path, $bytes)
}
function Sha([byte[]]$bytes) { [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($bytes)) }
function Remote-Hash([string]$relativePath, [string]$expected) {
    $hash = (Remote "sha256sum '$remote/$relativePath'").Split(' ')[0]
    Check ($hash -ceq $expected) "Remote digest mismatch at $relativePath [$hash]"
    $hash
}
function Local-Hash([string]$relativePath, [string]$expected) {
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $local $relativePath)).Hash.ToLowerInvariant()
    Check ($hash -ceq $expected) "Local digest mismatch at $relativePath [$hash]"
    $hash
}
function Property([string]$name, [object]$value) {
    $id = switch ($name) { 'name' { $element::NameProperty }; 'id' { $element::AutomationIdProperty }; 'process' { $element::ProcessIdProperty } }
    [System.Windows.Automation.PropertyCondition]::new($id, $value)
}
function Ui([string]$id) {
    if (!$window) { return $null }
    $condition = Property id $id
    $node = $window.FindFirst($scope, $condition)
    if ($node) { return $node }
    $element::RootElement.FindFirst($scope, [System.Windows.Automation.AndCondition]::new($condition, (Property process $app.Id)))
}
function Visible([string]$id) { $node = Ui $id; $node -and !$node.Current.IsOffscreen }
function Label([string]$id) { $node = Ui $id; if ($node) { $node.Current.Name } }
function Click([string]$id) {
    Wait-Until { ($node = Ui $id) -and !$node.Current.IsOffscreen -and $node.Current.IsEnabled } "Button unavailable $id"
    $node = Ui $id
    $pattern = $null
    if ($node.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) { $pattern.Invoke() }
    else { $node.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle() }
}
function Set-Value([string]$id, [string]$text) {
    (Ui $id).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text)
}
function Row([string]$list, [string]$name) {
    $listNode = Ui $list
    if (!$listNode) { return $null }
    foreach ($label in $listNode.FindAll($scope, (Property id 'FileRowName'))) {
        if ($label.Current.Name -cne $name) { continue }
        $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
        for ($node = $label; $node -and $node.Current.AutomationId -ne $list; $node = $walker.GetParent($node)) {
            $selection = $null
            if ($node.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) { return $selection }
        }
    }
}
function Choice-Item([string]$name) {
    $condition = [System.Windows.Automation.AndCondition]::new((Property name $name), (Property process $app.Id))
    foreach ($result in $element::RootElement.FindAll($scope, $condition)) {
        $select = $null
        if (!$result.Current.IsOffscreen -and $result.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$select)) { return $select }
    }
}
function Set-Choice([int]$row, [string]$name) {
    $id = "FileMergeChoice$row"
    Wait-Until { Visible $id } "Merge conflict choice not visible $id"
    $expand = (Ui $id).GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    Wait-Until { $null -ne (Choice-Item $name) } "Decision $name did not appear"
    (Choice-Item $name).Select()
    if ($expand.Current.ExpandCollapseState -eq 'Expanded') { $expand.Collapse() }
}
function Preview([string]$direction, [string]$name) {
    $list = if ($direction -eq 'Upload') { 'FileLocalList' } else { 'FileRemoteList' }
    Wait-Until { $null -ne (Row $list $name) } "Missing $list file row $name"
    (Row $list $name).Select()
    Click "FileMerge$direction"
    Wait-Until { (Visible FileMergeSummary) -and (Label PrimaryButton) -eq '开始合并' } 'Recursive preview did not open' 225
}
function Complete-Merge([string]$action) {
    Wait-Until { (Label FileStatus) -like "${action}完成*" } "$action did not complete" 240
}
function Host-Row {
    foreach ($row in $window.FindAll($scope, [System.Windows.Automation.Condition]::TrueCondition)) {
        $select = $null
        if ($row.Current.Name.StartsWith("$alias  ", [StringComparison]::Ordinal) -and
            $row.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$select)) { return $select }
    }
}

$daemonAddress = "127.0.0.1:$(Get-Port)"
$daemonUrl = "http://$daemonAddress"
try {
    $sshPort = Get-Port
    Docker-Command @('image', 'inspect', '--format', '{{.Id}}', $SshdImage) | Out-Null
    $fixture = Start-Isolated $docker @('run', '--rm', '-i', '--name', $container,
        '--publish', "127.0.0.1:$($sshPort):$sshPort", '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        $SshdImage, "$sshPort", '/tmp/fixture-client', 'sftp', 'a') -redirect -dockerClient
    $ready = $fixture.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($ready -match '^READY (.+)$') "OpenSSH fixture did not start [$ready]"
    $user = $Matches[1]
    Docker-Command @('cp', "$($container):/tmp/fixture-client", $key) | Out-Null

    $utf8 = [Text.UTF8Encoding]::new($false)
    Local-File 'upload-tree/a-skip.txt' ($utf8.GetBytes('new skip'))
    Local-File 'upload-tree/b-copy.txt' ([byte[]](7, 0, 8, 255))
    Local-File 'upload-tree/c-overwrite.txt' ($utf8.GetBytes('new overwrite'))
    Local-File 'upload-tree/linked.txt' ($utf8.GetBytes('attempted replacement'))
    [void][IO.Directory]::CreateDirectory((Join-Path $local 'upload-tree/empty'))
    Local-File 'download-tree/conflict.txt' ($utf8.GetBytes('local original'))
    Local-File 'changed-tree/a-first.txt' ($utf8.GetBytes('first'))
    Local-File 'changed-tree/m-changed.txt' ($utf8.GetBytes('intended overwrite'))
    Local-File 'changed-tree/z-last.txt' ($utf8.GetBytes('last'))
    $seed = @"
mkdir -p '$remote/upload-tree' '$remote/download-tree/empty' '$remote/changed-tree'
printf 'kept skip' > '$remote/upload-tree/a-skip.txt'
printf 'kept original' > '$remote/upload-tree/b-copy.txt'
printf 'reserved name' > '$remote/upload-tree/b-copy (1).txt'
printf 'old overwrite' > '$remote/upload-tree/c-overwrite.txt'
printf 'link target' > '$remote/outside'
ln -s '$remote/outside' '$remote/upload-tree/linked.txt'
printf 'download conflict' > '$remote/download-tree/conflict.txt'
printf 'download new' > '$remote/download-tree/new.txt'
ln -s '$remote/outside' '$remote/download-tree/source-link'
printf 'target-A' > '$remote/changed-tree/m-changed.txt'
"@
    Remote (($seed -split '\r?\n') -join '; ')

    @{ schema_version = 1; hosts = @(@{ name = $alias; host = '127.0.0.1'; port = $sshPort; user = $user; key_path = $key }); groups = @() } |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    # Several complete scenarios share one profile. As in review-b5-sftp.ps1,
    # keep limits enabled and use a separate budget for this isolated fixture.
    if (!$DefaultLimits) {
        @'
enabled = true
window_secs = 60
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
'@ | Set-Content -LiteralPath (Join-Path $config 'execution_limits.toml') -Encoding utf8
    }
    $daemonStarted = $true
    Invoke-Cli @('daemon', 'start') | Out-Null
    Wait-Until { (Invoke-RestMethod -Uri "$daemonUrl/health" -NoProxy -TimeoutSec 2).ok } 'Isolated daemon did not become healthy' 30
    $health = Invoke-RestMethod -Uri "$daemonUrl/health" -NoProxy -TimeoutSec 4
    Check ('sftp.terminal.directory_copy' -in $health.capabilities) 'Packaged daemon lacks the merge capability'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    $app = Start-Isolated $exe @()
    Wait-Until { $app.Refresh(); $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI candidate window did not open' 25
    $window = $element::FromHandle($app.MainWindowHandle)
    [void][MergeReviewWindow]::ShowWindow($app.MainWindowHandle, 3)
    if (!(Visible Search)) { Click HostsTab }
    Wait-Until { Visible Search } 'SSH host selector was unavailable'
    Set-Value Search $alias
    Wait-Until { $null -ne (Host-Row) } 'Selected alias row was unavailable'
    (Host-Row).Select()
    Click OpenHost
    Wait-Until { (Label Bytes) -eq '已收到远端输出' -and (Label TitleLabel) -eq $alias } 'SSH terminal did not connect' 35
    if (!(Visible FileRemotePath)) { Click FilesToggle }
    Wait-Until { (Visible FileLocalPath) -and (Visible FileRemotePath) } 'Terminal file panel did not appear'
    Set-Value FileLocalPath $local
    Click FileLocalGo
    Set-Value FileRemotePath $remote
    Click FileRemoteGo
    Wait-Until { (Row FileLocalList 'upload-tree') -and (Row FileRemoteList 'download-tree') } 'Both workspace paths must be loaded'

    Check (@(Write-Audit).Count -eq 0) 'Fixture had unexpected initial SFTP writes'
    Preview Upload 'upload-tree'
    Check (@(Write-Audit).Count -eq 0) 'Opening recursive preview wrote data'
    Check ((Ui FileMergeSummary).Current.HelpText -like '*4 冲突*') 'Upload preview did not include regular and link conflicts'
    Click CloseButton
    Wait-Until { !(Visible FileMergeSummary) -and (Label FileStatus) -like '*未派发写入*' } 'Cancelling preview did not settle'
    Check (@(Write-Audit).Count -eq 0) 'Cancelling preview dispatched writes'
    Check ((Remote "find '$remote/upload-tree' -type f | wc -l").Trim() -eq '4') 'Preview cancellation changed target files'
    Pass 'Recursive preview and cancellation dispatch zero writes'

    Preview Upload 'upload-tree'
    Click FileMergeBulkOverwrite
    Set-Choice 1 '跳过'
    Set-Choice 2 '保留两份'
    Click PrimaryButton
    Complete-Merge '合并上传'
    $upload = @(Write-Requests)
    Check ($upload.Count -eq 3) "Expected two upload requests and one mkdir, got $($upload.Count)"
    Check (@($upload | Where-Object command -cmatch '^sftp upload ').Count -eq 2) 'Upload request count mismatch'
    Check (@($upload | Where-Object command -cmatch '^sftp mkdir ').Count -eq 1) 'Empty-directory mkdir request count mismatch'
    $evidence.upload = [ordered]@{
        skip = Remote-Hash 'upload-tree/a-skip.txt' (Sha ($utf8.GetBytes('kept skip')))
        original = Remote-Hash 'upload-tree/b-copy.txt' (Sha ($utf8.GetBytes('kept original')))
        reserved = Remote-Hash 'upload-tree/b-copy (1).txt' (Sha ($utf8.GetBytes('reserved name')))
        keepBoth = Remote-Hash 'upload-tree/b-copy (2).txt' (Sha ([byte[]](7, 0, 8, 255)))
        overwrite = Remote-Hash 'upload-tree/c-overwrite.txt' (Sha ($utf8.GetBytes('new overwrite')))
        linkTarget = Remote-Hash 'outside' (Sha ($utf8.GetBytes('link target')))
        requests = $upload.Count
    }
    Remote "test -L '$remote/upload-tree/linked.txt' && test -d '$remote/upload-tree/empty' && test -z `"`$(ls -A '$remote/upload-tree/empty')`""
    Pass 'Upload applied individual skip and keep-both, bulk overwrite, and empty directory creation with exact bytes'

    Preview Download 'download-tree'
    Click FileMergeBulkKeepBoth
    Click PrimaryButton
    Complete-Merge '合并下载'
    $download = @(Write-Requests | Where-Object command -cmatch '^sftp download ')
    Check ($download.Count -eq 2) "Expected two download requests, got $($download.Count)"
    $evidence.download = [ordered]@{
        original = Local-Hash 'download-tree/conflict.txt' (Sha ($utf8.GetBytes('local original')))
        keepBoth = Local-Hash 'download-tree/conflict (1).txt' (Sha ($utf8.GetBytes('download conflict')))
        newFile = Local-Hash 'download-tree/new.txt' (Sha ($utf8.GetBytes('download new')))
        requests = $download.Count
    }
    $empty = Join-Path $local 'download-tree/empty'
    Check ((Test-Path -LiteralPath $empty -PathType Container) -and @(Get-ChildItem -LiteralPath $empty -Force).Count -eq 0) 'Downloaded empty directory was missing or populated'
    Check (!(Test-Path -LiteralPath (Join-Path $local 'download-tree/source-link'))) 'Download followed a source link'
    Pass 'Download reused the local directory, kept both copies, created an empty directory, and skipped a source link'

    Preview Upload 'changed-tree'
    Click FileMergeBulkOverwrite
    $beforeChange = @(Write-Requests).Count
    Remote "printf 'target-B' > '$remote/changed-tree/m-changed.txt'"
    Click PrimaryButton
    Wait-Until { (Label FileStatus) -like '*需要复核*' -and (Visible FileResume) } 'Changed target did not stop the run' 210
    $changed = @(Write-Requests | Where-Object command -like "*$remote/changed-tree/*")
    Check ($changed.Count -eq 1 -and $changed[0].command.EndsWith('/a-first.txt')) 'Change check dispatched the changed row or did not preserve the first write'
    Check (@(Write-Requests).Count -eq ($beforeChange + 1)) 'Changed run dispatched extra write requests'
    Remote "test ! -e '$remote/changed-tree/z-last.txt'"
    Click FileResume
    Wait-Until { Visible FileMergeSkipChanged } 'Continue did not require review of the changed target'
    Click CloseButton
    Wait-Until { !(Visible FileMergeSkipChanged) } 'Cancelling review did not close the dialog'
    Check (@(Write-Requests).Count -eq ($beforeChange + 1)) 'Cancelling change review dispatched a write'
    Click FileResume
    Click FileMergeSkipChanged
    Click PrimaryButton
    Complete-Merge '合并上传'
    $changed = @(Write-Requests | Where-Object command -like "*$remote/changed-tree/*")
    Check ($changed.Count -eq 2 -and @($changed | Where-Object command -like '*/a-first.txt').Count -eq 1 -and
        @($changed | Where-Object command -like '*/z-last.txt').Count -eq 1) 'Continue repeated a completed write or submitted a changed target'
    $evidence.changeAndContinue = [ordered]@{
        first = Remote-Hash 'changed-tree/a-first.txt' (Sha ($utf8.GetBytes('first')))
        changed = Remote-Hash 'changed-tree/m-changed.txt' (Sha ($utf8.GetBytes('target-B')))
        last = Remote-Hash 'changed-tree/z-last.txt' (Sha ($utf8.GetBytes('last')))
        requests = $changed.Count
    }
    Pass 'Same-size target drift stopped writes, cancelling review wrote nothing, and continuing copied only the remaining safe file'
    $evidence.status = 'passed'
    $evidence.writeRequests = @(Write-Requests | Select-Object command, outcome)
} catch {
    $evidence.status = 'failed'
    $evidence.failure = $_.ToString()
    $evidence.scriptStack = $_.ScriptStackTrace
    throw
} finally {
    try { $evidence | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $out 'b9-merge.json') -Encoding utf8 } catch {}
    if ($app) {
        try { if (!$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) } } catch {}
        $app.Dispose()
    }
    if ($daemonStarted) { try { Invoke-Cli @('daemon', 'stop') | Out-Null } catch { Write-Warning $_ } }
    if ($fixture) {
        & $docker rm --force -- $container *> $null
        try { if (!$fixture.HasExited) { $fixture.Kill(); [void]$fixture.WaitForExit(5000) } } catch {}
        $fixture.Dispose()
    }
    $resolvedTemp = (Resolve-Path -LiteralPath $temp).Path
    $tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    if ($resolvedTemp.StartsWith($tempParent, [StringComparison]::OrdinalIgnoreCase) -and
            [IO.Path]::GetFileName($resolvedTemp).StartsWith('a2s-b9-merge-review-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolvedTemp -Force -Recurse
    }
}
