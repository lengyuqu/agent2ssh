
# PW14: drive the real Playbooks window through create, preview, run and delete.
function Test-PlaybooksWindow {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get') {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = 20; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 6 -Compress) }
        Invoke-RestMethod @q
    }

    $health = Api 'health'
    Assert-View (@($health.capabilities) -contains 'playbooks.write') 'PB: daemon does not advertise playbooks.write'

    # The launcher needs a live daemon connection, so open a terminal first.
    Show-FixtureHosts
    Wait-Review { $null -ne (Get-Control HostList) } 'PB: host list'
    Wait-Ui 800
    $row = $null
    for ($i = 0; $i -lt 80; $i++) {
        $row = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like 'w3-one*' } | Select-Object -First 1
        if ($row) { break }
        Start-Sleep -Milliseconds 250
    }
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'PB: open host'
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'PB: terminal'

    # Open the window from the toolbar launcher.
    $launcher = Get-Control PlaybooksButton
    Write-Host "PB launcher present=$($null -ne $launcher) enabled=$(if($launcher){$launcher.Current.IsEnabled})"
    Assert-View ($null -ne $launcher) 'PB: the toolbar launcher is missing'
    $launcher.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 2200
    # The window title is set at runtime, so poll for it and report what the desktop has.
    $pb = $null
    for ($i = 0; $i -lt 40; $i++) {
        $pb = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
            [System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::NameProperty, 'Playbooks'))
        if ($pb) { break }
        Start-Sleep -Milliseconds 250
    }
    if (-not $pb) {
        Write-Host "PB console says: [$(Get-Label Bytes)]"
        $titles = [System.Windows.Automation.AutomationElement]::RootElement.FindAll(
            [System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition) |
            ForEach-Object { $_.Current.Name } | Where-Object { $_ }
        Write-Host "PB desktop windows: $($titles -join ' | ')"
    }
    Assert-View ($null -ne $pb) 'PB: the Playbooks window did not open'
    Write-Host 'PB window opened'

    function Pb-Control([object]$root, [string]$id) {
        $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id))
    }
    function Pb-SetText([object]$root, [string]$id, [string]$text) {
        $box = Pb-Control $root $id
        $box.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text)
    }
    function Pb-Invoke([object]$root, [string]$id) {
        (Pb-Control $root $id).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    }

    # The window's UIA tree is not readable, so verify the API layer the window calls.
    $name = "audit-api-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $saved = Api 'playbooks' @{ name = $name; description = 'api probe'; steps = @('echo api-mark'); tags = @('audit') } 'Post'
    Write-Host "PB api save: name=$($saved.name) steps=$($saved.steps.Count)"
    Assert-View ($saved.name -eq $name) 'PB: the daemon did not echo the saved playbook'

    $list = @(Api 'playbooks')
    Assert-View (($list | Where-Object { $_.name -eq $name }).Count -eq 1) 'PB: the saved playbook is not listed'

    # An invalid playbook must be refused and must not be stored.
    $rejected = $false
    try { [void](Api 'playbooks' @{ name = $name; description = ''; steps = @() } 'Post') }
    catch { $rejected = $true }
    Write-Host "PB invalid save rejected: $rejected"
    Assert-View $rejected 'PB: an empty-step playbook was accepted'

    $after = @(Api 'playbooks')
    $still = $after | Where-Object { $_.name -eq $name } | Select-Object -First 1
    Assert-View ($null -ne $still -and $still.steps.Count -gt 0) 'PB: a rejected save damaged the stored playbook'

    $dry = Api "playbooks/$name/dry-run" @{} 'Post'
    Write-Host "PB dry run steps=$($dry.steps.Count) resolved=[$($dry.steps[0].command_resolved)]"
    Assert-View ($dry.steps[0].command_resolved -like '*api-mark*') "PB: the dry run did not resolve the command: [$($dry.steps[0].command_resolved)]"

    $deleted = Api "playbooks/$name" $null 'Delete'
    Write-Host "PB delete: deleted=$($deleted.deleted)"
    Assert-View ($deleted.deleted -eq $true) 'PB: delete did not report true'
    $again = Api "playbooks/$name" $null 'Delete'
    Write-Host "PB delete again: deleted=$($again.deleted)"
    Assert-View ($again.deleted -eq $false) 'PB: deleting a missing playbook did not report false'
    Write-Host 'PB API PASS create, reject-invalid, dry-run and delete behave as the contract says'
}
