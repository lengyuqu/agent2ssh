using System;
using System.Collections.Generic;
using System.Linq;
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
/// PW03 / F30, F32–F35. One singleton execution window: single host, local environment, batch,
/// comparison and ping. It is a separate window because execution is a task you look at beside
/// the terminal, and because the main window's grid is the layout the W cards already tuned.
/// </summary>
public sealed partial class ExecutionWindow : Window
{
    private readonly DaemonClient client;
    private HostEntry[] hosts;
    private HostProxy[] routeProxies = [];
    private bool routeProxiesLoaded, refreshingHosts;
    private readonly List<ExecutionBatch> batches = [];
    private CancellationTokenSource? running;
    private string? activeRunKind, activeRequestId, unconfirmedRequestId, lastRequestId;
    private static string? recoverableRequestId, recoverableRequestInstance;
    internal static string? RecoverableRequestFor(string identityKey) =>
        identityKey.Length > 0 && recoverableRequestInstance == identityKey ? recoverableRequestId : null;
    private bool closed, previewing, ready, confirmingSingleBackground;
    private int previewGeneration, catalogGeneration, proxyGeneration, displayedMode = -1;
    private string? pendingPrefillText;
    private bool filteringBatch, loadingCatalog, checkingTargets;
    private readonly DispatcherTimer targetClock = new() { Interval = TimeSpan.FromSeconds(3) };
    private readonly HashSet<string> batchSelection = new(StringComparer.Ordinal);

    internal static ExecutionWindow? Open { get; private set; }

    /// <summary>Closes the window if open; the main window calls this so the process can exit.
    /// Closing a window only stops local waits — it never cancels daemon-managed background tasks.</summary>
    internal static void CloseIfOpen() => Open?.Close();

    internal ExecutionWindowLifecycle LifecycleSnapshot =>
        new(running != null, activeRunKind, activeRequestId, unconfirmedRequestId, lastRequestId);

    /// <summary>Opens the singleton, or brings the existing one forward. An existing selection
    /// or an in-flight run is never overwritten by a reopen.</summary>
    internal static ExecutionWindow Show(DaemonClient client, HostEntry[] hosts, string? host)
    {
        if (Open is { } existing)
        {
            existing.RefreshHosts(hosts);
            if (existing.running == null) existing.Preselect(host);
            _ = existing.LoadRouteProxies();
            existing.Activate();
            return existing;
        }
        var window = new ExecutionWindow(client, hosts, host);
        Open = window;
        window.Activate();
        return window;
    }

    internal static string PrefillTopologyHost(DaemonClient source, HostEntry[] hosts, HostProxy[] proxies, string alias)
    {
        if (Open is { } existing)
        {
            if (existing.running != null || existing.previewing)
                return "执行窗口有进行中的请求，请待其完成后再预填。";
            if (existing.client != source) existing.Close();
        }
        var window = Open ?? Show(source, hosts, null);
        window.RefreshHosts(hosts, proxies);
        window.routeProxiesLoaded = true;
        window.ModeTabs.SelectedIndex = 0;
        window.captureSelection = null;
        window.LocalMode.IsChecked = false;
        window.SingleTarget.SelectedItem = alias;
        window.UpdateMode();
        window.Activate();
        return $"已为执行窗口预填 {alias}";
    }

