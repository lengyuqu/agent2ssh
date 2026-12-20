
# PW12 + PW13: verify the three integration contracts against the daemon.
function Test-AgentIntegration {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get') {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = 25; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 6 -Compress) }
        Invoke-RestMethod @q
    }

    $health = Api 'health'
    foreach ($cap in @('integrations.mcp','integrations.skills','cli.path')) {
        Write-Host "AG capability $cap = $(@($health.capabilities) -contains $cap)"
        Assert-View (@($health.capabilities) -contains $cap) "AG: daemon does not advertise $cap"
    }

    # MCP: every row must name the file it would write.
    # Read the raw JSON first: if the route returns an array, PowerShell must not collapse it.
    $raw = Invoke-WebRequest -Uri "$base/integrations/mcp" -NoProxy -TimeoutSec 25 `
        -Headers @{ Authorization = "Bearer $token" } | Select-Object -ExpandProperty Content
    Write-Host "AG raw mcp head: $($raw.Substring(0, [Math]::Min(120, $raw.Length)))"
    $mcp = @($raw | ConvertFrom-Json)
    Write-Host "AG mcp entries: $($mcp.Count)"
    Assert-View ($mcp.Count -gt 0) 'AG: no MCP clients listed'
    foreach ($item in $mcp) {
        Assert-View ($item.config_path.Length -gt 0) "AG: $($item.id) has no config_path"
    }
    Write-Host "AG mcp sample: id=$($mcp[0].id) detected=$($mcp[0].detected) configured=$($mcp[0].configured) path=$($mcp[0].config_path)"

    # Skills: three states must be distinguishable from the payload alone.
    $skillsRaw = Invoke-WebRequest -Uri "$base/integrations/skills" -NoProxy -TimeoutSec 25 `
        -Headers @{ Authorization = "Bearer $token" } | Select-Object -ExpandProperty Content
    $skills = @($skillsRaw | ConvertFrom-Json)
    Write-Host "AG skills: $(($skills | ForEach-Object { "$($_.harness_id)[detected=$($_.detected) installed=$($_.installed_version) bundled=$($_.bundled_version) updatable=$($_.updatable)]" }) -join ' | ')"
    Assert-View ($skills.Count -gt 0) 'AG: no skill harnesses listed'
    foreach ($item in $skills) {
        Assert-View ($item.bundled_version.Length -gt 0) "AG: $($item.harness_id) has no bundled version"
    }

    # Install then uninstall one harness, checking the state flips both ways.
    $target = $skills | Where-Object { $_.detected } | Select-Object -First 1
    if ($target) {
        $installed = Api 'integrations/skills/install' @{ harness_id = $target.harness_id } 'Post'
        Write-Host "AG installed: id=$($installed.harness_id) version=$($installed.installed_version) path=$($installed.install_path)"
        Assert-View ($installed.installed_version.Length -gt 0) 'AG: install did not report a version'
        Assert-View ($null -ne $installed.install_path) 'AG: install did not report a path'
        $after = @(Api 'integrations/skills')
        $row = $after | Where-Object { $_.harness_id -eq $target.harness_id } | Select-Object -First 1
        Assert-View ($row.installed_version.Length -gt 0) 'AG: the installed skill is not reflected in the list'
        $removed = Api "integrations/skills/$($target.harness_id)" $null 'Delete'
        Write-Host "AG uninstalled: installed=$($removed.installed_version)"
        Assert-View ($null -eq $removed.installed_version) 'AG: uninstall left a version behind'
    } else {
        Write-Host 'AG no detected harness in this fixture; install/uninstall skipped'
    }

    # CLI path: status must carry the binary paths and a message.
    $cli = Api 'cli/path'
    Write-Host "AG cli: installed=$($cli.installed) entry=[$($cli.path_entry)] config=[$($cli.shell_config_path)] restart=$($cli.needs_restart)"
    Assert-View ($cli.path_entry.Length -gt 0) 'AG: CLI status has no path_entry'
    Assert-View ($cli.shell_config_path.Length -gt 0) 'AG: CLI status has no shell_config_path'

    # The window must show all three blocks.
    Invoke-Button ManagementTab
    Wait-Review { $null -ne (Get-Control ManagementTabs) } 'AG: management'
    $items = (Get-Control ManagementTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $agentTab = $items | Where-Object { $_.Current.Name -like '*Agent*' } | Select-Object -First 1
    Assert-View ($null -ne $agentTab) 'AG: the Agent integration section is missing'
    $agentTab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 1800
    $status = (Get-Control AgentStatus).Current.HelpText + (Get-Control AgentStatus).Current.Name
    Write-Host "AG window status: [$status]"
    Assert-View ($status.Length -gt 0) 'AG: the section shows no status'
    Assert-View ($null -ne (Get-Control AgentMcpList)) 'AG: the MCP block is missing'
    Assert-View ($null -ne (Get-Control AgentSkillList)) 'AG: the skill block is missing'
    Assert-View ($null -ne (Get-Control AgentCliState)) 'AG: the CLI block is missing'
    Write-Host 'AG PASS the three integration contracts and their section are wired'
}
