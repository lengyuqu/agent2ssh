using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace Agent2SSHNative;

/// <summary>
/// PW21 / PA05: Activity → Containers. Discovery is read-only: listing never starts a runtime
/// service and never runs a command inside a container. Starting a service is an explicit,
/// confirmed POST /containers/start-service for a runtime the probe reported as installed with
/// its service not running. The exec command is generated per argument for PowerShell and only
/// copied to the clipboard.
/// </summary>
public sealed partial class MainWindow
{
    private const int ContainerPaneIndex = 4;

    private ContainerDiscoveryTarget[] containers = [];
    private ContainerRuntimesResponse? containerRuntimeInfo;
    private string? containerReason;
    private bool containerBusy, containersUnavailable, containersFailed, containerUiLoading;
    private string? containerNotice, containerCopyNotice, containerError;
    private int containerRead;

    private sealed record ContainerServiceChoice(string? Alias)
    {
        public string Label => Alias ?? "本机";
    }

    private static readonly ContainerServiceChoice LocalContainerService = new(null);
    private MonitorRegistry? containerRegistry;
    private bool containerRegistryLoading, containerStarting;
    private string? containerRegistryNotice;
    private int containerRegistryRead;
    private RemoteContainerService? remoteContainerService, linkedContainerService;
    private string? SelectedContainerAlias => (ContainerServiceTarget?.SelectedItem as ContainerServiceChoice)?.Alias;

    private void ResetContainers()
    {
        containers = [];
        containerRuntimeInfo = null;
        containerReason = null;
        containerBusy = false;
        containersUnavailable = false;
        containersFailed = false;
        containerNotice = null;
        containerCopyNotice = null;
        containerError = null;
        containerRead++;
        containerRegistryRead++;
        containerRegistry = null;
        linkedContainerService = null;
        containerRegistryLoading = containerStarting = false;
        containerRegistryNotice = null;
        remoteContainerService = null;
        if (closed || ContainerList == null) return;
        containerUiLoading = true;
        try
        {
            ContainerList.ItemsSource = null;
            if (ContainerServiceTarget != null)
            {
                ContainerServiceTarget.ItemsSource = new[] { LocalContainerService };
                ContainerServiceTarget.SelectedIndex = 0;
            }
        }
        finally { containerUiLoading = false; }
        PaintContainers();
    }

    internal void ContainerPaneLoaded(object sender, RoutedEventArgs e)
    {
        if (ContainerServiceTarget.ItemsSource == null)
        {
            containerUiLoading = true;
            try
            {
                ContainerServiceTarget.ItemsSource = new[] { LocalContainerService };
                ContainerServiceTarget.SelectedIndex = 0;
            }
            finally { containerUiLoading = false; }
        }
        PaintContainers();
        if (client is { } source && ReviewTabs.SelectedIndex == ContainerPaneIndex) _ = LoadContainers(source);
    }

    private void ShowContainers()
    {
        ReviewTabs.SelectedIndex = ContainerPaneIndex;
        Page(ActivityPage);
        UpdateActivity();
        if (review is { } connection) RenderEvents(connection);
        OpenReview();
        if (client is { } source) _ = LoadContainers(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    private string SelectedRuntimeFilter()
    {
        if (ContainerRuntimeFilter.SelectedItem is ComboBoxItem { Tag: string tag }) return tag;
        return "";
    }

    private async Task LoadContainerServices(DaemonClient source)
    {
        if (containerRegistryLoading || !source.Supports(RemoteContainerService.Workflow)) return;
        int request = ++containerRegistryRead;
        containerRegistryLoading = true;
        containerRegistryNotice = "正在读取已登记服务…";
        PaintContainers();
        try
        {
            var registry = await DaemonClient.ReadMonitorRegistry(CancellationToken.None);
            if (closed || client != source || request != containerRegistryRead) return;
            containerRegistry = registry;
            var selected = SelectedContainerAlias;
            var aliases = registry.Entries.Select(item => item.Alias).Order(StringComparer.Ordinal);
            var choices = aliases.Select(alias => new ContainerServiceChoice(alias)).Prepend(LocalContainerService).ToList();
            // Keep a removed selection visible until the operator explicitly chooses another service.
            if (selected != null && !choices.Any(item => item.Alias == selected))
                choices.Add(new(selected));
            containerUiLoading = true;
            try
            {
                ContainerServiceTarget.ItemsSource = choices;
                ContainerServiceTarget.SelectedItem = choices.First(item => item.Alias == selected);
            }
            finally { containerUiLoading = false; }
            containerRegistryNotice = registry.Entries.Length == 0 ? "暂无已登记服务。" : null;
        }
        catch (Exception error)
        {
            if (!closed && client == source && request == containerRegistryRead)
                containerRegistryNotice = $"读取登记失败 · {SharedCoreModel.ErrorText(error)}";
        }
        finally
        {
            if (!closed && client == source && request == containerRegistryRead)
            {
                containerRegistryLoading = false;
                PaintContainers();
            }
        }
    }

    internal async void RefreshContainerServicesClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || containerRegistryLoading || containerStarting) return;
        if (SelectedContainerAlias != null)
        {
            ClearContainerDiscovery();
            containerBusy = true;
            containerNotice = "正在刷新服务登记…";
        }
        await LoadContainerServices(source);
        if (!closed && client == source && SelectedContainerAlias != null) await LoadContainers(source);
    }