    private ExecutionWindow(DaemonClient client, HostEntry[] hosts, string? host)
    {
        this.client = client;
        this.hosts = hosts;
        InitializeComponent();
        Title = "执行 · Agent2SSH";
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleRegion);
        AppWindow.TitleBar.ButtonForegroundColor = Colors.White;
        AppWindow.TitleBar.ButtonBackgroundColor = Colors.Transparent;
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 720;
            presenter.PreferredMinimumHeight = 480;
        }
        AppWindow.ResizeClient(new SizeInt32(980, 720));
        BuildTargets();
        Preselect(host);
        ready = true;
        LocalTarget.SelectionChanged += TargetChanged;
        BatchTargets.SelectionChanged += TargetChanged;
        CommandInput.TextChanged += InputChanged;
        StdinBox.TextChanged += InputChanged;
        TimeoutBox.TextChanged += InputChanged;
        OutputLimitBox.TextChanged += InputChanged;
        ForceToggle.Click += ToggleLocal;
        UpdateMode();
        targetClock.Tick += (_, _) => _ = CheckSelectedTargets();
        targetClock.Start();
        _ = LoadRouteProxies();
        if (recoverableRequestId is { } savedId && recoverableRequestInstance == client.IdentityKey)
        {
            unconfirmedRequestId = savedId;
            ResultStatus.Text = $"上次后台提交结果未确认 · 请求 ID {savedId}；可到「活动 → 任务」核对，不会自动重发。";
            AutomationProperties.SetHelpText(ResultStatus, ResultStatus.Text);
        }
        Closed += (_, _) =>
        {
            closed = true;
            targetClock.Stop();
            running?.Cancel();
            if (ReferenceEquals(Open, this)) Open = null;
        };
        Root.Loaded += (_, _) => CommandInput.Focus(FocusState.Programmatic);
    }

    /// <summary>Single-host targets, then the local environments this build knows, then batch.</summary>
    private void BuildTargets()
    {
        var names = hosts.Select(item => item.Name).OrderBy(name => name, StringComparer.Ordinal).ToArray();
        SingleTarget.ItemsSource = names;
        BatchTargets.ItemsSource = names;
        // PW16: the daemon owns the environment catalog, so the picker starts from the static
        // fallback and is replaced by the real list as soon as it arrives.
        LocalTarget.ItemsSource = new[] { "local" };
        LocalTarget.SelectedItem = "local";
        _ = LoadLocalEnvironments();
        BatchGroup.ItemsSource = new[] { "全部分组" }.Concat(hosts.Select(item => item.Group)
            .Distinct(StringComparer.Ordinal).OrderBy(item => item, StringComparer.Ordinal)).ToArray();
        BatchTag.ItemsSource = new[] { "全部标签" }.Concat(hosts.SelectMany(item => item.Tags ?? [])
            .Distinct(StringComparer.Ordinal).OrderBy(item => item, StringComparer.Ordinal)).ToArray();
        BatchGroup.SelectedIndex = 0;
        BatchTag.SelectedIndex = 0;
        PingTargets.ItemsSource = names;
    }

    private async Task LoadRouteProxies()
    {
        int generation = ++proxyGeneration;
        HostProxy[] fresh;
        try { fresh = await client.Proxies(CancellationToken.None); }
        catch (Exception ex)
        {
            if (closed || generation != proxyGeneration) return;
            fresh = [];
            if (!closed) ResultStatus.Text = $"读取代理配置失败；使用代理的主机不可执行 · {SharedCoreModel.ErrorText(ex)}";
        }
        if (closed || generation != proxyGeneration) return;
        if (routeProxiesLoaded) RefreshHosts(hosts, fresh);
        else routeProxies = fresh;
        routeProxiesLoaded = true;
        UpdateMode();
    }

    /// <summary>Update the singleton's inventory without silently retargeting an existing
    /// selection. A changed route is cleared and must be explicitly selected again.</summary>
    internal void RefreshOpenHosts(HostEntry[] updated, HostProxy[] proxies) => RefreshHosts(updated, proxies);

    private void RefreshHosts(HostEntry[] updated, HostProxy[]? updatedProxies = null)
    {
        if (closed) return;
        string? single = SingleTarget.SelectedItem as string;
        var selectedBatch = SelectedBatchHosts();
        var selectedPing = PingTargets.SelectedItems.OfType<string>().ToArray();
        bool SameRoute(string name) => SharedHostRoute.Create(name, hosts, routeProxies) is { } route &&
            route.Matches(updated, updatedProxies ?? routeProxies);
        bool keepSingle = single != null && SameRoute(single);
        var keptBatch = selectedBatch.Where(SameRoute).ToHashSet(StringComparer.Ordinal);
        bool changed = (single != null && !keepSingle) || keptBatch.Count != selectedBatch.Length;
        string? group = BatchGroup.SelectedIndex > 0 ? BatchGroup.SelectedItem as string : null;
        string? tag = BatchTag.SelectedIndex > 0 ? BatchTag.SelectedItem as string : null;
        hosts = updated;
        if (updatedProxies != null) routeProxies = updatedProxies;
        var names = hosts.Select(item => item.Name).OrderBy(name => name, StringComparer.Ordinal).ToArray();
        refreshingHosts = filteringBatch = true;
        SingleTarget.ItemsSource = names;
        SingleTarget.SelectedItem = keepSingle ? single : null;
        batchSelection.Clear();
        foreach (var name in keptBatch) batchSelection.Add(name);
        var groups = new[] { "全部分组" }.Concat(hosts.Select(item => item.Group)
            .Distinct(StringComparer.Ordinal).OrderBy(item => item, StringComparer.Ordinal)).ToArray();
        var tags = new[] { "全部标签" }.Concat(hosts.SelectMany(item => item.Tags ?? [])
            .Distinct(StringComparer.Ordinal).OrderBy(item => item, StringComparer.Ordinal)).ToArray();
        BatchGroup.ItemsSource = groups;
        BatchTag.ItemsSource = tags;
        BatchGroup.SelectedItem = group != null && groups.Contains(group, StringComparer.Ordinal) ? group : groups[0];
        BatchTag.SelectedItem = tag != null && tags.Contains(tag, StringComparer.Ordinal) ? tag : tags[0];
        string? activeGroup = BatchGroup.SelectedIndex > 0 ? BatchGroup.SelectedItem as string : null;
        string? activeTag = BatchTag.SelectedIndex > 0 ? BatchTag.SelectedItem as string : null;
        BatchTargets.ItemsSource = ExecutionModel.MatchingHosts(hosts, activeGroup, activeTag);
        foreach (string name in BatchTargets.Items.OfType<string>())
            if (batchSelection.Contains(name)) BatchTargets.SelectedItems.Add(name);
        PingTargets.ItemsSource = names;
        foreach (string name in selectedPing.Where(name => names.Contains(name, StringComparer.Ordinal)))
            PingTargets.SelectedItems.Add(name);
        refreshingHosts = filteringBatch = false;
        InvalidatePreview();
        if (changed && running == null) ResultStatus.Text = "主机连接配置已变化，请重新选择目标；未执行命令。";
    }

    /// <summary>
    /// Loads the real environment catalog: built-ins plus the custom `local:<id>` definitions,
    /// including ones that failed validation. An invalid definition is shown but cannot be picked,
    /// because sending a command to an environment that will not resolve is worse than hiding it.
    /// </summary>
    private async Task LoadLocalEnvironments()
    {
        if (!client.Supports("local-environments.list")) return;
        string? keep = LocalEnvironmentId();
        int generation = ++catalogGeneration;
        try
        {
            var environments = await client.ExecutionEnvironments(CancellationToken.None);
            if (closed || generation != catalogGeneration || LocalEnvironmentId() != keep) return;
            // Preserve the selected identity; never replace it with another environment.
            var selected = environments.FirstOrDefault(item => item.Id == keep && item.Valid);
            loadingCatalog = true;
            LocalTarget.ItemsSource = environments;
            LocalTarget.SelectedItem = selected;
            loadingCatalog = false;
            if (selected == null && keep != null && ready) previewGeneration++;
            LocalEnvironmentNote.Text = selected == null && keep != null
                ? $"环境 {keep} 已删除、更名或无效，请重新选择。"
                : environments.Any(item => !item.Valid)
                    ? $"{environments.Count(item => !item.Valid)} 个环境定义无效，已禁用"
                    : $"{environments.Count(item => item.Builtin)} 个内置 · {environments.Count(item => !item.Builtin)} 个自定义";
            AutomationProperties.SetHelpText(LocalEnvironmentNote, LocalEnvironmentNote.Text);
        }
        catch (Exception ex)
        {
            if (closed || generation != catalogGeneration || LocalEnvironmentId() != keep) return;
            loadingCatalog = true;
            LocalTarget.ItemsSource = Array.Empty<LocalEnvironment>();
            loadingCatalog = false;
            if (ready && keep != null) previewGeneration++;
            LocalEnvironmentNote.Text = $"环境 {keep ?? "（未选择）"} 的目录读取失败，请重新选择 · {SharedCoreModel.ErrorText(ex)}";
        }
        if (ready) UpdateMode();
    }

    private string? LocalId() => captureSelection is { Target: var container }
        ? $"local:{container.Platform}:{container.ContainerId}" : LocalEnvironmentId();

    private string? LocalEnvironmentId() => LocalTarget.SelectedItem switch
    {
        LocalEnvironment { Valid: true } env => env.Id,
        string id when id == "local" => id,
        _ => null
    };

    internal async void PrefillAudit(string? target, string command)
    {
        if (closed || RemoteCaptureRunning) return;
        InvalidatePreview();
        ModeTabs.SelectedIndex = 0;
        pendingPrefillText = command;
        CommandInput.Text = command;
        captureSelection = null;
        SingleTarget.SelectedItem = null;
        LocalTarget.SelectedItem = null;
        string id = target?.Trim() ?? "";
        LocalMode.IsChecked = ExecutionModel.IsLocal(id);
        // TextBox.TextChanged may be delivered after this method returns to the UI queue.
        // Drain that programmatic change before taking the generation used to protect the
        // asynchronous lookup; otherwise the prefill invalidates its own target selection.
        await Task.Yield();
        if (closed || ModeTabs.SelectedIndex != 0 || CommandInput.Text != command ||
            LocalMode.IsChecked != ExecutionModel.IsLocal(id) ||
            SingleTarget.SelectedItem != null || LocalTarget.SelectedItem != null) return;
        int prefillGeneration = previewGeneration;
        if (id == "local")
        {
            if (client.Supports("local-environments.list")) await LoadLocalEnvironments();
            if (closed || prefillGeneration != previewGeneration) return;
            LocalTarget.SelectedItem = LocalTarget.Items.OfType<LocalEnvironment>().FirstOrDefault(item => item.Id == id && item.Valid)
                ?? (object?)LocalTarget.Items.OfType<string>().FirstOrDefault(item => item == id);
        }
        else if (ExecutionModel.IsLocal(id))
        {
            await LoadLocalEnvironments();
            if (closed || prefillGeneration != previewGeneration) return;
            LocalTarget.SelectedItem = LocalTarget.Items.OfType<LocalEnvironment>().FirstOrDefault(item => item.Id == id && item.Valid);
        }
        else if (hosts.Any(item => item.Name == id)) SingleTarget.SelectedItem = id;
        if (closed) return;
        if ((LocalMode.IsChecked == true ? LocalId() : SingleTarget.SelectedItem as string) == null)
            LocalEnvironmentNote.Text = $"审计目标「{id}」不可映射或已失效，请重新选择；未执行命令。";
        UpdateMode();
        CommandInput.Focus(FocusState.Programmatic);
    }

    private void Preselect(string? host)
    {
        if (host != null && hosts.Any(item => item.Name == host))
        {
            captureSelection = null;
            LocalMode.IsChecked = false;
            SingleTarget.SelectedItem = host;
            BatchGroup.SelectedIndex = 0;
            BatchTag.SelectedIndex = 0;
            batchSelection.Clear();
            BatchTargets.SelectedItems.Clear();
            BatchTargets.SelectedItems.Add(host);
            batchSelection.Add(host);
            PingTargets.SelectedItems.Clear();
            PingTargets.SelectedItems.Add(host);
        }
        InvalidatePreview();
        UpdateMode();
    }

    /// <summary>Fills the command box from a terminal selection; it never runs anything.</summary>
    internal void Prefill(string command)
    {
        if (closed || RemoteCaptureRunning) return;
        CommandInput.Text = command;
        ModeTabs.SelectedIndex = 0;
        CommandInput.Focus(FocusState.Programmatic);
    }

    internal bool NavigateFromPalette(string destination)
    {
        if (closed || running != null || choosingCapture) return false;
        switch (destination)
        {
            case "open-execution-single":
                ModeTabs.SelectedIndex = 0;
                captureSelection = null;
                LocalMode.IsChecked = false;
                break;
            case "open-execution-local":
                ModeTabs.SelectedIndex = 0;
                LocalMode.IsChecked = true;
                break;
            case "open-execution-batch":
                ModeTabs.SelectedIndex = 1;
                break;
            case "open-execution-ping":
                ModeTabs.SelectedIndex = 2;
                break;
        }
        InvalidatePreview();
        return true;
    }

    private void InvalidatePreview()
    {
        if (!ready) return;
        previewGeneration++;
        UpdateMode();
    }
    private void TargetChanged(object sender, SelectionChangedEventArgs e)
    {
        if (refreshingHosts) return;
        if (ReferenceEquals(sender, LocalTarget) && !loadingCatalog && LocalTarget.SelectedItem != null)
        {
            captureSelection = null;
            captureNotice = "";
            if (LocalTarget.SelectedItem is LocalEnvironment { Valid: false } invalid)
                LocalEnvironmentNote.Text = $"环境 {invalid.Id} 无效：{invalid.Unusable}。请重新选择。";
        }
        if (ReferenceEquals(sender, BatchTargets) && !filteringBatch)
        {
            foreach (string item in e.RemovedItems.OfType<string>()) batchSelection.Remove(item);
            foreach (string item in e.AddedItems.OfType<string>()) batchSelection.Add(item);
        }
        if (!loadingCatalog) InvalidatePreview();
    }

    private void BatchFilterChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!ready || refreshingHosts) return;
        string? group = BatchGroup.SelectedIndex > 0 ? BatchGroup.SelectedItem as string : null;
        string? tag = BatchTag.SelectedIndex > 0 ? BatchTag.SelectedItem as string : null;
        filteringBatch = true;
        BatchTargets.ItemsSource = ExecutionModel.MatchingHosts(hosts, group, tag);
        foreach (string host in BatchTargets.Items.OfType<string>())
            if (batchSelection.Contains(host)) BatchTargets.SelectedItems.Add(host);
        filteringBatch = false;
        InvalidatePreview();
    }
    private void SelectFiltered(object sender, RoutedEventArgs e)
    {
        foreach (string host in BatchTargets.Items.OfType<string>().ToArray())
            if (!BatchTargets.SelectedItems.Contains(host)) BatchTargets.SelectedItems.Add(host);
    }
    private void ClearBatchSelection(object sender, RoutedEventArgs e)
    {
        batchSelection.Clear();
        BatchTargets.SelectedItems.Clear();
        InvalidatePreview();
    }
    private string[] SelectedBatchHosts() => batchSelection.OrderBy(item => item, StringComparer.Ordinal).ToArray();

    private sealed class ForegroundRouteChanged(HostEntry[] currentHosts, HostProxy[] currentProxies)
        : Exception("主机、跳板或代理配置已变化，请重新选择目标。")
    {
        internal HostEntry[] CurrentHosts { get; } = currentHosts;
        internal HostProxy[] CurrentProxies { get; } = currentProxies;
    }

    private SharedHostRoute? SelectedRoute(string host) => routeProxiesLoaded
        ? SharedHostRoute.Create(host, hosts, routeProxies) : null;

    private async Task<SharedHostRoute[]> VerifyForegroundRoutes(string[] aliases, CancellationToken ct)
    {
        if (!routeProxiesLoaded) throw new InvalidOperationException("正在读取主机连接配置，请稍候。");
        var frozen = aliases.Select(name => SelectedRoute(name) ??
            throw new InvalidOperationException($"主机 {name} 的跳板或代理配置无法解析，请刷新后重选。")).ToArray();
        var currentHosts = await client.Hosts(ct);
        var currentProxies = frozen.Any(route => route.Proxies.Length > 0)
            ? await client.Proxies(ct) : routeProxies;
        if (!frozen.All(route => route.Matches(currentHosts, currentProxies)))
            throw new ForegroundRouteChanged(currentHosts, currentProxies);
        return frozen;
    }

    private bool IsCurrentSingle(int generation, bool local, string host) =>
        !closed && generation == previewGeneration && ModeTabs.SelectedIndex == 0 &&
        (LocalMode.IsChecked == true) == local &&
        (local ? LocalId() == host : SingleTarget.SelectedItem as string == host);

    private bool IsCurrentBatch(int generation) =>
        !closed && generation == previewGeneration && ModeTabs.SelectedIndex == 1;

    private void ReportStalePreflight()
    {
        if (!closed) ResultStatus.Text = "目标或参数已变化，未执行命令。";
    }

    private void AcceptFreshRouteDirectory(ForegroundRouteChanged change)
    {
        ++proxyGeneration;
        RefreshHosts(change.CurrentHosts, change.CurrentProxies);
    }
    /// <summary>Refresh the current selection without replacing it. A stale response must not
    /// clear a selection the user made while the daemon was being queried.</summary>
    private async Task CheckSelectedTargets()
    {
        if (closed || checkingTargets || running != null || ModeTabs.SelectedIndex == 2) return;
        bool batch = ModeTabs.SelectedIndex == 1;
        bool local = !batch && LocalMode.IsChecked == true;
        if (local && captureSelection != null) return; // Capture validates fresh discovery immediately before submission.
        string[] selected = batch ? SelectedBatchHosts()
            : local ? (LocalId() is { } id ? [id] : [])
            : SingleTarget.SelectedItem is string host ? [host] : [];
        if (selected.Length == 0 || (local && !client.Supports("local-environments.list"))) return;
        if (!local && !routeProxiesLoaded) return;
        int generation = previewGeneration;
        checkingTargets = true;
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            string[] missing;
            if (local)
            {
                var catalog = selected[0].StartsWith("local:wsl:", StringComparison.Ordinal)
                    ? await client.ExecutionEnvironments(timeout.Token)
                    : await client.LocalEnvironments(timeout.Token);
                missing = selected.Where(id => !catalog.Any(env => env.Id == id && env.Valid)).ToArray();
            }
            else
            {
                _ = await VerifyForegroundRoutes(selected, timeout.Token);
                missing = [];
            }
            if (closed || running != null || generation != previewGeneration || missing.Length == 0) return;
            if (batch) ClearBatchSelection(this, new RoutedEventArgs());
            else if (local) LocalTarget.SelectedItem = null;
            else SingleTarget.SelectedItem = null;
            string message = $"目标 {string.Join("、", missing)} 已删除、更名或无效，请重新选择；未执行命令。";
            LocalEnvironmentNote.Text = message;
            ResultStatus.Text = message;
            UpdateMode();
        }
        catch (ForegroundRouteChanged change)
        {
            if (closed || running != null || generation != previewGeneration) return;
            AcceptFreshRouteDirectory(change);
            if (batch) ClearBatchSelection(this, new RoutedEventArgs());
            else SingleTarget.SelectedItem = null;
            ResultStatus.Text = $"目标 {string.Join("、", selected)} 的连接配置已变化，请重新选择；未执行命令。";
            UpdateMode();
        }
        catch (Exception ex)
        {
            if (closed || running != null || generation != previewGeneration) return;
            if (batch) ClearBatchSelection(this, new RoutedEventArgs());
            else if (local) LocalTarget.SelectedItem = null;
            else SingleTarget.SelectedItem = null;
            string message = $"无法读取目标 {string.Join("、", selected)}，请重新选择；未执行命令 · {SharedCoreModel.ErrorText(ex)}";
            LocalEnvironmentNote.Text = message;
            ResultStatus.Text = message;
            UpdateMode();
        }
        finally { checkingTargets = false; }
    }

    private void InputChanged(object sender, TextChangedEventArgs e)
    {
        // TextChanged can arrive after the audit prefill has begun its asynchronous lookup.
        // That one programmatic change was already invalidated by PrefillAudit. Any user
        // edit, including an edit made while the lookup runs, still advances the generation.
        if (ReferenceEquals(sender, CommandInput) && pendingPrefillText is { } expected)
        {
            pendingPrefillText = null;
            if (CommandInput.Text == expected) return;
        }
        if (ReferenceEquals(sender, OutputLimitBox)) outputUnitNotice = "";
        InvalidatePreview();
    }
    private void ToggleLocal(object sender, RoutedEventArgs e)
    {
        if (ReferenceEquals(sender, LocalMode) && LocalMode.IsChecked != true) captureSelection = null;
        InvalidatePreview();
    }
    private void ModeChanged(object sender, SelectionChangedEventArgs e)
    {
        // SelectionChanged also bubbles from controls inside the Pivot. Only an actual change
        // of its selected mode invalidates a preview or an in-flight audit prefill.
        if (ready && displayedMode != ModeTabs.SelectedIndex) InvalidatePreview();
    }

    /// <summary>
    /// Shows the controls the current mode uses. The command box is shared, so switching a mode
    /// never clears what the user typed.
    /// </summary>
    private void UpdateMode()
    {
        if (closed || !ready) return;
        displayedMode = ModeTabs.SelectedIndex;
        bool local = LocalMode.IsChecked == true;
        bool batch = ModeTabs.SelectedIndex == 1;
        bool ping = ModeTabs.SelectedIndex == 2;
        SingleTarget.IsEnabled = !local && !batch && !ping;
        bool remoteCaptureRunning = RemoteCaptureRunning;
        LocalMode.IsEnabled = !remoteCaptureRunning;
        LocalTarget.IsEnabled = local && !batch && !ping && captureSelection?.Service == null;
        SinglePane.IsEnabled = !batch && !ping;
        ModeTabs.IsLocked = remoteCaptureRunning;
        PaintCaptureControls(local);
        bool container = local && captureSelection != null;
        PaintExecutionInput(container);
        bool inputValid = SingleInputProblem(container) == null;
        CommandInput.IsEnabled = !ping && !remoteCaptureRunning;
        bool targetValid = local ? LocalId() != null :
            SingleTarget.SelectedItem is string selectedHost && SelectedRoute(selectedHost) != null;
        bool commandValid = CommandInput.Text.Trim().Length > 0;
        bool boundRoutes = client.Supports("exec.bound_routes");
        RunSingleButton.IsEnabled = !batch && !ping && running == null && !choosingCapture && inputValid && targetValid && commandValid && (local || boundRoutes);
        bool batchRoutesValid = batchSelection.Count > 0 && batchSelection.All(name => SelectedRoute(name) != null);
        if (running == null && routeProxiesLoaded && !ping &&
            (batch ? batchSelection.Count > 0 && !batchRoutesValid : !local && SingleTarget.SelectedItem is string && !targetValid))
            ResultStatus.Text = "主机的跳板或代理配置无法解析，请刷新后重新选择；未执行命令。";
        if (running == null && !ping && !boundRoutes && (batch || !local))
            ResultStatus.Text = "当前 daemon 不支持绑定 SSH 目标，请升级 daemon；本地执行仍可用。";
        PreviewButton.IsEnabled = !ping && !remoteCaptureRunning && commandValid && (batch ? batchRoutesValid : targetValid && inputValid);
        SingleResults.Visibility = batch ? Visibility.Collapsed : Visibility.Visible;
        BatchResultsPanel.Visibility = batch ? Visibility.Visible : Visibility.Collapsed;
        int hidden = batchSelection.Count - BatchTargets.SelectedItems.Count;
        BatchSelectionNote.Text = $"已选 {batchSelection.Count} 台" + (hidden > 0 ? $"（{hidden} 台被筛选隐藏）" : "");
        RunBatchButton.IsEnabled = batch && running == null && batchRoutesValid && commandValid && boundRoutes;
        RunPingButton.IsEnabled = ping && running == null;
        bool tasks = client.Supports("exec.tasks");
        bool multiTasks = client.Supports("exec.multi_tasks");
        if (running == null && !ping && boundRoutes && !client.Supports("exec.tasks.bound_routes") &&
            (batch ? multiTasks : !local && tasks) && string.IsNullOrEmpty(ResultStatus.Text))
            ResultStatus.Text = "当前 daemon 不支持绑定后台任务目标，请升级 daemon；前台执行仍可用。";
        BackgroundSingleButton.Visibility = tasks ? Visibility.Visible : Visibility.Collapsed;
        BackgroundBatchButton.Visibility = multiTasks ? Visibility.Visible : Visibility.Collapsed;
        ToolTipService.SetToolTip(BackgroundSingleButton, client.Supports("exec.tasks.bound_routes")
            ? "由 daemon 托管；在活动 → 任务查看结果。" : "请升级 daemon 以绑定后台任务目标。");
        ToolTipService.SetToolTip(BackgroundBatchButton, client.Supports("exec.tasks.bound_routes")
            ? "为每台主机创建 daemon 托管任务。" : "请升级 daemon 以绑定后台任务目标。");
        BackgroundSingleButton.IsEnabled = tasks && client.Supports("exec.tasks.bound_routes") && !local && !batch && !ping && running == null && !confirmingSingleBackground &&
            inputValid && targetValid && commandValid;
        BackgroundBatchButton.IsEnabled = multiTasks && client.Supports("exec.tasks.bound_routes") && batch && running == null &&
            batchRoutesValid && CommandInput.Text.Trim().Length > 0;
        if (ping) return;
        RiskBadge.Text = "风险未知 · 预览后显示";
        RiskNotice.Text = "";
        PolicyText.Text = "";
    }

    private void RefreshPreview(object sender, RoutedEventArgs e) => _ = Preview();

    /// <summary>
    /// The badge comes from read-only routes: `/exec/preview` for a batch, `/risk/check` for one
    /// target. Neither executes, so previewing while typing cannot queue a command.
    /// </summary>
    private async Task Preview()
    {
        if (closed || previewing || ModeTabs.SelectedIndex == 2) return;
        string command = CommandInput.Text;
        if (command.Trim().Length == 0)
        {
            RiskBadge.Text = "风险未知 · 输入命令后预览";
            return;
        }
        previewing = true;
        int generation = previewGeneration;
        try
        {
            if (ModeTabs.SelectedIndex == 1)
            {
                var targets = SelectedBatchHosts();
                if (targets.Length == 0) { RiskBadge.Text = "未选择主机"; return; }
                var plan = await client.Preview(ExecutionModel.PreviewRequest(command, targets, null, [], null),
                    CancellationToken.None);
                if (closed || generation != previewGeneration) return;
                RiskBadge.Text = ExecutionModel.RiskLabel(plan.OverallRisk);
                var blocked = plan.Targets.Where(item => item.Blocked).Select(item => item.Host).ToArray();
                RiskNotice.Text = blocked.Length > 0 ? $"以下目标禁止执行：{string.Join("、", blocked)}"
                    : plan.RequiresApproval ? "整体高风险：执行会生成审批请求，需在审批侧栏批准。"
                    : plan.Warnings.Length == 0 ? "" : string.Join("；", plan.Warnings);
            }
            else
            {
                bool local = LocalMode.IsChecked == true;
                string host = local ? LocalId() ?? "" : (SingleTarget.SelectedItem as string ?? "");
                if (host.Length == 0) { RiskBadge.Text = "未选择目标"; return; }
                var capture = local ? captureSelection : null;
                if (!TrySingleRequest(host, command, capture != null, out var request)) return;
                request = capture?.BindRequest(request) ?? request with { ExpectedRoute = local ? null : SelectedRoute(host)?.Expectation };
                if (!CheckSingleRequestBody(request) ||
                    !await VerifyStdinFile(generation, local, host, CancellationToken.None)) return;
                if (!IsCurrentSingle(generation, local, host)) return;
                var service = capture?.Service;
                var check = service == null
                    ? await client.CheckRisk(command, host == "local" ? null : host, CancellationToken.None)
                    : await client.CheckRemoteContainerRisk(service, command, host, CancellationToken.None);
                if (closed || generation != previewGeneration) return;
                RiskBadge.Text = ExecutionModel.RiskLabel(check.RiskLevel);
                var (_, reason) = ExecutionModel.CanRun(check.RiskLevel, service == null && ForceToggle.IsChecked == true);
                RiskNotice.Text = reason ?? "";
            }
        }
        catch (Exception ex) { if (!closed && generation == previewGeneration) RiskNotice.Text = $"预览失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally { previewing = false; }
    }

    private async void LoadPolicy(object sender, RoutedEventArgs e)
    {
        if (LocalMode.IsChecked == true)
        {
            PolicyText.Text = captureSelection?.Service is { } service
                ? $"使用 {service.Alias} 的全局风险与审批规则。"
                : "本机执行没有主机策略；命令仍受 daemon 的全局风险与审批规则约束。";
            return;
        }
        if (SingleTarget.SelectedItem is not string host) { PolicyText.Text = "请先选择主机"; return; }
        try
        {
            var policy = await client.HostPolicy(host, CancellationToken.None);
            if (closed) return;
            PolicyText.Text = $"{host} · 低 {policy.Low} · 中 {policy.Medium} · 高 {policy.High}" +
                (policy.AiAllowed ? "" : " · 已禁止 Agent 执行") +
                (policy.RiskOverride == null ? "" : $" · 风险覆盖 {policy.RiskOverride}") +
                (policy.Policies.Length == 0 ? "" : $" · 策略 {string.Join("、", policy.Policies)}");
        }
        catch (Exception ex) { if (!closed) PolicyText.Text = $"读取策略失败 · {SharedCoreModel.ErrorText(ex)}"; }
    }

    /// <summary>Runs one command. The only place this window posts a single-target execution.</summary>
    private async void RunSingle(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || choosingCapture || ModeTabs.SelectedIndex != 0) return;
        string command = CommandInput.Text;
        if (command.Trim().Length == 0) { ResultStatus.Text = "请输入命令"; return; }
        bool local = LocalMode.IsChecked == true;
        if (!local && !client.Supports("exec.bound_routes"))
        { ResultStatus.Text = "当前 daemon 不支持绑定 SSH 目标，请升级 daemon；未执行命令。"; return; }
        string host = local ? LocalId() ?? ""
            : (SingleTarget.SelectedItem as string ?? "");
        if (host.Length == 0) { ResultStatus.Text = "请选择目标"; return; }
        var capture = local ? captureSelection : null;
        var remote = capture?.Service;
        if (!TrySingleRequest(host, command, capture != null, out var request)) return;
        int generation = previewGeneration;
        using var cancel = running = new CancellationTokenSource();
        bool dispatched = false;
        activeRunKind = "single";
        ResultStatus.Text = capture != null ? "等待确认容器目标…" : local ? "正在本机执行…" : "正在执行…";
        UpdateMode();
        try
        {
            // Re-read immediately before dispatch: a selected definition may have changed while
            // the window was open. A failed catalog read must never become the default local.
            if (capture != null)
            {
                if (!await ConfirmCapture(capture, command))
                {
                    if (!closed) ResultStatus.Text = "已取消容器运行。";
                    return;
                }
                if (!IsCurrentSingle(generation, local, host)) { ReportStalePreflight(); return; }
                string? refusal;
                try { refusal = await CheckCapture(capture, cancel.Token); }
                catch (Exception ex) when (ex is not OperationCanceledException)
                { refusal = $"无法核对容器 · {CaptureError(ex)}"; }
                if (!IsCurrentSingle(generation, local, host)) { ReportStalePreflight(); return; }
                if (refusal != null) { RefuseCapture(refusal); return; }
                request = capture.BindRequest(request);
                ClearCaptureOutput();
            }
            else if (local && client.Supports("local-environments.list"))
            {
                LocalEnvironment[] current;
                try { current = host.StartsWith("local:wsl:", StringComparison.Ordinal)
                    ? await client.ExecutionEnvironments(cancel.Token)
                    : await client.LocalEnvironments(cancel.Token); }
                catch (Exception ex) when (ex is not OperationCanceledException)
                {
                    if (!IsCurrentSingle(generation, local, host)) { ReportStalePreflight(); return; }
                    LocalTarget.SelectedItem = null;
                    LocalEnvironmentNote.Text = $"环境 {host} 的目录读取失败，请重新选择 · {SharedCoreModel.ErrorText(ex)}";
                    ResultStatus.Text = "无法验证目标，未执行命令";
                    return;
                }
                if (!current.Any(item => item.Id == host && item.Valid))
                {
                    if (!IsCurrentSingle(generation, local, host)) { ReportStalePreflight(); return; }
                    LocalTarget.SelectedItem = null;
                    LocalEnvironmentNote.Text = $"环境 {host} 已删除、更名或无效，请重新选择。";
                    ResultStatus.Text = "目标不可用，未执行命令";
                    return;
                }
            }
            else if (!local)
            {
                try
                {
                    var routes = await VerifyForegroundRoutes([host], cancel.Token);
                    request = request with { ExpectedRoute = routes[0].Expectation };
                }
                catch (ForegroundRouteChanged change)
                {
                    if (!IsCurrentSingle(generation, local, host)) { ReportStalePreflight(); return; }
                    AcceptFreshRouteDirectory(change);
                    SingleTarget.SelectedItem = null;
                    ResultStatus.Text = $"主机 {host} 的连接配置已变化，请重新选择；未执行命令。";
                    return;
                }
                catch (Exception ex) when (ex is not OperationCanceledException)
                {
                    if (!IsCurrentSingle(generation, local, host)) { ReportStalePreflight(); return; }
                    SingleTarget.SelectedItem = null;
                    ResultStatus.Text = $"无法读取主机 {host}，请重新选择；未执行命令 · {SharedCoreModel.ErrorText(ex)}";
                    return;
                }
            }
            if (!IsCurrentSingle(generation, local, host))
            { ResultStatus.Text = "目标已变化，未执行命令"; return; }
            if (!CheckSingleRequestBody(request) ||
                !await VerifyStdinFile(generation, local, host, cancel.Token)) return;
            if (remote != null)
            {
                ResultStatus.Text = $"正在 {remote.Alias} 执行；若需要审批，请在该服务处理。";
                var result = await client.ExecRemoteContainer(remote, request, cancel.Token, () =>
                {
                    ExecutionModel.RecordExecution();
                    dispatched = true;
                });
                if (closed) return;
                RenderResult(result);
                ResultStatus.Text = $"{remote.Alias} · {ResultStatus.Text}";
            }
            else
            {
                ExecutionModel.RecordExecution();
                dispatched = true;
                var result = local ? await client.LocalExec(request, cancel.Token)
                    : await client.Exec(request, cancel.Token);
                if (!closed) RenderResult(result);
            }
        }
        catch (DaemonApiException ex) when (capture != null && ContainerModel.CaptureRefusal(ex.Code) != null)
        {
            if (!closed)
            {
                string reason = ContainerModel.CaptureRefusal(ex.Code)!;
                if (IsCurrentSingle(generation, local, host)) RefuseCapture(reason);
                else ResultStatus.Text = $"{reason} daemon 未执行命令。";
            }
        }
        catch (DaemonApiException ex) when (remote != null && ex.Code is "remote_registry_changed" or "remote_instance_changed")
        {
            if (!closed) RefuseCapture(CaptureError(ex));
        }
        catch (ManagementResultUnknownException) when (remote != null)
        {
            if (!closed) ReportUnknownRemoteCapture(capture!);
        }
        catch (ManagementResultUnknownException ex) when (capture != null)
        {
            if (!closed) ResultStatus.Text = $"容器运行结果未确认 · {SharedCoreModel.ErrorText(ex)} 请先核对容器与审计记录。";
        }
        catch (DaemonApiException ex) when (ex.Code is "route_changed" or "route_unavailable")
        {
            if (!closed)
            {
                if (IsCurrentSingle(generation, local, host)) SingleTarget.SelectedItem = null;
                ResultStatus.Text = ex.Code == "route_unavailable"
                    ? $"无法核验主机 {host} 的连接配置，请刷新并重新选择；daemon 未执行命令。"
                    : $"主机 {host} 的连接配置已变化，请刷新并重新选择；daemon 未执行命令。";
            }
        }
        catch (OperationCanceledException)
        {
            if (closed) return;
            if (remote != null && dispatched) ReportUnknownRemoteCapture(capture!);
            else ResultStatus.Text = !dispatched && capture != null ? "已取消容器请求，未执行命令。" : "已取消请求；结果未确认";
        }
        catch (Exception ex)
        {
            if (!closed)
                ResultStatus.Text = remote == null ? $"执行失败 · {SharedCoreModel.ErrorText(ex)}"
                    : $"{remote.Alias} · {(dispatched ? "执行失败" : "未执行命令")} · {CaptureError(ex)}";
        }
        finally
        {
            running = null;
            activeRunKind = null;
            activeRequestId = null;
            if (!closed) UpdateMode();
        }
    }

    private void RenderResult(ExecResult result)
    {
        ResultStatus.Text = $"{result.Host} · {result.Outcome} · {result.DurationMs} ms · " +
            ExecutionModel.RiskLabel(result.RiskLevel) +
            (result.Truncated ? $" · 输出已截断（丢弃 {result.DroppedBytes:N0} 字节）" : "") +
            (result.RiskUnclassified ? " · 命令语言未经风险分类" : "");
        OutputBox.Text = result.Stdout;
        ErrorBox.Text = result.Stderr;
        AutomationProperties.SetHelpText(OutputBox, result.Stdout);
        AutomationProperties.SetHelpText(ErrorBox, result.Stderr);
    }

    private int? TimeoutSeconds() =>
        int.TryParse(TimeoutBox.Text.Trim(), out int seconds) && seconds > 0 ? seconds : null;

    /// <summary>Runs the batch. Comparison is computed from these results, never re-executed.</summary>
    private async void RunBatch(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || ModeTabs.SelectedIndex != 1) return;
        var targets = SelectedBatchHosts();
        if (targets.Length == 0) { ResultStatus.Text = "请选择至少一台主机"; return; }
        if (!client.Supports("exec.bound_routes"))
        { ResultStatus.Text = "当前 daemon 不支持绑定 SSH 目标，请升级 daemon；未执行命令。"; return; }
        string command = CommandInput.Text;
        if (command.Trim().Length == 0) { ResultStatus.Text = "请输入命令"; return; }
        int generation = previewGeneration;
        using var cancel = running = new CancellationTokenSource();
        activeRunKind = "batch";
        ResultStatus.Text = $"正在向 {targets.Length} 台主机执行…";
        UpdateMode();
        try
        {
            SharedHostRoute[] routes;
            try { routes = await VerifyForegroundRoutes(targets, cancel.Token); }
            catch (ForegroundRouteChanged change)
            {
                if (!IsCurrentBatch(generation)) { ReportStalePreflight(); return; }
                AcceptFreshRouteDirectory(change);
                ClearBatchSelection(this, new RoutedEventArgs());
                ResultStatus.Text = "主机、跳板或代理配置已变化，请重新选择；未执行命令。";
                return;
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                if (!IsCurrentBatch(generation)) { ReportStalePreflight(); return; }
                ClearBatchSelection(this, new RoutedEventArgs());
                ResultStatus.Text = $"无法读取主机列表，请重新选择；未执行命令 · {SharedCoreModel.ErrorText(ex)}";
                return;
            }
            if (!IsCurrentBatch(generation)) { if (!closed) ResultStatus.Text = "执行参数已变化，未执行命令"; return; }
            ExecutionModel.RecordExecution();
            var batchRequest = new ExecMultiRequest(targets, command,
                ForceToggle.IsChecked == true, TimeoutSeconds())
            { ExpectedRoutes = routes.Select(route => route.Expectation).ToArray() };
            if (client.Supports("exec.multi_grouped"))
                batchRequest = batchRequest with { StrictPreflight = true, Grouped = true };
            var batch = await client.ExecMulti(batchRequest, cancel.Token);
            if (closed) return;
            var recorded = new ExecutionBatch(command, targets, ExecutionModel.RestoreRows(targets, batch), DateTimeOffset.Now, batch.TotalDurationMs);
            batches.Insert(0, recorded);
            BatchHistory.ItemsSource = batches.Select((item, index) =>
                $"{index + 1}. {item.At:HH:mm:ss} · {item.Command}").ToArray();
            BatchHistory.SelectedIndex = 0;
            ResultStatus.Text = $"{batch.TotalHosts} 台 · 成功 {batch.Successful} · 失败 {batch.Failed}" +
                (batch.Skipped > 0 ? $" · 跳过 {batch.Skipped}" : "") +
                (batch.StoppedEarly ? " · 触发提前停止" : "") + $" · {batch.TotalDurationMs} ms";
            RenderBatch(recorded);
        }
        catch (DaemonApiException ex) when (ex.Code is "route_changed" or "route_unavailable")
        {
            if (!closed)
            {
                if (IsCurrentBatch(generation)) ClearBatchSelection(this, new RoutedEventArgs());
                ResultStatus.Text = ex.Code == "route_unavailable"
                    ? "无法核验目标连接配置，请刷新并重新选择；daemon 未执行命令。"
                    : "主机、跳板或代理配置已变化，请刷新并重新选择；daemon 未执行命令。";
            }
        }
        catch (OperationCanceledException) { if (!closed) ResultStatus.Text = "已取消请求；结果未确认"; }
        catch (Exception ex) { if (!closed) ResultStatus.Text = $"批量执行失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally
        {
            running = null;
            activeRunKind = null;
            activeRequestId = null;
            if (!closed) UpdateMode();
        }
    }

    private void BatchSelected(object sender, SelectionChangedEventArgs e) => RenderBatch(CurrentBatch());

    private void FilterResults(object sender, RoutedEventArgs e) => RenderBatch(CurrentBatch());

    private ExecutionBatch? CurrentBatch() =>
        BatchHistory.SelectedIndex >= 0 && BatchHistory.SelectedIndex < batches.Count
            ? batches[BatchHistory.SelectedIndex] : batches.FirstOrDefault();

    /// <summary>Renders a captured batch. Purely local: it cannot start a command.</summary>
    private void RenderBatch(ExecutionBatch? batch)
    {
        BatchResults.ItemsSource = null;
        ComparisonBox.Text = "";
        if (batch == null) return;
        bool failuresOnly = FailuresOnly.IsChecked == true;
        BatchResults.ItemsSource = ExecutionModel.Filter(batch.Results, failuresOnly)
            .Select(item => item.Result is { } result
                ? $"{item.Host}   {result.Outcome}   {result.DurationMs} ms{(result.Truncated ? "   [截断]" : "")}" +
                  (item.Error == null && item.ErrorDetails == null ? "" : $"\n{ExecutionModel.FailureDetail(item)}") +
                  $"\n{ExecutionModel.Summarize(result.Stdout)}"
                : $"{item.Host}   未返回结果   {ExecutionModel.FailureDetail(item)}")
            .ToArray();
        var comparison = ExecutionModel.Compare(batch.Results);
        var lines = new List<string> { comparison.Summary, "", "退出码分组：" };
        lines.AddRange(comparison.ExitCodeGroups.Select(group =>
            $"· 退出码 {group.ExitCode?.ToString() ?? "无"} · {string.Join("、", group.Hosts)}"));
        lines.Add("");
        lines.Add($"标准输出 {(comparison.StdoutComparison.Identical ? "一致" : "有差异")}");
        lines.AddRange(comparison.StdoutComparison.Diffs.Select(diff =>
            $"· {diff.Host} · {(diff.DiffersFromFirst ? "与首台不同" : "与首台相同")} · {diff.OutputSummary}"));
        if (!comparison.StdoutComparison.Identical && comparison.StdoutComparison.CommonPrefix.Length > 0)
            lines.Add($"共同前缀：\n{comparison.StdoutComparison.CommonPrefix}");
        lines.Add("");
        lines.Add($"标准错误 {(comparison.StderrComparison.Identical ? "一致" : "有差异")}");
        lines.AddRange(comparison.StderrComparison.Diffs.Select(diff =>
            $"· {diff.Host} · {(diff.DiffersFromFirst ? "与首台不同" : "与首台相同")} · {diff.OutputSummary}"));
        var usable = batch.Results.Where(item => item.Result != null).ToArray();
        lines.Add("");
        lines.Add("相同结果分组（退出码、标准输出与标准错误）：");
        foreach (var group in usable.GroupBy(item => (item.Result!.ExitCode, item.Result.Stdout, item.Result.Stderr)))
            lines.Add($"· {string.Join("、", group.Select(item => item.Host))}" +
                (group.Any(item => item.Result!.Truncated) ? " · 输出截断，完整结果未知" : ""));
        if (usable.Length > 1)
        {
            var baseline = usable[0];
            foreach (var item in usable.Skip(1))
            {
                lines.Add($"\n{item.Host} 与基准 {baseline.Host} · 标准输出：");
                lines.Add(ExecutionModel.LineDiff(baseline.Result!.Stdout, item.Result!.Stdout));
                lines.Add("标准错误：");
                lines.Add(ExecutionModel.LineDiff(baseline.Result.Stderr, item.Result.Stderr));
            }
        }
        lines.Add("");
        lines.Add("以上对比由本窗口已捕获的结果计算，没有重新执行命令。");
        ComparisonBox.Text = string.Join("\n", lines);
        // A read-only TextBlock's text is not its automation Name, so the comparison is also
        // published as accessible help text — that is what a screen reader and the test read.
        AutomationProperties.SetHelpText(ComparisonBox, ComparisonBox.Text);
    }

    /// <summary>Ping is a probe, not an execution: it never increments the execution counter.</summary>
    private async void RunPing(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || ModeTabs.SelectedIndex != 2) return;
        var targets = PingTargets.SelectedItems.OfType<string>().ToArray();
        if (targets.Length == 0) { PingStatus.Text = "请选择至少一台主机"; return; }
        using var cancel = running = new CancellationTokenSource();
        activeRunKind = "ping";
        PingStatus.Text = "正在探测…";
        UpdateMode();
        try
        {
            var results = await client.Ping(targets, TimeoutSeconds(), cancel.Token);
            if (closed) return;
            bool problemsOnly = PingProblemsOnly.IsChecked == true;
            var shown = problemsOnly ? results.Where(item => !item.Reachable).ToArray() : results;
            PingList.ItemsSource = shown.Select(item => item.Reachable
                ? $"{item.Host}   可达   {item.LatencyMs?.ToString() ?? "—"} ms"
                : $"{item.Host}   不可达   {item.Error}").ToArray();
            PingStatus.Text = $"{results.Length} 台 · 可达 {results.Count(item => item.Reachable)} · " +
                $"不可达 {results.Count(item => !item.Reachable)}";
        }
        catch (OperationCanceledException) { if (!closed) PingStatus.Text = "已取消探测"; }
        catch (Exception ex) { if (!closed) PingStatus.Text = $"探测失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally
        {
            running = null;
            activeRunKind = null;
            activeRequestId = null;
            if (!closed) UpdateMode();
        }
    }

    /// <summary>Freezes the host/jump/proxy route from this window's snapshot and rechecks it
    /// against the daemon's current config after the operator confirms.</summary>
    private async Task VerifyBackgroundRoutes(SharedHostRoute[] frozen, CancellationToken ct)
    {
        await client.Verify(ct);
        var currentHosts = await client.Hosts(ct);
        var currentProxies = frozen.Any(route => route.Proxies.Length > 0) ? await client.Proxies(ct) : [];
        if (!frozen.All(route => route.Matches(currentHosts, currentProxies)))
            throw new InvalidOperationException("主机、跳板或代理配置已变化，请重新选择目标。");
    }

    private async Task<bool> ConfirmBackground(string title, string detail)
    {
        if (closed) return false;
        var summary = new TextBlock { Text = detail, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(summary, "ExecBackgroundSummary");
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = title,
            Content = new ScrollViewer { MaxHeight = 360, Content = summary },
            PrimaryButtonText = "启动后台任务",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    private async Task<SharedHostRoute[]?> PrepareBackgroundTargets(string[] aliases, CancellationToken ct)
    {
        try
        {
            var proxies = await client.Proxies(ct);
            var routes = aliases.Select(alias => SharedHostRoute.Create(alias, hosts, proxies)).ToArray();
            if (routes.Any(route => route == null))
            {
                RiskNotice.Text = "目标主机的跳板或代理配置无法解析，请刷新主机配置后再试。";
                return null;
            }
            return routes.Select(route => route!).ToArray();
        }
        catch (Exception error)
        {
            if (!closed) RiskNotice.Text = $"读取主机连接配置失败 · {SharedCoreModel.ErrorText(error)}";
            return null;
        }
    }

    private async void RunSingleBackground(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || confirmingSingleBackground || ModeTabs.SelectedIndex != 0 ||
            LocalMode.IsChecked == true || !client.Supports("exec.tasks.bound_routes")) return;
        confirmingSingleBackground = true;
        BackgroundSingleButton.IsEnabled = false;
        try { await ConfirmAndRunSingleBackground(); }
        finally
        {
            confirmingSingleBackground = false;
            if (!closed) UpdateMode();
        }
    }

    private async Task ConfirmAndRunSingleBackground()
    {
        if (SingleTarget.SelectedItem is not string host || !client.Supports("exec.tasks")) return;
        string command = CommandInput.Text;
        if (command.Trim().Length == 0) { RiskNotice.Text = "请输入命令"; return; }
        if (!TrySingleRequest(host, command, false, out var request)) return;
        int generation = previewGeneration;
        using var probe = new CancellationTokenSource();
        if (await PrepareBackgroundTargets([host], probe.Token) is not { } frozen) return;
        if (!IsCurrentSingle(generation, false, host)) { ReportStalePreflight(); return; }
        var route = frozen[0];
        var id = Guid.NewGuid().ToString("D");
        request = request with { RequestId = id, Source = "native", ExpectedRoute = route.Expectation };
        if (!CheckSingleRequestBody(request) || !await VerifyStdinFile(generation, false, host, probe.Token)) return;
        string detail = $"{host} · {route.Address}\n链路：{route.ChainSummary()}\n{command}\n" +
            $"强制：{(request.Force == true ? "是" : "否")} · 超时：{request.TimeoutSecs?.ToString() ?? "默认"} 秒\n" +
            $"{BackgroundInputSummary(request)}\n任务由 daemon 托管；确认后只提交一次，关闭本窗口不会取消任务。";
        if (!await ConfirmBackground("后台执行", detail) || closed || running != null) return;
        if (!IsCurrentSingle(generation, false, host)) { ReportStalePreflight(); return; }
        using var cancel = running = new CancellationTokenSource();
        activeRunKind = "bg-single";
        activeRequestId = id;
        RiskNotice.Text = "";
        ResultStatus.Text = "正在提交后台任务…";
        UpdateMode();
        bool submitting = false;
        try
        {
            await VerifyBackgroundRoutes(frozen, cancel.Token);
            if (!IsCurrentSingle(generation, false, host)) { ReportStalePreflight(); return; }
            if (!await VerifyStdinFile(generation, false, host, cancel.Token)) return;
            cancel.Token.ThrowIfCancellationRequested();
            submitting = true;
            var task = await client.StartTask(request, cancel.Token);
            lastRequestId = id;
            unconfirmedRequestId = null;
            if (recoverableRequestId == id) { recoverableRequestId = null; recoverableRequestInstance = null; }
            if (closed) return;
            ResultStatus.Text = $"已提交后台任务 · {task.Host} · {task.StatusTitle} · {task.TaskId}" +
                (task.Created == false ? "（按请求 ID 返回已有任务）" : "");
            OutputBox.Text = "";
            ErrorBox.Text = "";
            MainWindow.Active?.OpenSharedJobs();
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested)
        {
            if (!submitting)
            {
                if (!closed) ResultStatus.Text = "已取消，未提交后台任务。";
                return;
            }
            lastRequestId = id;
            unconfirmedRequestId = id;
            recoverableRequestId = id;
            recoverableRequestInstance = client.IdentityKey;
            if (!closed) ResultStatus.Text = $"后台任务提交已停止等待；结果可能已生效，请到「活动 → 任务」核对请求 ID {id}";
        }
        catch (ManagementResultUnknownException error)
        {
            lastRequestId = id;
            unconfirmedRequestId = id;
            recoverableRequestId = id;
            recoverableRequestInstance = client.IdentityKey;
            if (!closed)
            {
                ResultStatus.Text = $"{SharedCoreModel.ErrorText(error)} 请求 ID {id}；不会自动重发，请到「活动 → 任务」核对。";
                MainWindow.Active?.OpenSharedJobs(id);
            }
        }
        catch (Exception ex)
        {
            if (!closed) ResultStatus.Text = $"后台任务提交失败 · {SharedCoreModel.ErrorText(ex)} · 请求 ID {id}";
        }
        finally
        {
            running = null;
            activeRunKind = null;
            activeRequestId = null;
            if (!closed) UpdateMode();
        }
    }

    private async void RunBatchBackground(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || ModeTabs.SelectedIndex != 1 || !client.Supports("exec.multi_tasks") ||
            !client.Supports("exec.tasks.bound_routes")) return;
        var targets = SelectedBatchHosts();
        if (targets.Length == 0) { RiskNotice.Text = "请选择至少一台主机"; return; }
        string command = CommandInput.Text;
        if (command.Trim().Length == 0) { RiskNotice.Text = "请输入命令"; return; }
        bool force = ForceToggle.IsChecked == true;
        int? timeout = TimeoutSeconds();
        int generation = previewGeneration;
        using var probe = new CancellationTokenSource();
        if (await PrepareBackgroundTargets(targets, probe.Token) is not { } frozen) return;
        if (!IsCurrentBatch(generation)) { ReportStalePreflight(); return; }
        string routes = string.Join("\n", frozen.Select(route => $"· {route.Host.Name} · {route.Address} · {route.ChainSummary()}"));
        string detail = $"{targets.Length} 台主机：\n{routes}\n命令：\n{command}\n" +
            $"强制：{(force ? "是" : "否")} · 超时：{timeout?.ToString() ?? "默认"} 秒\n" +
            "为每台主机各创建一个 daemon 托管任务；确认后只提交一次，结果在「活动 → 任务」查看。";
        if (!await ConfirmBackground("后台批量执行", detail) || closed) return;
        if (!IsCurrentBatch(generation)) { ReportStalePreflight(); return; }
        var id = Guid.NewGuid().ToString("D");
        using var cancel = running = new CancellationTokenSource();
        activeRunKind = "bg-batch";
        activeRequestId = id;
        RiskNotice.Text = "";
        ResultStatus.Text = "正在提交后台批量任务…";
        UpdateMode();
        try
        {
            await VerifyBackgroundRoutes(frozen, cancel.Token);
            if (!IsCurrentBatch(generation)) { ReportStalePreflight(); return; }
            var request = new ExecMultiRequest(targets, command, force, timeout)
            {
                RequestId = id,
                StrictPreflight = true,
                Grouped = true,
                Source = "native",
                ExpectedRoutes = frozen.Select(route => route.Expectation).ToArray()
            };
            var report = await client.StartTaskMulti(request, cancel.Token);
            lastRequestId = id;
            unconfirmedRequestId = null;
            if (recoverableRequestId == id) { recoverableRequestId = null; recoverableRequestInstance = null; }
            if (closed) return;
            int started = report.Results.Count(row => row.Task != null);
            var failures = report.Results.Where(row => row.Error != null)
                .Select(row => $"{row.Host}: {row.Error!.Text}").ToArray();
            ResultStatus.Text = $"已提交后台任务 {started}/{targets.Length} 台 · 请求 ID {report.RequestId ?? id}" +
                (failures.Length == 0 ? "" : $" · 未创建：{string.Join("；", failures)}");
            MainWindow.Active?.OpenSharedJobs(id);
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested)
        {
            lastRequestId = id;
            unconfirmedRequestId = id;
            recoverableRequestId = id;
            recoverableRequestInstance = client.IdentityKey;
            if (!closed)
            {
                ResultStatus.Text = $"后台批量提交已停止等待；结果可能已生效，请到「活动 → 任务」核对请求 ID {id}";
                MainWindow.Active?.OpenSharedJobs(id);
            }
        }
        catch (ManagementResultUnknownException error)
        {
            lastRequestId = id;
            unconfirmedRequestId = id;
            recoverableRequestId = id;
            recoverableRequestInstance = client.IdentityKey;
            if (!closed)
            {
                ResultStatus.Text = $"{SharedCoreModel.ErrorText(error)} 请求 ID {id}；不会自动重发，请到「活动 → 任务」核对。";
                MainWindow.Active?.OpenSharedJobs(id);
            }
        }
        catch (Exception ex)
        {
            if (!closed) ResultStatus.Text = $"后台批量提交失败 · {SharedCoreModel.ErrorText(ex)} · 请求 ID {id}";
        }
        finally
        {
            running = null;
            activeRunKind = null;
            activeRequestId = null;
            if (!closed) UpdateMode();
        }
    }

    private void CopyResult(object sender, RoutedEventArgs e)
    {
        string text = ModeTabs.SelectedIndex == 1 ? ComparisonBox.Text : OutputBox.Text + ErrorBox.Text;
        var data = new Windows.ApplicationModel.DataTransfer.DataPackage();
        data.SetText(text);
        Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(data);
        ResultStatus.Text = "已复制当前结果";
    }

    private void CloseWindow(object sender, RoutedEventArgs e) => Close();
}
