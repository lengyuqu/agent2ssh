# Called by review-winui-polish.ps1 with an isolated profile and UI. All sizes are DIP.
function Set-WuiSize($Root,[int]$WidthDip,[int]$HeightDip){
    $handle=$Root.Current.NativeWindowHandle
    $scale=[WuiCapture]::GetDpiForWindow($handle)/96.0
    if($Root.Current.ProcessId -ne $app.Id -or
        ![WuiCapture]::SetWindowPos($handle,0,36,36,[int]($WidthDip*$scale),[int]($HeightDip*$scale),0)){
        throw 'Cannot resize test window'
    }
    Start-Sleep -Milliseconds 440
    $r=$Root.Current.BoundingRectangle
    if([Math]::Abs($r.Width/$scale-$WidthDip) -gt 2 -or [Math]::Abs($r.Height/$scale-$HeightDip) -gt 2){
        throw "Window did not reach $WidthDip x $HeightDip DIP"
    }
}

function Assert-WuiBounds($Root,[string]$Id,[int]$MinHeight,[int]$MinWidth=18){
    # Disabled controls still need to be legible. Do not wait for them to be enabled.
    $el=Get-WuiElement $Root $Id
    $r=$el.Current.BoundingRectangle
    $w=$Root.Current.BoundingRectangle
    $scale=[WuiCapture]::GetDpiForWindow($Root.Current.NativeWindowHandle)/96.0
    if(!$el -or $el.Current.IsOffscreen -or $r.IsEmpty -or !$w.Contains($r) -or
        $r.Height+1 -lt $MinHeight*$scale -or $r.Width+1 -lt $MinWidth*$scale){
        throw "$Id outside visible area or too small ($r, window $w)"
    }
    "PASS $Id $([math]::Round($r.Width/$scale)) x $([math]::Round($r.Height/$scale)) DIP"
}

function Test-WuiOutput($Root){
    $box=Wait-WuiElement OutputBox $Root
    Assert-WuiBounds $Root OutputBox 60
    Assert-WuiBounds $Root ErrorBox 60
    $document=$box.GetCurrentPattern([Windows.Automation.TextPattern]::Pattern).DocumentRange
    $marker=$document.FindText('WUI_SCREEN_CHECK',$false,$false)
    if(!$marker -or !@($marker.GetBoundingRectangles() | Where-Object {
        $box.Current.BoundingRectangle.IntersectsWith($_) -and $_.Height -ge 10
    }).Count){throw 'The marker is not visible in standard output'}
}

