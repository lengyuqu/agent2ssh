
# WUX-C UI Automation checks. Loaded by sftp-view.ps1 in the isolated SSH fixture.

function Test-ConfirmedFilePath([string]$id, [string]$path) {
    (Get-Control $id).Current.HelpText -ceq "当前目录 · $path"
}

function Invoke-FileMoreAction([string]$id) {
    Invoke-Button FileMore
    Invoke-Button $id
}

function Set-WuxFileLocalEntries([string]$local) {
    1..10 | ForEach-Object {
        [IO.File]::WriteAllText((Join-Path $local ('wux-{0:D2}.txt' -f $_)), "local $_")
    }
}

function Set-WuxFileReviewEntries([string]$local) {
    Set-WuxFileLocalEntries $local
    Send-PtyLine 'for i in 01 02 03 04 05 06 07 08 09 10; do printf "remote %s" "$i" > "wux-$i.txt"; done'
    Invoke-Button FileRemoteGo
    Wait-Review { (Get-Control FileRemoteList) -and (Find-FileEntry FileRemoteList 'wux-01.txt') } 'WUX-C remote test entries did not load'
}

function Move-WuxFileWindow([int]$width, [int]$height) {
    $scale = [WindowProbe]::GetDpiForWindow($hw) / 96.0
    Assert-View ([WindowProbe]::MoveWindow($hw, 40, 30, [int]($width*$scale), [int]($height*$scale), $true)) "Resize $width x $height"
    Wait-Ui 350
}

function Wux-Visible([string]$id) {
    $node = Get-Control $id
    $node -and !$node.Current.IsOffscreen -and $node.Current.BoundingRectangle.Height -gt 0
}

function Count-WuxFileRows([string]$listId) {
    if (!(Wux-Visible $listId)) { return 0 }
    $list = Get-Control $listId
    $scroll = $null
    if ($list.TryGetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern, [ref]$scroll) -and
        $scroll.Current.VerticallyScrollable) {
        $scroll.SetScrollPercent([System.Windows.Automation.ScrollPattern]::NoScroll, 0)
        Wait-Ui 100
    }
    $viewport = $list.Current.BoundingRectangle
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
    @($list.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition) | Where-Object {
        $row = $_.Current.BoundingRectangle
        !$_.Current.IsOffscreen -and $row.Height -ge 30 * ([WindowProbe]::GetDpiForWindow($hw)/96.0) -and
            $row.Top -ge ($viewport.Top - 1) -and $row.Bottom -le ($viewport.Bottom + 1)
    }).Count
}

function Save-WuxFileScreenshot([string]$name) {
    if (!$env:AGENT2SSH_WUX_C_EVIDENCE) { return }
    $directory = New-Item -ItemType Directory -Force -Path $env:AGENT2SSH_WUX_C_EVIDENCE
    $box = $window.Current.BoundingRectangle
    $bitmap = [Drawing.Bitmap]::new([int]$box.Width, [int]$box.Height)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen([int]$box.Left, [int]$box.Top, 0, 0, $bitmap.Size)
        $bitmap.Save((Join-Path $directory.FullName "$name.png"), [Drawing.Imaging.ImageFormat]::Png)
    } finally {
        $graphics.Dispose()
        $bitmap.Dispose()
    }
}

function Assert-WuxTwoBrowsers([string]$leftId, [string]$rightId, [int]$minimum, [string]$description) {
    $leftCount = Count-WuxFileRows $leftId
    $rightCount = Count-WuxFileRows $rightId
    Assert-View ($leftCount -ge $minimum -and $rightCount -ge $minimum) "$description left=$leftCount right=$rightCount"
    Write-Host "PASS $description · complete rows $leftCount/$rightCount"
}

