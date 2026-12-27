#requires -Version 7.3
# Run via review-b4-hosts.ps1 -B10Cross. Both OpenSSH instances, both
# destination directories and the source data belong to the current run.
if (!$B10Cross -or !$app -or !$window -or !$left -or !$right) {
    throw 'Use review-b4-hosts.ps1 -Package <directory> -B10Cross'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"

$ae = [Windows.Automation.AutomationElement]
$tree = [Windows.Automation.TreeScope]::Descendants
$baseDir = "/tmp/b10-$runId"
$src = "$baseDir/source"
$dst = "$baseDir/dest"
$replies = [Collections.Generic.List[object]]::new()
function On-Fixture($fixture, [string[]]$arguments) {
    $answer = & $docker exec -u $fixture.User $fixture.Container @arguments
    if ($LASTEXITCODE) { throw "Fixture operation failed: $($arguments[0])" }
    ($answer -join "\n").Trim()
}
function Seed-File($fixture,[string]$file,[string]$value) {
    $hash = On-Fixture $fixture @('python3','-c',
        'import hashlib,sys,pathlib; data=sys.argv[2].encode(); pathlib.Path(sys.argv[1]).write_bytes(data); print(hashlib.sha256(data).hexdigest())',
        $file,$value)
    Check ($hash -match '^[0-9a-f]{64}$') 'Fixture file was not seeded'
    return $hash
}
function Verify-File($fixture,[string]$file,[string]$expected) {
    $actual = On-Fixture $fixture @('sha256sum',$file)
    Check ($actual.StartsWith($expected)) "Unexpected contents of $file"
}
function Both-Idle {
    Check (@((Api '/sessions/usage').sessions).Count -eq 0) 'A file action opened an interactive session'
}
function Transfers { (Api '/transfers').transfers | Where-Object { $_.transfer_id } }
function Item-ByName($root,[string]$name) {
    $q = [Windows.Automation.PropertyCondition]::new($ae::IsSelectionItemPatternAvailableProperty, $true)
    foreach ($item in $root.FindAll($tree,$q)) {
        if ($item.Current.IsEnabled -and $item.Current.Name -ceq $name) { return $item }
    }
}
function Select-Endpoint([string]$side,[string]$aliasName) {
    $control = "IndependentFiles$($side)Endpoint"
    Wait-Until { (Ui $control -popup).Current.IsEnabled } "Missing $side endpoint"
    $combo = Ui $control -popup
    $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    $found = @{}
    Wait-Until {
        $found.item = Item-ByName $combo $aliasName
        if (!$found.item) { $found.item = Item-ByName $tool $aliasName }
        $null -ne $found.item
    } "Endpoint $aliasName absent"
    $found.item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    try { $expand.Collapse() } catch [Windows.Automation.ElementNotAvailableException],[InvalidOperationException] {}
    Wait-Until { (Ui "IndependentFiles$($side)Go" -popup).Current.IsEnabled -and
        (Label "IndependentFiles$($side)Address") -like "*$aliasName*" } "Endpoint selection $aliasName did not settle" 30
}
function Go-Directory([string]$side,[string]$dir,[string]$marker) {
    $prefix = "IndependentFiles$side"
    Set-Field "$($prefix)Path" $dir
    Invoke-Ui "$($prefix)Go"
    Wait-Until { (Ui "$($prefix)Entry:$marker" -popup) -and (Ui "$($prefix)Go" -popup).Current.IsEnabled } "$side did not show $marker in $dir" 30
}
function Open-Copy([string]$side,[string]$name) {
    $button = if ($side -eq 'Left') { 'IndependentFilesCopyLeftToRight' } else { 'IndependentFilesCopyRightToLeft' }
    $rowId = "IndependentFiles$($side)Entry:$name"
    Wait-Until { $null -ne (Ui $rowId -popup) } "Missing source item $name" 25
    $row = Ui $rowId -popup
    $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-Ui $button
    Wait-Until { (Ui ManagedBatchSummary) -and (Visible PrimaryButton) } "No transfer preview for $name" 30
    $summary = (Ui ManagedBatchSummary).Current.HelpText
    if (!$summary) { $summary = Label ManagedBatchSummary }
    Check ($summary.Contains($src) -and $summary.Contains($dst)) 'Preview did not carry the two directory paths'
}
function Confirm-Copy([int]$expected,[string]$name) {
    Check (@(Transfers).Count -eq ($expected-1)) 'Preview submitted work before confirmation'
    Invoke-Ui PrimaryButton
    Wait-Until { !(Visible ManagedBatchSummary) } 'Preview did not close'
    Wait-Until {
        $rows = @(Transfers)
        $rows.Count -eq $expected -and @($rows | Where-Object status -ne 'succeeded').Count -eq 0
    } "No completed transfer for $name" 50
    $rows = @(Transfers)
    Check (@($rows.transfer_id | Sort-Object -Unique).Count -eq $expected) 'Transfer id was duplicated'
    Both-Idle
    $replies.Add(@{file=$name; count=$expected; ids=@($rows.transfer_id)})
}

foreach ($fixture in $left,$right) {
    $null = On-Fixture $fixture @('mkdir','-p',$src,$dst)
    $null = Seed-File $fixture "$dst/anchor" 'unchanged'
}
$hash1 = Seed-File $left "$src/one.txt" "same server $runId"
$hash2 = Seed-File $left "$src/two.txt" "second server $runId"
$hash3 = Seed-File $right "$dst/three.txt" "reverse $runId"
Assert-Target 0
Choose-Navigation '独立文件管理' 'nav-independent-files'
Wait-Until { (Visible IndependentFilesLeftEndpoint) -and (Visible IndependentFilesRightEndpoint) } 'Independent file manager did not open'
$tool = Tool-Window IndependentFilesLeftEndpoint
Assert-Target 0
Pass 'Two local panels opened without authentication or a terminal'
Select-Endpoint Left prod-api
Go-Directory Left $src one.txt
Select-Endpoint Right prod-api
Go-Directory Right $dst anchor
Open-Copy Left one.txt
Invoke-Ui CloseButton
Wait-Until { !(Visible ManagedBatchSummary) } 'Cancelled preview remained open'
Check (@(Transfers).Count -eq 0) 'Cancellation dispatched a transfer'
$null = On-Fixture $left @('test','!','-e',"$dst/one.txt")
Both-Idle
Pass 'Same-host preview and cancellation left zero tasks and no destination file'
Open-Copy Left one.txt
Confirm-Copy 1 one.txt
Verify-File $left "$dst/one.txt" $hash1
$null = On-Fixture $right @('test','!','-e',"$dst/one.txt")
Pass 'Same SSH alias and different directories copied exactly once'
Select-Endpoint Right stage-worker
Go-Directory Right $dst three.txt
Open-Copy Left two.txt
Confirm-Copy 2 two.txt
Verify-File $right "$dst/two.txt" $hash2
$null = On-Fixture $left @('test','!','-e',"$dst/two.txt")
Open-Copy Right three.txt
Confirm-Copy 3 three.txt
Verify-File $left "$src/three.txt" $hash3
$null = On-Fixture $right @('test','!','-e',"$src/three.txt")
Check (@(Transfers).Count -eq 3) 'Unexpected extra task'
Both-Idle
Pass 'Both directions matched original bytes on separate SSH fixtures with no PTY'
Close-Tool IndependentFilesLeftEndpoint
Choose-Navigation '返回终端页' 'nav-terminal'
Ensure-Sidebar
Select-Host stage-worker
Invoke-Ui OpenHost
Wait-Until { (Label Bytes) -eq '已收到远端输出' -and (Label TitleLabel) -eq 'stage-worker' } 'Control SSH terminal did not open' 30
$active = @((Api '/sessions/usage').sessions)
Check ($active.Count -eq 1 -and $active[0].host -eq 'stage-worker') 'Control terminal identity mismatch'
Choose-Navigation '独立文件管理' 'nav-independent-files'
Wait-Until { Visible IndependentFilesLeftEndpoint } 'Cannot reopen the file manager'
Close-Tool IndependentFilesLeftEndpoint
$after = @((Api '/sessions/usage').sessions)
Check ($after.Count -eq 1 -and $after[0].id -ceq $active[0].id -and (Label TitleLabel) -eq 'stage-worker') 'File window replaced the active PTY'
Write-Json 'b10-cross.json' @{results=$replies.ToArray();original=$active[0].id;after=$after[0].id;transfers=@(Transfers).Count}
Pass 'Reopening the independent file manager preserves the existing SSH PTY'
