#requires -Version 7.3
# Run from review-b4-hosts.ps1 -B19Version against the isolated desktop fixture.
if (!$B19Version -or !$app -or !$window) { throw 'Use -B19Version with review-b4-hosts.ps1' }
. "$PSScriptRoot/review-navigation-helpers.ps1"
$project = [xml](Get-Content -Raw "$PSScriptRoot/../App/Agent2SSHNative.csproj")
$version = $project.SelectSingleNode('/Project/PropertyGroup/Version').InnerText
$mac = [xml](Get-Content -Raw "$PSScriptRoot/../../macos/Info.plist")
$macVersion = $mac.SelectSingleNode("//key[.='CFBundleShortVersionString']/following-sibling::string[1]").InnerText
Check ($version -ceq $macVersion -and $versions.appVersion -ceq $version) 'Native version mismatch'
$info = "$version+$($versions.baseCommit)"
Check (!$versions.workingTreeModified -and $versions.informationalVersion -ceq $info) 'Unexpected build stamp'
foreach ($ext in 'dll','exe') {
    $data = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $packageRoot "Agent2SSHNative.$ext"))
    Check ($data.FileVersion -ceq "$version.0" -and $data.ProductVersion -ceq $info) "$ext version drifted"
}
$assembly = [Reflection.AssemblyName]::GetAssemblyName((Join-Path $packageRoot 'Agent2SSHNative.dll')).Version.ToString()
Check ($assembly -ceq "$version.0") 'Unexpected assembly version'
$health = Api '/health'
foreach ($field in 'cli','daemon','mcp') {
    Check ($versions.$field -like "*$($health.version)*") "Unexpected $field version in manifest"
}
function Show-VersionSection([string]$name) {
    $section = @{}
    Wait-Until {
        $picker = Ui ManagementSectionPicker
        if (!$picker -or !$picker.Current.IsEnabled) { return $false }
        $section.picker = $picker
        return $true
    } 'No management section picker'
    $popup = $section.picker.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $popup.Expand()
    Wait-Until {
        $rows = $section.picker.FindAll([Windows.Automation.TreeScope]::Descendants,
            [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty,$true))
        foreach ($row in $rows) {
            if ($row.Current.Name -ceq $name) { $section.row = $row; return $true }
        }
        return $false
    } "Missing management section: $name"
    $section.row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    if ($popup.Current.ExpandCollapseState -eq 'Expanded') { $popup.Collapse() }
}
Invoke-Ui ManagementTab
Show-VersionSection '帮助'
Wait-Until { (Label HelpVersion) -ceq "Agent2SSH Windows $version" } 'Missing native app version in Help'
$help = Label HelpVersion
Show-VersionSection '诊断'
Wait-Until { (Label DiagnosticsVersion) -ceq "$help · daemon $($health.version) · PID $($health.pid)" } 'Diagnostics does not distinguish the client from the running daemon'
Write-Json 'b19-version.json' @{ mac=$macVersion; app=$version; assembly=$assembly; info=$info; help=$help;
    diagnostics=(Label DiagnosticsVersion); daemon=$health.version; cli=$versions.cli; mcp=$versions.mcp }
Assert-Target 0
Pass 'Native app and macOS versions match; Windows Help, Diagnostics, DLL, EXE and package identity agree'