function Test-WuxTerminalFileLayout([string]$local, [string]$remote) {
    $geometry = $window.Current.BoundingRectangle
    try {
        Move-WuxFileWindow 986 730
        Assert-WuxTwoBrowsers FileLocalList FileRemoteList 3 'WUX-05 terminal 986×730 before transfer'
        Save-WuxFileScreenshot 'wux-05-default'
        Select-FileEntry FileLocalList 'wux-01.txt'
        $normal = (Get-Control FileLocalList).Current.BoundingRectangle.Height
        Invoke-Button FileExpand
        Assert-View ((Get-Control FileLocalList).Current.BoundingRectangle.Height -gt $normal) 'File expand did not add room'
        Invoke-Button FileExpand
        Assert-View ([Math]::Abs((Get-Control FileLocalList).Current.BoundingRectangle.Height - $normal) -le 2) 'File expand did not restore the previous height'

        Move-WuxFileWindow 760 540
        if (Wux-Visible FileBrowserSwitch) {
            if (!(Wux-Visible FileLocalList)) { Invoke-Button FileBrowserSwitch }
            Assert-View ((Count-WuxFileRows FileLocalList) -ge 1) 'WUX-05 narrow local list is clipped'
            Invoke-Button FileBrowserSwitch
            Assert-View ((Count-WuxFileRows FileRemoteList) -ge 1) 'WUX-05 narrow remote list is clipped'
        } else {
            Assert-WuxTwoBrowsers FileLocalList FileRemoteList 1 'WUX-05 terminal 760×540'
        }
        Save-WuxFileScreenshot 'wux-05-narrow'

        Move-WuxFileWindow 1440 960
        Assert-WuxTwoBrowsers FileLocalList FileRemoteList 3 'WUX-05 terminal 1440×960'
        Assert-View ((FilePathValue FileLocalPath) -ceq $local -and (FilePathValue FileRemotePath) -ceq $remote) 'Resize changed a confirmed path'
        $selection = (Find-FileEntry FileLocalList 'wux-01.txt').GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        Assert-View $selection.Current.IsSelected 'Resize discarded the selection'
        Save-WuxFileScreenshot 'wux-05-wide'
    } finally {
        [void][WindowProbe]::MoveWindow($hw, [int]$geometry.Left, [int]$geometry.Top, [int]$geometry.Width, [int]$geometry.Height, $true)
        Wait-Ui 350
    }
}

function Test-WuxUnconfirmedTarget([string]$remote) {
    Select-FileEntry FileLocalList 'wux-01.txt'
    Set-FileField FileRemotePath "$remote/wux-missing-path"
    Assert-View (!(Get-Control FileUpload).Current.IsEnabled) 'An unconfirmed SFTP path enabled upload'
    Invoke-Button FileRemoteGo
    Wait-Review {
        $status = Get-Label FileStatus
        $status -and $status -notlike '*正在读取目录*' -and
            !(Get-Control FileUpload).Current.IsEnabled -and
            (Get-Control FileRemotePath).Current.HelpText -like '目录尚待确认*'
    } 'An invalid SFTP path enabled upload or lost the failure state'
    Save-WuxFileScreenshot 'wux-05-unconfirmed'
    Set-FileField FileRemotePath $remote
    Invoke-Button FileRemoteGo
    Wait-Review { Test-ConfirmedFilePath FileRemotePath $remote } 'The original SFTP path did not recover'

    Select-FileEntry FileLocalList 'wux-01.txt'
    Invoke-Button FileUpload
    Wait-Review { Wux-Visible FileSerialTransferSummary } 'Overwrite review did not open'
    Invoke-Button CloseButton
    Wait-Review { (Get-Label FileStatus) -like '*未派发任何文件*' } 'Conflict cancellation did not return without dispatch'
    Assert-View (!(Wux-Visible FileQueueButton)) 'Conflict cancellation created a transfer record'
    Write-Host 'PASS WUX-05 unconfirmed path blocks upload and conflict cancellation leaves no queue item'
}

function Test-WuxTransferQueue([string]$fileName) {
    $geometry = $window.Current.BoundingRectangle
    try {
        Move-WuxFileWindow 986 730
        Assert-View (Wux-Visible FileQueueButton) 'Transfer summary is missing on the originating pane'
        Assert-View (!(Wux-Visible FileTransferQueue)) 'Completed queue occupies directory space by default'
        Invoke-Button FileQueueButton
        Wait-Review { (Wux-Visible FileTransferQueue) -and (Get-Label FileQueueSummary) -like '*目标*' } 'Queue details did not open with the bound target'
        Assert-View ((Get-Control FileQueueItem1).Current.HelpText -like "*$fileName*") 'Queue file row does not carry the completed file identity'
        Save-WuxFileScreenshot 'wux-05-queue'
        Send-Keys '{ESC}'
        Wait-Review { !(Wux-Visible FileTransferQueue) } 'Escape did not return to the directory'
        Assert-WuxTwoBrowsers FileLocalList FileRemoteList 3 'WUX-05 terminal 986×730 after transfer'
        Save-WuxFileScreenshot 'wux-05-completed'
    } finally {
        [void][WindowProbe]::MoveWindow($hw, [int]$geometry.Left, [int]$geometry.Top, [int]$geometry.Width, [int]$geometry.Height, $true)
        Wait-Ui 350
    }
}

