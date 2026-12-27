using System;
using System.Linq;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

/// <summary>
/// Entry points for the execution window (PW03). The window is a singleton owned by the app,
/// so a second request from the rail, the title menu, a host row or a terminal selection brings
/// the existing one forward instead of opening another that would compete for the same daemon.
/// </summary>
public sealed partial class MainWindow
{
    private LocalEnvironmentEditorWindow? localEnvironmentEditor;
    internal DaemonClient? LocalEnvironmentSource => !closed && !exiting && !closeDialog ? client : null;

    public void OpenLocalEnvironmentEditor()
    {
        if (closed || exiting || closeDialog) return;
        if (localEnvironmentEditor == null)
        {
            var window = new LocalEnvironmentEditorWindow(this);
            window.Closed += (_, _) => { if (localEnvironmentEditor == window) localEnvironmentEditor = null; };
            localEnvironmentEditor = window;
        }
        localEnvironmentEditor.Activate();
    }

    internal void RefreshExecutionEnvironments()
    {
        if (LocalEnvironmentSource is { } source) ExecutionWindow.Open?.RefreshEnvironments(source);
    }

    private bool ExecutionCapable => client != null && inventory != null;

    private void ShowExecution(object sender, RoutedEventArgs e) => ShowExecutionForHost(null);

    private void ShowExecutionForHost(HostEntry? host)
    {
        if (closed) return;
        if (client is not { } source || inventory is not { } snapshot)
        {
            if (!remotePage) Bytes.Text = "执行需要先连接本地 daemon";
            else HostManagementNotice.Text = "执行需要先连接本地 daemon";
            if (finding == null) _ = DiscoverHosts();
            return;
        }
        ExecutionWindow.Show(source, snapshot.Hosts, host?.Name);
    }

    /// <summary>The sidebar's selection, so the window opens on the host the user was looking at.</summary>
    private void ShowExecutionForSelectedHost(object sender, RoutedEventArgs e)
    {
        if (currentPane is { IsLocal: false } && TerminalPage.Visibility == Visibility.Visible)
        {
            Warn("使用登记服务命令面板打开该主机的执行工作台。");
            return;
        }
        // A terminal selection prefills the command; without one this is the host-only entry.
        string? selected = SelectionText();
        ShowExecutionForHost((HostList.SelectedItem as Item)?.Host ?? (currentPane is { IsLocal: true } pane ? pane.Host : null));
        if (selected is { Length: > 0 } && ExecutionWindow.Open is { } window) window.Prefill(selected);
    }

    /// <summary>
    /// A terminal selection prefills the command: the user pointed at text, so the window opens
    /// with it rather than making them retype it. Nothing is executed by this path.
    /// </summary>
    /// <summary>The selected terminal text, read the same way the copy command reads it.</summary>
    private string? SelectionText()
    {
        if (terminal == null || selection is not { } range) return null;
        try
        {
            return terminal.SelectScreen((ushort)(range.Start % columns), (uint)(range.Start / columns),
                (ushort)(range.End % columns), (uint)(range.End / columns));
        }
        catch (Exception) { return null; }
    }
}
