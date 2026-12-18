using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW15 / F40, F41. The activity page gains a "会话" section that observes the daemon's persistent
/// PTY sessions and resident shells. It is deliberately read-only by default: the tail is a
/// non-consuming GET, and closing a session is confirmed because it belongs to the daemon, not to
/// this window.
/// </summary>
public sealed partial class MainWindow
{
    private const int SessionPaneIndex = 3;

    private DaemonSession[] sessions = [];
    private ResidentSession[] residents = [];
    private SessionRead? sessionTail;
    private bool sessionBusy, sessionsUnavailable;
    private string? sessionNotice;
    private int sessionRead;

    private bool SessionCapable => client != null && !sessionsUnavailable;

    private void ResetSessions()
    {
        sessions = [];
        residents = [];
        sessionTail = null;
        sessionBusy = false;
        sessionsUnavailable = false;
        sessionNotice = null;
        sessionRead++;
        if (closed) return;
        SessionList.ItemsSource = null;
        ResidentList.ItemsSource = null;
        PaintSessions();
    }

    private void SessionPaneLoaded(object sender, RoutedEventArgs e) => PaintSessions();

    private void SessionSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        PaintSessions();
        if (SessionList.SelectedItem is DaemonSession chosen) _ = ReadSessionTail(chosen);
    }

    private void ResidentSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintSessions();

    /// <summary>Reads both session kinds. A daemon without the routes hides the section.</summary>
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

    /// <summary>
    /// Reads the tail without consuming it: the daemon's GET read reports the rolling buffer and
    /// counts no idle activity, so polling this cannot steal output from another client.
    /// </summary>
    private async Task ReadSessionTail(DaemonSession session)
    {
        if (client is not { } source) return;
        try
        {
            var read = await source.ReadSession(session.Id, CancellationToken.None);
            if (closed || client != source) return;
            sessionTail = read;
        }
        catch (Exception ex)
        {
            if (!closed) sessionNotice = $"读取尾部失败 · {ex.Message}";
        }
        PaintSessions();
    }

    private void PaintSessions()
    {
        if (SessionList == null) return;
        if (SessionList.ItemsSource is not DaemonSession[] current || !current.SequenceEqual(sessions))
        {
            var selected = (SessionList.SelectedItem as DaemonSession)?.Id;
            SessionList.ItemsSource = sessions.OrderByDescending(item => item.Alive)
                .ThenBy(item => item.Host, StringComparer.Ordinal).ToArray();
            if (selected != null) SessionList.SelectedItem = sessions.FirstOrDefault(item => item.Id == selected);
        }
        if (ResidentList.ItemsSource is not ResidentSession[] residentCurrent || !residentCurrent.SequenceEqual(residents))
        {
            var selected = (ResidentList.SelectedItem as ResidentSession)?.Id;
            ResidentList.ItemsSource = residents.OrderByDescending(item => item.Alive)
                .ThenBy(item => item.Host, StringComparer.Ordinal).ToArray();
            if (selected != null) ResidentList.SelectedItem = residents.FirstOrDefault(item => item.Id == selected);
        }
        bool ready = SessionCapable && !sessionBusy;
        SessionRefresh.IsEnabled = client != null && !sessionBusy;
        SessionClose.IsEnabled = ready && SessionList.SelectedItem is DaemonSession { Alive: true };
        ResidentClose.IsEnabled = ready && ResidentList.SelectedItem is ResidentSession { Alive: true };
        SessionStatus.Text = sessionNotice ?? (sessionsUnavailable ? "当前 daemon 没有会话接口" :
            sessions.Length == 0 && residents.Length == 0 ? "daemon 中没有持久会话或常驻 shell"
            : $"{sessions.Length} 个持久会话 · {residents.Length} 个常驻 shell");
        SessionTail.Text = sessionTail == null ? "选择上面的会话查看尾部输出"
            : $"{(sessionTail.Alive ? "存活" : "已退出")} · {sessionTail.State}\n\n{sessionTail.Output}";
        AutomationProperties.SetHelpText(SessionTail, SessionTail.Text);
    }

    private void RefreshSessions(object sender, RoutedEventArgs e)
    {
        if (client is { } source) _ = LoadSessions(source);
    }

    /// <summary>
    /// Closes a daemon session. The confirmation says it affects other clients, because the
    /// session belongs to the daemon and may be in use elsewhere.
    /// </summary>
    private async void CloseDaemonSession(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || sessionBusy || SessionList.SelectedItem is not DaemonSession chosen) return;
        sessionBusy = true;
        PaintSessions();
        try
        {
            await ConfirmManagement($"关闭会话 {chosen}？", "关闭",
                $"{chosen.Detail}\n该会话由 daemon 持有，其他客户端可能正在使用它。关闭后无法恢复。",
                async () =>
                {
                    await source.CloseSession(chosen.Id, CancellationToken.None);
                    sessionNotice = $"已关闭 {chosen}";
                    sessions = await source.Sessions(CancellationToken.None);
                    sessionTail = null;
                }, CancellationToken.None);
        }
        finally
        {
            sessionBusy = false;
            if (!closed) PaintSessions();
        }
    }

    private async void CloseResidentSession(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || sessionBusy || ResidentList.SelectedItem is not ResidentSession chosen) return;
        sessionBusy = true;
        PaintSessions();
        try
        {
            await ConfirmManagement($"关闭常驻 shell {chosen}？", "关闭",
                $"{chosen.Detail}\n常驻 shell 由 daemon 保持，关闭后其状态丢失。",
                async () =>
                {
                    await source.CloseResident(chosen.Id, CancellationToken.None);
                    sessionNotice = $"已关闭 {chosen}";
                    residents = await source.ResidentSessions(CancellationToken.None);
                }, CancellationToken.None);
        }
        finally
        {
            sessionBusy = false;
            if (!closed) PaintSessions();
        }
    }
}
