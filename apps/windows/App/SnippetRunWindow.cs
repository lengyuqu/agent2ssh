using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace Agent2SSHNative;

/// <summary>
/// Non-modal parameterised snippet run window (F09). Preview binds the current host, parameters,
/// force flag and daemon-authoritative snippet definition; execution re-verifies the frozen
/// route and sends that same definition as `expected_snippet`. Any input change, a 409 or an
/// uncertain reply consumes the preview and never resends automatically.
/// </summary>
internal sealed class SnippetRunWindow : Window
{
    private static SnippetRunWindow? open;
    private readonly DaemonClient client;
    private readonly HostEntry[] hosts;
    private readonly HostProxy[] proxies;
    private readonly Snippet snippet;
    private readonly ComboBox hostBox = new() { MinWidth = 260 };
    private readonly CheckBox forceBox = new() { Content = "强制（force）" };
    private readonly Dictionary<string, SnippetTextField> parameterInputs = new(StringComparer.Ordinal);
    private readonly SnippetPreviewState preview = new();
    private readonly TextBox previewBox = new()
    {
        IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
        FontFamily = new FontFamily("Cascadia Mono"), FontSize = 12, MinHeight = 64, MaxHeight = 124
    };
    private readonly TextBox resultBox = new()
    {
        IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
        FontFamily = new FontFamily("Cascadia Mono"), FontSize = 11
    };
    private readonly TextBlock statusText = new() { TextWrapping = TextWrapping.Wrap, Foreground = Brush(185, 199, 217, 255) };
    private readonly Button previewButton = new() { Content = "预览" };
    private readonly Button runButton = new() { Content = "执行" };
    private readonly Button closeButton = new() { Content = "关闭" };
    private readonly Button checkedButton = new() { Content = "我已核对结果", Visibility = Visibility.Collapsed };
    private bool busy, closed, executingRun, submissionSent, previewingRun, allowClose, closePromptActive;
    private bool daemonChanged;
    private SnippetRunInput initialInput = null!;
    private Guid? lastRunId;
    private string? pendingTarget;
    private static readonly Dictionary<(string Instance, string Name), string> UnconfirmedRuns = [];
    internal static SnippetRunWindow? Open => open;
    internal static string? RecoverableSnippetFor(string identityKey) =>
        UnconfirmedRuns.Keys.FirstOrDefault(key => key.Instance == identityKey).Name;

    private (string Instance, string Name) RecoveryKey => (client.IdentityKey, snippet.Name);
    private bool UnconfirmedExecution => UnconfirmedRuns.ContainsKey(RecoveryKey);
    internal bool HasDraft => !initialInput.Matches(CurrentInput());

    internal static void Show(DaemonClient client, HostEntry[] hosts, HostProxy[] proxies, Snippet snippet, string? selectedHost)
    {
        if (open is { } existing)
        {
            if (existing.busy || existing.UnconfirmedExecution || existing.HasDraft)
            {
                existing.Activate();
                existing.SetStatus(existing.UnconfirmedExecution
                    ? existing.UnknownNotice()
                    : existing.busy ? "当前请求仍在等待结果。" : "当前参数草稿仍保留。请先完成操作或关闭窗口。");
                return;
            }
            existing.allowClose = true;
            existing.Close();
            if (ReferenceEquals(open, existing)) open = null;
        }
        var window = new SnippetRunWindow(client, hosts, proxies, snippet, selectedHost);
        open = window;
        window.Activate();
    }

    internal static void InvalidateForDaemonChange()
    {
        if (open is not { } existing) return;
        existing.daemonChanged = true;
        existing.InvalidatePreview(existing.UnconfirmedExecution
            ? existing.UnknownNotice()
            : "本地 daemon 连接已变化，请关闭后从新实例打开片段。");
        // Keep the bound request and any edited inputs visible across a daemon switch.
        if (existing.HasDraft || existing.busy || existing.UnconfirmedExecution) return;
        existing.allowClose = true;
        existing.Close();
    }

