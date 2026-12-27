#requires -Version 7.3
# Requires the two short-lived OpenSSH containers and a fresh daemon provided by review-b4-hosts.
if (!$B11Cross -or !$app -or !$window -or !$left -or !$right) {
    throw 'Run review-b4-hosts.ps1 -Package <directory> -B11Cross'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"

function Editor-Choice([string]$name) {
    $ae = [Windows.Automation.AutomationElement]
    $button = [Windows.Automation.AndCondition]::new(
        [Windows.Automation.PropertyCondition]::new($ae::ProcessIdProperty, $app.Id),
        [Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty, [Windows.Automation.ControlType]::Button),
        [Windows.Automation.PropertyCondition]::new($ae::NameProperty, $name))
    $ae::RootElement.FindAll([Windows.Automation.TreeScope]::Descendants, $button) |
        Where-Object { $_.Current.IsEnabled -and !$_.Current.IsOffscreen } | Select-Object -First 1
}
function Choose-Discard([string]$name) {
    Wait-Until { (Editor-Choice '放弃草稿并关闭') -and (Editor-Choice $name) } "Missing editor decision $name"
    (Editor-Choice $name).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Fixture-Text([string]$id) {
    $element = Ui $id -popup
    if ($element) {
        $pattern = $element.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
        return $pattern.Current.Value
    }
}
$fixtureFile = "b11-note-$runId.txt"
$localPath = Join-Path $temp $fixtureFile
$origin = 'original B11 sample'
$draft = "B11 unsaved draft $runId"
[IO.File]::WriteAllText($localPath,$origin)
$command = "echo B11_LINK_$runId"
$handler = [Net.Http.HttpClientHandler]::new()
$handler.UseProxy = $false
$http = [Net.Http.HttpClient]::new($handler)
$http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$token)
$http.Timeout = [TimeSpan]::FromSeconds(65)
try {
    $payload = @{ host = 'stage-worker'; command = $command } | ConvertTo-Json -Compress
    $request = $http.PostAsync("$daemonUrl/exec",[Net.Http.StringContent]::new($payload,[Text.Encoding]::UTF8,'application/json'))
    Wait-Until { (Api '/approvals') | Where-Object { $_.command -ceq $command -and $_.status -eq 'pending' } } 'Missing isolated approval'
    $row = (Api '/approvals') | Where-Object { $_.command -ceq $command } | Select-Object -First 1
    Choose-Navigation '键盘复核审批' 'nav-approval-review'
    Start-Sleep -Milliseconds 350
    $focus = [Windows.Automation.AutomationElement]::FocusedElement
    Write-Host "Review focus=$($focus.Current.AutomationId), list=$((Ui ApprovalKeyboardList).Current.HasKeyboardFocus), selected=[$(Label ApprovalKeyboardSelected)]"
    Wait-Until { (Ui ApprovalKeyboardList).Current.HasKeyboardFocus -and (Label ApprovalKeyboardSelected) -like '*stage-worker*' } 'Keyboard command did not focus the pending approval'
    Check (!$request.IsCompleted) 'Opening review made a decision'
    Assert-Target 0
    Pass 'Palette focused the selected pending request without approving or opening a connection'
    $null = Api "/approvals/$($row.id)/reject" POST @{}
    $response = $request.WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult()
    try { Check ([int]$response.StatusCode -eq 403) 'External rejection did not stop the request' }
    finally { $response.Dispose() }
} finally {
    $http.Dispose()
}
Invoke-Ui CloseReviewSidebar
Choose-Navigation '返回终端页' 'nav-terminal'
Ensure-Sidebar
Select-Host stage-worker
Invoke-Ui OpenHost
Wait-Until { (Label Bytes) -eq '已收到远端输出' -and (Label TitleLabel) -eq 'stage-worker' } 'Control terminal did not connect' 30
$session = Assert-Target 1
$before = Read-Effects
Choose-Navigation '双栏 拖放' 'nav-independent-files'
Wait-Until {
    (Visible IndependentFilesLeftTypeFilter) -and (Visible IndependentFilesRightTypeFilter) -and
        (Visible IndependentFilesLeftChooseDirectory) -and (Visible IndependentFilesLeftEdit)
} 'Missing editor, folder or filter entry'
Set-Field IndependentFilesLeftSearch $fixtureFile
$entryId = "IndependentFilesLeftEntry:$fixtureFile"
Wait-Until { (Ui $entryId -popup).Current.IsEnabled } 'Unable to find the local editor fixture'
(Ui $entryId -popup).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
Invoke-Ui IndependentFilesLeftEdit
Wait-Until { (Fixture-Text IndependentEditorText) -ceq $origin } 'The local editor did not show the file'
Set-Field IndependentEditorText $draft
Wait-Until {
    (Fixture-Text IndependentEditorText) -ceq $draft -and (Ui IndependentEditorSave -popup).Current.IsEnabled
} 'Text edit did not mark a draft'
$window.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
Wait-Until {
    $info = (Ui ExitSummaryText).Current.HelpText
    $info -like '*独立文件编辑草稿*' -and $info.Contains($fixtureFile)
} 'Exit summary did not identify the unsaved file'
Check (!((Ui ExitSummaryText).Current.HelpText.Contains($draft))) 'Exit summary exposed file contents'
Invoke-Ui CloseButton
Wait-Until { !(Visible ExitSummaryText) -and (Fixture-Text IndependentEditorText) -ceq $draft } 'Cancelling exit lost the draft'
Check ([IO.File]::ReadAllText($localPath) -ceq $origin) 'Exit confirmation saved a draft'
Pass 'Main exit identifies only the file, keeps a cancelled draft, and does not write it'
Invoke-Ui IndependentEditorClose
Choose-Discard '取消'
Wait-Until { !(Editor-Choice '放弃草稿并关闭') -and (Fixture-Text IndependentEditorText) -ceq $draft } 'Cancelling editor close lost text'
Invoke-Ui IndependentEditorClose
Choose-Discard '放弃草稿并关闭'
Wait-Until { !(Ui IndependentEditorText -popup) } 'Editor did not close after discard'
Close-Tool IndependentFilesLeftEndpoint
Check ([IO.File]::ReadAllText($localPath) -ceq $origin) 'Discard changed the original'
Check-Effects $before
Check ((Assert-Target 1) -ceq $session) 'Opening the independent editor replaced the PTY'
Check (@((Api '/transfers').transfers).Count -eq 0) 'An editor action started an unexpected transfer'
Write-Json 'b11-cross.json' @{ session=$session; leftLogins=(Get-LoginCount $left); rightLogins=(Get-LoginCount $right)
    draftPreserved=$true; originalUnchanged=$true; transfers=0; approvalId=$row.id }
Pass 'Editor cancellation and discard kept original bytes and the original SSH session'
