# Loaded by test-view.ps1 with a real window and test-pty.ps1's isolated daemon.
. "$PSScriptRoot/wux-host-form-view.ps1"

function Read-ManagementFixture([string]$route) {
    $token = (Get-Content -Raw -LiteralPath "$env:AGENT2SSH_CONFIG_DIR/daemon.token").Trim()
    $result = Invoke-RestMethod "http://$env:AGENT2SSH_DAEMON_ADDR/$route" -Headers @{Authorization="Bearer $token"} -NoProxy -TimeoutSec 5
    return $result
}

function Wait-Control([string]$id) {
    Wait-Review { $null -ne (Get-Control $id) } "Missing control $id"
}

function Field([string]$id, [string]$value) {
    Wait-Control $id
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}

function Invoke-HostAction([string]$id) {
    if ($id -eq 'HostImport') {
        Invoke-Button HostCreate
        Invoke-Button HostImport
        return
    }
    $action = switch ($id) {
        HostEdit { 'SidebarContextEdit' }
        HostDelete { 'SidebarContextDelete' }
        HostRetain { 'SidebarContextRetain' }
        HostFingerprint { 'SidebarContextFingerprint' }
        default { throw "Unknown host action $id" }
    }
    Activate-TestWindow
    $selection = (Get-Control HostList).GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern)
    $rows = $selection.Current.GetSelection()
    if ($rows.Count -ne 1) { throw "Expected one selected host for $id" }
    $target = $rows[0].Current.Name
    Wait-Review {
        $current = $selection.Current.GetSelection()
        if ($current.Count -ne 1 -or $current[0].Current.Name -cne $target) { return $false }
        $current[0].SetFocus()
        $current[0].Current.HasKeyboardFocus
    } "Could not focus the selected host for $id"
    Check-Foreground
    [System.Windows.Forms.SendKeys]::SendWait('+{F10}')
    Wait-Control $action
    $current = $selection.Current.GetSelection()
    if ($current.Count -ne 1 -or $current[0].Current.Name -cne $target) { throw "Host changed before $id" }
    Invoke-Button $action
}

function RetainedHostVisible([string]$alias) {
    $list = Get-Control HostList
    if (!$list) { return $false }
    $rows = $list.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    @($rows | Where-Object { $_.Current.Name -like "$alias *已保留连接*" }).Count -eq 1
}

function Password([string]$id, [string]$value) {
    # Resolve the visible control in this dialog once. A previous round of an
    # interactive challenge can still be leaving the automation tree.
    $field = @{}
    Wait-Review {
        $field.Editor = Get-Control $id
        $field.Editor -and $field.Editor.Current.IsEnabled
    } "Password editor unavailable: $id"
    $editor = $field.Editor
    # Expanding key options can place the editor below the fold. Focus it
    # first, then require that WinUI actually brought the field into view.
    if ($editor.Current.IsOffscreen) {
        $editor.SetFocus()
        Wait-Review { !$editor.Current.IsOffscreen } "Password editor outside the form viewport: $id"
    }
    $pattern = $null
    if ($editor.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern,[ref]$pattern)) {
        try { $pattern.SetValue($value); return } catch {}
    }
    Activate-TestWindow
    $editor.SetFocus()
    if (!$editor.Current.HasKeyboardFocus) { throw "Password editor did not receive focus: $id" }
    Send-Keys "^a$value"
}

function Select-Index([string]$id, [int]$index) {
    Wait-Control $id
    $combo = Get-Control $id
    Activate-TestWindow
    $combo.SetFocus()
    $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Send-Keys ('{HOME}' + ('{DOWN}' * $index) + '{ENTER}')
}

function Close-ManagementSettings {
    Close-ReviewSettings $window
}