    private void ClearContainerDiscovery()
    {
        linkedContainerService = null;
        containerRead++;
        containers = [];
        containerRuntimeInfo = null;
        remoteContainerService = null;
        containerReason = containerNotice = containerCopyNotice = containerError = null;
        containersUnavailable = containersFailed = false;
        if (ContainerList == null) return;
        containerUiLoading = true;
        try { ContainerList.ItemsSource = null; }
        finally { containerUiLoading = false; }
    }

    internal async void ContainerServiceChanged(object sender, SelectionChangedEventArgs e)
    {
        if (containerUiLoading || closed || client is not { } source) return;
        ClearContainerDiscovery();
        await LoadContainers(source);
    }

    private async Task LoadContainers(DaemonClient source)
    {
        if (closed || client != source || ContainerList == null || containerStarting) return;
        string? alias = SelectedContainerAlias;
        if (alias == null && containerRegistry == null && containerRegistryNotice == null)
            _ = LoadContainerServices(source);
        int request = ++containerRead;
        bool Current() => !closed && client == source && request == containerRead && alias == SelectedContainerAlias;
        containerBusy = true;
        containersFailed = false;
        containersUnavailable = alias == null && !source.Supports(RemoteContainerService.Discovery);
        containerError = null;
        remoteContainerService = null;
        containerNotice = alias == null ? "正在读取容器运行时与列表…"
            : $"正在读取 {alias} 的容器运行时与列表…";
        PaintContainers();
        try
        {
            if (containersUnavailable)
            {
                containerNotice = "当前 daemon 未声明 containers.discover 能力（旧版本），容器发现不可用。";
                return;
            }

            RemoteContainerService? service = null;
            if (alias != null)
            {
                if (containerRegistry is not { } registry || !registry.Entries.Any(item => item.Alias == alias))
                    throw new InvalidOperationException($"服务 {alias} 的登记已移除或不可读取。请刷新登记并选择可用服务。");
                service = await source.BindContainerService(alias, registry.Revision, CancellationToken.None);
                if (!Current()) return;
                if (linkedContainerService is { } linked && !linked.Matches(service))
                    throw new DaemonInstanceChangedException();
            }
            var ct = CancellationToken.None;
            var runtimes = await (service == null ? source.ContainerRuntimes(ct) : source.RemoteContainerRuntimes(service, ct));
            if (!Current()) return;
            string runtimeFilter = SelectedRuntimeFilter();
            bool includeStopped = ContainerIncludeStopped.IsChecked == true;
            var response = await (service == null ? source.Containers(includeStopped, runtimeFilter, ct)
                : source.RemoteContainers(service, includeStopped, runtimeFilter, ct));
            if (!Current()) return;
            containerRuntimeInfo = runtimes;
            containers = response.Containers;
            containerReason = response.Reason;
            remoteContainerService = service;
            containerNotice = null;
        }
        catch (Exception error)
        {
            if (!Current()) return;
            containers = [];
            containerRuntimeInfo = null;
            containerReason = null;
            containersFailed = true;
            containerError = alias == null ? SharedCoreModel.ErrorText(error) : RemoteContainerError(error);
            containerNotice = $"探测失败 · {containerError}";
        }
        finally
        {
            if (Current())
            {
                containerBusy = false;
                PaintContainers();
            }
        }
    }

