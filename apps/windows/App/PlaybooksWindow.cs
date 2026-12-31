using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

/// <summary>
/// PW14 / F37, F38. One singleton window for managing playbooks: a list on the left, the editor
/// on the right, parameter input and a run bar at the bottom.
///
/// Preview and run send the same complete `expected_playbook` (the raw definition loaded for the
/// selected playbook) and the same params/host/force selection. Both `playbooks.dry_run_expected`
/// and `playbooks.run_expected` must be advertised; otherwise preview is disabled and nothing can
/// be run from an unverified preview. Any edit, selection change, save, delete or 409 invalidates
/// the preview binding, and a stale preview reply is discarded instead of arming Run.
/// </summary>
public sealed partial class PlaybooksWindow : Window
{
    private static PlaybooksWindow? open;

    private sealed record PreviewBinding(string Name, string RawJson, string Host, string ParamsKey, bool Force);

    private readonly DaemonClient client;
    private readonly string[] hosts;
    private PlaybookDocument[] documents = [];
    private PlaybookDocument? editing;
    private System.Text.Json.Nodes.JsonObject? draftDefinition;
    private string yamlBaseline = "";
    private bool yamlMode;
    private PreviewBinding? preview;
    private int generation;
    private int loadSeq;
    private int opSeq;
    private string? resultDocument;
    private bool noticeUnknown;
    private string? activeOperationKind;
    private readonly List<string> unconfirmedRuns = [];
    private bool busy, closed, painting, loading, promptActive, daemonInvalid;
    private bool dryExpected, runExpected;

    /// <summary>Values the window itself wrote into the editor fields. A TextChanged that reports
    /// the same value is an echo of our own write, not an operator edit; counting it as an edit
    /// would wipe a notice that was just published for the current document.</summary>
    private readonly Dictionary<TextBox, string> fieldEcho = new();

    internal static void Show(DaemonClient client, string[] hosts)
    {
        // One window: reopening brings the existing one forward rather than stacking duplicates.
        if (open is { daemonInvalid: true, noticeUnknown: false, HasUnsavedDraft: false, HasActiveOperation: false } stale)
        {
            stale.allowClose = true;
            stale.Close();
            if (ReferenceEquals(open, stale)) open = null;
        }
        if (open is { } existing)
        {
            existing.Activate();
            return;
        }
        open = new PlaybooksWindow(client, hosts);
        open.Activate();
    }

    internal static PlaybooksWindow? Open => open;

    /// <summary>Closes the window if it is open; used when the daemon goes away (keeps draft prompts).</summary>
    internal static void CloseIfOpen() => open?.Close();

    /// <summary>Called only once the parent exit has been confirmed (or the main window already closed).</summary>
    internal static void ForceCloseForExit()
    {
        if (open is not { } window) return;
        window.allowClose = true;
        window.Close();
        if (ReferenceEquals(open, window)) open = null;
    }

    internal bool IsRunningPlaybook => busy && activeOperationKind == "run";
    internal string? ActiveOperationKind => busy ? activeOperationKind : null;
    internal bool PromptActive => promptActive;
    internal bool HasNoticeUnknown => noticeUnknown;
    internal int UnconfirmedRunCount => unconfirmedRuns.Count;

    internal static bool BlocksParentClose => open is { } window && (window.HasUnsavedDraft || window.HasActiveOperation || window.noticeUnknown);

    internal static async Task<bool> ConfirmParentExitAsync()
    {
        if (open is not { } window) return true;
        if (window.HasActiveOperation) { window.SetResult("剧本操作或确认进行中，请先完成后再退出。"); window.Activate(); return false; }
        // The main window may still need another confirmation. Leave the draft intact
        // until ReleaseMainWindowForExitAsync commits the final exit.
        return await window.ConfirmClose() && ReferenceEquals(window, open) && !window.HasActiveOperation;
    }

    internal static void InvalidateForDaemonChange()
    {
        if (open is not { } window) return;
        if (!window.HasUnsavedDraft && !window.HasActiveOperation && !window.noticeUnknown)
        {
            window.allowClose = true;
            window.Close();
            if (ReferenceEquals(open, window)) open = null;
            return;
        }
        window.daemonInvalid = true;
        window.generation++;
        window.preview = null;
        window.SetResult("daemon 已更换或断开；草稿仍保留，请复制后关闭窗口，再重新打开。", window.editing?.Name);
        window.Paint();
    }

