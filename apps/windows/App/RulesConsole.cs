using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW22 / F55, F56, F57, F22. SSH algorithm preferences, redaction rules, webhook settings
/// and terminal highlight rules. Each write renders the list or state the daemon returned, so
/// a rejected edit never looks saved. Clipboard redaction (PA14) is deliberately not faked.
/// </summary>
public sealed partial class MainWindow
{
    private AlgoPrefsState? algoState;
    private RedactRuleInfo[] redactRules = [];
    private WebhookConfig? webhookConfig;
    private string? webhookSecretKept;
    private WebhookStatusView? webhookStatus;
    private WebhookDeliveryRecord? webhookTestRecord;
    private string? webhookTestNotice;
    private string? webhookStatusNotice;
    private int webhookGeneration;
    private int webhookLoadSeq;
    private bool webhookStatusUnavailable;
    private bool webhookTestUnavailable;
    private bool webhookTestBusy;
    private bool webhookApplying;
    private HighlightRule[] highlightRules = [];
    private bool algoBusy, redactBusy, webhookBusy, highlightBusy;
    private bool algoUnavailable, redactUnavailable, webhookUnavailable, highlightUnavailable;
    private string? algoNotice, redactNotice, webhookNotice, highlightNotice;

    private void ResetRulesState()
    {
        algoState = null;
        redactRules = [];
        webhookConfig = null;
        webhookSecretKept = null;
        webhookStatus = null;
        webhookTestRecord = null;
        webhookTestNotice = null;
        webhookStatusNotice = null;
        webhookStatusUnavailable = false;
        webhookTestUnavailable = false;
        webhookGeneration++;
        webhookLoadSeq++;
        highlightRules = [];
        algoBusy = redactBusy = webhookBusy = highlightBusy = false;
        webhookTestBusy = false;
        webhookApplying = false;
        algoUnavailable = redactUnavailable = webhookUnavailable = highlightUnavailable = false;
        algoNotice = redactNotice = webhookNotice = highlightNotice = null;
    }

    private static bool RouteMissing(Exception error) =>
        error is System.Net.Http.HttpRequestException { StatusCode: System.Net.HttpStatusCode.NotFound };

    private static readonly string[] KnownWebhookEvents =
        ["approval_required", "exec_completed", "exec_blocked", "anomaly_detected", "diagnostic_error"];