function Management-Pane([ValidateSet('credentials','keys','groups','proxies','trust')][string]$page) {
    if ($page -eq 'credentials') {
        Close-ManagementSettings
        Invoke-Button CredentialsTab
        Wait-Review { (Wux-Visible VaultStatus) -and (Get-Label ManagementStatus) -like 'daemon *' } 'Credentials data unavailable'
        return
    }

    if (!(Get-Control SettingsSearch)) { Invoke-Button SettingsTab }
    Wait-Review { Get-Control SettingsCategories } 'Settings navigation did not open'
    $navigation = Get-Control SettingsCategories
    $id = "SettingsNav_$page"
    $scroll = $null
    if (!(Get-Control $id) -and $navigation.TryGetCurrentPattern(
        [System.Windows.Automation.ScrollPattern]::Pattern, [ref]$scroll) -and $scroll.Current.VerticallyScrollable) {
        $scroll.SetScrollPercent(-1, 0)
        Wait-Ui
        for ($step = 0; !(Get-Control $id) -and $scroll.Current.VerticalScrollPercent -lt 100 -and $step -lt 12; $step++) {
            $scroll.Scroll([System.Windows.Automation.ScrollAmount]::NoAmount,
                [System.Windows.Automation.ScrollAmount]::LargeIncrement)
            Wait-Ui
        }
    }
    Wait-Review { Get-Control $id } "Missing settings destination $page"
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    $firstControl = @{keys='KeyGenerate'; groups='GroupCreate'; proxies='ProxyCreate'; trust='TrustImport'}[$page]
    Wait-Review { (Wux-Visible $firstControl) -and (Get-Label SettingsStatus) -like 'daemon *' } "Settings data unavailable on $page"
}

function Select-Row([string]$list, [string]$label) {
    Wait-Review {
        $control = Get-Control $list
        if ($control) {
            $items = $control.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)
            foreach ($row in $items) {
                $selection = $null
                if ($row.Current.Name -like $label -and $row.TryGetCurrentPattern(
                    [System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) {
                    $selection.Select()
                    return $true
                }
            }
        }
        return $false
    } "Cannot select $label in $list"
    Wait-Ui 120
}

function Management-Submit([string]$case) {
    Wait-Control PrimaryButton
    Invoke-Button PrimaryButton
    Wait-Review {
        if ($null -eq (Get-Control PrimaryButton)) { return $true }
        # The dialog can display a detailed progress message during a slow write.
        # Wait for the in-flight control to disappear before treating feedback as an error.
        $waiting = Get-Control ManagementDialogStopWait
        if ($waiting -and !$waiting.Current.IsOffscreen) { return $false }
        $message = Get-Label ManagementDialogMessage
        if ($message -and $message -ne '正在处理…') { throw "$case / $message" }
        return $false
    } $case
}

function Open-ManagementHost([string]$alias) {
    Close-ManagementSettings
    Show-FixtureHosts
    Select-Row HostList "$alias *"
    Invoke-Button OpenHost
}

function Native-ExecProof([string]$alias, [string]$marker) {
    Open-ManagementHost $alias
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } "$alias did not open a live PTY"
    Send-PtyLine "echo $marker > $marker"
    Assert-RemoteMarker $marker $marker $alias
    Invoke-Button Disconnect
    Invoke-Button PrimaryButton
    Wait-Review { (Get-Label Bytes) -like '已关闭*' } "$alias did not close its PTY"
}

function Add-ManagementHost([string]$alias, [int]$port, [string]$user, [string]$key) {
    Close-ManagementSettings
    Open-ManagementNewHost
    Field HostAliasInput $alias
    Field HostAddressInput '127.0.0.1'
    Field HostUserInput $user
    Field HostPortInput "$port"
    foreach ($id in 'HostAddressInput','HostUserInput','HostPortInput','HostAuthenticationMethod') {
        Assert-View (Wux-Visible $id) "First-screen host field $id"
    }
    Assert-View (!(Wux-Visible HostProxyInput) -and !(Wux-Visible HostTagsInput)) 'Advanced fields begin collapsed'
    if ($key) {
        Select-Index HostAuthenticationMethod 1
        Assert-View (Wux-Visible HostKeyPathInput) 'Private key field is visible on the first screen'
        Field HostKeyPathInput $key
    }
    Management-Submit "Create $alias"
}

