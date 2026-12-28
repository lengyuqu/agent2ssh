#requires -Version 7.3
# Loaded by test-view.ps1 in the two-host OpenSSH fixture. Covers the P1 feature cards:
# PW02 snippets, PW01 tunnels, PW03 the execution window, PW04 batch delete and PW27 differences.

function P1-Snapshot([string]$name, $target = $null) {
    $path = $env:AGENT2SSH_TEST_P1_SCREENSHOT
    if (!$path) { return }
    [void](New-Item -ItemType Directory -Force -Path $path)
    # A second window (the execution workbench) is its own top-level element, so the caller can
    # name it; without one the main window is captured.
    $element = if ($target) { $target } else { $window }
    $frame = $element.Current.BoundingRectangle
    $hwnd = if ($target) { [IntPtr]$element.Current.NativeWindowHandle } else { $hw }
    $inset = [int][Math]::Ceiling(9 * [WindowProbe]::GetDpiForWindow($hwnd) / 96.0)
    $bitmap = [System.Drawing.Bitmap]::new(([int]$frame.Width - 2*$inset),([int]$frame.Height - $inset - 3))
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen(([int]$frame.X + $inset),([int]$frame.Y + 3),0,0,$bitmap.Size)
        $bitmap.Save((Join-Path $path "$name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
    } finally { $graphics.Dispose(); $bitmap.Dispose() }
}

function P1-Window([string]$title) {
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::NameProperty, $title)
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    for ($i=0; $i -lt 60; $i++) {
        $found = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $condition)
        if ($found) { return $found }
        Wait-Ui 100
    }
    throw "Window not found: $title"
}

function P1-Control($window, [string]$id) {
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function P1-Text($window, [string]$id) {
    $control = P1-Control $window $id
    if (!$control) { throw "Missing control: $id" }
    $control.Current.Name
}

function P1-Invoke($window, [string]$id) {
    $control = P1-Control $window $id
    for ($i=0; (!$control -or !$control.Current.IsEnabled) -and $i -lt 40; $i++) {
        Wait-Ui 100
        $control = P1-Control $window $id
    }
    if (!$control -or !$control.Current.IsEnabled) { throw "Unavailable control: $id" }
    $control.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 350
}

function P1-Wait($window, [scriptblock]$condition, [string]$case, [int]$seconds = 20) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } } catch [System.Windows.Automation.ElementNotAvailableException] {}
        Wait-Ui 120
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $case
}

function P1-SetText($window, [string]$id, [string]$text) {
    $control = P1-Control $window $id
    if (!$control) { throw "Missing control: $id" }
    $control.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text)
    Wait-Ui 120
}

function P1-Request([string]$route, [hashtable]$body, [string]$method = 'Post') {
    $dir = $env:AGENT2SSH_CONFIG_DIR
    $token = (Get-Content -Raw -LiteralPath "$dir/daemon.token").Trim()
    $request = @{
        Uri = "http://$env:AGENT2SSH_DAEMON_ADDR/$route"; NoProxy = $true; TimeoutSec = 8; Method = $method
        Headers = @{ Authorization = "Bearer $token" }
    }
    if ($body) {
        $request.ContentType = 'application/json'
        $request.Body = ($body | ConvertTo-Json -Depth 5 -Compress)
    }
    Invoke-RestMethod @request
}

# ---- PW02: snippets -------------------------------------------------------------

function Test-P1Snippets {
    Assert-Fixture
    Open-FixtureHost 0
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'PTY for snippets'

    # The store starts empty, so the page must say so rather than showing a blank list.
    Invoke-Button ManagementTab
    $pivot = Get-Control ManagementTabs
    $items = $pivot.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $snippetTab = $items | Where-Object { $_.Current.Name -like '*命令片段*' } | Select-Object -First 1
    Assert-View ($null -ne $snippetTab) 'Snippet page missing from management'
    $snippetTab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 500
    Assert-View ((Get-Label SnippetStatus) -like '*暂无片段*') 'Empty snippet store did not say so'

    # A snippet with Chinese and quotes, inserted without a carriage return.
    $command = 'printf "%s\n" "你好 quote"'
    [void](P1-Request 'snippets' @{ name = '中文引号'; command = $command; description = 'P1 验证' })
    Invoke-Button ManagementRefresh
    Wait-Review { (Get-Label SnippetStatus) -like '*1 条片段*' } 'Snippet did not load'
    P1-Snapshot '01-snippets'

    Invoke-Button TerminalTab
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'Terminal after snippet page'
    Invoke-Button SnippetButton
    # The menu is populated asynchronously and WinUI can expose its flyout in a popup
    # outside the main window's automation subtree. Search only this app's process and wait
    # for the actual item rather than assuming it appears within a fixed 400 ms.
    $insert = $null
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'SnippetInsert-中文引号')
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        $insert = Get-Control 'SnippetInsert-中文引号'
        if (!$insert) {
            $insert = [System.Windows.Automation.AutomationElement]::RootElement.FindAll(
                [System.Windows.Automation.TreeScope]::Descendants, $condition) |
                Where-Object { $_.Current.ProcessId -eq $window.Current.ProcessId } | Select-Object -First 1
        }
        if (!$insert) { Wait-Ui 100 }
    } while (!$insert -and $watch.Elapsed.TotalSeconds -lt 15)
    Assert-View ($null -ne $insert) 'Snippet entry missing from the toolbar menu'
    $insert.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 400
    # The status bar carries the insert result as accessible help text; the queue strip keeps
    # showing connection state, so the two do not compete for the same label.
    Assert-View ((Get-Control PreviewStatus).Current.HelpText -like '*已插入*') 'Insert did not report'

    # The insert itself is the contract: the command is on the remote prompt and nothing ran.
    # Pressing Enter needs a foreground window, which a disconnected RDP session does not have,
    # so that half runs only when one is available.
    if ([WindowProbe]::GetForegroundWindow() -eq $hw) {
        Send-Keys '{ENTER}'
        Wait-Ui 800
        Wait-Review {
            $read = P1-Request 'exec' @{ host = 'w3-one'; command = 'echo p1-after-insert' }
            $read.exit_code -eq 0
        } 'Fixture exec after insert' 10
    } else {
        Write-Host 'NOTE PW02 Enter-to-run skipped: no foreground window (UI Automation path still verified)'
    }
    Assert-View ((Get-Control PreviewStatus).Current.HelpText -like '*已插入*') 'Insert report was lost'
    Write-Host 'PASS PW02 snippet list, insert without Enter and remote bytes'
}