    private void PaintRules()
    {
        if (AlgoStatus == null) return;
        bool connected = client != null;

        // ---- SSH algorithms ----
        bool algoReady = connected && !algoUnavailable;
        AlgoSave.IsEnabled = algoReady && algoState != null && !algoBusy;
        AlgoReset.IsEnabled = algoReady && algoState != null && !algoBusy;
        AlgoRefresh.IsEnabled = algoReady && !algoBusy;
        ShowText(AlgoMode, algoUnavailable ? "当前 daemon 未提供 /algo/prefs（404），算法偏好操作已禁用"
            : algoState == null
            ? (connected ? "尚未读取算法偏好" : "尚未连接本地 daemon")
            : $"当前生效：{(algoState.Custom ? "自定义覆盖（ssh_algos.json）" : "内置默认")}");
        ShowText(AlgoDiff, algoState == null ? "" : "字段状态：" + AlgoDiffText());
        ShowText(AlgoStatus, algoNotice ?? "");

        // ---- Redaction rules ----
        bool redactReady = connected && !redactUnavailable;
        if (RedactList.ItemsSource is not RedactRuleInfo[] currentRedact || !currentRedact.SequenceEqual(redactRules))
        {
            var selectedPattern = (RedactList.SelectedItem as RedactRuleInfo)?.Pattern;
            RedactList.ItemsSource = redactRules;
            if (selectedPattern != null)
                RedactList.SelectedItem = redactRules.FirstOrDefault(rule => rule.Pattern == selectedPattern);
        }
        var redactChoice = RedactList.SelectedItem as RedactRuleInfo;
        RedactAdd.IsEnabled = redactReady && !redactBusy;
        RedactEdit.IsEnabled = RedactDelete.IsEnabled = redactReady && !redactBusy && redactChoice != null;
        RedactReset.IsEnabled = RedactRefresh.IsEnabled = redactReady && !redactBusy;
        RedactEmptyWarning.Visibility = redactReady && !redactBusy && redactRules.Length == 0
            ? Visibility.Visible : Visibility.Collapsed;
        ShowText(RedactDetail, redactChoice == null ? "" :
            $"匹配（pattern）：{redactChoice.Pattern}\n替换：{(redactChoice.Replacement.Length == 0 ? "（空，删除匹配文本）" : redactChoice.Replacement)}\n来源：{redactChoice.Origin}");
        ShowText(RedactStatus, redactNotice ?? (redactUnavailable
            ? "当前 daemon 未提供 /redact/rules（404），脱敏规则操作已禁用"
            : connected ? $"共 {redactRules.Length} 条规则（内置 {redactRules.Count(rule => rule.IsBuiltin)}）" : "尚未连接本地 daemon"));
        ShowText(RedactClipboardNote, !connected
            ? "终端复制脱敏依赖 daemon 的 /redact/clipboard（PA14）；尚未连接本地 daemon。"
            : client?.Supports("redact.clipboard") == true
                ? "终端复制脱敏由 daemon 的 /redact/clipboard 处理，规则独立于上面的审计脱敏规则；脱敏失败时不会写入剪贴板，并会明确提示。"
                : "当前 daemon 未声明 redact.clipboard：终端复制将保持剪贴板不变并提示，不会静默复制原文。");

        // ---- Webhook ----
        bool webhookReady = connected && !webhookUnavailable;
        bool testCapable = webhookReady && client?.Supports("webhook.test") == true;
        bool statusCapable = webhookReady && client?.Supports("webhook.status") == true;
        bool webhookEditable = webhookReady && !webhookBusy && !webhookTestBusy;
        WebhookSave.IsEnabled = webhookEditable;
        WebhookRefresh.IsEnabled = webhookEditable;
        WebhookUrl.IsEnabled = WebhookSecret.IsEnabled = webhookEditable;
        WebhookTestButton.IsEnabled = testCapable && webhookConfig != null &&
            !string.IsNullOrEmpty(webhookConfig.Revision) && !webhookBusy && !webhookTestBusy;
        ShowText(WebhookSecretState, webhookUnavailable ? "当前 daemon 未提供 /webhook/config（404），Webhook 操作已禁用"
            : string.IsNullOrEmpty(webhookSecretKept)
            ? "尚未设置签名密钥（可选，用于 HMAC-SHA256 签名）。"
            : "已设置签名密钥；留空保留，输入新值则替换。密钥不会回显。");
        ShowText(WebhookStatus, webhookNotice ?? (webhookUnavailable
            ? "当前 daemon 未提供 /webhook/config（404），Webhook 操作已禁用"
            : connected ? "尚未读取 Webhook 配置" : "尚未连接本地 daemon"));
        bool dirty = webhookReady && webhookConfig != null && IsWebhookDraftDirty();
        ShowText(WebhookDraftHint, dirty
            ? "草稿已修改但尚未保存：测试只使用已保存的目标，请先点击「保存 Webhook 设置」，保存后再测试。"
            : "");
        string capability = "";
        if (!connected) capability = "";
        else if (webhookUnavailable) capability = "当前 daemon 未提供 /webhook/config（404）：Webhook 配置与测试均已禁用。";
        else
        {
            if (!testCapable) capability += "当前 daemon 未声明 webhook.test（旧版本）：无法发送测试投递；配置保存仍可用。";
            if (!statusCapable) capability += (capability.Length > 0 ? "\n" : "") +
                "当前 daemon 未声明 webhook.status（旧版本）：无法读取最近业务投递；配置保存" + (testCapable ? "与测试" : "") + "仍可用。";
            if (testCapable && webhookConfig != null && string.IsNullOrEmpty(webhookConfig.Revision))
                capability += (capability.Length > 0 ? "\n" : "") + "当前配置缺少修订标识，无法确认测试目标；请刷新后重试。";
        }
        ShowText(WebhookCapabilityNote, capability);
        if (!connected || webhookUnavailable)
        {
            var unavailableTest = new WebhookResultText("本次测试结果：当前 daemon 不可用（尚未连接或未提供 /webhook/config）。", "muted");
            var unavailableBusiness = new WebhookResultText("最近一次业务投递：当前 daemon 不可用（尚未连接或未提供 /webhook/config）。", "muted");
            ShowText(WebhookTestResult, unavailableTest.Text);
            ApplyTone(WebhookTestResult, unavailableTest.Tone);
            ShowText(WebhookBusinessResult, unavailableBusiness.Text);
            ApplyTone(WebhookBusinessResult, unavailableBusiness.Tone);
        }
        else
        {
            bool configured = webhookConfig != null && !string.IsNullOrWhiteSpace(webhookConfig.Url);
            string? testNotice = webhookTestBusy
                ? (webhookTestNotice ?? "投递中：正在等待测试结果…")
                : webhookTestNotice;
            if (!testCapable)
                testNotice = "当前 daemon 未声明 webhook.test（旧版本），无法发送测试投递。";
            var testText = WebhookModel.DescribeTest(webhookTestRecord, configured, testNotice);
            ShowText(WebhookTestResult, testText.Text);
            ApplyTone(WebhookTestResult, testText.Tone);
            var businessText = !statusCapable
                ? new WebhookResultText("最近一次业务投递：当前 daemon 未声明 webhook.status（旧版本），无法读取最近业务投递。", "muted")
                : WebhookModel.DescribeBusiness(webhookStatus, webhookConfig, webhookStatusNotice);
            ShowText(WebhookBusinessResult, businessText.Text);
            ApplyTone(WebhookBusinessResult, businessText.Tone);
        }

        // ---- Highlight rules ----
        bool highlightReady = connected && !highlightUnavailable;
        if (HighlightList.ItemsSource is not HighlightRule[] currentHighlight || !currentHighlight.SequenceEqual(highlightRules))
        {
            var selectedKeyword = (HighlightList.SelectedItem as HighlightRule)?.Keyword;
            HighlightList.ItemsSource = highlightRules;
            if (selectedKeyword != null)
                HighlightList.SelectedItem = highlightRules.FirstOrDefault(rule => rule.Keyword == selectedKeyword);
        }
        var highlightChoice = HighlightList.SelectedItem as HighlightRule;
        HighlightAdd.IsEnabled = highlightReady && !highlightBusy;
        HighlightEdit.IsEnabled = HighlightToggle.IsEnabled = HighlightDelete.IsEnabled =
            highlightReady && !highlightBusy && highlightChoice != null;
        HighlightReset.IsEnabled = HighlightRefresh.IsEnabled = highlightReady && !highlightBusy;
        ShowText(HighlightDetail, highlightChoice == null ? "" :
            $"关键字：{highlightChoice.Keyword}\n名称：{highlightChoice.Name}\n颜色：{highlightChoice.Color}\n状态：{highlightChoice.State} · {highlightChoice.Flags}");
        ShowText(HighlightStatus, highlightNotice ?? (highlightUnavailable
            ? "当前 daemon 未提供 /highlight/rules（404），高亮规则操作已禁用"
            : connected ? $"共 {highlightRules.Length} 条高亮规则（仅规则管理；Windows 原生终端不应用高亮渲染）" : "尚未连接本地 daemon"));
    }