function Test-ManagementView {
    Assert-Fixture
    $dir = $env:AGENT2SSH_CONFIG_DIR
    $fixture = Get-Content -Raw -LiteralPath "$dir/management-fixture.json" | ConvertFrom-Json
    $plain = Join-Path $dir 'client'
    $encrypted = Join-Path $dir 'encrypted-client'
    Test-WuxNewHostForm
    Add-ManagementHost 'w6-direct' $fixture.sshPort $fixture.sshUser $plain
    Wait-Review { (Get-Label WorkspaceHostAlias) -eq 'w6-direct' } 'Saved first host selected in the workspace'
    Assert-View (!(Wux-Visible Input) -and !(Get-Control TerminalSessionTab1)) 'Normal save did not open a terminal'
    Invoke-Button WorkspaceEditHost
    Assert-View ((Read-WuxHostField HostAliasInput) -eq 'w6-direct') 'Workspace edit returns to the saved profile'
    Invoke-Button CloseButton
    Test-WuxEditHostForm 'w6-direct'
    Invoke-Button TerminalTab
    Invoke-Button WorkspaceConnectHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'First explicit connection did not open the saved host'
    Send-PtyLine 'echo w6-first > w6-first'
    Assert-RemoteMarker 'w6-first' 'w6-first' 'w6-direct'
    Invoke-Button Disconnect
    Invoke-Button PrimaryButton
    Wait-Review { (Get-Label Bytes) -like '已关闭*' } 'First terminal did not close'
    Write-Host 'PASS first host created from an empty directory and used through real OpenSSH PTY'

    # Exercise both first-connection methods while the workspace tab is still
    # visible, before the proxy and trust cases fill the virtualized tab strip.
    Test-WuxPasswordHost $fixture.promptPort
    Management-Pane credentials
    Wait-Review { (Get-Label VaultStatus) -like '凭据自动加密*' } 'Automatic credential storage unavailable'

    Management-Pane keys
    Invoke-Button KeyGenerate
    Field KeyName 'w6-generated'
    Management-Submit 'Generate managed key'
    Invoke-Button KeyImport
    Field KeyImportPath $encrypted
    Field KeyImportName 'w6-encrypted'
    Management-Submit 'Copy encrypted key'
    $keys = @(Read-ManagementFixture 'keys')
    $managed = $keys | Where-Object name -EQ 'w6-encrypted'
    if (!$managed -or !$keys.Where({$_.name -eq 'w6-generated'}).Count) { throw 'Managed keys not read back' }

    Close-ManagementSettings
    Show-FixtureHosts
    Select-Row HostList 'w6-direct *'
    Invoke-HostAction HostEdit
    Field HostAliasInput 'w6-locked-key'
    $keyIndex = [Array]::IndexOf([string[]]$keys.name,'w6-encrypted') + 1
    Select-Index HostManagedKey $keyIndex
    Management-Submit 'Rename host and select managed key'
    $renamed = @(Read-ManagementFixture 'hosts') | Where-Object name -EQ 'w6-locked-key'
    if (!$renamed -or $renamed.key_path -ne $managed.private_path) { throw 'The chosen managed key was not saved' }

    Management-Pane credentials
    Select-Index PassphraseHost 0
    Invoke-Button PassphraseRemember
    Password TemporaryPassphrase 'fixture-key-pass'
    Management-Submit 'Remember temporary private-key passphrase'
    Native-ExecProof 'w6-locked-key' 'w6-temporary'
    Management-Pane credentials
    Invoke-Button PassphraseForget
    Management-Submit 'Forget per-host passphrase'
    Invoke-Button PassphraseClear
    Management-Submit 'Clear temporary passphrases'

    Show-FixtureHosts
    Select-Row HostList 'w6-locked-key *'
    Invoke-HostAction HostEdit
    Open-WuxHostExpander HostKeyOptions
    Wait-Control HostPassphraseAction
    Select-Index HostPassphraseAction 1
    Wait-Review { (Get-Control HostPassphrase).Current.IsEnabled } 'Private-key replacement editor did not open'
    Password HostPassphrase 'fixture-key-pass'
    Management-Submit 'Save persistent passphrase'
    Native-ExecProof 'w6-locked-key' 'w6-persistent'
    Management-Pane credentials
    if (!(Test-Path -LiteralPath "$dir/secrets.enc")) { throw 'Missing encrypted credential store' }
    Wait-Review { (Get-Label VaultStatus) -like '凭据自动加密*' } 'Credentials not ready after save'
    Write-Host 'PASS managed key generation/copy, host rename, temporary and stored passphrases without master password'

    Management-Pane groups
    Invoke-Button GroupCreate
    Field GroupName 'w6-group'
    Field GroupSortOrder '4'
    Management-Submit 'Create host group'
    Management-Pane proxies
    Invoke-Button ProxyCreate
    Field ProxyName 'w6-proxy'
    Field ProxyHost '127.0.0.1'
    Field ProxyPort "$($fixture.proxyPort)"
    Field ProxyUsername 'fixture'
    Select-Index ProxyPasswordAction 1
    Password ProxyPassword 'fixture-proxy-pass'
    Management-Submit 'Create authenticated HTTP proxy'

    $sshConfig = Join-Path $dir 'import-config'
    @"
Host w6-via
  HostName 127.0.0.1
  User $($fixture.sshUser)
  Port $($fixture.sshPort)
  IdentityFile $($plain.Replace('\','/'))
"@ | Set-Content -LiteralPath $sshConfig -Encoding utf8NoBOM
    Close-ManagementSettings
    Show-FixtureHosts
    Invoke-HostAction HostImport
    Field HostImportPath $sshConfig
    Management-Submit 'Import an OpenSSH profile'
    Select-Row HostList 'w6-via *'
    Invoke-HostAction HostEdit
    Open-WuxHostExpander HostAdvancedOptions
    Select-Index HostGroupInput 1
    Select-Index HostProxyInput 1
    Management-Submit 'Bind proxy and group'
    Native-ExecProof 'w6-via' 'w6-http'

    Management-Pane proxies
    Select-Row ProxyList 'w6-proxy*'
    Invoke-Button ProxyEdit
    Select-Index ProxyProtocol 1
    Management-Submit 'Change to SOCKS5 while keeping proxy credentials'
    Native-ExecProof 'w6-via' 'w6-socks'
    Management-Pane proxies
    Select-Row ProxyList 'w6-proxy*'
    Invoke-Button ProxyDelete
    Management-Submit 'Delete proxy while keeping the unresolvable host reference'
    $via = @(Read-ManagementFixture 'hosts') | Where-Object name -EQ 'w6-via'
    if (!$via.proxy_id) { throw 'Deleting a proxy silently switched the host to a direct connection' }

    Close-ManagementSettings
    Show-FixtureHosts
    Select-Row HostList 'w6-via *'
    Invoke-HostAction HostEdit
    # Explicitly remove the missing proxy in the host form before choosing the jump route.
    Open-WuxHostExpander HostAdvancedOptions
    Select-Index HostProxyInput 0
    Select-Index HostJumpInput 1
    Management-Submit 'Select a jump host'
    Native-ExecProof 'w6-via' 'w6-jump'
    Write-Host 'PASS SSH config import, host group, authenticated HTTP CONNECT, SOCKS5 and SSH jump'

    Management-Pane groups
    Select-Row GroupList 'w6-group'
    Invoke-Button GroupEdit
    Field GroupName 'w6-renamed-group'
    Management-Submit 'Rename group'
    Select-Row GroupList 'w6-renamed-group'
    Invoke-Button GroupDelete
    Management-Submit 'Remove group and reassign its host'
    $via = @(Read-ManagementFixture 'hosts') | Where-Object name -EQ 'w6-via'
    if ($via.group -ne 'default' -or $via.proxy_id) { throw 'Group or proxy references survived removal' }

    Add-ManagementHost 'w6-prompt' $fixture.promptPort 'fixture-2fa' ''
    Open-ManagementHost 'w6-prompt'
    Management-Pane credentials
    foreach ($pair in @(@('*Fixture password*','fixture-auth-pass'),@('*Fixture code*','fixture-code'),@('*Fixture backup*','fixture-backup'))) {
        Select-Row PromptList $pair[0]
        Invoke-Button PromptAnswer
        Password PromptResponse $pair[1]
        Management-Submit "Answer $($pair[0])"
    }
    $null = Read-PtyId 'w6-prompt'
    Invoke-Button TerminalTab
    Invoke-Button Disconnect
    Invoke-Button PrimaryButton
    Wait-Review { (Get-Label Bytes) -like '已关闭*' } 'Prompt session closed'
    Write-Host 'PASS multi-round SSH keyboard-interactive prompts and real authenticated PTY'

    Show-FixtureHosts
    Select-Row HostList 'w6-via *'
    Invoke-HostAction HostDelete
    Management-Submit 'Delete imported host'
    Show-FixtureHosts
    Select-Row HostList 'w6-locked-key *'
    Invoke-HostAction HostRetain
    Wait-Review { RetainedHostVisible 'w6-locked-key' } 'Retained connection visible'
    Select-Row HostList 'w6-locked-key *'
    Invoke-HostAction HostRetain
    Wait-Review { !(RetainedHostVisible 'w6-locked-key') } 'Retained connection released'

    $originalFingerprint = Fixture-Request 'hosts/w6-locked-key/fingerprint' @{}
    if (!$originalFingerprint.trusted) { throw 'The original fixture SSH fingerprint was not trusted' }
    docker.exe exec $env:AGENT2SSH_TEST_MANAGEMENT_CONTAINER bash /tmp/a2s-fixture-rotate
    if ($LASTEXITCODE -ne 0) { throw 'Could not rotate the isolated SSH host key' }
    Wait-Ui 600
    $rotatedFingerprint = Fixture-Request 'hosts/w6-locked-key/fingerprint' @{}
    if ($rotatedFingerprint.trusted -or $rotatedFingerprint.fingerprintSha256 -eq $originalFingerprint.fingerprintSha256 -or
        $rotatedFingerprint.expectedFingerprintSha256 -ne $originalFingerprint.fingerprintSha256) {
        throw 'The rotated key did not differ from the saved fixture fingerprint'
    }
    Open-ManagementHost 'w6-locked-key'
    Wait-Review { (Get-Label Bytes) -like '已关闭*' } 'An unconfirmed changed fingerprint was accepted'
    Show-FixtureHosts
    Select-Row HostList 'w6-locked-key *'
    Invoke-HostAction HostFingerprint
    Management-Submit 'Confirm the changed fingerprint'
    Native-ExecProof 'w6-locked-key' 'w6-rekey'
    Write-Host 'PASS changed fingerprint blocks connection until explicit confirmation'

    $file = Join-Path $dir 'import-known-hosts'
    $key = (Get-Content -Raw -LiteralPath "$dir/fixture-host.pub").Trim()
    "trust-fixture.invalid $key" | Set-Content -LiteralPath $file -Encoding utf8NoBOM
    Management-Pane trust
    Invoke-Button TrustImport
    Field TrustImportPath $file
    Invoke-Button PrimaryButton
    Wait-Review { (Get-Label PrimaryButton) -eq '导入' } 'Trust import confirmation'
    Management-Submit 'Import the previewed OpenSSH record'
    if ((Get-Content -Raw -LiteralPath "$dir/known_hosts.json") -notlike '*trust-fixture.invalid*') {
        throw 'Imported trust was not recorded'
    }
    Close-ManagementSettings
    Show-FixtureHosts
    Select-Row HostList 'w6-locked-key *'
    Invoke-HostAction HostDelete
    Management-Submit 'Delete the unreferenced host'
    Management-Pane keys
    Select-Row KeyList 'w6-encrypted*'
    Invoke-Button KeyDelete
    Management-Submit 'Delete the unreferenced managed key'
    if (@(Read-ManagementFixture 'keys' | Where-Object name -EQ 'w6-encrypted').Count -ne 0) {
        throw 'Managed key was not deleted'
    }
    Write-Host 'PASS trust preview/import and unreferenced key and host deletion'

    Test-WuxLongHostAliases $fixture.sshPort $fixture.sshUser
}
