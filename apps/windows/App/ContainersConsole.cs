using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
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
        if (closed || ContainerList == null) return;
        containerUiLoading = true;
        try { ContainerList.ItemsSource = null; } finally { containerUiLoading = false; }
        PaintContainers();
    }

    private void ContainerPaneLoaded(object sender, RoutedEventArgs e)
    {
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

    private async Task LoadContainers(DaemonClient source)
    {
        if (client != source) return;
        if (!source.Supports("containers.discover"))
        {
            containersUnavailable = true;
            containers = [];
            containerRuntimeInfo = null;
            containerReason = null;
            containerNotice = "当前 daemon 未声明 containers.discover 能力（旧版本），容器发现不可用。";
            PaintContainers();
            return;
        }
        int request = ++containerRead;
        containerBusy = true;
        containersFailed = false;
        containerError = null;
        containerNotice = "正在读取容器运行时与列表…";
        PaintContainers();
        try
        {
            var runtimes = await source.ContainerRuntimes(CancellationToken.None);
            if (closed || client != source || request != containerRead) return;
            containerRuntimeInfo = runtimes;
            string runtimeFilter = SelectedRuntimeFilter();
            var response = await source.Containers(ContainerIncludeStopped.IsChecked == true, runtimeFilter, CancellationToken.None);
            if (closed || client != source || request != containerRead) return;
            containers = response.Containers;
            containerReason = response.Reason;
            containersUnavailable = false;
            containersFailed = false;
            containerNotice = null;
            containerError = null;
        }
        catch (Exception error)
        {
            if (!closed && client == source && request == containerRead)
            {
                containers = [];
                containerReason = null;
                containersFailed = true;
                containerError = error.Message;
                containerNotice = $"探测失败 · {error.Message}";
            }
        }
        finally
        {
            if (!closed && client == source && request == containerRead)
            {
                containerBusy = false;
                PaintContainers();
            }
        }
    }

    private ContainerDiscoveryTarget[] VisibleContainers =>
        ContainerModel.Filter(containers, ContainerSearch.Text);

    private void PaintContainers()
    {
        if (ContainerList == null) return;
        bool connected = client != null;
        bool supported = connected && client!.Supports("containers.discover") && !containersUnavailable;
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

        bool ready = supported && !containerBusy;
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
        var startable = containerRuntimeInfo?.Runtimes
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
        ContainerCopyExec.IsEnabled = chosen != null;
        bool canCapture = client!.Supports(ContainerModel.CaptureCapability);
        string? captureIssue = chosen == null ? null : ContainerModel.CaptureProblem(chosen);
        ContainerCapture.IsEnabled = ready && canCapture && chosen != null && captureIssue == null;
        ShowText(ContainerCaptureHint, !canCapture ? "当前 daemon 无法核对容器身份，容器命令捕获不可用。"
            : captureIssue ?? (chosen == null ? "" : "选择后在执行工作台输入命令并确认运行。"));
        ContainerStartHint.Text = chosenStart == null
            ? "没有「已安装且服务未运行」的运行时可供启动；查询本身不会启动服务。"
            : $"将启动 {chosenStart.DisplayName}：{chosenStart.StartCommand ?? "（daemon 未报告启动命令）"}";

        string state = ContainerModel.DescribeListState(
            containersFailed ? null : new ContainersResponse(containers, containerReason),
            containerRuntimeInfo, shown.Length, containers.Length, runtimeFilter,
            ContainerIncludeStopped.IsChecked == true, containersFailed, containerError);
        ShowText(ContainerStatus, containerNotice ?? state);
        ShowText(ContainerCopyNote, containerCopyNotice ?? (chosen == null ? "" : "复制仅写入剪贴板，不会执行任何命令或进入容器。"));
        if (chosen == null)
        {
            ShowText(ContainerDetail, "选择一个容器查看 ID、上下文、镜像、状态以及按参数生成的 PowerShell exec 命令。");
        }
        else
        {
            string command = ContainerModel.BuildExecCommand(chosen.ExecBinary, chosen.ExecArgs);
            ShowText(ContainerDetail,
                $"名称：{chosen.ContainerName}\n" +
                $"容器 ID：{chosen.ContainerId}\n" +
                $"平台/运行时：{chosen.Platform} · 上下文：{(string.IsNullOrWhiteSpace(chosen.Context) ? "（默认）" : chosen.Context)}\n" +
                $"命名空间：{(string.IsNullOrWhiteSpace(chosen.Namespace) ? "（无）" : chosen.Namespace)}\n" +
                $"镜像：{chosen.Image}\n" +
                $"状态：{chosen.Status}\n" +
                $"可执行文件：{chosen.ExecBinary}\n" +
                $"参数（{chosen.ExecArgs.Length} 个）：{string.Join(" | ", chosen.ExecArgs.Select(arg => (arg.Length == 0 ? "（空参数）" : arg)))}\n" +
                $"PowerShell 命令（仅复制，不执行）：\n{command}");
        }
    }

    private async void RefreshContainersClick(object sender, RoutedEventArgs e)
    {
        if (client is { } source) await LoadContainers(source);
    }

    private void ContainerSearchChanged(object sender, TextChangedEventArgs e) => PaintContainers();

    private async void ContainerFilterChanged(object sender, RoutedEventArgs e)
    {
        if (containerUiLoading || client is not { } source) return;
        await LoadContainers(source);
    }

    private async void ContainerIncludeStoppedChanged(object sender, RoutedEventArgs e)
    {
        if (containerUiLoading || client is not { } source) return;
        await LoadContainers(source);
    }

    private void ContainerSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (containerUiLoading) return;
        containerCopyNotice = null;
        PaintContainers();
    }

    private void ContainerStartRuntimeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!containerUiLoading) PaintContainers();
    }

    private async void StartContainerServiceClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || containerBusy || ContainerStartRuntime.SelectedItem is not ContainerRuntimeInfo runtime) return;
        containerBusy = true;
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
            containerBusy = false;
            if (!closed && client == source) await LoadContainers(source);
        }
    }

    private void CopyContainerExecClick(object sender, RoutedEventArgs e)
    {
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

    private void CaptureContainerClick(object sender, RoutedEventArgs e)
    {
        if (closed || containerBusy || client is not { } source || inventory is not { } snapshot ||
            !source.Supports(ContainerModel.CaptureCapability) || ContainerList.SelectedItem is not ContainerDiscoveryTarget chosen)
            return;
        if (ExecutionWindow.PrefillContainer(source, snapshot.Hosts, chosen) is { } issue)
            ShowText(ContainerCaptureHint, issue);
    }
}
