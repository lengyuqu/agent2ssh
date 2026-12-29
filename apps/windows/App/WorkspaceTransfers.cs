using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private readonly Dictionary<Guid, TransferTask> workspaceSerial = [];
    private readonly HashSet<Guid> detachedTransferReads = [];
    private readonly Dictionary<Guid, WorkspaceTransferCard> workspaceTransferCards = [];
    private readonly Dictionary<Guid, WorkspaceTransferCard> workspaceBatchCards = [];
    private bool workspaceQueueOpen;

    private sealed record WorkspaceTransferCard(StackPanel View, TextBlock Title, TextBlock Detail,
        Button Locate, Button Continue, Button Cancel, Button Verify);

    private TerminalPane? WorkspaceTransferPane(FileTransferBinding binding) =>
        Panes.FirstOrDefault(pane => WorkspaceTransferModel.Owns(binding, ActiveTransferBinding(pane)));

    private void TrackWorkspaceTransfer(TransferTask task)
    {
        workspaceSerial[task.Id] = task;
        foreach (var finished in workspaceSerial.Values
                     .Where(item => item.State == TransferTaskState.Finished)
                     .Reverse().Skip(12).ToArray())
            workspaceSerial.Remove(finished.Id);
    }

    private void OpenWorkspaceTransfers(object sender, object e)
    {
        workspaceQueueOpen = true;
        PaintWorkspaceTransfers();
    }

    private void CloseWorkspaceTransfers(object sender, object e) => workspaceQueueOpen = false;

    private void OpenWorkspaceDaemonJobs(object sender, RoutedEventArgs e)
    {
        WorkspaceTransferFlyout.Hide();
        JobsSectionPicker.SelectedIndex = 1;
        OpenSharedJobs();
    }

    private void PaintWorkspaceTransfers()
    {
        if (WorkspaceTransfersButton == null || closed) return;
        int active = WorkspaceTransferModel.ActiveCount(workspaceSerial.Values, managedBatches.Runs);
        bool available = workspaceSerial.Count != 0 || managedBatches.Runs.Count != 0 ||
            client?.Supports("sftp.managed_transfers") == true;
        bool queueShown = QueueStrip.Visibility == Visibility.Visible;
        WorkspaceTransfersButton.Visibility = available && queueShown ? Visibility.Visible : Visibility.Collapsed;
        ResidentTransfer.Visibility = available && !queueShown ? Visibility.Visible : Visibility.Collapsed;
        WorkspaceTransfersButton.Content = active == 0 ? "传输队列" : $"传输队列 ({active})";
        ResidentTransfer.Content = active == 0 ? "传输" : $"传输 {active}";
        AutomationProperties.SetHelpText(WorkspaceTransfersButton, $"运行中 {active} 个批次");
        AutomationProperties.SetName(ResidentTransfer, $"打开传输队列，运行中 {active} 个批次");
        ToolTipService.SetToolTip(ResidentTransfer, $"传输队列 · 运行中 {active} 个批次");
        if (!workspaceQueueOpen) return;
        WorkspaceDaemonJobs.Visibility = client?.Supports("sftp.managed_transfers") == true
            ? Visibility.Visible : Visibility.Collapsed;
        foreach (var id in workspaceSerial.Keys.Reverse())
        {
            var task = workspaceSerial[id];
            if (!workspaceTransferCards.TryGetValue(id, out var card))
            {
                card = MakeWorkspaceTransferCard(id, managed: false);
                workspaceTransferCards.Add(id, card);
                WorkspaceSerialCards.Children.Insert(0, card.View);
            }
            PaintWorkspaceSerial(card, task);
        }
        foreach (var id in workspaceTransferCards.Keys.Where(id => !workspaceSerial.ContainsKey(id)).ToArray())
        {
            WorkspaceSerialCards.Children.Remove(workspaceTransferCards[id].View);
            workspaceTransferCards.Remove(id);
        }
        foreach (var run in managedBatches.Runs)
        {
            if (!workspaceBatchCards.TryGetValue(run.Plan.Id, out var card))
            {
                card = MakeWorkspaceTransferCard(run.Plan.Id, managed: true);
                workspaceBatchCards.Add(run.Plan.Id, card);
                WorkspaceManagedCards.Children.Insert(0, card.View);
            }
            PaintWorkspaceManaged(card, run);
        }
        foreach (var id in workspaceBatchCards.Keys.Where(id => BatchById(id) == null).ToArray())
        {
            WorkspaceManagedCards.Children.Remove(workspaceBatchCards[id].View);
            workspaceBatchCards.Remove(id);
        }
        WorkspaceQueueEmpty.Visibility = workspaceSerial.Count == 0 && managedBatches.Runs.Count == 0
            ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OpenResidentTransfers(object sender, RoutedEventArgs e) => ShowWorkspaceTransfers();

    private void ShowWorkspaceTransfers()
    {
        var anchor = WorkspaceTransfersButton.Visibility == Visibility.Visible ? WorkspaceTransfersButton : ResidentTransfer;
        if (anchor.Visibility != Visibility.Visible) return;
        WorkspaceTransferFlyout.ShowAt(anchor, new FlyoutShowOptions
        {
            Placement = anchor == ResidentTransfer ? FlyoutPlacementMode.BottomEdgeAlignedRight : FlyoutPlacementMode.TopEdgeAlignedRight
        });
    }

    private WorkspaceTransferCard MakeWorkspaceTransferCard(Guid id, bool managed)
    {
        string kind = managed ? "Managed" : "Serial";
        var title = new TextBlock { FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetAutomationId(title, $"Workspace{kind}Title_{id:D}");
        var detail = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true, FontSize = 12, Foreground = Hint() };
        AutomationProperties.SetAutomationId(detail, $"Workspace{kind}Detail_{id:D}");
        var locate = BatchButton(managed ? "批次详情" : "定位原窗格", $"Workspace{kind}Locate_{id:D}",
            id, managed ? LocateWorkspaceManaged : LocateWorkspaceSerial);
        var resume = BatchButton("继续", $"Workspace{kind}Continue_{id:D}", id, ContinueWorkspaceSerial);
        var cancel = BatchButton("取消", $"Workspace{kind}Cancel_{id:D}", id, CancelWorkspaceSerial);
        var verify = BatchButton("核对结果", $"Workspace{kind}Verify_{id:D}", id, VerifyWorkspaceSerial);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        foreach (var button in new[] { locate, resume, cancel, verify }) actions.Children.Add(button);
        var view = new StackPanel { Spacing = 6, Margin = new Thickness(0, 4, 0, 10) };
        AutomationProperties.SetAutomationId(view, $"Workspace{kind}_{id:D}");
        view.Children.Add(title);
        view.Children.Add(detail);
        view.Children.Add(actions);
        return new WorkspaceTransferCard(view, title, detail, locate, resume, cancel, verify);
    }

    private void PaintWorkspaceSerial(WorkspaceTransferCard card, TransferTask task)
    {
        var pane = WorkspaceTransferPane(task.Binding);
        bool attached = pane != null;
        bool current = pane?.Files.Task == task;
        bool working = current && pane!.Files.Working;
        string state = task.StateLabel;
        card.Title.Text = $"{task.Action} · {task.PaneLabel} · {state}";
        string destination = task.Upload ? $"{task.Binding.Host} · {task.RemoteRoot}" : $"本机 · {task.LocalRoot}";
        var rows = task.Items.Select(item => item switch
        {
            TransferFile file =>
                $"{file.Destination} · {file.StateLabel} · {WorkspaceTransferModel.Dispatch(file)}" +
                WorkspaceTransferModel.Bytes(file.Bytes, file.Total) +
                (file.ResumedFrom > 0 ? $" · 续传偏移 {file.ResumedFrom:N0} B" : "") +
                $"\n传输 ID {file.Id:D}" +
                (file.Sha256 != null ? $" · SHA-256 {file.Sha256}" : "") +
                (file.Reason != null ? $"\n{file.Reason}" : ""),
            TransferDirectory directory => $"{directory.DestinationPath(task.Upload)} · {directory.StateLabel}",
            _ => ""
        });
        card.Detail.Text = $"目标 {destination}\n原窗格 {task.Binding.PaneId} · PTY {task.Binding.TerminalId:D}\n" +
            $"批次 {task.Id:D} · 完成 {task.CompletedTopLevelCount}/{task.TopLevelCount} 项" +
            (attached ? "" : "\n原窗格或会话已关闭，无法定位或继续。") +
            (task.BatchFailure is { } error ? $"\n{error}" : "") +
            "\n" + string.Join("\n", rows);
        AutomationProperties.SetHelpText(card.Title,
            $"batch_id={task.Id:D}|pane={task.Binding.PaneId}|terminal_id={task.Binding.TerminalId:D}|state={task.State}");
        card.Locate.IsEnabled = attached;
        card.Continue.Visibility = current && !working && (task.IsDirectoryMerge ?
            HasDirectoryMergeRemaining(task) : task.CanContinue && !task.CanVerify)
            ? Visibility.Visible : Visibility.Collapsed;
        card.Cancel.Visibility = current && pane!.Files.Transfer != null ? Visibility.Visible : Visibility.Collapsed;
        card.Cancel.IsEnabled = pane?.Files.Transfer?.Stop.IsCancellationRequested == false;
        card.Verify.Visibility = task.CanVerify ? Visibility.Visible : Visibility.Collapsed;
        card.Verify.IsEnabled = !working && !detachedTransferReads.Contains(task.Id) &&
            (current || OriginalTransferDaemon(task) != null);
    }

    private void PaintWorkspaceManaged(WorkspaceTransferCard card, ManagedFileBatchRun run)
    {
        var plan = run.Plan;
        var host = run.Host as WindowManagedBatchHost;
        string origin = host?.ShellOrigin is { } peer ? $"\n原本机窗格 {peer.OwnerView} · {peer.EnvironmentId} · 独立 SSH {peer.Route.Host.Name}" : host?.Origin is { } binding
            ? $"\n原窗格 {binding.PaneId} · PTY {binding.TerminalId:D}" +
                (WorkspaceTransferPane(binding) == null ? " · 原窗格或会话已关闭" : "")
            : "";
        var inProgress = run.Rows.Where(row => row.State is ManagedFileState.Submitting or ManagedFileState.Running);
        var progress = inProgress.Select(row => $"{row.Unit.RelativePath} · {WorkspaceTransferModel.Dispatch(row)}" +
            WorkspaceTransferModel.Bytes(row.Transfer?.Bytes, row.Transfer?.Total));
        card.Title.Text = $"{plan.Title} · {ManagedRunState(run)}";
        card.Detail.Text = $"源 {plan.Source.Title} · {plan.SourceDirectory}\n" +
            $"目标 {plan.Destination.Title} · {plan.DestinationDirectory}{origin}\n" +
            $"批次 {plan.Id:D} · 完成 {run.Completed}/{plan.ItemCount}" +
            string.Concat(progress.Select(line => "\n" + line));
        card.Continue.Visibility = card.Cancel.Visibility = card.Verify.Visibility = Visibility.Collapsed;
        card.Locate.IsEnabled = true;
    }

    private void LocateWorkspaceSerial(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: Guid id } || !workspaceSerial.TryGetValue(id, out var task) ||
            WorkspaceTransferPane(task.Binding) is not { } pane) return;
        WorkspaceTransferFlyout.Hide();
        SelectTerminalTab(pane);
    }

    private void LocateWorkspaceManaged(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: Guid id } || BatchById(id) == null) return;
        OpenWorkspaceDaemonJobs(sender, e);
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            var card = managedBatchCards.FirstOrDefault(candidate => candidate.RunId == id);
            if (closed || card == null || JobsSection != "transfers") return;
            ManagedBatchScroll.UpdateLayout();
            var point = card.Root.TransformToVisual(ManagedBatchList)
                .TransformPoint(new Windows.Foundation.Point(0, 0));
            ManagedBatchScroll.ChangeView(null, Math.Min(point.Y, ManagedBatchScroll.ScrollableHeight),
                null, disableAnimation: true);
            if (!card.PauseAll.Focus(FocusState.Programmatic) && !card.ContinueAll.Focus(FocusState.Programmatic) &&
                !card.Reconcile.Focus(FocusState.Programmatic)) card.Remove.Focus(FocusState.Programmatic);
        });
    }

    private TerminalPane? WorkspaceSerialOwner(object sender)
    {
        if (sender is not Button { Tag: Guid id } || !workspaceSerial.TryGetValue(id, out var task)) return null;
        var pane = WorkspaceTransferPane(task.Binding);
        return pane?.Files.Task == task ? pane : null;
    }

    private async void ContinueWorkspaceSerial(object sender, RoutedEventArgs e)
    {
        if (WorkspaceSerialOwner(sender) is { } pane && pane.Files.Task is { } task && (task.IsDirectoryMerge || !task.CanVerify))
            await ResumeFileTransfer(pane);
    }

    private void CancelWorkspaceSerial(object sender, RoutedEventArgs e)
    {
        if (WorkspaceSerialOwner(sender) is { } pane) CancelFileTransfer(pane);
    }

    private DaemonClient? OriginalTransferDaemon(TransferTask task) => client is { } source &&
        WorkspaceTransferModel.OnDaemon(task.Binding, source.Endpoint.ToString(), source.Pid) &&
        (task.Binding.Peer == null || task.Binding.Peer.Instance == source.DiscoveryInstanceId) ? source : null;

    private async void VerifyWorkspaceSerial(object sender, RoutedEventArgs e)
    {
        if (WorkspaceSerialOwner(sender) is { } pane)
        {
            await VerifyFileTransfer(pane);
            return;
        }
        if (sender is not Button { Tag: Guid id } || !workspaceSerial.TryGetValue(id, out var task) ||
            !task.CanVerify || OriginalTransferDaemon(task) is not { } source || !detachedTransferReads.Add(id)) return;
        PaintWorkspaceTransfers();
        try
        {
            if (task.IsDirectoryMerge)
                await ReconcileDirectoryMerge(task, new TerminalFileApi(source, task.Binding.TerminalId), CancellationToken.None);
            else await ReconcileUnknown(task, source, null);
        }
        finally
        {
            detachedTransferReads.Remove(id);
            PaintWorkspaceTransfers();
        }
    }
}
