using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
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
    private readonly Dictionary<string, TextBox> parameterInputs = new(StringComparer.Ordinal);
    private readonly TextBox previewBox = new()
    {
        IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
        FontFamily = new FontFamily("Cascadia Mono"), FontSize = 12, MinHeight = 64, MaxHeight = 150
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
    private SharedHostRoute? previewRoute;
    private string? previewKey;
    private Snippet? previewExpected;
    private bool busy, closed, executingRun, submissionSent, previewingRun, unconfirmedExecution, allowClose, closePromptActive;
    private Guid? lastRunId;
    private static Guid? lastKnownRunId;
    private static string? unconfirmedSnippetName, unconfirmedTarget, unconfirmedInstance;
    internal static SnippetRunWindow? Open => open;
    internal static string? RecoverableSnippetFor(string identityKey) =>
        identityKey.Length > 0 && unconfirmedInstance == identityKey ? unconfirmedSnippetName : null;

    internal static void Show(DaemonClient client, HostEntry[] hosts, HostProxy[] proxies, Snippet snippet, string? selectedHost)
    {
        if (open is { } existing)
        {
            // Never overwrite a window whose execution/preview is in flight or outcome is unknown.
            if (existing.executingRun || existing.previewingRun || existing.unconfirmedExecution)
            {
                existing.Activate();
                existing.SetStatus(existing.unconfirmedExecution
                    ? "当前窗口有尚未确认的执行结果；请先核对主机/审计并关闭本窗口后再发起新执行。"
                    : "当前窗口正在预览或执行中，请等待完成后操作；未覆盖原窗口。");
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

    internal static void CloseIfOpen()
    {
        var existing = open;
        open = null;
        if (existing != null) existing.allowClose = true;
        existing?.Close();
    }

    internal SnippetRunLifecycle LifecycleSnapshot =>
        new(executingRun && submissionSent, unconfirmedExecution, previewingRun, snippet.Name,
            lastRunId ?? lastKnownRunId, hostBox.SelectedItem as string ?? unconfirmedTarget);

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
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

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
        hostBox.SelectedItem = hosts.Any(host => host.Name == selectedHost) ? selectedHost : hosts.FirstOrDefault()?.Name;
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
            var input = new TextBox
            {
                Header = parameter.Name + (parameter.Required && parameter.Default == null ? " *" : "") +
                    (string.IsNullOrEmpty(parameter.Description) ? "" : $" · {parameter.Description}"),
                Text = parameter.Default ?? "",
                PlaceholderText = parameter.Required ? "必填" : "可选"
            };
            AutomationProperties.SetAutomationId(input, $"SnippetRunParam-{parameter.Name}");
            AutomationProperties.SetName(input, $"参数 {parameter.Name}");
            input.TextChanged += (_, _) => InvalidatePreview("参数已改变，请重新预览。");
            parameterInputs[parameter.Name] = input;
            form.Children.Add(input);
        }
        Grid.SetRow(form, 1);
        root.Children.Add(form);

        var previewPanel = new StackPanel { Spacing = 4 };
        previewPanel.Children.Add(new TextBlock { Text = "预览命令", FontSize = 12, Foreground = Brush(164, 180, 205, 255) });
        AutomationProperties.SetAutomationId(previewBox, "SnippetRunPreview");
        AutomationProperties.SetName(previewBox, "预览命令");
        previewPanel.Children.Add(previewBox);
        Grid.SetRow(previewPanel, 2);
        root.Children.Add(previewPanel);

        statusText.Text = "先预览绑定当前主机、参数与片段定义，再执行。";
        AutomationProperties.SetAutomationId(statusText, "SnippetRunStatus");
        Grid.SetRow(statusText, 3);
        root.Children.Add(statusText);

        var resultPanel = new StackPanel { Spacing = 4 };
        resultPanel.Children.Add(new TextBlock { Text = "执行结果", FontSize = 12, Foreground = Brush(164, 180, 205, 255) });
        AutomationProperties.SetAutomationId(resultBox, "SnippetRunResult");
        AutomationProperties.SetName(resultBox, "执行结果");
        resultPanel.Children.Add(new ScrollViewer { Content = resultBox });
        Grid.SetRow(resultPanel, 4);
        root.Children.Add(resultPanel);

        var footer = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        previewButton.Click += async (_, _) => await PreviewRun();
        AutomationProperties.SetAutomationId(previewButton, "SnippetRunPreviewButton");
        runButton.Click += async (_, _) => await ExecuteRun();
        AutomationProperties.SetAutomationId(runButton, "SnippetRunExecute");
        closeButton.Click += (_, _) => Close();
        AutomationProperties.SetAutomationId(closeButton, "SnippetRunClose");
        footer.Children.Add(previewButton);
        footer.Children.Add(runButton);
        footer.Children.Add(closeButton);
        Grid.SetRow(footer, 5);
        root.Children.Add(footer);
        Content = root;
        AppWindow.Closing += ProtectSnippetOnClose;
        Closed += (_, _) => { closed = true; if (ReferenceEquals(open, this)) open = null; };
        if (unconfirmedInstance == client.IdentityKey && unconfirmedSnippetName == snippet.Name)
        {
            unconfirmedExecution = true;
            SetStatus($"上次执行结果未确认（片段「{snippet.Name}」可能已在 {unconfirmedTarget} 生效）；不会自动重发，请先核对主机与审计。");
        }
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
        if (allowClose || (!(executingRun && submissionSent) && !unconfirmedExecution)) return;
        args.Cancel = true;
        if (closePromptActive) return;
        closePromptActive = true;
        try
        {
            var dialog = new ContentDialog
            {
                XamlRoot = Content.XamlRoot,
                Title = "片段执行结果尚未确认",
                Content = $"片段「{snippet.Name}」可能已发送并在 {hostBox.SelectedItem as string} 执行。关闭窗口不会中止远端已下发的命令；不会自动重发，重开窗口会保留核对提示。" +
                    (lastRunId is { } runId ? $"最近一次运行 ID：{runId:D}。" : ""),
                PrimaryButtonText = "仍然关闭",
                CloseButtonText = "继续查看",
                DefaultButton = ContentDialogButton.Close
            };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
            allowClose = true;
            Close();
        }
        finally { closePromptActive = false; }
    }

    private Dictionary<string, string> CurrentParams()
    {
        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var (name, input) in parameterInputs) values[name] = input.Text;
        return values;
    }

    private string CurrentKey(string host, IReadOnlyDictionary<string, string> values) =>
        host + "\u001e" + (forceBox.IsChecked == true ? "1" : "0") + "\u001e" +
        string.Join("\u001f", values.OrderBy(pair => pair.Key, StringComparer.Ordinal)
            .Select(pair => pair.Key + "\u001d" + pair.Value));

    private void InvalidatePreview(string? notice = null)
    {
        previewRoute = null;
        previewKey = null;
        previewExpected = null;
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
        string host = hostBox.SelectedItem as string ?? "";
        var values = CurrentParams();
        var route = host.Length == 0 ? null : SharedHostRoute.Create(host, hosts, proxies);
        string? missing = SnippetModel.RequiredMissing(snippet, values);
        bool inputValid = route != null && missing == null;
        bool current = previewExpected != null && previewRoute != null && previewKey == CurrentKey(host, values);
        previewButton.IsEnabled = !busy && inputValid;
        runButton.IsEnabled = !busy && inputValid && current;
        closeButton.IsEnabled = !closePromptActive;
        if (!busy)
        {
            if (missing != null) SetStatus(missing);
            else if (host.Length == 0) SetStatus("请选择目标主机");
            else if (route == null) SetStatus("主机或跳板/代理配置无法解析，无法预览。");
            else if (!current && string.IsNullOrEmpty(statusText.Text)) SetStatus("先预览绑定当前参数与主机，再执行。");
        }
    }

    private async Task PreviewRun()
    {
        if (busy || closed) return;
        string host = hostBox.SelectedItem as string ?? "";
        var values = CurrentParams();
        bool force = forceBox.IsChecked == true;
        var route = SharedHostRoute.Create(host, hosts, proxies);
        if (route == null) { SetStatus("主机或跳板/代理配置无法解析，无法预览。"); return; }
        string key = CurrentKey(host, values);
        busy = true;
        previewingRun = true;
        InvalidatePreview();
        SetStatus("正在预览…");
        UpdateButtons();
        try
        {
            var resolution = await client.PreviewSnippetRun(snippet, host, values, snippet, force, CancellationToken.None);
            if (closed || previewButton == null) return;
            if (CurrentKey(hostBox.SelectedItem as string ?? "", CurrentParams()) != key || (forceBox.IsChecked == true) != force)
            {
                SetStatus("预览期间输入已变化，结果已丢弃；请重新预览。");
                return;
            }
            var currentHosts = await client.Hosts(CancellationToken.None);
            var currentProxies = route.Proxies.Length > 0 ? await client.Proxies(CancellationToken.None) : [];
            if (closed) return;
            if (!route.Matches(currentHosts, currentProxies))
            {
                SetStatus("主机、跳板或代理配置已变化，请重新选择目标后再预览。");
                return;
            }
            previewRoute = route;
            previewKey = key;
            previewExpected = resolution.Snippet;
            previewBox.Text = resolution.Command;
            AutomationProperties.SetHelpText(previewBox, resolution.Command);
            SetStatus("已绑定预览；执行只提交一次，完成后需要重新预览。");
        }
        catch (Exception ex)
        {
            if (!closed) SetStatus($"预览失败 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            busy = false;
            previewingRun = false;
            if (!closed) UpdateButtons();
        }
    }

    private async Task ExecuteRun()
    {
        if (busy || closed) return;
        string host = hostBox.SelectedItem as string ?? "";
        var values = CurrentParams();
        bool force = forceBox.IsChecked == true;
        if (previewExpected is not { } expected || previewRoute is not { } route ||
            previewKey != CurrentKey(host, values)) return;
        // Consume the preview before sending: a second click cannot execute the same preview again.
        previewRoute = null;
        previewKey = null;
        previewExpected = null;
        busy = true;
        executingRun = true;
        submissionSent = false;
        unconfirmedExecution = false;
        SetStatus("正在执行…");
        UpdateButtons();
        try
        {
            await client.Verify(CancellationToken.None);
            var currentHosts = await client.Hosts(CancellationToken.None);
            var currentProxies = route.Proxies.Length > 0 ? await client.Proxies(CancellationToken.None) : [];
            if (!route.Matches(currentHosts, currentProxies))
            {
                SetStatus("主机、跳板或代理配置已变化，未执行；请重新选择目标并预览。");
                return;
            }
            if (closed) return;
            submissionSent = true;
            var response = await client.RunSnippet(snippet, host, values, expected, force, CancellationToken.None);
            lastRunId = response.RunId;
            lastKnownRunId = response.RunId;
            unconfirmedExecution = false;
            if (unconfirmedSnippetName == snippet.Name && unconfirmedInstance == client.IdentityKey)
            { unconfirmedSnippetName = null; unconfirmedTarget = null; unconfirmedInstance = null; }
            if (closed) return;
            resultBox.Text = RenderResponse(response);
            AutomationProperties.SetHelpText(resultBox, resultBox.Text);
            SetStatus($"已执行 · 运行 ID {response.RunId:D} · 需重新预览后才能再次执行。");
        }
        catch (ManagementResultUnknownException)
        {
            if (submissionSent)
            {
                unconfirmedExecution = true;
                unconfirmedSnippetName = snippet.Name;
                unconfirmedTarget = host;
                unconfirmedInstance = client.IdentityKey;
            }
            if (!closed) SetStatus($"执行结果待确认；请求可能已发送并生效，不会自动重发，请先核对主机与审计状态。" +
                (lastRunId is { } prior ? $"最近一次已确认运行 ID：{prior:D}。" : ""));
        }
        catch (HttpRequestException ex) when (ex.StatusCode.HasValue)
        {
            unconfirmedExecution = false;
            if (unconfirmedSnippetName == snippet.Name && unconfirmedInstance == client.IdentityKey)
            { unconfirmedSnippetName = null; unconfirmedTarget = null; unconfirmedInstance = null; }
            if (!closed) SetStatus(ex.StatusCode == HttpStatusCode.Conflict
                ? $"片段定义可能已变化或运行被拒绝（409）· {SharedCoreModel.ErrorText(ex)}；未执行，请刷新片段并重新预览。"
                : $"片段执行被 daemon 拒绝 · {SharedCoreModel.ErrorText(ex)}；未显示为成功。");
        }
        catch (Exception ex)
        {
            if (submissionSent)
            {
                unconfirmedExecution = true;
                unconfirmedSnippetName = snippet.Name;
                unconfirmedTarget = host;
                unconfirmedInstance = client.IdentityKey;
            }
            if (!closed) SetStatus($"执行失败且结果可能未确认 · {SharedCoreModel.ErrorText(ex)}；不会自动重发，请先核对。");
        }
        finally
        {
            busy = false;
            executingRun = false;
            submissionSent = false;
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