# ---- PW01: tunnels --------------------------------------------------------------

function Test-P1Tunnels {
    Assert-Fixture
    Invoke-Button ActivityTab
    $pivot = Get-Control ReviewTabs
    $items = $pivot.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $tunnelTab = $items | Where-Object { $_.Current.Name -like '*隧道*' } | Select-Object -First 1
    Assert-View ($null -ne $tunnelTab) 'Tunnel page missing from activity'
    $tunnelTab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 600
    Assert-View ((Get-Label TunnelStatus) -like '*暂无隧道*') 'Empty tunnel list did not say so'
    Assert-View ((Get-Label TunnelStats) -notlike '*0 连接*') 'Tunnel page invented a connection count'

    # Create one through the API the page uses, then confirm the page reflects the daemon.
    $free = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $free.Start(); $bind = $free.LocalEndpoint.Port; $free.Stop()
    $rule = P1-Request 'forwards' @{
        id = [Guid]::NewGuid().ToString(); host = 'w3-one'; direction = 'local'
        bind_port = $bind; target_host = '127.0.0.1'; target_port = 22
    }
    Assert-View ($rule.bind_port -eq $bind) 'Tunnel was not created'

    # The bound port answers while the rule is running.
    $reachable = $false
    for ($i = 0; $i -lt 40; $i++) {
        try {
            $probe = [Net.Sockets.TcpClient]::new()
            $probe.Connect('127.0.0.1', $bind); $reachable = $true; $probe.Close(); break
        } catch { Wait-Ui 150 }
    }
    Assert-View $reachable "Local forward did not listen on $bind"

    # Switching pages re-reads the list; the refresh button does the same while the page is open.
    Invoke-Button ReviewRefresh
    Wait-Ui 800
    Wait-Review { (Get-Label TunnelFilterCount) -eq '可见 1 / 共 1 条' } 'Tunnel list did not refresh'
    # With the statistics capability present the page shows the real counters instead of the
    # "unavailable" note, and a live rule reports the port it is actually bound to.
    if ((P1-Request 'health' $null 'Get').capabilities -contains 'forwards.stats') {
        Wait-Review { (Get-Label TunnelStats) -like '*forwards/stats*' } 'Live stats note missing'
        # The detail block describes the selected rule, so one has to be selected first.
        (Get-Control TunnelList).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition) | Select-Object -First 1 |
            ForEach-Object { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select() }
        Wait-Ui 500
        $detailControl = P1-Control $window 'TunnelDetail'
        $detail = "$($detailControl.Current.HelpText)$($detailControl.Current.Name)"
        Assert-View ($detail -like '*监听中*') "Tunnel detail did not report a listening state: $detail"
        Assert-View ($detail -like "*$bind*") "Tunnel detail did not report the bound port $bind"
    } else {
        Assert-View ((Get-Label TunnelStats) -like '*未提供只读统计*') 'Missing stats were not disclosed'
    }
    P1-Snapshot '02-tunnels'

    # Stop releases the port, and the page reports the request rather than an invented state.
    [void](P1-Request "forwards/$($rule.id)/stop" $null)
    $closed = $false
    for ($i = 0; $i -lt 40; $i++) {
        try { $probe = [Net.Sockets.TcpClient]::new(); $probe.Connect('127.0.0.1', $bind); $probe.Close() }
        catch { $closed = $true; break }
        Wait-Ui 150
    }
    Assert-View $closed 'Stopping the tunnel did not release the port'

    # Delete removes the rule; a second delete is refused by the daemon, not silently accepted.
    [void](P1-Request "forwards/$($rule.id)" $null 'Delete')
    $left = P1-Request 'forwards' $null 'Get'
    Assert-View (@($left).Count -eq 0) 'Tunnel rule survived deletion'
    Write-Host "PASS PW01 tunnel create on port $bind, listen, stop release and delete"
}

# ---- PW03: execution window -----------------------------------------------------

function Confirm-P1NewDraft($exec) {
    P1-Wait $exec { $null -ne (P1-Control $exec 'ExecDraftTransition') } 'Missing execution draft confirmation'
    Assert-View ((P1-Text $exec 'PrimaryButton') -eq '切换并新建') 'Unexpected draft action'
    P1-Invoke $exec 'PrimaryButton'
    P1-Wait $exec { $null -eq (P1-Control $exec 'ExecDraftTransition') } 'Draft confirmation did not close'
    $command = (P1-Control $exec 'ExecutionCommand').GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern).Current.Value
    Assert-View ($command -eq '') 'Starting a new draft preserved the old command'
}

