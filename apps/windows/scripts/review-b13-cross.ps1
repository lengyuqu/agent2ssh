#requires -Version 7.3
# Loaded by review-b4-hosts with an isolated daemon, two disposable sshd containers
# and two proxies sharing the same display name. No real host configuration is used.
if (!$B13Cross -or !$app -or !$window -or !$left -or !$right) {
    throw 'Run review-b4-hosts.ps1 -Package <directory> -B13Cross'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"
function Chosen([string]$id, [string]$value) {
    $node = Ui $id -popup
    if (!$node) { return $false }
    $items = $node.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    return $items.Count -eq 1 -and $items[0].Current.Name -ceq $value
}
function Field-Text([string]$id) {
    if ($field = Ui $id -popup) {
        $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value
    }
}
function Open-SinglePane {
    $tabs = Ui ModeTabs -popup
    $labels = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, '单机')
    foreach ($tab in $tabs.FindAll([Windows.Automation.TreeScope]::Descendants, $labels)) {
        $pattern = $null
        if ($tab.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
            $pattern.Select()
            return
        }
    }
    throw 'Single-target tab not found in the execution window'
}
$before = Read-Effects
$store = Join-Path $config 'hosts.json'
$sha = (Get-FileHash -LiteralPath $store).Hash
$draft = "echo draft-$runId"
$stdin = "input-$runId"
Assert-Target 0
Select-Host prod-api
Choose-Navigation '打开执行工作台' 'open-execution'
Wait-Until { (Chosen SingleTarget 'prod-api') -and (Visible ExecutionCommand) } 'Missing single-host draft target'
$execHandle = (Tool-Window ExecutionCommand).Current.NativeWindowHandle
Set-Field ExecutionCommand $draft
(Ui ExecInputOptions -popup).GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
Set-Field ExecStdinManual $stdin
Foreground
Choose-Navigation '检查连通性 stage-worker' 'host-ping:stage-worker'
Wait-Until { (Visible RunPing) -and (Chosen PingTargets 'stage-worker') } 'Host-specific Ping did not select stage-worker'
Check ((Tool-Window RunPing).Current.NativeWindowHandle -eq $execHandle) 'Ping used a second workbench'
Check ((Field-Text ExecutionCommand) -ceq $draft) 'Opening Ping changed the command'
Assert-Target 0
Open-SinglePane
Wait-Until { (Chosen SingleTarget 'prod-api') -and (Field-Text ExecStdinManual) -ceq $stdin } 'Opening Ping changed the original target or input'
Pass 'Host-specific Ping preserved the execution window, command, target and standard input'
Foreground
Select-Host stage-api
Open-SelectedHostContext stage-api
Invoke-Ui SidebarContextPing
Wait-Until { (Visible RunPing) -and (Chosen PingTargets 'stage-api') } 'Menu Ping selected a different target'
Foreground
Choose-Navigation '连通性检测' 'open-execution-ping'
Wait-Until { (Visible RunPing) -and (Chosen PingTargets 'stage-api') } 'Generic Ping reset a selection'
Check (!(Visible PingResults) -or (Ui PingResults -popup).FindAll([Windows.Automation.TreeScope]::Children,
    [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,
        [Windows.Automation.ControlType]::ListItem)).Count -eq 0) 'Opening a view initiated a probe'
Check-Effects $before
Assert-Target 0
Close-Tool RunPing
Pass 'Menu target and generic Ping navigation caused no login, execution or terminal'

Choose-Navigation '密钥引用主机' 'nav-key-references'
Wait-Until { Visible KeyList } 'No key management view'
Choose-Navigation '代理引用主机' 'nav-proxy-references'
Wait-Until { Visible ProxyList } 'No proxy management view'
Pass 'Palette routes selected the key and proxy management pages'
Ensure-Sidebar
Set-Value Search 'prod-api'
Wait-Until { (Host-Row 'prod-api') -and !(Host-Row 'legacy-b') } 'Host filter did not narrow the list'
Choose-Navigation '连接拓扑' 'nav-topology'
Set-Field TopologySearch 'b13-shared'
$nodeId = 'TopologyRow-Proxy:b13-shared'
Wait-Until { Visible $nodeId } 'The requested proxy node was not visible'
(Ui $nodeId -popup).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
Wait-Until { (Label TopologyDetails).Contains('ID b13-shared') } 'Wrong node details'
Invoke-Ui TopologyOpenProxyManagement
Wait-Until { (Visible ProxyList) -and (Label ProxyReferenceStatus) -like '*1 台*' } 'Proxy references were not loaded after navigation'
if (!(Visible ProxyReferenceHost-legacy-b) -and (Visible ProxyReferenceToggle)) { Invoke-Ui ProxyReferenceToggle }
Wait-Until { (Visible ProxyReferenceHost-legacy-b) -and !(Visible ProxyReferenceHost-legacy-a) } 'Same-name proxies were confused'
Invoke-Ui ProxyReferenceHost-legacy-b
Wait-Until { (Selected-Alias 'legacy-b') -and (Get-Value Search) -ceq 'prod-api' } 'Reference did not reveal the exact host under a filter'
Check ((Get-FileHash -LiteralPath $store).Hash -ceq $sha) 'Cross-module navigation rewrote the host store'
Check-Effects $before
Assert-Target 0
Check (@(Api '/forwards').Count -eq 0 -and @((Api '/transfers').transfers).Count -eq 0) 'Navigation created a tunnel or transfer'
Close-Tool TopologySearch
Write-Json 'b13-cross.json' @{ target='prod-api'; ping='stage-worker'; menu='stage-api'; draft=$true; input=$true
    proxyId='b13-shared'; located='legacy-b'; filter=(Get-Value Search); hostsUnchanged=$true
    sessions=0; logins=@(Get-LoginCount $left; Get-LoginCount $right); transfers=0; tunnels=0 }
Pass 'Topology to same-name proxy to filtered host kept configuration and SSH state unchanged'
