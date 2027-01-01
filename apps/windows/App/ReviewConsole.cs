using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private enum WriteStage { Sending, Acknowledged, AwaitingConfirmation, Rejected }

    // The window owns this state. Background readers return through the UI
    // dispatcher and every result is scoped to the currently discovered client.
    private sealed class ReviewConnection(DaemonClient client) : IDisposable
    {
        private readonly CancellationTokenSource cancel = new();
        internal CancellationToken Token => cancel.Token;
        internal DaemonClient Client { get; } = client;
        internal ReviewSnapshot? Snapshot;
        internal bool GateReadFailed;
        internal string? SnapshotError;
        internal bool Unreachable;
        internal DateTimeOffset? LastReadAt;
        internal bool Live, Gap, Reading;
        internal long Requested;
        internal DateTimeOffset NextRead;
        internal readonly Dictionary<Guid, WriteStage> Decisions = new();
        internal readonly HashSet<Guid> UncertainDecisions = new();
        internal string? GateMessage;
        internal readonly Queue<Guid> EventOrder = new();
        internal readonly HashSet<Guid> EventIds = new();
        internal readonly LinkedList<ActivityLine> Events = new();
        internal readonly HashSet<Guid> PresentedPrompts = [];
        internal readonly ApprovalArrivals Arrivals = new();
        internal readonly string NotificationInstance = NotificationInstanceKey(client);
        internal int AuditRequest;
        internal CancellationTokenSource? AuditRead;
        internal CancellationTokenSource? AuditExport;
        internal IDesktopHostPrivilegeAdapter? HostPrivilegeAdapter;
        internal DesktopPrivilegeSession? PrivilegeSession;
        internal DesktopPrivilegeSnapshot? PrivilegeSnapshot;
        internal readonly HashSet<Guid> PrivilegeApprovalIds = [];
        internal readonly HashSet<(string Task, bool Authentication)> NotifiedPrivilegeTasks = [];
        internal bool ReadingPrivilege, PrivilegeReadable;
        internal DateTimeOffset NextPrivilegeRead;
        internal string? PrivilegeFeedbackTask;
        internal AuditQuery? AppliedAuditQuery;
        internal AuditEntry[]? AuditEntries;

        public void Dispose() { cancel.Cancel(); cancel.Dispose(); }
    }

    private sealed record ActivityLine(string Text, DaemonEvent? Event);
    private sealed record ApprovalCard(Approval Approval, Border View, TextBlock Status, Button Approve, Button Reject,
        Button Rewrite, Button Prefill, Button Copy, Button CopyPrefill);
    private readonly Dictionary<Guid, ApprovalCard> cards = new();
    private readonly DispatcherTimer reviewClock = new() { Interval = TimeSpan.FromSeconds(1) };
    private readonly Brush cardBackground = UiTheme.Canvas2Brush;
    private readonly Brush cardBorder = UiTheme.EdgeBrush;
    private ReviewConnection? review;
    private readonly GateControlModel gateModel = new();
    private ContentDialog? gateDialog;
    private bool rejectingVisibleApprovals;
    private Guid? locatedApprovalId;
    private readonly Brush locatedBorder = UiTheme.ActionBrush;

    // The activity page now holds only the activity and audit panes; approvals live in
    // their own sidebar. Named indices keep call sites from drifting with the Pivot.
    private const int ActivityPaneIndex = 0;
    private const int AuditPaneIndex = 1;

    /// <summary>Opens the review sidebar over the current page without moving the terminal.</summary>
    private void ShowApprovals(object sender, RoutedEventArgs e)
    {
        SetWorkspaceSidebar(LayoutRegion.Review, true);
        if (ReviewOverlays) ReviewCloseButton.Focus(FocusState.Programmatic);
        OpenReview();
    }

    internal void CloseReview(object sender, RoutedEventArgs e)
    {
        SetWorkspaceSidebar(LayoutRegion.Review, false);
        RestoreSidebarFocus(LayoutRegion.Review);
    }

    private void OpenReview()
    {
        if (review != null) RenderReview();
        else if (finding == null) _ = DiscoverHosts();
    }

    private void StartReview(DaemonClient source)
    {
        var connection = review = new ReviewConnection(source);
        connection.HostPrivilegeAdapter = source.CreateHostPrivilegeAdapter();
        if (source.Endpoint.IsLoopback && source.DiscoveryInstanceId != null &&
            desktopPrivilegeAdapter?.Invoke(source) is { } adapter)
        {
            connection.HostPrivilegeAdapter = adapter;
            connection.PrivilegeSession = new(adapter, ct => source.VerifyDesktopPrivilege(adapter, DesktopPrivilege.Prompts, ct),
                attempts: privilegeAttempts);
        }
        BindAutoBackupClient(source);
        reviewClock.Start();
        _ = ReadReview(connection);
        _ = ReadDesktopPrivilege(connection);
        _ = WatchEvents(connection);
        if (ActivityPage.Visibility == Visibility.Visible && ReviewTabs.SelectedIndex == AuditPaneIndex)
            _ = ReadAudit(connection);
    }

    private void StopReview()
    {
        reviewClock.Stop();
        // Invalidate any open or in-flight Gate prompt before disposing the old connection,
        // so a late reply from the previous daemon instance cannot write into the new UI.
        gateModel.ResetForInstanceChange();
        if (gateDialog is { } openGateDialog)
        {
            gateDialog = null;
            openGateDialog.Hide();
        }
        configRefreshTimer?.Stop();
        review?.Dispose();
        review = null;
        ResetDesktopPrivilege();
        activityScroll = null;
        activityNavigation++;
        ResetOverview();
        ResetAttention();
        locatedApprovalId = pendingApprovalLocation = null;
        keyboardApprovalId = null;
        // The tool windows hold the old daemon client and previews bound to it.
        PlaybooksWindow.InvalidateForDaemonChange();
        ExecutionWindow.CloseIfOpen();
        SharedFileBatchWindow.CloseIfOpen();
        SnippetRunWindow.InvalidateForDaemonChange();
        ResetManagement();
        ResetSharedJobs();
        ResetSharedSessions();
        if (closed) return;
        cards.Clear();
        PendingCards.Children.Clear();
        DecidedCards.Children.Clear();
        ClearAuditResult();
        AuditStatus.Text = "";
        AuditExportStatus.Text = "";
        ApprovalLocateStatus.Text = "";
        ActivityLocateStatus.Text = "";
        ActivitySelected.Children.Clear();
        DaemonActivity.Text = "暂无事件";
        GateReason.Text = "";
        RenderReview();
        // WA04 C5: keep ticking while the app is open so a failed rediscovery retries with backoff
        // instead of leaving the window permanently disconnected (never auto-starts a daemon).
        if (!closed && everConnectedDaemon)
        {
            if (nextRediscoverAt == default) nextRediscoverAt = DateTimeOffset.UtcNow.AddSeconds(2);
            reviewClock.Start();
        }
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
        // A posture belongs to the daemon that reported it; a new instance starts fresh. The same
        // holds for the agent integration lists, which describe the old daemon's config.
        ResetApprovalMode();
        ResetAgentIntegration();
        // The same reasoning applies to every per-daemon list: sessions, snippets and tunnels
        // all describe the daemon that reported them.
        ResetSessions();
        ResetSnippets();
        ResetTunnels();
        ResetRecordings();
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

        if (evt.EventType == "webdav_local_changed")
        {
            if (connection.Client == autoBackupSource)
                autoSchedule.NoteLocalChange(evt, autoBackupPreference);
            return;
        }

        if (evt.EventType == "stream_connected")
        {
            if (connection.Gap) AddActivity(connection, $"{DateTime.Now:HH:mm:ss}    事件流已恢复，正在补查状态");
            connection.Live = true;
            connection.Gap = false;
            _ = ReadReview(connection);
            return;
        }

        // The daemon reports a lagged subscriber as an event rather than by dropping the stream,
        // so a burst is visible as a numbered gap instead of silence. Treat it as a gap: say how
        // many events were missed and re-read the snapshot, because approvals may have moved on.
        if (evt.EventType == "event_bus_lagged")
        {
            long skipped = evt.Detail("skipped") is { } text && long.TryParse(text, out var count) ? count
                : evt.Data.ValueKind == JsonValueKind.Object && evt.Data.TryGetProperty("skipped", out var raw) &&
                  raw.ValueKind == JsonValueKind.Number && raw.TryGetInt64(out var number) ? number
                : 0;
            connection.Gap = true;
            AddActivity(connection, $"{DateTime.Now:HH:mm:ss}    事件流滞后，跳过 {(skipped > 0 ? skipped : 0)} 条事件，正在补查状态");
            _ = ReadReview(connection);
            return;
        }

        // A snapshot in progress may have captured the state before this event.
        if (evt.EventType is "approval_requested" or "approval_responded" or "gate_changed")
            _ = ReadReview(connection);
        // WA04 C6: config mutations made by another client still refresh all runtime views here.
        if (evt.EventType == "config_changed")
            ScheduleRuntimeRefreshAfterConfigChange(connection);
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
            evt.Detail("source"), evt.ApprovalId?.ToString("D"), evt.Detail("status") is { } status ?
                DecisionLabel(status.ToLowerInvariant()) : null), evt);
        if (evt.EventType is "approval_responded" or "approval_requested" && locatedApprovalId == evt.ApprovalId)
            RefreshLocatedActivity(connection);
    }

    private void AddActivity(ReviewConnection connection, string line, DaemonEvent? evt = null)
    {
        connection.Events.AddFirst(new ActivityLine(line, evt));
        if (connection.Events.Count > 200) connection.Events.RemoveLast();
        if (ActivityPage.Visibility == Visibility.Visible && ReviewTabs.SelectedIndex == ActivityPaneIndex)
            RenderEvents(connection);
    }

    /// <summary>
    /// Renders the event list through the PW09 filters. The filters are display-only: the rail's
    /// attention count and the event buffer are never reduced by them.
    /// </summary>
    private void RenderEvents(ReviewConnection connection)
    {
        var all = connection.Events.ToArray();
        var shown = all.Where(MatchesActivityFilter).ToArray();
        DaemonActivity.Text = all.Length == 0 ? "暂无事件"
            : shown.Length == 0 ? "没有匹配的事件"
            : string.Join("\n", shown.Select(line => line.Event is { } evt ? $"{line.Text}   ·   事件 {evt.Id:D}" : line.Text));
        if (ActivityFilterSummary == null) return;
        bool filtered = ActivityFilter.Text.Trim().Length > 0 ||
            ActivitySourceFilter.SelectedItem != null || ActivityTypeFilter.SelectedItem != null ||
            ActivityAttentionOnly.IsChecked == true;
        ActivityFilterSummary.Text = !filtered ? "" : $"显示 {shown.Length} / {all.Length} 条事件";
        AutomationProperties.SetHelpText(ActivityFilterSummary, ActivityFilterSummary.Text);
    }

    /// <summary>A line matches when the term appears in it and the source/type/attention filters allow it.</summary>
    private bool MatchesActivityFilter(ActivityLine activity)
    {
        string line = activity.Text;
        string term = ActivityFilter.Text.Trim();
        if (term.Length > 0 && !line.Contains(term, StringComparison.OrdinalIgnoreCase) &&
            !(activity.Event?.Id.ToString("D").Contains(term, StringComparison.OrdinalIgnoreCase) ?? false)) return false;
        if (ActivitySourceFilter.SelectedItem is string source && source.Length > 0 &&
            !line.Contains(source, StringComparison.OrdinalIgnoreCase)) return false;
        if (ActivityTypeFilter.SelectedItem is string type && type.Length > 0 &&
            !line.Contains(type, StringComparison.OrdinalIgnoreCase)) return false;
        if (ActivityAttentionOnly.IsChecked == true && !IsAttentionEvent(line)) return false;
        return true;
    }

    /// <summary>Events a person has to act on or check: requests, pauses, rejections, gaps.</summary>
    private static bool IsAttentionEvent(string line) =>
        line.Contains("请求审批", StringComparison.Ordinal) ||
        line.Contains("因暂停被拦截", StringComparison.Ordinal) ||
        line.Contains("请求受限", StringComparison.Ordinal) ||
        line.Contains("执行状态变更", StringComparison.Ordinal) ||
        line.Contains("事件流中断", StringComparison.Ordinal) ||
        line.Contains("检测到异常", StringComparison.Ordinal);

    internal void ActivityFilterChanged(object sender, RoutedEventArgs e)
    {
        if (review is { } connection) RenderEvents(connection);
    }

    /// <summary>Fills the source and type pickers from the labels the event stream actually emits.</summary>
    private void PopulateActivityFilters()
    {
        if (ActivitySourceFilter.ItemsSource != null) return;
        ActivitySourceFilter.ItemsSource = new[] { "cli", "mcp", "daemon", "native", "tui" };
        ActivityTypeFilter.ItemsSource = new[]
        {
            "请求审批", "审批决定", "执行状态变更", "请求因暂停被拦截", "请求受限",
            "开始执行", "执行结束", "主机已连接", "主机已断开", "会话已打开", "会话已关闭",
            "配置已更新", "检测到异常"
        };
    }

    private void TickReview()
    {
        UpdateOverview();
        if (review is not { } connection)
        {
            if (DaemonDiscoveryPolicy.ShouldAutoRediscover(closed, everConnectedDaemon, client != null && review != null,
                finding != null, DateTimeOffset.UtcNow, nextRediscoverAt))
            {
                nextRediscoverAt = DateTimeOffset.UtcNow.AddSeconds(15); // floor between scheduled ticks
                _ = DiscoverHosts(allowStart: false);
            }
            return;
        }
        if (!connection.Reading && DateTimeOffset.UtcNow >= connection.NextRead) _ = ReadReview(connection);
        TickDesktopPrivilege(connection);
        UpdateApprovalPrompt(connection);
        UpdateCardActions(connection);
        TickManagement(connection);
        TickSharedJobs();
        TickSharedSessions();
    }

    private async Task ReadReview(ReviewConnection connection)
    {
        // PW11: the posture is part of the approval surface, so it is refreshed with it.
        if (connection == review) _ = LoadApprovalMode(connection.Client);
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
                    connection.GateReadFailed = false;
                    connection.SnapshotError = null;
                    connection.Unreachable = false;
                    connection.LastReadAt = DateTimeOffset.UtcNow;
                    ReconcileWrites(connection, snapshot);
                    if (changed)
                    {
                        RenderCards(snapshot.Approvals);
                        RefreshLocatedActivity(connection);
                    }
                    ResolveApprovalLocation(connection);
                    LocateSystemNotification(connection);
                    UpdateApprovalPrompt(connection);
                    NotifyApprovalArrived(connection, snapshot.Approvals
                        .Where(item => !connection.PrivilegeApprovalIds.Contains(item.Id)).ToArray());
                    UpdateService();
                }
                catch (Exception) when (ct.IsCancellationRequested) { return; }
                catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); return; }
                catch (Exception ex)
                {
                    if (!IsCurrentReview(connection)) return;
                    if (request != connection.Requested) continue;
                    bool unreachable = false;
                    if (ex is OperationCanceledException or HttpRequestException
                        {
                            StatusCode: null or HttpStatusCode.BadGateway or HttpStatusCode.ServiceUnavailable or HttpStatusCode.GatewayTimeout
                        })
                    {
                        // A failed approvals/gate route can coexist with a healthy daemon.
                        // Confirm transport failures separately using the same identity check.
                        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
                        budget.CancelAfter(TimeSpan.FromSeconds(3));
                        try { await connection.Client.Verify(budget.Token); }
                        catch (Exception) when (ct.IsCancellationRequested) { return; }
                        catch (Exception identity) when (IdentityFailure(identity)) { RediscoverReview(connection); return; }
                        catch (Exception) { unreachable = true; }
                    }
                    if (!IsCurrentReview(connection)) return;
                    if (request != connection.Requested) continue;
                    connection.SnapshotError = ex.Message;
                    connection.Unreachable = unreachable;
                    if (!unreachable) connection.LastReadAt = DateTimeOffset.UtcNow;
                    if (pendingApprovalLocation != null)
                    {
                        pendingApprovalLocation = null;
                        ApprovalLocateStatus.Text = $"无法核对审批 · {ex.Message}";
                    }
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

    private void ReconcileWrites(ReviewConnection connection, ReviewSnapshot snapshot)
    {
        var pendingIds = snapshot.Approvals.Where(item => item.Status == "pending").Select(item => item.Id).ToHashSet();
        foreach (var (id, stage) in connection.Decisions.ToArray())
        {
            if (stage == WriteStage.Sending || (stage == WriteStage.Acknowledged && pendingIds.Contains(id))) continue;
            if (stage == WriteStage.AwaitingConfirmation && pendingIds.Contains(id)) connection.UncertainDecisions.Add(id);
            connection.Decisions.Remove(id);
        }
        connection.UncertainDecisions.IntersectWith(pendingIds);
        connection.UncertainDecisions.UnionWith(pendingIds.Where(id => IsRewriteUncertain(connection, id)));
    }

    private void RenderReview()
    {
        UpdateOverview();
        var connection = review;
        var gate = connection?.GateReadFailed == true ? null : connection?.Snapshot?.Gate;
        bool ready = gate != null && connection?.SnapshotError == null;
        ReviewRefresh.IsEnabled = connection != null;
        // The activity page keeps the live console status the existing window tests read.
        string status = connection == null ? "尚未连接本地 daemon" : Join(
            $"daemon {connection.Client.Pid}", connection.Live ? "事件流在线" : connection.Gap ? "事件流中断，正在重连" : "等待事件流",
            connection.SnapshotError is { } error ? $"状态读取失败：{error}" : gate == null ? "正在读取状态" : null);
        ReviewConnectionStatus.Text = status;
        ActivityConnectionStatus.Text = status;
        GateAction.IsEnabled = ready && gateModel.State == GateControlState.Idle;
        GateAction.Content = gate?.Paused == true ? "恢复执行" : "暂停执行";
        GateLabel.Text = gate == null ? "执行状态未知" : Join(gate.Paused ? "执行已暂停" : "允许执行", gate.Reason, gate.UpdatedBy);
        GateNotice.Text = gateModel.State switch
        {
            GateControlState.PromptOpen => "等待确认执行状态变更…",
            GateControlState.Submitting => "正在提交…",
            _ => connection?.GateMessage ?? ""
        };
        AutomationProperties.SetHelpText(GateNotice, GateNotice.Text);
        UpdateCardActions(connection);
    }

    private void UpdateCardActions(ReviewConnection? connection)
    {
        var now = DateTimeOffset.UtcNow;
        int legacyPending = connection?.Snapshot?.Approvals
            .Where(item => item.Status == "pending" && item.ExpiresAt > now && !connection.PrivilegeApprovalIds.Contains(item.Id))
            .Select(item => item.Id).Distinct().Count() ?? 0;
        int pending = legacyPending + PendingDesktopPrivilegeCount(connection, now);
        bool decisionSending = connection?.Decisions.ContainsValue(WriteStage.Sending) == true;
        foreach (var card in cards.Values)
        {
            var approval = card.Approval;
            if (approval.Status != "pending") continue;
            bool expired = approval.ExpiresAt <= now;
            WriteStage? stage = connection != null && connection.Decisions.TryGetValue(approval.Id, out var write) ? write : null;
            bool unknownRewrite = IsRewriteUncertain(connection, approval.Id);
            bool available = ApprovalActionsAvailable && connection is { SnapshotError: null } && !expired && stage == null;
            bool unknownDecision = connection?.UncertainDecisions.Contains(approval.Id) == true;
            card.Approve.IsEnabled = card.Reject.IsEnabled = available && !unknownRewrite && !unknownDecision;
            bool rewritable = connection?.Snapshot?.ApprovalInstance != null && approval.Context?.Rewritable == true;
            card.Rewrite.Visibility = rewritable ? Visibility.Visible : Visibility.Collapsed;
            card.Rewrite.IsEnabled = available && rewritable && !unknownRewrite && !unknownDecision &&
                connection?.Snapshot?.Gate.Paused == false;
            card.Copy.IsEnabled = available && !unknownRewrite && !unknownDecision;
            card.Prefill.IsEnabled = card.CopyPrefill.IsEnabled = available && !unknownRewrite && !unknownDecision &&
                !decisionSending && connection?.Snapshot?.ApprovalInstance != null &&
                inventory is { } hosts && ApprovalPrefillTarget.Resolve(approval, hosts.Hosts) != null;
            card.Status.Text = stage switch
            {
                WriteStage.Sending => "正在提交…",
                WriteStage.Acknowledged => "决定已提交，正在回查…",
                WriteStage.AwaitingConfirmation => "结果待确认，正在回查…",
                _ when unknownRewrite => "改写结果待确认 · 刷新审批与审计",
                _ when expired => "有效期已过，等待 daemon 确认",
                _ when connection?.UncertainDecisions.Contains(approval.Id) == true => "上次回复未确认，daemon 仍报告待审批",
                _ => $"待审批 · {approval.ExpiresAt.ToLocalTime():HH:mm:ss} 到期"
            };
        }
        if (RejectVisible is { } rejectVisible)
            rejectVisible.IsEnabled = cards.Values.Any(card => card.Approval.Status == "pending" && card.Reject.IsEnabled);
        refreshApprovalRewrite?.Invoke();
        PaintApprovalKeyboardSelection();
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
        residentApprovalCount = pending;
        UpdateResidentApprovals();
        ApprovalHeading.Text = connection?.Snapshot == null ? "待审批" : pending == 0 ? "暂无待审批" : $"待审批 · {pending}";

    }

    private void RenderCards(Approval[] approvals)
    {
        var distinct = approvals.DistinctBy(item => item.Id).ToArray();
        var allPending = distinct.Where(item => item.Status == "pending" && review?.PrivilegeApprovalIds.Contains(item.Id) != true)
            .OrderBy(item => item.ExpiresAt).ToArray();
        // PW08: the filter narrows the rendered list only. The heading and the batch action keep
        // working from the real pending set, so filtering can never hide an undecided request
        // from the count or make the batch reject touch something the user cannot see.
        var pending = allPending.Where(MatchesApprovalFilter)
            .OrderBy(item => locatedApprovalId == item.Id ? 0 : 1)
            .ThenBy(item => item.ExpiresAt).ToArray();
        bool today = ApprovalHistoryToday.IsChecked == true;
        var history = ApprovalHistory.Select(distinct, today, DateTimeOffset.Now, TimeZoneInfo.Local);
        var enforced = distinct.FirstOrDefault(item => item.Id == locatedApprovalId && item.Status != "pending");
        var decided = history.Where(MatchesApprovalFilter).ToArray();
        if (enforced != null && !decided.Any(item => item.Id == enforced.Id))
            decided = [enforced, .. decided];
        int historyShown = decided.Length - (enforced != null && !history.Contains(enforced) ? 1 : 0);
        ApprovalHistoryScope.Text = today
            ? $"今日收到的已处理请求 · 显示 {historyShown} / {history.Length} 条 · 按本地日期"
            : $"当前 daemon 保留的已处理请求 · 显示 {historyShown} / {history.Length} 条 · 最新优先";
        if (enforced != null && !history.Contains(enforced))
            ApprovalHistoryScope.Text += " · 含一条指定的范围外记录";
        var visible = pending.Concat(decided).ToArray();
        foreach (var id in cards.Keys.Except(visible.Select(item => item.Id)).ToArray()) RemoveCard(id);
        PlaceCards(PendingCards, pending);
        PlaceCards(DecidedCards, decided);
        UpdateApprovalFilter(allPending.Length, pending.Length, distinct.Length > allPending.Length);
        HighlightLocatedApproval();
        PaintApprovalKeyboardSelection();
    }

    /// <summary>Marks only the exact request selected in the command palette and brings its card
    /// into view; other requests of the same host are not highlighted.</summary>
    private void HighlightLocatedApproval()
    {
        foreach (var pair in cards)
        {
            bool hit = locatedApprovalId == pair.Key;
            pair.Value.View.BorderBrush = hit ? locatedBorder : cardBorder;
            pair.Value.View.BorderThickness = hit ? new Thickness(2) : new Thickness(1);
            if (!hit) AutomationProperties.SetHelpText(pair.Value.View, "");
        }
        if (locatedApprovalId is { } id && cards.TryGetValue(id, out var card))
            AutomationProperties.SetHelpText(card.View, "已按请求 ID 定位");
    }

    /// <summary>A request matches when the term appears in its host, address, source or command.</summary>
    private bool MatchesApprovalFilter(Approval approval)
    {
        string term = ApprovalFilter.Text.Trim();
        if (term.Length == 0) return true;
        return new[] { approval.Host, approval.Context?.HostAddress, approval.Context?.Source, approval.Command,
                approval.RiskLevel, approval.Context?.Reason, approval.Context?.ChangeId }
            .Any(field => field?.Contains(term, StringComparison.OrdinalIgnoreCase) == true);
    }

    private void UpdateApprovalFilter(int total, int shown, bool hasHistory = false)
    {
        if (ApprovalFilterSummary == null) return;
        bool filtered = ApprovalFilter.Text.Trim().Length > 0;
        ReviewSidebarViewHost.ApprovalSearchRow.Visibility = hasHistory || total > 0 || ApprovalFilter.Text.Length > 0 ||
            ApprovalFilter.FocusState != FocusState.Unfocused ? Visibility.Visible : Visibility.Collapsed;
        RejectVisible.Visibility = ApprovalKeyboardList.Visibility = shown > 0 ? Visibility.Visible : Visibility.Collapsed;
        ApprovalFilterSummary.Text = !filtered || total == 0 ? "" : shown == 0
            ? $"筛选无匹配 · 仍有 {total} 项待审批"
            : $"显示 {shown} / {total} 项待审批";
        ApprovalFilterSummary.Visibility = ApprovalFilterSummary.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        ApprovalHeading.Visibility = ApprovalFilterSummary.Visibility == Visibility.Visible
            ? Visibility.Collapsed : Visibility.Visible;
        AutomationProperties.SetHelpText(ApprovalFilterSummary, ApprovalFilterSummary.Text);
        // The batch action applies to what the filter shows, never to the hidden remainder.
        RejectVisible.Content = shown == 0 ? "拒绝全部…" : $"拒绝全部（{shown}）…";
    }

    internal void ApprovalFilterChanged(object sender, TextChangedEventArgs e)
    {
        locatedApprovalId = null;
        ApprovalLocateStatus.Text = "";
        ApprovalRelated.IsEnabled = false;
        ApprovalRelated.Visibility = Visibility.Collapsed;
        if (review?.Snapshot is { } snapshot) RenderCards(snapshot.Approvals);
        else UpdateApprovalFilter(0, 0);
    }

    /// <summary>
    /// Rejects every pending request the filter currently shows. Each one is still a separate
    /// POST by id — there is no bulk route — and the confirmation defaults to cancel.
    /// </summary>
    internal async void RejectVisibleApprovals(object sender, RoutedEventArgs e)
    {
        if (!ApprovalActionsAvailable || review is not { SnapshotError: null, Snapshot: { } snapshot } connection) return;
        var targets = snapshot.Approvals
            .Where(item => item.Status == "pending" && item.ExpiresAt > DateTimeOffset.UtcNow &&
                !connection.PrivilegeApprovalIds.Contains(item.Id))
            .Where(item => !IsRewriteUncertain(connection, item.Id))
            .Where(item => !connection.UncertainDecisions.Contains(item.Id))
            .Where(MatchesApprovalFilter)
            .DistinctBy(item => item.Id)
            .OrderBy(item => item.ExpiresAt)
            .ToArray();
        if (targets.Length == 0) return;
        var summary = new System.Text.StringBuilder();
        summary.AppendLine($"将拒绝 {targets.Length} 项待审批：");
        foreach (var item in targets)
            summary.AppendLine($"· {item.Host} · {RiskLabel(item.RiskLevel)} · {Shorten(item.Command)}");
        summary.Append("每项都按请求 ID 单独提交；不会自动批准任何请求。");
        rejectingVisibleApprovals = true;
        UpdateCardActions(connection);
        try
        {
            if (await ConfirmManagement($"拒绝 {targets.Length} 项待审批？", "全部拒绝", summary.ToString(),
                    () => Task.CompletedTask, connection.Token))
                await RejectApprovals(connection, targets);
        }
        finally
        {
            rejectingVisibleApprovals = false;
            if (!closed) UpdateCardActions(review);
        }
    }

    private async Task RejectApprovals(ReviewConnection connection, Approval[] targets)
    {
        // Re-check each id right before its POST: another client may have decided it meanwhile,
        // and a stale decision would be a wrong decision.
        // Four outcomes, not two: a write whose reply was lost is "awaiting confirmation", and
        // counting it as submitted would claim a decision the daemon never acknowledged.
        int submitted = 0, uncertain = 0, skipped = 0, failed = 0;
        foreach (var target in targets)
        {
            if (!IsCurrentReview(connection)) return;
            Approval? current;
            try
            {
                current = (await connection.Client.Review(connection.Token)).Approvals
                    .FirstOrDefault(item => item.Id == target.Id);
            }
            catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); return; }
            catch (Exception)
            {
                if (!IsCurrentReview(connection)) return;
                failed++;
                continue;
            }
            if (!IsCurrentReview(connection)) return;
            if (current is not { Status: "pending" } || current.ExpiresAt <= DateTimeOffset.UtcNow ||
                connection.PrivilegeApprovalIds.Contains(target.Id))
            {
                skipped++;
                continue;
            }
            if (IsRewriteUncertain(connection, target.Id) || connection.UncertainDecisions.Contains(target.Id) ||
                !connection.Decisions.TryAdd(target.Id, WriteStage.Sending))
            {
                skipped++;
                continue;
            }
            var stage = await Submit(connection,
                () => connection.Client.Decide(target.Id, approve: false, connection.Token), connection.Token);
            connection.Decisions[target.Id] = stage;
            switch (stage)
            {
                case WriteStage.Acknowledged: submitted++; break;
                case WriteStage.AwaitingConfirmation: uncertain++; break;
                default: failed++; break;
            }
        }
        if (!IsCurrentReview(connection)) return;
        var parts = new List<string> { $"已提交拒绝 {submitted} 项" };
        if (uncertain > 0) parts.Add($"待确认 {uncertain} 项");
        if (skipped > 0) parts.Add($"跳过 {skipped} 项（已被他端决定或不可用）");
        if (failed > 0) parts.Add($"未提交 {failed} 项");
        parts.Add("正在回查");
        connection.GateMessage = string.Join(" · ", parts);
        RenderReview();
        await ReadReview(connection);
    }

    private static string Shorten(string command) =>
        command.Length <= 60 ? command : command[..60] + "…";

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
        var content = new StackPanel { Spacing = 4 };
        var card = Tile(content);
        card.Padding = new Thickness(10, 7, 10, 7);
        card.Tag = item;
        AutomationProperties.SetAutomationId(card, $"Approval-{item.Id:D}");
        content.Children.Add(Label(Join("本机", item.Host, item.Context?.HostAddress, item.Context?.Source,
            RiskLabel(item.RiskLevel), item.Context?.RiskDetails?.MatchedPolicy), strong: true));
        var command = Label(item.RewrittenCommand == null ? item.Command : $"请求原文 · {item.Command}", command: true);
        AutomationProperties.SetAutomationId(command, $"Command-{item.Id:D}");
        content.Children.Add(command);
        if (item.RewrittenCommand is { } replacement)
        {
            var rewritten = Label($"批准改写 · {replacement}", command: true);
            AutomationProperties.SetAutomationId(rewritten, $"RewrittenCommand-{item.Id:D}");
            content.Children.Add(rewritten);
        }
        string details = Join(item.Context?.Reason, item.Context?.ChangeId,
            item.Context?.RiskDetails?.RiskUnclassified == true ? "命令语言未经风险分类" : null);
        if (details.Length > 0) content.Children.Add(Label(details));
        var status = Label(DecisionLabel(item.Status == "approved" && item.RewrittenCommand != null
            ? "approved_rewritten" : item.Status));
        AutomationProperties.SetAutomationId(status, $"Decision-{item.Id:D}");
        content.Children.Add(status);
        var approve = UiTheme.StyleButton(new Button { Content = "批准" }, "PrimaryButtonStyle");
        var reject = UiTheme.StyleButton(new Button { Content = "拒绝" }, "DangerButtonStyle");
        var rewrite = new Button { Content = "改写审批", Visibility = Visibility.Collapsed };
        var prefill = ApprovalAction("预填执行", $"PrefillApproval-{item.Id:D}");
        var copy = ApprovalAction("复制命令", $"CopyApproval-{item.Id:D}");
        var copyPrefill = ApprovalAction("复制并预填", $"CopyPrefillApproval-{item.Id:D}");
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
            AutomationProperties.SetAutomationId(rewrite, $"RewriteApproval-{item.Id:D}");
            rewrite.Click += async (_, _) => await OpenApprovalRewrite(item);
            prefill.Click += async (_, _) => await RunApprovalCardAction(item, copy: false, prefill: true);
            copy.Click += async (_, _) => await RunApprovalCardAction(item, copy: true, prefill: false);
            copyPrefill.Click += async (_, _) => await RunApprovalCardAction(item, copy: true, prefill: true);
            content.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8,
                Children = { rewrite, copy } });
            content.Children.Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8,
                Children = { prefill, copyPrefill } });
        }
        return new(item, card, status, approve, reject, rewrite, prefill, copy, copyPrefill);
    }

    private async Task Decide(Approval item, bool approve)
    {
        if (review?.PrivilegeApprovalIds.Contains(item.Id) == true || !ApprovalActionsAvailable || review is not { SnapshotError: null, Snapshot: { } snapshot } connection ||
            item.ExpiresAt <= DateTimeOffset.UtcNow ||
            !snapshot.Approvals.Any(current => current.Id == item.Id && current.Status == "pending") ||
            IsRewriteUncertain(connection, item.Id) || connection.UncertainDecisions.Contains(item.Id) ||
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

    private async Task<WriteStage> Submit(ReviewConnection connection, Func<Task> write, CancellationToken ct)
    {
        try { await write(); return WriteStage.Acknowledged; }
        catch (Exception) when (ct.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception ex) when (ex is HttpRequestException http && http.StatusCode.HasValue)
        {
            return WriteStage.Rejected; // Daemon explicitly refused: never report unknown success or retry.
        }
        catch (Exception) { } // Reply lost / timeout / 5xx: the service may already have applied it. Only read back.
        return WriteStage.AwaitingConfirmation;
    }

    internal void RefreshConsole(object sender, RoutedEventArgs e)
    {
        if (review is not { } connection) return;
        _ = ReadReview(connection);
        if (ReviewTabs.SelectedIndex == AuditPaneIndex) _ = ReadAudit(connection);
        // Tunnels are read from their own route, so the shared refresh has to ask for them too.
        if (ReviewTabs.SelectedIndex == TunnelPaneIndex && client is { } source) _ = LoadTunnels(source);
        if (ReviewTabs.SelectedIndex == SessionPaneIndex && client is { } sessionSource) _ = LoadSessions(sessionSource);
        if (ReviewTabs.SelectedIndex == ContainerPaneIndex && client is { } containerSource) _ = LoadContainers(containerSource);
        if (ReviewTabs.SelectedIndex == JobsPaneIndex) _ = RefreshJobs(force: true);
    }

    internal void ReviewTabChanged(object sender, SelectionChangedEventArgs e)
    {
        // A Pivot reports the changed item as the event source, not the Pivot itself, so
        // comparing against ReviewTabs would drop every selection change and no page would load.
        if (sender is not Pivot) return;
        UpdateOverview();
        if (ActivityPage.Visibility == Visibility.Visible) UpdateNavHighlight();
        if (review is not { } connection) return;
        if (ReviewTabs.SelectedIndex == ActivityPaneIndex) RenderEvents(connection);
        if (ReviewTabs.SelectedIndex == AuditPaneIndex) _ = ReadAudit(connection);
        if (ReviewTabs.SelectedIndex == TunnelPaneIndex && client is { } source) _ = LoadTunnels(source);
        if (ReviewTabs.SelectedIndex == ContainerPaneIndex && client is { } containerSource) _ = LoadContainers(containerSource);
        if (ReviewTabs.SelectedIndex == JobsPaneIndex) _ = RefreshJobs(force: true);
        if (ReviewTabs.SelectedIndex == SessionPaneIndex) OnSessionPaneShown();
    }

    private void CopyAuditCommand(AuditEntry entry)
    {
        var data = new Windows.ApplicationModel.DataTransfer.DataPackage();
        data.SetText(entry.InsertableCommand);
        Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(data);
        AuditStatus.Text = $"已复制 {entry.Host} 的命令";
    }

    /// <summary>
    /// Types the audited command into the selected pane without a carriage return, after a
    /// confirmation. It never executes: the user still presses Enter, which is the whole point of
    /// a replay that cannot run something by accident.
    /// </summary>
    private async void ReplayAuditCommand(AuditEntry entry)
    {
        if (review is not { } connection || closeDialog) return;
        var original = currentPane;
        var targets = Panes.Where(p => p.IsLocal && p.Source == connection.Client && p.Session.Writable).ToArray();
        if (targets.Length == 0) { AuditStatus.Text = "没有可回填的终端窗格"; return; }

        // A historical host string alone cannot distinguish SSH "local" from a local shell.
        var picker = new ComboBox { Header = "选择回填窗格", ItemsSource = targets.Select(p => p.Label).ToArray(),
            HorizontalAlignment = HorizontalAlignment.Stretch, SelectedIndex = -1 };
        AutomationProperties.SetAutomationId(picker, "AuditTerminalTarget");
        if (entry.Raw.ValueKind == JsonValueKind.Object && entry.Raw.TryGetProperty("terminal_id", out var id) &&
            id.ValueKind == JsonValueKind.String && id.TryGetGuid(out var terminal))
        {
            int index = Array.FindIndex(targets, p => p.Session.Id == terminal && p.Session.Alias == entry.Host &&
                (entry.TargetKind == null || entry.TargetKind == (p.IsShell ? "local" : "ssh")));
            if (index < 0) { AuditStatus.Text = "原终端已失效，未回填"; return; }
            picker.SelectedIndex = index;
            picker.IsEnabled = false;
        }
        string command = entry.InsertableCommand;
        string preview = command.Length <= 200 ? command : command[..200] + "…";
        if (!await ConfirmManagement("回填审计命令", "键入命令",
                $"仅插入所选窗格，不自动回车。\n\n{preview}", () => picker.SelectedIndex < 0
                    ? throw new InvalidOperationException("请先选择目标窗格。") : Task.CompletedTask,
                connection.Token, picker)) return;
        if (closed || picker.SelectedIndex < 0) return;
        var tab = targets[picker.SelectedIndex];
        if (review != connection || tab.Source != client || currentPane != original || !Panes.Contains(tab) ||
            !tab.Session.Writable || composing) { AuditStatus.Text = "目标已变化，未回填"; return; }
        SelectTerminalTab(tab);
        FocusTerminal();
        CommitText();
        if (!AcceptInput || currentPane != tab || !tab.Session.Insert(command))
        {
            WarnTab(tab, "终端未接受回填，请核对输入行。");
            return;
        }
        AuditStatus.Text = $"已插入到 {tab.Label}，未回车";
    }

    /// <summary>Opens the execution workbench prefilled with the audited host and command.</summary>
    private async void OpenAuditInExecution(AuditEntry entry)
    {
        if (client == null || inventory == null)
        {
            AuditStatus.Text = "执行需要先连接本地 daemon";
            return;
        }
        var source = client;
        var window = ExecutionWindow.Show(source, inventory.Hosts);
        if (window.ApprovalPrefillRefusal(source, allowPreview: true) is { } refusal)
        {
            AuditStatus.Text = refusal;
            return;
        }

        // Old terminal audit entries identify neither the service type nor the pane.
        // Never preselect local:foo for an SSH alias with the same spelling.
        bool ambiguous = entry.TerminalInput && ExecutionModel.IsLocal(entry.Host) && entry.TargetKind != "local";
        bool applied = await window.PrefillAudit(entry.Host, entry.InsertableCommand, ambiguous, () => !closed && client == source);
        if (!closed && source == client)
            AuditStatus.Text = applied ? $"已在执行窗口填入 {entry.Host} 的命令" : "已保留当前执行草稿或任务。";
    }

    private Border Tile(UIElement content) => new()
    {
        Child = content, Background = cardBackground, BorderBrush = cardBorder,
        BorderThickness = new Thickness(1), Padding = new Thickness(12, 10, 12, 10),
        CornerRadius = new CornerRadius(8)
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
        "low" => "低风险", "medium" => "中风险", "high" => "高风险", "blocked" => "极高风险", _ => risk
    };

    private static string ExecutionLabel(AuditEntry entry)
    {
        if (entry.Prevented) return "未执行";
        if (entry.TerminalInput)
        {
            if (entry.Outcome is "blocked" or "error") return "未送入终端";
            return entry.Outcome == "submitted" || (entry.Outcome == null && entry.ExitCode == 0)
                ? "已送入终端" : "终端写入状态未知";
        }
        if (entry.Outcome == "blocked") return "已拦截";
        if (entry.ExitCode is not { } code) return OutcomeLabel(entry.Outcome);
        return OutcomeLabel(entry.Outcome ?? (code == 0 ? "success" : "error"));
    }

    private static string OutcomeLabel(string? outcome) => outcome switch
    {
        "success" => "成功", "error" => "失败", "timeout" => "超时", "blocked" => "已拦截", _ => outcome ?? "未知"
    };
}
