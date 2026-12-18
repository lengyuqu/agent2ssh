using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private enum WriteStage { Sending, Acknowledged, AwaitingConfirmation }

    // The window owns this state. Background readers return through the UI
    // dispatcher and every result is scoped to the currently discovered client.
    private sealed class ReviewConnection(DaemonClient client) : IDisposable
    {
        private readonly CancellationTokenSource cancel = new();
        internal CancellationToken Token => cancel.Token;
        internal DaemonClient Client { get; } = client;
        internal ReviewSnapshot? Snapshot;
        internal string? SnapshotError;
        internal bool Live, Gap, Reading;
        internal long Requested;
        internal DateTimeOffset NextRead;
        internal readonly Dictionary<Guid, WriteStage> Decisions = new();
        internal readonly HashSet<Guid> UncertainDecisions = new();
        internal WriteStage? GateWrite;
        internal string? GateMessage;
        internal readonly Queue<Guid> EventOrder = new();
        internal readonly HashSet<Guid> EventIds = new();
        internal readonly LinkedList<string> Events = new();
        internal int AuditRequest;

        public void Dispose() { cancel.Cancel(); cancel.Dispose(); }
    }

    private sealed record ApprovalCard(Approval Approval, Border View, TextBlock Status, Button Approve, Button Reject);
    private readonly Dictionary<Guid, ApprovalCard> cards = new();
    private readonly DispatcherTimer reviewClock = new() { Interval = TimeSpan.FromSeconds(1) };
    private readonly Brush cardBackground = new SolidColorBrush(Windows.UI.Color.FromArgb(255, 29, 35, 48));
    private ReviewConnection? review;

    // The activity page now holds only the activity and audit panes; approvals live in
    // their own sidebar. Named indices keep call sites from drifting with the Pivot.
    private const int ActivityPaneIndex = 0;
    private const int AuditPaneIndex = 1;

    /// <summary>Opens the review sidebar over the current page without moving the terminal.</summary>
    private void ShowApprovals(object sender, RoutedEventArgs e)
    {
        ModePreferences[LayoutRegion.Review] = RegionState.On;
        ApplyLayout();
        SaveLayout();
        SyncLayoutSwitches();
        OpenReview();
    }

    private void CloseReview(object sender, RoutedEventArgs e)
    {
        ModePreferences[LayoutRegion.Review] = RegionState.Off;
        ApplyLayout();
        SaveLayout();
        SyncLayoutSwitches();
        if (!remotePage && AcceptInput) FocusTerminal();
        else ApprovalsTab.Focus(FocusState.Programmatic);
    }

    private void OpenReview()
    {
        if (review != null) RenderReview();
        else if (finding == null) _ = DiscoverHosts();
    }

    private void StartReview(DaemonClient source)
    {
        var connection = review = new ReviewConnection(source);
        reviewClock.Start();
        _ = ReadReview(connection);
        _ = WatchEvents(connection);
        if (ActivityPage.Visibility == Visibility.Visible && ReviewTabs.SelectedIndex == AuditPaneIndex)
            _ = ReadAudit(connection);
    }

    private void StopReview()
    {
        reviewClock.Stop();
        review?.Dispose();
        review = null;
        ResetManagement();
        if (closed) return;
        cards.Clear();
        PendingCards.Children.Clear();
        DecidedCards.Children.Clear();
        AuditRows.Children.Clear();
        AuditStatus.Text = "";
        DaemonActivity.Text = "暂无事件";
        GateReason.Text = "";
        RenderReview();
    }

    private bool IsCurrentReview(ReviewConnection connection) => !closed && review == connection;

    private static bool IdentityFailure(Exception ex) => ex is DaemonInstanceChangedException or
        HttpRequestException { StatusCode: HttpStatusCode.Unauthorized };

    private void RediscoverReview(ReviewConnection connection)
    {
        if (!IsCurrentReview(connection)) return;
        StopReview();
        EndTerminalConnections();
        client?.Dispose();
        client = null;
        inventory = null;
        RebuildList();
        ReviewConnectionStatus.Text = "原 daemon 实例或认证已失效，正在重新发现…";
        _ = DiscoverHosts(allowStart: false);
    }

    private async Task WatchEvents(ReviewConnection connection)
    {
        var ct = connection.Token;
        int seconds = 1;
        try
        {
            while (IsCurrentReview(connection))
            {
                try
                {
                    await connection.Client.FollowEvents(evt =>
                        DispatcherQueue.TryEnqueue(() => ReceiveEvent(connection, evt)), ct);
                }
                catch (Exception) when (ct.IsCancellationRequested) { return; }
                catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); return; }
                catch (Exception)
                {
                    if (!IsCurrentReview(connection)) return;
                    if (connection.Live) seconds = 1;
                    connection.Live = false;
                    if (!connection.Gap)
                    {
                        connection.Gap = true;
                        AddActivity(connection, $"{DateTime.Now:HH:mm:ss}    事件流中断，空档期间的事件可能缺失");
                        _ = ReadReview(connection);
                    }
                    RenderReview();
                }
                await Task.Delay(TimeSpan.FromSeconds(seconds), ct);
                seconds = Math.Min(seconds * 2, 15);
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
    }

    private void ReceiveEvent(ReviewConnection connection, DaemonEvent evt)
    {
        if (!IsCurrentReview(connection) || !connection.EventIds.Add(evt.Id)) return;
        connection.EventOrder.Enqueue(evt.Id);
        if (connection.EventOrder.Count > 512) connection.EventIds.Remove(connection.EventOrder.Dequeue());

        if (evt.EventType == "stream_connected")
        {
            if (connection.Gap) AddActivity(connection, $"{DateTime.Now:HH:mm:ss}    事件流已恢复，正在补查状态");
            connection.Live = true;
            connection.Gap = false;
            _ = ReadReview(connection);
            return;
        }

        // A snapshot in progress may have captured the state before this event.
        if (evt.EventType is "approval_requested" or "approval_responded" or "gate_changed")
            _ = ReadReview(connection);
        string label = evt.EventType switch
        {
            "approval_requested" => "请求审批",
            "approval_responded" => "审批决定",
            "gate_changed" => "执行状态变更",
            "gate_rejected" => "请求因暂停被拦截",
            "limit_rejected" => "请求受限",
            "exec_started" => "开始执行",
            "exec_completed" => "执行结束",
            "host_connected" => "主机已连接",
            "host_disconnected" => "主机已断开",
            "session_opened" => "会话已打开",
            "session_closed" => "会话已关闭",
            "audit_rotated" => "审计轮转",
            "config_changed" => "配置已更新",
            "anomaly_detected" => "检测到异常",
            _ => evt.EventType
        };
        AddActivity(connection, Join(evt.Timestamp.ToLocalTime().ToString("HH:mm:ss"), label, evt.Detail("host"),
            evt.Detail("source"), evt.Detail("id"), evt.Detail("status") is { } status ? DecisionLabel(status.ToLowerInvariant()) : null));
    }

    private void AddActivity(ReviewConnection connection, string line)
    {
        connection.Events.AddFirst(line);
        if (connection.Events.Count > 200) connection.Events.RemoveLast();
        if (ActivityPage.Visibility == Visibility.Visible && ReviewTabs.SelectedIndex == ActivityPaneIndex)
            RenderEvents(connection);
    }

    private void RenderEvents(ReviewConnection connection) => DaemonActivity.Text = connection.Events.Count == 0
        ? "暂无事件" : string.Join("\n", connection.Events);

    private void TickReview()
    {
        if (review is not { } connection) return;
        if (!connection.Reading && DateTimeOffset.UtcNow >= connection.NextRead) _ = ReadReview(connection);
        UpdateCardActions(connection);
        TickManagement(connection);
    }

    private async Task ReadReview(ReviewConnection connection)
    {
        connection.Requested++;
        if (connection.Reading) return;
        connection.Reading = true;
        var ct = connection.Token;
        try
        {
            while (IsCurrentReview(connection))
            {
                long request = connection.Requested;
                try
                {
                    var snapshot = await connection.Client.Review(ct);
                    if (!IsCurrentReview(connection)) return;
                    if (request != connection.Requested) continue;
                    bool changed = connection.Snapshot == null || !connection.Snapshot.Approvals.SequenceEqual(snapshot.Approvals);
                    connection.Snapshot = snapshot;
                    connection.SnapshotError = null;
                    ReconcileWrites(connection, snapshot);
                    if (changed) RenderCards(snapshot.Approvals);
                    UpdateService();
                }
                catch (Exception) when (ct.IsCancellationRequested) { return; }
                catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); return; }
                catch (Exception ex)
                {
                    if (!IsCurrentReview(connection)) return;
                    connection.SnapshotError = ex.Message;
                }
                RenderReview();
                // An event or completed write arrived after this read started.
                if (request == connection.Requested) return;
            }
        }
        finally
        {
            connection.NextRead = DateTimeOffset.UtcNow.AddSeconds(5);
            connection.Reading = false;
        }
    }

    private static void ReconcileWrites(ReviewConnection connection, ReviewSnapshot snapshot)
    {
        var pendingIds = snapshot.Approvals.Where(item => item.Status == "pending").Select(item => item.Id).ToHashSet();
        foreach (var (id, stage) in connection.Decisions.ToArray())
        {
            if (stage == WriteStage.Sending || (stage == WriteStage.Acknowledged && pendingIds.Contains(id))) continue;
            if (stage == WriteStage.AwaitingConfirmation && pendingIds.Contains(id)) connection.UncertainDecisions.Add(id);
            connection.Decisions.Remove(id);
        }
        connection.UncertainDecisions.IntersectWith(pendingIds);
        if (connection.GateWrite is { } gate && gate != WriteStage.Sending)
        {
            connection.GateMessage = gate == WriteStage.AwaitingConfirmation
                ? "上次回复未确认，已重新读取执行状态。" : null;
            connection.GateWrite = null;
        }
    }

    private void RenderReview()
    {
        var connection = review;
        var gate = connection?.Snapshot?.Gate;
        bool ready = connection?.Snapshot != null && connection.SnapshotError == null;
        ReviewRefresh.IsEnabled = connection != null;
        // The activity page keeps the live console status the existing window tests read.
        string status = connection == null ? "尚未连接本地 daemon" : Join(
            $"daemon {connection.Client.Pid}", connection.Live ? "事件流在线" : connection.Gap ? "事件流中断，正在重连" : "等待事件流",
            connection.SnapshotError is { } error ? $"状态读取失败：{error}" : gate == null ? "正在读取状态" : null);
        ReviewConnectionStatus.Text = status;
        ActivityConnectionStatus.Text = status;
        GateAction.IsEnabled = ready && connection?.GateWrite == null;
        GateAction.Content = gate?.Paused == true ? "恢复执行" : "暂停执行";
        GateLabel.Text = gate == null ? "执行状态未知" : Join(gate.Paused ? "执行已暂停" : "允许执行", gate.Reason, gate.UpdatedBy);
        GateNotice.Text = connection?.GateWrite switch
        {
            WriteStage.Sending => "正在提交…",
            WriteStage.Acknowledged => "正在核对执行状态…",
            WriteStage.AwaitingConfirmation => "结果待确认，正在回查…",
            _ => connection?.GateMessage ?? ""
        };
        UpdateCardActions(connection);
    }

    private void UpdateCardActions(ReviewConnection? connection)
    {
        var now = DateTimeOffset.UtcNow;
        int pending = 0;
        foreach (var card in cards.Values)
        {
            var approval = card.Approval;
            if (approval.Status != "pending") continue;
            bool expired = approval.ExpiresAt <= now;
            WriteStage? stage = connection != null && connection.Decisions.TryGetValue(approval.Id, out var write) ? write : null;
            if (!expired) pending++;
            card.Approve.IsEnabled = card.Reject.IsEnabled = !expired && stage == null && connection?.SnapshotError == null;
            card.Status.Text = stage switch
            {
                WriteStage.Sending => "正在提交…",
                WriteStage.Acknowledged => "决定已提交，正在回查…",
                WriteStage.AwaitingConfirmation => "结果待确认，正在回查…",
                _ when expired => "有效期已过，等待 daemon 确认",
                _ when connection?.UncertainDecisions.Contains(approval.Id) == true => "上次回复未确认，daemon 仍报告待审批",
                _ => $"待审批 · {approval.ExpiresAt.ToLocalTime():HH:mm:ss} 到期"
            };
        }
        // The rail shows a bare count; the established "审批 (N)" text stays available so the
        // existing approval-count assertions keep their meaning.
        string tab = pending == 0 ? "审批" : $"审批 ({pending})";
        if (!Equals(ApprovalsTabLabel.Text, tab)) ApprovalsTabLabel.Text = tab;
        if (!Equals(ApprovalsNavLabel.Text, pending == 0 ? "审批" : $"审批 {pending}"))
            ApprovalsNavLabel.Text = pending == 0 ? "审批" : $"审批 {pending}";
        // The rail's accessible name keeps the count in the established form so the existing
        // approval-count assertions still read a number they understand.
        AutomationProperties.SetName(ApprovalsTab, tab);
        ToolTipService.SetToolTip(ApprovalsTab, pending == 0 ? "审批侧栏" : $"审批侧栏 · {pending} 项待处理");
        if (ResidentPending != null)
        {
            ResidentPending.Text = pending == 0 ? "" : $"待审批 {pending}";
            ResidentPending.Visibility = pending == 0 ? Visibility.Collapsed : Visibility.Visible;
        }
        ApprovalHeading.Text = connection?.Snapshot == null ? "待审批" : pending == 0 ? "暂无待审批" : $"待审批 · {pending}";
        ApprovalHistoryHeading.Visibility = DecidedCards.Children.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private void RenderCards(Approval[] approvals)
    {
        var distinct = approvals.DistinctBy(item => item.Id).ToArray();
        var pending = distinct.Where(item => item.Status == "pending").OrderBy(item => item.ExpiresAt);
        var decided = distinct.Where(item => item.Status != "pending").OrderByDescending(item => item.RequestedAt).Take(20);
        var visible = pending.Concat(decided).ToArray();
        foreach (var id in cards.Keys.Except(visible.Select(item => item.Id)).ToArray()) RemoveCard(id);
        PlaceCards(PendingCards, pending);
        PlaceCards(DecidedCards, decided);
    }

    private void RemoveCard(Guid id)
    {
        if (!cards.Remove(id, out var card)) return;
        if (card.View.Parent is Panel panel) panel.Children.Remove(card.View);
    }

    private void PlaceCards(StackPanel panel, IEnumerable<Approval> approvals)
    {
        int index = 0;
        foreach (var item in approvals)
        {
            if (!cards.TryGetValue(item.Id, out var card) || card.Approval != item)
            {
                RemoveCard(item.Id);
                cards[item.Id] = card = MakeCard(item);
            }
            int old = panel.Children.IndexOf(card.View);
            if (old != index)
            {
                if (old >= 0) panel.Children.RemoveAt(old);
                panel.Children.Insert(index, card.View);
            }
            index++;
        }
    }

    private ApprovalCard MakeCard(Approval item)
    {
        var content = new StackPanel { Spacing = 6 };
        var card = Tile(content);
        AutomationProperties.SetAutomationId(card, $"Approval-{item.Id:D}");
        content.Children.Add(Label(Join(item.Host, item.Context?.HostAddress, item.Context?.Source,
            RiskLabel(item.RiskLevel), item.Context?.RiskDetails?.MatchedPolicy), strong: true));
        var command = Label(item.Command, command: true);
        AutomationProperties.SetAutomationId(command, $"Command-{item.Id:D}");
        content.Children.Add(command);
        string details = Join(item.Context?.Reason, item.Context?.ChangeId,
            item.Context?.RiskDetails?.RiskUnclassified == true ? "命令语言未经风险分类" : null);
        if (details.Length > 0) content.Children.Add(Label(details));
        var status = Label(DecisionLabel(item.Status));
        AutomationProperties.SetAutomationId(status, $"Decision-{item.Id:D}");
        content.Children.Add(status);
        var approve = new Button { Content = "批准", Style = (Style)Application.Current.Resources["AccentButtonStyle"] };
        var reject = new Button { Content = "拒绝" };
        if (item.Status == "pending")
        {
            AutomationProperties.SetAutomationId(approve, $"Approve-{item.Id:D}");
            AutomationProperties.SetAutomationId(reject, $"Reject-{item.Id:D}");
            approve.Click += async (_, _) => await Decide(item, true);
            reject.Click += async (_, _) => await Decide(item, false);
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            actions.Children.Add(approve);
            actions.Children.Add(reject);
            content.Children.Add(actions);
        }
        return new(item, card, status, approve, reject);
    }

    private async Task Decide(Approval item, bool approve)
    {
        if (review is not { SnapshotError: null, Snapshot: { } snapshot } connection || item.ExpiresAt <= DateTimeOffset.UtcNow ||
            !snapshot.Approvals.Any(current => current.Id == item.Id && current.Status == "pending") ||
            !connection.Decisions.TryAdd(item.Id, WriteStage.Sending)) return;
        connection.UncertainDecisions.Remove(item.Id);
        RenderReview();
        var ct = connection.Token;
        connection.Decisions[item.Id] = await Submit(connection, () => connection.Client.Decide(item.Id, approve, ct), ct);
        if (IsCurrentReview(connection))
        {
            RenderReview();
            await ReadReview(connection);
        }
    }

    private async void ChangeGate(object sender, RoutedEventArgs e)
    {
        if (review is not { SnapshotError: null, Snapshot.Gate: { } gate, GateWrite: null } connection) return;
        var reason = GateReason.Text.Trim();
        connection.GateWrite = WriteStage.Sending;
        RenderReview();
        var ct = connection.Token;
        connection.GateWrite = await Submit(connection,
            () => connection.Client.SetGate(!gate.Paused, reason.Length == 0 ? null : reason, ct), ct);
        if (IsCurrentReview(connection))
        {
            if (connection.GateWrite == WriteStage.Acknowledged && GateReason.Text.Trim() == reason) GateReason.Text = "";
            RenderReview();
            await ReadReview(connection);
        }
    }

    private async Task<WriteStage> Submit(ReviewConnection connection, Func<Task> write, CancellationToken ct)
    {
        try { await write(); return WriteStage.Acknowledged; }
        catch (Exception) when (ct.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception) { } // The service may already have applied the request. Only read back.
        return WriteStage.AwaitingConfirmation;
    }

    private void RefreshConsole(object sender, RoutedEventArgs e)
    {
        if (review is not { } connection) return;
        _ = ReadReview(connection);
        if (ReviewTabs.SelectedIndex == AuditPaneIndex) _ = ReadAudit(connection);
        // Tunnels are read from their own route, so the shared refresh has to ask for them too.
        if (ReviewTabs.SelectedIndex == TunnelPaneIndex && client is { } source) _ = LoadTunnels(source);
    }

    private void ReviewTabChanged(object sender, SelectionChangedEventArgs e)
    {
        if (review is not { } connection || !ReferenceEquals(e.OriginalSource, ReviewTabs)) return;
        if (ReviewTabs.SelectedIndex == ActivityPaneIndex) RenderEvents(connection);
        if (ReviewTabs.SelectedIndex == AuditPaneIndex) _ = ReadAudit(connection);
        if (ReviewTabs.SelectedIndex == TunnelPaneIndex && client is { } source) _ = LoadTunnels(source);
    }

    private async void RefreshAudit(object sender, RoutedEventArgs e)
    {
        if (review is { } connection) await ReadAudit(connection);
    }

    private async Task ReadAudit(ReviewConnection connection)
    {
        int request = ++connection.AuditRequest;
        var host = AuditHost.Text.Trim();
        var ct = connection.Token;
        AuditRows.Children.Clear();
        AuditStatus.Text = "正在读取审计…";
        try
        {
            var entries = await connection.Client.Audit(host, ct);
            if (!IsCurrentReview(connection) || connection.AuditRequest != request) return;
            AuditStatus.Text = Join(host.Length == 0 ? "全部主机" : host, $"{entries.Length} 条", $"更新于 {DateTime.Now:HH:mm:ss}");
            foreach (var entry in entries) AuditRows.Children.Add(MakeAuditRow(entry));
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception ex)
        {
            if (IsCurrentReview(connection) && connection.AuditRequest == request) AuditStatus.Text = $"无法读取审计 · {ex.Message}";
        }
    }

    private Border MakeAuditRow(AuditEntry entry)
    {
        var content = new StackPanel { Spacing = 5 };
        content.Children.Add(Label(Join(entry.Ts.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss"), entry.Host, entry.Source,
            RiskLabel(entry.RiskLevel), entry.RiskUnclassified ? "命令语言未经风险分类" : null), strong: true));
        content.Children.Add(Label(entry.Command, command: true));
        content.Children.Add(Label(Join($"授权 · {DecisionLabel(entry.Decision)}", entry.DecidedBy, $"结果 · {ExecutionLabel(entry)}")));
        if (entry.OriginalCommand is { } original) content.Children.Add(Label($"原始命令 · {original}", command: true));
        string details = Join(entry.Reason, entry.ChangeId);
        if (details.Length > 0) content.Children.Add(Label(details));
        return Tile(content);
    }

    private Border Tile(UIElement content) => new()
    {
        Child = content, Background = cardBackground, Padding = new Thickness(14), CornerRadius = new CornerRadius(8)
    };

    private static TextBlock Label(string text, bool strong = false, bool command = false) => new()
    {
        Text = text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true,
        FontWeight = strong ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
        FontFamily = command ? new FontFamily("Cascadia Mono") : FontFamily.XamlAutoFontFamily
    };

    private static string Join(params string?[] parts) => string.Join("   ·   ", parts.Where(part => !string.IsNullOrWhiteSpace(part)));

    private static string DecisionLabel(string? decision) => decision switch
    {
        "pending" => "待审批", "approved" => "已批准", "approved_rewritten" => "已改写并批准", "rejected" => "已拒绝",
        "timed_out" => "已过期", "revoked" => "已撤销", "auto_allowed" => "规则放行", "blocked" => "已拦截", _ => decision ?? "无记录"
    };

    private static string RiskLabel(string risk) => risk switch
    {
        "low" => "低风险", "medium" => "中风险", "high" => "高风险", "blocked" => "禁止", _ => risk
    };

    private static string ExecutionLabel(AuditEntry entry)
    {
        if (entry.Prevented) return "未执行";
        if (entry.TerminalInput)
        {
            if (entry.Outcome is "blocked" or "error") return "未送入终端";
            return entry.Outcome == "submitted" || entry.ExitCode == 0 ? "已送入终端" : "终端写入状态未知";
        }
        if (entry.Outcome == "blocked") return "已拦截";
        if (entry.ExitCode is not { } code) return OutcomeLabel(entry.Outcome);
        return Join(OutcomeLabel(entry.Outcome ?? (code == 0 ? "success" : "error")), $"退出码 {code}");
    }

    private static string OutcomeLabel(string? outcome) => outcome switch
    {
        "success" => "成功", "error" => "失败", "timeout" => "超时", "blocked" => "已拦截", _ => outcome ?? "未知"
    };
}
