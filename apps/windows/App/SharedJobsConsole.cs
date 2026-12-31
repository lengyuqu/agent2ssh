using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// Activity → 任务. Observes the daemon's shared job registries: background SSH exec tasks,
/// managed file transfers and daemon-owned playbook runs. Leaving the page only stops polling;
/// every start/stop/pause/resume is an explicit single request. Uncertain replies are reported
/// and never resent automatically.
/// </summary>
public sealed partial class MainWindow
{
    private const int JobsPaneIndex = 5;

    private bool jobsInFlight, jobsPainting, taskStopBusy, transferControlBusy;
    private int jobsGeneration;
    private DateTimeOffset jobsNextRefresh;
    private string? jobsNotice;
    private ExecTaskStatus[] sharedTasks = [];
    private string? selectedSharedTaskId;
    private SharedOutputBuffer taskStdout = new(), taskStderr = new();
    private ExecTaskResultResponse? taskResultResponse;
    private bool taskResultLoaded;
    private string? taskDetailError;
    private ManagedTransfer[] sharedTransfers = [];
    private Guid? selectedTransferId;
    private int batchLookupGeneration;
    private BackgroundPlaybookSummary[] backgroundRuns = [];
    private Guid? selectedPlaybookRunId;
    private BackgroundPlaybookRun? backgroundRunDetail;

    private string JobsSection => JobsSectionPicker?.SelectedIndex switch { 1 => "transfers", 2 => "playbooks", _ => "exec" };

    private bool JobsSupported(string section) => section switch
    {
        "exec" => Supports("exec.tasks"),
        "transfers" => Supports("sftp.managed_transfers"),
        "playbooks" => Supports("playbooks.runs"),
        _ => false
    };

    /// <summary>Called by the execution window after a task submission so the operator lands
    /// on the live task list.</summary>
    internal void OpenSharedJobs(string? batchRequestId = null)
    {
        if (closed) return;
        Page(ActivityPage);
        UpdateActivity();
        if (ReviewTabs.SelectedIndex != JobsPaneIndex) ReviewTabs.SelectedIndex = JobsPaneIndex;
        if (batchRequestId != null) { TaskBatchId.Text = batchRequestId; TaskBatchResult.Text = "输入已填入；点击只读查询核对，不会重新提交。"; }
        if (review == null && finding == null) _ = DiscoverHosts();
        else OpenReview();
        _ = RefreshJobs(force: true);
    }

    private void ResetSharedJobs()
    {
        batchLookupGeneration++;
        jobsGeneration++;
        jobsInFlight = false;
        jobsPainting = false;
        taskStopBusy = false;
        transferControlBusy = false;
        jobsNextRefresh = default;
        jobsNotice = null;
        sharedTasks = [];
        selectedSharedTaskId = null;
        taskStdout = new SharedOutputBuffer();
        taskStderr = new SharedOutputBuffer();
        taskResultResponse = null;
        taskResultLoaded = false;
        taskDetailError = null;
        sharedTransfers = [];
        selectedTransferId = null;
        backgroundRuns = [];
        selectedPlaybookRunId = null;
        backgroundRunDetail = null;
        if (closed) return;
        if (SharedTaskList != null) SharedTaskList.ItemsSource = null;
        if (TransferTaskList != null) TransferTaskList.ItemsSource = null;
        if (PlaybookRunsList != null) PlaybookRunsList.ItemsSource = null;
        PaintJobs();
    }

    internal void JobsPaneLoaded(object sender, RoutedEventArgs e)
    {
        PaintJobs();
        _ = RefreshJobs(force: true);
    }

    internal void JobsSectionChanged(object sender, SelectionChangedEventArgs e)
    {
        PaintJobs();
        if (client != null && review != null)
        {
            jobsNextRefresh = default;
            _ = RefreshJobs(force: true);
        }
    }

    internal void RefreshSharedJobsClick(object sender, RoutedEventArgs e) => _ = RefreshJobs(force: true);

    internal void TaskBatchIdChanged(object sender, TextChangedEventArgs e)
    {
        batchLookupGeneration++;
        if (TaskBatchResult != null) TaskBatchResult.Text = "";
    }

