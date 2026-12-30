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
        '05-execution' {
            $initial=$Root.Current.BoundingRectangle
            $scale=[WuiCapture]::GetDpiForWindow($Root.Current.NativeWindowHandle)/96.0
            (Wait-WuiElement BatchPane $Root).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Start-Sleep -Milliseconds 450
            Invoke-WuiButton SelectFilteredButton $Root
            if((Get-WuiElement $Root ExecBatchSelectionNote).Current.Name -notmatch '已选 [1-9]'){throw 'No batch selection'}
            foreach($size in @(@(820,576),@(720,480))){
                Set-WuiSize $Root $size[0] $size[1]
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
        }
        '07-topology' {
            Set-WuiSize $Root 510 460
            Assert-WuiBounds $Root TopologyReset 28 40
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

function Test-WuiHostSelection($Root){
    $list=Wait-WuiElement HostList $Root
    $choices=$list.FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition)
    $row=$choices|Where-Object {$_.Current.Name -like 'prod-gateway-region-A*'}|Select-Object -First 1
    if(!$row){throw 'Long test alias missing'}
    $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 350
    foreach($h in 490,430,400){
        Set-WuiSize $Root 1050 $h
        Assert-WuiBounds $Root HostList 74
        Assert-WuiBounds $Root OpenHost 28 88
    }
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
        $testCommand=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,'echo Review-east')
        $command=$Root.FindFirst([Windows.Automation.TreeScope]::Descendants,$testCommand)
        if(!$command -or $command.Current.BoundingRectangle.Height -lt 14*$dpi/96){throw 'First pending request is not readable'}
        Save-WuiFrame 'geometry-pending' $Root
        Set-WuiSize $Root $Width $Height
    }
    $filter.SetValue('sample-west')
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
    Set-WuiSize $Root 720 400
    if(Get-WuiElement $Root HostList){Invoke-WuiButton HostsTab $Root}
    Assert-WuiBounds $Root FileLocalList 60
    Save-WuiFrame 'compact-shell-files' $Root
    Invoke-WuiButton FileExpand $Root
    if(Get-WuiElement $Root FileLocalList){throw 'Could not return to the shell'}
    Assert-WuiBounds $Root SinglePaneTitle 12
    Save-WuiFrame 'compact-shell-return' $Root
}
