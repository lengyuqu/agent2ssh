using System;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed partial class RegisteredPaletteWindow
{
    private sealed record Destination(HostEntry Host, ExpectedExecRoute? Route)
    {
        public override string ToString() => $"{Host.Name} · {Host.Address}";
    }

    private readonly ListView hostRows = Id(new ListView
    {
        SelectionMode = ListViewSelectionMode.Single, MaxHeight = 136, Header = "匹配的登记主机"
    }, "Hosts");
    private readonly Button hostTerminal = Button("打开主机终端", "Terminal");
    private readonly Button locate = Button("定位主机", "Locate");
    private readonly Button hostFiles = Button("主机文件", "Files");
    private readonly TextBlock hostReason = Message("HostNotice");
    private readonly StackPanel hostPanel = new() { Spacing = 5, Visibility = Visibility.Collapsed };
    private (RegisteredPaletteScope Scope, Destination Row, bool Focus)? preparedHost;

    private void BindHostActions()
    {
        hostPanel.Children.Add(hostRows);
        hostPanel.Children.Add(Bar(hostTerminal, locate, hostFiles));
        hostPanel.Children.Add(hostReason);
        hostRows.SelectionChanged += (_, _) => PaintHostActions();
        Activated += (_, _) => PaintHostActions();
        hostTerminal.Click += async (_, _) => await VisitHost("terminal");
        locate.Click += async (_, _) => await VisitHost("ssh_list_hosts");
        hostFiles.Click += async (_, _) => await VisitHost("ssh_sftp_ls");
    }

    private void FindHosts()
    {
        var previous = (hostRows.SelectedItem as Destination)?.Host.Name;
        preparedHost = null;
        hostRows.ItemsSource = null;
        hostPanel.Visibility = Visibility.Collapsed;
        if (scope is not { } shown || input.Text.TrimStart().StartsWith('>')) return;
        var term = input.Text.Trim();
        var candidates = shown.Hosts.Where(h => !RegisteredManagementModel.LocalTarget(h.Name) &&
                (term.Length == 0 || h.Matches(term)))
            .OrderByDescending(h => h.Name == term)
            .ThenBy(h => h.Name, StringComparer.CurrentCultureIgnoreCase)
            .Select(h =>
            {
                try { return new Destination(h, shown.Route(h.Name)); }
                catch (InvalidDataException) { return new Destination(h, null); }
            }).ToArray();
        if (candidates.Length == 0) return;
        hostRows.ItemsSource = candidates;
        hostPanel.Visibility = Visibility.Visible;
        hostRows.SelectedItem = candidates.FirstOrDefault(item => item.Host.Name == term)
            ?? candidates.FirstOrDefault(item => item.Host.Name == previous) ?? candidates[0];
        PaintHostActions();
    }

    private void PaintHostActions()
    {
        if (closed) return;
        hostRows.IsEnabled = !Busy;
        preparedHost = null;
        hostReason.Text = "";
        hostTerminal.IsEnabled = locate.IsEnabled = hostFiles.IsEnabled = false;
        if (Busy || operation != null || scope is not { } bound || !NavigationCurrent(bound.Binding) ||
            hostRows.SelectedItem is not Destination selected) return;
        locate.IsEnabled = true;
        var route = selected.Route;
        bool focus = route != null && owner.HasRegisteredTerminal(bound.Binding, selected.Host, route);
        hostTerminal.Content = focus ? "聚焦主机终端" : "打开主机终端";
        var refusal = route == null ? "该主机缺少完整 SSH 路由。" : RegisteredTerminalTarget.Refusal(bound.Binding);
        hostReason.Text = refusal ?? "";
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(hostTerminal, hostReason.Text);
        hostTerminal.IsEnabled = refusal == null;
        hostFiles.IsEnabled = route != null && bound.NonFile && bound.Has("sftp.browser.attach");
        preparedHost = (bound, selected, focus);
    }

    private async Task VisitHost(string action)
    {
        if (Busy || preparedHost is not { } picked) return;
        var b = picked.Scope.Binding;
        var host = picked.Row.Host;
        bool Current() => NavigationCurrent(b) && scope == picked.Scope && ReferenceEquals(hostRows.SelectedItem, picked.Row);
        if (!Current()) { status.Text = RegisteredTerminalTarget.Changed; return; }
        busy = true;
        Paint();
        try
        {
            string? error;
            if (action == "terminal")
            {
                if (picked.Row.Route is not { } route) { status.Text = RegisteredTerminalTarget.Changed; return; }
                error = await owner.OpenRegisteredTerminal(b, host, route, picked.Focus, Current);
            }
            else
            {
                var args = action == "ssh_list_hosts" ? host.Name :
                    System.Text.Json.JsonSerializer.Serialize(new { host = host.Name, path = "." });
                error = await navigate(b, action, args);
            }
            if (Current()) status.Text = error ?? $"{b.Label} · {host.Name}";
        }
        catch (Exception ex) { if (!closed) status.Text = Failure(ex); }
        finally { busy = false; Paint(); }
    }
}

internal sealed partial class RegisteredConnectionsWindow
{
    private readonly Button terminal = Button("打开主机终端", "Terminal");
    private readonly Button files = Button("主机文件", "Files");
    private readonly TextBlock terminalNotice = Text("TerminalNotice");
    private bool openingHost, focusTerminal;

    private void PaintHostActions()
    {
        terminal.IsEnabled = files.IsEnabled = false;
        terminalNotice.Text = "";
        if (!Ready || Busy || loading || HasUnknown || snapshot == null || SelectedRow is not { } row) return;
        var target = snapshot.Binding;
        focusTerminal = row.Route != null && owner.HasRegisteredTerminal(target, row.Host, row.Route);
        terminal.Content = focusTerminal ? "聚焦主机终端" : "打开主机终端";
        string? refusal = row.Route == null ? "该主机缺少完整 SSH 路由。" : RegisteredTerminalTarget.Refusal(target);
        terminalNotice.Text = refusal ?? "";
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(terminal, terminalNotice.Text);
        terminal.IsEnabled = refusal == null;
        files.IsEnabled = row.Route != null && target.Peer.Capabilities?.Contains("sftp.browser.attach") == true;
    }

    private async Task VisitHost(bool openTerminal)
    {
        if (!Ready || Busy || loading || HasUnknown || snapshot is not { } directorySnapshot ||
            SelectedRow is not { Route: { } route } row) return;
        var b = directorySnapshot.Binding;
        bool Current() => Ready && snapshot == directorySnapshot && SelectedRow == row;
        var focus = focusTerminal;
        openingHost = true;
        Paint();
        try
        {
            var error = openTerminal
                ? await owner.OpenRegisteredTerminal(b, row.Host, route, focus, Current)
                : await owner.OpenRegisteredDirectoryFiles(b, row.Host, route, Current);
            if (Current()) SetText(result, error ?? $"已定位「{row.Host.Name}」。");
        }
        catch (Exception ex) { if (!closed) SetText(result, Failure(ex)); }
        finally { openingHost = false; Paint(); }
    }
}

public sealed partial class MainWindow
{
    internal Task<string?> OpenRegisteredDirectoryFiles(RegisteredConnectionBinding binding, HostEntry host,
        ExpectedExecRoute route, Func<bool> current) =>
        FilesWorkspace().OpenAsync(binding, "ssh_sftp_ls",
            System.Text.Json.JsonSerializer.Serialize(new { host = host.Name, path = "." }), route, current);
}