function Test-WuiChildLayout([string]$Name,$Root){
    switch($Name){
        '04-files' {
            Test-WuiTimestamp $Root 'timestamp-initial'
            $picked=Wait-WuiElement 'IndependentFilesLeftEntry:readme.md' $Root
            $picked.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Set-WuiSize $Root 680 465
            Assert-WuiBounds $Root 'IndependentFilesLeftEntry:readme.md' 24
            foreach($side in 'Left','Right'){
                $list=Wait-WuiElement "IndependentFiles${side}Entries" $Root
                $type=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,
                    [Windows.Automation.ControlType]::ListItem)
                $visible=@($list.FindAll([Windows.Automation.TreeScope]::Descendants,$type) | Where-Object {
                    !$_.Current.IsOffscreen -and $_.Current.BoundingRectangle.Height -ge 24*$dpi/96
                })
                if($visible.Count -lt 5){throw "$side pane: fewer than five full-height entries"}
                Assert-WuiBounds $Root "IndependentFiles${side}Entries" 136
            }
        }
        'service-Palette' {
            Test-WuiPaletteSpace $Root
        }
        '05-execution' {
            $initial=$Root.Current.BoundingRectangle
            $scale=[WuiCapture]::GetDpiForWindow($Root.Current.NativeWindowHandle)/96.0
            (Wait-WuiElement BatchPane $Root).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Start-Sleep -Milliseconds 450
            Invoke-WuiButton SelectFilteredButton $Root
            if((Get-WuiElement $Root ExecBatchSelectionNote).Current.Name -notmatch '已选 [1-9]'){throw 'No batch selection'}
            foreach($size in @(@(820,576),@(720,480))){
                Set-WuiSize $Root $size[0] $size[1]
                Assert-WuiBounds $Root ExecBatchTargetsExpander 26 65
                Assert-WuiBounds $Root RunBatch 30
                Assert-WuiBounds $Root BackgroundBatch 30
                Assert-WuiBounds $Root BatchTargets 60
                if(Get-WuiElement $Root RunSingle){throw 'Single run exposed in batch mode'}
                Save-WuiFrame "geometry-batch-$($size[0])" $Root
            }
            Set-WuiSize $Root ($initial.Width/$scale) ($initial.Height/$scale)
            Invoke-WuiButton ClearBatchSelectionButton $Root
            (Wait-WuiElement SinglePane $Root).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Start-Sleep -Milliseconds 450
            $mode=Wait-WuiElement ExecutionLocalMode $Root
            $toggle=$mode.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
            if($toggle.Current.ToggleState -ne 'On'){$toggle.Toggle()}
            Start-Sleep -Milliseconds 400
            if($toggle.Current.ToggleState -ne 'On'){throw 'Not on a local target'}
            $inputBox=Wait-WuiElement ExecutionCommand $Root
            $draft=$inputBox.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
            $draft.SetValue('echo WUI_SCREEN_CHECK')
            Start-Sleep -Milliseconds 450
            Invoke-WuiButton RunSingle $Root
            for($i=0;$i -lt 75;$i++){
                $text=(Wait-WuiElement OutputBox $Root).GetCurrentPattern([Windows.Automation.TextPattern]::Pattern)
                if($text.DocumentRange.FindText('WUI_SCREEN_CHECK',$false,$false)){break}
                Start-Sleep -Milliseconds 150
            }
            $expander=(Wait-WuiElement ExecInputOptions $Root).GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
            $expander.Expand()
            Start-Sleep -Milliseconds 500
            Test-WuiOutput $Root
            Save-WuiFrame 'geometry-expanded' $Root
            foreach($h in 590,576){
                Set-WuiSize $Root 820 $h
                Test-WuiOutput $Root
                Save-WuiFrame "geometry-expanded-$h" $Root
            }
            $expander.Collapse()
            Start-Sleep -Milliseconds 400
            Test-WuiOutput $Root
            Save-WuiFrame 'geometry-output' $Root
            $ping=Wait-WuiElement PingPane $Root
            $ping.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Start-Sleep -Milliseconds 400
            foreach($id in 'ExecutionCommand','RiskBadge','PreviewRisk','RunSingle','CopyResult'){
                $node=Get-WuiElement $Root $id
                if($node -and !$node.Current.IsOffscreen){throw "Ping exposed $id"}
            }
            Save-WuiFrame 'geometry-ping' $Root
            (Wait-WuiElement SinglePane $Root).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Start-Sleep -Milliseconds 380
            if($draft.Current.Value.Trim() -ne 'echo WUI_SCREEN_CHECK'){throw 'Switching modes lost the draft'}
            $draft.SetValue('')
        }
        '07-playbooks' {
            Set-WuiSize $Root 820 550
            Invoke-WuiButton PlaybookYamlToggle $Root
            Assert-WuiBounds $Root PlaybookYamlText 90
            Assert-WuiBounds $Root PlaybookYamlApply 28
            Save-WuiFrame 'geometry-yaml' $Root
            Set-WuiSize $Root 820 520
            $yaml=(Wait-WuiElement PlaybookYamlText $Root).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
            $original=$yaml.Current.Value
            $yaml.SetValue('invalid: [[')
            Invoke-WuiButton PlaybookYamlApply $Root
            $null=Wait-WuiElement PlaybookYamlErrorDetails $Root
            if((Get-WuiElement $Root PlaybookSave).Current.IsEnabled){throw 'Unapplied YAML can be saved'}
            (Wait-WuiElement PlaybookMetadata $Root).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
            Start-Sleep -Milliseconds 400
            Assert-WuiBounds $Root PlaybookHost 28
            Assert-WuiBounds $Root PlaybookRun 28
            Save-WuiFrame 'geometry-yaml-error' $Root
            $yaml.SetValue($original)
            Start-Sleep -Milliseconds 250
            Invoke-WuiButton PlaybookYamlToggle $Root
            if((Get-WuiElement $Root PlaybookYamlErrorDetails) -or
                (Get-WuiElement $Root PlaybookResult).Current.HelpText -like '*YAML 未应用*'){
                throw 'Stale YAML error after restoring the baseline'
            }
        }
        '07-topology' {
            Set-WuiSize $Root 510 460
            Assert-WuiBounds $Root TopologyReset 28 40
            Invoke-WuiButton TopologyFit $Root
            $before=[int](Get-WuiElement $Root TopologyZoomLevel).Current.Name.TrimEnd('%')
            Set-WuiSize $Root 516 462
            $after=[int](Get-WuiElement $Root TopologyZoomLevel).Current.Name.TrimEnd('%')
            if([Math]::Abs($before-$after) -gt 3){throw "Fit jumped from $before to $after"}
            $alias='prod-gateway-region-A-node-07'
            $node=Wait-WuiElement "TopologyRow-Host:$alias" $Root
            $node.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Start-Sleep -Milliseconds 650
            (Wait-WuiElement TopologySearch $Root).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('region-A')
            Start-Sleep -Milliseconds 650
            Assert-WuiBounds $Root "TopologyNode-Host:$alias" 26 70
            $graph=(Get-WuiElement $Root TopologyGraph).Current.BoundingRectangle
            if(!$graph.Contains((Get-WuiElement $Root "TopologyNode-Host:$alias").Current.BoundingRectangle)){
                throw 'The only matching node is outside the viewport'
            }
            Save-WuiFrame 'topology-filter' $Root
        }
        'service-Tunnels' {
            $null=Wait-WuiElement RegisteredTunnelsRefresh $Root
            Invoke-WuiButton RegisteredTunnelsRefresh $Root
            $null=Wait-WuiElement RegisteredTunnelsRefresh $Root
            if((Get-WuiElement $Root RegisteredTunnelsService).Current.Name -notlike '*lab-node*' -or
               (Get-WuiElement $Root RegisteredTunnelsStatus).Current.Name -notlike '*暂无隧道*' -or
               (Get-WuiElement $Root RegisteredTunnelsControl).Current.IsEnabled){throw 'Unbound or stale tunnel actions'}
        }
        'service-Settings' {
            $box=Wait-WuiElement RegisteredSettingsService $Root
            $expand=$box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
            $expand.Expand()
            Start-Sleep -Milliseconds 400
            $itemByName=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,'lab-node')
            $item=$box.FindFirst([Windows.Automation.TreeScope]::Descendants,$itemByName)
            try{$item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()}
            catch [System.Management.Automation.MethodInvocationException]{ $selectionError=$_.Exception.Message }
            # The picker may be rebuilt during binding. Never select or submit twice.
            $list=Wait-WuiElement RegisteredSettingsSnapshotList $Root
            for($i=0;$i -lt 50;$i++){
                $rows=$list.FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition)
                if($rows.Count -and $rows[0].Current.Name -like '*wui-snapshot*'){break}
                Start-Sleep -Milliseconds 180
            }
            if(!$rows.Count -or $rows[0].Current.Name -notlike '*wui-snapshot*' -or
                (Get-WuiElement $Root RegisteredSettingsSource).Current.Name -notlike '*lab-node*'){
                throw "No bound test snapshot $selectionError"
            }
            $rows[0].GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            foreach($size in @(@(680,500),@(620,440))){
                Set-WuiSize $Root $size[0] $size[1]
                Assert-WuiBounds $Root RegisteredSettingsSnapshotList 44
                foreach($id in 'RegisteredSettingsSnapshotRestore','RegisteredSettingsSnapshotDelete'){
                    Assert-WuiBounds $Root $id 28
                }
                if($rows[0].Current.IsOffscreen -or $rows[0].Current.BoundingRectangle.Height -lt 24*$dpi/96){
                    throw 'Selected snapshot is not readable'
                }
                Save-WuiFrame "geometry-snapshot-$($size[0])" $Root
            }
            # Open and cancel only. A result message now occupies space above the list.
            Invoke-WuiButton RegisteredSettingsSnapshotCreate $Root
            $dialog=Wait-WuiElement RegisteredSettingsConfirm $Root
            Invoke-WuiButton CloseButton $dialog
            if((Get-WuiElement $Root RegisteredSettingsResult).Current.Name -notlike '*已取消*' -or
                !$rows[0].GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected){
                throw 'Cancelled dialog lost its feedback or snapshot selection'
            }
            Assert-WuiBounds $Root RegisteredSettingsSnapshotList 44
            Assert-WuiBounds $Root RegisteredSettingsSnapshotRestore 28
            Save-WuiFrame 'geometry-cancelled' $Root
            (Wait-WuiElement RegisteredSettingsRecordings $Root).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
            Start-Sleep -Milliseconds 400
            foreach($id in 'RegisteredSettingsRecordingToggle','RegisteredSettingsRecordingReplay','RegisteredSettingsRecordingDelete'){
                Assert-WuiBounds $Root $id 28
            }
            Save-WuiFrame 'geometry-recording' $Root
        }
        'service-Files' {
            Set-WuiSize $Root 780 570
            Assert-WuiBounds $Root RegisteredFilesQueueRows 44
            Assert-WuiBounds $Root RegisteredFilesQueueStatus 16
            Assert-WuiBounds $Root RegisteredFilesQueueMore 26
        }
        default {return}
    }
    Save-WuiFrame "compact-$Name" $Root
    if($Name -eq '04-files'){
        Set-WuiSize $Root 1150 700
        Test-WuiTimestamp $Root 'timestamp-resized'
        Invoke-WuiButton IndependentFilesLeftGo $Root
        Test-WuiTimestamp $Root 'timestamp-reload'
    }
}