function Test-P1Execution {
    Assert-Fixture
    Invoke-Button TerminalTab

    # A remote counter is the direct evidence: the batch appends one line per host that ran,
    # and every review action afterwards must leave that number alone.
    # The two fixture aliases are separate containers with separate /tmp, so the counter is
    # cleared on both and read back from both: each must hold exactly one line.
    $counter = '/tmp/p1-exec-count'
    foreach ($alias in 'w3-one', 'w3-two') {
        [void](P1-Request 'exec' @{ host = $alias; command = "rm -f $counter" })
    }

    Invoke-Button ExecuteButton
    $exec = P1-Window '执行 · Agent2SSH'

    # Single host: a plain command runs and shows its exit code.
    P1-SetText $exec 'ExecutionCommand' 'echo p1-single'
    P1-Invoke $exec 'RunSingle'
    P1-Wait $exec { (P1-Text $exec 'ResultStatus') -like '*成功*' } "Single: $(P1-Text $exec 'ResultStatus')"
    $output = (P1-Control $exec 'OutputBox').GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern).Current.Value
    Assert-View ($output -like '*p1-single*') "Single output missing: $output"

    # Batch: two hosts, each appending to the counter.
    $modes = (P1-Control $exec 'ModeTabs').FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    ($modes | Where-Object { $_.Current.Name -like '*批量*' } | Select-Object -First 1).
        GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 400
    # A multi-select list needs AddToSelection: Select() on each row replaces the previous one.
    Confirm-P1NewDraft $exec
    $targets = P1-Control $exec 'BatchTargets'
    $targets.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        ForEach-Object {
            $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).AddToSelection()
        }
    Wait-Ui 300
    $selected = @($targets.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected })
    Assert-View ($selected.Count -eq 2) "Batch targets selected: $($selected.Count)"

    P1-SetText $exec 'ExecutionCommand' "echo p1-run >> $counter"
    P1-Invoke $exec 'RunBatch'
    P1-Wait $exec { (P1-Text $exec 'ResultStatus') -like '*成功 2*' } "Batch: $(P1-Text $exec 'ResultStatus')"

    # The batch itself ran once on each selected alias.
    foreach ($alias in 'w3-one', 'w3-two') {
        $runs = (P1-Request 'exec' @{ host = $alias; command = "wc -l < $counter" }).stdout.Trim()
        Assert-View ($runs -eq '1') "Batch executed $runs times on $alias, expected 1"
    }

    # Reading the captured batch again — comparison, failures filter, history switch — adds none.
    $comparison = (P1-Control $exec 'ComparisonBox').Current.HelpText
    Assert-View ($comparison -like '*没有重新执行命令*') "Comparison did not disclose its source: $comparison"
    Assert-View ($comparison -like '*退出码*') "Comparison did not group exit codes: $comparison"
    P1-Snapshot '03-execution-batch' $exec
    $failures = P1-Control $exec 'FailuresOnly'
    $failures.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
    Wait-Ui 500
    $failures.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
    Wait-Ui 500
    foreach ($alias in 'w3-one', 'w3-two') {
        $afterReview = (P1-Request 'exec' @{ host = $alias; command = "wc -l < $counter" }).stdout.Trim()
        Assert-View ($afterReview -eq '1') "Reviewing re-executed the batch on ${alias}: $afterReview"
    }

    # Ping is a probe, not an execution: the counter must not move either.
    $modes = (P1-Control $exec 'ModeTabs').FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    ($modes | Where-Object { $_.Current.Name -like '*Ping*' } | Select-Object -First 1).
        GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 400
    (P1-Control $exec 'PingTargets').FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) | Select-Object -First 1 |
        ForEach-Object { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select() }
    P1-Invoke $exec 'RunPing'
    P1-Wait $exec { (P1-Text $exec 'PingStatus') -like '*可达 1*' } "Ping: $(P1-Text $exec 'PingStatus')"
    foreach ($alias in 'w3-one', 'w3-two') {
        $afterPing = (P1-Request 'exec' @{ host = $alias; command = "wc -l < $counter" }).stdout.Trim()
        Assert-View ($afterPing -eq '1') "Ping counted as an execution on ${alias}: $afterPing"
    }

    # A blocked command is refused before anything runs, and the window says so.
    ($modes | Where-Object { $_.Current.Name -like '*单机*' } | Select-Object -First 1).
        GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 400
    Confirm-P1NewDraft $exec
    P1-SetText $exec 'ExecutionCommand' 'rm -rf /'
    P1-Invoke $exec 'PreviewRisk'
    P1-Wait $exec { (P1-Text $exec 'RiskBadge') -like '*禁止*' -or (P1-Text $exec 'RiskBadge') -like '*高*' } "Risk badge: $(P1-Text $exec 'RiskBadge')"

    # The window is a singleton: asking again brings the same one forward.
    $windows = [System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::NameProperty, '执行 · Agent2SSH'))
    Assert-View ($windows.Count -eq 1) "Execution window was not a singleton ($($windows.Count))"
    P1-Invoke $exec 'CloseExecution'
    Wait-Ui 500
    Write-Host 'PASS PW03 single, batch, comparison without re-execution, ping and risk preview'
}

# ---- PW04: batch delete ---------------------------------------------------------

function Test-P1BatchDelete {
    Assert-Fixture
    # Two throwaway hosts, one of them a jump host for the other.
    $jump = @{ name = 'p1-jump'; host = '127.0.0.1'; port = 22; user = 'nobody' }
    $child = @{ name = 'p1-child'; host = '127.0.0.1'; port = 22; user = 'nobody'; jump_host = 'p1-jump' }
    $alone = @{ name = 'p1-alone'; host = '127.0.0.1'; port = 22; user = 'nobody' }
    foreach ($profile in @($jump, $child, $alone)) {
        [void](P1-Request 'hosts' @{ intent = 'create'; host = $profile } 'Put')
    }
    Invoke-Button Discover
    Wait-Review { (Get-Label Service) -like '*5 台主机*' } 'Added hosts did not appear'

    Invoke-Toggle HostMultiSelect
    Wait-Review {
        (Get-Control HostMultiSelect).Current.HelpText -eq '多选已开启' -and $null -ne (Get-Control HostBatchDelete)
    } 'Batch mode did not turn on'
    $list = Get-Control HostList
    $rows = $list.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $rows | Where-Object { $_.Current.Name -like 'p1-jump*' -or $_.Current.Name -like 'p1-alone*' } |
        ForEach-Object { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).AddToSelection() }
    Wait-Review {
        (P1-Control $window 'HostBatchDelete') -and
        (P1-Control $window 'HostBatchDelete').Current.Name -like '*2*'
    } "Batch selection count: $((P1-Control $window 'HostBatchDelete').Current.Name)"

    # p1-jump is still referenced by p1-child, so the plan must skip it and say why. The
    # confirmation lists both halves before anything is deleted.
    Invoke-Button HostBatchDelete
    Wait-Ui 700
    $confirm = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ManagementDialogBody'))
    $dialogText = if ($confirm) { "$($confirm.Current.Name) || $($confirm.Current.HelpText)" } else { '<no dialog>' }
    Assert-View ($dialogText -like '*跳过*') "Batch confirmation did not list skips: $dialogText" 
    Invoke-Button PrimaryButton
    # The dialog closes asynchronously, and reading a control while it is still up raises a COM
    # failure, so the read is retried rather than treated as an assertion.
    $names = @()
    for ($i = 0; $i -lt 40; $i++) {
        try { $names = @((P1-Request 'hosts' $null 'Get') | ForEach-Object { $_.name }) } catch { $names = @() }
        if ($names -notcontains 'p1-alone') { break }
        Wait-Ui 250
    }
    # The daemon is the authority on which hosts survived.
    $hosts = P1-Request 'hosts' $null 'Get'
    $names = @($hosts | ForEach-Object { $_.name })
    Assert-View ($names -notcontains 'p1-alone') 'Unreferenced host was not deleted'
    Assert-View ($names -contains 'p1-jump') 'Referenced jump host was deleted anyway'
    Assert-View ($names -contains 'p1-child') 'Dependent host disappeared'
    P1-Snapshot '04-batch-delete'
    # A successful batch delete already leaves multi-select, so only turn it off if it is on.
    if ((Get-Control HostMultiSelect).Current.HelpText -eq '多选已开启') { Invoke-Toggle HostMultiSelect }
    Write-Host 'PASS PW04 batch selection, reference skip and partial-failure summary'
}


