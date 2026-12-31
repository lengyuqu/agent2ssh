using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW15 / F40, F41. The activity page observes the daemon's two session kinds.
///
/// They are not symmetric, and the difference decides the whole design:
///  - <c>GET /sessions/{id}/read</c> <b>drains</b> the buffer (the daemon's own read takes the
///    pending bytes), so it is only called on an explicit click and the button says so;
///  - <c>GET /resident-sessions/{id}</c> consumes nothing, so that is what the detail pane polls.
///
/// A persistent session also carries no liveness flag on the wire, so this surface never claims
/// one is closed — it says the list is identity-only and offers an explicit read.
/// </summary>
public sealed partial class MainWindow
{
    private const int SessionPaneIndex = 3;

    private DaemonSession[] sessions = [];
    private ResidentSummary[] residents = [];
    private ResidentDetail? residentTail;
    private string? ptyReadOutput;
    private bool sessionBusy, sessionsUnavailable;
    private string? sessionNotice;
    private int sessionRead;
    private int residentRead;
    private DispatcherTimer? sessionClock;

    private bool SessionCapable => client != null && !sessionsUnavailable;

    private void ResetSessions()
    {
        sessions = [];
        residents = [];
        residentTail = null;
        ptyReadOutput = null;
        sessionBusy = false;
        sessionsUnavailable = false;
        sessionNotice = null;
        sessionRead++;
        sessionClock?.Stop();
        if (closed) return;
        SessionList.ItemsSource = null;
        ResidentList.ItemsSource = null;
        PaintSessions();
    }

    internal void SessionPaneLoaded(object sender, RoutedEventArgs e)
    {
        PaintSessions();
        if (SessionSectionIndex >= 2) _ = LoadSessionSide();
        // Only the resident detail is polled; the PTY read is destructive and stays manual.
        sessionClock ??= new DispatcherTimer { Interval = TimeSpan.FromSeconds(3) };
        sessionClock.Tick -= SessionTick;
        sessionClock.Tick += SessionTick;
        if (ReviewTabs.SelectedIndex == SessionPaneIndex) sessionClock.Start();
    }

    private void SessionTick(object? sender, object e)
    {
        if (closed || ReviewTabs.SelectedIndex != SessionPaneIndex) { sessionClock?.Stop(); return; }
        if (ResidentList.SelectedItem is ResidentSummary resident) _ = ReadResidentDetail(resident);
    }

