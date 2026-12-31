using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// WA04 C1/C2: main-window unified lifecycle snapshot and exit confirmation. Driven by business
/// state only (PTY/session state, job flags, unconfirmed IDs), never button captions or titles.
/// The shared daemon is never stopped by closing the client.
/// </summary>
public sealed partial class MainWindow
{
    private bool closeFlowRunning, broadcastSending, broadcastUnconfirmed;
    private ContentDialog? exitDialog;
    private int exitConfirmations;

    internal ExitStateSnapshot CollectExitSnapshot()
    {
        var items = new List<ExitStateItem>();
        string instance = review?.Client.IdentityKey ?? client?.IdentityKey ?? "";
        void Add(ExitSubject subject, string id, string label, int count, ExitImpact impact, string detail) =>
            items.Add(new ExitStateItem(subject, id, label, count, impact, detail, instance));

        var panes = Panes.ToArray();
        foreach (var pane in panes.Where(p => p.Session.State != PtyState.Closed))
        {
            Add(pane.IsShell ? ExitSubject.ActiveLocalShell : ExitSubject.ActiveSshPty, pane.ViewId.ToString(), pane.Label, 1, ExitImpact.InterruptsLocal,
                pane.IsShell ? "关闭将结束本机 Shell 及其子进程，重新打开不会恢复或重发输入。" :
                "关闭将结束此本地 SSH 终端连接；远端进程与共享 daemon 不必然随之停止。");
        }

        int closing = closingPanes.Count(task => !task.IsCompleted);
        if (closing > 0)
            Add(ExitSubject.ClosingPane, "closing-panes", "正在释放的终端窗格", closing,
                ExitImpact.InterruptsLocal, "窗格释放尚未完成。");

        foreach (var pane in panes)
        {
            var task = pane.Files.Task;
            if (pane.Files.Transfer != null || task?.State is TransferTaskState.Running or TransferTaskState.Cancelling)
            {
                Add(ExitSubject.TerminalFileTransfer, $"transfer:{pane.ViewId}", pane.Label, 1,
                    ExitImpact.InterruptsLocal, "窗格文件传输仍在进行，退出会停止本地传输循环。");
            }
            else if (task?.State == TransferTaskState.Unconfirmed)
            {
                Add(ExitSubject.TerminalFileTransfer, $"transfer-unknown:{pane.ViewId}", pane.Label, 1,
                    ExitImpact.ResultUnknown, "文件传输结果待确认，不会自动重发。");
            }
            if (pane.Files.Working && pane.Files.Transfer == null)
            {
                Add(ExitSubject.BatchFileOperation, $"file-op:{pane.ViewId}", pane.Label, 1,
                    ExitImpact.InterruptsLocal, "窗格批量文件操作在途，退出会中断本地操作等待。");
            }
        }

        // Integration (Agent A): A's queue snapshot carries the frozen transfer_id; deduplicate
        // against WA04's daemon-wide transfer cache so an accepted transfer is reported once.
        var bridgeTransferIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (ManagedBatchExitBridge.Provider is { } provider)
        {
            try
            {
                foreach (var entry in (provider() ?? Enumerable.Empty<ManagedQueueExitEntry>()).DistinctBy(e => e.Id))
                {
                    if (!entry.Id.Contains(":dir:", StringComparison.Ordinal)) bridgeTransferIds.Add(entry.Id);
                    items.Add(entry.ToExitItem(instance));
                }
            }
            catch { }
        }
        foreach (var transfer in sharedTransfers.Where(t => t.Status == "running" && !bridgeTransferIds.Contains(t.TransferId.ToString("D"))))
        {
            Add(ExitSubject.ManagedParallelTransfer, $"managed:{transfer.TransferId:D}", transfer.Summary, 1,
                ExitImpact.DaemonManagedContinues, "已被 daemon 接收的传输继续运行，可在「活动 → 文件传输」查询。");
        }

        if (broadcastSending)
            Add(ExitSubject.BroadcastSend, "broadcast-send", "终端广播发送", 1,
                ExitImpact.InterruptsLocal, "广播批次正在发送，退出会中断本地发送等待。");
        if (broadcastUnconfirmed)
            Add(ExitSubject.BroadcastSend, "broadcast-unknown", "广播发送结果未确认", 1,
                ExitImpact.ResultUnknown, "部分或全部终端可能已收到命令；不会自动重发。");

        if (ExecutionWindow.Open is { } execWindow)
        {
            var exec = execWindow.LifecycleSnapshot;
            if (exec.Running)
            {
                var (subject, label) = exec.Kind switch
                {
                    "single" => (ExitSubject.ForegroundSingleExec, "前台单机执行"),
                    "batch" => (ExitSubject.ForegroundBatchExec, "前台批量执行"),
                    "ping" => (ExitSubject.ForegroundBatchExec, "前台批量探测"),
                    _ => (ExitSubject.InflightOrUnknownOperation, "后台任务提交")
                };
                Add(subject, "exec-active:" + (exec.ActiveRequestId ?? exec.Kind ?? "run"), label, 1,
                    ExitImpact.InterruptsLocal, "本地请求/等待仍在进行；已下发到远端的命令不必然停止。");
            }
            if (exec.UnconfirmedRequestId is { } unknownExec)
            {
                Add(ExitSubject.InflightOrUnknownOperation, "exec-unknown:" + unknownExec, $"执行请求 {unknownExec}", 1,
                    ExitImpact.ResultUnknown, "提交结果未确认，重开后可按请求 ID 核对，不会自动重发。");
            }
        }
        else if (ExecutionWindow.RecoverableRequestFor(instance) is { } savedRequest)
        {
            Add(ExitSubject.InflightOrUnknownOperation, "exec-unknown:" + savedRequest, $"后台提交 {savedRequest}", 1,
                ExitImpact.ResultUnknown, "结果未确认的后台请求不会自动重发，可重开执行窗口核对。");
        }

        var runningTasks = sharedTasks.Where(task => !task.Finished).ToArray();
        if (runningTasks.Length > 0)
        {
            Add(ExitSubject.BackgroundExecTask, "shared-tasks",
                "后台执行任务（如 " + string.Join("、", runningTasks.Take(3).Select(t => t.Host)) + "）",
                runningTasks.Length, ExitImpact.DaemonManagedContinues,
                "daemon 托管任务退出后继续运行，可在「活动 → 后台执行」按任务 ID 查询。");
        }

        if (SnippetRunWindow.Open is { } snippetWindow)
        {
            var snippet = snippetWindow.LifecycleSnapshot;
            if (snippetWindow.HasDraft)
                Add(ExitSubject.SnippetExecution, "snippet-draft", $"片段「{snippet.SnippetName}」的参数草稿", 1,
                    ExitImpact.UnsavedDraft, "关闭后会丢失本次输入的参数和目标。");
            if (snippet.Executing)
                Add(ExitSubject.SnippetExecution, "snippet-exec", snippet.SnippetName, 1,
                    ExitImpact.InterruptsLocal, "片段执行请求在途；远端命令可能已开始执行，结果以 daemon/审计为准。");
            if (snippet.Unconfirmed)
            {
                Add(ExitSubject.InflightOrUnknownOperation, "snippet-unknown:" + (snippet.LastRunId?.ToString() ?? snippet.SnippetName),
                    $"片段「{snippet.SnippetName}」结果未确认", 1, ExitImpact.ResultUnknown,
                    "不会自动重发，请按主机和片段名称核对审计。");
            }
            if (snippet.Previewing && !snippet.Executing)
            {
                Add(ExitSubject.SnippetExecution, "snippet-preview", $"片段预览：{snippet.SnippetName}", 1,
                    ExitImpact.ObservationOnly, "预览不执行命令，仅观察。");
            }
        }
        else if (SnippetRunWindow.RecoverableSnippetFor(instance) is { } snippetName)
        {
            Add(ExitSubject.InflightOrUnknownOperation, "snippet-unknown:" + snippetName, $"片段「{snippetName}」结果未确认", 1,
                ExitImpact.ResultUnknown, "不会自动重发，请核对运行状态。");
        }

        if (PlaybooksWindow.Open is { } playbookWindow)
        {
            if (playbookWindow.IsRunningPlaybook)
                Add(ExitSubject.PlaybookExecution, "pb-run", "正在运行的 Playbook", 1,
                    ExitImpact.InterruptsLocal, "关闭将丢失本窗口的结果跟踪；不必然终止远端已下发步骤。");
            if (playbookWindow.HasUnsavedDraft)
                Add(ExitSubject.PlaybookDraft, "pb-draft", "Playbook 编辑器未保存内容", 1,
                    ExitImpact.UnsavedDraft, "未保存的草稿在放弃确认前不会丢弃。");
            if (playbookWindow.HasNoticeUnknown || playbookWindow.UnconfirmedRunCount > 0)
            {
                Add(ExitSubject.InflightOrUnknownOperation, "pb-unknown", "Playbook 未确认运行记录",
                    Math.Max(1, playbookWindow.UnconfirmedRunCount), ExitImpact.ResultUnknown,
                    "运行结果仍未确认，关闭提示不会抹除远端已执行事实。");
            }
            if (!playbookWindow.IsRunningPlaybook && playbookWindow.HasActiveOperation)
            {
                Add(ExitSubject.ChildExclusiveOperation, "pb-busy",
                    playbookWindow.ActiveOperationKind == "dry" ? "Playbook 预演中" : "Playbook 窗口操作进行中", 1,
                    ExitImpact.InterruptsLocal, "子窗口存在不可重复提交的进行中操作。");
            }
            if (playbookWindow.PromptActive)
            {
                Add(ExitSubject.ChildExclusiveOperation, "pb-prompt", "Playbook 确认对话框", 1,
                    ExitImpact.InterruptsLocal, "请先完成子窗口内的确认。");
            }
        }

        if (approvalPolicyWindow is { } policies)
        {
            if (policies.HasDraft)
                Add(ExitSubject.ApprovalPolicyDraft, "approval-policy-draft", "审批策略", 1,
                    ExitImpact.UnsavedDraft, "退出会放弃未保存的策略草稿。");
            if (policies.HasUnconfirmedWrite)
                Add(ExitSubject.InflightOrUnknownOperation, "approval-policy-write", "审批策略写入", 1,
                    ExitImpact.ResultUnknown, "可重新打开策略窗口读取服务端结果。");
        }

        if (localEnvironmentEditor is { } environmentEditor)
        {
            if (environmentEditor.HasDraft)
                Add(environmentEditor.IsRemoteSource ? ExitSubject.RemoteEnvironmentDraft : ExitSubject.LocalEnvironmentDraft,
                    "environment-draft:" + environmentEditor.ExitSourceLabel, environmentEditor.ExitSourceLabel, 1,
                    ExitImpact.UnsavedDraft, "退出会放弃未保存的环境草稿。");
            if (environmentEditor.HasUnconfirmedWrite)
                Add(ExitSubject.InflightOrUnknownOperation, "environment-write:" + environmentEditor.ExitSourceLabel,
                    environmentEditor.ExitSourceLabel, 1, ExitImpact.ResultUnknown, "请在原服务重新读取环境配置，核对写入结果。");
        }

        void AddFileEditor(IndependentEditorExitState? state, string prefix)
        {
            if (state is not { } editor) return;
            if (editor.Dirty)
                Add(ExitSubject.IndependentEditorDraft, prefix + "file-draft:" + editor.Target, editor.Target, 1,
                    ExitImpact.UnsavedDraft, "退出将放弃尚未保存的文件内容。");
            if (editor.Unknown)
                Add(ExitSubject.InflightOrUnknownOperation, prefix + "file-write:" + editor.Target, editor.Target, 1,
                    ExitImpact.ResultUnknown, "保存结果未确认，请在原文件所在位置核对。");
        }
        AddFileEditor(IndependentEditorState, "");
        AddFileEditor(localShellEditor?.State, "shell-");

        if (HasIndependentFilesUnknown)
            Add(ExitSubject.InflightOrUnknownOperation, "independent-file-write", "独立文件管理", 1,
                ExitImpact.ResultUnknown, "文件操作的回执尚未确认，请先在原主机核对结果。");

        if (registeredConnections?.HasUnknown == true)
            Add(ExitSubject.InflightOrUnknownOperation, "registered-connection", "登记服务连接", 1,
                ExitImpact.ResultUnknown, "连接操作未确认，请在原登记服务核对主机状态，不要重复提交。");

        if (registeredCredentials?.HasDraft == true || registeredTeam?.HasDraft == true || registeredPalette?.HasDraft == true || registeredManagement?.HasDraft == true)
            Add(ExitSubject.RegisteredWorkspaceDraft, "registered-workspace-draft", "登记服务操作与管理", 1,
                ExitImpact.UnsavedDraft, "退出会丢弃尚未提交的登记服务草稿。");

        if (AutoBackupUnknown)
            Add(ExitSubject.InflightOrUnknownOperation, "webdav-auto", "本机自动备份", 1,
                ExitImpact.ResultUnknown, "自动备份结果待核对，请在原账户确认。");
        if (registeredCredentials?.HasUnknown == true || RegisteredNotificationsUnknown ||
            registeredTeam?.HasUnknown == true || registeredSync?.HasUnknown == true ||
            registeredPalette?.HasUnknown == true || registeredManagement?.HasUnknown == true ||
            registeredFiles?.HasUnknown == true || RegisteredFilesWindow.HasUnknownQueue(this))
            Add(ExitSubject.InflightOrUnknownOperation, "registered-workspace-write", "登记服务操作与传输", 1,
                ExitImpact.ResultUnknown, "登记服务操作或传输结果未确认，请在原服务核对，不要重发。");

        if (WebDavQuickSyncUnknown)
            Add(ExitSubject.InflightOrUnknownOperation, "webdav-quick-sync", "WebDAV 立即同步", 1,
                ExitImpact.ResultUnknown, "本次同步结果待确认，请先核对原 WebDAV 目标的备份状态。");

        if (RegisteredSettingsUnknown)
            Add(ExitSubject.InflightOrUnknownOperation, "registered-settings-write", "登记服务设置", 1,
                ExitImpact.ResultUnknown, "快照或录制操作结果未确认，请在原服务核对后再操作。");

        if (tunnelBatchWindow is { } tunnels)
        {
            if (tunnels.HasDraft)
                Add(ExitSubject.TunnelBatchDraft, "tunnel-batch-draft", "批量新建隧道", 1,
                    ExitImpact.UnsavedDraft, "退出会放弃未提交的规则。");
            if (tunnels.HasUnknownResult)
                Add(ExitSubject.InflightOrUnknownOperation, "tunnel-batch-write", "批量新建隧道", 1,
                    ExitImpact.ResultUnknown, "部分规则结果未确认。请先刷新隧道列表核对。");
        }

        if (review is { } connection)
        {
            int sending = connection.Decisions.Count(pair => pair.Value == WriteStage.Sending);
            if (sending > 0)
                Add(ExitSubject.InflightOrUnknownOperation, "approval-sending", "审批提交在途", sending,
                    ExitImpact.InterruptsLocal, "审批决定正在提交。");
            int uncertain = connection.UncertainDecisions.Count;
            if (uncertain > 0)
                Add(ExitSubject.InflightOrUnknownOperation, "approval-unknown", "审批结果未确认", uncertain,
                    ExitImpact.ResultUnknown, "审批结果未确认，需核对后处理，不自动重发。");
        }

        if (gateModel.State == GateControlState.Submitting)
            Add(ExitSubject.InflightOrUnknownOperation, "gate-submitting", "执行 Gate 变更提交中", 1,
                ExitImpact.ResultUnknown, "Gate 变更请求可能已到达 daemon，请以重新读取的状态为准。");
        if (managementDialogSubmitting)
            Add(ExitSubject.InflightOrUnknownOperation, "mgmt-submitting", "管理窗口写操作提交中", 1,
                ExitImpact.ResultUnknown, "写操作结果可能尚未确认。");

        if (SharedFileBatchWindow.Open is { } batchWindow)
        {
            var batch = batchWindow.LifecycleSnapshot;
            if (batch.SubmittingWrite)
                Add(ExitSubject.InflightOrUnknownOperation, "batch-submitting", "共享文件批次提交中", 1,
                    ExitImpact.ResultUnknown, "批次创建请求在途，可能已被 daemon 接收。");
            else if (batch.Unconfirmed)
                Add(ExitSubject.InflightOrUnknownOperation, "batch-unknown:" + (batch.BatchId?.ToString() ?? "pending"),
                    "文件批次结果未确认", 1, ExitImpact.ResultUnknown, "可按批次 ID 查询，不会自动重发。");
            if (batchWindow.DaemonBatchContinues && batch.BatchId is { } batchId)
                Add(ExitSubject.ManagedParallelTransfer, $"batch:{batchId:D}", $"文件批次 {batchId:D}", 1,
                    ExitImpact.DaemonManagedContinues, "daemon 托管批次退出后继续运行，可重开批次窗口查询。");
        }
        else if (SharedFileBatchWindow.RecoverableBatchFor(instance) is { } savedBatch)
        {
            Add(ExitSubject.InflightOrUnknownOperation, "batch-unknown:" + savedBatch, $"文件批次 {savedBatch:D}", 1,
                ExitImpact.ResultUnknown, "批次结果待核对，可重开批次窗口只读查询。");
        }

        if (RecordingWindow.OpenCount > 0)
            Add(ExitSubject.ObservationWindow, "recordings", "回放窗口", RecordingWindow.OpenCount,
                ExitImpact.ObservationOnly, "仅回放观察，关闭不影响任何远端或 daemon 状态。");

        return LifecycleCollector.Build(items, instance);
    }

