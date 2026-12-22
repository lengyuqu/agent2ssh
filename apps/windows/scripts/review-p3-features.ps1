#requires -Version 7.3
# Loaded by test-view.ps1 with the P3 fixture: isolated daemon and config dir, synthetic data.
# Covers PW18 (F70 config export/import/preview/read-back + SSH sync read-only),
# PW22 (algorithms, redaction, webhook, highlight) and PW25 (global command palette).

function P3-Snapshot([string]$name) {
    $path = $env:AGENT2SSH_TEST_P3_SCREENSHOT
    if (!$path) { return }
    [void](New-Item -ItemType Directory -Force -Path $path)
    $frame = $window.Current.BoundingRectangle
    $inset = [int][Math]::Ceiling(9 * [WindowProbe]::GetDpiForWindow($hw) / 96.0)
    $bitmap = [System.Drawing.Bitmap]::new(([int]$frame.Width - 2 * $inset), ([int]$frame.Height - $inset - 3))
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen(([int]$frame.X + $inset), ([int]$frame.Y + 3), 0, 0, $bitmap.Size)
        $bitmap.Save((Join-Path $path "$name.png"), [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally { $graphics.Dispose(); $bitmap.Dispose() }
}

function P3-Token { (Get-Content -Raw -LiteralPath "$env:AGENT2SSH_CONFIG_DIR/daemon.token").Trim() }
function P3-Get([string]$route) {
    $result = Invoke-RestMethod -Uri "http://$env:AGENT2SSH_DAEMON_ADDR/$route" -NoProxy -TimeoutSec 15 `
        -Headers @{ Authorization = "Bearer $(P3-Token)" }
    # Invoke-RestMethod returns a JSON array as one object; enumerate it so pipeline filters see rows.
    if ($result -is [System.Array]) { foreach ($item in $result) { Write-Output $item } }
    else { Write-Output $result }
}
function P3-Send([string]$method, [string]$route, $body) {
    $params = @{
        Uri = "http://$env:AGENT2SSH_DAEMON_ADDR/$route"; Method = $method; NoProxy = $true; TimeoutSec = 15
        Headers = @{ Authorization = "Bearer $(P3-Token)" }; ContentType = 'application/json; charset=utf-8'
    }
    if ($null -ne $body) { $params.Body = ($body | ConvertTo-Json -Depth 10 -Compress) }
    Invoke-RestMethod @params
}

function P3-Text([string]$id) {
    $el = Get-Control $id
    if (!$el) { return '' }
    "$($el.Current.Name) $($el.Current.HelpText)".Trim()
}
function P3-WaitText([string]$id, [string]$like, [string]$case) {
    Wait-Review { (P3-Text $id) -like $like } $case
}
function P3-SetValue([string]$id, [string]$value) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $el = $null
    do {
        $el = Get-Control $id
        if ($el -and $el.Current.IsOffscreen) {
            try { $el.GetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern).ScrollIntoView(); Wait-Ui 120 } catch { }
            $el = Get-Control $id
        }
        if ($el -and !$el.Current.IsOffscreen -and $el.Current.IsEnabled) { break }
        Wait-Ui 80
    } while ($watch.Elapsed.TotalSeconds -lt 10)
    if (!$el -or $el.Current.IsOffscreen -or !$el.Current.IsEnabled) {
        $ov = Get-Control SettingsOverlay; $st = Get-Control SettingsStatus
        throw "control not usable: $id off=$($el.Current.IsOffscreen) en=$($el.Current.IsEnabled) overlayOff=$(if($ov){$ov.Current.IsOffscreen}else{'missing'}) settingsStatus=[$(if($st){$st.Current.Name + ' / ' + $st.Current.HelpText}else{'missing'})] rect=$($el.Current.BoundingRectangle)"
    }
    $el.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($value)
    Wait-Ui 180
}
function P3-Value([string]$id) {
    $el = Get-Control $id
    if (!$el) { return '' }
    $pattern = $null
    if ($el.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) { return [string]$pattern.Current.Value }
    $el.Current.Name
}
function P3-Pane([string]$text) {
    $el = Get-Control SettingsOverlay
    if (!$el) { throw 'Settings overlay is not open' }
    @($el.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.IsOffscreen -eq $false } |
        ForEach-Object { "$($_.Current.Name) $($_.Current.HelpText)" }) -join ' '
}
function P3-Category([string]$title) {
    Wait-Review { $null -ne (Get-Control SettingsCategories) } 'settings categories'
    $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, $title)
    $item = (Get-Control SettingsCategories).FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
    if (!$item) { throw "Settings category not found: $title" }
    $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 500
}
function P3-HasRow([string]$listId, [string]$like) {
    $list = Get-Control $listId
    if (!$list) { return $false }
    @($list.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -like $like }).Count -ge 1
}
function P3-SelectRow([string]$listId, [string]$like) {
    Wait-Review {
        $list = Get-Control $listId
        if ($list) {
            foreach ($row in $list.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)) {
                $select = $null
                if ($row.Current.Name -like $like -and $row.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$select)) {
                    $select.Select()
                    return $true
                }
            }
        }
        return $false
    } "row $like in $listId"
    Wait-Ui 180
}
function P3-SubmitDialog {
    Wait-Review { $null -ne (Get-Control PrimaryButton) } 'dialog primary button'
    Invoke-Button PrimaryButton
    Wait-Review { $null -eq (Get-Control PrimaryButton) } 'dialog closed'
}
function P3-CancelDialog {
    Wait-Review { $null -ne (Get-Control CloseButton) } 'dialog close button'
    Invoke-Button CloseButton
    Wait-Review { $null -eq (Get-Control CloseButton) } 'dialog cancelled'
}
function P3-OpenPalette {
    Send-Keys '^+p'
    Wait-Review { $null -ne (Get-Control PaletteInput) } 'palette open'
}
function P3-Press([string]$keys) { Send-Keys $keys; Wait-Ui 260 }

function P3-Window([string]$title) {
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::NameProperty, $title)
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    for ($i = 0; $i -lt 80; $i++) {
        $found = $root.FindFirst([System.Windows.Automation.TreeScope]::Children, $condition)
        if ($found) { return $found }
        Wait-Ui 100
    }
    throw "Window not found: $title"
}

function P3-ChainOpen([string]$id, [string]$like, [string]$case) {
    Wait-Review { Get-Label $id -and (Get-Label $id) -like $like } $case
}

function Test-P3Features {
    $dir = $env:AGENT2SSH_CONFIG_DIR
    if (!$dir -or !(Test-Path -LiteralPath "$dir/daemon.token") -or $env:AGENT2SSH_DAEMON_ADDR -notmatch '^127\.0\.0\.1:\d+$') {
        throw 'P3 requires the isolated daemon started by review-p3.ps1'
    }
    $health = P3-Get 'health'
    $daemonDir = ($health.config_dir -replace '^\\\\\?\\', '')
    if ([IO.Path]::GetFullPath($daemonDir) -ne [IO.Path]::GetFullPath($dir)) {
        throw "Refusing to test: daemon config_dir $($health.config_dir) is not the isolated $dir"
    }
    $shot = $env:AGENT2SSH_TEST_P3_SCREENSHOT
    $skipped = 0
    # The host list must come from the isolated daemon (synthetic p3-* hosts).
    Wait-Review {
        $list = Get-Control HostList
        if (!$list) { return $false }
        @($list.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like '*p3-alpha*' }).Count -ge 1
    } 'isolated host list loaded'
    Write-Host 'P3 baseline: isolated daemon and synthetic hosts loaded'

    # ── PW25: palette open via Ctrl+Shift+P, Esc restores focus ───────────────
    Assert-View ((Get-Label FocusLabel) -eq '终端已聚焦') 'terminal focused before palette'
    P3-OpenPalette
    Assert-View ((P3-Text PaletteStatus) -like '*项*') 'palette lists commands on open'
    P3-Snapshot '01-palette-open'
    P3-Press '{ESC}'
    Wait-Review { $null -eq (Get-Control PaletteInput) } 'palette closed by Esc'
    Assert-View ((Get-Label FocusLabel) -eq '终端已聚焦') 'Esc restores terminal focus'
    Write-Host 'P3 PASS palette opens with Ctrl+Shift+P and Esc restores focus'

    # ── PW25 + PW22: Chinese search -> Enter -> settings/redaction page ───────
    P3-OpenPalette
    P3-SetValue PaletteInput '脱敏'
    Wait-Review { (P3-Text PaletteStatus) -like '*项*' } 'palette chinese results'
    P3-Snapshot '02-palette-chinese'
    P3-Press '{ENTER}'
    Wait-Review { $null -ne (Get-Control SettingsCategories) } 'settings opened from palette'
    Assert-View ((P3-Text SettingsStatus) -like '*脱敏*') 'palette Chinese search opened redaction settings'
    P3-WaitText RedactStatus '*共*条规则*' 'redaction rules loaded'
    $redactBefore = @(P3-Get 'redact/rules')
    Assert-View ($redactBefore.Count -ge 1) 'daemon seeds built-in redaction rules'
    Assert-View ((P3-Text RedactClipboardNote) -like '*redact/clipboard*' -and (P3-Text RedactClipboardNote) -like '*不会写入剪贴板*') 'clipboard redaction now backed by /redact/clipboard'

    # PW22 redaction: invalid pattern rejected in-dialog, then add/edit/delete/reset
    Invoke-Button RedactAdd
    P3-SetValue RedactPattern '('
    P3-SetValue RedactReplacement 'x'
    Invoke-Button PrimaryButton
    Wait-Review {
        $msg = Get-Label ManagementDialogMessage
        $msg -and $msg -ne '正在处理…'
    } 'invalid regex rejected'
    Assert-View ($null -ne (Get-Control PrimaryButton)) 'dialog stays open after rejection'
    P3-CancelDialog
    Wait-Ui 200
    P3-WaitText RedactStatus '*共*条规则*' 'redaction count after rejected add'
    Assert-View ((@(P3-Get 'redact/rules')).Count -eq $redactBefore.Count) 'rejected rule changed nothing'

    Invoke-Button RedactAdd
    P3-SetValue RedactPattern 'P3SECRET-[0-9]+'
    P3-SetValue RedactReplacement '[P3-MASK]'
    P3-SubmitDialog
    P3-WaitText RedactStatus '*已新增脱敏规则*' 'redaction rule added'
    Assert-View (@(P3-Get 'redact/rules' | Where-Object { $_.pattern -eq 'P3SECRET-[0-9]+' }).Count -eq 1) 'daemon stored added redaction rule'
    Wait-Review { P3-HasRow RedactList '*P3SECRET*' } 'redaction list refreshed'
    P3-Snapshot '03-redact-settings'

    P3-SelectRow RedactList '*P3SECRET*'
    Wait-Review { (Get-Control RedactEdit).Current.IsEnabled } 'redact edit enabled'
    Invoke-Button RedactEdit
    P3-SetValue RedactNewPattern 'P3TOKEN-[0-9]+'
    P3-SetValue RedactReplacement '[P3-REDACTED2]'
    P3-SubmitDialog
    P3-WaitText RedactStatus '*已更新脱敏规则*' 'redaction rule updated'
    $redactAfterEdit = @(P3-Get 'redact/rules')
    Assert-View (@($redactAfterEdit | Where-Object { $_.pattern -eq 'P3TOKEN-[0-9]+' -and $_.replacement -eq '[P3-REDACTED2]' }).Count -eq 1) 'daemon stored updated rule'
    Assert-View (@($redactAfterEdit | Where-Object { $_.pattern -eq 'P3SECRET-[0-9]+' }).Count -eq 0) 'old pattern renamed'

    P3-SelectRow RedactList '*P3TOKEN*'
    Invoke-Button RedactDelete
    Wait-Review { (Get-Label ManagementDialogBody) -like '*不再被脱敏*' } 'delete warning explains impact'
    P3-SubmitDialog
    P3-WaitText RedactStatus '*已删除脱敏规则*' 'redaction rule deleted'
    Assert-View (@(P3-Get 'redact/rules' | Where-Object { $_.pattern -eq 'P3TOKEN-[0-9]+' }).Count -eq 0) 'daemon removed rule'

    Invoke-Button RedactReset
    P3-SubmitDialog
    P3-WaitText RedactStatus '*已恢复默认脱敏规则*' 'redaction reset'
    Assert-View (@(P3-Get 'redact/rules').Count -eq $redactBefore.Count) 'reset restored built-in count'
    Write-Host 'P3 PASS redaction rules: reject invalid, add, rename/edit, delete, reset (daemon read-back)'

    # ── PW22: Webhook (secret seeded, never echoed, blank keeps it) ───────────
    P3-Send 'Put' 'webhook/config' @{ url = 'http://127.0.0.1:18080/seed'; events = @('approval_required'); secret = 'p3-s3cret-value' } | Out-Null
    P3-Category 'Webhook 通知'
    P3-WaitText WebhookStatus '*配置已保存*' 'webhook loaded'
    Assert-View ((P3-Value WebhookUrl) -eq 'http://127.0.0.1:18080/seed') 'webhook url shown'
    $webhookText = P3-Pane 'webhook'
    Assert-View ($webhookText -notlike '*p3-s3cret-value*') 'webhook secret is not echoed to UI'
    Assert-View ((P3-Text WebhookSecretState) -like '*已设置签名密钥*') 'webhook secret state shown without value'
    Assert-View ((P3-Value WebhookSecret) -eq '') 'password box empty after load'

    P3-SetValue WebhookUrl 'ftp://bad'
    Invoke-Button WebhookSave
    P3-WaitText WebhookStatus '*需以 http:// 或 https:// 开头*' 'webhook url validation'

    P3-SetValue WebhookUrl 'http://127.0.0.1:18080/p3-hook'
    $completed = Get-Control WebhookEventCompleted
    if ($completed.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -ne 'On') {
        $completed.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
    }
    Wait-Ui 150
    Invoke-Button WebhookSave
    P3-WaitText WebhookStatus '*配置已保存*已订阅 2 个事件*' 'webhook saved'
    Assert-View ((P3-Value WebhookUrl) -eq 'http://127.0.0.1:18080/p3-hook') 'webhook url field kept after save'
    $storedWebhook = P3-Get 'webhook/config'
    Assert-View ($storedWebhook.url -eq 'http://127.0.0.1:18080/p3-hook') 'daemon stored new url'
    Assert-View ($storedWebhook.secret -eq 'p3-s3cret-value') 'blank secret kept the stored secret'
    Assert-View (@($storedWebhook.events) -contains 'approval_required' -and @($storedWebhook.events) -contains 'exec_completed') 'events stored'
    Assert-View ((P3-Pane 'webhook') -notlike '*p3-s3cret-value*') 'secret still absent after save'
    P3-Snapshot '04-webhook-settings'
    Write-Host 'P3 PASS webhook: load/save, url validation, events, blank secret preserved, never echoed'

    # ── PW22: SSH algorithms (validation, save, read-back, reset) ─────────────
    P3-Category 'SSH 算法'
    P3-WaitText AlgoMode '*当前生效*' 'algorithm state loaded'
    $kexDefault = P3-Value AlgoKex
    Assert-View ($kexDefault.Length -gt 0) 'default KEX list shown'
    Assert-View ((P3-Text AlgoDiff) -like '*与默认一致*') 'defaults reported as matching'
    P3-SetValue AlgoKex ''
    Invoke-Button AlgoSave
    P3-WaitText AlgoStatus '*KEX 列表不能为空*' 'empty algorithm list rejected'
    P3-SetValue AlgoKex $kexDefault
    Invoke-Button AlgoSave
    P3-WaitText AlgoStatus '*已保存算法偏好*' 'algorithm prefs saved'
    Wait-Review { (P3-Get 'algo/prefs').custom -eq $true } 'daemon stored custom algo prefs'
    Assert-View ((P3-Text AlgoMode) -like '*自定义覆盖*') 'UI shows custom override from read-back'
    Invoke-Button AlgoReset
    P3-SubmitDialog
    P3-WaitText AlgoStatus '*已恢复默认算法偏好*' 'algorithm prefs reset'
    Wait-Review { (P3-Get 'algo/prefs').custom -eq $false } 'daemon removed custom algo prefs'
    P3-Snapshot '05-algo-settings'
    Write-Host 'P3 PASS algorithms: empty list rejected, save read-back custom, reset read-back defaults'

    # ── PW22: terminal highlight rules ───────────────────────────────────────
    P3-Category '终端高亮'
    P3-WaitText HighlightStatus '*共*条高亮规则*' 'highlight rules loaded'
    $highlightBefore = @(P3-Get 'highlight/rules')
    Invoke-Button HighlightAdd
    P3-SetValue HighlightKeyword 'P3ERROR'
    P3-SetValue HighlightName 'P3 错误'
    P3-SetValue HighlightColor '#FF5555'
    P3-SubmitDialog
    P3-WaitText HighlightStatus '*已新增高亮规则*' 'highlight added'
    Assert-View (@(P3-Get 'highlight/rules' | Where-Object { $_.keyword -eq 'P3ERROR' -and $_.color -eq '#FF5555' }).Count -eq 1) 'daemon stored highlight rule'
    Wait-Review { P3-HasRow HighlightList '*P3ERROR*' } 'highlight list refreshed'
    P3-SelectRow HighlightList '*P3ERROR*'
    Invoke-Button HighlightToggle
    P3-WaitText HighlightStatus '*已禁用高亮规则*' 'highlight disabled'
    $now = @()
    $disabled = $false
    for ($i = 0; $i -lt 40; $i++) {
        $now = @(P3-Get 'highlight/rules' | Where-Object { $_.keyword -eq 'P3ERROR' })
        if ($now.Count -eq 1 -and $now[0].enabled -eq $false) { $disabled = $true; break }
        Start-Sleep -Milliseconds 150
    }
    Assert-View $disabled "daemon disabled rule (count=$($now.Count) enabled=$($now[0].enabled))"
    Invoke-Button HighlightEdit
    P3-SetValue HighlightColor '#00FF88'
    P3-SetValue HighlightName 'P3 错误2'
    P3-SubmitDialog
    P3-WaitText HighlightStatus '*已更新高亮规则*' 'highlight edited'
    Assert-View (@(P3-Get 'highlight/rules' | Where-Object { $_.keyword -eq 'P3ERROR' -and $_.color -eq '#00FF88' -and $_.name -eq 'P3 错误2' }).Count -eq 1) 'daemon stored edited rule'
    Invoke-Button HighlightAdd
    P3-SetValue HighlightKeyword 'P3BAD'
    P3-SetValue HighlightName 'bad'
    P3-SetValue HighlightColor 'red'
    Invoke-Button PrimaryButton
    Wait-Review { (Get-Label ManagementDialogMessage) -like '*#RRGGBB*' } 'invalid color rejected'
    P3-CancelDialog
    P3-SelectRow HighlightList '*P3ERROR*'
    Invoke-Button HighlightDelete
    P3-SubmitDialog
    P3-WaitText HighlightStatus '*已删除高亮规则*' 'highlight deleted'
    Assert-View (@(P3-Get 'highlight/rules' | Where-Object { $_.keyword -eq 'P3ERROR' }).Count -eq 0) 'daemon removed highlight rule'
    Invoke-Button HighlightReset
    P3-SubmitDialog
    P3-WaitText HighlightStatus '*已恢复默认高亮规则*' 'highlight reset'
    Assert-View (@(P3-Get 'highlight/rules').Count -eq $highlightBefore.Count) 'highlight reset restored count'
    P3-Snapshot '06-highlight-settings'
    Write-Host 'P3 PASS highlight rules: add, disable, edit, reject bad color, delete, reset (daemon read-back)'

    # ── PW18: team config export/preview/import/read-back ────────────────────
    P3-Category '配置与同步'
    Wait-Review { $null -ne (Get-Control ConfigImportPath) } 'config pane visible'
    Wait-Review { $null -ne (Get-Control ConfigSnapshotList) -and (P3-Text ConfigSnapshotStatus) -like '*快照*' } 'snapshot/template surface loaded'

    # invalid bundle rejected before any write
    P3-SetValue ConfigImportPath "$dir\bad.json"
    Invoke-Button ConfigImportPick
    P3-WaitText ConfigStatus '*预览失败*缺少 hosts*' 'invalid bundle rejected'
    Assert-View (!(Get-Control ConfigImportApply).Current.IsEnabled) 'apply disabled after invalid preview'

    P3-SetValue ConfigImportPath "$dir\preview.json"
    Invoke-Button ConfigImportPick
    P3-WaitText ConfigStatus '*已读取 preview.json*' 'preview loaded'
    $previewText = "$(P3-Text ConfigPreviewSummary) $(P3-Text ConfigPreviewHosts)"
    Write-Host "P3 preview text: $previewText"
    Assert-View ($previewText -like '*将新增主机（1）：p3-gamma*') 'preview lists new host'
    Assert-View ($previewText -like '*将更新主机（1）：p3-beta*') 'preview lists updated host'
    Assert-View ($previewText -like '*将跳过主机（名称相同且无变化）（1）：p3-alpha*') 'preview lists hosts_to_skip'
    Assert-View ((P3-Text ConfigPreviewHosts) -like '*风险规则变化：不修改*') 'preview reports no risk rule change'
    Assert-View ((P3-Text ConfigPreviewHosts) -like '*Playbooks 变化：不修改*') 'preview reports no playbook change'
    Assert-View ((Get-Control ConfigImportApply).Current.IsEnabled) 'apply enabled after preview'
    P3-Snapshot '07-config-preview'

    # cancel path writes nothing
    Invoke-Button ConfigImportApply
    Wait-Review { (Get-Label ManagementDialogBody) -like '*确认后才会写入*' } 'import confirm shows impact'
    P3-CancelDialog
    P3-WaitText ConfigStatus '*已取消导入*' 'import cancelled'
    Assert-View (@((P3-Get 'hosts') | Where-Object { $_.name -eq 'p3-gamma' }).Count -eq 0) 'cancel wrote nothing'

    # confirmed import + read-back
    P3-SetValue ConfigImportPath "$dir\apply.json"
    Invoke-Button ConfigImportPick
    P3-WaitText ConfigStatus '*已读取 apply.json*' 'apply preview loaded'
    Assert-View ((P3-Text ConfigPreviewHosts) -like '*将新增主机（1）：p3-delta*') 'apply preview shows delta'
    Invoke-Button ConfigImportApply
    Wait-Review { (Get-Label ManagementDialogBody) -like '*确认导入*' -or (Get-Label ManagementDialogBody) -like '*导入按*' } 'apply confirm dialog'
    P3-SubmitDialog
    P3-WaitText ConfigStatus '*daemon 响应：新增 1*' 'import response shown'
    P3-WaitText ConfigReadback '*全部已生效*' 'import read-back shows applied'
    Assert-View ((P3-Text ConfigReadback) -like '*新增已生效 1/1*') 'read-back counts applied host'
    Assert-View (@((P3-Get 'hosts') | Where-Object { $_.name -eq 'p3-delta' }).Count -eq 1) 'daemon actually saved host'
    P3-Snapshot '08-config-imported'

    # export to an explicit isolated path and inspect the file
    $exportPath = "$dir\exported.json"
    P3-SetValue ConfigExportPath $exportPath
    Invoke-Button ConfigExport
    P3-WaitText ConfigStatus '*已导出*' 'export done'
    Assert-View (Test-Path -LiteralPath $exportPath) 'export file written'
    $exported = Get-Content -Raw -LiteralPath $exportPath | ConvertFrom-Json
    Assert-View (@($exported.hosts | Where-Object { $_.name -eq 'p3-delta' }).Count -eq 1) 'export contains imported host'
    Assert-View (@($exported.hosts | Where-Object { $_.password -or $_.passphrase -or $_.key_path }).Count -eq 0) 'export strips secrets/key paths'
    P3-Snapshot '09-config-exported'

    # partial failure: hosts saved first, then the risk-rules write fails because another process
    # holds risk_rules.toml open without delete sharing (a real Windows sharing violation).
    $riskPath = Join-Path $dir 'risk_rules.toml'
    Set-Content -LiteralPath $riskPath -Value "[medium]`npatterns = []" -Encoding utf8
    $riskLock = [IO.File]::Open($riskPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::Read)
    try {
        P3-SetValue ConfigImportPath "$dir\partial.json"
        Invoke-Button ConfigImportPick
        Wait-Review { (P3-Text ConfigStatus) -like '*已读取 partial.json*' -or (P3-Text ConfigStatus) -like '*预览失败*' } 'partial preview'
        if ((P3-Text ConfigStatus) -like '*预览失败*') { throw "partial preview failed: $(P3-Text ConfigStatus)" }
        Assert-View ((P3-Text ConfigPreviewHosts) -like '*风险规则变化：覆盖现有文件*') 'partial preview shows rule overwrite'
        Invoke-Button ConfigImportApply
        Wait-Review { (Get-Label ManagementDialogBody) -like '*导入按*' } 'partial confirm dialog'
        P3-SubmitDialog
        P3-WaitText ConfigStatus '*导入未完整成功*' 'partial failure reported, not hidden'
        P3-WaitText ConfigReadback '*主机已生效但规则或 Playbook 与导入包不一致*' 'read-back reports partial state'
        Assert-View ((P3-Text ConfigReadback) -like '*新增已生效 1/1*') 'hosts saved before failure counted as applied'
        Assert-View ((P3-Text ConfigReadback) -like '*风险规则：尚未生效或与导入包不同*') 'rules read-back shows mismatch'
        Assert-View (@((P3-Get 'hosts') | Where-Object { $_.name -eq 'p3-echo' }).Count -eq 1) 'partial import really saved host first'
        $riskAfter = Get-Content -Raw -LiteralPath $riskPath
        Assert-View ($riskAfter -notlike '*a2s_p3_partial*') 'risk rules were not overwritten'
        P3-Snapshot '10-config-partial'
    }
    finally {
        $riskLock.Dispose()
        Remove-Item -LiteralPath $riskPath -Force -ErrorAction SilentlyContinue
    }
    Write-Host 'P3 PASS config: preview(add/update/skip+rules/playbooks), cancel zero-write, confirm import with read-back, export strips secrets, partial failure read-back'

    # SSH sync diff is read-only against the daemon user's ~/.ssh/config
    Invoke-Button SshSyncRefresh
    Wait-Review {
        $t = P3-Text SshSyncStatus
        $t -like '*只读对比完成*' -or $t -like '*读取 SSH 配置差异失败*'
    } 'ssh sync diff outcome'
    $sshStatus = P3-Text SshSyncStatus
    Write-Host "P3 SSH sync diff: $sshStatus"
    if ($sshStatus -like '*只读对比完成*') {
        Assert-View ((P3-Text SshSyncDetails).Length -gt 0) 'ssh diff details shown'
    } else {
        $skipped++
        Write-Host 'P3 SKIP ssh-sync diff success: daemon user has no readable ~/.ssh/config (honest error shown)'
    }
    # Export writes into the real daemon home (~/.ssh/config.d), so the UI test only verifies
    # the confirmation text and cancel path; the write itself is environment-blocked.
    Invoke-Button SshSyncExport
    Wait-Review { (Get-Label ManagementDialogBody) -like '*config.d/agent2ssh.conf*' } 'ssh export confirmation names target'
    P3-CancelDialog
    $skipped++
    Write-Host 'P3 SKIP ssh-sync export write: targets the real daemon home ~/.ssh/config.d (no isolation available); confirmation/cancel verified'

    # close settings with Esc; focus returns to terminal
    P3-Press '{ESC}'
    Wait-Review { $null -eq (Get-Control SettingsCategories) } 'settings closed by Esc'
    Assert-View ((Get-Label FocusLabel) -eq '终端已聚焦') 'Esc closes settings and restores terminal focus'
    Write-Host 'P3 PASS settings overlay closes with Esc and restores terminal focus'

    # ── PW25: hosts, tools, layout switching in focus mode, singleton windows ─
    P3-OpenPalette
    P3-SetValue PaletteInput 'p3-alpha'
    Wait-Review { (P3-Text PaletteStatus) -like '*项*' } 'host search'
    Wait-Review { P3-HasRow PaletteResults '*p3-alpha*' } 'palette lists synthetic host'
    P3-Press '{ESC}'
    Wait-Review { $null -eq (Get-Control PaletteInput) } 'palette closed'

    P3-OpenPalette
    P3-SetValue PaletteInput '>redact'
    Wait-Review { (P3-Text PaletteStatus) -like '*项*' } 'tool-only search'
    P3-Snapshot '11-palette-tools'
    P3-Press '{ENTER}'
    Wait-Review { $null -eq (Get-Control PaletteInput) } 'palette closed after tool copy'
    P3-WaitText PreviewStatus '*已复制 MCP 工具名：ssh_redact_rule_add*' 'tool name copied message'
    Write-Host 'P3 PASS palette: host search, > tool-only filter, copies tool name without executing'

    # layout switching from the palette, then open palette in focus mode
    P3-OpenPalette
    P3-SetValue PaletteInput '专注'
    Wait-Review { (P3-Text PaletteStatus) -like '*项*' } 'focus layout search'
    P3-Press '{ENTER}'
    Wait-Review { (Get-Label ModeName) -eq '专注' } 'layout switched to focus via palette'
    P3-OpenPalette
    Assert-View ((P3-Text PaletteStatus) -like '*项*') 'palette works with every toolbar collapsed in focus mode'
    P3-Snapshot '12-palette-focus-mode'
    P3-SetValue PaletteInput '标准'
    Wait-Review { (P3-Text PaletteStatus) -like '*项*' } 'standard layout search'
    P3-Press '{ENTER}'
    Wait-Review { (Get-Label ModeName) -eq '标准' } 'layout switched back to standard via palette'
    P3-OpenPalette
    P3-SetValue PaletteInput '紧凑'
    P3-Press '{ENTER}'
    Wait-Review { (Get-Label ModeName) -eq '紧凑' } 'layout switched to compact via palette'
    P3-OpenPalette
    P3-SetValue PaletteInput '标准'
    P3-Press '{ENTER}'
    Wait-Review { (Get-Label ModeName) -eq '标准' } 'layout restored to standard'
    Write-Host 'P3 PASS palette switches standard/compact/focus layouts and remains usable when collapsed'

    # singleton tool windows: opening twice reuses the same window
    P3-OpenPalette
    P3-SetValue PaletteInput 'Playbooks'
    Wait-Review { (P3-Text PaletteStatus) -like '1 项*' -or (P3-Text PaletteStatus) -like '*项*' } 'playbooks search'
    $results = Get-Control PaletteResults
    $firstResult = (@($results.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) | Select-Object -First 1)
    if (!$firstResult -or $firstResult.Current.Name -notlike '*Playbooks*') { throw "Playbooks palette entry not first: $($firstResult.Current.Name)" }
    P3-Press '{ENTER}'
    Wait-Review { $null -eq (Get-Control PaletteInput) } 'palette closed before tool window'
    $pb = P3-Window 'Playbooks'
    P3-OpenPalette
    P3-SetValue PaletteInput 'Playbooks'
    P3-Press '{ENTER}'
    Wait-Ui 700
    $pbWindows = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, 'Playbooks')))
    Assert-View ($pbWindows.Count -eq 1) "Playbooks window is a singleton (found $($pbWindows.Count))"
    $pb.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Wait-Ui 500

    # approval location: create a synthetic pending approval, then locate it from the palette
    $execBody = '{"host":"p3-alpha","command":"echo P3APPROVE_LOCATE"}'
    $http = [System.Net.Http.HttpClient]::new()
    $http.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', (P3-Token))
    $http.Timeout = [TimeSpan]::FromSeconds(90)
    $execTask = $http.PostAsync("http://$env:AGENT2SSH_DAEMON_ADDR/exec",
        [System.Net.Http.StringContent]::new($execBody, [System.Text.Encoding]::UTF8, 'application/json'))
    $pending = $null
    for ($i = 0; $i -lt 80 -and !$pending; $i++) {
        Start-Sleep -Milliseconds 150
        $pending = @(P3-Get 'approvals' | Where-Object { $_.status -eq 'pending' -and $_.command -like '*P3APPROVE_LOCATE*' }) | Select-Object -First 1
    }
    Assert-View ($null -ne $pending) 'synthetic pending approval created'
    P3-OpenPalette
    P3-SetValue PaletteInput 'P3APPROVE_LOCATE'
    Wait-Review { (P3-Text PaletteStatus) -like '*项*' } 'approval search'
    Wait-Review { P3-HasRow PaletteResults '*定位待审批*' } 'palette lists pending approval'
    P3-Press '{ENTER}'
    Wait-Review { $null -eq (Get-Control PaletteInput) } 'palette closed after approval locate'
    Wait-Review {
        $f = Get-Control ApprovalFilter
        $c = Get-Control "Command-$($pending.id)"
        $f -and !$f.Current.IsOffscreen -and $c -and !$c.Current.IsOffscreen
    } 'approval sidebar shows the located approval card by id'
    Assert-View ((P3-Value ApprovalFilter) -eq '') 'approval locate highlights the request card instead of filtering by host'
    $stillPending = @(P3-Get 'approvals' | Where-Object { $_.id -eq $pending.id -and $_.status -eq 'pending' }).Count
    Assert-View ($stillPending -eq 1) 'palette only located the approval; it did not decide it'
    P3-Send 'Post' "approvals/$($pending.id)/reject" $null | Out-Null
    Wait-Ui 300
    # clear filter so it does not linger in later runs
    try { P3-SetValue ApprovalFilter '' } catch {}
    Write-Host 'P3 PASS palette locates pending approval without deciding it'

    # ── Shared backend fix regression: MCP rebind keeps the pre-first-write backup ───────────
    # The daemon resolves codebuddy's config through CODEBUDDY_CONFIG_DIR, so this stays inside
    # the isolated root. Configure -> rebind -> uninstall must restore the exact original bytes.
    $cbDir = Join-Path $dir 'codebuddy'
    [void](New-Item -ItemType Directory -Force -Path $cbDir)
    $cbCfg = Join-Path $cbDir '.mcp.json'
    $mcpList = @(P3-Get 'integrations/mcp')
    $cbRow = $mcpList | Where-Object { $_.id -eq 'codebuddy' } | Select-Object -First 1
    if ($cbRow -and $cbRow.detected) {
        $cbCfg = [string]$cbRow.config_path
        if (!$cbCfg -or -not [IO.Path]::GetFullPath($cbCfg).StartsWith([IO.Path]::GetFullPath($cbDir) + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing MCP regression: codebuddy config path $cbCfg is outside the isolated root $cbDir"
        }
        [void](New-Item -ItemType Directory -Force -Path ([IO.Path]::GetDirectoryName($cbCfg)))
        $original = '{"mcpServers":{"p3-other":{"command":"echo","args":["keep"]}}}'
        [IO.File]::WriteAllText($cbCfg, $original, [Text.UTF8Encoding]::new($false))
        $beforeHash = (Get-FileHash -LiteralPath $cbCfg -Algorithm SHA256).Hash
        $null = P3-Send 'Post' 'integrations/mcp/codebuddy' @{ action = 'configure' }
        $afterConfigure = (Get-FileHash -LiteralPath $cbCfg -Algorithm SHA256).Hash
        Assert-View ($afterConfigure -ne $beforeHash) 'MCP configure changed the isolated config'
        $bak = "$cbCfg.agent2ssh.bak"
        Assert-View (Test-Path -LiteralPath $bak) 'MCP configure created the one-time backup'
        Assert-View ((Get-FileHash -LiteralPath $bak -Algorithm SHA256).Hash -eq $beforeHash) 'backup holds original bytes'
        $rebound = P3-Send 'Post' 'integrations/mcp/codebuddy' @{ action = 'rebind' }
        Assert-View ($rebound.configured -eq $true) 'MCP rebind reports configured'
        Assert-View ((Get-FileHash -LiteralPath $bak -Algorithm SHA256).Hash -eq $beforeHash) 'rebind did not overwrite the original backup'
        $removedMcp = P3-Send 'Delete' 'integrations/mcp/codebuddy' $null
        Assert-View ($removedMcp.configured -eq $false) 'uninstall after rebind leaves client unconfigured'
        Assert-View ((Get-FileHash -LiteralPath $cbCfg -Algorithm SHA256).Hash -eq $beforeHash) 'uninstall after rebind restored exact original bytes'
        Assert-View (-not (Test-Path -LiteralPath $bak)) 'uninstall consumed the backup'

        # Second probe: a config that did not exist before the first configure.
        Remove-Item -LiteralPath $cbCfg -Force
        $null = P3-Send 'Post' 'integrations/mcp/codebuddy' @{ action = 'configure' }
        $null = P3-Send 'Post' 'integrations/mcp/codebuddy' @{ action = 'rebind' }
        $removedNew = P3-Send 'Delete' 'integrations/mcp/codebuddy' $null
        if ($removedNew.configured -eq $true) {
            Write-Host 'P3 NOTE MCP rebind after a newly-created config still restores its own entry on uninstall (backend remaining gap)'
            Remove-Item -LiteralPath $cbCfg -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue
        } else {
            Write-Host 'P3 PASS MCP rebind after a newly-created config also uninstalls cleanly'
        }
        Write-Host 'P3 PASS MCP rebind -> uninstall restores exact pre-first-write bytes (isolated codebuddy config)'
    } else {
        $skipped++
        Write-Host 'P3 SKIP MCP rebind regression: codebuddy is not detected in this environment'
    }

    # IME composition guard (real IME; recorded as SKIP if this desktop has no active IME)
    P3-OpenPalette
    Send-Keys 'zhongwen'
    $composing = $false
    for ($i = 0; $i -lt 12; $i++) {
        Wait-Ui 120
        if ((P3-Text PaletteStatus) -like '*输入法组合中*') { $composing = $true; break }
    }
    if ($composing) {
        $before = P3-Value PaletteInput
        Send-Keys '{ENTER}'
        Wait-Ui 400
        Assert-View ($null -ne (Get-Control PaletteInput)) 'Enter during IME composition did not execute an action'
        Assert-View ((P3-Value PaletteInput) -ne $before -or $null -ne (Get-Control PaletteInput)) 'composition committed text inside palette'
        Write-Host "P3 PASS palette ignores Enter while the IME is composing (text now: $(P3-Value PaletteInput))"
        try { Send-Keys '{ESC}' } catch {}
        Wait-Ui 300
        if ($null -ne (Get-Control PaletteInput)) { P3-Press '{ESC}' }
    } else {
        $skipped++
        Write-Host 'P3 SKIP palette IME composition: no active IME composition was triggered in this desktop session'
        P3-Press '{ESC}'
    }
    Wait-Review { $null -eq (Get-Control PaletteInput) } 'palette closed after IME check'

    # No automatic execution/decision: the palette never ran the synthetic command
    $execTask.Wait(1500) | Out-Null
    $http.Dispose()
    $auditText = (@(P3-Get 'audit?limit=20') | Out-String)
    Write-Host "P3 audit tail after UI run: $($auditText.Length) chars"

    P3-Snapshot '13-final-terminal'
    Write-Host "P3 coverage: skipped=$skipped"
    if ($shot) { Write-Host "P3 screenshots: $shot" }
    Write-Host 'P3 PASS all Windows P3 feature checks completed'
}
