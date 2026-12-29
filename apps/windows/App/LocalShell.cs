using System;
using System.Linq;
using System.Threading;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private const string LocalShellNotice = "命令在本机运行，识别出的命令可能需要审批";
    private bool localShellSelected;

    private void BindLocalShell()
    {
        BindEnvironmentPicker();
        var row = HostSidebarViewHost.LocalShellRow;
        row.Click += (_, _) =>
        {
            if (batchMode) return;
            HostList.SelectedItem = null;
            browsedHost = null;
            localShellSelected = true;
            UpdateOpenHost();
            HostManagementNotice.Text = LocalShellHint();
        };
        row.AddHandler(UIElement.DoubleTappedEvent, new DoubleTappedEventHandler((_, e) =>
        {
            e.Handled = true;
            if (!batchMode) OpenLocalShell(false);
        }), true);
        row.PreviewKeyDown += (_, e) =>
        {
            if (e.Key != VirtualKey.Enter || batchMode) return;
            e.Handled = true;
            if (!e.KeyStatus.WasKeyDown) OpenLocalShell(false);
        };
    }

    private string LocalShellHint() => client == null ? "请先连接本机 daemon。" :
        !client.Supports("terminal.local") || client.DiscoveryInstanceId == null ? DaemonClient.LocalUnsupported :
        !CanOpenNewTerminal() ? "本机服务尚未就绪或执行已暂停。" : LocalShellNotice;

    private void SyncLocalShellRow()
    {
        var row = HostSidebarViewHost.LocalShellRow;
        if (HostList.SelectedItem is Item || batchMode) localShellSelected = false;
        row.IsEnabled = !batchMode;
        SyncEnvironmentPicker();
        row.IsChecked = localShellSelected;
        string hint = LocalShellHint();
        ToolTipService.SetToolTip(row, hint);
        AutomationProperties.SetHelpText(row, hint);
        if (!localShellSelected) return;
        OpenHost.Content = "打开本机";
        OpenHost.IsEnabled = true;
        OpenHostNewTab.IsEnabled = CanOpenNewTerminal();
        OpenHostSplit.IsEnabled = CanOpenNewTerminal() && currentPane is { IsLocal: true };
    }

    private void OpenLocalShell(bool alwaysNew, TerminalPane? split = null, bool right = false, string id = "local")
    {
        if (closed || exiting || closeDialog) return;
        if (split != null && (split != currentPane || !split.IsLocal || split.Source != client)) return;
        if (client is not { } source || !source.Supports("terminal.local") ||
            source.DiscoveryInstanceId == null || !CanOpenNewTerminal())
        {
            HostManagementNotice.Text = WorkspaceHostNotice.Text = LocalShellHint();
            SetStatusMessage(LocalShellHint());
            return;
        }
        if (id != "local" && (!source.Supports(DaemonClient.NamedTerminalCapability) || !LocalTerminalCatalog.IsNamedId(id)))
        {
            SetStatusMessage(DaemonClient.NamedTerminalUnsupported);
            return;
        }
        if (!alwaysNew && Panes.Where(p => p.IsShell && p.Session.Alias == id && p.CanReturn && p.Source == source &&
            p.Session.Instance == source.DiscoveryInstanceId).MaxBy(p => p.LastActive) is { } existing)
        {
            SelectTerminalTab(existing);
            return;
        }
        try { MountTerminalPane(source, null, split, right, localEnvironment: id); }
        catch (Exception error) { SetStatusMessage(error.Message); }
    }

    private async void ReplayPane(TerminalPane pane)
    {
        if (pane.Session.RecordingId is not Guid id || !pane.IsLocal || client != pane.Source) return;
        try
        {
            using var budget = new CancellationTokenSource(TimeSpan.FromSeconds(20));
            await pane.Source.VerifyTerminalWorkspace(budget.Token);
            var content = await pane.Source.Recording(id, budget.Token);
            if (closed || pane.Source != client || !Panes.Contains(pane) || pane.Group.Active != pane) return;
            if (content.Info.Id != id || content.Info.Host != pane.Session.Alias)
                throw new InvalidOperationException("录屏标识或目标已变化");
            new RecordingWindow(content.Info, content.Content).Activate();
        }
        catch (Exception e) { if (!closed && Panes.Contains(pane)) WarnTab(pane, $"打开回放失败 · {e.Message}"); }
    }
}