    private async void HandleMainWindowClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        if (exiting || closed) return;
        args.Cancel = true;
        await RequestMainWindowExitAsync(allowMinimize: true);
    }

    private async Task RequestMainWindowExitAsync(bool allowMinimize)
    {
        if (closed || exiting || closeFlowRunning) return;
        if (requestCloseHostDialog is { } closeHostDialog)
        {
            closeHostDialog();
            return;
        }
        if (ChildWriteBlocksExit()) return;
        if (allowMinimize && TryMinimizeOnWindowClose()) return;

        closeFlowRunning = true;
        try
        {
            // sharedTasks / sharedTransfers are page-scoped caches only refreshed while the
            // Activity → 任务 pane is visible. Refresh them read-only so closing from another page
            // still summarizes daemon-managed work accurately; failure never blocks exit.
            await RefreshExitSharedJobsAsync();

            var initial = CollectExitSnapshot();
            if (!initial.RequiresConfirmation && !PlaybooksWindow.BlocksParentClose)
            {
                if (closeDialog || editDialogOpen || gateDialog != null)
                {
                    SetExitStatusText("当前有对话框正在显示，请先关闭对话框后再退出。");
                    return;
                }
                closeDialog = true;
                registeredConnections?.RefreshOwnerState();
                localEnvironmentEditor?.RefreshOwnerState();
                if (!await PlaybooksWindow.ConfirmParentExitAsync() || exiting || closed) return;
                await ReleaseMainWindowForExitAsync();
                return;
            }

            if (closeDialog || editDialogOpen || gateDialog != null)
            {
                SetExitStatusText("当前有对话框或退出确认正在进行，请先完成当前对话框后再退出。");
                return;
            }

            closeDialog = true;
            registeredConnections?.RefreshOwnerState();
            localEnvironmentEditor?.RefreshOwnerState();
            var confirmedSnapshot = initial;
            exitConfirmations = 0;
            while (exitConfirmations < ExitConfirmationPolicy.MaxConfirmations)
            {
                exitConfirmations++;
                if (!await ShowExitConfirmDialogAsync(confirmedSnapshot))
                {
                    RestoreExitCancelFocus();
                    return;
                }

                // Preserve Playbook's own draft / unknown-run confirmation. If the operator chooses
                // 继续编辑/继续查看, nothing has been released and no state is lost.
                if (!await PlaybooksWindow.ConfirmParentExitAsync())
                {
                    SetExitStatusText("已保留 Playbook 草稿或确认状态，本次未退出。");
                    Root.Focus(FocusState.Programmatic);
                    return;
                }

                var current = CollectExitSnapshot();
                switch (ExitConfirmationPolicy.AfterConfirmation(confirmedSnapshot, current, exitConfirmations))
                {
                    case ExitConfirmationPolicy.Action.Release:
                        await ReleaseMainWindowForExitAsync();
                        return;
                    case ExitConfirmationPolicy.Action.CancelExit:
                        SetExitStatusText("退出期间任务状态再次变化，已保留工作区。请核对后重新退出。");
                        RestoreExitCancelFocus();
                        return;
                    case ExitConfirmationPolicy.Action.AskAgain:
                        confirmedSnapshot = current;
                        break;
                }
            }
        }
        catch (Exception ex)
        {
            SetExitStatusText("退出流程已中止：" + ex.Message);
        }
        finally
        {
            closeDialog = exiting;
            closeFlowRunning = false;
            if (!exiting)
            {
                registeredConnections?.RefreshOwnerState();
                localEnvironmentEditor?.RefreshOwnerState();
            }
        }
    }

    private async Task RefreshExitSharedJobsAsync()
    {
        if (client is not { } source) return;
        using var cts = new System.Threading.CancellationTokenSource(TimeSpan.FromSeconds(3));
        var tasks = Task.Run(async () =>
        {
            try
            {
                if (!source.Supports("exec.tasks")) return;
                var report = await source.Tasks(cts.Token);
                if (!closed && !exiting && ReferenceEquals(client, source)) sharedTasks = report.Tasks;
            }
            catch { }
        });
        var transfers = Task.Run(async () =>
        {
            try
            {
                if (!source.Supports("sftp.managed_transfers")) return;
                var report = await source.Transfers(cts.Token);
                if (!closed && !exiting && ReferenceEquals(client, source)) sharedTransfers = report.Transfers;
            }
            catch { }
        });
        try { await Task.WhenAll(tasks, transfers).WaitAsync(TimeSpan.FromSeconds(3)); }
        catch { }
    }

    private void BindManagedBatchExitBridge()
    {
        ManagedBatchExitBridge.Provider = BuildManagedQueueExitEntries;
    }

    internal IEnumerable<ManagedQueueExitEntry> BuildManagedQueueExitEntries()
    {
        var snapshot = GetManagedBatchExitState();
        var list = new List<ManagedQueueExitEntry>(snapshot.Items.Length);
        foreach (var item in snapshot.Items)
        {
            var stage = item.State switch
            {
                ManagedBatchExitState.Queued => ManagedQueueStage.Queued,
                ManagedBatchExitState.Dispatching => ManagedQueueStage.Dispatching,
                ManagedBatchExitState.Accepted => ManagedQueueStage.Accepted,
                ManagedBatchExitState.Paused => ManagedQueueStage.Paused,
                ManagedBatchExitState.Failed => ManagedQueueStage.Failed,
                _ => ManagedQueueStage.Unknown
            };
            bool isDir = item.TaskId.Contains(":dir:", StringComparison.Ordinal);
            string shortId = item.TaskId.Length > 8 ? item.TaskId.Substring(0, 8) : item.TaskId;
            string label = isDir ? $"目录准备 {item.DirectoryPath ?? shortId}" : $"托管传输 {shortId}";
            list.Add(new ManagedQueueExitEntry(item.TaskId, label, stage, 1, item.DaemonInstance));
        }
        return list;
    }

    private void RestoreExitCancelFocus()
    {
        if (closed || exiting) return;
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (closed || exiting || remotePage) return;
            if (commandPanelMode != null && commandSearchBox?.Focus(FocusState.Programmatic) == true) return;
            FocusTerminal();
        });
    }

    private void SetExitStatusText(string text)
    {
        try
        {
            Status.Text = text;
            ToolTipService.SetToolTip(Status, text);
            AutomationProperties.SetHelpText(Status, text);
        }
        catch { }
    }

    private async Task<bool> ShowExitConfirmDialogAsync(ExitStateSnapshot snapshot)
    {
        var summary = new TextBlock
        {
            Text = snapshot.FormatSummary(),
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true
        };
        AutomationProperties.SetAutomationId(summary, "ExitSummaryText");
        AutomationProperties.SetHelpText(summary, summary.Text);

        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot,
            Title = "退出 Agent2SSH？",
            Content = new ScrollViewer { Content = summary, MaxHeight = 420 },
            PrimaryButtonText = "退出",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        exitDialog = dialog;
        try
        {
            return await dialog.ShowThemedAsync() == ContentDialogResult.Primary;
        }
        catch (Exception ex)
        {
            SetExitStatusText("退出确认框未能显示，已取消本次退出：" + ex.Message);
            return false;
        }
        finally
        {
            if (ReferenceEquals(exitDialog, dialog)) exitDialog = null;
        }
    }

    private bool ChildWriteBlocksExit()
    {
        if (localShellEditor is { } localEditor && (localEditor.State.Writing || localEditor.HasUnfinishedWork))
        {
            SetExitStatusText("本机文件编辑器仍有操作，请完成确认或等待当前请求结束。");
            localEditor.Activate();
            return true;
        }
        if (IndependentEditorState is { Writing: true })
        {
            SetExitStatusText("独立文件编辑器正在保存，请等待本次写入结束后再退出。");
            ActivateIndependentEditor();
            return true;
        }
        if (HasIndependentFilesWork)
        {
            SetExitStatusText("独立文件窗口仍有操作，请完成确认或等当前请求返回后再退出。");
            if (!editDialogOpen) OpenIndependentFiles();
            return true;
        }
        if (registeredConnections is { Busy: true } connections)
        {
            SetExitStatusText("请先在登记服务连接窗口完成确认，或等待本次请求返回。");
            connections.Activate();
            return true;
        }
        if (registeredCredentials?.Busy == true || RegisteredNotificationsBusy)
        {
            SetExitStatusText("请等待登记服务凭据或通知操作结束后再退出。");
            if (registeredCredentials?.Busy == true) registeredCredentials.Activate();
            else OpenRegisteredNotifications();
            return true;
        }
        if (AutoBackupBusy)
        {
            SetExitStatusText("本机自动备份正在运行，请等待操作完成。");
            return true;
        }
        if (registeredTeam?.Busy == true || registeredSync?.Busy == true)
        {
            SetExitStatusText("登记服务配置或同步操作正在进行，请先处理当前请求。");
            if (registeredTeam?.Busy == true) registeredTeam.Activate();
            else registeredSync?.Activate();
            return true;
        }
        if (registeredNavigating || registeredPalette?.Busy == true || registeredManagement?.Busy == true ||
            registeredFiles?.Busy == true || RegisteredFilesWindow.HasBusyQueue(this))
        {
            SetExitStatusText("登记服务操作或文件传输仍在进行，请先完成确认或等待结果。");
            if (registeredManagement?.Busy == true) registeredManagement.Activate();
            else if (registeredPalette?.Busy == true) registeredPalette.Activate();
            else if (!registeredNavigating) FilesWorkspace().Activate();
            return true;
        }
        if (WebDavQuickSyncBusy)
        {
            SetExitStatusText("WebDAV 立即同步正在核对、确认或上传，请等待操作结束后再退出。");
            return true;
        }
        if (RegisteredSettingsBusy)
        {
            SetExitStatusText("请先在登记服务设置中完成确认，或等待正在提交的请求返回。");
            registeredSettingsWindow?.Activate();
            return true;
        }
        if (tunnelBatchWindow is not { IsSubmitting: true } batch) return false;
        SetExitStatusText("批量新建隧道正在提交。请等待当前规则返回结果，或先停止后续提交。");
        batch.Activate();
        return true;
    }

    private async Task ReleaseMainWindowForExitAsync()
    {
        // A child window can start a submission while an exit confirmation is visible.
        if (exiting || closed || ChildWriteBlocksExit()) return;
        exiting = true;
        try { exitDialog?.Hide(); } catch { }
        exitDialog = null;
        try { gateDialog?.Hide(); } catch { }

        LeaveTerminalInput();
        EndPointerGesture();
        redraw.Stop();
        reviewClock.Stop();
        configRefreshTimer?.Stop();
        currentPane = null;
        frame = null;

        // Stop Agent A's local queue from dispatching further Queued items, and release Agent B's
        // history/blocks overlay (and any pane-bound redacted copy) without refocusing the terminal.
        try { managedBatches.StopScheduling(); } catch { }
        try { CloseCommandPanels(restoreFocus: false); } catch { }
        try { commandCopyCenter?.CancelAll(); } catch { }

        try { stopActiveManagementDialog?.Invoke(); } catch { }
        PlaybooksWindow.ForceCloseForExit();
        ExecutionWindow.CloseIfOpen();
        settingsWindow.ForceCloseForExit();
        SharedFileBatchWindow.ForceCloseForExit();
        SnippetRunWindow.ForceCloseForExit();
        RecordingWindow.CloseAll();
        localShellEditor?.ForceClose();

        var releases = Panes.Select(ReleasePane).Concat(closingPanes).ToArray();
        tabs.Clear();
        try { await Task.WhenAll(releases).WaitAsync(TimeSpan.FromSeconds(10)); }
        catch { }
        DispatcherQueue.TryEnqueue(Close);
    }
}