    internal async void LookupTaskBatchClick(object sender, RoutedEventArgs e)
    {
        if (closed || client is not { } source) return;
        string id = TaskBatchId.Text.Trim();
        int generation = ++batchLookupGeneration;
        if (id.Length == 0) { TaskBatchResult.Text = "请输入批次请求 ID。"; return; }
        if (!source.Supports("exec.tasks.batch_lookup")) { TaskBatchResult.Text = "当前 daemon 不支持只读批次查询，请升级；不要重新提交结果不明的任务。"; return; }
        try
        {
            var report = await source.LookupTaskBatch(id, CancellationToken.None);
            if (closed || client != source || generation != batchLookupGeneration || TaskBatchId.Text.Trim() != id) return;
            TaskBatchResult.Text = string.Join("\n", report.Results.Select(row => row.Task is { } task
                ? $"{row.Host} · {task.StatusTitle} · {task.TaskId}"
                : $"{row.Host} · 结果不可用，可能已执行 · {row.TaskId ?? "无任务记录"}")) +
                "\n只读查询；不可用不代表未执行，请勿自动重发。";
        }
        catch (Exception error) { if (!closed && client == source && generation == batchLookupGeneration && TaskBatchId.Text.Trim() == id) TaskBatchResult.Text = $"查询失败，结果可能未知，请勿重发 · {SharedCoreModel.ErrorText(error)}"; }
    }

    private void TickSharedJobs()
    {
        if (closed || client == null || review == null) return;
        if (ActivityPage.Visibility != Visibility.Visible || ReviewTabs.SelectedIndex != JobsPaneIndex) return;
        if (DateTimeOffset.UtcNow < jobsNextRefresh) return;
        _ = RefreshJobs(force: false);
    }

    private async Task RefreshJobs(bool force)
    {
        if (closed || client is not { } source || jobsInFlight) return;
        string section = JobsSection;
        int generation = jobsGeneration;
        jobsInFlight = true;
        jobsNextRefresh = DateTimeOffset.UtcNow.AddSeconds(1);
        try
        {
            if (!JobsSupported(section))
            {
                if (client == source && generation == jobsGeneration)
                    jobsNotice = section switch
                    {
                        "exec" => "当前 daemon 未声明 exec.tasks 能力，无法查看后台执行任务。",
                        "transfers" => "当前 daemon 未声明 sftp.managed_transfers 能力，无法查看托管文件传输。",
                        _ => "当前 daemon 未声明 playbooks.runs 能力，无法查看后台剧本运行。"
                    };
                return;
            }
            if (section == "exec")
            {
                var report = await source.Tasks(CancellationToken.None);
                if (closed || client != source || generation != jobsGeneration) return;
                sharedTasks = report.Tasks;
                if (selectedSharedTaskId is { } id)
                {
                    if (sharedTasks.Any(item => item.TaskId == id))
                        await PollSelectedTask(source, generation, id);
                    else
                    {
                        selectedSharedTaskId = null;
                        ResetTaskDetail();
                    }
                }
                jobsNotice = null;
            }
            else if (section == "transfers")
            {
                var report = await source.Transfers(CancellationToken.None);
                if (closed || client != source || generation != jobsGeneration) return;
                sharedTransfers = report.Transfers;
                if (selectedTransferId is { } chosen && sharedTransfers.All(item => item.TransferId != chosen))
                    selectedTransferId = null;
                jobsNotice = null;
            }
            else
            {
                var report = await source.BackgroundPlaybooks(CancellationToken.None);
                if (closed || client != source || generation != jobsGeneration) return;
                backgroundRuns = report.Runs;
                if (selectedPlaybookRunId is { } chosen)
                {
                    if (backgroundRuns.Any(item => item.RunId == chosen))
                    {
                        var detail = await source.BackgroundPlaybook(chosen, CancellationToken.None);
                        if (closed || client != source || generation != jobsGeneration || selectedPlaybookRunId != chosen) return;
                        backgroundRunDetail = detail;
                    }
                    else
                    {
                        selectedPlaybookRunId = null;
                        backgroundRunDetail = null;
                    }
                }
                jobsNotice = null;
            }
        }
        catch (Exception ex) when (!closed && client == source && generation == jobsGeneration)
        {
            jobsNotice = $"读取任务失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            jobsInFlight = false;
            if (!closed) PaintJobs();
        }
    }