    internal SnippetRunLifecycle LifecycleSnapshot =>
        new(executingRun && submissionSent, UnconfirmedExecution, previewingRun, snippet.Name,
            lastRunId, pendingTarget ?? hostBox.SelectedItem as string);

    private static SolidColorBrush Brush(byte r, byte g, byte b, byte a) => new(Windows.UI.Color.FromArgb(a, r, g, b));

    private SnippetRunWindow(DaemonClient client, HostEntry[] hosts, HostProxy[] proxies, Snippet snippet, string? selectedHost)
    {
        this.client = client;
        this.hosts = hosts;
        this.proxies = proxies;
        this.snippet = snippet;
        Title = $"参数执行 · {snippet.Name} · Agent2SSH";
        ExtendsContentIntoTitleBar = false;
        AppWindow.ResizeClient(new SizeInt32(760, 660));
        var root = new Grid { Background = Brush(21, 25, 34, 255), Padding = new Thickness(16), RowSpacing = 10 };
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var body = new StackPanel { Spacing = 10 };
        var scroll = new ScrollViewer { Content = body, Padding = new Thickness(0, 0, 10, 0) };
        Grid.SetRow(scroll, 1);
        root.Children.Add(scroll);

        var heading = new StackPanel { Spacing = 4 };
        heading.Children.Add(new TextBlock
        {
            Text = $"参数执行 · {snippet.Name}", FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = Brush(230, 237, 245, 255)
        });
        heading.Children.Add(new TextBlock
        {
            Text = (snippet.Description is { Length: > 0 } description ? description + "\n" : "") +
                (snippet.Params is { Length: > 0 } ? $"该片段有 {snippet.Params.Length} 个参数；先预览绑定，执行只发送一次。" : "该片段没有参数；仍可预览绑定后执行。"),
            Foreground = Brush(164, 180, 205, 255), FontSize = 12, TextWrapping = TextWrapping.Wrap
        });
        root.Children.Add(heading);

        var form = new StackPanel { Spacing = 8 };
        var hostRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        hostRow.Children.Add(new TextBlock { Text = "主机", Foreground = Brush(200, 210, 225, 255), VerticalAlignment = VerticalAlignment.Center });
        hostBox.ItemsSource = hosts.Select(host => host.Name).OrderBy(name => name, StringComparer.Ordinal).ToArray();
        hostBox.SelectedItem = hosts.Any(host => host.Name == selectedHost) ? selectedHost : null;
        AutomationProperties.SetAutomationId(hostBox, "SnippetRunHost");
        AutomationProperties.SetName(hostBox, "运行目标主机");
        hostBox.SelectionChanged += (_, _) => InvalidatePreview("主机已改变，请重新预览。");
        hostRow.Children.Add(hostBox);
        forceBox.IsChecked = false;
        AutomationProperties.SetAutomationId(forceBox, "SnippetRunForce");
        ToolTipService.SetToolTip(forceBox, "默认关闭。不要用它绕过应有人工审批的策略；开启后仍受服务端校验与审计约束。");
        forceBox.Click += (_, _) => InvalidatePreview("强制选项已改变，请重新预览。");
        hostRow.Children.Add(forceBox);
        form.Children.Add(hostRow);
        foreach (var parameter in snippet.Params ?? [])
        {
            var input = new SnippetTextField(parameter.Name + (parameter.Required && parameter.Default == null ? " *" : ""),
                parameter.Default, multiline: true);
            input.Input.PlaceholderText = parameter.Required ? "必填" : "可选";
            AutomationProperties.SetAutomationId(input.Input, $"SnippetRunParam-{parameter.Name}");
            AutomationProperties.SetName(input.Input, $"参数 {parameter.Name}");
            input.Input.TextChanged += (_, _) => InvalidatePreview("参数已改变，请重新预览。");
            parameterInputs[parameter.Name] = input;
            form.Children.Add(input.Input);
            if (parameter.Description is { Length: > 0 } notes)
                form.Children.Add(new TextBlock { Text = notes, TextWrapping = TextWrapping.Wrap });
        }
        body.Children.Add(form);

        var previewPanel = new StackPanel { Spacing = 4 };
        previewPanel.Children.Add(new TextBlock { Text = "预览命令", FontSize = 12, Foreground = Brush(164, 180, 205, 255) });
        AutomationProperties.SetAutomationId(previewBox, "SnippetRunPreview");
        AutomationProperties.SetName(previewBox, "预览命令");
        previewPanel.Children.Add(previewBox);
        body.Children.Add(previewPanel);

        statusText.Text = "先预览绑定当前主机、参数与片段定义，再执行。";
        AutomationProperties.SetAutomationId(statusText, "SnippetRunStatus");
        body.Children.Add(statusText);

        var resultPanel = new StackPanel { Spacing = 4 };
        resultPanel.Children.Add(new TextBlock { Text = "执行结果", FontSize = 12, Foreground = Brush(164, 180, 205, 255) });
        AutomationProperties.SetAutomationId(resultBox, "SnippetRunResult");
        AutomationProperties.SetName(resultBox, "执行结果");
        resultPanel.Children.Add(resultBox);
        body.Children.Add(resultPanel);

        var footer = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        previewButton.Click += async (_, _) => await PreviewRun();
        AutomationProperties.SetAutomationId(previewButton, "SnippetRunPreviewButton");
        runButton.Click += async (_, _) => await ExecuteRun();
        AutomationProperties.SetAutomationId(runButton, "SnippetRunExecute");
        closeButton.Click += async (_, _) => await RequestClose();
        AutomationProperties.SetAutomationId(closeButton, "SnippetRunClose");
        AutomationProperties.SetAutomationId(checkedButton, "SnippetRunAcknowledge");
        checkedButton.Click += (_, _) =>
        {
            if (busy || !UnconfirmedRuns.Remove(RecoveryKey)) return;
            InvalidatePreview(daemonChanged ? "已清除核对提示，请关闭后从新实例打开片段。" : "已清除核对提示。再次执行需重新预览。");
        };
        footer.Children.Add(checkedButton);
        footer.Children.Add(previewButton);
        footer.Children.Add(runButton);
        footer.Children.Add(closeButton);
        Grid.SetRow(footer, 2);
        root.Children.Add(footer);
        Content = root;
        AppWindow.Closing += ProtectSnippetOnClose;
        Closed += (_, _) => { closed = true; if (ReferenceEquals(open, this)) open = null; };
        initialInput = CurrentInput();
        if (UnconfirmedExecution) SetStatus(UnknownNotice());
        UpdateButtons();
    }

