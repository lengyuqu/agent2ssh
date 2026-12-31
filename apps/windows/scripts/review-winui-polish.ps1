#requires -Version 7.3
# Exercise a separate unpackaged WinUI instance. Never use the personal daemon or layout.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][string]$OutputDirectory,
      [string]$Theme='dark', [int]$Width=1180, [int]$Height=770, [switch]$Extended, [switch]$Matrix, [switch]$Tools, [switch]$Empty, [switch]$SettingsPages, [switch]$Keyboard, [switch]$Geometry,
      [ValidateSet('History','Pending','Empty')][string]$ReviewState='History',
      [switch]$ReviewOnly, [switch]$ContextCheck, [switch]$PreviewCheck, [ValidateSet('light','dracula','dark','app','system')][string]$PreviewPalette='light')
if ($ContextCheck) {
    if ($Empty -or $ReviewOnly -or $PreviewCheck -or $Geometry) {throw 'Run -ContextCheck separately.'}
    . "$PSScriptRoot/review-winui-geometry.ps1"
}
if ($ReviewOnly) {
    if ($Geometry -or $PreviewCheck -or $Extended -or $Tools -or $Matrix) {throw 'Run -ReviewOnly separately.'}
    . "$PSScriptRoot/review-winui-geometry.ps1"
}
if ($PreviewCheck) {
    if ($Geometry -or $Tools -or $Extended -or $Matrix) { throw 'Run -PreviewCheck separately with a clean local shell.' }
    $Empty=$true
    . "$PSScriptRoot/review-winui-geometry.ps1"
}
if($Geometry){
    if($Empty){throw 'Use a separate first-use run without -Geometry.'}
    $Tools=$Extended=$SettingsPages=$true
    . "$PSScriptRoot/review-winui-geometry.ps1"
}
$ErrorActionPreference='Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing.Common
. "$PSScriptRoot/review-settings-navigation.ps1"
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class WuiCapture {
 [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr other,int x,int y,int w,int h,int flags);
 [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd, IntPtr dc, uint flags);
 [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
 [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
 [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
 [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
}
"@
$oldDpi=[WuiCapture]::SetThreadDpiAwarenessContext(-4)
$pkg=(Resolve-Path -LiteralPath $Package).Path
$out=[IO.Directory]::CreateDirectory($OutputDirectory).FullName
$cfg=[IO.Directory]::CreateTempSubdirectory('Agent2SSH-WUI-').FullName
$layout=[IO.Directory]::CreateDirectory("$cfg/layout").FullName
$listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$listener.Start()
try { $addr="127.0.0.1:$($listener.LocalEndpoint.Port)" } finally { $listener.Stop() }
function Start-WuiProcess([string]$File,[string]$Arguments='', [string]$ProfileRoot=$cfg, [string]$Endpoint=$addr){
    $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $pkg $File),$Arguments)
    $info.WorkingDirectory=$cfg
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    foreach($key in 'APPDATA','LOCALAPPDATA','AGENT2SSH_CONFIG_DIR') { $info.Environment[$key]=$ProfileRoot }
    $info.Environment['AGENT2SSH_LAYOUT_DIR']=$layout
    $info.Environment['AGENT2SSH_DAEMON_ADDR']=$Endpoint
    foreach($key in 'AGENT2SSH_DAEMON_TOKEN','AGENT2SSH_DAEMON_URL'){ $null=$info.Environment.Remove($key) }
    [Diagnostics.Process]::Start($info)
}
function Get-WuiElement($Root,[string]$Id){
    $condition=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty,$Id)
    $Root.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
}
function Wait-WuiElement([string]$Id,$Root=$main){
    for($i=0;$i -lt 50;$i++){
        if ($app.HasExited) { throw "WinUI exited $($app.ExitCode) while waiting for $Id" }
        $node=Get-WuiElement $Root $Id
        if($node -and $node.Current.IsEnabled){return $node}
        Start-Sleep -Milliseconds 120
    }
    throw "Missing $Id"
}
function Invoke-WuiButton([string]$Id,$Root=$main){
    (Wait-WuiElement $Id $Root).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 380
}
function Send-WuiKey($Root,[string]$Keys){
    Add-Type -AssemblyName System.Windows.Forms
    $hwnd=[IntPtr]$Root.Current.NativeWindowHandle
    if($Root.Current.ProcessId -ne $app.Id -or $app.HasExited){throw 'Lost fixture'}
    $null=[WuiCapture]::SetForegroundWindow($hwnd)
    Start-Sleep -Milliseconds 180
    if([WuiCapture]::GetForegroundWindow() -ne $hwnd){throw 'Not sending keys outside the fixture'}
    [System.Windows.Forms.SendKeys]::SendWait($Keys)
    Start-Sleep -Milliseconds 370
}
function Save-WuiFrame([string]$Name,$Root=$main){
    Start-Sleep -Milliseconds 500
    if($Root.Current.ProcessId -ne $app.Id){throw "Unexpected process for $Name"}
    $r=$Root.Current.BoundingRectangle
    $image=[Drawing.Bitmap]::new([int]$r.Width,[int]$r.Height,[Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g=[Drawing.Graphics]::FromImage($image)
    try {
        $dc=$g.GetHdc()
        try {$ok=[WuiCapture]::PrintWindow($Root.Current.NativeWindowHandle,$dc,2)} finally {$g.ReleaseHdc($dc)}
        if(!$ok){throw "PrintWindow failed for $Name"}
        $image.Save("$out/$Name.png",[Drawing.Imaging.ImageFormat]::Png)
        "CAPTURE $Name $($image.Width)x$($image.Height)"
    }finally{$g.Dispose();$image.Dispose()}
}
function Get-WuiChild([int]$Exclude=0) {
    $filter=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty,$app.Id)
    for($i=0;$i -lt 40;$i++){
        $windows=[Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,$filter)
        foreach($w in $windows){
            if($w.Current.NativeWindowHandle -ne $Exclude -and $w.Current.NativeWindowHandle -ne $main.Current.NativeWindowHandle -and !$w.Current.IsOffscreen -and
               $w.Current.BoundingRectangle.Width -gt 400 -and $w.Current.Name -notlike '设置*'){return $w}
        }
        Start-Sleep -Milliseconds 150
    }
    throw 'No child window'
}
function Test-WuiChild([string]$Name,[string[]]$Buttons){
    foreach($id in $Buttons){Invoke-WuiButton $id}
    $child=Get-WuiChild
    if($Name -eq '04-files'){
        # Only the synthetic listing is suitable for screenshots.
        foreach($side in 'Left','Right'){
            $path=Wait-WuiElement "IndependentFiles${side}Path" $child
            $path.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue("$cfg\examples")
            Invoke-WuiButton "IndependentFiles${side}Go" $child
            $null=Wait-WuiElement "IndependentFiles${side}Entry:readme.md" $child
        }
    }
    if($Name -eq 'service-Files'){
        $path=Wait-WuiElement RegisteredFilesLocalPath $child
        $path.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue("$cfg\examples")
        Invoke-WuiButton RegisteredFilesLocalGo $child
        $entries=Wait-WuiElement RegisteredFilesLocalEntries $child
        $names=$entries.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.Condition]::TrueCondition)
        if(!($names.Current.Name -match 'readme.md')){throw 'Registered browser did not show the sample listing'}
    }
    Save-WuiFrame $Name $child
    if($Name -eq '04-files' -and $Tools){
        $row=Wait-WuiElement 'IndependentFilesLeftEntry:readme.md' $child
        $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Invoke-WuiButton IndependentFilesLeftEdit $child
        $editor=Get-WuiChild $child.Current.NativeWindowHandle
        Save-WuiFrame '04-editor' $editor
        $editor.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
        Start-Sleep -Milliseconds 400
    }
    if($Name -eq '05-execution' -and $Tools){
        Invoke-WuiButton LocalEnvironmentsManage $child
        $editor=Get-WuiChild $child.Current.NativeWindowHandle
        Save-WuiFrame '05-local' $editor
        $editor.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
        Start-Sleep -Milliseconds 500
    }
    if($Geometry){Test-WuiChildLayout $Name $child}
    $child.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
    Start-Sleep -Milliseconds 500
}
$app=$null
$owned=$false
$peerOwned=$false
try {
    $null=New-Item -ItemType Directory -Path "$cfg\examples\deploy","$cfg\examples\logs","$cfg\examples\shared"
    foreach($file in 'readme.md','appsettings.json','agent.sh','hosts.yaml'){ 'sample' | Set-Content "$cfg\examples\$file" }
    $Theme | Set-Content "$layout/appearance-theme.preference"
    if($Geometry){'{"Version":1,"Standard":{"SidebarWidth":200}}' | Set-Content "$layout/layout.json"}
    $hosts=foreach($alias in 'build-linux','dev-gateway','app-staging','db-replica','storage'){
        @{name=$alias;host='127.0.0.1';port=2200+$alias.Length;user='developer';tags=@('lab','linux')}
    }
    if($Empty){$hosts=@()}
    if($ContextCheck){
        '{"Version":1,"Standard":{"SidebarWidth":200}}' | Set-Content "$layout/layout.json"
        @('[blocked]', 'patterns = ["echo denied-preview*"]') | Set-Content "$cfg/risk_rules.toml"
    }
    if($PreviewCheck){
        $PreviewPalette | Set-Content "$layout/terminal-palette.preference"
        @('WinUI preview readability 0123456789','正文示例 中文文件预览测试','Agent2SSH local shell readme.md') |
            Set-Content "$cfg\examples/readme.md" -Encoding utf8NoBOM
    }
    if($Geometry){
        $hosts+=@{name='prod-gateway-region-A-node-07';host='127.0.0.1';port=2229;user='developer'}
    }
    if($Geometry -or $ReviewOnly){
        if($ReviewState -ne 'Empty'){
            # Synthetic records only. Seed before starting the isolated daemon. Never respond.
            if([IO.Path]::GetFileName($cfg) -notlike 'Agent2SSH-WUI-*'){throw 'Not a temporary UI fixture'}
            $decision=if($ReviewState -eq 'Pending'){'pending'}else{'rejected'}
            $samples=if($ReviewState -eq 'Pending'){1..12}else{'east','west'}
            $samples | ForEach-Object {
                @{id=[Guid]::NewGuid().ToString();host="sample-$_";command="echo Review-$_ simulated approval only";risk_level='medium';
                  requested_at=[DateTime]::UtcNow.ToString('o');ttl_secs=1200;status=$decision}|ConvertTo-Json -Compress
            } | Set-Content -LiteralPath "$cfg/approvals.jsonl" -Encoding utf8NoBOM
        }
    }
    if($Tools){
        $peer=[IO.Directory]::CreateDirectory("$cfg/peer").FullName
        $listener.Start()
        try {$peerAddr="127.0.0.1:$($listener.LocalEndpoint.Port)"} finally {$listener.Stop()}
        $peerRunner=Start-WuiProcess 'tools/agent2ssh.exe' 'daemon start' $peer $peerAddr
        if(!$peerRunner.WaitForExit(18000) -or $peerRunner.ExitCode){throw 'peer daemon start failed'}
        $peerHealth=Invoke-RestMethod "http://$peerAddr/health" -NoProxy -TimeoutSec 6
        if (($peerHealth.config_dir -replace '^\\\\\?\\','') -ne $peer){throw 'Unexpected peer config'}
        $peerOwned=$true
        $fixtureValue=(Get-Content "$peer/daemon.token" -Raw).Trim()
        if($Geometry){
            @{schema_version=1;hosts=@($hosts)} | ConvertTo-Json -Depth 6 | Set-Content "$peer/hosts.json"
            $null=Invoke-RestMethod "http://$peerAddr/config/snapshots" -Method Post -NoProxy -TimeoutSec 10 -MaximumRedirection 0 -Headers @{Authorization="Bearer $fixtureValue"} -ContentType 'application/json' -Body '{"label":"wui-snapshot"}'
        }
        @('[[remotes]]','alias = "lab-node"', ('url = "http://' + $peerAddr + '"'), ('token = "' + $fixtureValue + '"')) |
            Set-Content "$cfg/remotes.toml"
    }
    @{schema_version=1;hosts=@($hosts)} | ConvertTo-Json -Depth 6 | Set-Content "$cfg/hosts.json"
    $runner=Start-WuiProcess 'tools/agent2ssh.exe' 'daemon start'
    if(!$runner.WaitForExit(18000) -or $runner.ExitCode){throw 'daemon start failed'}
    $health=Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 6
    if (($health.config_dir -replace '^\\\\\?\\','') -ne $cfg){throw 'Unexpected config'}
    $owned=$true
    if($Tools){
        $header=@{Authorization="Bearer $((Get-Content "$cfg/daemon.token" -Raw).Trim())"}
        $sample=@{name='WUI sample';params=@(@{name='item';required=$true});command="printf '%s' '{{item}}'"} | ConvertTo-Json -Depth 5
        $null=Invoke-RestMethod "http://$addr/snippets" -Method Post -NoProxy -Headers $header -ContentType 'application/json' -Body $sample
    }
    $app=Start-WuiProcess Agent2SSHNative.exe
    for($i=0;$i -lt 90;$i++){
        $app.Refresh()
        if($app.HasExited){throw "UI exited $($app.ExitCode)"}
        if($app.MainWindowHandle -ne [IntPtr]::Zero){break}
        Start-Sleep -Milliseconds 150
    }
    $main=[Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    $null=Wait-WuiElement WorkspaceWelcomeTitle
    Start-Sleep -Milliseconds 1300
    $dpi=[WuiCapture]::GetDpiForWindow($app.MainWindowHandle)
    "DPI $dpi"
    if(![WuiCapture]::SetWindowPos($app.MainWindowHandle,0,40,40,$Width*$dpi/96,$Height*$dpi/96,0)){throw 'Resize failed'}
    Start-Sleep -Milliseconds 450
    if(!$Empty){
        if(!(Get-WuiElement $main HostList)){Invoke-WuiButton HostsTab}
        $null=Wait-WuiElement HostList
    }
    Save-WuiFrame '01-workspace'
    if($ContextCheck){ Test-WuiHostContext $main; return }
    if($ReviewOnly){
        Invoke-WuiButton ApprovalsTab
        Test-WuiApprovalLayout $main
        Save-WuiFrame 'review-state'
        Invoke-WuiButton CloseReviewSidebar
        return
    }
    if($PreviewCheck){ Test-WuiLocalPreview $main; return }
    if($Geometry){
        Assert-WuiBounds $main OpenHost 28 90
        Test-WuiHostSelection $main
    }
    if($Extended){
        if($Empty){Invoke-WuiButton WorkspaceAddHost}else{Invoke-WuiButton HostCreate;Invoke-WuiButton HostCreateItem}
        $null=Wait-WuiElement HostAliasInput
        $expand=(Wait-WuiElement HostAdvancedOptions).GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
        $expand.Expand()
        Start-Sleep -Milliseconds 350
        if($expand.Current.ExpandCollapseState -ne 'Expanded'){throw 'Advanced host options did not expand'}
        $expand.Collapse()
        Save-WuiFrame '02-host'
        if($Keyboard){
            $alias=Wait-WuiElement HostAliasInput
            $alias.SetFocus()
            Send-WuiKey $main '{TAB}'
            if($alias.Current.HasKeyboardFocus){throw 'Tab did not move focus'}
            Send-WuiKey $main '{ESC}'
            if(Get-WuiElement $main HostAliasInput){throw 'Esc did not dismiss the clean dialog'}
            'PASS host editor Tab and Esc'
        }else{Invoke-WuiButton CloseButton}
        Invoke-WuiButton CredentialsTab
        Save-WuiFrame '03-vault'
        $bounds=$main.Current.BoundingRectangle
        $clear=Get-WuiElement $main PassphraseClear
        if(!$clear -or $clear.Current.IsOffscreen -or $clear.Current.BoundingRectangle.IsEmpty -or
            !$bounds.Contains($clear.Current.BoundingRectangle)){throw 'Clipped vault action'}
        if($Geometry){Assert-WuiBounds $main PassphraseClear 26 100}
        Invoke-WuiButton TerminalTab
        Test-WuiChild '04-files' @('IndependentFilesTab')
        Test-WuiChild '05-execution' @('TopMenuTools','MenuExecute')
    }
    if($Tools){
        Invoke-WuiButton TopMenuTerminal
        Invoke-WuiButton OpenOfflineDemo
        Test-WuiChild '07-playbooks' @('PlaybooksButton')
        Invoke-WuiButton CloseOfflineDemo
        Test-WuiChild '07-topology' @('HostTopology')
        Invoke-WuiButton ActivityTab
        Save-WuiFrame '08-activity'
        Invoke-WuiButton AuditTab
        Save-WuiFrame '09-audit'
        Invoke-WuiButton TerminalTab
        Invoke-WuiButton ApprovalsTab
        if($Geometry){Test-WuiApprovalLayout $main}
        Save-WuiFrame '10-review'
        Invoke-WuiButton CloseReviewSidebar
        Test-WuiChild '10-tunnels' @('TopMenuTools','MenuTunnels','TunnelCreateBatch')
        Invoke-WuiButton ServicesTab
        $null=Wait-WuiElement RegisteredHubConnections
        Save-WuiFrame '11-services'
        foreach($tool in 'Connections','Palette','Files','Activity','Credentials','Notifications','Keys','Tunnels','Management','Team','Sync','Settings','Monitor'){
            Test-WuiChild "service-$tool" @("RegisteredHub$tool")
        }
        Invoke-WuiButton TerminalTab
        Open-ReviewSettingsPage $main '命令片段' Page_snippets
        $settings=Get-ReviewSettingsWindow $main
        $list=Wait-WuiElement SnippetList $settings
        Start-Sleep -Milliseconds 550
        $rows=$list.FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition)
        if($rows.Count -ne 1){throw 'Snippet fixture was not shown'}
        $rows[0].GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Invoke-WuiButton SnippetRunSelected $settings
        $snippet=Get-WuiChild
        $null=Wait-WuiElement SnippetRunClose $snippet
        Save-WuiFrame '12-snippet' $snippet
        Invoke-WuiButton SnippetRunClose $snippet
        Open-ReviewSettingsPage $main '审批策略' 'review'
        $settings=Get-ReviewSettingsWindow $main
        Invoke-WuiButton SettingsApprovalPolicies $settings
        $policy=Get-WuiChild
        Save-WuiFrame '12-policies' $policy
        $policy.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
        Close-ReviewSettings $main
    }
    if($Keyboard){
        Send-WuiKey $main '^,'
        $search=Wait-ReviewSettingsControl $main SettingsSearch
        $settings=Get-ReviewSettingsWindow $main
        Send-WuiKey $settings '^f'
        if(!$search.Current.HasKeyboardFocus){throw 'Ctrl+F did not focus search'}
        $search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('主题')
        $null=Wait-ReviewSettingsControl $main SettingsSearchResult_Page_appearance
        Send-WuiKey $settings '{ENTER}'
        if((Wait-WuiElement SettingsTitle $settings).Current.Name -ne '外观'){throw 'Enter did not navigate'}
        Send-WuiKey $settings '{ESC}'
        if(Get-ReviewSettingsWindow $main){throw 'Esc did not dismiss settings'}
        'PASS Ctrl+comma, Ctrl+F, Enter and Esc'
    }
    Open-ReviewSettingsPage $main '主题' 'Page_appearance'
    $settings=Get-ReviewSettingsWindow $main
    $null=Wait-WuiElement SettingsAppearanceTheme $settings
    Save-WuiFrame '06-settings' $settings
    if($Geometry){
        Set-WuiSize $settings 760 520
        Test-WuiSearchClear $settings
    }
    if($SettingsPages){
        $titles=[ordered]@{
            lifecycle='窗口与后台'; appearance='外观'; terminal='终端'; notifications='通知'
            connection='连接'; security='安全'; review='审阅'; keys='SSH 密钥'; groups='主机分组'
            proxies='代理'; trust='SSH 信任'; snippets='命令片段'; integrations='Agent 集成'
            configSync='同步与配置'; recordings='录制'; netcatty='导入'; diagnostics='诊断'
            maintenance='维护'; about='关于与帮助'
        }
        foreach($entry in $titles.GetEnumerator()){
            $page=$entry.Key
            $select=Wait-WuiElement "SettingsNav_$page" $settings
            $select.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Start-Sleep -Milliseconds 280
            if((Wait-WuiElement SettingsTitle $settings).Current.Name -cne $titles[$page]){throw "Wrong destination $page"}
            if($Geometry){
                switch($page){
                    'snippets' {Assert-WuiBounds $settings SnippetStatus 12 300}
                    'recordings' {Assert-WuiBounds $settings RecordingStatus 12 300}
                    'about' {Test-WuiSettingsLayout $settings}
                    'diagnostics' {
                        Assert-WuiBounds $settings DiagnosticsClear 26 65
                        Assert-WuiBounds $settings DiagnosticsLog 56
                        (Wait-WuiElement DiagnosticExpandLog $settings).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
                        Start-Sleep -Milliseconds 400
                        Assert-WuiBounds $settings DiagnosticsLog 210
                        Save-WuiFrame 'geometry-full-log' $settings
                        (Wait-WuiElement DiagnosticExpandLog $settings).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
                        Start-Sleep -Milliseconds 400
                    }
                }
                if($page -in 'snippets','recordings','about','diagnostics'){Save-WuiFrame "geometry-$page" $settings}
            }
            "PASS settings $page"
        }
        Open-ReviewSettingsPage $main '主题' 'Page_appearance'
    }
    if($Matrix){
        foreach($pickerId in 'SettingsAppearanceTheme','SettingsTerminalPalette','SettingsWorkspaceLayout'){
            $options=if($pickerId -eq 'SettingsAppearanceTheme'){
                @('浅色','深色','午夜指挥舱','Dracula','Nord','Solarized 浅色','跟随系统')
            }elseif($pickerId -eq 'SettingsWorkspaceLayout'){
                @('紧凑','专注','标准')
            }else{
                @('浅色','深色','跟随应用','高对比','GitHub Dark','Tokyo Night','Dracula','Nord','Solarized Light','Amber','跟随系统')
            }
            $picker=Wait-WuiElement $pickerId $settings
            $expand=$picker.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
            $i=0
            foreach($name in $options){
                $expand.Expand()
                Start-Sleep -Milliseconds 260
                $condition=[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$name)
                $item=$picker.FindFirst([Windows.Automation.TreeScope]::Descendants,$condition)
                if(!$item){throw "Missing $name"}
                $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
                Start-Sleep -Milliseconds 240
                if($expand.Current.ExpandCollapseState -eq 'Expanded'){$expand.Collapse()}
                $selection=$picker.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
                if($selection.Count -ne 1 -or $selection[0].Current.Name -ne $name){throw "Selection failed for $name"}
                if($pickerId -eq 'SettingsWorkspaceLayout'){
                    Save-WuiFrame "$pickerId-$i"
                }else{Save-WuiFrame "$pickerId-$i" $settings}
                "PASS $pickerId $name"
                $i++
            }
        }
    }
    Close-ReviewSettings $main
    if($app.HasExited -or !$app.Responding){throw 'Unresponsive WinUI'}
    'PASS WinUI workspace and settings'
}finally{
    if($app -and !$app.HasExited){$null=$app.CloseMainWindow();if(!$app.WaitForExit(3500)){$app.Kill();$app.WaitForExit()}}
    if($peerOwned){
        $peerStop=Start-WuiProcess 'tools/agent2ssh.exe' 'daemon stop' $peer $peerAddr
        if(!$peerStop.WaitForExit(12000) -or $peerStop.ExitCode){throw 'peer shutdown failed'}
    }
    if($owned){
        $stop=Start-WuiProcess 'tools/agent2ssh.exe' 'daemon stop'
        if($stop.WaitForExit(12000) -and !$stop.ExitCode -and [IO.Path]::GetDirectoryName($cfg) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and [IO.Path]::GetFileName($cfg) -like 'Agent2SSH-WUI-*'){
            Remove-Item -LiteralPath $cfg -Recurse -Force
        }
    }
    $null=[WuiCapture]::SetThreadDpiAwarenessContext($oldDpi)
}
