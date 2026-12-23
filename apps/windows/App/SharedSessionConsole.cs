using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>Activity → 会话 → 会话占用 / 连接状态. Occupancy is read-only with an explicit close
/// for agent-owned sessions; retained connections expose bounded reconnect with no automatic
/// replay on an uncertain reply.</summary>
public sealed partial class MainWindow
{
    private SessionOccupancyReport? sessionOccupancy;
    private Retained[] connectionStatuses = [];
    private bool sessionSideBusy, sessionOccupancyClosing;
    private string? sessionSideNotice, reconnectingHost;
    private int sessionSideRead;
    private DateTimeOffset sessionSideNext;

    private int SessionSectionIndex =>
        SessionModeOccupancy?.IsChecked == true ? 2 : SessionModeConnections?.IsChecked == true ? 3 : 0;

    private void ResetSharedSessions()
    {
        sessionSideRead++;
        sessionOccupancy = null;
        connectionStatuses = [];
        sessionSideBusy = false;
        sessionOccupancyClosing = false;
        sessionSideNotice = null;
        reconnectingHost = null;
        sessionSideNext = default;
        if (closed)
        {
            if (SessionOccupancyList != null) SessionOccupancyList.ItemsSource = null;
            if (ConnectionList != null) ConnectionList.ItemsSource = null;
            return;
        }
        if (SessionOccupancyList != null) SessionOccupancyList.ItemsSource = null;
        if (ConnectionList != null) ConnectionList.ItemsSource = null;
        PaintSessionSide();
    }

    private void SessionSectionChecked(object sender, RoutedEventArgs e)
    {
        if (closed || SessionMainView == null) return;
        PaintSessions();
        if (SessionSectionIndex >= 2) _ = LoadSessionSide();
    }

    private void OnSessionPaneShown()
    {
        PaintSessions();
        if (SessionSectionIndex >= 2) _ = LoadSessionSide();
    }

    private void TickSharedSessions()
    {
        if (closed || client == null || review == null || sessionSideBusy) return;
        if (ActivityPage.Visibility != Visibility.Visible || ReviewTabs.SelectedIndex != SessionPaneIndex) return;
        if (SessionSectionIndex < 2 || DateTimeOffset.UtcNow < sessionSideNext) return;
        _ = LoadSessionSide();
    }

    private async Task LoadSessionSide()
    {
        if (closed || client is not { } source || sessionSideBusy) return;
        int section = SessionSectionIndex;
        if (section < 2) return;
        int generation = ++sessionSideRead;
        sessionSideBusy = true;
        sessionSideNext = DateTimeOffset.UtcNow.AddSeconds(2);
        try
        {
            if (section == 2)
            {
                if (!source.Supports("sessions.usage"))
                {
                    if (client == source && generation == sessionSideRead) sessionSideNotice = "当前 daemon 未声明 sessions.usage 能力。";
                    return;
                }
                var report = await source.SessionUsage(CancellationToken.None);
                if (closed || client != source || generation != sessionSideRead) return;
                sessionOccupancy = report;
                sessionSideNotice = null;
            }
            else
            {
                if (!source.Supports("connections.reconnect"))
                {
                    if (client == source && generation == sessionSideRead) sessionSideNotice = "当前 daemon 未声明 connections.reconnect 能力。";
                    return;
                }
                var rows = await source.Connections(CancellationToken.None);
                if (closed || client != source || generation != sessionSideRead) return;
                connectionStatuses = rows;
                sessionSideNotice = null;
            }
        }
        catch (Exception ex) when (!closed && client == source && generation == sessionSideRead)
        {
            sessionSideNotice = $"读取会话状态失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            sessionSideBusy = false;
            if (!closed) PaintSessionSide();
        }
    }

