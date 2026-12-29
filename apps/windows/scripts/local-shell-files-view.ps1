# Called by the isolated LocalShellFixture in test-view.ps1. No SSH profile is needed.
function Test-LocalShellFiles {
    $dir = $env:AGENT2SSH_CONFIG_DIR
    if (!$dir -or $dir -ne $env:USERPROFILE -or $dir -ne $env:HOME -or
        (Split-Path $dir -Leaf) -notlike 'l1-win-*') { throw 'Expected an isolated local shell fixture' }
    $folder = Join-Path $dir '本机 工作目录'
    [void](New-Item -ItemType Directory -Path $folder)
    $name = '原始 文本.txt'
    $file = Join-Path $folder $name
    [IO.File]::WriteAllText($file, 'before')
    Invoke-Button FilesToggle
    Wait-Review { Test-ConfirmedFilePath FileLocalPath $dir } 'Local shell home listing'
    foreach ($id in 'FileRemoteList','FileBrowserSwitch','SharedFilesButton','FileUpload','FileDownload') {
        $node = Get-Control $id
        if ($node -and !$node.Current.IsOffscreen) { throw "Unexpected SSH control $id before choosing a peer" }
    }
    Set-LocalDirectory $folder
    Select-FileEntry FileLocalList $name
    Invoke-Button FileLocalEdit
    function Get-LocalEditorControl([string]$suffix) {
        $root = [Windows.Automation.AutomationElement]::RootElement
        $children = $root.FindAll([Windows.Automation.TreeScope]::Children,
            [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id))
        foreach ($child in $children) {
            $node = $child.FindFirst([Windows.Automation.TreeScope]::Descendants,
                [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty,
                    "IndependentEditor$suffix"))
            if ($node) { return $node }
        }
    }
    Wait-Review { (Get-LocalEditorControl State).Current.Name -eq '无未保存更改' } 'Local shell editor read'
    $editor = (Get-LocalEditorControl Text).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $editor.SetValue('中文 after')
    Wait-Review { (Get-LocalEditorControl Save).Current.IsEnabled } 'Editor did not retain a draft'
    (Get-LocalEditorControl Save).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Review { (Get-LocalEditorControl State).Current.Name -eq '无未保存更改' } 'Local file save'
    if ([IO.File]::ReadAllText($file) -cne '中文 after') { throw 'Incorrect local file contents' }
    (Get-LocalEditorControl Close).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Review { !(Get-LocalEditorControl State) -and (Test-ConfirmedFilePath FileLocalPath $folder) } 'Editor close'
    $missing = Join-Path $folder '不存在'
    Set-FileField FileLocalPath $missing
    Wait-Review { (Get-Control FileLocalPath).Current.HelpText -ceq "目录尚待确认 · $missing" } 'Unconfirmed draft'
    Invoke-Button FileLocalGo
    Wait-Review { (Get-Control FileLocalBack).Current.IsEnabled -and (Get-Label FileStatus) } 'Missing directory'
    if ((Get-Control FileLocalEdit).Current.IsEnabled) { throw 'Stale listing was editable' }
    Invoke-Button FileLocalBack
    Wait-Review { Test-ConfirmedFilePath FileLocalPath $folder } 'Restore after failed navigation'
    Invoke-Button FileLocalBack
    Wait-Review { Test-ConfirmedFilePath FileLocalPath $dir } 'Back to home'
    Invoke-Button FilesToggle
    Write-Host 'PASS local Shell files: single browser, Unicode name, editor read/write, failed path and back'
}