function Test-WuiSettingsLayout($Root){
    $titles=@('标准 / 紧凑 / 专注','Ctrl+Shift+1/2/3')
    $rects=foreach($title in $titles){
        $match=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$title)
        $entry=$Root.FindFirst([Windows.Automation.TreeScope]::Descendants,$match)
        if(!$entry){throw "Shortcut not found $title"}
        $scroll=$null
        if($entry.TryGetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern,[ref]$scroll)){
            $scroll.ScrollIntoView()
            Start-Sleep -Milliseconds 180
        }
        $entry
    }
    if($rects[0].Current.BoundingRectangle.IsEmpty -or $rects[1].Current.BoundingRectangle.IsEmpty -or
       $rects[0].Current.BoundingRectangle.IntersectsWith($rects[1].Current.BoundingRectangle)){throw 'Shortcut overlaps label'}
    'PASS layout label and keycap do not overlap'
}

function Test-WuiSearchClear($Root){
    $search=Wait-WuiElement SettingsSearch $Root
    $search.SetFocus()
    $value=$search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $value.SetValue('terminal')
    $clear=Wait-WuiElement SettingsSearchClear $Root
    $raw=[Windows.Automation.TreeWalker]::RawViewWalker
    function Read-ClearButtons($node){
        for($child=$raw.GetFirstChild($node); $child; $child=$raw.GetNextSibling($child)){
            if($child.Current.ControlType -eq [Windows.Automation.ControlType]::Button -and
               !$child.Current.BoundingRectangle.IsEmpty){ $child }
            Read-ClearButtons $child
        }
    }
    $buttons=@(Read-ClearButtons $search)
    if($buttons.Count -ne 1 -or $buttons[0].Current.AutomationId -ne 'SettingsSearchClear'){
        throw 'Expected one native search clear button'
    }
    (Wait-WuiElement SettingsSearchResult_Page_terminal $Root).SetFocus()
    Start-Sleep -Milliseconds 350
    Assert-WuiBounds $Root SettingsSearchClear 20
    Save-WuiFrame 'geometry-search' $Root
    $clear.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 400
    if($value.Current.Value -ne ''){throw 'Clear did not reset search'}
    if(!$search.Current.HasKeyboardFocus){throw 'Clear did not return focus to search'}
    'PASS single search clear, text and focus'
}