    private async Task PollSelectedTask(DaemonClient source, int generation, string id)
    {
        try
        {
            var poll = await source.PollTask(id, taskStdout.Offset, taskStderr.Offset, 65536, CancellationToken.None);
            if (closed || client != source || generation != jobsGeneration || selectedSharedTaskId != id) return;
            taskStdout.Append(poll.Stdout);
            taskStderr.Append(poll.Stderr);
            bool done = poll.Finished && !poll.Stdout.HasMore && !poll.Stderr.HasMore &&
                taskStdout.Offset >= poll.StdoutBytes && taskStderr.Offset >= poll.StderrBytes;
            if (done && !taskResultLoaded)
            {
                var result = await source.TaskResult(id, CancellationToken.None);
                if (closed || client != source || generation != jobsGeneration || selectedSharedTaskId != id) return;
                taskResultResponse = result;
                taskResultLoaded = true;
            }
            taskDetailError = null;
        }
        catch (Exception ex) when (!closed && client == source && generation == jobsGeneration && selectedSharedTaskId == id)
        {
            taskDetailError = ex.Message;
        }
    }

    private void ResetTaskDetail()
    {
        taskStdout = new SharedOutputBuffer();
        taskStderr = new SharedOutputBuffer();
        taskResultResponse = null;
        taskResultLoaded = false;
        taskDetailError = null;
    }

