#requires -Version 7.3
# Run through review-b4-hosts.ps1 -B13References. The parent owns the isolated daemon,
# desktop and OpenSSH fixtures. Only this script's prefixed fixture data is added here.
if (!$B13References -or !$app -or !$left -or !$right -or !$config) {
    throw 'Run review-b4-hosts.ps1 -Package <directory> -B13References'
}

. "$PSScriptRoot/review-settings-navigation.ps1"
function Select-ReferenceSection([string]$query, [string]$page, [string]$listId) {
    Open-ReviewSettingsPage $window $query "Page_$page"
    Wait-Until { Visible $listId } "Settings list $listId did not open"
}

function Select-ReferenceResource([string]$listId, [string]$label) {
    Wait-Until {
        $list = Ui $listId
        if (!$list) { return $false }
        foreach ($item in $list.FindAll([Windows.Automation.TreeScope]::Descendants,
                [Windows.Automation.Condition]::TrueCondition)) {
            $selection = $null
            if ($item.Current.Name -ceq $label -and $item.TryGetCurrentPattern(
                    [Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) {
                $selection.Select()
                return $true
            }
        }
        return $false
    } "Missing resource $label in $listId"
}

function Expect-ReferenceStatus([string]$prefix, [string]$expected) {
    Wait-Until { (Label "$($prefix)ReferenceStatus") -ceq $expected } "Expected $prefix reference status '$expected'"
}

function Expect-ReferenceLocation([string]$prefix, [string]$alias, [string]$search) {
    Invoke-Ui "$($prefix)ReferenceHost-$alias"
    Wait-Until {
        (Selected-Alias $alias) -and !(Visible SettingsOverlay)
    } "Reference row did not locate exactly $alias"
    Check ((Get-Value Search) -ceq $search) "Locating $alias changed the search input"
    Check ((Label HostFilterCount) -like "*已定位 $alias*") "Sidebar did not identify the located host"
}

function Get-ReferenceSshAttempts($fixture) {
    $command = 'source /tmp/a2s-sftp-login-count >/dev/null; grep -c "^Connection from " "$log" || :'
    $value = (& $docker exec $fixture.Container bash -c $command | Out-String).Trim()
    Check ($LASTEXITCODE -eq 0 -and $value -match '^\d+$') 'Could not count SSH fixture connection attempts'
    [int]$value
}

function Read-ReferenceEffects {
    [ordered]@{
        hostConfigSha256 = (Get-FileHash -LiteralPath (Join-Path $config 'hosts.json')).Hash
        layoutSha256 = (Get-FileHash -LiteralPath $layoutFile).Hash
        sshAttempts = @(Get-ReferenceSshAttempts $left; Get-ReferenceSshAttempts $right)
        sshLogins = @(Get-LoginCount $left; Get-LoginCount $right)
        proxyPending = @($proxyListeners | ForEach-Object { $_.Pending() })
        sessions = @((Api '/sessions/usage').sessions | Where-Object { $_ })
        auditIds = @(Api '/audit?limit=100' | Where-Object { $_.action -in 'exec', 'terminal_send' } |
            ForEach-Object id | Sort-Object)
    }
}

function Check-ReferenceEffects($before, $after) {
    $unchanged = ($before | ConvertTo-Json -Depth 9 -Compress) -ceq ($after | ConvertTo-Json -Depth 9 -Compress)
    Check $unchanged 'Reference navigation changed daemon or layout data, connected to a fixture or executed a command'
    $observed = $after.sshAttempts + $after.sshLogins + $after.proxyPending + $after.sessions + $after.auditIds
    Check (@($observed | Where-Object { $_ }).Count -eq 0) 'The fixtures already had connection or execution activity'
}

function Update-ReferenceHost([string]$alias, [scriptblock]$edit) {
    $current = Api '/hosts' | Where-Object name -CEQ $alias
    Check ($null -ne $current) "Missing isolated fixture host $alias"
    $draft = $current.PSObject.Copy()
    & $edit $draft
    $null = Api '/hosts' PUT @{ intent = 'update'; original_name = $alias; expected = $current; host = $draft }
}

$proxyListeners = [Collections.Generic.List[Net.Sockets.TcpListener]]::new()
try {
    foreach ($ordinal in 1..3) {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $proxyListeners.Add($listener)
        $listener.Start()
    }

    $proxyA = @{ id = 'b13-ref-proxy-a'; name = 'B13 shared proxy'; protocol = 'http'; host = '127.0.0.1'
        port = $proxyListeners[0].LocalEndpoint.Port }
    $proxyB = @{ id = 'b13-ref-proxy-b'; name = $proxyA.name; protocol = 'http'; host = '127.0.0.1'
        port = $proxyListeners[1].LocalEndpoint.Port }
    $proxyEmpty = @{ id = 'b13-ref-proxy-empty'; name = 'B13 unused proxy'; protocol = 'http'; host = '127.0.0.1'
        port = $proxyListeners[2].LocalEndpoint.Port }
    foreach ($proxy in $proxyA, $proxyB, $proxyEmpty) { $null = Api '/proxies' POST $proxy }

    $key = Api '/keys/generate' POST @{ name = 'b13-ref-id'; algorithm = 'ed25519' }
    $unusedKey = Api '/keys/generate' POST @{ name = 'b13-ref-id-unused'; algorithm = 'ed25519' }
    $managedDirectory = [IO.Path]::GetFullPath((Join-Path $config 'keys')) + [IO.Path]::DirectorySeparatorChar
    foreach ($item in $key, $unusedKey) {
        $insideFixture = $item.private_path.StartsWith($managedDirectory, [StringComparison]::OrdinalIgnoreCase)
        Check $insideFixture 'Daemon returned a key path outside the isolated fixture keys directory'
    }
    $externalDir = [IO.Directory]::CreateDirectory((Join-Path $temp 'b13-references-external')).FullName
    $sameFilename = Join-Path $externalDir $key.name
    Copy-Item -LiteralPath $left.Key -Destination $sameFilename

    $alpha = Make-Host 'b13-ref-alpha' 'alpha' $left 'B13' 'references' '' @()
    $alpha.proxy_id = $proxyA.id
    $alpha.key_path = $key.private_path
    $beta = Make-Host 'b13-ref-beta' 'beta' $right 'B13' 'references' '' @()
    $beta.proxy_id = $proxyA.id
    $beta.key_path = $key.private_path.Replace('\', '/')
    $similar = Make-Host 'b13-ref-similar' 'alpha' $left 'B13' 'references' '' @()
    $similar.proxy_id = $proxyB.id
    $similar.key_path = $sameFilename
    foreach ($hostProfile in $alpha, $beta, $similar) {
        $null = Api '/hosts' PUT @{ intent = 'create'; host = $hostProfile }
    }

    Invoke-Ui Discover
    Wait-Until { (Host-Row $alpha.name) -and (Host-Row $beta.name) } 'Host sidebar did not read B13 fixtures'
    Invoke-Ui 'HostGroup-beta'
    Wait-Until { (Label 'HostGroup-beta') -like '展开分组*' -and !(Host-Row $beta.name) } 'Beta group did not fold'
    $searchValue = 'prod-console'
    Set-Value Search $searchValue
    Wait-Until { (Host-Row $searchValue) -and !(Host-Row $beta.name) } 'Sidebar filter did not exclude reference target'

    Select-ReferenceSection "代理" proxies ProxyList
    Select-ReferenceResource ProxyList "$($proxyEmpty.name) · http · 127.0.0.1:$($proxyEmpty.port)"
    Expect-ReferenceStatus Proxy '暂无主机引用'
    Check (!(Visible ProxyReferenceToggle)) 'Unused proxy has an expandable reference list'
    Select-ReferenceResource ProxyList "$($proxyB.name) · http · 127.0.0.1:$($proxyB.port)"
    Expect-ReferenceStatus Proxy '引用主机 · 1 台'
    Invoke-Ui ProxyReferenceToggle
    Wait-Until { Visible "ProxyReferenceHost-$($similar.name)" } 'Same-name second proxy did not show its own host'
    Check (!(Visible "ProxyReferenceHost-$($alpha.name)")) 'Same-name proxy included another proxy ID'
    Select-ReferenceResource ProxyList "$($proxyA.name) · http · 127.0.0.1:$($proxyA.port)"
    Expect-ReferenceStatus Proxy '引用主机 · 2 台'
    Invoke-Ui ProxyReferenceToggle
    Wait-Until {
        (Visible "ProxyReferenceHost-$($alpha.name)") -and (Visible "ProxyReferenceHost-$($beta.name)")
    } 'Proxy references did not expand to the two exact aliases'
    Invoke-Ui ProxyReferenceToggle
    Wait-Until { !(Visible "ProxyReferenceHost-$($beta.name)") } 'Proxy references did not collapse'
    Invoke-Ui ProxyReferenceToggle
    Pass 'Proxy references distinguish duplicate display names, empty results and list expansion'

    Close-ReviewSettings $window
    Toggle HostMultiSelect
    Wait-Until { (Ui HostMultiSelect).Current.HelpText -eq '多选已开启' } 'Host batch mode did not start'
    Select-Host $searchValue
    Select-ReferenceSection "代理" proxies ProxyList
    Select-ReferenceResource ProxyList "$($proxyA.name) · http · 127.0.0.1:$($proxyA.port)"
    Expect-ReferenceStatus Proxy '引用主机 · 2 台'
    Invoke-Ui ProxyReferenceToggle
    Invoke-Ui "ProxyReferenceHost-$($beta.name)"
    Wait-Until { (Label ProxyReferenceNotice) -like '*退出主机多选*' } 'Reference omitted the multi-select prompt'
    Close-ReviewSettings $window
    Check ((Selected-Alias $searchValue) -and !(Host-Row $beta.name)) 'Reference altered the multi-selection target'
    Toggle HostMultiSelect
    Wait-Until { (Ui HostMultiSelect).Current.HelpText -eq '多选已关闭' } 'Host batch mode did not exit'

    Invoke-Ui HostsTab
    Wait-Until { !(Visible Search) } 'Wide host sidebar did not close'
    Select-ReferenceSection "代理" proxies ProxyList
    Select-ReferenceResource ProxyList "$($proxyA.name) · http · 127.0.0.1:$($proxyA.port)"
    Expect-ReferenceStatus Proxy '引用主机 · 2 台'
    Invoke-Ui ProxyReferenceToggle
    $beforeNavigate = Read-ReferenceEffects
    Expect-ReferenceLocation Proxy $beta.name $searchValue
    Set-Value Search ''
    Wait-Until {
        !(Host-Row $beta.name) -and (Label 'HostGroup-beta') -like '展开分组*'
    } 'Locating a filtered alias changed the saved group folding'
    Set-Value Search $searchValue
    Invoke-Ui HostsTab
    Wait-Until { !(Visible Search) } 'Temporary wide host sidebar did not dismiss'

    Resize-App 830
    Select-ReferenceSection "SSH 密钥" keys KeyList
    Select-ReferenceResource KeyList "$($unusedKey.name) · ed25519"
    Expect-ReferenceStatus Key '暂无主机引用'
    Check (!(Visible KeyReferenceToggle)) 'Unused key has an expandable reference list'
    Select-ReferenceResource KeyList "$($key.name) · ed25519"
    Expect-ReferenceStatus Key '引用主机 · 2 台'
    Invoke-Ui KeyReferenceToggle
    Wait-Until { Visible "KeyReferenceHost-$($beta.name)" } 'Managed key references did not expand'
    Check (!(Visible "KeyReferenceHost-$($similar.name)")) 'External same-filename key was identified as a managed reference'
    Invoke-Ui KeyReferenceToggle
    Wait-Until { !(Visible "KeyReferenceHost-$($beta.name)") } 'Managed key references did not collapse'
    Invoke-Ui KeyReferenceToggle
    Expect-ReferenceLocation Key $beta.name $searchValue
    $afterNavigate = Read-ReferenceEffects
    Check-ReferenceEffects $beforeNavigate $afterNavigate
    Pass 'Managed key paths distinguish same filenames and locate in the narrow sidebar with unchanged layout and search'
    Invoke-Ui HostsTab
    Wait-Until { !(Visible Search) } 'Temporary narrow host sidebar did not dismiss'
    Resize-App 1200

    Select-ReferenceSection "SSH 密钥" keys KeyList
    Select-ReferenceResource KeyList "$($key.name) · ed25519"
    Expect-ReferenceStatus Key '引用主机 · 2 台'
    Invoke-Ui KeyReferenceToggle

    # Fixture mutations happen while the old buttons are still visible. Hash the new fixture
    # state immediately after each intentional change, before exercising the old reference.
    Update-ReferenceHost $beta.name { param($draft) $draft.port = $left.Port }
    $beforeStaleHost = Read-ReferenceEffects
    Invoke-Ui "KeyReferenceHost-$($beta.name)"
    Wait-Until { (Label KeyReferenceStatus) -like '*已变化*' } 'Reference accepted a host after its port changed'
    $afterStaleHost = Read-ReferenceEffects
    Check-ReferenceEffects $beforeStaleHost $afterStaleHost

    Select-ReferenceSection "代理" proxies ProxyList
    Select-ReferenceResource ProxyList "$($proxyA.name) · http · 127.0.0.1:$($proxyA.port)"
    Expect-ReferenceStatus Proxy '引用主机 · 2 台'
    Invoke-Ui ProxyReferenceToggle
    $renamed = $proxyA.Clone()
    $renamed.name = 'B13 renamed proxy'
    $null = Api '/proxies' POST $renamed
    $beforeStaleProxy = Read-ReferenceEffects
    Invoke-Ui "ProxyReferenceHost-$($beta.name)"
    Wait-Until { (Label ProxyReferenceStatus) -like '*已变化*' } 'Reference accepted a renamed proxy definition'
    Check (!(Visible Search)) 'Rejected reference reopened the host sidebar'
    $afterStaleProxy = Read-ReferenceEffects
    Check-ReferenceEffects $beforeStaleProxy $afterStaleProxy
    Invoke-Ui SettingsRefresh
    Select-ReferenceResource ProxyList "$($renamed.name) · http · 127.0.0.1:$($renamed.port)"
    Expect-ReferenceStatus Proxy '引用主机 · 2 台'
    Pass 'Stale host and proxy definitions require fresh selection; navigation creates no SSH attempts, proxy sockets or PTYs'

    Write-Json 'b13-references.json' @{
        targets = @($alpha.name, $beta.name)
        excluded = $similar.name
        navigate = @{ before = $beforeNavigate; after = $afterNavigate }
        staleHost = @{ before = $beforeStaleHost; after = $afterStaleHost }
        staleProxy = @{ before = $beforeStaleProxy; after = $afterStaleProxy }
    }
}
finally {
    foreach ($listener in $proxyListeners) { $listener.Stop() }
}
