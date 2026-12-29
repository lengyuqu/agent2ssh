using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class ExecutionWindow
{
    private sealed record DraftPosition(int Mode, bool Local, string? Host, string? Environment, ContainerSelection? Capture)
    {
        internal string Label => Mode == 1 ? "批量与对比" : Mode == 2 ? "Ping" :
            Local ? Capture?.Description ?? Environment ?? "本机 · 未选环境" : Host ?? "未选 SSH 主机";
    }

    private DraftPosition? observedPosition;
    private ExecutionDraftInput? observedInput;
    private int lastExecutionMode;
    private bool applyingDraft, changingDraft, previewShown;
    private bool DraftTransitionBusy => modeChangePending || running != null || confirmingSingleBackground || confirmingBatchScope ||
        changingDraft || choosingCapture || choosingStdin || loadingStdin;

    private string? SelectedEnvironment() => LocalTarget.SelectedItem switch
    {
        LocalEnvironment environment => environment.Id,
        string id => id,
        _ => null
    };

    private DraftPosition ReadDraftPosition() => new(ModeTabs.SelectedIndex, LocalMode.IsChecked == true,
        SingleTarget.SelectedItem as string, SelectedEnvironment(), captureSelection);

    private ExecutionDraftInput ReadDraftInput() => new(CommandInput.Text, StdinBox.Text, fileInput, stdinPathText,
        TimeoutBox.Text, OutputLimitBox.Text, ForceToggle.IsChecked == true, previewShown);

    private void SetDraftPosition(DraftPosition position)
    {
        ModeTabs.SelectedIndex = position.Mode;
        LocalMode.IsChecked = position.Local;
        SingleTarget.SelectedItem = position.Host;
        LocalTarget.SelectedItem = LocalTarget.Items.OfType<LocalEnvironment>()
            .FirstOrDefault(item => item.Id == position.Environment)
            ?? (object?)LocalTarget.Items.OfType<string>().FirstOrDefault(item => item == position.Environment);
        captureSelection = position.Capture;
    }

    private void RevokeTarget(bool local)
    {
        applyingDraft = true;
        try
        {
            if (local) LocalTarget.SelectedItem = null;
            else SingleTarget.SelectedItem = null;
        }
        finally { applyingDraft = false; }
        InvalidatePreview();
    }

    private async Task ChangeDraftFromControls(DraftPosition requested)
    {
        if (observedPosition is not { } original || requested == original) return;
        if (!DraftTransitionBusy && (requested.Mode == 2 || original.Mode == 2 && requested.Mode == lastExecutionMode))
        {
            // Ping is a read-only view. Looking at it does not move the command draft.
            UpdateMode();
            return;
        }
        applyingDraft = true;
        try { SetDraftPosition(original); }
        finally { applyingDraft = false; }
        await ChangeDraft(requested);
    }

    private async Task<bool> ChangeDraft(DraftPosition requested, string? prefill = null, string? notice = null,
        Func<bool>? destinationCurrent = null, Action? updateDirectory = null,
        bool routeChanged = false, string? destinationLabel = null)
    {
        if (closed) return false;
        if (DraftTransitionBusy)
        {
            // Keep the in-flight status and its target intact.
            Activate();
            return false;
        }

        var original = ReadDraftPosition();
        var input = ReadDraftInput();
        int revision = previewGeneration;
        var choice = ExecutionDraftChoice.Carry;
        bool samePosition = !routeChanged && (original == requested ||
            original.Mode == 2 && requested.Mode == lastExecutionMode &&
                (original with { Mode = requested.Mode }) == requested);
        if (input.RequiresChoice(samePosition, prefill))
        {
            changingDraft = true;
            UpdateMode();
            string originalLabel = original.Mode == 2 ? (original with { Mode = lastExecutionMode }).Label : original.Label;
            try { choice = await ConfirmDraftChange(originalLabel, destinationLabel ?? requested.Label, prefill != null); }
            finally
            {
                changingDraft = false;
                if (!closed) UpdateMode();
            }
        }

        if (closed || choice == ExecutionDraftChoice.Keep) return false;
        if (DraftTransitionBusy || ReadDraftPosition() != original || ReadDraftInput() != input ||
            previewGeneration != revision || destinationCurrent?.Invoke() == false)
        {
            ResultStatus.Text = "草稿或执行目标已变化，请重新选择；已保留原草稿。";
            return false;
        }
        if (samePosition && (prefill == null || prefill == input.Command) && notice == null)
        {
            if (original.Mode == 2) ApplyDraft(requested, null, choice);
            return true;
        }

        ApplyDraft(requested, prefill, choice, updateDirectory: updateDirectory);
        ResultStatus.Text = notice ?? (prefill == null ? "" : $"已预填 {requested.Label} 的执行草稿。");
        AutomationProperties.SetHelpText(ResultStatus, ResultStatus.Text);
        if (prefill != null) CommandInput.Focus(FocusState.Programmatic);
        return true;
    }

    private async Task<ExecutionDraftChoice> ConfirmDraftChange(string current, string destination, bool replacingCommand)
    {
        // Entry navigation can be invoked before the root has been loaded.
        if (Root.XamlRoot == null) return ExecutionDraftChoice.Keep;
        string explanation = replacingCommand
            ? "切换并新建会用新命令建稿。带入草稿会用新命令替换当前命令，并保留适用的执行参数。"
            : "切换并新建会清空输入。带入草稿会保留命令和适用的执行参数。";
        var summary = new TextBlock { Text = $"当前目标　{current}\n新目标　{destination}\n\n{explanation}",
            TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetAutomationId(summary, "ExecDraftTransition");
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot, Title = "切换执行草稿？", Content = summary,
            PrimaryButtonText = "切换并新建", SecondaryButtonText = "带入草稿",
            CloseButtonText = "保留原稿", DefaultButton = ContentDialogButton.Close
        };
        return (await dialog.ShowThemedAsync()) switch
        {
            ContentDialogResult.Primary => ExecutionDraftChoice.StartNew,
            ContentDialogResult.Secondary => ExecutionDraftChoice.Carry,
            _ => ExecutionDraftChoice.Keep
        };
    }

    private void ApplyDraft(DraftPosition requested, string? prefill, ExecutionDraftChoice choice, bool resetInput = false,
        Action? updateDirectory = null)
    {
        applyingDraft = true;
        try
        {
            updateDirectory?.Invoke();
            SetDraftPosition(requested);
            if (choice == ExecutionDraftChoice.StartNew || resetInput)
            {
                StdinBox.Text = "";
                fileInput = false;
                stdinScope = null;
                ForgetStdinFile("");
                SetStdinPath("");
                TimeoutBox.Text = "";
                OutputLimitBox.Text = "";
                OutputLimitUnitBox.SelectedIndex = 0;
                outputUnit = ExecutionOutputUnit.Bytes;
                outputUnitNotice = "";
                ForceToggle.IsChecked = false;
            }
            else if (fileInput && CurrentStdinScope() is { } scope)
            {
                // The operator chose to carry the input. Dispatch still verifies the frozen file.
                stdinScope = scope;
            }

            CommandInput.Text = ExecutionDraftInput.NextCommand(CommandInput.Text, prefill, choice);
            if (requested.Mode != 2) lastExecutionMode = requested.Mode;
            captureNotice = "";
            if (LocalTarget.SelectedItem is LocalEnvironment { Valid: false } invalid)
                LocalEnvironmentNote.Text = $"环境 {invalid.Id} 无效：{invalid.Unusable}。请重新选择。";
        }
        finally { applyingDraft = false; }
        InvalidatePreview();
    }

    internal static async Task<bool> OpenSshDraft(DaemonClient source, HostEntry[] shown, HostProxy[]? proxies,
        SharedHostRoute? expected, string targetLabel, string? prefill = null, Func<bool>? originCurrent = null)
    {
        var window = Show(source, shown);
        if (window.client != source || window.closed || window.DraftTransitionBusy) return false;

        string? notice = expected == null ? $"无法核对目标 {targetLabel}，请选择 SSH 主机；未执行命令。" : null;
        var requested = window.ReadDraftPosition() with { Mode = 0, Local = false, Host = expected?.Host.Name, Capture = null };
        if (proxies != null && expected != null &&
            !expected.Matches(shown, proxies))
        {
            requested = requested with { Host = null };
            notice = $"目标 {targetLabel} 的连接配置已变化，请重新选择；未执行命令。";
        }
        if (notice != null) prefill = null;
        bool mapped = expected != null && requested.Host != null;
        // Refuse a stale request rather than replacing a newer directory read with its snapshot.
        int revision = window.directoryRevision;
        bool changed = mapped && window.SingleTarget.SelectedItem as string == expected!.Host.Name &&
            (window.SelectedRoute(expected.Host.Name) is not { } previous || !previous.Matches(shown, proxies ?? []));
        return await window.ChangeDraft(requested, prefill, notice,
            () => originCurrent?.Invoke() != false &&
                (!mapped || revision == window.directoryRevision || expected!.Matches(window.hosts, window.routeProxies)),
            proxies == null ? null : () =>
            {
                if (revision != window.directoryRevision) return;
                window.proxyGeneration++;
                window.RefreshHosts(shown, proxies);
            }, changed, mapped ? $"{targetLabel} · {expected!.Address}" : targetLabel);
    }

    private int directoryRevision;

    internal static async Task<bool> PrefillTopologyHost(DaemonClient source, HostEntry[] hosts, HostProxy[] proxies, string alias) =>
        await OpenSshDraft(source, hosts, proxies, SharedHostRoute.Create(alias, hosts, proxies), alias);

    internal async Task<bool> PrefillTerminal(DaemonClient source, string id, string? command, Func<bool> current)
    {
        if (closed || client != source || DraftTransitionBusy || !current()) return false;
        var original = ReadDraftPosition();
        var input = ReadDraftInput();
        try
        {
            using var budget = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            await source.VerifyTerminalWorkspace(budget.Token);
            var catalog = await source.LocalEnvironments(budget.Token);
            await source.VerifyTerminalWorkspace(budget.Token);
            if (closed || !current() || original != ReadDraftPosition() || input != ReadDraftInput() ||
                catalog.Count(row => row.Id == id) != 1 || !catalog.Any(row => row.Id == id && row.Valid && row.Available != false))
                return false;
            var requested = original with { Mode = 0, Local = true, Host = null, Environment = id, Capture = null };
            return await ChangeDraft(requested, command, destinationCurrent: current, updateDirectory: () =>
            {
                catalogGeneration++;
                LocalTarget.ItemsSource = catalog;
            });
        }
        catch (Exception e)
        {
            if (!closed && current()) ResultStatus.Text = $"无法核对本机环境 {id} · {e.Message}";
            return false;
        }
    }

    internal async Task<bool> PrefillAudit(string? target, string command, bool ambiguous = false, Func<bool>? current = null)
    {
        if (closed || DraftTransitionBusy) return false;
        string id = target?.Trim() ?? "";
        bool local = ExecutionModel.IsLocal(id);
        int revision = previewGeneration;
        LocalEnvironment[]? catalog = null;
        if (local && client.Supports("local-environments.list"))
        {
            try { catalog = await client.ExecutionEnvironments(CancellationToken.None); }
            catch (Exception) { catalog = []; }
            if (closed || DraftTransitionBusy || revision != previewGeneration) return false;
        }
        bool mapped = !ambiguous && (local
            ? catalog?.Any(item => item.Id == id && item.Valid) ?? id == "local"
            : hosts.Any(host => host.Name == id));
        var requested = ReadDraftPosition() with { Mode = 0, Local = local,
            Host = mapped && !local ? id : null, Environment = mapped && local ? id : null, Capture = null };
        return await ChangeDraft(requested, command, mapped ? null :
            $"审计目标「{id}」来源不明或已失效，请重新选择，未执行命令。", destinationCurrent: current,
            updateDirectory: catalog == null ? null : () =>
            {
                catalogGeneration++;
                LocalTarget.ItemsSource = catalog;
            });
    }

    internal bool NavigatePingView()
    {
        if (closed || DraftTransitionBusy) return false;
        applyingDraft = true;
        try { ModeTabs.SelectedIndex = 2; }
        finally { applyingDraft = false; }
        UpdateMode();
        return true;
    }

    internal Task<bool> NavigateFromPalette(string destination)
    {
        if (closed || DraftTransitionBusy) return Task.FromResult(false);
        var position = ReadDraftPosition();
        var requested = destination switch
        {
            "open-execution-single" => position with { Mode = 0, Local = false, Capture = null },
            "open-execution-local" => position with { Mode = 0, Local = true, Capture = null },
            "open-execution-batch" => position with { Mode = 1 },
            _ => position
        };
        return ChangeDraft(requested);
    }
}