function Select-WuxIndependentEndpoint([string]$alias) {
    $combo = Get-Control IndependentFilesRightEndpoint
    $expand = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    $endpointMatch = [System.Windows.Automation.AndCondition]::new(
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, $alias),
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty, $true))
    Wait-Review {
        $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $endpointMatch)
    } "Independent endpoint $alias is missing"
    $choice = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $endpointMatch)
    $choice.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    try { $expand.Collapse() } catch [InvalidOperationException] {}
    # The popup temporarily replaces the window's automation subtree. Wait for the
    # right-hand browser to finish switching away from its local endpoint.
    Wait-Review {
        (Wux-Visible IndependentFilesRightPath) -and
            (Get-Label IndependentFilesRightAddress) -like '*127.0.0.1*' -and
            (Get-Label IndependentFilesRightStatus) -like '共 * 项'
    } "Remote browser was not ready after selecting $alias"
}

function Test-WuxIndependentLayout([string]$local, [string]$remote) {
    Invoke-Button ManagementTab
    Invoke-Button OpenIndependentFilesButton
    $condition = [System.Windows.Automation.AndCondition]::new(
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id),
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Window))
    $id = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'IndependentFilesLeftEndpoint')
    $desktop = [System.Windows.Automation.AutomationElement]::RootElement
    $window = $null
    for ($attempt = 0; !$window -and $attempt -lt 20; $attempt++) {
        $window = $desktop.FindAll([System.Windows.Automation.TreeScope]::Children, $condition) | Where-Object {
            $_.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $id)
        } | Select-Object -First 1
        if (!$window) { Wait-Ui 150 }
    }
    Assert-View ($null -ne $window) 'The independent file window did not open'
    $hw = [IntPtr]$window.Current.NativeWindowHandle
    try {
        Move-WuxFileWindow 780 510
        Set-FileField IndependentFilesLeftPath $local
        Invoke-Button IndependentFilesLeftGo
        Select-WuxIndependentEndpoint 'w3-one'
        Set-FileField IndependentFilesRightPath $remote
        Invoke-Button IndependentFilesRightGo
        Wait-Review {
            (Get-Label IndependentFilesLeftStatus) -match '^共 (?:1[0-9]|[2-9]\d+) 项' -and
                (Get-Label IndependentFilesRightStatus) -match '^共 (?:1[0-9]|[2-9]\d+) 项'
        } 'Independent left/right listings did not load ten items'
        Assert-WuxTwoBrowsers IndependentFilesLeftEntries IndependentFilesRightEntries 3 'WUX-09 independent 780×510'
        Save-WuxFileScreenshot 'wux-09-small'
        Select-FileEntry IndependentFilesLeftEntries 'wux-01.txt'
        Assert-View ((Get-Control IndependentFilesCopyLeftToRight).Current.HelpText.Contains($local) -and
            (Get-Control IndependentFilesCopyLeftToRight).Current.HelpText.Contains($remote)) 'Copy direction lost an endpoint'

        Move-WuxFileWindow 575 510
        Wait-Review { Wux-Visible IndependentFilesSwitchPane } 'Independent file window did not switch to single pane'
        if (!(Wux-Visible IndependentFilesLeftEntries)) { Invoke-Button IndependentFilesSwitchPane }
        $before = (Find-FileEntry IndependentFilesLeftEntries 'wux-01.txt').GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        Assert-View $before.Current.IsSelected 'Independent pane lost the source selection at the breakpoint'
        Assert-View ((Get-Label IndependentFilesLeftLocation).Contains($local) -and
            (Get-Label IndependentFilesRightLocation).Contains($remote)) 'Single pane omits a copy endpoint'
        Invoke-Button IndependentFilesSwitchPane
        Assert-View ((Count-WuxFileRows IndependentFilesRightEntries) -ge 3) 'Independent single-pane destination is clipped'
        Invoke-Button IndependentFilesSwitchPane
        Assert-View ((FilePathValue IndependentFilesLeftPath) -ceq $local) 'Single-pane toggle lost the source path'
        $sourceRow = Find-FileEntry IndependentFilesLeftEntries 'wux-01.txt'
        Assert-View ($sourceRow.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected) 'Toggle lost the source selection'
        Save-WuxFileScreenshot 'wux-09-single'
        Write-Host 'PASS WUX-09 independent pane switch preserves paths, selection and copy direction'
    } finally {
        $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    }
}