    private static string RemoteContainerError(Exception error) => error switch
    {
        DaemonApiException { Code: "remote_registry_changed" } => "服务登记已变化，请刷新已登记服务并重新选择。",
        DaemonApiException { Code: "remote_instance_changed" } => "服务或当前 daemon 实例已变化，请刷新并重新选择。",
        DaemonApiException { Code: "remote_unavailable" } => "已登记服务离线或无响应，请检查服务连接并刷新。",
        MonitorReadException { Issue: MonitorIssue.Unsupported } => "当前 daemon 或选定服务版本较旧，请升级后刷新。",
        MonitorReadException { Issue: MonitorIssue.Refused } => "选定服务需要不受限的管理登记与令牌，请检查权限。",
        _ => SharedCoreModel.ErrorText(error)
    };

    private ContainerDiscoveryTarget[] VisibleContainers =>
        ContainerModel.Filter(containers, ContainerSearch.Text);

    private void PaintContainers()
    {
        if (ContainerList == null) return;
        bool connected = client != null;
        string? alias = SelectedContainerAlias;
        bool remote = alias != null;
        bool supported = connected && (remote || client!.Supports(RemoteContainerService.Discovery)) && !containersUnavailable;
        // Loading the registration list replaces the combo items. A user selection
        // made against the outgoing list would be lost when that read finishes.
        ContainerServiceTarget.IsEnabled = connected && !containerStarting && !containerRegistryLoading;
        ContainerServiceRefresh.IsEnabled = connected && !containerRegistryLoading && !containerStarting &&
            client!.Supports(RemoteContainerService.Workflow);
        ShowText(ContainerServiceStatus, containerRegistryNotice ?? (!connected ? "尚未连接本地 daemon。" :
            remote ? $"当前服务：{alias}" :
            client!.Supports(RemoteContainerService.Workflow) ? null : "当前 daemon 版本不支持已登记服务。"));
        ContainerMissingNote.Visibility = connected && !supported ? Visibility.Visible : Visibility.Collapsed;
        // The status line lives inside the body grid, which is hidden when the capability is
        // missing. The visible note therefore carries the concrete reason, so the operator sees
        // why discovery is unavailable instead of a bare "not supported".
        ContainerMissingNote.Text = containerNotice ??
            "当前 daemon 未提供容器发现接口（containers.discover），无法发现 docker / wslc / k8s 目标。";
        ContainerBody.Visibility = supported ? Visibility.Visible : Visibility.Collapsed;
        if (!supported)
        {
            ShowText(ContainerStatus, containerNotice ?? (connected ? "当前 daemon 不支持容器发现。" : "尚未连接本地 daemon。"));
            return;
        }

        bool ready = supported && !containerBusy && !containerStarting;
        ContainerSearch.IsEnabled = ready;
        ContainerRuntimeFilter.IsEnabled = ready;
        ContainerIncludeStopped.IsEnabled = ready;
        ContainerRefresh.IsEnabled = ready;

        ShowText(ContainerRuntimesText, ContainerModel.DescribeRuntimes(containerRuntimeInfo));
        string runtimeFilter = SelectedRuntimeFilter();
        var shown = VisibleContainers;
        ContainerList.IsEnabled = ready;
        if (ContainerList.ItemsSource is not ContainerDiscoveryTarget[] current || !current.SequenceEqual(shown))
        {
            var selectedId = (ContainerList.SelectedItem as ContainerDiscoveryTarget)?.Id;
            containerUiLoading = true;
            try
            {
                ContainerList.ItemsSource = shown;
                if (selectedId != null)
                    ContainerList.SelectedItem = shown.FirstOrDefault(item => item.Id == selectedId);
            }
            finally { containerUiLoading = false; }
        }
        var chosen = ContainerList.SelectedItem as ContainerDiscoveryTarget;

        // Start-service candidates come only from the probe: supported, installed, and the
        // service explicitly reported as not running. Listing alone never starts anything.
        ContainerLocalActions.Visibility = ContainerCopyExec.Visibility = remote ? Visibility.Collapsed : Visibility.Visible;
        var startable = remote ? [] : containerRuntimeInfo?.Runtimes
            .Where(info => info.Supported && info.Available && info.ServiceRunning == false)
            .ToArray() ?? [];
        var previousStart = ContainerStartRuntime.SelectedItem as ContainerRuntimeInfo;
        if (ContainerStartRuntime.ItemsSource is not ContainerRuntimeInfo[] currentStart ||
            !currentStart.Select(item => item.Runtime).SequenceEqual(startable.Select(item => item.Runtime)))
        {
            containerUiLoading = true;
            try
            {
                ContainerStartRuntime.ItemsSource = startable;
                if (previousStart != null)
                    ContainerStartRuntime.SelectedItem = startable.FirstOrDefault(item => item.Runtime == previousStart.Runtime);
                if (ContainerStartRuntime.SelectedItem == null && startable.Length > 0)
                    ContainerStartRuntime.SelectedItem = startable[0];
            }
            finally { containerUiLoading = false; }
        }
        var chosenStart = ContainerStartRuntime.SelectedItem as ContainerRuntimeInfo;
        ContainerStartRuntime.IsEnabled = ready && startable.Length > 0;
        ContainerStartService.IsEnabled = ready && chosenStart != null;
        ContainerCopyExec.IsEnabled = !remote && ready && chosen != null;
        bool canCapture = remote ? remoteContainerService?.CanExecute == true : client!.Supports(ContainerModel.CaptureCapability);
        string? captureIssue = chosen == null ? null : ContainerModel.CaptureProblem(chosen);
        ContainerCapture.IsEnabled = ready && canCapture && chosen != null && captureIssue == null;
        ShowText(ContainerCaptureHint, !canCapture
            ? remote ? (remoteContainerService == null ? "" : "当前 daemon 或选定服务缺少绑定执行能力或权限。")
                : "当前 daemon 无法核对容器身份，容器命令捕获不可用。"
            : captureIssue ?? (chosen == null ? "" : "选择后在执行工作台输入命令并确认运行。"));
        ContainerStartHint.Text = chosenStart == null
            ? "没有「已安装且服务未运行」的运行时可供启动；查询本身不会启动服务。"
            : $"将启动 {chosenStart.DisplayName}：{chosenStart.StartCommand ?? "（daemon 未报告启动命令）"}";

        string state = ContainerModel.DescribeListState(
            containersFailed ? null : new ContainersResponse(containers, containerReason),
            containerRuntimeInfo, shown.Length, containers.Length, runtimeFilter,
            ContainerIncludeStopped.IsChecked == true, containersFailed, containerError, remote);
        ShowText(ContainerStatus, containerNotice ?? state);
        ShowText(ContainerCopyNote, remote ? "" : containerCopyNotice ??
            (chosen == null ? "" : "复制仅写入剪贴板，不会执行任何命令或进入容器。"));
        if (chosen == null)
        {
            ShowText(ContainerDetail, remote ? "选择容器查看其身份与状态。"
                : "选择一个容器查看 ID、上下文、镜像、状态以及按参数生成的 PowerShell exec 命令。");
            return;
        }
        string detail = $"名称：{chosen.ContainerName}\n" +
            $"容器 ID：{chosen.ContainerId}\n" +
            $"平台/运行时：{chosen.Platform} · 上下文：{(string.IsNullOrWhiteSpace(chosen.Context) ? "（默认）" : chosen.Context)}\n" +
            $"命名空间：{(string.IsNullOrWhiteSpace(chosen.Namespace) ? "（无）" : chosen.Namespace)}\n" +
            $"镜像：{chosen.Image}\n状态：{chosen.Status}";
        if (!remote)
        {
            detail += $"\n可执行文件：{chosen.ExecBinary}\n" +
                $"参数（{chosen.ExecArgs.Length} 个）：{string.Join(" | ", chosen.ExecArgs.Select(arg => arg.Length == 0 ? "（空参数）" : arg))}\n" +
                $"PowerShell 命令（仅复制，不执行）：\n{ContainerModel.BuildExecCommand(chosen.ExecBinary, chosen.ExecArgs)}";
        }
        ShowText(ContainerDetail, detail);
    }

