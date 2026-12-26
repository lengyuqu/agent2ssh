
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
        # Paint() rebuilds editor controls on state changes; resolve and write with retry.
        $deadline = (Get-Date).AddSeconds(12)
        while ($true) {
            try {
                $box = Pb-Control $root $id
                if ($box) {
                    $box.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text)
                    Write-Host "PB edit $id"
                    return
                }
            } catch [System.Windows.Automation.ElementNotAvailableException] { }
            if ((Get-Date) -gt $deadline) { throw "PB: text control $id missing" }
            Start-Sleep -Milliseconds 120
        }
    }
    function Pb-Invoke([object]$root, [string]$id) {
        $deadline = (Get-Date).AddSeconds(12)
        while ($true) {
            try {
                $ctl = Pb-Control $root $id
                if ($ctl) {
                    $ctl.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                    return
                }
            } catch [System.Windows.Automation.ElementNotAvailableException] { }
            if ((Get-Date) -gt $deadline) { throw "PB: button control $id missing" }
            Start-Sleep -Milliseconds 120
        }
    }

    $yamlToggle = Pb-Control $pb 'PlaybookYamlToggle'
    $advancedEditor = Pb-Control $pb 'PlaybookAdvanced'
    Write-Host "PB editor UIA: YAML=$($null -ne $yamlToggle) advanced=$($null -ne $advancedEditor)"
    Assert-View ($null -ne $yamlToggle -and $null -ne $advancedEditor) 'PB: editor controls missing'
    function Pb-Wait([scriptblock]$condition, [string]$description) {
        $last = ''
        for ($i=0; $i -lt 250; $i++) {
            if (& $condition) { return }
            $now = Pb-Text 'PlaybookResult'
            if ($now -and $now -ne $last) { $last = $now; Write-Host "PB status: $last" }
            Start-Sleep -Milliseconds 120
        }
        throw "PB: timed out waiting for $description; last=[$last]; name=[$(Pb-Text 'PlaybookName')]; binding=[$(Pb-Text 'PlaybookBindingStatus')]"
    }
    function Pb-Text([string]$id) {
        $control = Pb-Control $pb $id
        if (!$control) { return '' }
        try { return $control.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value }
        catch { return $control.Current.Name }
    }
    function Pb-ButtonNamed([string]$name) {
        $condition = [System.Windows.Automation.AndCondition]::new(
            [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, $name),
            [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button))
        $pb.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
    }
    function Pb-Confirm([string]$name) {
        Pb-Wait { $null -ne (Pb-ButtonNamed $name) } "dialog button $name"
        (Pb-ButtonNamed $name).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Pb-Wait { $null -eq (Pb-ButtonNamed $name) } "dialog closing ($name)"
        Start-Sleep -Milliseconds 300
    }
    function Pb-Document([string]$name) {
        foreach ($batch in @(Api 'playbooks/documents')) {
            foreach ($document in @($batch)) { if ($document.name -eq $name) { return $document } }
        }
        return $null
    }
    $uiName = "wa02-ui-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    Pb-Invoke $pb 'PlaybookNew'
    Pb-SetText $pb 'PlaybookName' $uiName
    Pb-SetText $pb 'PlaybookDescription' '草稿'
    Pb-SetText $pb 'PlaybookSteps' 'echo draft'
    Pb-Invoke $pb 'PlaybookYamlToggle'
    Pb-SetText $pb 'PlaybookYamlText' 'name: [unfinished'
    Pb-Invoke $pb 'PlaybookYamlApply'
    Pb-Wait { (Pb-Text 'PlaybookResult') -like '*YAML 未应用*' } 'YAML syntax error'
    Assert-View ((Pb-Text 'PlaybookYamlText') -eq 'name: [unfinished') 'PB: invalid YAML text lost'
    Assert-View (!(Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled) 'PB: invalid YAML allowed preview'
    $yaml = @"
name: $uiName
description: 中文描述
steps: []
tags: [ui]
risk_override: null
unknown_extension:
  retained: null
advanced_steps:
  - command: |
      printf '%s' {{value}}
    description: null
    capture_stdout_as: captured
    params:
      - name: value
        description: null
        default: "123"
        required: true
"@
    Pb-SetText $pb 'PlaybookYamlText' $yaml
    Pb-Invoke $pb 'PlaybookYamlApply'
    Pb-Wait { (Pb-Text 'PlaybookResult') -like '*YAML 已应用*' } 'YAML apply'
    Write-Host "PB pre-save enabled=$((Pb-Control $pb 'PlaybookSave').Current.IsEnabled) name=[$(Pb-Text 'PlaybookName')]"
    Pb-Wait { (Pb-Control $pb 'PlaybookSave').Current.IsEnabled } 'save enabled'
    Pb-Invoke $pb 'PlaybookSave'
    Start-Sleep -Milliseconds 500
    Pb-Wait { $null -ne (Pb-Document $uiName) } 'new saved definition'
    $uiSaved = Pb-Document $uiName
    Assert-View ($uiSaved.steps.Count -eq 0 -and $uiSaved.advanced_steps[0].params[0].default -eq '123' -and $uiSaved.unknown_extension.PSObject.Properties.Name -contains 'retained') 'PB: YAML definition did not round trip'
    Pb-Wait { (Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled } 'saved preview enabled'
    $cleanYaml = Pb-Text 'PlaybookYamlText'
    Pb-SetText $pb 'PlaybookYamlText' ($cleanYaml + "`n# temporary")
    Pb-Wait { !(Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled } 'temporary YAML blocks preview'
    Pb-SetText $pb 'PlaybookYamlText' $cleanYaml
    Pb-Wait { (Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled } 'reverted YAML restores clean state'
    Pb-Invoke $pb 'PlaybookYamlToggle'
    Pb-Invoke $pb 'PlaybookAdvanced'
    Pb-Wait { $null -ne (Pb-Control $pb 'PlaybookAdvanced_command') } 'advanced command editor'
    $originalCommand = $uiSaved.advanced_steps[0].command
    Pb-Confirm '应用到草稿'
    Pb-Wait { (Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled } 'unchanged advanced form stays clean'
    Assert-View ((Pb-Document $uiName).advanced_steps[0].command -ceq $originalCommand) 'PB: opening advanced editor altered the multiline command'
    Pb-Invoke $pb 'PlaybookAdvanced'
    Pb-Wait { $null -ne (Pb-Control $pb 'PlaybookAdvanced_command') } 'advanced editor after unchanged apply'
    Pb-SetText $pb 'PlaybookAdvanced_command' 'printf cancelled'
    Pb-Confirm '取消'
    Assert-View ((Pb-Document $uiName).advanced_steps[0].command -eq $originalCommand) 'PB: cancelling advanced editor changed stored command'
    Pb-Invoke $pb 'PlaybookAdvanced'
    Pb-Wait { $null -ne (Pb-Control $pb 'PlaybookAdvanced_command') } 'advanced editor reopened'
    Pb-SetText $pb 'PlaybookAdvanced_command' 'printf updated'
    Pb-SetText $pb 'PlaybookAdvanced_description' '步骤说明'
    Pb-SetText $pb 'PlaybookAdvanced_capture_stdout_as' 'captured2'
    Pb-SetText $pb 'PlaybookParam_default' 'true'
    (Pb-Control $pb 'PlaybookParam_required').GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
    Pb-Confirm '应用到草稿'
    Pb-Wait { !(Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled } 'advanced edit blocks preview'
    Pb-Invoke $pb 'PlaybookSave'
    Pb-Confirm '取消'
    Assert-View ((Pb-Document $uiName).advanced_steps[0].command -eq $originalCommand) 'PB: cancel overwrite modified daemon definition'
    Pb-Invoke $pb 'PlaybookSave'
    Pb-Confirm '覆盖保存'
    Pb-Wait { (Pb-Document $uiName).advanced_steps[0].command -eq 'printf updated' } 'advanced change saved'
    $afterAdvanced = Pb-Document $uiName
    Assert-View ($afterAdvanced.advanced_steps[0].description -eq '步骤说明' -and $afterAdvanced.advanced_steps[0].params[0].default -ceq 'true' -and !$afterAdvanced.advanced_steps[0].params[0].required -and $afterAdvanced.advanced_steps[0].capture_stdout_as -eq 'captured2' -and $afterAdvanced.unknown_extension.PSObject.Properties.Name -contains 'retained') 'PB: advanced form parameter or unrelated field mismatch'
    Pb-Wait { (Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled } 'preview restored after save'
    Pb-Invoke $pb 'PlaybookDryRun'
    Pb-Wait { (Pb-Control $pb 'PlaybookRun').Current.IsEnabled } 'run enabled after preview'
    Pb-SetText $pb 'PlaybookParams' 'value=changed'
    Pb-Wait { !(Pb-Control $pb 'PlaybookRun').Current.IsEnabled } 'parameter edit invalidates preview'
    Pb-Invoke $pb 'PlaybookDryRun'
    Pb-Wait { (Pb-Control $pb 'PlaybookRun').Current.IsEnabled } 'run enabled after new preview'
    Pb-SetText $pb 'PlaybookDescription' 'temporary description'
    Pb-Wait { !(Pb-Control $pb 'PlaybookRun').Current.IsEnabled } 'definition edit invalidates preview'
    Pb-SetText $pb 'PlaybookDescription' $afterAdvanced.description
    Pb-Wait { (Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled } 'reverted form restores clean state'
    Assert-View (!(Pb-Control $pb 'PlaybookRun').Current.IsEnabled) 'PB: reverting definition revived an old preview'
    Pb-Invoke $pb 'PlaybookDryRun'
    Pb-Wait { (Pb-Control $pb 'PlaybookRun').Current.IsEnabled } 'run enabled after definition re-preview'
    $hostBox = Pb-Control $pb 'PlaybookHost'
    $hostBox.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    $itemCondition = [System.Windows.Automation.AndCondition]::new(
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, 'w3-two'),
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem))
    $hostItem = $null
    for ($i=0; $i -lt 60 -and !$hostItem; $i++) {
        $candidates = [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Descendants, $itemCondition)
        $hostItem = @($candidates | Where-Object { $_.Current.ProcessId -eq $pb.Current.ProcessId } | Select-Object -First 1)[0]
        if (!$hostItem) { Start-Sleep -Milliseconds 100 }
    }
    Assert-View ($null -ne $hostItem) 'PB: second target not available'
    $hostItem.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Pb-Wait { !(Pb-Control $pb 'PlaybookRun').Current.IsEnabled } 'target change invalidates preview'
    $originalName = $uiName
    $uiName = "$originalName-copy"
    Pb-SetText $pb 'PlaybookName' $uiName
    Pb-Invoke $pb 'PlaybookSave'
    Pb-Wait { $null -ne (Pb-Document $uiName) } 'save as new name'
    Assert-View ($null -ne (Pb-Document $originalName)) 'PB: save as removed original definition'
    $afterAdvanced = Pb-Document $uiName
    # Modify the destination through the daemon while the window retains the old snapshot.
    $externalBefore = $afterAdvanced | ConvertTo-Json -Depth 12 | ConvertFrom-Json -AsHashtable
    $externalAfter = $afterAdvanced | ConvertTo-Json -Depth 12 | ConvertFrom-Json -AsHashtable
    $externalAfter.description = '他端修改'
    [void](Api 'playbooks/documents' @{ document=$externalAfter; expected=$externalBefore } 'Post')
    Pb-SetText $pb 'PlaybookDescription' '本地草稿'
    Pb-Invoke $pb 'PlaybookSave'
    Pb-Wait { (Pb-Text 'PlaybookResult') -like '*保存冲突*' } 'external edit conflict'
    Assert-View ((Pb-Text 'PlaybookDescription') -eq '本地草稿' -and (Pb-Document $uiName).description -eq '他端修改') 'PB: external conflict did not preserve both versions'
    Pb-Invoke $pb 'PlaybookYamlToggle'
    $pendingYaml = (Pb-Text 'PlaybookYamlText') + "`n# unsaved"
    Pb-SetText $pb 'PlaybookYamlText' $pendingYaml
    Pb-Wait { !(Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled } 'unapplied YAML blocks preview'
    Pb-Invoke $pb 'PlaybookNew'
    Pb-Confirm '继续编辑'
    Assert-View ((Pb-Text 'PlaybookYamlText') -like '*# unsaved*') 'PB: cancel switching lost YAML draft'
    Pb-Invoke $pb 'PlaybookNew'
    Pb-Confirm '放弃修改'
    Pb-SetText $pb 'PlaybookYamlText' 'name: closing-draft'
    $pb.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Pb-Confirm '继续编辑'
    Assert-View ((Pb-Text 'PlaybookYamlText') -eq 'name: closing-draft') 'PB: cancel close lost YAML draft'
    $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    $exitButton = $null
    for ($i=0; $i -lt 100 -and !$exitButton; $i++) {
        $condition = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, '退出')
        $exitButton = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
        if (!$exitButton) { Start-Sleep -Milliseconds 100 }
    }
    Assert-View ($null -ne $exitButton) 'PB: main-window terminal exit confirmation missing'
    $exitButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Pb-Confirm '继续编辑'
    $app.Refresh()
    Assert-View (!$app.HasExited -and (Pb-Text 'PlaybookYamlText') -eq 'name: closing-draft') 'PB: main-window close lost a draft'
    Pb-Invoke $pb 'PlaybookNew'
    Pb-Confirm '放弃修改'
    [void](Api "playbooks/$uiName" $null 'Delete')
    [void](Api "playbooks/$originalName" $null 'Delete')
    Write-Host 'PB UI PASS YAML, advanced edit, overwrite, save as, conflict, preview invalidation and cancelled switch/close'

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

    # A daemon replacement must not close a dirty child or leave it bound to
    # a disposed client. Restart only this fixture daemon, then rediscover.
    Pb-SetText $pb 'PlaybookYamlText' 'name: identity-draft'
    $fixtureCli = Join-Path $Package 'tools/agent2ssh.exe'
    & $fixtureCli daemon stop
    Assert-View ($LASTEXITCODE -eq 0) 'PB: fixture daemon stop failed'
    Write-Host 'PB fixture daemon stopped'
    & $fixtureCli daemon start
    Assert-View ($LASTEXITCODE -eq 0) 'PB: fixture daemon restart failed'
    Write-Host 'PB fixture daemon restarted'
    Pb-Wait { (Pb-Text 'PlaybookBindingStatus') -like '*daemon 已更换或断开*' } 'daemon replacement invalidates window'
    Write-Host 'PB stale daemon window invalidated'
    Assert-View ((Pb-Text 'PlaybookYamlText') -eq 'name: identity-draft' -and !(Pb-Control $pb 'PlaybookSave').Current.IsEnabled -and !(Pb-Control $pb 'PlaybookDryRun').Current.IsEnabled) 'PB: daemon replacement lost draft or left actions enabled'
    $pb.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Pb-Confirm '放弃修改'
    Write-Host 'PB UI PASS main-window close and daemon replacement preserve dirty draft'
}
