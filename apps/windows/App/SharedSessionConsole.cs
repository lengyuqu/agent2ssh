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
/// for agent-owned sessions. Connection diagnostics show temporary daemon reuse and explicit
/// retention using their respective counters and lifecycle states.</summary>
public sealed partial class MainWindow
{
    private SessionOccupancyReport? sessionOccupancy;
    private Retained[] connectionStatuses = [];
    private bool sessionSideBusy, sessionOccupancyClosing, updatingSessionSideRows;
    private string? sessionSideNotice, changingConnectionHost;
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
        changingConnectionHost = null;
        sessionSideNext = default;
        if (SessionOccupancyList != null) ReplaceSessionSideRows(SessionOccupancyList, null);
        if (ConnectionList != null) ReplaceSessionSideRows(ConnectionList, null);
        if (!closed) PaintSessionSide();
    }

    private void ReplaceSessionSideRows(ListView list, object? rows, object? selected = null)
    {
        // ItemsSource invalidates selection synchronously. Let the caller finish the
        // replacement before painting the new detail and enabled controls.
        if (ReferenceEquals(list.ItemsSource, rows)) return;
        updatingSessionSideRows = true;
        try
        {
            list.ItemsSource = rows;
            if (selected != null) list.SelectedItem = selected;
        }
        finally { updatingSessionSideRows = false; }
    }

    internal void SessionSectionChecked(object sender, RoutedEventArgs e)
    {
        if (closed || SessionMainView == null) return;
        sessionSideRead++;
        sessionSideBusy = false;
        sessionSideNotice = null;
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
                var rows = await source.Connections(CancellationToken.None);
                if (closed || client != source || generation != sessionSideRead) return;
                connectionStatuses = rows.OrderBy(row => row.Host, StringComparer.Ordinal).ToArray();
                sessionSideNotice = null;
            }
        }
        catch (Exception ex)
        {
            if (closed || client != source || generation != sessionSideRead) return;
            if (section == 3) connectionStatuses = [];
            sessionSideNotice = $"读取会话状态失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            if (!closed && client == source && generation == sessionSideRead)
            {
                sessionSideBusy = false;
                PaintSessionSide();
            }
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
            : "查看 SSH 自动复用、显式保持、重连与诊断。");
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
            ReplaceSessionSideRows(SessionOccupancyList, null);
            SessionOccupancyLimits.Text = Supports("sessions.usage") ? "正在读取会话占用…" : "当前 daemon 未声明 sessions.usage 能力。";
            SessionOccupancyClose.IsEnabled = false;
            return;
        }
        var selected = (SessionOccupancyList.SelectedItem as SessionUsageRow)?.Id;
        var rows = Supports("sessions.usage") ? report.Sessions : [];
        if (SessionOccupancyList.ItemsSource is not SessionUsageRow[] current || !current.SequenceEqual(rows))
        {
            ReplaceSessionSideRows(SessionOccupancyList, rows,
                selected is { } id ? rows.FirstOrDefault(item => item.Id == id) : null);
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

    internal void SessionOccupancySelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!closed && !updatingSessionSideRows) PaintOccupancy();
    }

    private void PaintConnections()
    {
        if (ConnectionList.ItemsSource is not Retained[] current || !current.SequenceEqual(connectionStatuses))
        {
            var selected = (ConnectionList.SelectedItem as Retained)?.Host;
            ReplaceSessionSideRows(ConnectionList, connectionStatuses,
                selected != null ? connectionStatuses.FirstOrDefault(row => row.Host == selected) : null);
        }
        var chosen = ConnectionList.SelectedItem as Retained;
        if (chosen == null)
        {
            ConnectionDetail.Text = connectionStatuses.Length == 0 ? "暂无连接记录" : "选择主机查看连接状态、通道和诊断。";
            AutomationProperties.SetHelpText(ConnectionDetail, ConnectionDetail.Text);
            ConnectionReconnect.IsEnabled = false;
            ConnectionReconnect.Content = "保持连接";
            ConnectionDisconnect.IsEnabled = false;
            return;
        }
        var lines = new List<string> { $"{chosen.Host} · {chosen.StateTitle}" };
        if (chosen.AutomaticTransport == null && chosen.State is { Length: > 0 } state) lines.Add($"状态：{state}");
        if (chosen.ChannelSummary is { } channels) lines.Add(channels);
        if ((chosen.Connected || chosen.Reconnecting) && chosen.ReuseCount is { } reuse) lines.Add($"复用尝试 {reuse}");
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
        bool actionable = client != null && inventory?.Hosts.Any(host => host.Name == chosen.Host) == true &&
            changingConnectionHost == null && !sessionSideBusy;
        ConnectionReconnect.Content = chosen.Connected || chosen.Reconnecting ? "重新连接" : "保持连接";
        ConnectionReconnect.IsEnabled = actionable && !chosen.Reconnecting && CanOpenNewTerminal() &&
            (!chosen.Connected || Supports("connections.reconnect"));
        ConnectionDisconnect.IsEnabled = actionable && (chosen.Connected || chosen.Reconnecting);
        ToolTipService.SetToolTip(ConnectionReconnect, chosen.Connected && !Supports("connections.reconnect")
            ? "当前 daemon 未声明 connections.reconnect 能力。" : null);
    }

    internal void ConnectionSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!closed && !updatingSessionSideRows) PaintConnections();
    }

    internal async void CloseOccupiedSession(object sender, RoutedEventArgs e)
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

    internal async void ReconnectConnectionClick(object sender, RoutedEventArgs e) => await ChangeConnection(disconnect: false);

    internal async void DisconnectConnectionClick(object sender, RoutedEventArgs e) => await ChangeConnection(disconnect: true);

    private async Task ChangeConnection(bool disconnect)
    {
        if (client is not { } source || sessionSideBusy || changingConnectionHost != null ||
            ConnectionList.SelectedItem is not Retained chosen ||
            inventory?.Hosts.Any(host => host.Name == chosen.Host) != true) return;
        if (disconnect ? !ConnectionDisconnect.IsEnabled : !ConnectionReconnect.IsEnabled) return;
        bool reconnect = !disconnect && chosen.Connected;
        string action = disconnect ? "断开保持" : reconnect ? "重新连接" : "保持连接";
        changingConnectionHost = chosen.Host;
        sessionSideNotice = null;
        PaintConnections();
        try
        {
            if (reconnect) await source.ReconnectConnection(chosen.Host, CancellationToken.None);
            else await source.Retain(chosen.Host, retain: !disconnect, CancellationToken.None);
            if (closed || client != source) return;
            sessionSideNotice = $"已请求{action} · {chosen.Host}";
            _ = RefreshHostConnectionIndicators(source);
        }
        catch (ManagementResultUnknownException)
        {
            if (!closed && client == source) sessionSideNotice = $"{action}结果待确认；不会自动重发，请刷新核对 {chosen.Host} 的连接状态。";
        }
        catch (Exception ex)
        {
            if (!closed && client == source) sessionSideNotice = $"{action}失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            if (!closed && client == source)
            {
                changingConnectionHost = null;
                _ = LoadSessionSide();
                if (SessionSectionIndex == 3) PaintConnections();
            }
        }
    }

    private async Task RefreshHostConnectionIndicators(DaemonClient source)
    {
        try
        {
            var rows = await source.Connections(CancellationToken.None);
            if (closed || client != source || inventory is not { } snapshot) return;
            inventory = snapshot with { Connections = rows };
            RebuildList();
        }
        catch (Exception) { } // The visible diagnostics refresh independently and reports read errors.
    }
}