    // ── SSH algorithm preferences (F55) ─────────────────────────────────────────

    private static string NormalizeAlgoList(string text) =>
        string.Join(",", text.Split(',').Select(part => part.Trim()).Where(part => part.Length > 0));

    private SshAlgoPrefs AlgoFromFields() => new(
        AlgoKex.Text.Trim(), AlgoHostkey.Text.Trim(), AlgoCipherCs.Text.Trim(), AlgoCipherSc.Text.Trim(),
        AlgoMacCs.Text.Trim(), AlgoMacSc.Text.Trim(), AlgoCompCs.Text.Trim(), AlgoCompSc.Text.Trim());

    private void FillAlgoFields(SshAlgoPrefs prefs)
    {
        AlgoKex.Text = prefs.Kex;
        AlgoHostkey.Text = prefs.Hostkey;
        AlgoCipherCs.Text = prefs.CipherCs;
        AlgoCipherSc.Text = prefs.CipherSc;
        AlgoMacCs.Text = prefs.MacCs;
        AlgoMacSc.Text = prefs.MacSc;
        AlgoCompCs.Text = prefs.CompCs;
        AlgoCompSc.Text = prefs.CompSc;
    }

    private string AlgoDiffText()
    {
        if (algoState == null) return "";
        var defaults = algoState.Defaults;
        var now = AlgoFromFields();
        var fields = new (string Label, string Now, string Default)[]
        {
            ("KEX", now.Kex, defaults.Kex), ("HostKey", now.Hostkey, defaults.Hostkey),
            ("Cipher 客户端→服务端", now.CipherCs, defaults.CipherCs),
            ("Cipher 服务端→客户端", now.CipherSc, defaults.CipherSc),
            ("MAC 客户端→服务端", now.MacCs, defaults.MacCs),
            ("MAC 服务端→客户端", now.MacSc, defaults.MacSc),
            ("压缩 客户端→服务端", now.CompCs, defaults.CompCs),
            ("压缩 服务端→客户端", now.CompSc, defaults.CompSc)
        };
        var diffs = fields.Where(field =>
            !string.Equals(NormalizeAlgoList(field.Now), NormalizeAlgoList(field.Default), StringComparison.Ordinal))
            .Select(field => field.Label).ToArray();
        return diffs.Length == 0 ? "与默认一致" : $"与默认不同（{diffs.Length}）：{string.Join("、", diffs)}";
    }

    private async Task LoadAlgo(DaemonClient source)
    {
        if (algoBusy) return;
        algoBusy = true;
        PaintRules();
        try
        {
            var state = await source.AlgoPrefs(CancellationToken.None);
            if (closed || client != source) return;
            algoUnavailable = false;
            algoState = state;
            FillAlgoFields(state.Prefs);
            algoNotice = state.Custom
                ? "已读取 daemon 中的自定义算法偏好。修改只影响新连接。"
                : "已读取 daemon 算法偏好（当前为内置默认）。";
        }
        catch (Exception error)
        {
            if (!closed && client == source)
            {
                if (RouteMissing(error))
                {
                    algoUnavailable = true;
                    algoState = null;
                    FillAlgoFields(new SshAlgoPrefs("", "", "", "", "", "", "", ""));
                    algoNotice = "当前 daemon 未提供 /algo/prefs（旧版本），算法偏好操作已禁用。";
                }
                else algoNotice = $"读取算法偏好失败 · {error.Message}";
            }
        }
        finally
        {
            algoBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void RefreshAlgoClick(object sender, RoutedEventArgs e)
    {
        if (client is { } source) await LoadAlgo(source);
    }

    internal async void SaveAlgoClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || algoBusy || algoState == null || algoUnavailable) return;
        SshAlgoPrefs prefs;
        try
        {
            string kex = ValidAlgoList(AlgoKex, "KEX");
            string hostkey = ValidAlgoList(AlgoHostkey, "HostKey");
            string cipherCs = ValidAlgoList(AlgoCipherCs, "Cipher 客户端→服务端");
            string cipherSc = ValidAlgoList(AlgoCipherSc, "Cipher 服务端→客户端");
            string macCs = ValidAlgoList(AlgoMacCs, "MAC 客户端→服务端");
            string macSc = ValidAlgoList(AlgoMacSc, "MAC 服务端→客户端");
            string compCs = ValidAlgoList(AlgoCompCs, "压缩 客户端→服务端");
            string compSc = ValidAlgoList(AlgoCompSc, "压缩 服务端→客户端");
            prefs = new SshAlgoPrefs(kex, hostkey, cipherCs, cipherSc, macCs, macSc, compCs, compSc);
        }
        catch (ArgumentException error)
        {
            algoNotice = error.Message;
            PaintRules();
            return;
        }
        string warning = SshAlgoModel.Warning(prefs);
        if (warning.Length > 0)
        {
            algoBusy = true;
            PaintRules();
            try
            {
                bool saved = await ConfirmManagement("保存含未知算法的 SSH 偏好？", "仍然保存",
                    warning + "\n\n确定要保存这份未校验的算法列表吗？保存后可能需要在「恢复默认…」中恢复才能新建连接。",
                    async () =>
                    {
                        var state = await source.SaveAlgoPrefs(prefs, CancellationToken.None);
                        algoState = state;
                        FillAlgoFields(state.Prefs);
                        algoNotice = $"已保存算法偏好（含未知算法），daemon 回读为{(state.Custom ? "自定义覆盖" : "内置默认")}；若新建连接失败请点「恢复默认…」。";
                    }, CancellationToken.None);
                if (!saved && !closed && algoNotice == null) algoNotice = "已取消保存，算法偏好未改变。";
            }
            finally
            {
                algoBusy = false;
                if (!closed) PaintRules();
            }
            return;
        }
        algoBusy = true;
        PaintRules();
        try
        {
            var state = await source.SaveAlgoPrefs(prefs, CancellationToken.None);
            if (closed || client != source) return;
            algoState = state;
            FillAlgoFields(state.Prefs);
            algoNotice = $"已保存算法偏好，daemon 回读为{(state.Custom ? "自定义覆盖" : "内置默认")}。仅影响之后新建的连接。";
        }
        catch (Exception error)
        {
            if (!closed) algoNotice = $"保存算法偏好失败 · {error.Message}";
        }
        finally
        {
            algoBusy = false;
            if (!closed) PaintRules();
        }
    }