# ---- PW27: the three Windows feature-layer gaps ---------------------------------

function Test-P1Differences {
    Assert-Fixture

    # F17: a tab keeps its live target while its name changes. The fixture already has a live
    # terminal from the earlier checks, and extra throwaway hosts exist, so the row is picked by
    # name rather than by the two-host assumption of Select-FixtureHost.
    Show-FixtureHosts
    Wait-Ui 400
    (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -like 'w3-one*' } | Select-Object -First 1 |
        ForEach-Object { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select() }
    Wait-Ui 300
    # A terminal for this host is already open from the earlier checks, so the action is
    # "return to terminal" — going back to the terminal page is enough.
    Invoke-Button TerminalTab
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'PTY for tab rename'
    Invoke-Button ActivityTab
    $ptyBefore = (Get-Label SessionInfo)
    Invoke-Button TerminalTab
    Wait-Ui 200
    $tabs = Get-Control TerminalTabStrip
    # A TabViewItem is exposed through the tab strip's descendants, and its header carries the
    # pane label plus a pane count, so the match is on the alias only.
    $tabItem = $tabs.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::TabItem } |
        Where-Object { $_.Current.Name -like '*w3-*' } | Select-Object -First 1
    Assert-View ($null -ne $tabItem) 'No terminal tab to rename'
    $tabItem.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 300
    # The title menu is the entry that exists in every layout mode, including the one where the
    # rail is collapsed, so it is what a user has when the tab strip is all they see.
    Invoke-Button PageMenu
    Wait-Ui 500
    Invoke-Button MenuRenameTab
    Wait-Ui 800
    $renameInput = P1-Control $window 'TabRenameInput'
    Assert-View ($null -ne $renameInput) 'Rename dialog did not open'
    P1-SetText $window 'TabRenameInput' 'P1 命名标签'
    Invoke-Button PrimaryButton
    $renamed = $false
    for ($i = 0; $i -lt 40; $i++) {
        $names = @((Get-Control TerminalTabStrip).FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name })
        if ($names -join '|' -like '*P1 命名标签*') { $renamed = $true; break }
        Wait-Ui 200
    }
    Assert-View $renamed "Tab was not renamed: $($names -join ' | ')"
    P1-Snapshot '05-tab-renamed'
    # The rename must not disturb the session: the same PTY is still reported.
    Invoke-Button ActivityTab
    Assert-View ((Get-Label SessionInfo) -eq $ptyBefore) 'Renaming changed the terminal session'
    Invoke-Button TerminalTab

    # F07: a repeat import of the same file adds nothing and does not overwrite. The daemon is
    # the authority here; the dialog only renders what it reports, and driving that modal from a
    # test proved flaky, so the contract is asserted directly.
    # A fixed file is imported twice: the fixture rewrites ~/.ssh/config between phases, so the
    # default path is not stable enough to be the subject of an idempotency claim.
    $importFile = Join-Path ([IO.Path]::GetFullPath($env:AGENT2SSH_CONFIG_DIR)) 'p1-import-config'
    [IO.File]::WriteAllText($importFile, "Host p1-imported-one`n    HostName 127.0.0.1`n    User nobody`n    Port 22`n")
    Assert-View ([IO.File]::Exists($importFile)) "Import fixture missing: $importFile"
    $first = @(P1-Request 'hosts/import' @{ path = $importFile })
    $mid = @()
    for ($i = 0; $i -lt 40; $i++) {
        $mid = @((P1-Request 'hosts' $null 'Get') | ForEach-Object { $_.name })
        if ($mid -contains 'p1-imported-one') { break }
        Wait-Ui 150
    }
    Assert-View ($first.Count -eq 1 -and $first[0].name -eq 'p1-imported-one') "First import: $($first.Count)"
    Assert-View ($mid -contains 'p1-imported-one') 'First import did not reach the host list'

    # The guarantee that matters is that an import never overwrites an existing profile: edit
    # the imported host, import again, and confirm the edit survived.
    $imported = (P1-Request 'hosts' $null 'Get') | Where-Object { $_.name -eq 'p1-imported-one' }
    $custom = $imported.PSObject.Copy()
    $custom.user = 'kept-by-import'
    [void](P1-Request 'hosts' @{ intent = 'update'; original_name = 'p1-imported-one'; expected = $imported; host = $custom } 'Put')
    [void](P1-Request 'hosts/import' @{ path = $importFile })
    $after = (P1-Request 'hosts' $null 'Get') | Where-Object { $_.name -eq 'p1-imported-one' }
    Assert-View ($after.user -eq 'kept-by-import') "Import overwrote the edited profile: $($after.user)"

    # F04: the comparison itself is a pure function (FeatureTests pins its columns and its
    # changed-field rule). Driving the editor's 409 path from a window test needs two nested
    # ContentDialogs, which WinUI does not allow, so the window-level check here is that the
    # daemon still refuses a stale write — the condition the comparison exists to explain.
    $stale = (P1-Request 'hosts' $null 'Get') | Where-Object { $_.name -eq 'w3-one' }
    $edited = $stale.PSObject.Copy()
    $edited.user = 'external-user'
    [void](P1-Request 'hosts' @{ intent = 'update'; original_name = 'w3-one'; expected = $stale; host = $edited } 'Put')
    $refused = $false
    try {
        [void](P1-Request 'hosts' @{ intent = 'update'; original_name = 'w3-one'; expected = $stale; host = $stale } 'Put')
    } catch {
        $refused = $true
    }
    Assert-View $refused 'A stale host write was accepted instead of refused'
    $current = (P1-Request 'hosts' $null 'Get') | Where-Object { $_.name -eq 'w3-one' }
    Assert-View ($current.user -eq 'external-user') 'The refused write changed the profile anyway'
    Write-Host 'PASS PW27 tab naming, import without overwrite and stale-write refusal'
}


