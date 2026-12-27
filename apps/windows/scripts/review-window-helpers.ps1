# Scoped navigation and side-effect checks shared by the multi-window UI suites.
function Tool-Window([string]$controlId) {
    $ae = [System.Windows.Automation.AutomationElement]
    $belongs = [System.Windows.Automation.PropertyCondition]::new($ae::ProcessIdProperty, $app.Id)
    $control = [System.Windows.Automation.PropertyCondition]::new($ae::AutomationIdProperty, $controlId)
    foreach ($peer in $ae::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $belongs)) {
        if ($peer.Current.NativeWindowHandle -eq $window.Current.NativeWindowHandle) { continue }
        if ($peer.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $control)) { return $peer }
    }
}
function Close-Tool([string]$controlId) {
    $peer = Tool-Window $controlId
    Check ($null -ne $peer) "No child window containing $controlId"
    $peer.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Wait-Until { !(Tool-Window $controlId) } "Child window did not close: $controlId"
    Foreground
}
function Read-Effects {
    [ordered]@{
        revision = (Api '/approval/policies/editor').revision
        approvals = @(Api '/approvals' | ForEach-Object { "$($_.id) $($_.status)" } | Sort-Object)
        commands = @(Api '/audit?limit=100' | Where-Object { $_.action -in 'exec','terminal_send' } |
            ForEach-Object { $_.id } | Sort-Object)
        gate = (Api '/gate').mode
    }
}
function Check-Effects($expected) {
    $after = Read-Effects
    if (($after | ConvertTo-Json -Compress) -cne ($expected | ConvertTo-Json -Compress)) {
        Write-Json 'unexpected-effects.json' @{ before = $expected; after = $after
            records = @(Api '/audit?limit=100' | Select-Object action,command,decision,outcome) }
    }
    Check (($after | ConvertTo-Json -Compress) -ceq ($expected | ConvertTo-Json -Compress)) 'Unexpected command, approval, Gate or policy change'
}
function Check-SftpNavigation($expected, [string[]]$aliases, [string[]]$paths) {
    # The shared daemon records SFTP canonicalization under the exec audit action.
    # Accept only those exact fixture lookups. Keep all other effect checks intact.
    $allowed = @($paths | ForEach-Object { "sftp resolve $_" })
    $reads = @(Api '/audit?limit=100' | Where-Object {
        $_.action -ceq 'exec' -and $_.host -cin $aliases -and $_.command -cin $allowed
    })
    Check ($reads.Count -gt 0) 'No SFTP canonicalization records for the fixture hosts'
    $expected.commands = @(($expected.commands + @($reads.id)) | Sort-Object -Unique)
    Check-Effects $expected
}
function Open-ToolName([string]$name) {
    Choose-Navigation "> $name" "tool-$name"
    Wait-Until { [Windows.Forms.Clipboard]::GetText() -ceq $name } "Wrong clipboard route for $name"
}
