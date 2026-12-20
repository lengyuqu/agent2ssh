using System;
using System.Linq;
using Microsoft.UI.Xaml;


namespace Agent2SSHNative;

/// <summary>PW14: the toolbar launcher. The window is a singleton, so a second click focuses it.</summary>
public sealed partial class MainWindow
{
    private void OpenPlaybooks(object sender, RoutedEventArgs e)
    {
        if (closed) return;
        if (client is not { } source)
        {
            // The button is reachable before the daemon connection exists, so say why nothing
            // opened instead of returning silently.
            Bytes.Text = "尚未连接本地 daemon，无法读取 Playbook";
            return;
        }
        var hosts = inventory?.Hosts.Select(host => host.Name).ToArray() ?? [];
        try
        {
            PlaybooksWindow.Show(source, hosts);
        }
        catch (Exception error)
        {
            // A window that cannot be built must say so instead of appearing to do nothing.
            if (!closed) Bytes.Text = $"无法打开 Playbook 窗口 · {error.Message}";
        }
    }
}