    private static string ValidAlgoList(TextBox box, string label)
    {
        string text = box.Text.Trim();
        if (text.Length == 0) throw new ArgumentException($"{label} 列表不能为空");
        var parts = text.Split(',').Select(part => part.Trim()).ToArray();
        if (parts.Any(part => part.Length == 0)) throw new ArgumentException($"{label} 列表含空白项，请去掉多余逗号");
        var duplicate = parts.GroupBy(part => part, StringComparer.OrdinalIgnoreCase).FirstOrDefault(group => group.Count() > 1);
        if (duplicate != null) throw new ArgumentException($"{label} 列表重复：{duplicate.Key}");
        return string.Join(",", parts);
    }

    internal async void ResetAlgoClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || algoBusy || algoState == null) return;
        algoBusy = true;
        PaintRules();
        try
        {
            await ConfirmManagement("恢复默认 SSH 算法偏好？", "恢复默认",
                "将删除 daemon 中的自定义算法覆盖，之后新建连接使用内置安全默认。已有连接不受影响。",
                async () =>
                {
                    var state = await source.ResetAlgoPrefs(CancellationToken.None);
                    algoState = state;
                    FillAlgoFields(state.Prefs);
                    algoNotice = "已恢复默认算法偏好，daemon 回读为" + (state.Custom ? "自定义覆盖" : "内置默认") + "。";
                }, CancellationToken.None);
        }
        finally
        {
            algoBusy = false;
            if (!closed) PaintRules();
        }
    }

    // ── Redaction rules (F56) ─────────────────────────────────────────────────

    private async Task LoadRedact(DaemonClient source)
    {
        if (redactBusy) return;
        redactBusy = true;
        PaintRules();
        try
        {
            var rules = await source.RedactRules(CancellationToken.None);
            if (closed || client != source) return;
            redactUnavailable = false;
            redactRules = rules;
            redactNotice = null;
        }
        catch (Exception error)
        {
            if (!closed && client == source)
            {
                if (RouteMissing(error))
                {
                    redactUnavailable = true;
                    redactRules = [];
                    redactNotice = "当前 daemon 未提供 /redact/rules（旧版本），脱敏规则操作已禁用。";
                }
                else redactNotice = $"读取脱敏规则失败 · {error.Message}";
            }
        }
        finally
        {
            redactBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void RefreshRedactClick(object sender, RoutedEventArgs e)
    {
        if (client is { } source) await LoadRedact(source);
    }

    internal void RedactSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintRules();

    internal async void AddRedactClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || redactBusy) return;
        redactBusy = true;
        PaintRules();
        try
        {
            var pattern = Field("RedactPattern", "匹配正则（pattern，规则身份）");
            var replacement = Field("RedactReplacement", "替换文本（留空表示删除匹配内容）");
            await ConfirmManagement("新增脱敏规则", "保存",
                "pattern 是规则的唯一身份，不能与已有规则重复；替换文本按字面写入，不展开捕获组。",
                async () =>
                {
                    string key = Required(pattern);
                    var rules = await source.AddRedactRule(key, replacement.Text, CancellationToken.None);
                    redactRules = rules;
                    redactNotice = $"已新增脱敏规则 {key}，daemon 回读共 {rules.Length} 条。";
                }, CancellationToken.None, Form(pattern, replacement));
        }
        finally
        {
            redactBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void EditRedactClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || redactBusy || RedactList.SelectedItem is not RedactRuleInfo chosen) return;
        redactBusy = true;
        PaintRules();
        try
        {
            var pattern = Field("RedactPattern", "匹配正则（原 pattern）", chosen.Pattern);
            pattern.IsReadOnly = true;
            var replacement = Field("RedactReplacement", "替换文本（留空表示删除匹配内容）", chosen.Replacement);
            var newPattern = Field("RedactNewPattern", "新 pattern（留空保持不变）");
            await ConfirmManagement($"编辑脱敏规则", "保存",
                "保存会用新的替换文本重写这条规则；填写新 pattern 可同时改名（不能与其它规则重复）。",
                async () =>
                {
                    string? next = Optional(newPattern);
                    var rules = await source.UpdateRedactRule(chosen.Pattern, replacement.Text, next, CancellationToken.None);
                    redactRules = rules;
                    redactNotice = $"已更新脱敏规则 {chosen.Pattern}" + (next == null ? "" : $" → {next}") + "，daemon 已回读。";
                }, CancellationToken.None, Form(pattern, replacement, newPattern));
        }
        finally
        {
            redactBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void DeleteRedactClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || redactBusy || RedactList.SelectedItem is not RedactRuleInfo chosen) return;
        redactBusy = true;
        PaintRules();
        try
        {
            await ConfirmManagement($"删除脱敏规则「{chosen.Pattern}」？", "删除",
                "删除后该类敏感内容将不再被脱敏，daemon 写入审计、Webhook 通知、Playbook 结果与诊断导出时可能以原文出现。\n" +
                "可随后用「恢复默认…」找回内置规则，但自定义改动不会恢复。",
                async () =>
                {
                    var rules = await source.DeleteRedactRule(chosen.Pattern, CancellationToken.None);
                    redactRules = rules;
                    redactNotice = $"已删除脱敏规则 {chosen.Pattern}，daemon 回读共 {rules.Length} 条。";
                }, CancellationToken.None);
        }
        finally
        {
            redactBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void ResetRedactClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || redactBusy) return;
        redactBusy = true;
        PaintRules();
        try
        {
            await ConfirmManagement("恢复默认脱敏规则？", "恢复默认",
                "将丢弃所有自定义脱敏规则并恢复 daemon 内置集合（此操作同时补回之前删除的内置规则）。",
                async () =>
                {
                    var rules = await source.ResetRedactRules(CancellationToken.None);
                    redactRules = rules;
                    redactNotice = $"已恢复默认脱敏规则，daemon 回读共 {rules.Length} 条。";
                }, CancellationToken.None);
        }
        finally
        {
            redactBusy = false;
            if (!closed) PaintRules();
        }
    }

    // ── Webhook configuration (F57) + U5 test delivery / latest results ──────

    private bool IsWebhookDraftDirty() => webhookConfig != null && WebhookModel.IsDraftDirty(webhookConfig,
        WebhookUrl.Text, WebhookEventApproval.IsChecked == true, WebhookEventCompleted.IsChecked == true,
        WebhookEventBlocked.IsChecked == true, WebhookEventAnomaly.IsChecked == true,
        WebhookEventDiagnostic.IsChecked == true, WebhookSecret.Password);

    internal void WebhookDraftChanged(object sender, RoutedEventArgs e)
    {
        if (webhookApplying || webhookConfig == null) return;
        // A draft edit does not change the saved configuration; only refresh the hint and button state.
        if (!closed) PaintRules();
    }

    private static void ApplyTone(TextBlock block, string tone)
    {
        var color = tone switch
        {
            "success" => Windows.UI.Color.FromArgb(255, 126, 226, 168),
            "error" => Windows.UI.Color.FromArgb(255, 255, 163, 148),
            "unknown" => Windows.UI.Color.FromArgb(255, 255, 209, 102),
            "muted" => Windows.UI.Color.FromArgb(255, 138, 153, 176),
            _ => Windows.UI.Color.FromArgb(255, 185, 199, 217)
        };
        block.Foreground = new Microsoft.UI.Xaml.Media.SolidColorBrush(color);
    }

    private async Task LoadWebhook(DaemonClient source)
    {
        if (webhookBusy) return;
        webhookBusy = true;
        int loadSeq = ++webhookLoadSeq;
        int generation = webhookGeneration;
        PaintRules();
        try
        {
            var config = await source.Webhook(CancellationToken.None);
            if (closed || client != source || loadSeq != webhookLoadSeq || generation != webhookGeneration) return;
            webhookUnavailable = false;
            webhookConfig = config;
            webhookSecretKept = config.Secret;
            webhookApplying = true;
            try
            {
                WebhookUrl.Text = config.Url ?? "";
                WebhookSecret.Password = "";
                WebhookEventApproval.IsChecked = config.Events.Contains("approval_required");
                WebhookEventCompleted.IsChecked = config.Events.Contains("exec_completed");
                WebhookEventBlocked.IsChecked = config.Events.Contains("exec_blocked");
                WebhookEventAnomaly.IsChecked = config.Events.Contains("anomaly_detected");
                WebhookEventDiagnostic.IsChecked = config.Events.Contains("diagnostic_error");
            }
            finally { webhookApplying = false; }
            var unknown = config.Events.Where(evt => !WebhookModel.KnownEvents.Contains(evt)).ToArray();
            ShowText(WebhookUnknownEvents, unknown.Length == 0 ? "" : "将保留的其它事件：" + string.Join("、", unknown));
            webhookNotice = WebhookModel.DescribeConfigSaved(config);
            webhookTestNotice = null;
            webhookTestRecord = null;
            webhookStatus = null;
            webhookStatusNotice = null;
            webhookStatusUnavailable = !source.Supports("webhook.status");
            webhookTestUnavailable = !source.Supports("webhook.test");
            if (source.Supports("webhook.status"))
            {
                try
                {
                    var status = await source.WebhookStatus(CancellationToken.None);
                    if (closed || client != source || loadSeq != webhookLoadSeq || generation != webhookGeneration) return;
                    if (status.Revision == config.Revision)
                    {
                        webhookStatus = status;
                        webhookTestRecord = status.LastTest;
                    }
                    else
                    {
                        webhookStatusNotice = "daemon 返回的状态修订与当前配置不一致，已忽略旧记录；请刷新后再核对。";
                    }
                }
                catch (Exception statusError)
                {
                    if (!closed && client == source && loadSeq == webhookLoadSeq)
                    {
                        if (RouteMissing(statusError)) webhookStatusUnavailable = true;
                        else webhookStatusNotice = $"读取最近投递状态失败 · {statusError.Message}";
                    }
                }
            }
        }
        catch (Exception error)
        {
            if (!closed && client == source && loadSeq == webhookLoadSeq)
            {
                if (RouteMissing(error))
                {
                    webhookUnavailable = true;
                    webhookConfig = null;
                    webhookSecretKept = null;
                    webhookStatus = null;
                    webhookTestRecord = null;
                    webhookNotice = "当前 daemon 未提供 /webhook/config（旧版本），Webhook 操作已禁用。";
                }
                else webhookNotice = $"读取 Webhook 配置失败 · {error.Message}";
            }
        }
        finally
        {
            webhookBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void RefreshWebhookClick(object sender, RoutedEventArgs e)
    {
        if (client is { } source) await LoadWebhook(source);
    }

    internal async void SaveWebhookClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || webhookBusy || webhookTestBusy) return;
        string url = WebhookUrl.Text.Trim();
        if (url.Length > 0 && !(url.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
            url.StartsWith("https://", StringComparison.OrdinalIgnoreCase)))
        {
            webhookNotice = "Webhook URL 需以 http:// 或 https:// 开头，或留空停用。";
            PaintRules();
            return;
        }
        var events = WebhookModel.BuildEvents(
            WebhookEventApproval.IsChecked == true, WebhookEventCompleted.IsChecked == true,
            WebhookEventBlocked.IsChecked == true, WebhookEventAnomaly.IsChecked == true,
            WebhookEventDiagnostic.IsChecked == true, webhookConfig?.Events);
        string typedSecret = WebhookSecret.Password;
        string? secret = typedSecret.Length > 0 ? typedSecret : webhookSecretKept;
        webhookBusy = true;
        PaintRules();
        try
        {
            var saved = await source.SaveWebhook(new WebhookConfigUpdate(url.Length == 0 ? null : url, events, secret),
                CancellationToken.None);
            if (closed || client != source) return;
            // A saved configuration is a new revision: old test/business results no longer apply.
            webhookGeneration++;
            webhookConfig = saved;
            webhookSecretKept = saved.Secret;
            webhookStatus = null;
            webhookTestRecord = null;
            webhookTestNotice = null;
            webhookStatusNotice = null;
            webhookApplying = true;
            try { WebhookSecret.Password = ""; }
            finally { webhookApplying = false; }
            webhookNotice = WebhookModel.DescribeConfigSaved(saved);
        }
        catch (Exception error)
        {
            if (!closed) webhookNotice = $"保存 Webhook 失败 · {error.Message}";
        }
        finally
        {
            webhookBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void TestWebhookClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || webhookBusy || webhookTestBusy || webhookUnavailable) return;
        if (!source.Supports("webhook.test"))
        {
            webhookTestNotice = "当前 daemon 未声明 webhook.test（旧版本），无法发送测试投递。";
            PaintRules();
            return;
        }
        if (webhookConfig is not { } snapshot)
        {
            webhookTestNotice = "尚未读取保存的 Webhook 配置，无法发送测试；请刷新后重试。";
            PaintRules();
            return;
        }
        if (IsWebhookDraftDirty())
        {
            webhookTestNotice = string.IsNullOrWhiteSpace(snapshot.Url)
                ? "草稿已修改但尚未保存：当前尚未保存 Webhook URL。请先点击「保存 Webhook 设置」，保存后再测试。"
                : $"草稿已修改但尚未保存：测试只使用已保存的目标（{WebhookModel.RedactedTarget(snapshot.Url)}）。" +
                  "请先点击「保存 Webhook 设置」，保存后再测试。";
            PaintRules();
            return;
        }
        if (string.IsNullOrWhiteSpace(snapshot.Url))
        {
            webhookTestNotice = "未配置保存的 Webhook URL，无法发送测试；请填写 URL 并保存后再测试。";
            PaintRules();
            return;
        }
        if (string.IsNullOrWhiteSpace(snapshot.Revision))
        {
            webhookTestNotice = "当前配置缺少修订标识，无法确认测试目标；请刷新后重试。";
            PaintRules();
            return;
        }
        string revision = snapshot.Revision!;
        int generation = webhookGeneration;
        webhookTestBusy = true;
        webhookTestNotice = "等待确认（尚未发送）…";
        PaintRules();
        bool conflict = false;
        bool unknownOutcome = false;
        bool stoppedOrInstanceChanged = false;
        try
        {
            bool accepted = await ConfirmManagement("发送 Webhook 测试投递？", "发送测试",
                WebhookModel.TestConfirmation(snapshot),
                async () =>
                {
                    if (closed || client != source || webhookGeneration != generation) return;
                    webhookTestNotice = "投递中：已确认发送一次测试请求，等待 daemon 与接收端结果…";
                    PaintRules();
                    try
                    {
                        var response = await source.TestWebhook(revision, CancellationToken.None);
                        if (closed || client != source || webhookGeneration != generation) return;
                        if (webhookConfig?.Revision == response.Revision)
                        {
                            webhookTestRecord = response.Delivery;
                            webhookTestNotice = null;
                            if (webhookStatus != null && webhookStatus.Revision == response.Revision)
                                webhookStatus = webhookStatus with { LastTest = response.Delivery };
                        }
                        else
                        {
                            // A late reply for an older configuration revision never overwrites current state.
                            webhookTestNotice = "测试完成时配置已变更：旧结果已忽略，不会覆盖当前配置状态；请核对最新配置后重新确认测试。";
                        }
                    }
                    catch (WebhookTestException error) when (error.ConfigChanged)
                    {
                        conflict = true;
                        webhookTestNotice = WebhookModel.DescribeTestFailure(error);
                    }
                    catch (WebhookTestException error)
                    {
                        if (error.UnknownOutcome) unknownOutcome = true;
                        if (!closed && client == source && webhookGeneration == generation)
                            webhookTestNotice = WebhookModel.DescribeTestFailure(error);
                    }
                    catch (OperationCanceledException)
                    {
                        stoppedOrInstanceChanged = true;
                        if (!closed && client == source && webhookGeneration == generation)
                            webhookTestNotice = "已停止等待测试结果：请求可能已发送并生效，结果未知；不会自动重试。";
                        throw;
                    }
                }, CancellationToken.None, target: WebhookModel.RedactedTarget(snapshot.Url));
            if (closed || client != source) return;
            if (!accepted && !conflict && !unknownOutcome && !stoppedOrInstanceChanged && webhookGeneration == generation)
                webhookTestNotice = "已取消测试，未发送任何请求。";
            if (conflict && webhookGeneration == generation)
            {
                // Another client changed the saved configuration: the daemon refused the stale
                // confirmation without sending. Re-read it and let the operator confirm again.
                await LoadWebhook(source);
                if (!closed && client == source && webhookGeneration == generation)
                    webhookTestNotice = "配置已被他端更改，本次测试未发送；已重新读取最新配置，请核对后重新确认。";
            }
            else if (unknownOutcome && webhookGeneration == generation && source.Supports("webhook.status"))
            {
                // Read-only status check: if the daemon recorded a result for this revision show it;
                // otherwise the unknown notice stays and nothing is retried.
                try
                {
                    var status = await source.WebhookStatus(CancellationToken.None);
                    if (!closed && client == source && webhookGeneration == generation && status.Revision == revision)
                    {
                        webhookStatus = status;
                        if (status.LastTest is { } recorded)
                        {
                            webhookTestRecord = recorded;
                            webhookTestNotice = null;
                        }
                    }
                }
                catch (Exception) { }
            }
        }
        finally
        {
            webhookTestBusy = false;
            if (!closed) PaintRules();
        }
    }

    // ── Terminal highlight rules (F22) ────────────────────────────────────────

    private async Task LoadHighlight(DaemonClient source)
    {
        if (highlightBusy) return;
        highlightBusy = true;
        PaintRules();
        try
        {
            var rules = await source.HighlightRules(CancellationToken.None);
            if (closed || client != source) return;
            highlightUnavailable = false;
            highlightRules = rules;
            highlightNotice = null;
        }
        catch (Exception error)
        {
            if (!closed && client == source)
            {
                if (RouteMissing(error))
                {
                    highlightUnavailable = true;
                    highlightRules = [];
                    highlightNotice = "当前 daemon 未提供 /highlight/rules（旧版本），高亮规则操作已禁用。";
                }
                else highlightNotice = $"读取高亮规则失败 · {error.Message}";
            }
        }
        finally
        {
            highlightBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void RefreshHighlightClick(object sender, RoutedEventArgs e)
    {
        if (client is { } source) await LoadHighlight(source);
    }

    internal void HighlightSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintRules();

    private static readonly Regex ColorPattern = new("^#[0-9A-Fa-f]{6}$", RegexOptions.Compiled);

    private static string ValidHighlightColor(TextBox box) =>
        ColorPattern.IsMatch(box.Text.Trim()) ? box.Text.Trim().ToUpperInvariant()
        : throw new ArgumentException("颜色须为 #RRGGBB 格式，例如 #FFD166");

    internal async void AddHighlightClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || highlightBusy) return;
        highlightBusy = true;
        PaintRules();
        try
        {
            var keyword = Field("HighlightKeyword", "关键字（正则表达式，规则身份）");
            var name = Field("HighlightName", "名称");
            var color = Field("HighlightColor", "颜色（#RRGGBB）", "#FFD166");
            var caseSensitive = new CheckBox { Content = "区分大小写" };
            AutomationProperties.SetAutomationId(caseSensitive, "HighlightCaseSensitive");
            var enabled = new CheckBox { Content = "启用", IsChecked = true };
            AutomationProperties.SetAutomationId(enabled, "HighlightEnabled");
            await ConfirmManagement("新增终端高亮规则", "保存",
                "规则按正则表达式保存；要匹配纯文本请自行转义特殊字符。关键字是唯一身份。",
                async () =>
                {
                    string key = Required(keyword);
                    string label = Required(name);
                    if (label.Length > 100) throw new ArgumentException("名称最多 100 个字符");
                    string hex = ValidHighlightColor(color);
                    var rules = await source.AddHighlightRule(
                        new HighlightRule(key, label, hex, enabled.IsChecked == true, true, caseSensitive.IsChecked == true),
                        CancellationToken.None);
                    highlightRules = rules;
                    highlightNotice = $"已新增高亮规则 {label}（{key}），daemon 回读共 {rules.Length} 条。";
                }, CancellationToken.None, Form(keyword, name, color, caseSensitive, enabled));
        }
        finally
        {
            highlightBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void EditHighlightClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || highlightBusy || HighlightList.SelectedItem is not HighlightRule chosen) return;
        highlightBusy = true;
        PaintRules();
        try
        {
            var keyword = Field("HighlightKeyword", "关键字（正则表达式，规则身份）", chosen.Keyword);
            var name = Field("HighlightName", "名称", chosen.Name);
            var color = Field("HighlightColor", "颜色（#RRGGBB）", chosen.Color);
            var caseSensitive = new CheckBox { Content = "区分大小写", IsChecked = chosen.IsCaseSensitive };
            AutomationProperties.SetAutomationId(caseSensitive, "HighlightCaseSensitive");
            var enabled = new CheckBox { Content = "启用", IsChecked = chosen.Enabled };
            AutomationProperties.SetAutomationId(enabled, "HighlightEnabled");
            await ConfirmManagement("编辑终端高亮规则", "保存",
                "整条规则会被替换；修改关键字相当于用新关键字替换原规则。",
                async () =>
                {
                    string key = Required(keyword);
                    string label = Required(name);
                    if (label.Length > 100) throw new ArgumentException("名称最多 100 个字符");
                    string hex = ValidHighlightColor(color);
                    var rules = await source.UpdateHighlightRule(chosen.Keyword,
                        new HighlightRule(key, label, hex, enabled.IsChecked == true, true, caseSensitive.IsChecked == true),
                        CancellationToken.None);
                    highlightRules = rules;
                    highlightNotice = $"已更新高亮规则 {chosen.Keyword}" + (key == chosen.Keyword ? "" : $" → {key}") + "，daemon 已回读。";
                }, CancellationToken.None, Form(keyword, name, color, caseSensitive, enabled));
        }
        finally
        {
            highlightBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void ToggleHighlightClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || highlightBusy || HighlightList.SelectedItem is not HighlightRule chosen) return;
        highlightBusy = true;
        PaintRules();
        try
        {
            var rules = await source.UpdateHighlightRule(chosen.Keyword, chosen with { Enabled = !chosen.Enabled }, CancellationToken.None);
            if (closed || client != source) return;
            highlightRules = rules;
            var updated = rules.FirstOrDefault(rule => rule.Keyword == chosen.Keyword);
            highlightNotice = updated == null ? $"规则 {chosen.Keyword} 已不在 daemon 列表中"
                : $"已{(updated.Enabled ? "启用" : "禁用")}高亮规则 {updated.Name}（{updated.Keyword}）。";
        }
        catch (Exception error)
        {
            if (!closed) highlightNotice = $"切换规则状态失败 · {error.Message}";
        }
        finally
        {
            highlightBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void DeleteHighlightClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || highlightBusy || HighlightList.SelectedItem is not HighlightRule chosen) return;
        highlightBusy = true;
        PaintRules();
        try
        {
            await ConfirmManagement($"删除高亮规则「{chosen.Name}」？", "删除",
                $"关键字 {chosen.Keyword} 将从 daemon 的高亮规则中移除；可用「恢复默认…」找回内置规则。",
                async () =>
                {
                    var rules = await source.DeleteHighlightRule(chosen.Keyword, CancellationToken.None);
                    highlightRules = rules;
                    highlightNotice = $"已删除高亮规则 {chosen.Keyword}，daemon 回读共 {rules.Length} 条。";
                }, CancellationToken.None);
        }
        finally
        {
            highlightBusy = false;
            if (!closed) PaintRules();
        }
    }

    internal async void ResetHighlightClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || highlightBusy) return;
        highlightBusy = true;
        PaintRules();
        try
        {
            await ConfirmManagement("恢复默认终端高亮规则？", "恢复默认",
                "将丢弃所有自定义高亮规则并恢复 daemon 内置集合。",
                async () =>
                {
                    var rules = await source.ResetHighlightRules(CancellationToken.None);
                    highlightRules = rules;
                    highlightNotice = $"已恢复默认高亮规则，daemon 回读共 {rules.Length} 条。";
                }, CancellationToken.None);
        }
        finally
        {
            highlightBusy = false;
            if (!closed) PaintRules();
        }
    }
}