    /// <summary>Called only after the parent main window has already completed unified exit confirmation.</summary>
    internal static void ForceCloseForExit()
    {
        if (open is not { } window) return;
        window.allowClose = true;
        window.Close();
        if (ReferenceEquals(open, window)) open = null;
    }

    private async void ProtectSnippetOnClose(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (allowClose || (!busy && !UnconfirmedExecution && !HasDraft)) return;
        args.Cancel = true;
        await RequestClose();
    }

    private async Task RequestClose()
    {
        if (closePromptActive) return;
        if (!busy && !UnconfirmedExecution && !HasDraft)
        {
            allowClose = true;
            Close();
            return;
        }
        if (busy)
        {
            SetStatus(submissionSent
                ? "执行请求仍在途；如需审批，请回主窗口处理后查看结果。"
                : "正在核对预览或目标，请等待请求完成。");
            return;
        }
        closePromptActive = true;
        try
        {
            bool awaitingResult = UnconfirmedExecution;
            var dialog = new ContentDialog
            {
                XamlRoot = Content.XamlRoot,
                Title = awaitingResult ? "片段执行结果尚未确认" : "放弃参数草稿？",
                Content = awaitingResult
                    ? $"片段「{snippet.Name}」可能已在 {pendingTarget ?? UnconfirmedRuns.GetValueOrDefault(RecoveryKey)} 执行。关闭窗口后仍可核对主机和审计；请求不会自动重发。"
                    : "关闭后会丢失本次输入的参数和目标。",
                PrimaryButtonText = awaitingResult ? "仍然关闭" : "放弃草稿",
                CloseButtonText = "继续查看",
                DefaultButton = ContentDialogButton.Close
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            allowClose = true;
            Close();
        }
        finally { closePromptActive = false; }
    }

    private SnippetRunInput CurrentInput()
    {
        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var (name, field) in parameterInputs)
        {
            // A blank optional field without a default intentionally substitutes the empty
            // string. Required fields without a default are rejected before preview below.
            values[name] = field.Value ?? "";
        }
        return new(hostBox.SelectedItem as string ?? "", values, forceBox.IsChecked == true);
    }

