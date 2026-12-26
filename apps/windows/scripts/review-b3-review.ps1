#requires -Version 7.3
<#
  Drive the candidate WinUI app against isolated OpenSSH, the real packaged daemon and an
  HTTP trace relay. Run with an exclusive desktop. -FixtureOnly verifies the daemon/SSH
  fixtures without WinUI. -RequireSystemNotification also requires a Windows shell click.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [string]$WslDistribution = 'Ubuntu',
    [string]$WslUser,
    [switch]$Container,
    [switch]$FixtureOnly,
    [switch]$RequireSystemNotification
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
[Console]::OutputEncoding = [Text.UTF8Encoding]::new()
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
$Package = (Resolve-Path -LiteralPath $Package).Path
$exe = (Resolve-Path -LiteralPath (Join-Path $Package 'Agent2SSHNative.exe')).Path
$cli = (Resolve-Path -LiteralPath (Join-Path $Package 'tools/agent2ssh.exe')).Path
if (!$OutputDirectory) { $OutputDirectory = Join-Path $env:TEMP ('Agent2SSH-B3-Review-' + [guid]::NewGuid().ToString('N')) }
$out = [IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $out) { throw "Use a new output directory: $out" }
$cfg = Join-Path $out 'daemon'
$layout = Join-Path $out 'layout'
[void](New-Item -ItemType Directory -Path $cfg, $layout -Force)
foreach ($folder in 'Desktop','Documents','Downloads','Pictures') {
    [void][IO.Directory]::CreateDirectory((Join-Path $out $folder))
}
$fixture = $relay = $app = $win = $admin = $null
$started = $nativeClicked = $clipboardChanged = $false
$key = Join-Path $out 'client'
$portFile = Join-Path $out 'relay.port'
$traceFile = Join-Path $out 'audit-requests.jsonl'
$containerName = 'agent2ssh-b3-review-' + [guid]::NewGuid().ToString('N')
$hostA = 'b3-review'
$hostB = 'b3-review-next'

