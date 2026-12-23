# Shared helpers for the WA01 terminal SFTP batch/resume checks.

function Resume-Api([string]$route, $body, [string]$method = 'Post') {
    $token = (Get-Content -Raw -LiteralPath "$env:AGENT2SSH_CONFIG_DIR/daemon.token").Trim()
    $request = @{ Uri = "http://$env:AGENT2SSH_DAEMON_ADDR/$route"; NoProxy = $true; TimeoutSec = 90; Method = $method
                  Headers = @{ Authorization = "Bearer $token" } }
    if ($body) { $request.ContentType = 'application/json'; $request.Body = ($body | ConvertTo-Json -Depth 6 -Compress) }
    Invoke-RestMethod @request
}

function Get-Wa01Queue {
    $queue = Get-Control FileTransferQueue
    if (!$queue) { return @() }
    $elements = $queue.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    $rows = foreach ($element in $elements) {
        $help = $element.Current.HelpText
        if ($help -and $help.StartsWith('kind=')) {
            [pscustomobject]@{ Name = $element.Current.Name; Help = $help; Id = $element.Current.AutomationId }
        }
    }
    return @($rows)
}

function Get-Wa01Field([string]$help, [string]$key) {
    if ($help -match ('(?:^|\|)' + [Regex]::Escape($key) + '=([^|]*)')) { return $Matches[1] }
    return $null
}

function Get-Wa01Bytes([string]$help) {
    $value = Get-Wa01Field $help 'bytes'
    if ($value -match '^\d+$') { return [long]$value }
    return [long]0
}

function Wait-SettledFileSize([string]$path, [int]$TimeoutMs = 15000) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $last = [long]-1
    $stable = 0
    while ($watch.ElapsedMilliseconds -lt $TimeoutMs) {
        $current = if (Test-Path -LiteralPath $path) { [long](Get-Item -LiteralPath $path).Length } else { [long]-2 }
        if ($current -eq $last) { $stable++ } else { $stable = 0; $last = $current }
        if ($stable -ge 4) { return [long]$current }
        Start-Sleep -Milliseconds 250
    }
    return [long]$last
}

function Wait-SettledRemoteFileSize([string]$alias, [string]$path, [int]$TimeoutMs = 20000) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $last = [long]-1
    $stable = 0
    while ($watch.ElapsedMilliseconds -lt $TimeoutMs) {
        $current = [long](Check-RemoteSftp $alias "wc -c < '$path'").Trim()
        if ($current -eq $last) { $stable++ } else { $stable = 0; $last = $current }
        if ($stable -ge 3) { return [long]$current }
        Start-Sleep -Milliseconds 300
    }
    return [long]$last
}

function Get-Wa01Summary {
    Get-Wa01Queue | Where-Object { (Get-Wa01Field $_.Help 'kind') -eq 'batch' } | Select-Object -First 1
}

function Find-Wa01Row([string]$kind, [string]$name) {
    Get-Wa01Queue | Where-Object {
        (Get-Wa01Field $_.Help 'kind') -eq $kind -and (Get-Wa01Field $_.Help 'name') -ceq $name
    } | Select-Object -First 1
}

function Wait-Wa01SummaryState([string]$state, [int]$Seconds = 60) {
    Wait-Review {
        $summary = Get-Wa01Summary
        $summary -and (Get-Wa01Field $summary.Help 'state') -eq $state
    } "WA01 batch did not reach $state (status=[$(Get-Label FileStatus)])" $Seconds
}

function Wait-Wa01RowState([string]$kind, [string]$name, [string[]]$states, [int]$Seconds = 60) {
    Wait-Review {
        $row = Find-Wa01Row $kind $name
        $row -and ((Get-Wa01Field $row.Help 'state') -in $states)
    } "WA01 $kind '$name' did not reach $($states -join '/') (status=[$(Get-Label FileStatus)])" $Seconds
}

function Select-FileRows([string]$listId, [string[]]$names) {
    for ($index = 0; $index -lt $names.Count; $index++) {
        Wait-Review { $null -ne (Find-FileEntry $listId $names[$index]) } "Missing entry $($names[$index]) in $listId"
        $row = Find-FileEntry $listId $names[$index]
        $pattern = $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        if ($index -eq 0) { $pattern.Select() } else { $pattern.AddToSelection() }
        Wait-Ui 120
    }
}

function Clear-FileRows([string]$listId) {
    $list = Get-Control $listId
    if (!$list) { return }
    $list.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object {
        try { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).RemoveFromSelection() } catch {}
    }
    Wait-Ui 150
}

function Ensure-FilePanel {
    $control = Get-Control FileRemotePath
    if (!$control -or $control.Current.IsOffscreen) { Invoke-Button FilesToggle; Wait-Ui 700 }
    Wait-Review {
        $visible = Get-Control FileRemotePath
        $visible -and !$visible.Current.IsOffscreen
    } 'File panel did not open' 15
}

function Wait-FileRemoteDirectory([string]$path) {
    Wait-Review { (Get-Control FileRemotePath).Current.IsEnabled } "Remote path disabled before $path (target=[$(Get-Label FileTarget)])" 20
    Set-FileField FileRemotePath $path
    Invoke-Button FileRemoteGo
    Wait-Review {
        (FilePathValue FileRemotePath) -eq $path -and (Get-Control FileRemoteNew).Current.IsEnabled
    } "Remote directory did not settle: $path (value=[$(FilePathValue FileRemotePath)] newEnabled=[$((Get-Control FileRemoteNew).Current.IsEnabled)] target=[$(Get-Label FileTarget)])" 20
}

function Wait-FileLocalDirectory([string]$path) {
    Set-LocalDirectory $path
    Wait-Review { (FilePathValue FileLocalPath) -eq $path } "Local directory did not settle: $path" 20
}
