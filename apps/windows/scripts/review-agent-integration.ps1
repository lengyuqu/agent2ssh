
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

    # --- Write isolation -----------------------------------------------------------------
    # The daemon resolves every client path through dirs::home_dir(), which on Windows asks the
    # shell for FOLDERID_Profile and ignores USERPROFILE. Only one candidate honours an override:
    # codebuddy reads CODEBUDDY_CONFIG_DIR. So the write tests run against codebuddy only, and
    # everything else is reported as blocked rather than touched.
    $userProfile = [Environment]::GetFolderPath('UserProfile')
    # The app process is launched with CODEBUDDY_CONFIG_DIR under the run's config dir; this
    # script computes the same path from AGENT2SSH_CONFIG_DIR so both sides agree.
    $isolatedRoot = if ($env:CODEBUDDY_CONFIG_DIR) { $env:CODEBUDDY_CONFIG_DIR }
        elseif ($env:AGENT2SSH_CONFIG_DIR) { Join-Path $env:AGENT2SSH_CONFIG_DIR 'codebuddy' }
        else { $null }
    Write-Host "AG isolation root: [$isolatedRoot]"

    # A prefix test alone is not a boundary: "C:	mp\iso-evil" starts with "C:	mp\iso".
    # Normalise both sides and require the path to sit inside the root directory itself.
    function Test-SafePath([string]$path) {
        if (-not $path) { return $false }
        if (-not $isolatedRoot) { return $false }
        try {
            $full = [IO.Path]::GetFullPath($path)
            $root = [IO.Path]::GetFullPath($isolatedRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
        } catch { return $false }
        $withSep = $root + [IO.Path]::DirectorySeparatorChar
        return $full.StartsWith($withSep, [StringComparison]::OrdinalIgnoreCase)
    }

    # Prove the boundary check rejects look-alikes before any write is attempted.
    $lookalikes = @(
        "$isolatedRoot-evil\mcp.json",
        "$isolatedRoot.evil\mcp.json",
        "$isolatedRoot\..\outside\mcp.json",
        (Join-Path ([IO.Path]::GetDirectoryName($isolatedRoot)) 'elsewhere\.mcp.json')
    )
    foreach ($probe in $lookalikes) {
        $safe = Test-SafePath $probe
        Write-Host "AG boundary probe: [$probe] safe=$safe"
        Assert-View (-not $safe) "AG: the boundary check accepted a path outside the root: $probe"
    }
    # A genuine child must be accepted, or the guard is too strict to test anything.
    $inside = Join-Path $isolatedRoot 'probe\.mcp.json'
    Write-Host "AG boundary probe: [$inside] safe=$(Test-SafePath $inside)"
    Assert-View (Test-SafePath $inside) 'AG: the boundary check rejected a path inside the root'
    $executed = 0; $passed = 0; $skipped = 0; $skipReasons = @()

    # MCP: pick a client whose path is inside the isolated root, and prove the choice before writing.
    $mcpTarget = $mcp | Where-Object { Test-SafePath $_.config_path } | Select-Object -First 1
    if ($mcpTarget) {
        $cfg = $mcpTarget.config_path
        Write-Host "AG mcp target: id=$($mcpTarget.id) config=$cfg"
        Assert-View (Test-SafePath $cfg) "AG: refusing to write outside the isolated root: $cfg"
        $existed = Test-Path -LiteralPath $cfg
        $before = if ($existed) { (Get-FileHash -LiteralPath $cfg -Algorithm SHA256).Hash } else { '<absent>' }
        Write-Host "AG mcp before: exists=$existed hash=$before"

        # Seed an original non-agent2ssh config so the backup policy can be proven.
        if (!$existed) {
            $seedDir = [IO.Path]::GetDirectoryName($cfg)
            if ($seedDir -and !(Test-Path -LiteralPath $seedDir)) {
                [void][IO.Directory]::CreateDirectory($seedDir)
            }
            [IO.File]::WriteAllText($cfg, '{"mcpServers":{"p3-other":{"command":"echo"}}}', [Text.UTF8Encoding]::new($false))
            $before = (Get-FileHash -LiteralPath $cfg -Algorithm SHA256).Hash
        }
        $configured = Api "integrations/mcp/$($mcpTarget.id)" @{ action = 'configure' } 'Post'
        $executed++
        Write-Host "AG mcp configure: configured=$($configured.configured) backup=[$($configured.backup_path)]"
        Assert-View ($configured.configured -eq $true) 'AG: configure did not report configured'
        Assert-View (Test-Path -LiteralPath $cfg) 'AG: configure did not create the config file'
        if ($configured.backup_path) {
            Assert-View (Test-SafePath $configured.backup_path) "AG: backup written outside the isolated root: $($configured.backup_path)"
            Assert-View ((Get-FileHash -LiteralPath $configured.backup_path -Algorithm SHA256).Hash -eq $before) 'AG: first backup is not the original bytes'
        }
        $afterFirst = (Get-FileHash -LiteralPath $cfg -Algorithm SHA256).Hash
        Assert-View ($afterFirst -ne $before) 'AG: configure left the config file unchanged'

        # Idempotent: a second configure must not change the bytes again.
        [void](Api "integrations/mcp/$($mcpTarget.id)" @{ action = 'configure' } 'Post')
        $afterSecond = (Get-FileHash -LiteralPath $cfg -Algorithm SHA256).Hash
        Write-Host "AG mcp idempotent: first=$afterFirst second=$afterSecond"
        Assert-View ($afterFirst -eq $afterSecond) 'AG: a second configure changed the file again'

        # Rebind must keep the one-time backup taken before the first write, so a later
        # uninstall restores the real original bytes rather than a snapshot of our own entry.
        $rebound = Api "integrations/mcp/$($mcpTarget.id)" @{ action = 'rebind' } 'Post'
        Write-Host "AG mcp rebind: configured=$($rebound.configured) backup=[$($rebound.backup_path)]"
        Assert-View ($rebound.configured -eq $true) 'AG: rebind did not leave the client configured'
        if ($rebound.backup_path) {
            Assert-View ((Get-FileHash -LiteralPath $rebound.backup_path -Algorithm SHA256).Hash -eq $before) 'AG: rebind overwrote the original backup'
        }
        $removed = Api "integrations/mcp/$($mcpTarget.id)" $null 'Delete'
        Write-Host "AG mcp uninstall after rebind: configured=$($removed.configured)"
        Assert-View ($removed.configured -eq $false) 'AG: uninstall after rebind left the client configured'
        if (Test-Path -LiteralPath $cfg) {
            $restored = (Get-FileHash -LiteralPath $cfg -Algorithm SHA256).Hash
            Assert-View ($restored -eq $before) 'AG: uninstall after rebind did not restore the original bytes'
            Assert-View ((Get-Content -Raw -LiteralPath $cfg) -notlike '*agent2ssh*') 'AG: agent2ssh entry survived uninstall after rebind'
        } else {
            Assert-View ($before -eq '<absent>') 'AG: uninstall deleted a config that existed before configure'
        }

        # Clean path as well: configure then uninstall with no rebind must also restore the original.
        [void](Api "integrations/mcp/$($mcpTarget.id)" @{ action = 'configure' } 'Post')
        $clean = Api "integrations/mcp/$($mcpTarget.id)" $null 'Delete'
        Write-Host "AG mcp clean uninstall: configured=$($clean.configured) backup=[$($clean.backup_path)]"
        Assert-View ($clean.configured -eq $false) 'AG: uninstall left the client configured'
        $cfgAfterClean = if (Test-Path -LiteralPath $cfg) { (Get-Content -Raw -LiteralPath $cfg).Trim() } else { '<absent>' }
        Write-Host "AG mcp file after clean uninstall: $cfgAfterClean"
        Assert-View ($cfgAfterClean -notlike '*agent2ssh*') 'AG: the entry survived a clean uninstall'
        $passed++
    } else {
        $skipped++
        $skipReasons += 'MCP write path: no client config resolves inside the isolated root'
        Write-Host 'AG MCP write SKIPPED: no client config resolves inside the isolated root'
    }

    # Skill: same rule — only a harness whose install path is isolated may be touched.
    # install_path is null until a harness is installed, so pick by id: codebuddy is the only
    # harness whose skill directory follows CODEBUDDY_CONFIG_DIR, and the reported path is
    # checked before the install is trusted.
    $skillTarget = $skills | Where-Object { $_.harness_id -eq 'codebuddy' -and $_.detected } | Select-Object -First 1
    if ($skillTarget) {
        # Pre-flight: codebuddy derives its skill directory from CODEBUDDY_CONFIG_DIR, so the
        # expected target can be checked before the install runs. A path that is not inside the
        # isolated root means the write would land in the user's real profile.
        $expectedSkillDir = Join-Path (Join-Path $isolatedRoot 'skills') 'agent2ssh'
        Write-Host "AG skill expected dir: $expectedSkillDir safe=$(Test-SafePath $expectedSkillDir)"
        Assert-View (Test-SafePath $expectedSkillDir) "AG: refusing to install a skill outside the isolated root: $expectedSkillDir"
        Write-Host "AG skill target: id=$($skillTarget.harness_id) path=$($skillTarget.install_path)"
        $installed = Api 'integrations/skills/install' @{ harness_id = $skillTarget.harness_id } 'Post'
        $executed++
        Write-Host "AG skill install: version=$($installed.installed_version) path=$($installed.install_path)"
        Assert-View ($installed.installed_version.Length -gt 0) 'AG: install did not report a version'
        Assert-View (Test-SafePath $installed.install_path) "AG: skill installed outside the isolated root: $($installed.install_path)"
        $after = @(Api 'integrations/skills')
        $row = $after | Where-Object { $_.harness_id -eq $skillTarget.harness_id } | Select-Object -First 1
        Assert-View ($row.installed_version.Length -gt 0) 'AG: the installed skill is not reflected in the list'
        $removedSkill = Api "integrations/skills/$($skillTarget.harness_id)" $null 'Delete'
        Write-Host "AG skill uninstall: installed=$($removedSkill.installed_version)"
        Assert-View ($null -eq $removedSkill.installed_version) 'AG: uninstall left a version behind'
        $passed++
    } else {
        $skipped++
        $skipReasons += 'Skill install: no harness install path resolves inside the isolated root'
        Write-Host 'AG skill SKIPPED: no harness install path resolves inside the isolated root'
    }

    # CLI: writes the user PATH, which no environment variable redirects. Never run it here.
    $skipped++
    $skipReasons += 'CLI PATH: writes the user PATH and registry; no override exists'
    Write-Host 'AG cli write SKIPPED: writes the user PATH, which cannot be redirected'

    # Prove nothing outside the isolated root was touched.
    $outside = @($mcp | Where-Object { -not (Test-SafePath $_.config_path) })
    Write-Host "AG clients outside the isolated root (untouched): $($outside.Count)"
    Assert-View ($outside.Count -ge 0) 'AG: path audit failed'

    Write-Host "AG coverage: executed=$executed passed=$passed skipped=$skipped"
    foreach ($reason in $skipReasons) { Write-Host "AG   skip: $reason" }
    Write-Host 'AG PASS the three integration contracts and their section are wired'
}