function Log([string]$line) {
    Write-Host $line
    Add-Content -LiteralPath (Join-Path $out 'receipt.log') -Encoding utf8 $line
}
function Check($condition, [string]$description) { if (!$condition) { throw "FAIL $description" } }
function Await([scriptblock]$condition, [string]$description, [int]$seconds = 16) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } } catch [System.Windows.Automation.ElementNotAvailableException] {}
        Start-Sleep -Milliseconds 100
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw "Timeout: $description"
}
function New-Port {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
function New-Child([string]$program, [string[]]$argumentsList, [int]$port = 0) {
    $info = [Diagnostics.ProcessStartInfo]::new($program)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = $PSScriptRoot
    foreach ($arg in $argumentsList) { $info.ArgumentList.Add($arg) }
    if ($port -gt 0) {
        $info.Environment['AGENT2SSH_CONFIG_DIR'] = $cfg
        $info.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
        $info.Environment['AGENT2SSH_DAEMON_ADDR'] = "127.0.0.1:$port"
        $info.Environment['HOME'] = $out
        $info.Environment['USERPROFILE'] = $out
    }
    return $info
}
function Daemon([string]$action) {
    $process = [Diagnostics.Process]::Start((New-Child $cli @('daemon',$action) $daemonPort))
    try {
        if (!$process.WaitForExit(30000)) { $process.Kill(); throw "daemon $action timed out" }
        Check ($process.ExitCode -eq 0) "daemon $action exit $($process.ExitCode)"
    } finally { $process.Dispose() }
}
function Api([string]$path) {
    ConvertFrom-Json -InputObject ($admin.GetStringAsync($path).GetAwaiter().GetResult()) -Depth 60
}
function Start-Exec([string]$alias, [string]$command, [string]$reason = 'WA05 isolated fixture') {
    $json = @{host=$alias; command=$command; timeout_secs=10; reason=$reason; change_id='B3-WA05'} | ConvertTo-Json -Compress
    $admin.PostAsync('exec', [Net.Http.StringContent]::new($json, [Text.Encoding]::UTF8, 'application/json'))
}
function Check-Exec($task, [bool]$ok, [string]$proof = '') {
    $response = $task.GetAwaiter().GetResult()
    try {
        $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        Check ($response.IsSuccessStatusCode -eq $ok) "expected SSH status $ok ($($response.StatusCode), $body)"
        if ($proof) { Check ($body.Contains($proof)) "remote stdout contains $proof" }
    } finally { $response.Dispose() }
}
function Pending([string]$command) {
    Await { @(Api approvals | Where-Object { $_.command -ceq $command -and $_.status -eq 'pending' }).Count -eq 1 } "pending $command"
    return (Api approvals | Where-Object { $_.command -ceq $command -and $_.status -eq 'pending' }).id
}
function Decide([string]$id, [string]$decision) {
    $response = $admin.PostAsync("approvals/$id/$decision", [Net.Http.ByteArrayContent]::new([byte[]]::new(0))).GetAwaiter().GetResult()
    try { Check $response.IsSuccessStatusCode "$decision fixture $id" } finally { $response.Dispose() }
}
function Control-Relay([string]$path) { Invoke-RestMethod -NoProxy -TimeoutSec 4 "http://127.0.0.1:$relayPort/__fixture/$path" }
function Trace {
    if (Test-Path -LiteralPath $traceFile) { Get-Content -LiteralPath $traceFile | Where-Object { $_ } | ForEach-Object { ConvertFrom-Json $_ } }
}
function Fault([string]$route, [string]$term, [int]$status, [int]$delay = 0) {
    [void](Control-Relay ('audit-fault?route={0}&search={1}&status={2}&delay={3}' -f
        [Uri]::EscapeDataString($route), [Uri]::EscapeDataString($term), $status, $delay))
}
function Write-Count {
    $writes = (Control-Relay 'client-counts').PSObject.Properties |
        Where-Object { $_.Name -match '^/(approvals/[^/]+/(approve|reject)|(?:exec(?:-multi)?|local-exec)(?:/|\?|$)|playbooks/[^/]+/run)' }
    return [int](($writes.Value | Measure-Object -Sum).Sum)
}
function Property([string]$kind, $value) {
    $field = switch ($kind) {
        id { [System.Windows.Automation.AutomationElement]::AutomationIdProperty }
        name { [System.Windows.Automation.AutomationElement]::NameProperty }
        type { [System.Windows.Automation.AutomationElement]::ControlTypeProperty }
        pid { [System.Windows.Automation.AutomationElement]::ProcessIdProperty }
    }
    [System.Windows.Automation.PropertyCondition]::new($field,$value)
}
function Desc($scope, $condition) { $scope.FindFirst([System.Windows.Automation.TreeScope]::Descendants,$condition) }
function Ui([string]$id) { if ($win) { Desc $win (Property id $id) } }
function Label([string]$id) { $el = Ui $id; if ($el) { [string]$el.Current.Name } else { '' } }
function Visible([string]$id) { $el = Ui $id; return $el -and !$el.Current.IsOffscreen }
function Invoke-Element($el) {
    Check ($null -ne $el) 'UI automation element remains available'
    foreach ($pattern in [System.Windows.Automation.InvokePattern]::Pattern, [System.Windows.Automation.TogglePattern]::Pattern,
        [System.Windows.Automation.SelectionItemPattern]::Pattern, [System.Windows.Automation.ExpandCollapsePattern]::Pattern) {
        $value = $null
        if (!$el.TryGetCurrentPattern($pattern,[ref]$value)) { continue }
        if ($value -is [System.Windows.Automation.InvokePattern]) { $value.Invoke() }
        elseif ($value -is [System.Windows.Automation.TogglePattern]) { $value.Toggle() }
        elseif ($value -is [System.Windows.Automation.SelectionItemPattern]) { $value.Select() }
        elseif ($value.Current.ExpandCollapseState -eq 'Expanded') { $value.Collapse() }
        else { $value.Expand() }
        return
    }
    throw "No action for $($el.Current.Name)"
}
function Click([string]$id) {
    $target = @{}
    Await { $target.Node = Ui $id; $target.Node -and $target.Node.Current.IsEnabled } "enabled $id"
    Invoke-Element $target.Node
    Start-Sleep -Milliseconds 150
}
function Set-Text([string]$id, [string]$value) {
    Await {
        $edit = Ui $id
        if (!$edit) { return $false }
        $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($value)
        return $true
    } "edit $id"
}
function Top-Windows {
    $root.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition)
}
function Select-Combo([string]$id, [string]$name) {
    $target = @{}
    Await {
        $target.Node = Ui $id
        if (!$target.Node -or !$target.Node.Current.IsEnabled) { return $false }
        $target.Pattern = $target.Node.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
        $target.Pattern.Expand()
        return $true
    } "enabled combo $id"
    $combo = $target.Node
    $expander = $target.Pattern
    $type = Property type ([System.Windows.Automation.ControlType]::ListItem)
    $query = [System.Windows.Automation.AndCondition]::new($type, (Property name $name))
    function Find-Option {
        $match = Desc $combo $query
        if ($match) { return $match }
        foreach ($scope in Top-Windows | Where-Object { $_.Current.ProcessId -eq $app.Id }) {
            $match = Desc $scope $query
            if ($match) { return $match }
        }
    }
    Await {
        $option = Find-Option
        if (!$option) { return $false }
        Invoke-Element $option
        return $true
    } "combo $id / $name"
    try { $expander.Collapse() } catch {}
    Start-Sleep -Milliseconds 220
}
function Open-App {
    $script:app = [Diagnostics.Process]::Start((New-Child $exe @() $relayPort))
    Await { $app.Refresh(); $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI candidate window'
    $script:win = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    [void][B3ReviewWin]::SetForegroundWindow($app.MainWindowHandle)
    Await { Ui ApprovalsTab } 'approval rail'
}
function Close-App {
    if (!$app -or $app.HasExited) { return }
    [void]$app.CloseMainWindow()
    if (!$app.WaitForExit(5000)) {
        $confirm = Ui PrimaryButton
        if ($confirm) { Invoke-Element $confirm }
        if (!$app.WaitForExit(4000)) { $app.Kill(); $app.WaitForExit() }
    }
}
function Save-Picker([string]$destination, [switch]$Cancel) {
    Start-Sleep -Milliseconds 400
    Log "Picker request: $(Label AuditExportStatus)"
    function Find-Filename {
        # A stale shell location can display a nested warning in this fixture's own Save As.
        foreach ($warning in '位置不可用','Location is not available') {
            $notice = Desc $win (Property name $warning)
            if ($notice -and $notice.Current.ClassName -eq '#32770' -and $notice.Current.IsEnabled) {
                $ok = Desc $notice (Property id '1')
                if ($ok -and $ok.Current.IsEnabled) { Invoke-Element $ok; return $null }
            }
        }
        foreach ($scope in @($win) + @(Top-Windows | Where-Object {
            $_.Current.ProcessId -eq $app.Id -or $_.Current.ClassName -eq '#32770' -or
                $_.Current.Name -in 'Save As','另存为','保存文件'
        })) {
            $edits = $scope.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                (Property type ([System.Windows.Automation.ControlType]::Edit)))
            foreach ($field in $edits) {
                $value = $null
                if (!$field.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern,[ref]$value)) { continue }
                if ($value.Current.Value -like 'agent2ssh-audit-*' -and !$picker.Diagnosed) {
                    $picker.Diagnosed=$true
                    Log "Picker field $($field.Current.AutomationId) enabled=$($field.Current.IsEnabled) readOnly=$($value.Current.IsReadOnly) value=$($value.Current.Value)"
                }
                if (!$field.Current.IsEnabled -or $value.Current.IsReadOnly) { continue }
                # FileSavePicker may be brokered outside the WinUI process. Require its
                # specific suggested filename instead of relying on a localized window title.
                if ($value.Current.Value -eq $destination -and !$Cancel -or $value.Current.Value -match '^agent2ssh-audit-(visible|filtered)-\d{8}-\d{6}(\.(jsonl|csv))?$') {
                    $parent = $field
                    while ($parent -and $parent.Current.ClassName -ne '#32770') {
                        $parent = [System.Windows.Automation.TreeWalker]::RawViewWalker.GetParent($parent)
                    }
                    if ($parent) { return @{ Field=$field; Scope=$parent } }
                }
            }
        }
    }
    $picker = @{}
    Await {
        $picker.Dialog = Find-Filename
        if (!$picker.Dialog) { return $false }
        if (!$Cancel) {
            $value = $picker.Dialog.Field.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
            $value.SetValue($destination)
            return $value.Current.Value -eq $destination
        }
        return $true
    } 'enabled audit file picker owned by candidate'
    $dialog = $picker.Dialog
    if ($Cancel) { $dialog.Field.SetFocus(); [System.Windows.Forms.SendKeys]::SendWait('{ESC}'); return }
    $save = Desc $dialog.Scope ([System.Windows.Automation.AndCondition]::new((Property id '1'),
        (Property type ([System.Windows.Automation.ControlType]::Button))))
    if ($save) { Invoke-Element $save }
    else { $dialog.Field.SetFocus(); [System.Windows.Forms.SendKeys]::SendWait('{ENTER}') }
}
function Click-WindowsNotice([string]$alias) {
    [B3ReviewWin]::OpenNotificationCenter()
    try {
        $shellIds = @(Get-Process -Name ShellExperienceHost,ShellHost,explorer -ErrorAction SilentlyContinue).Id
        $message = "来自 $alias 的请求。点击查看审批。"
        for ($i=0; $i -lt 24; $i++) {
            foreach ($scope in Top-Windows | Where-Object { $_.Current.ProcessId -in $shellIds -and !$_.Current.IsOffscreen }) {
                $items = @($scope.FindAll([System.Windows.Automation.TreeScope]::Descendants,(Property name $message)) |
                    Where-Object { !$_.Current.IsOffscreen })
                Check ($items.Count -lt 2) "duplicate Windows notifications for $alias"
                if ($items.Count -eq 1) {
                    $rect = $items[0].Current.BoundingRectangle
                    [B3ReviewWin]::Click([int]($rect.X + $rect.Width / 2),[int]($rect.Y + $rect.Height / 2))
                    return $true
                }
            }
            Start-Sleep -Milliseconds 180
        }
        return $false
    } finally { [System.Windows.Forms.SendKeys]::SendWait('{ESC}') }
}
function Verify-Export([string]$button, [string]$file, [string]$format, $expectedRows) {
    Click $button
    Save-Picker $file
    Await { (Test-Path -LiteralPath $file) -and (Label AuditExportStatus) -like '*已导出 2 条*' } "saved $format $file"
    $records = if ($format -eq 'csv') { Import-Csv -LiteralPath $file }
        else { Get-Content -LiteralPath $file | ForEach-Object { ConvertFrom-Json $_ } }
    Check (@($records).Count -eq 2 -and @($records | Where-Object { $_.id -notin $expectedRows.id }).Count -eq 0) "exported IDs and record count ($file)"
}

