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
    private readonly HostEntry[] hosts;
    private readonly List<ExecutionBatch> batches = [];
    private CancellationTokenSource? running;
    private bool closed, previewing;

    internal static ExecutionWindow? Open { get; private set; }

    /// <summary>Closes the window if open; the main window calls this so the process can exit.</summary>
    internal static void CloseIfOpen() => Open?.Close();

    /// <summary>Opens the singleton, or brings the existing one forward and points it at a host.</summary>
    internal static ExecutionWindow Show(DaemonClient client, HostEntry[] hosts, string? host)
    {
        if (Open is { } existing)
        {
            existing.Preselect(host);
            existing.Activate();
            return existing;
        }
        var window = new ExecutionWindow(client, hosts, host);
        Open = window;
        window.Activate();
        return window;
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
        Closed += (_, _) =>
        {
            closed = true;
            running?.Cancel();
            Open = null;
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
        LocalTarget.ItemsSource = ExecutionModel.LocalTargets;
        LocalTarget.SelectedItem = ExecutionModel.LocalTargets[0];
        _ = LoadLocalEnvironments();
        BatchTags.Text = string.Join(", ", hosts.SelectMany(item => item.Tags ?? [])
            .Distinct(StringComparer.Ordinal).OrderBy(tag => tag, StringComparer.Ordinal));
        PingTargets.ItemsSource = names;
    }

    /// <summary>
    /// Loads the real environment catalog: built-ins plus the custom `local:<id>` definitions,
    /// including ones that failed validation. An invalid definition is shown but cannot be picked,
    /// because sending a command to an environment that will not resolve is worse than hiding it.
    /// </summary>
    private async Task LoadLocalEnvironments()
    {
        if (!client.Supports("local-environments.list")) return;
        try
        {
            var environments = await client.LocalEnvironments(CancellationToken.None);
            if (closed || environments.Length == 0) return;
            string? keep = (LocalTarget.SelectedItem as LocalEnvironment)?.Id
                ?? LocalTarget.SelectedItem as string;
            LocalTarget.ItemsSource = environments;
            var usable = environments.FirstOrDefault(item => item.Valid && item.Id == keep)
                ?? environments.FirstOrDefault(item => item.Valid);
            LocalTarget.SelectedItem = usable;
            LocalEnvironmentNote.Text = environments.Any(item => !item.Valid)
                ? $"{environments.Count(item => !item.Valid)} 个自定义环境定义无效，已禁用（悬停查看原因）"
                : $"{environments.Count(item => item.Builtin)} 个内置 · " +
                  $"{environments.Count(item => !item.Builtin)} 个自定义";
            AutomationProperties.SetHelpText(LocalEnvironmentNote, LocalEnvironmentNote.Text);
        }
        catch (Exception)
        {
            // A failure leaves the static fallback in place; the picker stays usable.
        }
    }

    private void Preselect(string? host)
    {
        if (host != null && hosts.Any(item => item.Name == host))
        {
            SingleTarget.SelectedItem = host;
            BatchTargets.SelectedItems.Clear();
            BatchTargets.SelectedItems.Add(host);
            PingTargets.SelectedItems.Clear();
            PingTargets.SelectedItems.Add(host);
        }
        else if (SingleTarget.SelectedItem == null && SingleTarget.Items.Count > 0)
            SingleTarget.SelectedIndex = 0;
        UpdateMode();
    }

    /// <summary>Fills the command box from a terminal selection; it never runs anything.</summary>
    internal void Prefill(string command)
    {
        if (closed) return;
        CommandInput.Text = command;
        ModeTabs.SelectedIndex = 0;
        CommandInput.Focus(FocusState.Programmatic);
    }

    private void TargetChanged(object sender, SelectionChangedEventArgs e) => UpdateMode();

    private void ToggleLocal(object sender, RoutedEventArgs e) => UpdateMode();

    private void ModeChanged(object sender, SelectionChangedEventArgs e) => UpdateMode();

    /// <summary>
    /// Shows the controls the current mode uses. The command box is shared, so switching a mode
    /// never clears what the user typed.
    /// </summary>
    private void UpdateMode()
    {
        if (closed) return;
        bool local = LocalMode.IsChecked == true;
        bool batch = ModeTabs.SelectedIndex == 1;
        bool ping = ModeTabs.SelectedIndex == 2;
        SingleTarget.IsEnabled = !local && !batch && !ping;
        LocalTarget.IsEnabled = local && !batch && !ping;
        SinglePane.IsEnabled = !batch && !ping;
        CommandInput.IsEnabled = !ping;
        RunSingleButton.IsEnabled = !batch && !ping && running == null;
        PreviewButton.IsEnabled = !ping;
        SingleResults.Visibility = batch ? Visibility.Collapsed : Visibility.Visible;
        BatchResultsPanel.Visibility = batch ? Visibility.Visible : Visibility.Collapsed;
        RunBatchButton.IsEnabled = batch && running == null;
        RunPingButton.IsEnabled = ping && running == null;
        bool tasks = client.Supports("exec.tasks");
        bool multiTasks = client.Supports("exec.multi_tasks");
        BackgroundSingleButton.Visibility = tasks ? Visibility.Visible : Visibility.Collapsed;
        BackgroundBatchButton.Visibility = multiTasks ? Visibility.Visible : Visibility.Collapsed;
        BackgroundSingleButton.IsEnabled = tasks && !local && !batch && !ping && running == null &&
            SingleTarget.SelectedItem is string && CommandInput.Text.Trim().Length > 0;
        BackgroundBatchButton.IsEnabled = multiTasks && batch && running == null &&
            BatchTargets.SelectedItems.Count > 0 && CommandInput.Text.Trim().Length > 0;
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
        try
        {
            if (ModeTabs.SelectedIndex == 1)
            {
                var targets = BatchTargets.SelectedItems.OfType<string>().ToArray();
                if (targets.Length == 0) { RiskBadge.Text = "未选择主机"; return; }
                var plan = await client.Preview(ExecutionModel.PreviewRequest(command, targets, null, [], null),
                    CancellationToken.None);
                if (closed) return;
                RiskBadge.Text = ExecutionModel.RiskLabel(plan.OverallRisk);
                var blocked = plan.Targets.Where(item => item.Blocked).Select(item => item.Host).ToArray();
                RiskNotice.Text = blocked.Length > 0 ? $"以下目标禁止执行：{string.Join("、", blocked)}"
                    : plan.RequiresApproval ? "整体高风险：执行会生成审批请求，需在审批侧栏批准。"
                    : plan.Warnings.Length == 0 ? "" : string.Join("；", plan.Warnings);
            }
            else
            {
                string host = LocalMode.IsChecked == true
                    ? (LocalTarget.SelectedItem as LocalEnvironment)?.Id ?? LocalTarget.SelectedItem as string ?? "local"
                    : (SingleTarget.SelectedItem as string ?? "");
                if (host.Length == 0) { RiskBadge.Text = "未选择目标"; return; }
                var check = await client.CheckRisk(command, ExecutionModel.IsLocal(host) ? null : host,
                    CancellationToken.None);
                if (closed) return;
                RiskBadge.Text = ExecutionModel.RiskLabel(check.RiskLevel);
                var (_, reason) = ExecutionModel.CanRun(check.RiskLevel, ForceToggle.IsChecked == true);
                RiskNotice.Text = reason ?? "";
            }
        }
        catch (Exception ex) { if (!closed) RiskNotice.Text = $"预览失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally { previewing = false; }
    }

    private async void LoadPolicy(object sender, RoutedEventArgs e)
    {
        if (LocalMode.IsChecked == true)
        {
            PolicyText.Text = "本机执行没有主机策略；命令仍受 daemon 的全局风险与审批规则约束。";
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
        if (closed || running != null || ModeTabs.SelectedIndex != 0) return;
        string command = CommandInput.Text;
        if (command.Trim().Length == 0) { ResultStatus.Text = "请输入命令"; return; }
        bool local = LocalMode.IsChecked == true;
        string host = local ? (LocalTarget.SelectedItem as LocalEnvironment)?.Id ?? LocalTarget.SelectedItem as string ?? "local"
            : (SingleTarget.SelectedItem as string ?? "");
        if (host.Length == 0) { ResultStatus.Text = "请选择目标"; return; }
        var request = new ExecRequest(host, command, ForceToggle.IsChecked == true,
            TimeoutSeconds(), StdinBox.Text.Length == 0 ? null : StdinBox.Text, MaxOutputBytes());
        using var cancel = running = new CancellationTokenSource();
        ResultStatus.Text = local ? "正在本机执行…" : "正在执行…";
        UpdateMode();
        try
        {
            ExecutionModel.RecordExecution();
            var result = local ? await client.LocalExec(request, cancel.Token)
                : await client.Exec(request, cancel.Token);
            if (closed) return;
            RenderResult(result);
        }
        catch (OperationCanceledException) { if (!closed) ResultStatus.Text = "已取消请求；结果未确认"; }
        catch (Exception ex) { if (!closed) ResultStatus.Text = $"执行失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally
        {
            running = null;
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

    private int? MaxOutputBytes() =>
        int.TryParse(OutputLimitBox.Text.Trim(), out int bytes) && bytes > 0 ? bytes : null;

    /// <summary>Runs the batch. Comparison is computed from these results, never re-executed.</summary>
    private async void RunBatch(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || ModeTabs.SelectedIndex != 1) return;
        var targets = BatchTargets.SelectedItems.OfType<string>().ToArray();
        if (targets.Length == 0) { ResultStatus.Text = "请选择至少一台主机"; return; }
        string command = CommandInput.Text;
        if (command.Trim().Length == 0) { ResultStatus.Text = "请输入命令"; return; }
        using var cancel = running = new CancellationTokenSource();
        ResultStatus.Text = $"正在向 {targets.Length} 台主机执行…";
        UpdateMode();
        try
        {
            ExecutionModel.RecordExecution();
            var batchRequest = new ExecMultiRequest(targets, command,
                ForceToggle.IsChecked == true, TimeoutSeconds());
            if (client.Supports("exec.multi_grouped"))
                batchRequest = batchRequest with { StrictPreflight = true, Grouped = true };
            var batch = await client.ExecMulti(batchRequest, cancel.Token);
            if (closed) return;
            var recorded = new ExecutionBatch(command, targets, batch.Results, DateTimeOffset.Now, batch.TotalDurationMs);
            batches.Insert(0, recorded);
            BatchHistory.ItemsSource = batches.Select((item, index) =>
                $"{index + 1}. {item.At:HH:mm:ss} · {item.Command}").ToArray();
            BatchHistory.SelectedIndex = 0;
            ResultStatus.Text = $"{batch.TotalHosts} 台 · 成功 {batch.Successful} · 失败 {batch.Failed}" +
                (batch.Skipped > 0 ? $" · 跳过 {batch.Skipped}" : "") +
                (batch.StoppedEarly ? " · 触发提前停止" : "") + $" · {batch.TotalDurationMs} ms";
            RenderBatch(recorded);
        }
        catch (OperationCanceledException) { if (!closed) ResultStatus.Text = "已取消请求；结果未确认"; }
        catch (Exception ex) { if (!closed) ResultStatus.Text = $"批量执行失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally
        {
            running = null;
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
            if (!closed) UpdateMode();
        }
    }

    /// <summary>Freezes the host/jump/proxy route from this window's snapshot and rechecks it
    /// against the daemon's current config after the operator confirms.</summary>
    private async Task<SharedHostRoute[]> VerifyBackgroundRoutes(string[] aliases, HostProxy[] proxies, CancellationToken ct)
    {
        var frozen = aliases.Select(alias => SharedHostRoute.Create(alias, hosts, proxies) ??
            throw new InvalidOperationException($"主机 {alias} 的跳板或代理配置无法解析")).ToArray();
        await client.Verify(ct);
        var currentHosts = await client.Hosts(ct);
        var currentProxies = frozen.Any(route => route.Proxies.Length > 0) ? await client.Proxies(ct) : [];
        if (!frozen.All(route => route.Matches(currentHosts, currentProxies)))
            throw new InvalidOperationException("主机、跳板或代理配置已变化，请重新选择目标。");
        return frozen;
    }

    private async Task<bool> ConfirmBackground(string title, string detail)
    {
        if (closed) return false;
        var dialog = new ContentDialog
        {
            XamlRoot = Content.XamlRoot,
            Title = title,
            Content = new ScrollViewer
            {
                MaxHeight = 360,
                Content = new TextBlock { Text = detail, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }
            },
            PrimaryButtonText = "启动后台任务",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        return await dialog.ShowAsync() == ContentDialogResult.Primary;
    }

    private async Task<HostProxy[]?> PrepareBackgroundTargets(string[] aliases, CancellationToken ct)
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
            return proxies;
        }
        catch (Exception error)
        {
            if (!closed) RiskNotice.Text = $"读取主机连接配置失败 · {SharedCoreModel.ErrorText(error)}";
            return null;
        }
    }

    private async void RunSingleBackground(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || ModeTabs.SelectedIndex != 0 || LocalMode.IsChecked == true) return;
        if (SingleTarget.SelectedItem is not string host || !client.Supports("exec.tasks")) return;
        string command = CommandInput.Text;
        if (command.Trim().Length == 0) { RiskNotice.Text = "请输入命令"; return; }
        bool force = ForceToggle.IsChecked == true;
        int? timeout = TimeoutSeconds();
        string? stdin = StdinBox.Text.Length == 0 ? null : StdinBox.Text;
        int? maxBytes = MaxOutputBytes();
        using var probe = new CancellationTokenSource();
        if (await PrepareBackgroundTargets([host], probe.Token) is not { } proxies) return;
        var route = SharedHostRoute.Create(host, hosts, proxies);
        if (route == null) { if (!closed) RiskNotice.Text = "目标主机的连接配置无法解析"; return; }
        string detail = $"{host} · {route.Address}\n链路：{route.ChainSummary()}\n{command}\n" +
            $"强制：{(force ? "是" : "否")} · 超时：{timeout?.ToString() ?? "默认"} 秒 · 输出上限：{maxBytes?.ToString() ?? "默认"} 字节\n" +
            "任务由 daemon 托管；确认后只提交一次，关闭本窗口不会取消任务。";
        if (!await ConfirmBackground("后台执行", detail) || closed) return;
        var id = Guid.NewGuid().ToString("D");
        using var cancel = running = new CancellationTokenSource();
        RiskNotice.Text = "";
        ResultStatus.Text = "正在提交后台任务…";
        UpdateMode();
        try
        {
            await VerifyBackgroundRoutes([host], proxies, cancel.Token);
            var request = new ExecRequest(host, command, force, timeout, stdin, maxBytes)
            {
                RequestId = id,
                Source = "native"
            };
            var task = await client.StartTask(request, cancel.Token);
            if (closed) return;
            ResultStatus.Text = $"已提交后台任务 · {task.Host} · {task.StatusTitle} · {task.TaskId}" +
                (task.Created == false ? "（按请求 ID 返回已有任务）" : "");
            OutputBox.Text = "";
            ErrorBox.Text = "";
            MainWindow.Active?.OpenSharedJobs();
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested)
        {
            if (!closed) ResultStatus.Text = $"后台任务提交已停止等待；结果可能已生效，请到「活动 → 任务」核对请求 ID {id}";
        }
        catch (ManagementResultUnknownException error)
        {
            if (!closed) ResultStatus.Text = $"{SharedCoreModel.ErrorText(error)} 请求 ID {id}；不会自动重发，请到「活动 → 任务」核对。";
            MainWindow.Active?.OpenSharedJobs();
        }
        catch (Exception ex)
        {
            if (!closed) ResultStatus.Text = $"后台任务提交失败 · {SharedCoreModel.ErrorText(ex)} · 请求 ID {id}";
        }
        finally
        {
            running = null;
            if (!closed) UpdateMode();
        }
    }

    private async void RunBatchBackground(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || ModeTabs.SelectedIndex != 1 || !client.Supports("exec.multi_tasks")) return;
        var targets = BatchTargets.SelectedItems.OfType<string>().ToArray();
        if (targets.Length == 0) { RiskNotice.Text = "请选择至少一台主机"; return; }
        string command = CommandInput.Text;
        if (command.Trim().Length == 0) { RiskNotice.Text = "请输入命令"; return; }
        bool force = ForceToggle.IsChecked == true;
        int? timeout = TimeoutSeconds();
        using var probe = new CancellationTokenSource();
        if (await PrepareBackgroundTargets(targets, probe.Token) is not { } proxies) return;
        string routes = string.Join("\n", targets.Select(alias =>
        {
            var route = SharedHostRoute.Create(alias, hosts, proxies);
            return $"· {alias} · {route?.Address} · {route?.ChainSummary()}";
        }));
        string detail = $"{targets.Length} 台主机：\n{routes}\n命令：\n{command}\n" +
            $"强制：{(force ? "是" : "否")} · 超时：{timeout?.ToString() ?? "默认"} 秒\n" +
            "为每台主机各创建一个 daemon 托管任务；确认后只提交一次，结果在「活动 → 任务」查看。";
        if (!await ConfirmBackground("后台批量执行", detail) || closed) return;
        var id = Guid.NewGuid().ToString("D");
        using var cancel = running = new CancellationTokenSource();
        RiskNotice.Text = "";
        ResultStatus.Text = "正在提交后台批量任务…";
        UpdateMode();
        try
        {
            await VerifyBackgroundRoutes(targets, proxies, cancel.Token);
            var request = new ExecMultiRequest(targets, command, force, timeout)
            {
                RequestId = id,
                StrictPreflight = true,
                Grouped = true,
                Source = "native"
            };
            var report = await client.StartTaskMulti(request, cancel.Token);
            if (closed) return;
            int started = report.Results.Count(row => row.Task != null);
            var failures = report.Results.Where(row => row.Error != null)
                .Select(row => $"{row.Host}: {row.Error!.Text}").ToArray();
            ResultStatus.Text = $"已提交后台任务 {started}/{targets.Length} 台 · 请求 ID {report.RequestId ?? id}" +
                (failures.Length == 0 ? "" : $" · 未创建：{string.Join("；", failures)}");
            MainWindow.Active?.OpenSharedJobs();
        }
        catch (OperationCanceledException) when (cancel.IsCancellationRequested)
        {
            if (!closed) ResultStatus.Text = $"后台批量提交已停止等待；结果可能已生效，请到「活动 → 任务」核对请求 ID {id}";
        }
        catch (ManagementResultUnknownException error)
        {
            if (!closed) ResultStatus.Text = $"{SharedCoreModel.ErrorText(error)} 请求 ID {id}；不会自动重发，请到「活动 → 任务」核对。";
            MainWindow.Active?.OpenSharedJobs();
        }
        catch (Exception ex)
        {
            if (!closed) ResultStatus.Text = $"后台批量提交失败 · {SharedCoreModel.ErrorText(ex)} · 请求 ID {id}";
        }
        finally
        {
            running = null;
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