    private string UnknownNotice() =>
        $"执行结果待确认 · 「{snippet.Name}」可能已在 {UnconfirmedRuns.GetValueOrDefault(RecoveryKey)} 生效。请核对主机与审计；不会自动重发。";

    private void InvalidatePreview(string? notice = null)
    {
        preview.Clear();
        previewBox.Text = "";
        AutomationProperties.SetHelpText(previewBox, "");
        if (notice != null) SetStatus(notice);
        UpdateButtons();
    }

    private void SetStatus(string text)
    {
        statusText.Text = text;
        AutomationProperties.SetHelpText(statusText, text);
    }

    private void UpdateButtons()
    {
        var input = CurrentInput();
        var route = SharedHostRoute.Create(input.Host, hosts, proxies);
        string? missing = SnippetModel.RequiredMissing(snippet, input.Parameters);
        bool editable = !busy && !daemonChanged && !UnconfirmedExecution;
        hostBox.IsEnabled = editable;
        forceBox.IsEnabled = editable;
        foreach (var field in parameterInputs.Values) field.Input.IsEnabled = editable;
        previewButton.IsEnabled = editable && route != null && missing == null;
        runButton.IsEnabled = previewButton.IsEnabled && preview.Matches(input);
        checkedButton.Visibility = UnconfirmedExecution ? Visibility.Visible : Visibility.Collapsed;
        checkedButton.IsEnabled = !busy;
        if (editable)
        {
            if (missing != null) SetStatus(missing);
            else if (input.Host.Length == 0) SetStatus("请选择目标主机");
            else if (route == null) SetStatus("主机或跳板/代理配置无法解析，无法预览。");
        }
    }

    private async Task<bool> IsCurrentRoute(SharedHostRoute route)
    {
        var currentHosts = await client.Hosts(CancellationToken.None);
        var currentProxies = route.Proxies.Length > 0 ? await client.Proxies(CancellationToken.None) : [];
        return !daemonChanged && !closed && route.Matches(currentHosts, currentProxies);
    }