    internal async void RefreshContainersClick(object sender, RoutedEventArgs e)
    {
        if (client is { } source) await LoadContainers(source);
    }

    internal void ContainerSearchChanged(object sender, TextChangedEventArgs e) => PaintContainers();

    internal void ContainerFilterChanged(object sender, RoutedEventArgs e)
    {
        if (containerUiLoading || client is not { } source) return;
        // Finish the ComboBox selection before discovery disables the filter.
        ContainerRuntimeFilter.DispatcherQueue.TryEnqueue(async () => await LoadContainers(source));
    }

    internal async void ContainerIncludeStoppedChanged(object sender, RoutedEventArgs e)
    {
        if (containerUiLoading || client is not { } source) return;
        await LoadContainers(source);
    }

    internal void ContainerSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (containerUiLoading) return;
        containerCopyNotice = null;
        PaintContainers();
    }

    internal void ContainerStartRuntimeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!containerUiLoading) PaintContainers();
    }

    internal async void StartContainerServiceClick(object sender, RoutedEventArgs e)
    {
        if (SelectedContainerAlias != null || client is not { } source || containerBusy || containerStarting ||
            ContainerStartRuntime.SelectedItem is not ContainerRuntimeInfo runtime) return;
        containerStarting = true;
        PaintContainers();
        ContainerStartOutcome? outcome = null;
        bool applied = false, attempted = false;
        try
        {
            applied = await ConfirmManagement($"启动 {runtime.DisplayName} 运行时服务？", "启动服务",
                $"运行时：{runtime.Runtime}（{runtime.DisplayName}）\n启动命令：{runtime.StartCommand ?? "（daemon 未报告）"}\n\n" +
                "只会启动运行时后台服务；不会创建、启动或删除任何容器，也不会执行容器内命令。" +
                "若服务原本已在运行，daemon 返回 started=false。取消不会执行任何命令。",
                async () =>
                {
                    if (closed || client != source || SelectedContainerAlias != null)
                        throw new InvalidOperationException("本机服务连接已变化。");
                    attempted = true;
                    outcome = await source.StartContainerService(runtime.Runtime, CancellationToken.None);
                }, CancellationToken.None);
            if (applied && !closed && client == source)
            {
                containerNotice = outcome == null
                    ? "已请求启动运行时服务，正在刷新状态。"
                    : outcome.Started
                        ? $"已启动 {outcome.DisplayName}（{outcome.Runtime}）服务。"
                        : $"{outcome.DisplayName}（{outcome.Runtime}）服务原本已在运行（started=false）。";
            }
            else if (!applied && !closed)
                containerNotice = attempted ? "启动服务未确认：请刷新状态核对（不会自动重试）。" : "已取消启动运行时服务。";
        }
        finally
        {
            containerStarting = false;
            if (!closed && client == source) await LoadContainers(source);
        }
    }

    internal void CopyContainerExecClick(object sender, RoutedEventArgs e)
    {
        if (SelectedContainerAlias != null || containerBusy || containerStarting) return;
        if (ContainerList.SelectedItem is not ContainerDiscoveryTarget chosen)
        {
            containerCopyNotice = "请先选择一个容器。";
            PaintContainers();
            return;
        }
        string command = ContainerModel.BuildExecCommand(chosen.ExecBinary, chosen.ExecArgs);
        try
        {
            var data = new DataPackage();
            data.SetText(command);
            Clipboard.SetContent(data);
            containerCopyNotice = $"已复制 {chosen.ContainerName} 的 PowerShell 命令（仅复制，未执行）。";
        }
        catch (Exception error)
        {
            containerCopyNotice = $"复制失败 · {error.Message}";
        }
        PaintContainers();
    }

    internal async void CaptureContainerClick(object sender, RoutedEventArgs e)
    {
        if (closed || containerBusy || containerStarting || client is not { } source ||
            ContainerList.SelectedItem is not ContainerDiscoveryTarget chosen) return;
        var service = remoteContainerService;
        if (SelectedContainerAlias is { } alias)
        {
            if (service is not { CanExecute: true } || service.Alias != alias) return;
        }
        else if (!source.Supports(ContainerModel.CaptureCapability)) return;
        if (await ExecutionWindow.PrefillContainer(source, inventory?.Hosts ?? [], chosen, service) is { } issue && !closed)
            ShowText(ContainerCaptureHint, issue);
    }
}
