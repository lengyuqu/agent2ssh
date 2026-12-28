function Get-ReviewSettingsWindow($main) {
    $root = [Windows.Automation.AutomationElement]::RootElement
    $pidCondition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::ProcessIdProperty,
        $main.Current.ProcessId
    )
    $windows = $root.FindAll([Windows.Automation.TreeScope]::Children, $pidCondition)
    foreach ($window in $windows) {
        $name = $window.Current.Name
        if ($name -like '设置*' -and !$window.Current.IsOffscreen) {
            return $window
        }
    }
    return $null
}

function Get-ReviewSettingsControl($main, [string]$id) {
    $property = [Windows.Automation.AutomationElement]::AutomationIdProperty
    $condition = [Windows.Automation.PropertyCondition]::new($property, $id)
    $searchRoot = Get-ReviewSettingsWindow $main
    if ($searchRoot) {
        $control = $searchRoot.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
        if ($control -and !$control.Current.IsOffscreen) { return $control }
    }
    $control = $main.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
    if ($control -and !$control.Current.IsOffscreen) { $control }
}

function Test-ReviewSettingsFixtureReady($main) {
    $welcome = Get-ReviewSettingsControl $main WorkspaceWelcomeTitle
    return $welcome -and $welcome.Current.Name -in '添加第一台 SSH 主机', '连接 SSH 主机'
}

function Wait-ReviewSettingsControl($main, [string]$id) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $control = Get-ReviewSettingsControl $main $id
        if ($control -and $control.Current.IsEnabled) { return $control }
        Start-Sleep -Milliseconds 100
    } while ($timer.Elapsed.TotalSeconds -lt 12)
    throw "Settings control $id did not become available."
}

function Open-ReviewSettingsPage($main, [string]$query, [string]$resultId) {
    if (!(Get-ReviewSettingsControl $main SettingsSearch)) {
        (Wait-ReviewSettingsControl $main SettingsTab).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    $search = Wait-ReviewSettingsControl $main SettingsSearch
    $value = $search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $value.SetValue($query)
    $row = Wait-ReviewSettingsControl $main "SettingsSearchResult_$resultId"
    $row.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($value.Current.Value -ne '' -and $timer.Elapsed.TotalSeconds -lt 12) {
        Start-Sleep -Milliseconds 100
    }
    if ($value.Current.Value -ne '') { throw "Settings search did not navigate to $resultId." }
}

function Close-ReviewSettings($main) {
    $win = Get-ReviewSettingsWindow $main
    if ($win) {
        $windowPattern = $null
        if ($win.TryGetCurrentPattern([Windows.Automation.WindowPattern]::Pattern, [ref]$windowPattern)) {
            $windowPattern.Close()
        } else {
            $close = Get-ReviewSettingsControl $main SettingsClose
            if ($close) {
                $close.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
            }
        }
    } elseif (Get-ReviewSettingsControl $main SettingsClose) {
        (Wait-ReviewSettingsControl $main SettingsClose).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    } else {
        return
    }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ((Get-ReviewSettingsControl $main SettingsSearch) -and $timer.Elapsed.TotalSeconds -lt 12) {
        Start-Sleep -Milliseconds 100
    }
    if (Get-ReviewSettingsControl $main SettingsSearch) { throw 'Settings did not close.' }
}
