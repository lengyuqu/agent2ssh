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
            Set-WuiSize $Root 680 465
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
        '05-execution' {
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
            Invoke-WuiButton PlaybookYamlToggle $Root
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
    Save-WuiFrame 'geometry-search' $Root
    $clear.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 400
    if($value.Current.Value -ne '' -or !$search.Current.HasKeyboardFocus){throw 'Clear did not reset and refocus search'}
    'PASS single search clear, text and focus'
}