    internal void SharedTaskSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (jobsPainting) return;
        string? next = (SharedTaskList.SelectedItem as ExecTaskStatus)?.TaskId;
        if (next == selectedSharedTaskId) return;
        selectedSharedTaskId = next;
        ResetTaskDetail();
        jobsNextRefresh = default;
        PaintJobs();
    }

    internal async void StopSharedTaskClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || taskStopBusy || selectedSharedTaskId is not { } id ||
            sharedTasks.FirstOrDefault(item => item.TaskId == id) is not { Finished: false }) return;
        taskStopBusy = true;
        jobsNotice = null;
        PaintJobs();
        try
        {
            var stopped = await source.StopTask(id, CancellationToken.None);
            if (closed || client != source) return;
            jobsNotice = $"已请求停止 · {stopped.Host} · {stopped.StatusTitle}";
        }
        catch (ManagementResultUnknownException)
        {
            if (!closed) jobsNotice = "停止请求结果待确认；不会自动重发，请刷新核对任务状态。";
        }
        catch (Exception ex) { if (!closed) jobsNotice = $"请求停止失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally
        {
            taskStopBusy = false;
            if (!closed) { _ = RefreshJobs(force: true); PaintJobs(); }
        }
    }

    internal void TransferTaskSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (jobsPainting) return;
        selectedTransferId = (TransferTaskList.SelectedItem as ManagedTransfer)?.TransferId;
        PaintJobs();
    }

    private StoreTransfer? CurrentTransfer =>
        selectedTransferId is { } id ? sharedTransfers.FirstOrDefault(item => item.TransferId == id) is { } row
            ? new StoreTransfer(row) : null : null;

    private sealed record StoreTransfer(ManagedTransfer Row);

    internal async void PauseTransferClick(object sender, RoutedEventArgs e) => await ControlTransfer(pause: true);

    internal async void ResumeTransferClick(object sender, RoutedEventArgs e) => await ControlTransfer(pause: false);

    private async Task ControlTransfer(bool pause)
    {
        if (client is not { } source || transferControlBusy || CurrentTransfer is not { } chosen) return;
        var id = chosen.Row.TransferId;
        transferControlBusy = true;
        jobsNotice = null;
        PaintJobs();
        try
        {
            var updated = pause ? await source.PauseTransfer(id, CancellationToken.None)
                : await source.ResumeTransfer(id, CancellationToken.None);
            if (closed || client != source) return;
            jobsNotice = $"{(pause ? "已请求暂停" : "已请求继续")} · {updated.Host} · {updated.StatusTitle}";
        }
        catch (ManagementResultUnknownException)
        {
            if (!closed) jobsNotice = "传输控制请求结果待确认；不会自动重发，请刷新核对任务状态与实际文件。";
        }
        catch (Exception ex) { if (!closed) jobsNotice = $"传输控制失败 · {SharedCoreModel.ErrorText(ex)}"; }
        finally
        {
            transferControlBusy = false;
            if (!closed) { _ = RefreshJobs(force: true); PaintJobs(); }
        }
    }

    internal void PlaybookJobSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (jobsPainting) return;
        var next = (PlaybookRunsList.SelectedItem as BackgroundPlaybookSummary)?.RunId;
        if (next == selectedPlaybookRunId) return;
        selectedPlaybookRunId = next;
        backgroundRunDetail = null;
        jobsNextRefresh = default;
        PaintJobs();
    }

    internal async void NewManagedTransferClick(object sender, RoutedEventArgs e) => await ManagedTransferDialog();

    private async Task ManagedTransferDialog(string? hostName = null, string? operation = "upload",
        string? remotePath = null, string? localPath = null, bool replace = false)
    {
        if (client is not { } source ||closeDialog || !source.Supports("sftp.managed_transfers")) return;
        var hosts = inventory?.Hosts ?? [];
        if (hosts.Length == 0)
        {
            jobsNotice = "还没有主机配置，先新增主机再创建后台传输。";
            PaintJobs();
            return;
        }
        HostProxy[] proxies;
        try { proxies = await source.Proxies(CancellationToken.None); }
        catch (Exception ex) { jobsNotice = $"读取主机连接配置失败 · {SharedCoreModel.ErrorText(ex)}"; PaintJobs(); return; }
        if (closed || client != source) return;
        var names = hosts.Select(item => item.Name).OrderBy(name => name, StringComparer.Ordinal).ToArray();
        var hostBox = new ComboBox { Header = "主机", ItemsSource = names, MinWidth = 260 };
        AutomationProperties.SetAutomationId(hostBox, "ManagedTransferHost");
        hostBox.SelectedItem = names.Contains(hostName ?? "") ? hostName : names[0];
        var direction = new ComboBox { Header = "方向", ItemsSource = new[] { "上传 (upload)", "下载 (download)" }, MinWidth = 180 };
        AutomationProperties.SetAutomationId(direction, "ManagedTransferDirection");
        direction.SelectedIndex = operation == "download" ? 1 : 0;
        var remote = Field("ManagedTransferRemotePath", "远端文件绝对路径", remotePath);
        var local = Field("ManagedTransferLocalPath", "本机文件绝对路径", localPath);
        var replaceBox = new CheckBox { Content = "允许覆盖目标文件", IsChecked = replace };
        AutomationProperties.SetAutomationId(replaceBox, "ManagedTransferReplace");
        var info = new TextBlock { TextWrapping = TextWrapping.Wrap, Foreground = Hint() };
        AutomationProperties.SetAutomationId(info, "ManagedTransferRoute");
        void UpdateInfo()
        {
            string? alias = hostBox.SelectedItem as string;
            var route = alias == null ? null : SharedHostRoute.Create(alias, hosts, proxies);
            info.Text = route == null ? "主机或跳板/代理配置无法解析，请刷新后再试。"
                : $"{route.Address} · 链路：{route.ChainSummary()}\n按当前主机配置执行；确认后会再次核对配置未变化。";
            AutomationProperties.SetHelpText(info, info.Text);
        }
        hostBox.SelectionChanged += (_, _) => UpdateInfo();
        UpdateInfo();
        ManagedTransferRequest? prepared = null;
        SharedHostRoute? preparedRoute = null;
        try
        {
            bool accepted = await EditDialog("新建后台传输", "开始传输",
                Form(new TextBlock
                {
                    Text = "由 daemon 托管并可暂停/继续；传输在后台进行，关闭窗口不会取消。本机路径须为绝对路径。",
                    TextWrapping = TextWrapping.Wrap, Foreground = Hint()
                }, hostBox, direction, remote, local, replaceBox, info),
                () =>
                {
                    string alias = hostBox.SelectedItem as string ?? throw new ArgumentException("请选择主机");
                    string op = direction.SelectedIndex == 1 ? "download" : "upload";
                    string remoteText = Required(remote);
                    if (!remoteText.StartsWith('/') || remoteText.Any(char.IsControl))
                        throw new ArgumentException("远端路径须为以 / 开头的绝对路径");
                    string localText = Required(local);
                    if (!Path.IsPathFullyQualified(localText))
                        throw new ArgumentException("本机路径须为绝对路径");
                    var route = SharedHostRoute.Create(alias, hosts, proxies) ??
                        throw new InvalidOperationException("主机或跳板/代理配置无法解析");
                    preparedRoute = route;
                    prepared = new ManagedTransferRequest(alias, op, remoteText, localText, Guid.NewGuid(),
                        replaceBox.IsChecked == true);
                    return Task.CompletedTask;
                }, CancellationToken.None, target: hostBox.SelectedItem as string);
            if (accepted && prepared is { } request && preparedRoute is { } frozen && !closed)
            {
                OpenSharedJobs();
                _ = SubmitManagedTransfer(source, request, frozen);
            }
        }
        catch (Exception ex) { jobsNotice = ex.Message; }
        if (!closed) { PaintJobs(); _ = RefreshJobs(force: true); }
    }

    /// <summary>Submits the confirmed managed transfer in the background: the input dialog has
    /// already closed, so the approval sidebar stays usable if the daemon waits for authorization.
    /// The pre-assigned transfer ID lets the jobs list reconcile an uncertain reply.</summary>
    private async Task SubmitManagedTransfer(DaemonClient source, ManagedTransferRequest request, SharedHostRoute route)
    {
        try
        {
            await VerifySharedHostRoutes([route], source, CancellationToken.None);
            var started = await source.StartManagedTransfer(request, CancellationToken.None);
            if (closed || client != source) return;
            jobsNotice = $"已创建后台传输 · {started.Host} · {started.StatusTitle} · {started.TransferId:D}";
            selectedTransferId = started.TransferId;
            if (JobsSectionPicker.SelectedIndex != 1) JobsSectionPicker.SelectedIndex = 1;
            else { _ = RefreshJobs(force: true); }
        }
        catch (ManagementResultUnknownException)
        {
            if (!closed) jobsNotice = $"后台传输提交结果待确认；不会自动重发，请核对任务 ID {request.TransferId:D} 与实际目标文件。";
        }
        catch (Exception ex)
        {
            if (!closed) jobsNotice = $"后台传输提交失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        if (!closed) PaintJobs();
    }

    /// <summary>Rechecks the exact host/jump/proxy chain against the daemon's current config.
    /// A changed route refuses the operation instead of silently using the new target.</summary>
    private async Task VerifySharedHostRoutes(SharedHostRoute[] routes, DaemonClient source, CancellationToken ct)
    {
        await source.Verify(ct);
        var hosts = await source.Hosts(ct);
        var proxies = routes.Any(route => route.Proxies.Length > 0) ? await source.Proxies(ct) : [];
        if (closed || client != source) throw new DaemonInstanceChangedException();
        if (!routes.All(route => route.Matches(hosts, proxies)))
            throw new IOException("主机、跳板或代理配置已变化，请重新选择目标。");
    }

    /// <summary>Freezes a route from the current host list and proxies, for a confirmation that
    /// will later re-verify against the daemon.</summary>
    private async Task<(SharedHostRoute Route, HostProxy[] Proxies)> FreezeSharedRoute(DaemonClient source,
        HostEntry[] hosts, string alias, CancellationToken ct)
    {
        var proxies = await source.Proxies(ct);
        var route = SharedHostRoute.Create(alias, hosts, proxies) ??
            throw new InvalidOperationException($"主机 {alias} 的跳板或代理配置无法解析，请刷新后再试。");
        return (route, proxies);
    }

    private void PaintJobs()
    {
        if (JobsStatus == null || ExecJobsPanel == null) return;
        jobsPainting = true;
        try
        {
            string section = JobsSection;
            ExecJobsPanel.Visibility = section == "exec" ? Visibility.Visible : Visibility.Collapsed;
            TransferJobsPanel.Visibility = section == "transfers" ? Visibility.Visible : Visibility.Collapsed;
            PlaybookJobsPanel.Visibility = section == "playbooks" ? Visibility.Visible : Visibility.Collapsed;
            JobsNewTransfer.Visibility = section == "transfers" && Supports("sftp.managed_transfers")
                ? Visibility.Visible : Visibility.Collapsed;
            JobsRefresh.IsEnabled = client != null && !jobsInFlight;
            JobsStatus.Text = client == null ? "尚未连接本地 daemon"
                : section == "exec" ? (Supports("exec.tasks") ? $"后台执行 · {sharedTasks.Length} 项任务" : "当前 daemon 无 exec.tasks")
                : section == "transfers" ? (Supports("sftp.managed_transfers") ? $"文件传输 · {sharedTransfers.Length} 项" : "当前 daemon 无 sftp.managed_transfers")
                : (Supports("playbooks.runs") ? $"剧本运行 · {backgroundRuns.Length} 项" : "当前 daemon 无 playbooks.runs");
            JobsNotice.Text = jobsNotice ?? "";
            JobsNotice.Visibility = JobsNotice.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            AutomationProperties.SetHelpText(JobsNotice, JobsNotice.Text);
            PaintExecJobs(section);
            PaintTransferJobs(section);
            PaintPlaybookJobs(section);
            PaintManagedBatches();
        }
        finally { jobsPainting = false; }
    }

    private void PaintExecJobs(string section)
    {
        if (section == "exec")
        {
            if (SharedTaskList.ItemsSource is not ExecTaskStatus[] current || !current.SequenceEqual(sharedTasks))
            {
                SharedTaskList.ItemsSource = sharedTasks;
                if (selectedSharedTaskId is { } id)
                {
                    var match = sharedTasks.FirstOrDefault(item => item.TaskId == id);
                    if (match != null) SharedTaskList.SelectedItem = match;
                }
            }
        }
        var row = selectedSharedTaskId is { } selected
            ? sharedTasks.FirstOrDefault(item => item.TaskId == selected) : null;
        ActivityPageViewHost.ExecTaskListFrame.Visibility = sharedTasks.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        SharedTaskStop.Visibility = SharedTaskOutput.Visibility = row == null ? Visibility.Collapsed : Visibility.Visible;
        if (row == null)
        {
            SharedTaskHeading.Text = client == null ? "连接本机服务后可查看后台任务。" :
                !Supports("exec.tasks") ? "当前服务不支持后台执行。" :
                sharedTasks.Length == 0 ? "可从执行窗口启动后台任务，或按批次请求 ID 只读查询。" :
                "选择一条后台任务查看进度与输出";
            SharedTaskMeta.Text = "";
            SharedTaskOutput.Text = "";
            SharedTaskResultNote.Text = "";
            SharedTaskStop.IsEnabled = false;
            return;
        }
        SharedTaskHeading.Text = $"{row.Host} · {row.StatusTitle}" + (row.OutcomeUnknown ? " · 结果待确认" : "");
        SharedTaskMeta.Text = $"任务 ID {row.TaskId}" +
            (row.RequestId is { Length: > 0 } request ? $"\n请求 ID {request}" : "") +
            (row.BatchRequestId is { Length: > 0 } batch ? $"\n批次请求 ID {batch}" : "") +
            $"\n来源 {row.Source} · 派发 {(row.Dispatched ? "是" : "否")} · 标准输出 {row.StdoutBytes} B · 标准错误 {row.StderrBytes} B" +
            $"\n命令：{row.Command}";
        string text = taskStdout.Text;
        if (taskStderr.Text.Length > 0) text += "\n--- stderr ---\n" + taskStderr.Text;
        if (taskStdout.Incomplete || taskStderr.Incomplete) text += "\n\n[部分历史输出已截断或存在空档；以上为按偏移拼接的可见字节。]";
        SharedTaskOutput.Text = text;
        AutomationProperties.SetHelpText(SharedTaskOutput, text);
        string note = taskDetailError != null ? $"读取任务输出失败 · {taskDetailError}"
            : taskResultResponse?.Error is { } error
                ? $"结果 · {error.Text}" + (SharedCoreModel.FormatEvidence(error.ExecutionEvidence) is { Length: > 0 } evidence
                    ? $"\n{evidence}" : "")
            : taskResultResponse?.Result is { } result
                ? $"退出码 {result.ExitCode?.ToString() ?? "未知"} · {result.DurationMs} ms · {ExecutionModel.RiskLabel(result.RiskLevel)}" +
                  (result.Truncated ? $" · 输出已截断（丢弃 {result.DroppedBytes} B）" : "") +
                  (string.IsNullOrEmpty(result.Stderr) ? "" : $"\n标准错误：{result.Stderr}")
            : row.Finished ? "正在读取最终结果…" : "任务尚未结束；输出按偏移持续读取，不会消耗。";
        SharedTaskResultNote.Text = note;
        AutomationProperties.SetHelpText(SharedTaskResultNote, note);
        SharedTaskStop.IsEnabled = !row.Finished && !taskStopBusy && client?.Supports("exec.tasks") == true;
    }

    private void PaintTransferJobs(string section)
    {
        if (section == "transfers")
        {
            if (TransferTaskList.ItemsSource is not ManagedTransfer[] current || !current.SequenceEqual(sharedTransfers))
            {
                TransferTaskList.ItemsSource = sharedTransfers;
                if (selectedTransferId is { } id)
                {
                    var match = sharedTransfers.FirstOrDefault(item => item.TransferId == id);
                    if (match != null) TransferTaskList.SelectedItem = match;
                }
            }
        }
        var row = CurrentTransfer?.Row;
        TransferJobsSummary.Text = !Supports("sftp.managed_transfers") ? "当前 daemon 未声明 sftp.managed_transfers。"
            : sharedTransfers.Length == 0 ? "暂无后台传输任务。可点「新建后台传输…」，在独立窗口中跨页观察进度，或从文件面板发起。"
            : "传输由 daemon 托管，关闭窗口继续运行；暂停与继续只操作选中的任务。";
        TransferPause.IsEnabled = row?.CanPause == true && !transferControlBusy;
        TransferResume.IsEnabled = row?.CanResume == true && !transferControlBusy;
        TransferNote.Text = row == null ? "选择一条传输查看暂停/继续条件"
            : $"{(row.CanPause ? "可暂停" : row.CanResume ? "可继续" : row.TerminalId != null ? "终端附件传输不可在此暂停" : "当前状态不可暂停/继续")} · {row.Host} · {row.StatusTitle}";
    }

    private void PaintPlaybookJobs(string section)
    {
        if (section == "playbooks")
        {
            if (PlaybookRunsList.ItemsSource is not BackgroundPlaybookSummary[] current || !current.SequenceEqual(backgroundRuns))
            {
                PlaybookRunsList.ItemsSource = backgroundRuns;
                if (selectedPlaybookRunId is { } id)
                {
                    var match = backgroundRuns.FirstOrDefault(item => item.RunId == id);
                    if (match != null) PlaybookRunsList.SelectedItem = match;
                }
            }
        }
        if (selectedPlaybookRunId is not { } selected)
        {
            string hint = !Supports("playbooks.runs") ? "当前 daemon 未声明 playbooks.runs。"
                : backgroundRuns.Length == 0 ? "暂无后台剧本运行。在 Playbook 窗口预演后选择「后台运行」。"
                : "选择一条运行查看进度与 outcome；进度来自执行审计，不重新执行任何步骤。";
            PlaybookRunOutput.Text = hint;
            AutomationProperties.SetHelpText(PlaybookRunOutput, hint);
            return;
        }
        if (backgroundRunDetail is not { } detail)
        {
            PlaybookRunOutput.Text = "正在读取运行状态…";
            return;
        }
        var lines = new List<string>
        {
            $"运行 ID {detail.RunId:D}",
            $"{detail.Playbook} · {detail.Host} · {(detail.Finished ? "已结束" : "运行中")}"
        };
        if (detail.Outcome?.Result is { } result)
        {
            lines.Add($"{(result.Success ? "全部成功" : "存在失败")} · 成功 {result.Succeeded} / {result.Failed} · {result.TotalDurationMs} ms");
            lines.AddRange(result.StepsCompleted.Select(step => $"· {step.Step + 1}. {step.Command} · {step.Detail}"));
        }
        else if (detail.Outcome?.Error is { } error)
        {
            lines.Add($"运行失败 · {error.Text}");
        }
        else if (detail.Outcome?.Status is { } status && detail.Finished)
        {
            lines.Add($"运行被拒绝或失败 · HTTP {status}");
        }
        if (detail.Progress is { Length: > 0 } progress)
        {
            lines.Add("");
            lines.Add($"已记录 {progress.Length} 条步骤进度：");
            lines.AddRange(progress.Reverse().Take(50).Select(entry =>
                $"· {entry.Command} · {DecisionLabel(entry.Decision)} · {ExecutionLabel(entry)}"));
        }
        string output = string.Join("\n", lines);
        PlaybookRunOutput.Text = output;
        AutomationProperties.SetHelpText(PlaybookRunOutput, output);
    }
}