function Test-WuiHostContext($Root){
    function Select-ContextHost($alias){
        $list=Wait-WuiElement HostList $Root
        $row=$list.FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition) |
            Where-Object {$_.Current.Name -like "$alias*"} | Select-Object -First 1
        if(!$row){throw "Missing host $alias"}
        $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Start-Sleep -Milliseconds 500
    }
    function Wait-ContextText($window,$id,$pattern){
        for($i=0;$i -lt 45;$i++){
            $value=(Get-WuiElement $window $id).Current.Name
            if($value -match $pattern){return}
            Start-Sleep -Milliseconds 150
        }
        throw "$id did not match $pattern (actual $value)"
    }
    function Context-Input($window,$id){
        (Wait-WuiElement $id $window).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    }
    Select-ContextHost 'build-linux'
    Wait-ContextText $Root SelectedHostMemory '· 0$'
    Wait-ContextText $Root SelectedHostContextSummary 'sudo .*su '
    foreach($height in 400,512,514,720){
        Set-WuiSize $Root 1050 $height
        foreach($id in 'SelectedHostMemory','SelectedHostProfile','OpenHost'){Assert-WuiBounds $Root $id 22}
        Save-WuiFrame "context-$height" $Root
        Assert-WuiBounds $Root HostList 74
    }
    Invoke-WuiButton SelectedHostProfile
    $sudo=Wait-WuiElement HostProfile-sudo
    $sudo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Start-Sleep -Milliseconds 250
    $available=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,'可用')
    $choice=$sudo.FindFirst([Windows.Automation.TreeScope]::Descendants,$available)
    if(!$choice){throw 'Missing sudo state option'}
    $choice.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-WuiButton HostProfileSave
    Wait-ContextText $Root HostContextStatus '档案已保存'
    Save-WuiFrame 'profile'
    (Wait-WuiElement HostContextMemoryTab).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-WuiButton HostMemoryAdd
    (Context-Input $Root HostMemoryTitle).SetValue('WinUI 记忆')
    (Context-Input $Root HostMemoryBody).SetValue('**Markdown** 交接')
    Invoke-WuiButton CloseButton
    Invoke-WuiButton HostContextKeepEditing
    if((Context-Input $Root HostMemoryBody).Current.Value -cne '**Markdown** 交接'){throw 'Lost memory draft'}
    Invoke-WuiButton HostMemorySave
    Wait-ContextText $Root HostContextStatus '已保存|saved'
    Save-WuiFrame 'memory'
    Invoke-WuiButton HostMemoryArchive
    Invoke-WuiButton HostContextCancelAction
    Invoke-WuiButton HostMemoryBack
    $null=Wait-WuiElement HostMemoryResults
    Save-WuiFrame 'memory-list'
    Invoke-WuiButton CloseButton
    Wait-ContextText $Root SelectedHostMemory '· 1$'
    Wait-ContextText $Root SelectedHostContextSummary 'sudo 可用.*su 未知'
    Select-ContextHost 'dev-gateway'
    Wait-ContextText $Root SelectedHostMemory '· 0$'
    Wait-ContextText $Root SelectedHostContextSummary 'sudo 未知.*su 未知'
    Select-ContextHost 'build-linux'
    Wait-ContextText $Root SelectedHostMemory '· 1$'
    'PASS selected host summary, memory write and account switch'
    Invoke-WuiButton HostEditSelected
    (Context-Input $Root HostAliasInput).SetValue('unsaved-alias')
    foreach($tab in 'Profile','Memory'){
        Invoke-WuiButton "HostEditor$tab"
        $null=Wait-WuiElement $(if($tab -eq 'Profile'){'HostProfile-su'}else{'HostMemoryAdd'})
        Invoke-WuiButton CloseButton
        if((Context-Input $Root HostAliasInput).Current.Value -cne 'unsaved-alias'){throw 'Lost alias draft'}
    }
    Save-WuiFrame 'editor'
    (Context-Input $Root HostAliasInput).SetValue('build-linux')
    Invoke-WuiButton CloseButton
    'PASS related pages preserved the host editor draft'
    Invoke-WuiButton TopMenuTools
    Invoke-WuiButton MenuExecute
    $exec=Get-WuiChild
    $target=Wait-WuiElement SingleTarget $exec
    $target.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Start-Sleep -Milliseconds 350
    $match=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,'build-linux')
    $option=$target.FindFirst([Windows.Automation.TreeScope]::Descendants,$match)
    if(!$option){throw 'Synthetic execution host not found'}
    $option.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 400
    $draft=Context-Input $exec ExecutionCommand
    foreach($sample in @(@('mkfs.agent2ssh-fixture','每次执行'),@('echo denied-preview','禁止执行'),@('sudo id','需要审批'))){
        $draft.SetValue($sample[0])
        Invoke-WuiButton PreviewRisk $exec
        Wait-ContextText $exec RiskNotice $sample[1]
        Save-WuiFrame "preview-$($sample[1])" $exec
    }
    if(!$owned -or $health.pid -ne (Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 3).pid -or
       [IO.Path]::GetFileName($cfg) -notlike 'Agent2SSH-WUI-*'){throw 'Lost isolated fixture'}
    $headers=@{Authorization='Bearer '+[IO.File]::ReadAllText("$cfg/daemon.token").Trim()}
    $mode=Invoke-RestMethod "http://$addr/approval/mode" -NoProxy -TimeoutSec 5 -Method Put -Headers $headers -ContentType 'application/json' -Body '{"mode":"full"}'
    if($mode.mode -ne 'full'){throw 'Fixture mode did not change'}
    $draft.SetValue('sudo id -u')
    Invoke-WuiButton PreviewRisk $exec
    Wait-ContextText $exec RiskNotice '预计无需审批'
    $draft.SetValue('mkfs.agent2ssh-fixture')
    Invoke-WuiButton PreviewRisk $exec
    Wait-ContextText $exec RiskNotice '每次执行'
    $draft.SetValue('')
    $exec.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
    Invoke-WuiButton ApprovalsTab
    Wait-ContextText $Root ApprovalModeWarningText '终端高风险.*内置极高风险.*仍需确认'
    Assert-WuiBounds $Root ApprovalModeWarningText 12
    Save-WuiFrame 'full-warning'
    'PASS preview distinguishes critical approvals, hard blocks and high risk'
}

