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
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace Agent2SSHNative;

/// <summary>
/// Parameterised snippet preview and execution. The window stays non-modal while the daemon
/// waits for approvals. One submission consumes the preview for its ordered target set.
/// </summary>
internal sealed class SnippetRunWindow : Window
{
    private static SnippetRunWindow? open;
    private readonly DaemonClient client;
    private readonly SnippetServiceBinding service;
    private readonly SnippetInventory inventory;
    private readonly HostGroup[] groups;
    private readonly Snippet snippet;
    private readonly ComboBox hostBox = new() { MinWidth = 200, PlaceholderText = "选择目标主机" };
    private readonly TextBlock targetScope = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap,
        Foreground = UiTheme.Text2Brush };
    private readonly CheckBox forceBox = new() { Content = "使用 force" };
    private readonly CheckBox multiBox = new() { Content = "多主机" };
    private readonly StackPanel targetPanel = new() { Spacing = 6 };
    private readonly TextBox searchBox = new() { PlaceholderText = "搜索主机、地址、分组或标签" };
    private readonly ComboBox groupBox = new() { Header = "分组", MinWidth = 150 };
    private readonly ComboBox tagBox = new() { Header = "标签", MinWidth = 150 };
    private readonly Button selectVisible = new() { Content = "全选筛选结果" };
    private readonly Button clearSelection = new() { Content = "清空选择" };
    private readonly TextBlock selectionSummary = new();
    private readonly StackPanel hostRows = new();
    private readonly StackPanel retryRows = new();
    private readonly HashSet<string> multiSelection = new(StringComparer.Ordinal);
    private readonly HashSet<string> retrySelection = new(StringComparer.Ordinal);
    private readonly Dictionary<string, SnippetHostOutcome> outcomes = new(StringComparer.Ordinal);
    private readonly Dictionary<string, ExpectedExecRoute> attemptedRoutes = new(StringComparer.Ordinal);
    private sealed record Filter(string? Id, string Label)
    {
        public override string ToString() => Label;
    }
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
    private readonly TextBlock statusText = new() { TextWrapping = TextWrapping.Wrap, Foreground = UiTheme.Text2Brush };
    private readonly Button previewButton = new() { Content = "预览" };
    private readonly Button runButton = new() { Content = "执行" };
    private readonly Button closeButton = new() { Content = "关闭" };
    private readonly Button checkedButton = new() { Content = "我已核对结果", Visibility = Visibility.Collapsed };
    private bool busy, executingRun, previewingRun, allowClose, closePromptActive, confirming;
    private volatile bool closed, submissionSent, daemonChanged;
    private SnippetRunInput initialInput = null!;
    private bool initialMulti;
    private Guid? lastRunId;
    private string? pendingTarget;
    private static readonly Dictionary<(string Instance, string? Alias, string Name), string> UnconfirmedRuns = [];
    internal static SnippetRunWindow? Open => open;
    internal static string? RecoverableSnippetFor(string identityKey) =>
        UnconfirmedRuns.Keys.FirstOrDefault(key => key.Instance == identityKey).Name;

    private (string Instance, string? Alias, string Name) RecoveryKey => (client.IdentityKey, service.Alias, snippet.Name);
    private bool UnconfirmedExecution => UnconfirmedRuns.ContainsKey(RecoveryKey);
    private bool Multi => multiBox.IsChecked == true;
    private bool IsRetry => attemptedRoutes.Count > 0;
    internal bool HasDraft => !IsRetry && (initialMulti != Multi || !initialInput.Matches(CurrentInput()));

    internal static string? Show(DaemonClient client, SnippetServiceBinding service, SnippetInventory inventory,
        HostGroup[] groups, Snippet snippet, string? selectedHost, bool multi)
    {
        if (open is { } existing)
        {
            if (existing.busy || existing.confirming || existing.UnconfirmedExecution || existing.HasDraft)
            {
                existing.Activate();
                string reason = existing.UnconfirmedExecution
                    ? existing.UnknownNotice()
                    : existing.busy || existing.confirming ? "当前请求仍在等待结果。" : "当前参数草稿仍保留。请先完成操作或关闭窗口。";
                existing.SetStatus(reason);
                return reason;
            }
            existing.allowClose = true;
            existing.Close();
            if (ReferenceEquals(open, existing)) open = null;
        }
        var window = new SnippetRunWindow(client, service, inventory, groups, snippet, selectedHost, multi);
        open = window;
        window.Activate();
        return null;
    }

    internal static void InvalidateForDaemonChange()
    {
        if (open is not { } existing) return;
        existing.daemonChanged = true;
        existing.InvalidatePreview(existing.UnconfirmedExecution
            ? existing.UnknownNotice()
            : "daemon 连接已变化，请关闭窗口并重新选择服务。");
        // Keep the bound request and any edited inputs visible across a daemon switch.
        if (existing.HasDraft || existing.busy || existing.confirming || existing.UnconfirmedExecution) return;
        existing.allowClose = true;
        existing.Close();
    }

    internal SnippetRunLifecycle LifecycleSnapshot =>
        new(executingRun && submissionSent, UnconfirmedExecution, previewingRun, snippet.Name,
            lastRunId, pendingTarget ?? hostBox.SelectedItem as string);


    private SnippetRunWindow(DaemonClient client, SnippetServiceBinding service, SnippetInventory inventory,
        HostGroup[] groups, Snippet snippet, string? selectedHost, bool multi)
    {
        this.client = client;
        this.service = service;
        this.inventory = inventory;
        this.groups = groups;
        this.snippet = snippet;
        Title = $"参数执行 · {snippet.Name} · Agent2SSH";
        ExtendsContentIntoTitleBar = false;
        AppWindow.ResizeClient(new SizeInt32(760, 660));
        var root = new Grid { Background = UiTheme.Canvas1Brush, Padding = new Thickness(16), RowSpacing = 10 };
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
            Foreground = UiTheme.Text1Brush
        });
        heading.Children.Add(new TextBlock
        {
            Text = service.Label + (snippet.Description is { Length: > 0 } description ? "\n" + description : ""),
            Foreground = UiTheme.Text2Brush, FontSize = 12, TextWrapping = TextWrapping.Wrap
        });
        root.Children.Add(heading);

        var form = new StackPanel { Spacing = 8 };
        var hostRow = new ActionRow();
        hostRow.Children.Add(new TextBlock { Text = "主机", Foreground = UiTheme.Text2Brush, VerticalAlignment = VerticalAlignment.Center });
        hostBox.ItemsSource = inventory.Hosts.Select(host => host.Name).OrderBy(name => name, StringComparer.Ordinal).ToArray();
        hostBox.SelectedItem = inventory.Hosts.Any(host => host.Name == selectedHost) ? selectedHost : null;
        AutomationProperties.SetAutomationId(hostBox, "SnippetRunHost");
        AutomationProperties.SetName(hostBox, "运行目标主机");
        hostBox.SelectionChanged += (_, _) => InvalidatePreview("主机已改变，请重新预览。");
        hostRow.Children.Add(hostBox);
        multiBox.Visibility = service.BoundRoutes ? Visibility.Visible : Visibility.Collapsed;
        multiBox.IsChecked = multi && service.BoundRoutes;
        if (selectedHost != null && inventory.Hosts.Any(host => host.Name == selectedHost))
            multiSelection.Add(selectedHost);
        AutomationProperties.SetAutomationId(multiBox, "SnippetRunMulti");
        void ChangeMode(object _, RoutedEventArgs args)
        {
            if (Multi && multiSelection.Count == 0 && hostBox.SelectedItem is string alias) multiSelection.Add(alias);
            RefreshTargets();
            InvalidatePreview("目标模式已改变，请重新预览。");
        }
        multiBox.Checked += ChangeMode;
        multiBox.Unchecked += ChangeMode;
        hostRow.Children.Add(multiBox);
        forceBox.IsChecked = false;
        forceBox.Visibility = service.Remote == null ? Visibility.Visible : Visibility.Collapsed;
        AutomationProperties.SetAutomationId(forceBox, "SnippetRunForce");
        ToolTipService.SetToolTip(forceBox, ExecutionModel.ForceHelp);
        AutomationProperties.SetHelpText(forceBox, ExecutionModel.ForceHelp);
        forceBox.Checked += (_, _) => InvalidatePreview("force 选项已改变，请重新预览。");
        forceBox.Unchecked += (_, _) => InvalidatePreview("force 选项已改变，请重新预览。");
        hostRow.Children.Add(forceBox);
        form.Children.Add(hostRow);
        BuildTargetPicker();
        form.Children.Add(targetPanel);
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
        body.Children.Add(UiTheme.Card(form, new Thickness(12)));

        var previewPanel = new StackPanel { Spacing = 4 };
        previewPanel.Children.Add(new TextBlock { Text = "预览命令", FontSize = 12, Foreground = UiTheme.Text2Brush });
        AutomationProperties.SetAutomationId(previewBox, "SnippetRunPreview");
        AutomationProperties.SetName(previewBox, "预览命令");
        previewPanel.Children.Add(previewBox);
        previewPanel.Visibility = Visibility.Collapsed;
        previewBox.TextChanged += (_, _) => previewPanel.Visibility =
            previewBox.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        body.Children.Add(previewPanel);

        statusText.Text = "先预览绑定当前主机、参数与片段定义，再执行。";
        AutomationProperties.SetAutomationId(statusText, "SnippetRunStatus");
        body.Children.Add(statusText);

        var resultPanel = new StackPanel { Spacing = 4 };
        resultPanel.Children.Add(new TextBlock { Text = "执行结果", FontSize = 12, Foreground = UiTheme.Text2Brush });
        AutomationProperties.SetAutomationId(resultBox, "SnippetRunResult");
        AutomationProperties.SetName(resultBox, "执行结果");
        resultPanel.Children.Add(resultBox);
        resultPanel.Children.Add(retryRows);
        resultPanel.Visibility = Visibility.Collapsed;
        resultBox.TextChanged += (_, _) => resultPanel.Visibility =
            resultBox.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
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
            InvalidatePreview(daemonChanged ? "已清除核对提示，请关闭后重新选择服务。" : "已清除核对提示。再次执行需重新预览。");
        };
        footer.Children.Add(checkedButton);
        footer.Children.Add(previewButton);
        footer.Children.Add(runButton);
        footer.Children.Add(closeButton);
        var actions = new Grid { ColumnSpacing = 8 };
        actions.ColumnDefinitions.Add(new());
        actions.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        AutomationProperties.SetAutomationId(targetScope, "SnippetRunScope");
        targetScope.VerticalAlignment = VerticalAlignment.Center;
        actions.Children.Add(targetScope);
        Grid.SetColumn(footer, 1);
        actions.Children.Add(footer);
        Grid.SetRow(actions, 2);
        root.Children.Add(actions);
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [runButton], quiet: [closeButton, clearSelection]);
        UiTheme.ToolStatus(statusText);
        AppWindow.Closing += ProtectSnippetOnClose;
        Closed += (_, _) => { closed = true; if (ReferenceEquals(open, this)) open = null; };
        initialInput = CurrentInput();
        initialMulti = Multi;
        RefreshTargets();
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
        if (allowClose || (!busy && !confirming && !UnconfirmedExecution && !HasDraft)) return;
        args.Cancel = true;
        await RequestClose();
    }

    private async Task RequestClose()
    {
        if (closePromptActive || confirming) return;
        if (!busy && !UnconfirmedExecution && !HasDraft)
        {
            allowClose = true;
            Close();
            return;
        }
        if (busy)
        {
            SetStatus(submissionSent
                ? $"执行请求仍在途；{ApprovalHint()}"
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
            if (await dialog.ShowThemedAsync() != ContentDialogResult.Primary) return;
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
        IEnumerable<string> targets = IsRetry
            ? attemptedRoutes.Keys.Where(retrySelection.Contains)
            : Multi ? multiSelection.OrderBy(alias => alias, StringComparer.Ordinal)
            : hostBox.SelectedItem is string single ? new[] { single } : Array.Empty<string>();
        return new(targets, values, service.Remote == null && forceBox.IsChecked == true);
    }

    private void BuildTargetPicker()
    {
        AutomationProperties.SetAutomationId(searchBox, "SnippetRunSearch");
        AutomationProperties.SetName(searchBox, "搜索主机");
        AutomationProperties.SetAutomationId(groupBox, "SnippetRunGroup");
        AutomationProperties.SetAutomationId(tagBox, "SnippetRunTag");
        AutomationProperties.SetAutomationId(selectVisible, "SnippetRunSelectVisible");
        AutomationProperties.SetAutomationId(clearSelection, "SnippetRunClearSelection");
        AutomationProperties.SetAutomationId(selectionSummary, "SnippetRunSelectionSummary");
        AutomationProperties.SetLiveSetting(selectionSummary, AutomationLiveSetting.Polite);
        groupBox.ItemsSource = inventory.Hosts.Select(host => host.Group).Distinct(StringComparer.Ordinal)
            .OrderBy(id => id, StringComparer.Ordinal).Select(id => new Filter(id,
                groups.FirstOrDefault(group => group.Id == id)?.Name ?? (id == "default" ? "默认分组" : id)))
            .Prepend(new(null, "全部分组")).ToArray();
        tagBox.ItemsSource = inventory.Hosts.SelectMany(host => host.Tags ?? []).Distinct(StringComparer.Ordinal)
            .OrderBy(tag => tag, StringComparer.Ordinal).Select(tag => new Filter(tag, tag))
            .Prepend(new(null, "全部标签")).ToArray();
        groupBox.SelectedIndex = tagBox.SelectedIndex = 0;
        searchBox.TextChanged += (_, _) => RefreshTargets();
        groupBox.SelectionChanged += (_, _) => RefreshTargets();
        tagBox.SelectionChanged += (_, _) => RefreshTargets();
        selectVisible.Click += (_, _) =>
        {
            if (!CanEditTargets()) return;
            int before = multiSelection.Count;
            multiSelection.UnionWith(VisibleHosts().Where(HasRoute).Select(host => host.Name));
            if (before != multiSelection.Count) ChangeTargetSelection();
            RefreshTargets();
        };
        clearSelection.Click += (_, _) =>
        {
            if (!CanEditTargets() || multiSelection.Count == 0) return;
            multiSelection.Clear();
            ChangeTargetSelection();
            RefreshTargets();
        };
        var filters = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        filters.Children.Add(groupBox);
        filters.Children.Add(tagBox);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 10 };
        actions.Children.Add(selectVisible);
        actions.Children.Add(clearSelection);
        targetPanel.Children.Add(searchBox);
        targetPanel.Children.Add(filters);
        targetPanel.Children.Add(actions);
        targetPanel.Children.Add(selectionSummary);
        targetPanel.Children.Add(new ScrollViewer { Content = hostRows, MaxHeight = 142 });
    }

    private bool CanEditTargets() => !busy && !confirming && !daemonChanged && !UnconfirmedExecution && !IsRetry;

    private HostEntry[] VisibleHosts() => SnippetTargetModel.Visible(inventory.Hosts, groups, searchBox.Text,
        (groupBox.SelectedItem as Filter)?.Id, (tagBox.SelectedItem as Filter)?.Id);

    private bool HasRoute(HostEntry host) => inventory.Routes.Count(route => route.Profiles[0].Name == host.Name) == 1;

    private void RefreshTargets()
    {
        targetPanel.Visibility = Multi && !IsRetry ? Visibility.Visible : Visibility.Collapsed;
        hostBox.Visibility = Multi ? Visibility.Collapsed : Visibility.Visible;
        hostRows.Children.Clear();
        if (!Multi || IsRetry) return;
        var visible = VisibleHosts();
        foreach (var host in visible)
        {
            bool hasRoute = HasRoute(host);
            var check = new CheckBox
            {
                Content = $"{host.Name} · {host.Address}" + (hasRoute ? "" : " · 路由不可用"),
                IsChecked = multiSelection.Contains(host.Name),
                IsEnabled = hasRoute && CanEditTargets(),
                Tag = hasRoute
            };
            AutomationProperties.SetAutomationId(check, $"SnippetRunTarget-{host.Name}");
            void ChangeSelection(object _, RoutedEventArgs args)
            {
                if (!CanEditTargets()) return;
                if (check.IsChecked == true) multiSelection.Add(host.Name);
                else multiSelection.Remove(host.Name);
                ChangeTargetSelection();
            }
            check.Checked += ChangeSelection;
            check.Unchecked += ChangeSelection;
            hostRows.Children.Add(check);
        }
        if (visible.Length == 0) hostRows.Children.Add(new TextBlock { Text = "没有匹配的主机。" });
        UpdateTargetControls();
    }

    private void ChangeTargetSelection() => InvalidatePreview("目标选择已改变，请重新预览。");

    private void UpdateTargetControls()
    {
        var visible = VisibleHosts();
        int hidden = multiSelection.Count - visible.Count(host => multiSelection.Contains(host.Name));
        string summary = $"已选 {multiSelection.Count} 台 · 隐藏已选 {hidden} 台";
        selectionSummary.Text = summary;
        AutomationProperties.SetHelpText(selectionSummary, summary);
        bool editable = CanEditTargets();
        multiBox.IsEnabled = editable;
        selectVisible.IsEnabled = editable && visible.Any(host => HasRoute(host) && !multiSelection.Contains(host.Name));
        clearSelection.IsEnabled = editable && multiSelection.Count > 0;
        foreach (var check in hostRows.Children.OfType<CheckBox>())
            check.IsEnabled = editable && check.Tag is true;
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
        var routes = SnippetTargetModel.Routes(inventory, input.Hosts);
        string? missing = SnippetModel.RequiredMissing(snippet, input.Parameters);
        string target = input.Hosts.Count == 0 ? "未选主机" :
            input.Hosts.Count == 1 ? input.Hosts.First() : $"已选 {input.Hosts.Count} 台";
        targetScope.Text = $"{service.Label} · {target}";
        AutomationProperties.SetName(targetScope, targetScope.Text);
        bool ready = !busy && !confirming && !daemonChanged && !UnconfirmedExecution;
        hostBox.IsEnabled = CanEditTargets();
        forceBox.IsEnabled = CanEditTargets();
        foreach (var field in parameterInputs.Values) field.Input.IsEnabled = CanEditTargets();
        previewButton.Content = IsRetry ? "预览重试失败项" : "预览";
        previewButton.IsEnabled = ready && routes != null && missing == null && (service.BoundRoutes || input.Hosts.Count == 1);
        runButton.IsEnabled = previewButton.IsEnabled && preview.Matches(input);
        checkedButton.Visibility = UnconfirmedExecution ? Visibility.Visible : Visibility.Collapsed;
        checkedButton.IsEnabled = !busy;
        foreach (var check in retryRows.Children.OfType<CheckBox>()) check.IsEnabled = ready;
        UpdateTargetControls();
        if (ready && !IsRetry)
        {
            if (input.Hosts.Count == 0) SetStatus("请选择目标主机并填写必填参数，预览后再执行。");
            else if (missing != null) SetStatus(missing);
            else if (routes == null) SetStatus("主机或跳板/代理配置无法解析，无法预览。");
        }
    }

    private async Task VerifyPlan(SnippetRunInput input, ExpectedExecRoute[] routes, Snippet definition,
        CancellationToken ct)
    {
        var current = await client.ReadSnippetInventory(service, ct);
        if (!SnippetTargetModel.SameRoutes(routes, SnippetTargetModel.Routes(current, input.Hosts)) ||
            !SnippetTargetModel.SameTargetSettings(inventory, current, input.Hosts))
            throw new InvalidOperationException("主机、跳板或代理配置已变化，请关闭窗口并重新选择目标。");
        var definitions = await client.ReadServiceSnippets(service, ct);
        if (!SnippetTargetModel.SameDefinition(definition, definitions.SingleOrDefault(item => item.Name == definition.Name)))
            throw new InvalidOperationException("片段定义已变化，请关闭窗口并刷新片段。");
        if (daemonChanged || closed || !input.Matches(CurrentInput()))
            throw new InvalidOperationException("服务或输入已变化，请重新预览。");
    }

    private async Task PreviewRun()
    {
        if (!previewButton.IsEnabled || busy || closed || daemonChanged || UnconfirmedExecution) return;
        var input = CurrentInput();
        var routes = SnippetTargetModel.Routes(inventory, input.Hosts);
        if (routes == null || IsRetry && (!input.Hosts.All(host => outcomes[host].Retryable) ||
            !SnippetTargetModel.SameRoutes(routes, input.Hosts.Select(host => attemptedRoutes[host]).ToArray()))) return;
        busy = previewingRun = true;
        InvalidatePreview("正在预览…");
        try
        {
            await VerifyPlan(input, routes, snippet, CancellationToken.None);
            var resolution = await client.PreviewSnippetRun(service, snippet, input, CancellationToken.None);
            if (daemonChanged || closed || !input.Matches(CurrentInput()) ||
                !SnippetTargetModel.SameDefinition(snippet, resolution.Snippet))
                throw new InvalidOperationException("预览期间输入、片段或服务已变化。");
            var plan = new SnippetRunBinding(input, routes, resolution.Snippet, resolution.Command);
            preview.Bind(plan);
            previewBox.Text = PreviewText(plan);
            AutomationProperties.SetHelpText(previewBox, previewBox.Text);
            SetStatus($"已绑定 {routes.Length} 台主机 · {service.Label}。本次预览可提交一次。");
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
        if (!runButton.IsEnabled || busy || confirming || closed || daemonChanged || UnconfirmedExecution ||
            preview.Current(CurrentInput()) is not { } proposed) return;
        if ((Multi || IsRetry || service.Remote != null) && !await ConfirmRun(proposed)) return;
        if (closed || daemonChanged || preview.Take(CurrentInput(), proposed) is not { } binding)
        {
            if (!closed) InvalidatePreview("预览已失效，未派发执行。");
            return;
        }
        var input = binding.Input;
        busy = executingRun = true;
        pendingTarget = string.Join("、", input.Hosts);
        lastRunId = null;
        InvalidatePreview("正在核对目标并提交…");
        try
        {
            await VerifyPlan(input, binding.Routes, binding.Definition, CancellationToken.None);
            SetStatus($"正在提交执行。{ApprovalHint()}");
            var response = await client.RunSnippet(service, binding, CancellationToken.None, () =>
            {
                if (closed || daemonChanged) throw new DaemonInstanceChangedException();
                submissionSent = true;
            });
            initialInput = input;
            initialMulti = Multi;
            lastRunId = response.RunId;
            var rows = SnippetHostOutcome.FromResponse(binding, response);
            RecordOutcomes(binding, rows, lockTargets: Multi || service.Remote != null || rows.Any(row => row.State == SnippetHostState.Unknown));
            if (!closed) SetStatus(UnconfirmedExecution ? UnknownNotice() :
                $"已收到运行结果 · 运行 ID {response.RunId:D} · 再次执行需重新预览。");
        }
        catch (HttpRequestException ex) when (submissionSent && ex.StatusCode is
            HttpStatusCode.BadRequest or HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or
            HttpStatusCode.NotFound or HttpStatusCode.MethodNotAllowed or HttpStatusCode.Conflict or
            HttpStatusCode.UnprocessableEntity or HttpStatusCode.PreconditionFailed or HttpStatusCode.TooManyRequests)
        {
            initialInput = input;
            initialMulti = Multi;
            string detail = SharedCoreModel.ErrorText(ex);
            bool refused = ex.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden;
            var state = refused ? SnippetHostState.Refused : SnippetHostState.NotDispatched;
            RecordOutcomes(binding, input.Hosts.Select(host => new SnippetHostOutcome(host, state, Detail: detail)).ToArray(),
                lockTargets: false);
            if (!closed) SetStatus(ex.StatusCode == HttpStatusCode.Conflict ? $"预览已失效 · {detail}" :
                refused ? $"片段执行被 daemon 拒绝 · {detail}" : $"daemon 未派发执行 · {detail}");
        }
        catch (Exception ex)
        {
            string detail = SharedCoreModel.ErrorText(ex);
            var state = submissionSent ? SnippetHostState.Unknown : SnippetHostState.NotDispatched;
            if (submissionSent)
            {
                initialInput = input;
                initialMulti = Multi;
            }
            RecordOutcomes(binding, input.Hosts.Select(host => new SnippetHostOutcome(host, state, Detail: detail)).ToArray(),
                lockTargets: submissionSent && (Multi || service.Remote != null), retainRetry: !submissionSent);
            if (!closed) SetStatus(submissionSent ? UnknownNotice() : $"预览已失效 · 未派发执行 · {detail}");
        }
        finally
        {
            busy = executingRun = submissionSent = false;
            pendingTarget = null;
            if (!closed) UpdateButtons();
        }
    }

    private string ApprovalHint() => service.Alias == null ? "若需审批，请回主窗口处理后查看结果。"
        : $"若需审批，请在「{service.Alias}」服务处理。";

    private string PreviewText(SnippetRunBinding plan) =>
        $"{service.Label} · {plan.Input.Hosts.Count} 台主机" + (plan.Input.Force ? $" · {ExecutionModel.ForceSummary(true)}" : "") + "\n\n" +
        string.Join("\n\n", plan.Routes.Select(route => $"{RouteText(route)}\n{plan.Command}"));

    private static string RouteText(ExpectedExecRoute route)
    {
        string profiles = string.Join(" → ", route.Profiles.Select(host => $"{host.Name} · {host.Address}"));
        if (route.Proxies.Length == 0) return profiles;
        return profiles + "\n代理 · " + string.Join(" → ", route.Proxies.Select(proxy => $"{proxy.Name} ({proxy.Host}:{proxy.Port})"));
    }

    private async Task<bool> ConfirmRun(SnippetRunBinding plan)
    {
        confirming = true;
        UpdateButtons();
        bool accepted = false;
        var summary = new TextBlock { Text = PreviewText(plan), TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetAutomationId(summary, "SnippetRunConfirmationSummary");
        var confirm = new Button { Content = "确认执行" };
        var cancel = new Button { Content = "取消" };
        AutomationProperties.SetAutomationId(confirm, "SnippetRunConfirm");
        AutomationProperties.SetAutomationId(cancel, "SnippetRunCancelConfirm");
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        actions.Children.Add(cancel);
        actions.Children.Add(confirm);
        var body = new StackPanel { Spacing = 12 };
        body.Children.Add(new ScrollViewer { MaxHeight = 300, Content = summary });
        body.Children.Add(actions);
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot, Title = $"执行「{snippet.Name}」？", Content = body
        };
        dialog.Opened += (_, _) => cancel.Focus(FocusState.Programmatic);
        confirm.Click += (_, _) => { accepted = true; dialog.Hide(); };
        cancel.Click += (_, _) => dialog.Hide();
        try { await dialog.ShowThemedAsync(); }
        finally { confirming = false; }
        if (!accepted && !closed && !daemonChanged) InvalidatePreview("已取消执行，未派发任何命令。");
        return accepted;
    }

    private void RecordOutcomes(SnippetRunBinding binding, SnippetHostOutcome[] rows, bool lockTargets, bool retainRetry = false)
    {
        if (lockTargets)
            foreach (var route in binding.Routes) attemptedRoutes.TryAdd(route.Profiles[0].Name, route);
        if (!IsRetry) outcomes.Clear();
        else if (!retainRetry) retrySelection.ExceptWith(binding.Input.Hosts);
        if (!retainRetry || !IsRetry)
            foreach (var row in rows) outcomes[row.Host] = row;
        var unknown = outcomes.Values.Where(row => row.State == SnippetHostState.Unknown).Select(row => row.Host).ToArray();
        if (unknown.Length > 0) UnconfirmedRuns[RecoveryKey] = string.Join("、", unknown);
        else UnconfirmedRuns.Remove(RecoveryKey);
        if (closed) return;
        resultBox.Text = RenderOutcomes(binding, rows, retainRetry);
        AutomationProperties.SetHelpText(resultBox, resultBox.Text);
        RefreshTargets();
        retryRows.Children.Clear();
        if (!IsRetry) return;
        foreach (var row in outcomes.Values.Where(row => row.Retryable))
        {
            var check = new CheckBox { Content = $"选择重试 {row.Host}", IsChecked = retrySelection.Contains(row.Host) };
            AutomationProperties.SetAutomationId(check, $"SnippetRunRetry-{row.Host}");
            void ChangeRetrySelection(object _, RoutedEventArgs args)
            {
                if (busy || confirming || daemonChanged || UnconfirmedExecution) return;
                if (check.IsChecked == true) retrySelection.Add(row.Host);
                else retrySelection.Remove(row.Host);
                InvalidatePreview("重试目标已改变，请重新预览。");
            }
            check.Checked += ChangeRetrySelection;
            check.Unchecked += ChangeRetrySelection;
            retryRows.Children.Add(check);
        }
    }

    private string RenderOutcomes(SnippetRunBinding binding, SnippetHostOutcome[] rows, bool retainRetry)
    {
        var lines = new List<string> { service.Label };
        if (lastRunId is { } id && id != Guid.Empty) lines.Add($"运行 ID {id:D}");
        var display = IsRetry ? attemptedRoutes.Keys.Where(outcomes.ContainsKey).Select(host => outcomes[host]) : rows;
        if (retainRetry && IsRetry)
            lines.Add("本次重试未派发 · " + string.Join("、", binding.Input.Hosts));
        foreach (var row in display)
        {
            lines.Add("");
            var route = attemptedRoutes.GetValueOrDefault(row.Host) ??
                binding.Routes.FirstOrDefault(route => route.Profiles[0].Name == row.Host);
            string address = route == null ? "" : $" · {route.Profiles[0].Address}";
            string state = row.State switch
            {
                SnippetHostState.Succeeded => "成功",
                SnippetHostState.Failed => "明确失败",
                SnippetHostState.NotDispatched => "未派发",
                SnippetHostState.Refused => "拒绝",
                _ => "结果待确认"
            };
            lines.Add($"{row.Host}{address} · {state}");
            if (row.Detail is { } detail) lines.Add(detail);
            if (row.Report is not { } report) continue;
            if (report.Result is { } result)
            {
                lines.Add($"退出码 {result.ExitCode?.ToString() ?? "未知"} · {result.DurationMs} ms" +
                    (result.Truncated ? $" · 输出已截断（丢弃 {result.DroppedBytes} B）" : ""));
                if (!string.IsNullOrEmpty(result.Stdout)) lines.Add(result.Stdout);
                if (!string.IsNullOrEmpty(result.Stderr)) lines.Add("stderr:\n" + result.Stderr);
            }
            if (report.Error != null || report.ErrorDetails != null) lines.Add(ExecutionModel.FailureDetail(report));
        }
        return string.Join("\n", lines);
    }
}
