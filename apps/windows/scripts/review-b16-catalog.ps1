#requires -Version 7.3
# Check every remote palette entry without pressing a form's action/confirmation buttons.
if (!$B16Catalog -or !$peerAlias -or !$before) { throw 'Use review-b4-hosts.ps1 -B16Catalog' }
$catalog = Get-Content -Raw -LiteralPath "$PSScriptRoot/../../../src-tauri/src/bin/agent2ssh_mcp/catalog.rs"
$tools = [regex]::Matches($catalog, '(?m)^\s*\("(\w+)",\s*(\w+),') | ForEach-Object { $_.Groups[1].Value }
Check ($tools.Count -eq 95 -and @($tools | Sort-Object -Unique).Count -eq 95) 'Unexpected MCP tool catalog'
Tool-Menu MenuRegisteredPalette
Wait-Until { Visible RegisteredPaletteService } 'Missing palette window'
B16-Pick RegisteredPaletteService $peerAlias
$surface = Tool-Window RegisteredPaletteService
function Element([string]$part) {
    $surface.FindFirst([Windows.Automation.TreeScope]::Descendants,
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty,"RegisteredPalette$part"))
}
function Selected-Tool {
    $items = Element Results
    if (!$items) { return '' }
    $picks = $items.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    if ($picks.Count -eq 1) { return ($picks[0].Current.Name -split '\s+')[0] }
    return ''
}
function Press-Palette([string]$part) {
    $item = Element $part
    Check ($item -and $item.Current.IsEnabled) "Disabled control $part"
    $item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
$readTools = [Collections.Generic.List[string]]::new()
$records = [Collections.Generic.List[object]]::new()
foreach ($tool in $tools) {
    Wait-Until { (Element Query).Current.IsEnabled } "No command input for $tool"
    (Element Query).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue(">$tool")
    Wait-Until { (Selected-Tool) -ceq $tool } "Tool did not select exactly: $tool" 4
    $route = 'form'
    $failureText = ''
    try {
        Check ((Element Open).Current.IsEnabled) "Tool unavailable for the test peer: $((Element Detail).Current.Name)"
        Press-Palette Open
        if ($tool -in 'ssh_load_tools','ssh_events_subscribe') {
            $route = 'protocol'
            Wait-Until { (Element Status).Current.Name -like '*MCP*' } 'No protocol guidance' 3
        } elseif ($tool -in 'ssh_config_export','ssh_config_import','ssh_config_import_preview') {
            $route = 'team'
            Wait-Until { (Label RegisteredTeamSource).Contains($peerAlias) -and (Visible RegisteredTeamExport) } "Missing team page for $tool"
            Close-Tool RegisteredTeamService
            [void][HostReviewWindow]::SetForegroundWindow([IntPtr]$surface.Current.NativeWindowHandle)
        } elseif ($tool -in 'ssh_sync_diff','ssh_sync_export','ssh_doctor') {
            $route = 'sync'
            Wait-Until { (Label RegisteredSyncSource).Contains($peerAlias) } "Wrong sync target for $tool"
            if ($tool -eq 'ssh_doctor') {
                Wait-Until { Visible RegisteredSyncDoctorReport } 'Missing service doctor report'
                $readTools.Add($tool)
            } else {
                Wait-Until { Visible RegisteredSyncExport } 'Missing SSH sync action'
            }
            Close-Tool RegisteredSyncService
            [void][HostReviewWindow]::SetForegroundWindow([IntPtr]$surface.Current.NativeWindowHandle)
        } elseif ($tool -in 'ssh_list_hosts','ssh_connection_status','ssh_connect','ssh_disconnect') {
            $route = 'connections'
            Wait-Until { (Label RegisteredConnectionsStatus) -like "*$peerAlias*" } "Wrong connection target for $tool"
            Close-Tool RegisteredConnectionsService
            [void][HostReviewWindow]::SetForegroundWindow([IntPtr]$surface.Current.NativeWindowHandle)
        } else {
            Wait-Until { (Element Target) -and (Element Target).Current.Name.EndsWith("· $tool") -and (Element Back).Current.IsEnabled } "Missing dedicated form for $tool" 6
            Check ((Element Target).Current.Name.Contains($peerAlias)) "Form selected another peer: $tool"
            $controls = $surface.FindAll([Windows.Automation.TreeScope]::Descendants,
                [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,[Windows.Automation.ControlType]::Button))
            $buttons = @($controls | ForEach-Object { $_.Current.AutomationId } |
                Where-Object { $_ -like 'RegisteredPalette*' -and $_ -notin 'RegisteredPaletteBack','RegisteredPaletteAcknowledgeUnknown' })
            Check ($buttons.Count -gt 0) "No operation button for $tool"
            if ($tool -in 'ssh_audit','ssh_metrics','ssh_metrics_trend',
                'ssh_list_daemons','ssh_daemons_view','ssh_daemon_diagnose','ssh_daemon_version_check',
                'ssh_algo_prefs_get','ssh_highlight_rule_list','ssh_redact_rule_list','ssh_approval_policies_list') {
                Press-Palette Read
                Wait-Until {
                    $out = Element Output
                    $out -and (Element Back).Current.IsEnabled -and
                        $out.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value.Length -gt 0
                } "Bound read returned no result for $tool" 8
                $readTools.Add($tool)
            }
        }
    } catch {
        $failureText = "$($_.Exception.Message) $((Element Status).Current.Name) $((Element OperationStatus).Current.Name)"
        Write-Host "FAIL $tool $failureText"
    }
    $records.Add([ordered]@{tool=$tool;route=$route;error=$failureText;read=$readTools.Contains($tool)})
    Write-Json 'b16-catalog.json' $records.ToArray()
    if (Element Back) { Press-Palette Back }
    if ($records.Count % 10 -eq 0) { Write-Host "Checked $($records.Count) native entries" }
}
$after = Read-RegisteredEffects
Check-Effects $effects
Assert-Target 0
Check (($before | ConvertTo-Json -Depth 8 -Compress) -ceq ($after | ConvertTo-Json -Depth 8 -Compress)) 'Palette navigation changed either service'
Write-Json 'b16-catalog-effects.json' @{ before=$before; after=$after }
Check (@($records | Where-Object error).Count -eq 0) 'Some palette tools did not reach an exact destination'
Pass 'All 95 registered palette destinations inspected, without SSH login, PTY, execution or connection changes'
