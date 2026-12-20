
# PW16: the local environment picker must reflect the daemon's catalog, including invalid ones.
function Test-LocalEnvironments {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get') {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = 20; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 6 -Compress) }
        Invoke-RestMethod @q
    }

    $health = Api 'health'
    Assert-View (@($health.capabilities) -contains 'local-environments.list') 'LE: capability missing'

    # A custom environment, written the way a user would.
    $envFile = Join-Path $env:AGENT2SSH_CONFIG_DIR 'environments.toml'
    $customId = "auditenv$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    @"
[[environment]]
id = "$customId"
base = "cmd"
description = "audit probe env"
"@ | Set-Content -LiteralPath $envFile -Encoding UTF8
    Start-Sleep -Milliseconds 800

    $list = @((Api 'local-environments').environments)
    Write-Host "LE entries: $(($list | ForEach-Object { "$($_.id)[$($_.source)]" }) -join ' | ')"
    Assert-View ($list.Count -gt 0) 'LE: the daemon listed no environments'
    $builtins = @($list | Where-Object { $_.source -eq 'builtin' })
    Assert-View ($builtins.Count -gt 0) 'LE: no builtin environments listed'
    $custom = $list | Where-Object { $_.id -eq "local:$customId" } | Select-Object -First 1
    Assert-View ($null -ne $custom) "LE: the custom environment local:$customId is not listed"
    Assert-View ($custom.valid -eq $true) "LE: a valid custom environment was reported invalid: $($custom.problem)"
    Write-Host "LE custom: id=$($custom.id) base=$($custom.base) valid=$($custom.valid) desc=$($custom.description)"

    # An invalid definition must still be listed, with a reason.
    $badId = "auditbad$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    @"
[[environment]]
id = "$badId"
base = "wsl"

[environment.env]
FOO = "bar"
"@ | Set-Content -LiteralPath $envFile -Encoding UTF8
    Start-Sleep -Milliseconds 800
    $list2 = @((Api 'local-environments').environments)
    $bad = $list2 | Where-Object { $_.id -eq "local:$badId" } | Select-Object -First 1
    Write-Host "LE invalid entry present=$($null -ne $bad) valid=$(if($bad){$bad.valid}) problem=$(if($bad){$bad.problem})"
    Assert-View ($null -ne $bad) 'LE: an invalid definition was silently hidden'
    Assert-View ($bad.valid -eq $false) 'LE: an invalid definition was reported valid'
    Assert-View ($bad.problem.Length -gt 0) 'LE: an invalid definition has no reason'

    # The picker in the execution window must show the daemon's list, not the old hardcoded four.
    Show-FixtureHosts
    Wait-Review { $null -ne (Get-Control HostList) } 'LE: host list'
    Wait-Ui 800
    $row = $null
    for ($i = 0; $i -lt 80; $i++) {
        $row = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like 'w3-one*' } | Select-Object -First 1
        if ($row) { break }
        Start-Sleep -Milliseconds 250
    }
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'LE: open'
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'LE: terminal'
    Invoke-Button ExecuteButton
    Wait-Ui 2200
    $exec = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::NameProperty, '执行 · Agent2SSH'))
    Assert-View ($null -ne $exec) 'LE: the execution window did not open'
    $note = $exec.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'LocalEnvironmentNote'))
    Assert-View ($null -ne $note) 'LE: the environment note is missing'
    $noteText = $note.Current.HelpText + $note.Current.Name
    Write-Host "LE picker note: [$noteText]"
    # With an invalid definition present the note leads with that, because it is the thing the
    # user has to act on; the counts appear only when everything is usable.
    Assert-View ($noteText -like '*无效*') "LE: the picker does not mention the invalid definition: [$noteText]"
    Assert-View ($noteText -like '*已禁用*') "LE: the picker does not say the invalid one is disabled: [$noteText]"

    # Clean up so the fixture is not left with a broken definition.
    Remove-Item -LiteralPath $envFile -ErrorAction SilentlyContinue
    Write-Host 'LE PASS the catalog and its invalid entries reach the picker'
}