    internal void SessionSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        // Selecting a persistent session must not read it: that read drains output another client
        // may still need. The pane shows an explicit hint instead.
        ptyReadOutput = null;
        PaintSessions();
    }

    internal void ResidentSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        PaintSessions();
        if (ResidentList.SelectedItem is ResidentSummary chosen) _ = ReadResidentDetail(chosen);
    }

    private async Task LoadSessions(DaemonClient source)
    {
        int request = ++sessionRead;
        try
        {
            var pty = await source.Sessions(CancellationToken.None);
            var resident = await source.ResidentSessions(CancellationToken.None);
            if (closed || client != source || request != sessionRead) return;
            sessionsUnavailable = false;
            sessions = pty;
            residents = resident;
            sessionNotice = null;
        }
        catch (System.Net.Http.HttpRequestException ex)
            when (ex.StatusCode == System.Net.HttpStatusCode.NotFound)
        {
            if (closed || client != source || request != sessionRead) return;
            sessionsUnavailable = true;
            sessions = [];
            residents = [];
            sessionNotice = "当前 daemon 没有会话接口";
        }
        catch (Exception ex)
        {
            if (closed || client != source || request != sessionRead) return;
            sessionNotice = $"读取会话失败 · {ex.Message}";
        }
        finally
        {
            if (!closed && client == source && request == sessionRead) PaintSessions();
        }
    }

    /// <summary>Non-consuming detail read for a resident shell; safe to repeat.</summary>
    private async Task ReadResidentDetail(ResidentSummary summary)
    {
        if (client is not { } source) return;
        int generation = ++residentRead;
        try
        {
            var detail = await source.ResidentDetail(summary.Id, CancellationToken.None);
            // A slow reply must not overwrite a session the user has since selected, nor one from
            // a daemon this window no longer talks to.
            if (closed || client != source || generation != residentRead) return;
            if (ResidentList.SelectedItem is not ResidentSummary current || current.Id != detail.Id) return;
            residentTail = detail;
        }
        catch (Exception ex)
        {
            if (!closed && generation == residentRead) sessionNotice = $"读取常驻输出失败 · {ex.Message}";
        }
        PaintSessions();
    }

    /// <summary>
    /// The one destructive read, behind an explicit click. The confirmation says it takes the
    /// buffered bytes, because another client's read would then find nothing.
    /// </summary>
    internal async void ReadPtyOnce(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || sessionBusy || SessionList.SelectedItem is not DaemonSession chosen) return;
        sessionBusy = true;
        PaintSessions();
        try
        {
            await ConfirmManagement($"读取 {chosen} 的缓冲输出？", "读取并清空",
                "这个接口会把缓冲里的字节取走：读完之后，其他客户端再读将看不到这些内容。"
                + "只有确实需要在这里查看时才读取。",
                async () =>
                {
                    var read = await source.ReadSessionOnce(chosen.Id, 2000, CancellationToken.None);
                    ptyReadOutput = read.Output;
                    sessionNotice = "已读取一次（缓冲已被取走）";
                }, CancellationToken.None);
        }
        finally
        {
            sessionBusy = false;
            if (!closed) PaintSessions();
        }
    }

    private void PaintSessions()
    {
        if (SessionList == null) return;
        if (SessionList.ItemsSource is not DaemonSession[] current || !current.SequenceEqual(sessions))
        {
            var selected = (SessionList.SelectedItem as DaemonSession)?.Id;
            SessionList.ItemsSource = sessions.OrderBy(item => item.Host, StringComparer.Ordinal).ToArray();
            if (selected != null) SessionList.SelectedItem = sessions.FirstOrDefault(item => item.Id == selected);
        }
        if (ResidentList.ItemsSource is not ResidentSummary[] residentCurrent || !residentCurrent.SequenceEqual(residents))
        {
            var selected = (ResidentList.SelectedItem as ResidentSummary)?.Id;
            ResidentList.ItemsSource = residents.OrderByDescending(item => item.Alive)
                .ThenBy(item => item.Host, StringComparer.Ordinal).ToArray();
            if (selected != null) ResidentList.SelectedItem = residents.FirstOrDefault(item => item.Id == selected);
        }
        bool ready = SessionCapable && !sessionBusy;
        SessionRefresh.IsEnabled = client != null && !sessionBusy;
        SessionReadOnce.IsEnabled = ready && SessionList.SelectedItem is DaemonSession;
        SessionClose.IsEnabled = ready && SessionList.SelectedItem is DaemonSession;
        ResidentClose.IsEnabled = ready && ResidentList.SelectedItem is ResidentSummary;
        ActivityPageViewHost.SessionTailFrame.Visibility = sessions.Length + residents.Length == 0
            ? Visibility.Collapsed : Visibility.Visible;
        SessionStatus.Text = sessionNotice ?? (sessionsUnavailable ? "当前 daemon 没有会话接口" :
            sessions.Length == 0 && residents.Length == 0 ? TailText()
            : $"{sessions.Length} 个持久会话 · {residents.Length} 个常驻 shell"
              + $"（存活 {residents.Count(item => item.Alive)}）");
        ActivityPageViewHost.SessionPickers.Visibility = sessions.Length + residents.Length == 0
            ? Visibility.Collapsed : Visibility.Visible;
        SessionReadOnce.Visibility = SessionClose.Visibility = sessions.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        ResidentClose.Visibility = residents.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        SessionTail.Text = TailText();
        AutomationProperties.SetHelpText(SessionTail, SessionTail.Text);
        PaintSessionSide();
    }

    /// <summary>The pane shows whichever selection exists, and says what a read would cost.</summary>
    private string TailText()
    {
        if (ResidentList?.SelectedItem is ResidentSummary resident)
        {
            if (residentTail == null || residentTail.Id != resident.Id) return "正在读取常驻输出…";
            string truncation = residentTail.Truncated ? $"（已截断，丢弃 {residentTail.DroppedBytes} 字节）" : "";
            return $"常驻 shell · {residentTail.Label} · {residentTail.State} · 空闲 {residentTail.IdleSecs}s{truncation}\n"
                 + "以下为滚动缓冲（读取不会取走内容，可反复刷新）\n\n" + residentTail.Output;
        }
        if (SessionList?.SelectedItem is DaemonSession session)
        {
            if (ptyReadOutput is { } output)
                return $"持久会话 · {session.Host} · 本次读取的内容（缓冲已取走）\n\n{output}";
            return $"持久会话 · {session.Host}\n"
                 + "持久会话没有非消费式读取接口：点击「读取一次」会取走缓冲，"
                 + "其他客户端此后读不到这些字节。";
        }
        if (client == null) return "连接本机服务后可查看会话。";
        if (sessions.Length + residents.Length == 0)
            return sessionNotice ?? "暂无会话。创建持久会话或常驻 Shell 后，点击刷新查看输出。";
        return "选择上面的会话查看内容";
    }

    internal void RefreshSessions(object sender, RoutedEventArgs e)
    {
        if (client is { } source)
        {
            if (SessionSectionIndex >= 2) _ = LoadSessionSide();
            else _ = LoadSessions(source);
        }
    }

    internal async void CloseDaemonSession(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || sessionBusy || SessionList.SelectedItem is not DaemonSession chosen) return;
        sessionBusy = true;
        PaintSessions();
        try
        {
            await ConfirmManagement($"关闭会话 {chosen}？", "关闭",
                $"{chosen.Host} · {chosen.Id}\n该会话由 daemon 持有，其他客户端可能正在使用。关闭会释放它占用的并发槽位。",
                async () =>
                {
                    await source.CloseSession(chosen.Id, CancellationToken.None);
                    sessionNotice = $"已关闭 {chosen}";
                    sessions = await source.Sessions(CancellationToken.None);
                    ptyReadOutput = null;
                }, CancellationToken.None);
        }
        finally
        {
            sessionBusy = false;
            if (!closed) PaintSessions();
        }
    }

    internal async void CloseResidentSession(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || sessionBusy || ResidentList.SelectedItem is not ResidentSummary chosen) return;
        sessionBusy = true;
        PaintSessions();
        try
        {
            await ConfirmManagement($"关闭常驻 shell {chosen.Label}？", "关闭",
                $"{chosen.Detail}\n常驻 shell 由 daemon 保持，关闭后其 shell 状态（工作目录、变量）丢失。",
                async () =>
                {
                    await source.CloseResident(chosen.Id, CancellationToken.None);
                    sessionNotice = $"已关闭 {chosen.Label}";
                    residents = await source.ResidentSessions(CancellationToken.None);
                    residentTail = null;
                }, CancellationToken.None);
        }
        finally
        {
            sessionBusy = false;
            if (!closed) PaintSessions();
        }
    }
}