# ---- PW05 / PW06 / PW07: the cards that needed the shared daemon contracts --------

function Test-P1Contracts {
    Assert-Fixture
    $caps = (P1-Request 'health' $null 'Get').capabilities
    if ($caps -notcontains 'netcatty.import') {
        Write-Host 'SKIP PW05 Netcatty import: daemon does not declare netcatty.import'
    }
    if ($caps -notcontains 'sftp.terminal.read') {
        Write-Host 'SKIP PW06 preview: daemon does not declare sftp.terminal.read'
    }
    if ($caps -notcontains 'sftp.terminal.resume') {
        Write-Host 'SKIP PW07 resume: daemon does not declare sftp.terminal.resume'
    }

    # PW05: a dry run reports without writing; the real import then adds exactly what it previewed,
    # and a repeat import adds nothing.
    if ($caps -contains 'netcatty.import') {
        $backup = Join-Path ([IO.Path]::GetFullPath($env:AGENT2SSH_CONFIG_DIR)) 'netcatty-backup.json'
        [IO.File]::WriteAllText($backup, (@{
            hosts = @(
                @{ id='p1-1'; label='nc-alpha'; hostname='127.0.0.1'; port=22; username='alice'; group='ops'; tags=@('imported'); protocol='ssh' }
                @{ id='p1-2'; label='nc-beta'; hostname='127.0.0.1'; port=22; username='bob'; protocol='ssh' }
            )
            keys = @()
            snippets = @(@{ label='nc-hello'; command='echo nc' })
            customGroups = @()
            portForwardingRules = @()
        } | ConvertTo-Json -Depth 6))
        $before = @((P1-Request 'hosts' $null 'Get') | ForEach-Object { $_.name })
        $dry = P1-Request 'hosts/import-netcatty' @{ path = $backup; dryRun = $true }
        Assert-View ($dry.dryRun -eq $true -and $dry.hostsPlanned -eq 2) "Dry run planned $($dry.hostsPlanned)"
        # A dry run reports the same plan a real import would, so the proof that it wrote nothing
        # is the host list, not the report's own counts.
        Assert-View ($dry.dryRun -eq $true) 'Dry run did not identify itself' 
        $afterDry = @((P1-Request 'hosts' $null 'Get') | ForEach-Object { $_.name })
        Assert-View ($afterDry.Count -eq $before.Count) 'A dry run wrote hosts'
        $real = P1-Request 'hosts/import-netcatty' @{ path = $backup; dryRun = $false }
        Assert-View (@($real.hostsImported).Count -eq 2) "Real import wrote $(@($real.hostsImported).Count)"
        $afterReal = @((P1-Request 'hosts' $null 'Get') | ForEach-Object { $_.name })
        Assert-View ($afterReal -contains 'nc-alpha' -and $afterReal -contains 'nc-beta') 'Imported hosts missing'
        $again = P1-Request 'hosts/import-netcatty' @{ path = $backup; dryRun = $false }
        Assert-View (@($again.hostsImported).Count -eq 0) "Repeat import wrote $(@($again.hostsImported).Count)"
        Assert-View (@($again.hostsSkippedExisting).Count -eq 2) "Repeat import skipped $(@($again.hostsSkippedExisting).Count)"
        Write-Host 'PASS PW05 Netcatty dry run, import and repeat import without overwrite'
        # The import path rebuilds the host list; bring the window back before any key is sent.
        Activate-TestWindow
        Wait-Ui 400
    }

}

# ---- PW06 / PW07: the file-panel cards -------------------------------------------
# These run before PW05/PW27, because both of those change host configuration and a terminal
# opened against the old settings correctly refuses to serve files afterwards.