function Test-WuiHostSelection($Root){
    $list=Wait-WuiElement HostList $Root
    $choices=$list.FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition)
    $row=$choices|Where-Object {$_.Current.Name -like 'prod-gateway-region-A*'}|Select-Object -First 1
    if(!$row){throw 'Long test alias missing'}
    $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 350
    $previous=0
    foreach($h in 400,430,490,512,514,516){
        $previousSlot=$previous
        Set-WuiSize $Root 1050 $h
        Assert-WuiBounds $Root HostList 74
        Assert-WuiBounds $Root OpenHost 28 88
        $previous=(Get-WuiElement $Root HostList).Current.BoundingRectangle.Height
        if($previous+4*$dpi/96 -lt $previousSlot){throw "Increasing height to $h shrank the host list"}
        if($h -in 512,514){Save-WuiFrame "sidebar-$h" $Root}
    }
    Set-WuiSize $Root 1050 400
    Save-WuiFrame 'geometry-sidebar' $Root
    Set-WuiSize $Root $Width $Height
}

function Test-WuiApprovalLayout($Root){
    Start-Sleep -Milliseconds 650
    if($ReviewState -eq 'Empty'){
        if((Get-WuiElement $Root ApprovalHistoryScope).Current.Name -notlike '*0 / 0*' -or
           (Get-WuiElement $Root RejectVisible)){throw 'Incorrect review empty state'}
        return
    }
    $filter=(Wait-WuiElement ApprovalFilter $Root).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    if($ReviewState -eq 'Pending'){
        Set-WuiSize $Root 720 400
        Assert-WuiBounds $Root ReviewCardsScroll 154
        Assert-WuiBounds $Root ApprovalModeJump 24
        $filter.SetValue('sample-1')
        Start-Sleep -Milliseconds 500
        if((Get-WuiElement $Root RejectVisible).Current.Name -notlike '*4*'){throw 'Incorrect pending filter scope'}
        $testCommand=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,'echo Review-1 simulated approval only')
        $command=$Root.FindFirst([Windows.Automation.TreeScope]::Descendants,$testCommand)
        if(!$command -or $command.Current.BoundingRectangle.Height -lt 14*$dpi/96){throw 'First pending request is not readable'}
        if($command.Current.BoundingRectangle.Height -lt 26*$dpi/96){throw 'Expected a visible two-line command'}
        $suffix=$command.Current.AutomationId.Substring('Command-'.Length)
        Assert-WuiBounds $Root "Approve-$suffix" 30
        Assert-WuiBounds $Root "Reject-$suffix" 30
        Save-WuiFrame 'geometry-pending' $Root
        Set-WuiSize $Root $Width $Height
    }
    $filter.SetValue($(if($ReviewState -eq 'Pending'){'sample-12'}else{'sample-west'}))
    Start-Sleep -Milliseconds 500
    if($ReviewState -eq 'History'){
        if((Get-WuiElement $Root ApprovalHistoryScope).Current.Name -notlike '*1 / 2*' -or (Get-WuiElement $Root RejectVisible)){
            throw 'Filtering history changed pending controls or missed a record'
        }
    }elseif((Get-WuiElement $Root RejectVisible).Current.Name -notlike '*1*'){throw 'Batch scope did not follow the pending filter'}
    Save-WuiFrame 'geometry-approval-filter' $Root
    $filter.SetValue('no-match-test')
    Start-Sleep -Milliseconds 400
    if(Get-WuiElement $Root RejectVisible){throw 'Reject all visible without matching requests'}
    $filter.SetValue('')
    "PASS $ReviewState review filter and action scope"
}