    private void PaintSessionSide()
    {
        if (SessionMainView == null) return;
        int section = SessionSectionIndex;
        SessionMainView.Visibility = section == 0 ? Visibility.Visible : Visibility.Collapsed;
        SessionOccupancyView.Visibility = section == 2 ? Visibility.Visible : Visibility.Collapsed;
        SessionConnectionView.Visibility = section == 3 ? Visibility.Visible : Visibility.Collapsed;
        string status = sessionSideNotice ?? (section == 2
            ? (Supports("sessions.usage") ? "按来源、主机与标签统计会话占用；只读，关闭需显式确认。" : "当前 daemon 未声明 sessions.usage 能力。")
            : (Supports("connections.reconnect") ? "保留连接由 daemon 持有，可查看阶段/跳数与手动重连。" : "当前 daemon 未声明 connections.reconnect 能力。"));
        SessionSideStatus.Text = status;
        AutomationProperties.SetHelpText(SessionSideStatus, status);
        if (section == 2) PaintOccupancy();
        if (section == 3) PaintConnections();
    }

    private void PaintOccupancy()
    {
        var report = sessionOccupancy;
        if (report == null)
        {
            SessionOccupancyList.ItemsSource = null;
            SessionOccupancyLimits.Text = Supports("sessions.usage") ? "正在读取会话占用…" : "当前 daemon 未声明 sessions.usage 能力。";
            SessionOccupancyClose.IsEnabled = false;
            return;
        }
        var selected = (SessionOccupancyList.SelectedItem as SessionUsageRow)?.Id;
        var rows = Supports("sessions.usage") ? report.Sessions : [];
        if (SessionOccupancyList.ItemsSource is not SessionUsageRow[] current || !current.SequenceEqual(rows))
        {
            SessionOccupancyList.ItemsSource = rows;
            if (selected is { } id) SessionOccupancyList.SelectedItem = rows.FirstOrDefault(item => item.Id == id);
        }
        var counts = SessionOccupancyModel.Counts(report);
        var lines = new List<string>
        {
            $"当前占用 {report.Sessions.Length} 个会话" + (report.Limits.Enabled ? "" : " · 会话限额未启用")
        };
        lines.AddRange(counts.Select(count => count.Limit == 0
            ? $"{count.Id} · 已占用 {count.Count}"
            : $"{count.Id} · {count.Count} / {count.Limit}" +
              (report.Limits.Enabled && count.Count >= count.Limit ? "（已达上限）" : "")));
        if (counts.Length == 0) lines.Add("暂无会话占用记录");
        string limits = string.Join("\n", lines);
        SessionOccupancyLimits.Text = limits;
        AutomationProperties.SetHelpText(SessionOccupancyLimits, limits);
        var row = SessionOccupancyList.SelectedItem as SessionUsageRow;
        SessionOccupancyClose.IsEnabled = row != null && row.Kind == "agent" && !row.Pending &&
            !sessionSideBusy && !sessionOccupancyClosing && client != null;
    }

    private void SessionOccupancySelectionChanged(object sender, SelectionChangedEventArgs e) => PaintOccupancy();