    private PlaybooksWindow(DaemonClient client, string[] hosts)
    {
        InitializeComponent();
        this.client = client;
        this.hosts = hosts;
        Title = "Playbooks";
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleRegion);
        UiTheme.ApplyWindowChrome(this, customTitleBar: true);
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 820;
            presenter.PreferredMinimumHeight = 520;
        }
        AppWindow.ResizeClient(new SizeInt32(980, 660));

        dryExpected = client.Supports("playbooks.dry_run_expected");
        runExpected = client.Supports("playbooks.run_expected");
        PlaybookHost.ItemsSource = hosts;
        if (hosts.Length > 0) PlaybookHost.SelectedIndex = 0;
        PlaybookHost.SelectionChanged += (_, _) => EditorChanged();
        PlaybookForce.Checked += (_, _) => EditorChanged();
        PlaybookForce.Unchecked += (_, _) => EditorChanged();
        bool writable = client.Supports("playbooks.write");
        PlaybookNew.IsEnabled = writable;
        PlaybookSave.IsEnabled = false;
        SetListStatus(writable
            ? "正在读取 Playbook…"
            : "当前 daemon 不支持写入 Playbook，只能查看与运行");
        AppWindow.Closing += ProtectDraftOnClose;
        Closed += (_, _) => { closed = true; if (ReferenceEquals(open, this)) open = null; };
        _ = Load();
    }

    private async Task Load(string? selectName = null)
    {
        int request = ++loadSeq;
        try
        {
            var loaded = await client.PlaybookDocuments(CancellationToken.None);
            if (closed || request != loadSeq) return;
            documents = loaded;
            if (selectName != null)
            {
                var match = documents.FirstOrDefault(item => item.Name == selectName);
                selecting = true;
                loading = true;
                try
                {
                    editing = match;
                    PlaybookList.SelectedItem = match;
                    if (match != null) FillFields(match);
                    else ClearFields();
                }
                finally { selecting = false; loading = false; }
            }
            // A list refresh is not consent to replace the draft's baseline.
            // Keep the originally loaded snapshot until an explicit selection or save.
            Paint();
        }
        catch (Exception error)
        {
            if (!closed && request == loadSeq) SetListStatus($"读取失败 · {error.Message}");
        }
    }

    private void ClearFields()
    {
        bool previous = loading;
        loading = true;
        try
        {
            SetField(PlaybookName, "");
            SetField(PlaybookDescription, "");
            SetField(PlaybookTags, "");
            SetField(PlaybookRisk, "");
            SetField(PlaybookSteps, "");
            SetField(PlaybookParams, "");
            draftDefinition = null;
            yamlBaseline = "";
            SetField(PlaybookYamlText, "");
        }
        finally { loading = previous; }
    }

    /// <summary>Writes a value into an editor field and remembers it, so the TextChanged the
    /// control raises for that write is recognised as an echo instead of an operator edit.</summary>
    private void SetField(TextBox box, string value)
    {
        // An unchanged value raises no TextChanged, so there is nothing to remember.
        if (box.Text == value) return;
        fieldEcho[box] = value;
        box.Text = value;
    }

    private void FillFields(PlaybookDocument document)
    {
        loading = true;
        try
        {
            draftDefinition = System.Text.Json.Nodes.JsonNode.Parse(document.RawJson)!.AsObject();
            yamlBaseline = PlaybookYaml.Render(draftDefinition);
            SetField(PlaybookYamlText, yamlBaseline);
            SetField(PlaybookName, document.Name);
            SetField(PlaybookDescription, document.Description);
            SetField(PlaybookTags, string.Join(", ", document.Tags));
            SetField(PlaybookRisk, document.RiskOverride ?? "");
            SetField(PlaybookSteps, document.Commands);
        }
        finally { loading = false; }
    }

    private void EditorChanged()
    {
        if (loading || painting) return;
        // An operator edit belongs to the current draft: invalidate any preview and drop the
        // notice of an earlier attempt, so a late reply can never write back over it.
        generation++;
        preview = null;
        // A notice about an unconfirmed outcome is not about the draft: it says the request may
        // already have executed. Editing the text must not erase that warning.
        if (!noticeUnknown) SetResult("");
        Paint();
    }

    private void PlaybookFieldChanged(object sender, TextChangedEventArgs e)
    {
        if (sender is TextBox box && fieldEcho.TryGetValue(box, out var echoed))
        {
            // The control reported back a value the window itself just wrote: that is an echo,
            // not an operator edit, and it must not clear the notice of the current document.
            if (box.Text == echoed) { fieldEcho.Remove(box); return; }
            fieldEcho.Remove(box);
        }
        if (loading || painting || busy) return;
        // WinUI can deliver several deferred TextChanged notifications after
        // applying one draft. Treat a value that still equals the applied
        // draft as an echo, even after an earlier echo was already consumed.
        if (ReferenceEquals(sender, PlaybookYamlText) && rejectedYaml != null && rejectedYaml != PlaybookYamlText.Text)
            SetResult(""); // Preserves unconfirmedRuns, only the parser result is stale.
        if (ReferenceEquals(sender, PlaybookYamlText) && !HasUnappliedYaml) { if (client != null) Paint(); return; }
        if (!ReferenceEquals(sender, PlaybookParams) && !ReferenceEquals(sender, PlaybookYamlText) && draftDefinition != null)
        {
            using var snapshot = System.Text.Json.JsonDocument.Parse(draftDefinition.ToJsonString());
            if (FieldsMatch(PlaybookDocument.From(snapshot.RootElement.Clone()))) { if (client != null) Paint(); return; }
        }
        // Setting the editor fields programmatically can deliver a deferred TextChanged after
        // the fill guard has been cleared. An echo that still equals the loaded definition must
        // not bump the generation or wipe the conflict notice describing that definition.
        if (!ReferenceEquals(sender, PlaybookParams) && !ReferenceEquals(sender, PlaybookYamlText) && editing != null && FieldsMatch(editing)) { if (client != null) Paint(); return; }
        EditorChanged();
    }

    private bool FieldsMatch(PlaybookDocument document) =>
        PlaybookName.Text == document.Name &&
        PlaybookDescription.Text == document.Description &&
        PlaybookTags.Text == string.Join(", ", document.Tags) &&
        PlaybookRisk.Text == (document.RiskOverride ?? "") &&
        PlaybookDocument.NormalizeEditorNewlines(PlaybookSteps.Text) == PlaybookDocument.NormalizeEditorNewlines(document.Commands);

    private bool HasUnappliedYaml => PlaybookDocument.NormalizeEditorNewlines(PlaybookYamlText.Text) !=
        PlaybookDocument.NormalizeEditorNewlines(yamlBaseline);
    internal bool HasUnsavedDraft => (yamlMode && HasUnappliedYaml) ||
        (editing != null ? !FieldsMatch(editing) || !System.Text.Json.Nodes.JsonNode.DeepEquals(draftDefinition, System.Text.Json.Nodes.JsonNode.Parse(editing.RawJson)) :
        draftDefinition != null || PlaybookName.Text.Length != 0 || PlaybookDescription.Text.Length != 0 ||
        PlaybookTags.Text.Length != 0 || PlaybookRisk.Text.Length != 0 || PlaybookSteps.Text.Length != 0);
    internal bool HasActiveOperation => busy || promptActive;
    private bool allowClose;

    private async Task<bool> ConfirmDiscard()
    {
        if (!HasUnsavedDraft) return true;
        if (promptActive) return false;
        promptActive = true;
        var dialog = new ContentDialog { XamlRoot = Content.XamlRoot, Title = "放弃未保存的草稿？",
            Content = "尚未保存的修改会丢失。", PrimaryButtonText = "放弃修改", CloseButtonText = "继续编辑",
            DefaultButton = ContentDialogButton.Close };
        try { return await dialog.ShowThemedAsync() == ContentDialogResult.Primary; }
        finally { promptActive = false; }
    }

    private async Task<bool> ConfirmClose()
    {
        if (!noticeUnknown) return await ConfirmDiscard();
        if (promptActive) return false;
        promptActive = true;
        var dialog = new ContentDialog { XamlRoot = Content.XamlRoot, Title = "关闭含未确认运行的窗口？",
            Content = (HasUnsavedDraft ? "未保存的草稿会丢失。" : "") +
                "运行结果仍未确认，关闭后此窗口的提示将消失；请先复制 run_id 并核对实际状态。",
            PrimaryButtonText = "仍然关闭", CloseButtonText = "继续查看", DefaultButton = ContentDialogButton.Close };
        try { return await dialog.ShowThemedAsync() == ContentDialogResult.Primary; }
        finally { promptActive = false; }
    }

    private async void ProtectDraftOnClose(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (allowClose || (!HasUnsavedDraft && !noticeUnknown && !busy)) return;
        args.Cancel = true;
        if (HasActiveOperation) { SetResult("操作或确认进行中，请等待结束后关闭。"); return; }
        if (await ConfirmClose()) { allowClose = true; Close(); }
    }

    private void Paint()
    {
        // Assigning ItemsSource raises SelectionChanged, which calls back into Paint. Without
        // this guard the two recurse until the stack overflows and the process dies.
        if (painting) return;
        painting = true;
        try
        {
            PaintCore();
        }
        finally
        {
            painting = false;
        }
    }

    private bool selecting;

    private void PaintCore()
    {
        string term = PlaybookSearch.Text.Trim();
        var shown = documents
            .Where(item => term.Length == 0 ||
                item.Name.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                item.Tags.Any(tag => tag.Contains(term, StringComparison.OrdinalIgnoreCase)))
            .OrderBy(item => item.Name, StringComparer.Ordinal)
            .ToArray();

        if (PlaybookList.ItemsSource is not PlaybookDocument[] current || !current.SequenceEqual(shown))
            PlaybookList.ItemsSource = shown;

        if (editing != null)
        {
            var target = shown.FirstOrDefault(item => item.Name == editing.Name);
            if (target != null && !ReferenceEquals(PlaybookList.SelectedItem, target))
            {
                selecting = true;
                try { PlaybookList.SelectedItem = target; } finally { selecting = false; }
            }
        }

        bool writable = !daemonInvalid && client.Supports("playbooks.write");
        PlaybookName.IsReadOnly = busy || yamlMode;
        PlaybookDescription.IsReadOnly = busy || yamlMode;
        PlaybookTags.IsReadOnly = busy || yamlMode;
        PlaybookRisk.IsReadOnly = busy || yamlMode;
        PlaybookSteps.IsReadOnly = busy || draftDefinition?["advanced_steps"] is System.Text.Json.Nodes.JsonArray { Count: > 0 };
        PlaybookYamlText.IsReadOnly = busy;
        PlaybookParams.IsReadOnly = busy;
        PlaybookNew.IsEnabled = writable && !busy;
        // Both validation capabilities gate preview and run together: without either one the
        // preview cannot prove it is bound to the same definition the run will submit.
        bool canPreview = !daemonInvalid && editing != null && !busy && !HasUnsavedDraft && dryExpected && runExpected;
        bool paramsOk = TryCurrentParams(out _, out _);
        PlaybookDelete.IsEnabled = writable && editing != null && !busy;
        PlaybookSave.IsEnabled = writable && client.Supports("playbooks.documents_checked") && !busy && (!yamlMode || !HasUnappliedYaml);
        bool applying = yamlMode && HasUnappliedYaml;
        UiTheme.StyleButton(PlaybookYamlApply, applying ? "PrimaryButtonStyle" : "AppButtonStyle");
        UiTheme.StyleButton(PlaybookSave, applying ? "AppButtonStyle" : "PrimaryButtonStyle");
        PlaybookYamlApply.IsEnabled = yamlMode && !busy;
        PlaybookDryRun.IsEnabled = canPreview;
        PlaybookRun.IsEnabled = !daemonInvalid && editing != null && !busy && !HasUnsavedDraft && dryExpected && runExpected && preview != null &&
            BindingMatches(out _) && paramsOk && PlaybookHost.SelectedItem is string;

        if (daemonInvalid)
        {
            SetBindingState("daemon 已更换或断开；草稿保留，保存、预演和运行已禁用。请复制草稿后关闭并重新打开窗口。");
        }
        else if (!dryExpected || !runExpected)
        {
            var missing = string.Join("、", new[]
            {
                !dryExpected ? "playbooks.dry_run_expected" : null,
                !runExpected ? "playbooks.run_expected" : null
            }.Where(item => item != null));
            SetBindingState($"当前 daemon 缺少 {missing} 能力：无法校验预演与运行是否同一份剧本定义，已禁用预演与运行。");
        }
        else if (editing == null)
        {
            SetBindingState("请选择一个 Playbook；预演与运行都要求校验完整剧本定义。");
        }
        else if (HasUnsavedDraft)
        {
            SetBindingState("存在未保存的草稿；保存后才能预演或运行。");
        }
        else if (preview == null)
        {
            SetBindingState("请先点「预览风险」核对剧本、主机、参数和 force 选项。运行时仍会检查审批策略。");
        }
        else if (!paramsOk)
        {
            SetBindingState("参数格式无效（每行 key=value）；预演绑定已失效，请修正后重新预演。");
        }
        else if (!BindingMatches(out string? mismatch))
        {
            SetBindingState($"预览已失效：{mismatch ?? "绑定内容已改变"}，请重新预演。");
        }
        else
        {
            SetBindingState($"预览已绑定「{preview!.Name}」：主机 {preview.Host} · {ExecutionModel.ForceSummary(preview.Force)} · " +
                $"剧本定义指纹 {Fingerprint(preview.RawJson)}；确认运行会提交同一份 expected_playbook 与参数。每次运行后需重新预演。");
        }

        if (documents.Length == 0) SetListStatus(writable ? "还没有 Playbook" : "没有可用的 Playbook");
        else SetListStatus($"{shown.Length} / {documents.Length} 个");
    }

    private static string Fingerprint(string raw) =>
        Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(raw)))[..12];

    private void SetListStatus(string text) => PlaybookListStatus.Text = text;

    private void SetBindingState(string text)
    {
        PlaybookBindingStatus.Text = text;
        AutomationProperties.SetHelpText(PlaybookBindingStatus, text);
    }

    /// <summary>Publishes a notice in the result area. <paramref name="unknown"/> marks a notice
    /// that reports an operation whose outcome could not be confirmed; such a notice survives
    /// later draft edits, because the operator still has to know the request may have run.</summary>
    private void SetResult(string text, string? document = null, bool unknown = false)
    {
        rejectedYaml = null;
        YamlErrorDetails.Visibility = Visibility.Collapsed;
        YamlErrorText.Text = "";
        resultDocument = document;
        if (unknown && text.Length > 0 && !unconfirmedRuns.Contains(text)) unconfirmedRuns.Add(text);
        noticeUnknown = unconfirmedRuns.Count > 0;
        string prefix = string.Join(Environment.NewLine, unconfirmedRuns);
        string visible = unknown ? prefix : prefix.Length == 0 ? text :
            text.Length == 0 ? prefix : prefix + Environment.NewLine + text;
        PlaybookResult.Text = visible;
        AutomationProperties.SetHelpText(PlaybookResult, visible);
    }

    private void PlaybookSearchChanged(object sender, TextChangedEventArgs e)
    {
        if (!painting) Paint();
    }

    private async void PlaybookSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (painting || selecting) return;
        if (PlaybookList.SelectedItem is not PlaybookDocument chosen) return;
        // A programmatic reload can raise the selection callback after the guard flags were
        // cleared. Re-selecting the document already in the editor must not re-fill the draft,
        // bump the generation or erase the conflict notice bound to that document.
        if (editing != null && editing.Name == chosen.Name)
        {
            if (resultDocument == chosen.Name) Paint();
            return;
        }
        // Restore the selection while confirmation is shown, keeping the draft intact on cancel.
        selecting = true;
        try { PlaybookList.SelectedItem = documents.FirstOrDefault(item => item.Name == editing?.Name); }
        finally { selecting = false; }
        if (busy || !await ConfirmDiscard()) return;
        selecting = true;
        try { PlaybookList.SelectedItem = chosen; }
        finally { selecting = false; }
        editing = chosen;
        FillFields(chosen);
        generation++;
        preview = null;
        // Switching documents clears the previous draft's notice, but an unconfirmed outcome
        // must stay readable: the request may already have run on the host.
        if (noticeUnknown) resultDocument = null;
        else SetResult("", chosen.Name);
        Paint();
    }

    private async void NewPlaybook(object sender, RoutedEventArgs e)
    {
        if (busy || !await ConfirmDiscard()) return;
        selecting = true;
        try { PlaybookList.SelectedItem = null; }
        finally { selecting = false; }
        editing = null;
        ClearFields();
        generation++;
        preview = null;
        if (!noticeUnknown) SetResult("");
        Paint();
        PlaybookName.Focus(FocusState.Programmatic);
    }

    private System.Text.Json.Nodes.JsonObject CurrentDefinition()
    {
        System.Text.Json.Nodes.JsonObject result;
        string? previousRisk = null;
        if (draftDefinition != null)
        {
            using var json = System.Text.Json.JsonDocument.Parse(draftDefinition.ToJsonString());
            var doc = PlaybookDocument.From(json.RootElement.Clone());
            previousRisk = doc.RiskOverride;
            result = doc.BuildFormSave(PlaybookName.Text.Trim(), PlaybookDescription.Text, PlaybookTags.Text, PlaybookSteps.Text);
        }
        else
        {
            var commands = PlaybookSteps.Text.Replace("\r\n", "\n").Split('\n', StringSplitOptions.RemoveEmptyEntries)
                .Where(line => line.Trim().Length > 0);
            result = new System.Text.Json.Nodes.JsonObject {
                ["name"] = PlaybookName.Text.Trim(), ["description"] = PlaybookDescription.Text,
                ["steps"] = new System.Text.Json.Nodes.JsonArray(commands.Select(x =>
                    (System.Text.Json.Nodes.JsonNode?)System.Text.Json.Nodes.JsonValue.Create(x)).ToArray()),
                ["tags"] = new System.Text.Json.Nodes.JsonArray(PlaybookTags.Text.Split(',', StringSplitOptions.RemoveEmptyEntries)
                    .Select(x => x.Trim()).Where(x => x.Length > 0).Select(x =>
                    (System.Text.Json.Nodes.JsonNode?)System.Text.Json.Nodes.JsonValue.Create(x)).ToArray()) };
        }
        string risk = PlaybookRisk.Text.Trim();
        if (risk != (previousRisk ?? "")) result["risk_override"] = risk.Length == 0 ? null : risk;
        return result;
    }

    private bool metadataChosen;

    private void ToggleMetadata(object sender, RoutedEventArgs e)
    {
        metadataChosen = true;
        LayoutPlaybookForm();
    }

    private void FitPlaybookForm(object sender, SizeChangedEventArgs e)
    {
        if (!metadataChosen && MetadataFields is not null &&
            MetadataFields.Children.Count > 0 && PlaybookDescription.FocusState == FocusState.Unfocused &&
            PlaybookRisk.FocusState == FocusState.Unfocused && PlaybookTags.FocusState == FocusState.Unfocused)
            MetadataToggle.IsChecked = e.NewSize.Height >= 360;
        LayoutPlaybookForm();
    }

    private void LayoutPlaybookForm()
    {
        bool expanded = MetadataToggle.IsChecked == true;
        MetadataFields.Visibility = expanded ? Visibility.Visible : Visibility.Collapsed;
        PlaybookForm.Height = Math.Max(expanded ? 360 : 270, FormViewport.ActualHeight);
    }

    private void ToggleYaml(object sender, RoutedEventArgs e)
    {
        if (busy) return;
        if (yamlMode && HasUnappliedYaml)
        { SetResult("YAML 有未应用的更改，请先应用或继续编辑。"); return; }
        if (!yamlMode)
        {
            try { yamlBaseline = PlaybookYaml.Render(CurrentDefinition()); SetField(PlaybookYamlText, yamlBaseline); }
            catch (Exception error) { SetResult($"无法转换 YAML · {error.Message}"); return; }
        }
        if (yamlMode && rejectedYaml != null) SetResult("");
        yamlMode = !yamlMode;
        PlaybookYamlText.Visibility = yamlMode ? Visibility.Visible : Visibility.Collapsed;
        PlaybookSteps.Visibility = yamlMode ? Visibility.Collapsed : Visibility.Visible;
        PlaybookYamlApply.Visibility = yamlMode ? Visibility.Visible : Visibility.Collapsed;
        PlaybookYamlToggle.Content = yamlMode ? "返回表单" : "编辑 YAML";
        EditorTitle.Text = yamlMode ? "YAML" : "步骤";
        PlaybookAdvanced.Visibility = yamlMode ? Visibility.Collapsed : Visibility.Visible;
        Paint();
    }

    private string? rejectedYaml;

    private void ApplyYaml(object sender, RoutedEventArgs e)
    {
        try
        {
            var parsed = PlaybookYaml.Parse(PlaybookYamlText.Text);
            using var json = System.Text.Json.JsonDocument.Parse(parsed.ToJsonString());
            var document = PlaybookDocument.From(json.RootElement.Clone());
            string original = PlaybookYamlText.Text;
            FillFields(document);
            yamlBaseline = original;
            SetField(PlaybookYamlText, original);
            EditorChanged();
            SetResult("YAML 已应用到草稿；保存后才能预演。", editing?.Name);
        }
        catch (Exception error) when (error.InnerException is YamlDotNet.Core.YamlException)
        {
            var reason = (YamlDotNet.Core.YamlException)error.InnerException!;
            SetResult($"YAML 未应用 · 第 {reason.Start.Line} 行第 {reason.Start.Column} 列附近存在语法错误，请检查缩进、引号和括号。", editing?.Name);
            rejectedYaml = PlaybookYamlText.Text;
            YamlErrorText.Text = error.Message;
            YamlErrorDetails.Visibility = Visibility.Visible;
        }
        catch (Exception error)
        {
            SetResult($"YAML 未应用 · {error.Message}", editing?.Name);
            rejectedYaml = PlaybookYamlText.Text;
        }
    }

    private async void SavePlaybook(object sender, RoutedEventArgs e)
    {
        if (daemonInvalid || busy || !client.Supports("playbooks.write")) return;
        if (!client.Supports("playbooks.documents_checked")) { SetResult("当前 daemon 缺少无损及原子保存能力，不能保存；请更新 daemon。"); return; }
        string name = PlaybookName.Text.Trim();
        if (name.Length == 0) { SetResult("请填写名称"); return; }
        if (yamlMode && HasUnappliedYaml) { SetResult("请先应用 YAML，或返回编辑。"); return; }
        System.Text.Json.Nodes.JsonObject definition;
        try { definition = CurrentDefinition(); }
        catch (Exception error) { SetResult($"保存已取消 · {error.Message}"); return; }
        busy = true;
        generation++;
        int saveGeneration = generation;
        preview = null;
        Paint();
        try
        {
            SetResult("正在读取最新剧本定义…", editing?.Name);
            await client.Verify(CancellationToken.None);
            var current = await client.PlaybookDocuments(CancellationToken.None);
            await client.Verify(CancellationToken.None);
            var target = current.FirstOrDefault(item => item.Name == name);
            if (editing != null && name == editing.Name && (target == null || target.RawJson != editing.RawJson))
            {
                SetResult("保存冲突：daemon 中的剧本已被其他端修改或删除；草稿已保留，请复制草稿后重新加载。", editing.Name);
                return;
            }
            if (target != null)
            {
                var dialog = new ContentDialog { XamlRoot = Content.XamlRoot, Title = $"覆盖「{name}」？",
                    Content = "保存会覆盖已有定义。daemon 会在写入时校验版本；若期间发生修改，将拒绝覆盖并保留草稿。",
                    PrimaryButtonText = "覆盖保存", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close };
                if (await dialog.ShowThemedAsync() != ContentDialogResult.Primary) return;
                var latest = await client.PlaybookDocuments(CancellationToken.None);
                if (latest.FirstOrDefault(item => item.Name == name)?.RawJson != target.RawJson)
                { SetResult("保存冲突：确认期间剧本已改变；草稿已保留。"); return; }
            }
            if (generation != saveGeneration) { SetResult("草稿在保存确认期间发生变化，请重新保存。"); return; }
            SetResult("正在保存剧本…", editing?.Name);
            var saved = await client.SavePlaybookDocument(definition, target, CancellationToken.None);
            if (closed) return;
            if (generation != saveGeneration)
            {
                SetResult("保存已提交，但草稿在等待响应时改变；草稿已保留，请核对后重新保存。", saved.Name);
                return;
            }
            await Load(saved.Name);
            if (!closed) SetResult($"已保存「{saved.Name}」· {saved.StepCount} 步；旧预览已失效。", saved.Name);
        }
        catch (ManagementResultUnknownException error)
        {
            if (!closed) SetResult($"保存结果待确认 · {error.Message}；不会自动重发，草稿仍保留，请刷新核对后再保存。", editing?.Name);
        }
        catch (DaemonApiException error) when (error.StatusCode == System.Net.HttpStatusCode.Conflict)
        {
            if (!closed) SetResult($"保存冲突 · {error.Message}；草稿仍保留，请核对后重新保存。", editing?.Name);
        }
        catch (Exception error)
        {
            if (!closed) SetResult($"保存失败 · {error.Message}", editing?.Name);
        }
        finally
        {
            busy = false;
            activeOperationKind = null;
            if (!closed) Paint();
        }
    }

    private async void DeletePlaybook(object sender, RoutedEventArgs e)
    {
        if (daemonInvalid || busy || editing is not { } target || !client.Supports("playbooks.write")) return;
        if (!await ConfirmDiscard()) return;
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = $"删除「{target.Name}」？",
            Content = "Playbook 文件会被删除，无法恢复；已绑定的预览会失效。",
            PrimaryButtonText = "删除",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        if (await dialog.ShowThemedAsync() != ContentDialogResult.Primary) return;
        busy = true;
        generation++;
        preview = null;
        Paint();
        try
        {
            bool deleted = await client.DeletePlaybook(target.Name, CancellationToken.None);
            if (closed) return;
            SetResult(deleted ? $"已删除「{target.Name}」；预览已失效。" : "daemon 未找到该 Playbook", null);
            selecting = true;
            try { PlaybookList.SelectedItem = null; }
            finally { selecting = false; }
            editing = null;
            ClearFields();
            await Load();
        }
        catch (ManagementResultUnknownException error)
        {
            if (!closed) SetResult($"删除结果待确认 · {error.Message}；不会自动重发，请先刷新核对。", editing?.Name);
        }
        catch (Exception error)
        {
            if (!closed) SetResult($"删除失败 · {error.Message}", editing?.Name);
        }
        finally
        {
            busy = false;
            activeOperationKind = null;
            if (!closed) Paint();
        }
    }

    private bool TryCurrentParams(out Dictionary<string, string> values, out string? error) =>
        PlaybookModel.TryParseParams(PlaybookParams.Text, out values, out error);

    private bool BindingMatches(out string? mismatch)
    {
        mismatch = null;
        if (preview is not { } bound || editing is not { } current) { mismatch = "尚未预览"; return false; }
        if (busy) { mismatch = "正在处理另一个请求"; return false; }
        if (!bound.Name.Equals(current.Name, StringComparison.Ordinal) || bound.RawJson != current.RawJson)
        {
            mismatch = "剧本定义已改变";
            return false;
        }
        if (!TryCurrentParams(out var values, out _)) { mismatch = "参数格式无效"; return false; }
        if (bound.ParamsKey != PlaybookModel.ParamsKey(values)) { mismatch = "参数已改变"; return false; }
        if ((PlaybookHost.SelectedItem as string ?? "") != bound.Host) { mismatch = "目标主机已改变"; return false; }
        if ((PlaybookForce.IsChecked == true) != bound.Force) { mismatch = "force 选项已改变"; return false; }
        return true;
    }

    private static bool Conflict(Exception error) =>
        error is HttpRequestException { StatusCode: System.Net.HttpStatusCode.Conflict };

    // The shared daemon answers a missing target with 400 "playbook not found: '…'" (a 404 is
    // accepted too); either way the stored playbook is gone and the list must be reloaded.
    private static bool MissingPlaybook(Exception error) =>
        error is HttpRequestException { StatusCode: System.Net.HttpStatusCode.NotFound } ||
        (error is HttpRequestException { StatusCode: System.Net.HttpStatusCode.BadRequest } bad &&
         bad.Message.Contains("playbook not found", StringComparison.OrdinalIgnoreCase));

    private async Task ReloadAfterRejection(string name, string verb, int startedGeneration, bool notFound)
    {
        preview = null;
        // The rejection belongs to this operation and this document. If the operator has
        // switched documents or edited the draft in the meantime, the old reply must not pull
        // the selection back, replace the draft or overwrite a newer notice.
        if (closed) return;
        if (editing?.Name != name)
        {
            Paint();
            return;
        }
        if (generation != startedGeneration)
        {
            SetResult(notFound ? PlaybookConflictModel.NotFoundStillThere(verb, name)
                : PlaybookConflictModel.EditedDuringConflict(verb), name);
            Paint();
            return;
        }
        SetResult(notFound ? PlaybookConflictModel.NotFoundReloading(verb, name)
            : PlaybookConflictModel.ConflictReloading(verb, name), name);
        Paint();
        int request = ++loadSeq;
        try
        {
            await client.Verify(CancellationToken.None);
            var loaded = await client.PlaybookDocuments(CancellationToken.None);
            await client.Verify(CancellationToken.None);
            if (closed || request != loadSeq) return;
            if (editing?.Name != name || generation != startedGeneration)
            {
                // A newer selection/edit happened while reloading: refresh the list only and
                // leave the operator's selection, draft and notice untouched.
                documents = loaded;
                Paint();
                return;
            }
            documents = loaded;
            var match = loaded.FirstOrDefault(item => item.Name == name);
            if (match == null)
            {
                selecting = true;
                try
                {
                    editing = null;
                    PlaybookList.SelectedItem = null;
                    ClearFields();
                }
                finally { selecting = false; }
                generation++;
                preview = null;
                SetResult(notFound ? PlaybookConflictModel.NotFoundDeleted(verb, name)
                    : PlaybookConflictModel.TargetDeleted(verb, name), null);
            }
            else
            {
                selecting = true;
                try
                {
                    editing = match;
                    PlaybookList.SelectedItem = match;
                    FillFields(match);
                }
                finally { selecting = false; }
                generation++;
                preview = null;
                SetResult(notFound ? PlaybookConflictModel.NotFoundStillThere(verb, name)
                    : PlaybookConflictModel.Reloaded(verb, name), name);
            }
        }
        catch (Exception error) when (error is DaemonInstanceChangedException ||
            error is HttpRequestException { StatusCode: System.Net.HttpStatusCode.Unauthorized })
        {
            if (!closed && editing?.Name == name)
            {
                generation++;
                preview = null;
                SetResult(PlaybookConflictModel.InstanceChanged(verb, name), name);
            }
        }
        catch (Exception error)
        {
            if (!closed && editing?.Name == name)
            {
                generation++;
                preview = null;
                SetResult(notFound ? PlaybookConflictModel.NotFoundReloadFailed(verb, name, error.Message)
                    : PlaybookConflictModel.ReloadFailed(verb, name, error.Message), name);
            }
        }
        finally
        {
            if (!closed) Paint();
        }
    }

    private async void DryRunPlaybook(object sender, RoutedEventArgs e)
    {
        if (daemonInvalid || busy || editing is not { } target || HasUnsavedDraft) return;
        if (!dryExpected || !runExpected)
        {
            SetResult("当前 daemon 缺少 playbooks.dry_run_expected / playbooks.run_expected 能力，无法校验预览与执行一致性，本次未发送预览。");
            return;
        }
        if (!TryCurrentParams(out var values, out string? paramError))
        {
            SetResult($"参数格式错误 · {paramError}");
            return;
        }
        string host = PlaybookHost.SelectedItem as string ?? "";
        bool force = PlaybookForce.IsChecked == true;
        int startedGeneration = generation;
        int op = ++opSeq;
        string key = PlaybookModel.ParamsKey(values);
        busy = true;
        activeOperationKind = "dry";
        Paint();
        try
        {
            var plan = await client.DryRunPlaybook(target.Name, values, target.Raw, CancellationToken.None);
            if (closed || editing?.Name != target.Name) return;
            // A newer operation started meanwhile: this reply belongs to an older attempt and
            // must not overwrite the notice of the newer one.
            if (op != opSeq) return;
            if (generation != startedGeneration)
            {
                preview = null;
                SetResult(PlaybookRunModel.PreviewStale(), target.Name);
                return;
            }
            preview = new PreviewBinding(target.Name, target.RawJson, host, key, force);
            SetResult($"预览「{plan.Playbook}」（未执行任何命令；已校验剧本定义一致）" + Environment.NewLine +
                string.Join(Environment.NewLine, plan.Steps.Select(step =>
                    $"· {step.CommandResolved}" +
                    (step.ParamsUsed.Length == 0 ? "" : $" · 参数 {string.Join(", ", step.ParamsUsed)}") +
                    (step.RuntimeVariables.Length == 0 ? "" : $" · 运行时输出变量 {string.Join(", ", step.RuntimeVariables)}"))), target.Name);
        }
        catch (Exception error)
        {
            if (closed) return;
            if (op != opSeq) return;
            if (Conflict(error))
            {
                await ReloadAfterRejection(target.Name, "预览", startedGeneration, notFound: false);
            }
            else if (MissingPlaybook(error))
            {
                await ReloadAfterRejection(target.Name, "预览", startedGeneration, notFound: true);
            }
            else
                SetResult(PlaybookRunModel.PreviewFailed(error.Message), target.Name);
        }
        finally
        {
            busy = false;
            activeOperationKind = null;
            if (!closed) Paint();
        }
    }

    private async void RunPlaybook(object sender, RoutedEventArgs e)
    {
        if (daemonInvalid || busy || editing is not { } target || PlaybookForce == null || HasUnsavedDraft) return;
        if (!dryExpected || !runExpected)
        {
            SetResult("当前 daemon 缺少 playbooks.dry_run_expected / playbooks.run_expected 能力，已禁止运行；本次未发送。");
            return;
        }
        if (!TryCurrentParams(out var values, out string? paramError))
        {
            SetResult($"参数格式错误 · {paramError}");
            return;
        }
        if (!BindingMatches(out string? mismatch))
        {
            SetResult($"未发送运行：预览绑定无效（{mismatch}），请重新预演后再运行。");
            Paint();
            return;
        }
        if (PlaybookHost.SelectedItem is not string host || host.Length == 0)
        {
            SetResult("请选择目标主机");
            return;
        }
        bool force = PlaybookForce.IsChecked == true;
        int startedGeneration = generation;
        int op = ++opSeq;
        busy = true;
        activeOperationKind = "run";
        Paint();
        try
        {
            var result = await client.RunPlaybook(target.Name, host, force, values, target.Raw, CancellationToken.None);
            if (closed) return;
            if (op != opSeq) return;
            string summary = $"「{result.Playbook}」在 {result.Host} · " +
                $"{(result.Success ? "全部成功" : "存在失败")} · 成功 {result.Succeeded} / 失败 {result.Failed} · " +
                $"{result.TotalDurationMs} ms" + Environment.NewLine +
                string.Join(Environment.NewLine, result.StepsCompleted.Select(step => $"· {step.Step + 1}. {step.Command} · {step.Detail}"));
            // The run already happened: the outcome stays visible even if the draft changed
            // while the request was in flight.
            SetResult(summary, target.Name);
        }
        catch (Exception error)
        {
            if (closed) return;
            if (op != opSeq) return;
            if (Conflict(error) && client.Supports("playbooks.runs") && client.Supports("playbooks.run_receipts"))
            {
                await ReloadAfterRejection(target.Name, "运行", startedGeneration, notFound: false);
            }
            else if (MissingPlaybook(error))
            {
                await ReloadAfterRejection(target.Name, "运行", startedGeneration, notFound: true);
            }
            else if (error is PlaybookRunFinishedException or DaemonApiException)
            {
                if (editing?.Name == target.Name)
                    SetResult(PlaybookRunModel.KnownFailure(target.Name, error.Message), target.Name);
            }
            else
            {
                // The request was sent; the reply never arrived. The command may have executed,
                // so the operator is told the outcome is unknown and that nothing is resent.
                // The notice belongs to this document: a draft edit does not hide it, but a
                // reply for a document the operator already left must not overwrite the notice
                // of the document on screen.
                if (editing?.Name == target.Name)
                    SetResult(PlaybookRunModel.UnknownOutcome(target.Name, error.Message), target.Name, unknown: true);
            }
        }
        finally
        {
            // Every run attempt consumes the preview: a second click cannot execute again without
            // a fresh preview of the definition and parameters.
            preview = null;
            busy = false;
            activeOperationKind = null;
            if (!closed) Paint();
        }
    }
}