function Test-WuiLocalPreview($Root){
    Invoke-WuiButton WelcomeLocalEnvironment $Root
    (Wait-WuiElement 'TerminalEnvironment-local:cmd' $Root).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-WuiButton PrimaryButton $Root
    Start-Sleep -Seconds 2
    Invoke-WuiButton FilesToggle $Root
    $path=(Wait-WuiElement FileLocalPath $Root).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $path.SetValue("$cfg\examples")
    Invoke-WuiButton FileLocalGo $Root
    $list=Wait-WuiElement FileLocalList $Root
    $type=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,
        [Windows.Automation.ControlType]::ListItem)
    for($i=0;$i -lt 50;$i++){
        $item=$list.FindAll([Windows.Automation.TreeScope]::Children,$type)|
            Where-Object {$_.Current.Name -like '*readme.md*'}|Select-Object -First 1
        if($item -and $path.Current.Value -eq "$cfg\examples"){break}
        Start-Sleep -Milliseconds 160
    }
    if(!$item -or $path.Current.Value -ne "$cfg\examples"){throw 'No synthetic directory'}
    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-WuiButton FileMore $Root
    if(Get-WuiElement $Root PreviewRemoteFile){throw 'Duplicate preview entry in More'}
    Send-WuiKey $Root '{ESC}'
    foreach($pass in 'first','again'){
        Invoke-WuiButton FileLocalPreview $Root
        $null=Wait-WuiElement FilePreviewFind $Root
        Start-Sleep -Milliseconds 550
        $box=Wait-WuiElement FilePreviewText $Root
        $doc=$box.GetCurrentPattern([Windows.Automation.TextPattern]::Pattern).DocumentRange
        if(!$doc.FindText('WinUI preview readability',$false,$false)){throw 'Missing test document'}
        Save-WuiFrame "preview-$pass" $Root
        $bitmap=[Drawing.Bitmap]::new("$out/preview-$pass.png")
        try{
            $r=$box.Current.BoundingRectangle
            $w=$Root.Current.BoundingRectangle
            $x=[int]($r.X-$w.X)
            $y=[int]($r.Y-$w.Y)
            # Sample only the interior containing the first line, excluding borders and scrollbars.
            $lo=1.0; $hi=0.0
            $curve=foreach($v in 0..255){
                $s=$v/255.0
                if($s -le 0.04045){$s/12.92}else{[math]::Pow(($s+0.055)/1.055,2.4)}
            }
            $values=[Collections.Generic.List[double]]::new()
            for($dy=4;$dy -lt [Math]::Min($r.Height-4,30*$dpi/96);$dy++){
                for($dx=6;$dx -lt [Math]::Min($r.Width-12,300*$dpi/96);$dx++){
                    $color=$bitmap.GetPixel($x+$dx,$y+$dy)
                    $values.Add(.2126*$curve[$color.R]+.7152*$curve[$color.G]+.0722*$curve[$color.B])
                }
            }
            if($values.Count -lt 500){throw 'Not enough visible preview pixels'}
            $values.Sort()
            $lo=$values[20];$hi=$values[$values.Count-21]
            $ratio=($hi+.05)/($lo+.05)
            if($ratio -lt 4.5){throw "Low contrast $pass $ratio"}
            "PASS $pass $Theme / $PreviewPalette contrast $([Math]::Round($ratio,2))"
        }finally{$bitmap.Dispose()}
        Invoke-WuiButton FilePreviewClose $Root
    }
    foreach($height in 520,500,490,400){
        Set-WuiSize $Root 720 $height
        if((Get-WuiElement $Root FileExpand).Current.Name -ne '返回终端'){throw "Tiny terminal reappeared at $height"}
        Assert-WuiBounds $Root FileLocalList 60
    }
    if(Get-WuiElement $Root HostList){Invoke-WuiButton HostsTab $Root}
    Assert-WuiBounds $Root FileLocalList 60
    Save-WuiFrame 'compact-shell-files' $Root
    Invoke-WuiButton FileExpand $Root
    if(Get-WuiElement $Root FileLocalList){throw 'Could not return to the shell'}
    Assert-WuiBounds $Root SinglePaneTitle 12
    Save-WuiFrame 'compact-shell-return' $Root
    Invoke-WuiButton FilesToggle $Root
    Start-Sleep -Milliseconds 500
    $list=Wait-WuiElement FileLocalList $Root
    $selected=$list.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    if($selected.Count -ne 1 -or $selected[0].Current.Name -notlike '*readme.md*' -or
        $selected[0].Current.IsOffscreen -or $selected[0].Current.BoundingRectangle.Height -lt 24*$dpi/96 -or
        !$list.Current.BoundingRectangle.Contains($selected[0].Current.BoundingRectangle)){
        throw 'Reopening files lost the selected file or left it outside the viewport'
    }
    Save-WuiFrame 'compact-shell-reopen' $Root
}