try {
    $sshPort = New-Port
    $daemonPort = New-Port
    if ($Container) {
        $docker = (Get-Command docker.exe -ErrorAction Stop).Source
        $image = 'agent2ssh-windows-sshd:local'
        & $docker image inspect $image *> $null
        if ($LASTEXITCODE -ne 0) {
            & $docker build -f "$PSScriptRoot/fixture-sshd.Dockerfile" -t $image $PSScriptRoot | Out-Host
            Check ($LASTEXITCODE -eq 0) 'build isolated OpenSSH image'
        }
        $ssh = New-Child $docker @('run','--rm','-i','--name',$containerName,'--publish',
            ('127.0.0.1:{0}:{0}' -f $sshPort),'-e','A2S_FIXTURE_LISTEN=0.0.0.0',$image,"$sshPort",'/tmp/fixture-client')
    } else {
        $wslArgs = @('-d',$WslDistribution)
        if ($WslUser) { $wslArgs += @('-u',$WslUser) }
        Check ((& wsl.exe @wslArgs --exec id -u) -notmatch '^0\s*$') 'WSL fixture requires an unprivileged user (specify -WslUser or use -Container)'
        $keyLinux = ((& wsl.exe @wslArgs --exec wslpath -a ($key.Replace('\','/'))) -join '').Trim()
        Check ($LASTEXITCODE -eq 0 -and $keyLinux.StartsWith('/')) 'resolve WSL fixture key path'
        $ssh = New-Child 'wsl.exe' ($wslArgs + @('--exec','bash','./fixture-sshd.sh',"$sshPort",$keyLinux))
    }
    $ssh.RedirectStandardInput = $ssh.RedirectStandardOutput = $true
    $fixture = [Diagnostics.Process]::Start($ssh)
    $greeting = $fixture.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(30)).GetAwaiter().GetResult()
    Check ($greeting -match '^READY (.+)$') "isolated OpenSSH ready ($greeting)"
    $sshUser = $greeting.Substring(6)
    if ($Container) {
        & $docker cp ('{0}:/tmp/fixture-client' -f $containerName) $key
        Check ($LASTEXITCODE -eq 0) 'copy fixture key'
    }
    $hosts = @(@($hostA,$hostB) | ForEach-Object { @{name=$_;host='127.0.0.1';user=$sshUser;port=$sshPort;key_path=$key} })
    @{schema_version=1;hosts=$hosts} | ConvertTo-Json -Depth 6 | Set-Content -Encoding utf8 -LiteralPath (Join-Path $cfg 'hosts.json')
    @'
[[policies]]
name = "B3 WA05 isolated approvals"
hosts = ["b3-review","b3-review-next"]
command_pattern = "*B3_REVIEW_ASK*"
requires_approval = true
ttl_secs = 120
'@ | Set-Content -LiteralPath (Join-Path $cfg 'approval_policies.toml')
    @'
default_source_max_sessions = 8
default_source_per_minute = 250
default_host_per_minute = 250
default_tag_per_minute = 250
'@ | Set-Content -LiteralPath (Join-Path $cfg 'execution_limits.toml')
    Daemon start
    $started = $true
    $http = [Net.Http.HttpClientHandler]::new()
    $http.UseProxy = $false
    $admin = [Net.Http.HttpClient]::new($http)
    $admin.BaseAddress = "http://127.0.0.1:$daemonPort/"
    $admin.Timeout = [TimeSpan]::FromSeconds(135)
    Await { try { (Api health).ok } catch [Net.Http.HttpRequestException] { $false } } 'daemon health'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $cfg 'daemon.token')).Trim()
    $admin.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$token)

    $since = [datetimeoffset]::UtcNow.AddSeconds(-3)
    $term = 'older 中文 +&'
    $decided = foreach ($i in 1..24) {
        $cmd = "echo B3_REVIEW_ASK_$i"
        $why = if ($i -le 2) { $term } else { "approval history $i" }
        $job = Start-Exec $hostA $cmd $why
        $id = Pending $cmd
        $approved = $i -le 2
        Decide $id $(if ($approved) { 'approve' } else { 'reject' })
        Check-Exec $job $approved $(if ($approved) { "B3_REVIEW_ASK_$i" } else { '' })
        $id
    }
    foreach ($i in 1..64) { Check-Exec (Start-Exec $hostA "echo B3_REVIEW_FILL_$i") $true "B3_REVIEW_FILL_$i" }
    $until = [datetimeoffset]::UtcNow.AddSeconds(3)
    $older = @(Api ('audit?host={0}&search={1}&decision=approved&limit=50' -f $hostA,[Uri]::EscapeDataString($term)))
    $baseline = @(Api "audit?host=$hostA&limit=250")
    Check ($baseline.Count -gt 60 -and $older.Count -eq 2) 'real daemon has 60+ SSH audit rows and two older matches'
    Check (@($baseline | Select-Object -First 60 | Where-Object { $_.id -in $older.id }).Count -eq 0) 'older matches lie beyond first 60'
    $baseline | ConvertTo-Json -Depth 14 | Set-Content -Encoding utf8 -LiteralPath (Join-Path $out 'daemon-audit.json')
    Log "PASS real daemon/OpenSSH: $($decided.Count) decisions, $($baseline.Count) audit rows, older IDs $($older.id -join ', ')"
    if ($FixtureOnly) { return }

    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class B3ReviewWin {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
    public static void OpenNotificationCenter() {
        keybd_event(0x5B, 0, 0, UIntPtr.Zero);
        keybd_event(0x4E, 0, 0, UIntPtr.Zero);
        keybd_event(0x4E, 0, 2, UIntPtr.Zero);
        keybd_event(0x5B, 0, 2, UIntPtr.Zero);
    }
    public static void Click(int x, int y) {
        SetCursorPos(x,y);
        mouse_event(2,0,0,0,UIntPtr.Zero);
        mouse_event(4,0,0,0,UIntPtr.Zero);
    }
}
'@
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $python = (Get-Command python.exe -ErrorAction Stop).Source
    $relay = [Diagnostics.Process]::Start((New-Child $python @("$PSScriptRoot/b3-review-relay.py","$daemonPort",$portFile,$traceFile)))
    Await { Test-Path -LiteralPath $portFile } 'SSE/audit trace relay'
    $relayPort = [int](Get-Content -Raw -LiteralPath $portFile)
    Open-App
    Click ApprovalsTab
    Await { (Label ReviewConnectionStatus) -like '*事件流在线*' } 'approval console online'
    Await { (Label ApprovalHistoryScope) -like '*24 / 24*' } '24 retained decisions'
    Set-Text ApprovalLocateId $decided[0]
    Click ApprovalLocate
    Await { (Label ApprovalLocateStatus) -like "已定位*$($decided[0])*" -and (Label "Decision-$($decided[0])") -eq '已批准' } 'oldest card exact ID'
    Click ApprovalHistoryToday
    $today = @(Api approvals | Where-Object { ([datetimeoffset]$_.requested_at).LocalDateTime.Date -eq [datetime]::Today }).Count
    Await { (Label ApprovalHistoryScope) -like "*今日*$today / $today*" } 'today count follows local date'
    Set-Text ApprovalLocateId ([guid]::NewGuid().ToString('D'))
    Click ApprovalLocate
    Await { (Label ApprovalLocateStatus) -like '*当前快照没有请求*' } 'missing exact approval feedback'
    Log 'PASS WinUI recent/today history, oldest decision and missing exact-ID location'

    Click ApprovalNotifications
    Await { (Label SystemApprovalNotificationStatus) -like '*已关闭*' } 'system notification default off'
    Click SystemApprovalNotifications
    Await {
        $prefs = Join-Path $layout 'approval-notifications.txt'
        (Test-Path -LiteralPath $prefs) -and (Get-Content -Raw -LiteralPath $prefs) -eq 'enabled'
    } 'system notification opt-in persisted'
    $notificationState = Label SystemApprovalNotificationStatus
    Log "Windows notification capability: $notificationState"
    Click CloseReviewSidebar
    $writes = Write-Count
    $jobA = Start-Exec $hostA 'echo B3_REVIEW_ASK_live'
    $idA = Pending 'echo B3_REVIEW_ASK_live'
    Await { Visible AttentionBar } 'new approval brings in-window attention'
    Check (!(Label AttentionDetail).Contains('B3_REVIEW_ASK_live')) 'notification hides command'
    Click AttentionActivityOpen
    Await { (Label ActivityLocateStatus) -like '已定位事件*' } 'attention locates related SSE event'
    Check ((Label DaemonActivity).Contains($idA)) 'visible event has exact approval ID'
    $eventId = (Label ActivityLocateStatus).Split()[-1]
    Click "EventApproval-$eventId"
    Await { (Label ApprovalLocateStatus) -like "已定位*$idA*" } 'SSE event locates exact approval card'
    Click CloseReviewSidebar
    [void](Control-Relay 'cut')
    Await { (Label ActivityConnectionStatus) -like '*事件流中断*' } 'SSE gap'
    Decide $idA reject
    Check-Exec $jobA $false
    $jobB = Start-Exec $hostB 'echo B3_REVIEW_ASK_replace'
    $idB = Pending 'echo B3_REVIEW_ASK_replace'
    Check (@(Api approvals | Where-Object status -eq pending).Count -eq 1) 'pending count left at one with a new ID'
    Await { Visible AttentionBar } 'replacement ID discovered through polling'
    if ($notificationState -like '*系统通知已启用*') {
        if (Click-WindowsNotice $hostB) {
            Await { (Label ApprovalLocateStatus) -like "已定位*$idB*" } 'Windows notification exact ID location'
            $nativeClicked = $true
            Log "PASS real Windows shell notification and click for $idB"
        } else { Log 'UNVERIFIED Windows shell notification/click; shell entry was not observable' }
    } else { Log "FALLBACK real Windows notification unavailable in this session. $notificationState" }
    if (Visible AttentionBar) {
        Click AttentionOpen
        Await { (Label ApprovalLocateStatus) -like "已定位*$idB*" } 'in-window attention exact replacement ID'
    }
    Check ((Api approvals | Where-Object id -eq $idB).status -eq 'pending' -and (Write-Count) -eq $writes) 'location performed zero approval or execution writes'
    Click CloseReviewSidebar
    [void](Control-Relay 'restore')
    Await { (Label ActivityConnectionStatus) -like '*事件流在线*' } 'SSE recovery'
    Click ReviewRefresh
    Start-Sleep -Milliseconds 750
    Check (!(Visible AttentionBar)) 'SSE reconnect and refresh did not duplicate attention'
    Decide $idB reject
    Check-Exec $jobB $false
    Log 'PASS WinUI same-count ID replacement, SSE gap/recovery and read-only attention routes'

    Click ActivityTab
    Await { Desc $win (Property name '审计') } 'audit pivot'
    Invoke-Element (Desc $win (Property name '审计'))
    Await { Ui AuditHost } 'audit filters'
    Set-Text AuditHost $hostA
    Set-Text AuditSince ($since.ToString('O'))
    Set-Text AuditUntil ($until.ToString('O'))
    Select-Combo AuditSource $older[0].source
    Select-Combo AuditDecision approved
    Set-Text AuditSearch $term
    Await { (Label AuditStatus) -like 'b3-review*显示 2 条*' -and (Ui "AuditSelect-$($older[0].id)") -and (Ui "AuditSelect-$($older[1].id)") } 'server-first UI query finds older two records'
    $query = Trace | Where-Object { $_.route -eq '/audit' -and $_.query.search -contains $term } | Select-Object -Last 1
    Check ($query.query.host -contains $hostA -and $query.query.agent -contains $older[0].source -and
        $query.query.decision -contains 'approved' -and $query.query.limit -contains '50' -and
        [datetimeoffset]$query.query.since[0] -eq $since -and [datetimeoffset]$query.query.until[0] -eq $until) 'daemon-first HTTP conditions and bounds'
    Click AuditChartsExpander
    Await { (Label AuditChartScope) -like '2 条可见记录*' } 'chart scope matches list'
    Click AuditChartsExpander
    foreach ($row in $older) { Click "AuditSelect-$($row.id)" }
    $savedClipboard = [System.Windows.Forms.Clipboard]::GetDataObject()
    Click AuditCopySelection
    $clipboardChanged = $true
    Await { (Label AuditExportStatus) -like '*已复制 2 条*' } 'multi-selected JSON copied'
    $copied = ConvertFrom-Json ([System.Windows.Forms.Clipboard]::GetText())
    Check (@($copied).Count -eq 2 -and @($copied | Where-Object { $_.id -notin $older.id }).Count -eq 0) 'clipboard JSON IDs match'
    Log 'PASS old audit IDs, server HTTP filters, chart sample and multi-selection JSON'

    Select-Combo AuditResult '执行成功'
    Check (!(Ui AuditExportServer).Current.IsEnabled) 'client-only result disables server export'
    Verify-Export AuditExportVisible (Join-Path $out 'visible.jsonl') jsonl $older
    Select-Combo AuditResult '全部结果'
    Select-Combo AuditFormat CSV
    Verify-Export AuditExportServer (Join-Path $out 'server.csv') csv $older
    $export = Trace | Where-Object { $_.route -eq '/audit/export' } | Select-Object -Last 1
    foreach ($field in 'host','agent','decision','search','since','until','limit') {
        Check ($export.query.$field[0] -ceq $query.query.$field[0]) "server export preserves $field"
    }
    Check ($export.query.format -contains 'csv') 'CSV server format'
    Select-Combo AuditFormat JSONL
    Verify-Export AuditExportServer (Join-Path $out 'server.jsonl') jsonl $older
    Log 'PASS actual local JSONL and daemon JSONL/CSV save files agree on IDs, counts and scope'
    foreach ($code in 403,404) {
        Fault '/audit/export' $term $code
        $dest = Join-Path $out "must-not-write-$code.jsonl"
        Click AuditExportServer
        Save-Picker $dest
        $message = if ($code -eq 403) { '*没有服务端审计导出权限*' } else { '*不提供审计导出接口*' }
        Await { (Label AuditExportStatus) -like $message } "injected export denial / old route ($code)"
        Check (!(Test-Path -LiteralPath $dest)) "no file on HTTP $code"
    }
    Click AuditExportServer
    Save-Picker '' -Cancel
    Await { (Label AuditExportStatus) -like '*已取消保存*' } 'canceled save picker'
    Fault '/audit' $term 200 3000
    Click AuditRefresh
    Click AuditCancel
    Await { (Label AuditStatus) -like '*已取消审计查询*' } 'canceled read'
    Select-Combo AuditDecision '全部决定'
    Fault '/audit' $term 200 2500
    Click AuditRefresh
    Set-Text AuditSearch $baseline[0].command
    Await { (Label AuditStatus) -like '*显示 1 条*' -and (Ui "AuditSelect-$($baseline[0].id)") } 'new audit results before delayed old query'
    Start-Sleep -Milliseconds 2700
    Check ((Ui "AuditSelect-$($baseline[0].id)") -and !(Ui "AuditSelect-$($older[0].id)")) 'late old response discarded'
    Set-Text AuditSearch 'no-result-isolated-b3-review'
    Await { (Label AuditStatus) -like '*没有匹配的审计记录*' } 'empty result feedback'
    Check ((Write-Count) -eq $writes) 'all navigation, queries and exports performed zero decisions or execution'
    Log 'PASS injected errors, canceled picker/query, stale response and empty state; zero product writes'

    Close-App
    Open-App
    Click ApprovalsTab
    Click ApprovalNotifications
    Check ((Ui SystemApprovalNotifications).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -eq 'On') 'notification opt-in restored after restart'
    Log 'PASS application notification preference persisted through restart'
    if ($RequireSystemNotification) { Check $nativeClicked 'real Windows notification and click required' }
    Log "DONE WA05 evidence $out"
} catch {
    Log "FAIL $($_.Exception.Message)"
    Log $_.ScriptStackTrace
    throw
} finally {
    if ($app) { Close-App }
    if ($clipboardChanged) {
        try {
            if ($savedClipboard) { [System.Windows.Forms.Clipboard]::SetDataObject($savedClipboard) }
            else { [System.Windows.Forms.Clipboard]::Clear() }
        } catch { Write-Warning 'Could not restore the prior clipboard' }
    }
    if ($relay -and !$relay.HasExited) { $relay.Kill(); $relay.WaitForExit() }
    if ($admin) { $admin.Dispose() }
    if ($started) { try { Daemon stop } catch { Write-Warning $_ } }
    if ($fixture) {
        try {
            $fixture.StandardInput.Close()
            if (!$fixture.WaitForExit(5000)) { $fixture.Kill() }
        } finally { $fixture.Dispose() }
    }
    if ($Container -and $docker) { & $docker rm -f $containerName *> $null }
    foreach ($path in $key,(Join-Path $cfg 'daemon.token')) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
}