    private void PaintConnections()
    {
        if (!Supports("connections.reconnect"))
        {
            ConnectionList.ItemsSource = null;
            ConnectionDetail.Text = "当前 daemon 未声明 connections.reconnect 能力。";
            ConnectionReconnect.IsEnabled = false;
            ConnectionReconnect.Content = "连接 / 重新连接";
            return;
        }
        if (ConnectionList.ItemsSource is not Retained[] current || !current.SequenceEqual(connectionStatuses))
        {
            var selected = (ConnectionList.SelectedItem as Retained)?.Host;
            var sorted = connectionStatuses.OrderBy(row => row.Host, StringComparer.Ordinal).ToArray();
            ConnectionList.ItemsSource = sorted;
            if (selected != null) ConnectionList.SelectedItem = sorted.FirstOrDefault(row => row.Host == selected);
        }
        var chosen = ConnectionList.SelectedItem as Retained;
        if (chosen == null)
        {
            ConnectionDetail.Text = connectionStatuses.Length == 0 ? "暂无保留连接" : "选择一条连接查看连接阶段与跳数。";
            ConnectionReconnect.IsEnabled = false;
            ConnectionReconnect.Content = "连接 / 重新连接";
            return;
        }
        var lines = new List<string> { $"{chosen.Host} · {chosen.StateTitle}" };
        if (chosen.State is { Length: > 0 } state) lines.Add($"状态：{state}");
        if (chosen.ActiveChannels is { } active && chosen.ReusedChannels is { } reused)
            lines.Add($"活动通道 {active} · 已复用通道 {reused}");
        if (chosen.ReuseCount is { } reuse) lines.Add($"复用尝试 {reuse}");
        if (chosen.Attempt is { } attempt)
        {
            lines.Add($"阶段 {attempt.Phase} · 跳数 {attempt.Hop} · {attempt.TotalMs} ms · {(attempt.Finished ? "已完成" : "进行中")}");
            foreach (var phase in attempt.Phases ?? [])
                lines.Add($"· {phase.Host} {phase.Address} · 跳 {phase.Hop} · {phase.Phase} · {phase.DurationMs} ms" +
                    (string.IsNullOrEmpty(phase.Error) ? "" : $" · {phase.Error}"));
            if (!string.IsNullOrEmpty(attempt.Error)) lines.Add($"错误：{attempt.Error}");
        }
        if (!string.IsNullOrEmpty(chosen.LastError)) lines.Add($"最近错误：{chosen.LastError}");
        string detail = string.Join("\n", lines);
        ConnectionDetail.Text = detail;
        AutomationProperties.SetHelpText(ConnectionDetail, detail);
        bool busy = reconnectingHost == chosen.Host;
        ConnectionReconnect.Content = chosen.Connected ? "重新连接" : "连接";
        ConnectionReconnect.IsEnabled = !busy && reconnectingHost == null && !sessionSideBusy && client != null && client.Supports("connections.reconnect");
    }

    private void ConnectionSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintConnections();

    private async void CloseOccupiedSession(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || sessionOccupancyClosing || SessionOccupancyList.SelectedItem is not SessionUsageRow row) return;
        if (row.Kind != "agent" || row.Pending) return;
        sessionOccupancyClosing = true;
        PaintOccupancy();
        try
        {
            await ConfirmManagement("关闭占用会话？", "关闭",
                $"{row.Host} · {row.Id:D} · 空闲 {row.IdleSecs} 秒\n" +
                "关闭会释放该 Agent 会话占用的并发槽位，其他客户端可能正在使用。",
                async () =>
                {
                    await source.CloseSession(row.Id.ToString("D"), CancellationToken.None);
                    sessionSideNotice = $"已请求关闭会话 {row.Id:D}";
                }, CancellationToken.None);
        }
        finally
        {
            sessionOccupancyClosing = false;
            if (!closed) { _ = LoadSessionSide(); PaintOccupancy(); }
        }
    }

    private async void ReconnectConnectionClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || sessionSideBusy || reconnectingHost != null ||
            ConnectionList.SelectedItem is not Retained chosen || !source.Supports("connections.reconnect")) return;
        reconnectingHost = chosen.Host;
        sessionSideNotice = null;
        PaintConnections();
        try
        {
            await source.ReconnectConnection(chosen.Host, CancellationToken.None);
            if (closed || client != source) return;
            sessionSideNotice = $"已请求重新连接 {chosen.Host}";
        }
        catch (ManagementResultUnknownException)
        {
            if (!closed) sessionSideNotice = $"重连请求结果待确认；不会自动重发，请刷新核对 {chosen.Host} 的连接状态。";
        }
        catch (Exception ex)
        {
            if (!closed) sessionSideNotice = $"重连失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            reconnectingHost = null;
            if (!closed) { _ = LoadSessionSide(); PaintConnections(); }
        }
    }
}