# Compare the actual rendered timestamp with its accessible name. UIA always reports
# the full string, including when the on-screen text has incorrectly stayed at MM-dd.
function Test-WuiTimestamp($Root,[string]$Capture){
    Save-WuiFrame $Capture $Root
    $list=Wait-WuiElement IndependentFilesLeftEntries $Root
    $texts=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,
        [Windows.Automation.ControlType]::Text)
    $scale=$dpi/96.0
    $target=$list.FindAll([Windows.Automation.TreeScope]::Descendants,$texts) | Where-Object {
        $_.Current.Name -match '^\d{4}-\d\d-\d\d \d\d:\d\d$' -and
        !$_.Current.IsOffscreen -and $_.Current.BoundingRectangle.Width -ge 112*$scale -and
        $_.Current.BoundingRectangle.Height -gt 14*$scale
    } | Select-Object -First 1
    if(!$target){throw 'Missing accessible timestamp in the wide file column'}
    $r=$target.Current.BoundingRectangle
    $w=$Root.Current.BoundingRectangle
    $image=[Drawing.Bitmap]::new("$out/$Capture.png")
    try{
        $x=[int]($r.Left-$w.Left);$y=[int]($r.Top-$w.Top)
        $first=$r.Width;$last=0
        for($dy=1;$dy -lt $r.Height-1;$dy++){
            $bg=$image.GetPixel($x+1,$y+$dy)
            for($dx=3;$dx -lt $r.Width;$dx++){
                $c=$image.GetPixel($x+$dx,$y+$dy)
                if([math]::Abs($c.R-$bg.R)+[math]::Abs($c.G-$bg.G)+[math]::Abs($c.B-$bg.B) -gt 80){
                    if($dx -lt $first){$first=$dx}
                    if($dx -gt $last){$last=$dx}
                }
            }
        }
        $span=($last-$first+1)/$scale
        if($span -lt 80){throw "Only $span DIP of the timestamp was drawn"}
        "PASS $Capture timestamp ink $span DIP"
    }finally{$image.Dispose()}
}