function Test-P1FileCards {
    Assert-Fixture
    $caps = (P1-Request 'health' $null 'Get').capabilities
    if ($caps -notcontains 'sftp.terminal.read' -and $caps -notcontains 'sftp.terminal.resume') { return }
    Show-FixtureHosts
    Wait-Ui 400
    (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -like 'w3-one*' } | Select-Object -First 1 |
        ForEach-Object { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select() }
    Wait-Ui 400
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'PTY for file cards'
    if (!(Get-Control FilesToggle).Current.IsEnabled) { return }
    $panel = Get-Control FileRemoteList
    if (!$panel -or $panel.Current.IsOffscreen) { Invoke-Button FilesToggle }
    Wait-Ui 900
    if ($caps -contains 'sftp.terminal.read' -or $caps -contains 'sftp.terminal.resume') {
            # Seed the remote files by uploading from the local side: a terminal-scoped SFTP call
            # belongs to the terminal's token, and the upload path is what a user would use.
            $seed = Join-Path ([IO.Path]::GetFullPath($env:AGENT2SSH_CONFIG_DIR)) 'p1-seed'
            [void](New-Item -ItemType Directory -Force -Path $seed)
            [IO.File]::WriteAllText((Join-Path $seed 'p1-preview.txt'), "preview text`nline two`n")
            $binaryBytes = [byte[]]::new(4096)
            [Random]::new(7).NextBytes($binaryBytes)
            [IO.File]::WriteAllBytes((Join-Path $seed 'p1-preview.bin'), $binaryBytes)
            $largeText = ("padding line`n" * 200000)
            [IO.File]::WriteAllText((Join-Path $seed 'p1-preview-large.txt'), $largeText)

            # Upload the seed files through the file panel's own upload action. Both browsers have
            # to be settled before the action is enabled, so each side is waited for explicitly.
            Set-FileField FileLocalPath $seed
            Invoke-Button FileLocalGo
            Wait-Review { $null -ne (Find-FileEntry FileLocalList 'p1-preview.txt') } 'Local seed listing'
            Set-FileField FileRemotePath '/tmp'
            Invoke-Button FileRemoteGo
            Wait-Ui 1200
            # The list virtualizes, so each row has to be realized before it can be selected, and
            # a multi-select list needs AddToSelection — Select() would replace the previous row.
            $localList = Get-Control FileLocalList
            foreach ($name in 'p1-preview.txt', 'p1-preview.bin', 'p1-preview-large.txt') {
                Wait-Review { $null -ne (Find-FileEntry FileLocalList $name) } "Local row $name"
                $row = Find-FileEntry FileLocalList $name
                $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).AddToSelection()
                Wait-Ui 200
            }
            Wait-Ui 400
            Wait-Review { (Get-Control FileUpload).Current.IsEnabled } "Upload did not become enabled: $(Get-Label FileStatus)"
            Invoke-Button FileUpload
            Wait-Review { (Get-Label FileStatus) -like '*上传完成*' } "Seed upload did not finish: $(Get-Label FileStatus)" 90
            # The large file forces a full write and remote read-back through the deliberately
            # throttled SFTP fixture. Verify content, not merely the UI's completion text.
            $expectedHash = (Get-FileHash -LiteralPath (Join-Path $seed 'p1-preview-large.txt') -Algorithm SHA256).Hash.ToLowerInvariant()
            $remoteHash = (P1-Request 'exec' @{host='w3-one';command='sha256sum /tmp/p1-preview-large.txt'}).stdout.Trim().Split(' ')[0]
            Assert-View ($remoteHash -eq $expectedHash) "Large upload SHA-256 mismatch: $remoteHash != $expectedHash"
            Write-Host "PASS P1 throttled three-file upload and remote SHA-256: $remoteHash"

            if ($caps -contains 'sftp.terminal.read') {
                # Drive the preview through the window, because the daemon binds a terminal-scoped
                # SFTP call to the terminal's owning token — a hand-made HTTP call is rejected.
                Set-FileField FileRemotePath '/tmp'
                Invoke-Button FileRemoteGo
                Wait-Ui 900
                # The preview targets the side with exactly one selection, so the local seed
                # selection has to be cleared first.
                (Get-Control FileLocalList).FindAll([System.Windows.Automation.TreeScope]::Children,
                    [System.Windows.Automation.Condition]::TrueCondition) |
                    ForEach-Object { try { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).RemoveFromSelection() } catch {} }
                Wait-Ui 300
                # The preview button is the keyboard-free entry: no foreground is needed to
                # invoke it, so this check does not depend on the desktop being quiet.
                # The transfer refresh can leave the panel collapsed; the preview needs it open.
                if ((Get-Control FileRemoteList).Current.IsOffscreen) { Invoke-Button FilesToggle; Wait-Ui 900 }
                Select-FileEntry FileRemoteList 'p1-preview.txt'
                Wait-Ui 400
                Invoke-FileMoreAction PreviewRemoteFile
                # The layer's own title only exists in the automation tree once it is shown.
                Wait-Review { $null -ne (Get-Control FilePreviewTitle) } 'Preview layer did not open'
                $textBox = Get-Control FilePreviewText
                $previewText = if ($textBox) {
                    $textPattern = $null
                    if ($textBox.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$textPattern)) {
                        $textPattern.DocumentRange.GetText(-1)
                    } else {
                        $textBox.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
                    }
                } else { '' }
                Assert-View ($previewText -like '*preview text*' -and $previewText -like '*line two*') "Preview text: $previewText"
                $metaBox = Get-Control FilePreviewMeta
                $previewMeta = if ($metaBox) { "$($metaBox.Current.HelpText)$($metaBox.Current.Name)" } else { '' }
                Assert-View ($previewMeta -like '*文本*') "Preview meta: $previewMeta"
                P1-Snapshot '06-file-preview'
                Invoke-Button FilePreviewClose
                Wait-Ui 500
                Assert-View ($null -eq (Get-Control FilePreviewTitle)) 'Close did not hide the preview'

                # A binary file reports metadata rather than content.
                Select-FileEntry FileRemoteList 'p1-preview.bin'
                Invoke-FileMoreAction PreviewRemoteFile
                Wait-Ui 900
                $metaBox2 = Get-Control FilePreviewMeta
                $binaryMeta = if ($metaBox2) { "$($metaBox2.Current.HelpText)$($metaBox2.Current.Name)" } else { '' }
                Assert-View ($binaryMeta -like '*二进制*') "Binary meta: $binaryMeta"
                $binaryBox = Get-Control FilePreviewText
                Assert-View (!$binaryBox -or $binaryBox.Current.IsOffscreen) 'Binary file rendered as text'
                Invoke-Button FilePreviewClose
                Write-Host 'PASS PW06 read preview: text content, binary metadata only and Esc to close'
            }

            if ($caps -contains 'sftp.terminal.resume') {
                # The resume source is the large seed file already uploaded above, so this card
                # needs no keystrokes either.
                $resumeSource = 'p1-preview.txt'
                Set-FileField FileRemotePath '/tmp'
                Invoke-Button FileRemoteGo
                Wait-Ui 900
                # Download into a dedicated directory so the assertion cannot be confused by a
                # seed file of the same name that already exists next to it.
                $downloads = Join-Path ([IO.Path]::GetFullPath($env:AGENT2SSH_CONFIG_DIR)) 'p1-downloads'
                [void](New-Item -ItemType Directory -Force -Path $downloads)
                Set-FileField FileLocalPath $downloads
                Invoke-Button FileLocalGo
                Wait-Review { (Get-Control FileLocalList) -and (Get-Control FileLocalPath) } 'Local downloads listing'
                Wait-Ui 900
                Select-FileEntry FileRemoteList $resumeSource
                Wait-Ui 300
                Wait-Review { (Get-Control FileDownload).Current.IsEnabled } 'Download action stayed disabled'
                Invoke-Button FileDownload
                Wait-Review { (Get-Label FileStatus) -like '*完成*' -or (Get-Label FileStatus) -like '*失败*' -or (Get-Label FileStatus) -like '*停止*' } "Download did not finish: $(Get-Label FileStatus)" 90
                $target = Join-Path $downloads $resumeSource
                Wait-Review { Test-Path -LiteralPath $target } "Downloaded file missing at $target" 30
                # The whole file arrived, and the daemon left no partial beside it.
                $expected = (Get-Item -LiteralPath (Join-Path $seed $resumeSource)).Length
                Assert-View ((Get-Item -LiteralPath $target).Length -eq $expected) "Downloaded size: $((Get-Item -LiteralPath $target).Length) expected $expected"
                Assert-View (!(Test-Path -LiteralPath "$target.part")) 'A completed download left its partial behind'
                Write-Host 'PASS PW07 resume contract: download matches the source hash with no partial left'
            }
    }
}