    private async Task PreviewRun()
    {
        if (!previewButton.IsEnabled || busy || closed || daemonChanged || UnconfirmedExecution) return;
        var input = CurrentInput();
        var route = SharedHostRoute.Create(input.Host, hosts, proxies);
        if (route == null) return;
        busy = previewingRun = true;
        InvalidatePreview("正在预览…");
        try
        {
            var resolution = await client.PreviewSnippetRun(snippet, input.Host, input.Parameters, snippet, input.Force, CancellationToken.None);
            if (!await IsCurrentRoute(route))
            {
                if (!closed) SetStatus("主机、跳板或代理配置已变化，请关闭后重新选择目标。");
                return;
            }
            if (!input.Matches(CurrentInput()))
            {
                SetStatus("预览期间输入已变化，请重新预览。");
                return;
            }
            preview.Bind(new(input, route, resolution.Snippet));
            previewBox.Text = resolution.Command;
            AutomationProperties.SetHelpText(previewBox, resolution.Command);
            SetStatus($"已绑定「{route.Host.Name}」 · {route.Address}。本次预览可提交一次。");
        }
        catch (HttpRequestException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
        {
            if (!closed) SetStatus("片段定义已变化，请关闭窗口并刷新片段。");
        }
        catch (Exception ex)
        {
            if (!closed) SetStatus($"预览失败 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            busy = previewingRun = false;
            if (!closed) UpdateButtons();
        }
    }

    private async Task ExecuteRun()
    {
        if (!runButton.IsEnabled || busy || closed || daemonChanged || UnconfirmedExecution) return;
        if (preview.Take(CurrentInput()) is not { } binding) return;
        var input = binding.Input;
        busy = executingRun = true;
        pendingTarget = input.Host;
        resultBox.Text = "";
        AutomationProperties.SetHelpText(resultBox, "");
        InvalidatePreview("正在核对目标并提交…");
        try
        {
            if (!await IsCurrentRoute(binding.Route))
            {
                if (!closed) SetStatus("主机、跳板或代理配置已变化，未执行；请关闭后重新选择目标并预览。");
                return;
            }
            submissionSent = true;
            initialInput = input;
            SetStatus("已提交。等待 daemon 返回结果，若需审批可在主窗口处理。");
            var response = await client.RunSnippet(snippet, input.Host, input.Parameters, binding.Definition, input.Force, CancellationToken.None);
            lastRunId = response.RunId;
            UnconfirmedRuns.Remove(RecoveryKey);
            if (closed) return;
            resultBox.Text = RenderResponse(response);
            AutomationProperties.SetHelpText(resultBox, resultBox.Text);
            SetStatus($"已收到运行结果 · 运行 ID {response.RunId:D} · 需重新预览才能再次执行。");
        }
        catch (HttpRequestException ex) when (ex.StatusCode.HasValue)
        {
            UnconfirmedRuns.Remove(RecoveryKey);
            if (!closed) SetStatus(ex.StatusCode == HttpStatusCode.Conflict
                ? $"预览已失效 · {SharedCoreModel.ErrorText(ex)}。请关闭窗口并刷新片段与主机。"
                : $"片段执行被 daemon 拒绝 · {SharedCoreModel.ErrorText(ex)}");
        }
        catch (Exception ex)
        {
            if (submissionSent) UnconfirmedRuns[RecoveryKey] = input.Host;
            if (!closed) SetStatus(UnconfirmedExecution
                ? UnknownNotice()
                : $"未提交执行 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            busy = executingRun = submissionSent = false;
            pendingTarget = null;
            if (!closed) UpdateButtons();
        }
    }

    private static string RenderResponse(SnippetRunResponse response)
    {
        var lines = new List<string> { $"运行 ID {response.RunId:D}" };
        var batch = response.Result;
        lines.Add($"{batch.TotalHosts} 台 · 成功 {batch.Successful} · 失败 {batch.Failed}" +
            (batch.Skipped > 0 ? $" · 跳过 {batch.Skipped}" : "") +
            (batch.StoppedEarly ? " · 提前停止" : "") + $" · {batch.TotalDurationMs} ms");
        foreach (var row in batch.Results)
        {
            lines.Add("");
            if (row.Result is { } result)
            {
                lines.Add($"{row.Host} · 退出码 {result.ExitCode?.ToString() ?? "未知"} · {result.DurationMs} ms" +
                    (result.Truncated ? $" · 输出已截断（丢弃 {result.DroppedBytes} B）" : ""));
                if (!string.IsNullOrEmpty(result.Stdout)) lines.Add(result.Stdout);
                if (!string.IsNullOrEmpty(result.Stderr)) lines.Add("stderr:\n" + result.Stderr);
                if (row.Error != null || row.ErrorDetails != null) lines.Add(ExecutionModel.FailureDetail(row));
            }
            else
            {
                lines.Add($"{row.Host} · 未返回结果");
                string detail = ExecutionModel.FailureDetail(row);
                if (!string.IsNullOrEmpty(detail)) lines.Add(detail);
            }
        }
        return string.Join("\n", lines);
    }
}