function Test-WuiPaletteSpace($Root){
    $box=Wait-WuiElement RegisteredPaletteService $Root
    $expand=$box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    Start-Sleep -Milliseconds 350
    $choice=$box.FindFirst([Windows.Automation.TreeScope]::Descendants,
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,'lab-node'))
    if(!$choice){throw 'Missing test registration'}
    try{$choice.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()}
    catch [System.Management.Automation.MethodInvocationException]{$selectorError=$_.Exception.Message}
    $null=Wait-WuiElement RegisteredPaletteHosts $Root
    $selected=$box.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    if($selected.Count -ne 1 -or $selected[0].Current.Name -ne 'lab-node'){throw "Wrong service $selectorError"}
    $query=(Wait-WuiElement RegisteredPaletteQuery $Root).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    foreach($size in @(@(680,500),@(510,410))){
        Set-WuiSize $Root $size[0] $size[1]
        foreach($term in '','>ssh_exec'){
            $query.SetValue($term)
            Start-Sleep -Milliseconds 400
            Assert-WuiBounds $Root RegisteredPaletteResults 50
            Assert-WuiBounds $Root RegisteredPaletteOpen 28
            if(!$term){Assert-WuiBounds $Root RegisteredPaletteHosts 42}
            $results=Get-WuiElement $Root RegisteredPaletteResults
            $type=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,
                [Windows.Automation.ControlType]::ListItem)
            $visible=@($results.FindAll([Windows.Automation.TreeScope]::Descendants,$type)|Where-Object{
                !$_.Current.IsOffscreen -and $_.Current.BoundingRectangle.Height -ge 24*$dpi/96
            })
            if(!$visible.Count){throw 'No visible tool rows'}
            Save-WuiFrame "tools-$($size[0])-$($term.Length)" $Root
        }
    }
}