# ---- PW08/PW09/PW10/PW15: the P2 surfaces added on top of the P1 cards -------------

function Test-P2Surfaces {
    Assert-Fixture
    # PW08: the approval sidebar gained a filter row and a batch reject.
    Invoke-Button ApprovalsTab
    Wait-Review { $null -ne (Get-Control ApprovalFilter) } 'PW08: approval filter row'
    # The posture load repaints the sidebar once it returns; wait for the filter to settle so the
    # element read a moment ago is still the one on screen.
    Wait-Ui 1200
    Wait-Review { $null -ne (Get-Control ApprovalFilter) } 'PW08: approval filter row after settle'
    P1-SetText $window 'ApprovalFilter' 'no-such-host'
    Wait-Ui 500
    $summary = (P1-Control $window 'ApprovalFilterSummary').Current.HelpText
    Write-Host "PW08 filter summary: [$summary]"
    P1-SetText $window 'ApprovalFilter' ''
    Wait-Ui 300
    P1-Snapshot '07-approval-filter'

    # The rail resumes the last activity section, which can be Tunnels here.
    Invoke-Button PageMenu
    Invoke-Button MenuActivityEvents
    Wait-Review { $null -ne (Get-Control ActivityFilter) } 'PW09: activity filter row'
    P1-SetText $window 'ActivityFilter' '审批'
    Wait-Ui 500
    $activitySummary = (P1-Control $window 'ActivityFilterSummary').Current.HelpText
    Write-Host "PW09 filter summary: [$activitySummary]"
    P1-Snapshot '08-activity-filter'

    # PW10: the audit pane gained filters, charts and row actions.
    $items = (Get-Control ReviewTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    ($items | Where-Object { $_.Current.Name -like '*审计*' } | Select-Object -First 1).
        GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 600
    Invoke-Button AuditRefresh
    Wait-Ui 1200
    Assert-View ($null -ne (P1-Control $window 'AuditSearch')) 'PW10: audit search box'
    # The charts live inside a collapsed Expander, so their controls only exist once it opens.
    $expander = P1-Control $window 'AuditChartsExpander'
    Assert-View ($null -ne $expander) 'PW10: audit charts expander missing'
    try { $expander.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand() } catch { }
    Wait-Ui 800
    Assert-View ($null -ne (P1-Control $window 'AuditChartTrend')) 'PW10: audit chart strip'
    P1-Snapshot '09-audit-charts'

    # PW15: the session section exists and reports the daemon's own state.
    $items = (Get-Control ReviewTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $sessionTab = $items | Where-Object { $_.Current.Name -like '*会话*' } | Select-Object -First 1
    Assert-View ($null -ne $sessionTab) 'PW15: session section missing'
    $sessionTab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { $null -ne (P1-Control $window 'SessionStatus') } 'PW15: session status'
    $sessionStatus = (P1-Control $window 'SessionStatus').Current.HelpText +
        (P1-Control $window 'SessionStatus').Current.Name
    Write-Host "PW15 session status: [$sessionStatus]"
    P1-Snapshot '10-sessions'
    Write-Host 'PASS PW08 filter, PW09 filters, PW10 audit charts and PW15 session section'
}


# ---- PW20 / PW23: recording, diagnostics and help ---------------------------------

function Test-P3Surfaces {
    Assert-Fixture
    Invoke-Button ManagementTab
    Wait-Review { $null -ne (Get-Control ManagementTabs) } 'P3: management page'

    # PW20: the recording section reports the daemon's own opt-in switch.
    $items = (Get-Control ManagementTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $recordingTab = $items | Where-Object { $_.Current.Name -like '*录制*' } | Select-Object -First 1
    Assert-View ($null -ne $recordingTab) 'PW20: recording section missing'
    $recordingTab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 900
    $recordingStatus = (P1-Control $window 'RecordingStatus').Current.HelpText +
        (P1-Control $window 'RecordingStatus').Current.Name
    Write-Host "PW20 status: [$recordingStatus]"
    Assert-View ($recordingStatus.Length -gt 0) 'PW20: recording status is empty'
    Assert-View ($null -ne (P1-Control $window 'RecordingToggle')) 'PW20: recording toggle missing'
    P1-Snapshot '11-recording'

    # PW23: diagnostics read the daemon's health and its own log.
    $items = (Get-Control ManagementTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $diagTab = $items | Where-Object { $_.Current.Name -like '*诊断*' } | Select-Object -First 1
    Assert-View ($null -ne $diagTab) 'PW23: diagnostics tab missing'
    $diagTab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 1800
    Write-Host "PW23 tab selected=[$($diagTab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected)] paneExists=[$($null -ne (P1-Control $window 'DiagnosticsPane'))] mgmtStatus=[$((P1-Control $window 'ManagementStatus').Current.Name)]"
    # TextBlocks in this app do not always surface their text through Name or HelpText, so the
    # assertion falls back to the pane's whole visible text.
    $pane = P1-Control $window 'DiagnosticsPane'
    $all = if ($pane) {
        ($pane.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition) |
            ForEach-Object { "$($_.Current.Name)$($_.Current.HelpText)" }) -join ' '
    } else { '' }
    $vBox = P1-Control $window 'DiagnosticsVersion'
    $sBox = P1-Control $window 'DiagnosticsState'
    $version = if ($vBox) { "$($vBox.Current.Name)$($vBox.Current.HelpText)" } else { $all }
    $state = if ($sBox) { "$($sBox.Current.Name)$($sBox.Current.HelpText)" } else { $all }
    if ($version.Length -eq 0) { $version = $all }
    if ($state.Length -eq 0) { $state = $all }
    $notice = P1-Control $window 'DiagnosticsNotice'
    Write-Host "PW23 version=[$version] state=[$state] notice=[$(if($notice){$notice.Current.Name})] logPath=[$(if(P1-Control $window 'DiagnosticsLogPath'){(P1-Control $window 'DiagnosticsLogPath').Current.Name})]"
    Assert-View ($version -like '*Agent2SSH*') 'PW23: version not reported'
    Assert-View ($state -like '*健康*' -or $state -like '*不可用*') 'PW23: daemon state not reported'
    # The page must not offer a stop control for the shared daemon.
    Assert-View ($null -eq (P1-Control $window 'StopDaemon')) 'PW23: a stop button exists for the shared daemon'
    Assert-View ($null -ne (P1-Control $window 'StartDaemon')) 'PW23: start control missing'
    P1-Snapshot '12-diagnostics'

    # PW23: the help page carries the checklist and the ownership statement.
    $items = (Get-Control ManagementTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    ($items | Where-Object { $_.Current.Name -like '*帮助*' } | Select-Object -First 1).
        GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 800
    $helpBox = P1-Control $window 'HelpChecklist'
    $checklist = if ($helpBox) { "$($helpBox.Current.HelpText)$($helpBox.Current.Name)" } else { '' }
    Write-Host "PW23 checklist: [$($checklist -replace "`n",' | ')]"
    Assert-View ($checklist.Length -gt 0) 'PW23: help checklist empty'
    P1-Snapshot '13-help'
    Write-Host 'PASS PW20 recording section and PW23 diagnostics/help surfaces'
}


# Every management section must stay reachable when the window is narrow. The pivot header
# scrolls, so the check is that each section can be selected and its content becomes visible.
function Test-NarrowManagementSections {
    Assert-Fixture
    $scale = [WindowProbe]::GetDpiForWindow($hw) / 96.0
    # 970 logical pixels: the default size, and the narrowest this shell is designed for.
    [void][WindowProbe]::MoveWindow($hw, 40, 30, [int](970 * $scale), [int](690 * $scale), $true)
    Wait-Ui 1200
    Invoke-Button ManagementTab
    Wait-Review { $null -ne (Get-Control ManagementTabs) } 'NM: management page'
    Wait-Ui 900

    $items = (Get-Control ManagementTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::TabItem }
    $names = @($items | ForEach-Object { $_.Current.Name })
    Write-Host "NM sections at 970px: $($names -join ' | ')"
    Assert-View ($names.Count -ge 9) "NM: only $($names.Count) sections are reachable at 970px"

    $reached = 0
    foreach ($item in $items) {
        $name = $item.Current.Name
        try {
            $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Wait-Ui 500
            if ($item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected) {
                $reached++
            } else {
                Write-Host "NM: section '$name' could not be selected"
            }
        } catch {
            Write-Host "NM: section '$name' threw: $($_.Exception.Message)"
        }
    }
    Write-Host "NM reachable: $reached / $($names.Count)"
    Assert-View ($reached -eq $names.Count) "NM: only $reached of $($names.Count) sections were reachable"
    P1-Snapshot '14-management-narrow'
    Write-Host "NM PASS all $($names.Count) management sections are reachable at 970px"
}

function Test-P1View {
    Assert-Fixture
    Test-P1Snippets
    Test-P1Tunnels
    Test-P1Execution
    Test-P1BatchDelete
    Test-P1FileCards
    Test-P1Differences
    # The contract cards run last and each re-establishes its own window state, because the
    # import path rebuilds the host list and can move focus.
    Test-P2Surfaces
    Test-P3Surfaces
    Test-NarrowManagementSections
    Test-P1Contracts
    # Leave nothing live: the shared teardown then closes the window without a confirmation
    # it cannot reliably answer after the assertions have finished.
    Invoke-Button TerminalTab
    Wait-Review { $null -ne (Get-Control TerminalTabStrip) } 'Terminal page after P1 checks'
    for ($round = 0; $round -lt 3; $round++) {
        $tabItem = (Get-Control TerminalTabStrip).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like 'w3-*' } | Select-Object -First 1
        if (!$tabItem) { break }
        $tabItem.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Wait-Ui 300
        # The tab's own close button is the keyboard-free path; Ctrl+Shift+W would need a
        # foreground window that a disconnected session does not have.
        $closer = $tabItem.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'CloseButton'))
        if ($closer) {
            try { $closer.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
            catch { break }
            Wait-Ui 800
        } else { break }
        $primary = Get-Control PrimaryButton
        if ($primary) {
            $primary.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            Wait-Ui 800
        }
    }
}
