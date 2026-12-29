using System;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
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
    private int executionEntryGeneration;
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

    private async void ShowExecutionForHost(HostEntry? host)
    {
        if (!TryExecutionDirectory(out var source, out var snapshot)) return;
        int generation = ++executionEntryGeneration;
        bool Current() => !closed && !exiting && !closeDialog && source == client && generation == executionEntryGeneration;
        if (host == null)
        {
            ExecutionWindow.Show(source, snapshot.Hosts);
            return;
        }

        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            var current = await ReadExecutionDirectory(source, timeout.Token);
            if (!Current()) return;
            var route = ExecutionModel.ResolveEntryRoute(host, null, current.Hosts, current.Proxies);
            await ExecutionWindow.OpenSshDraft(source, current.Hosts, current.Proxies, route, host.Name, originCurrent: Current);
        }
        catch (Exception ex)
        {
            if (!Current()) return;
            ReportExecutionEntry($"无法核对主机 {host.Name} · {ex.Message}");
            await ExecutionWindow.OpenSshDraft(source, snapshot.Hosts, null, null, host.Name, originCurrent: Current);
        }
    }

    private async void ShowExecutionForSelectedHost(object sender, RoutedEventArgs e)
    {
        if (!TryExecutionDirectory(out var source, out var snapshot)) return;
        int generation = ++executionEntryGeneration;
        var pane = TerminalPage.Visibility == Visibility.Visible ? currentPane : null;
        if (pane == null)
        {
            ExecutionWindow.Show(source, snapshot.Hosts);
            return;
        }

        bool Current() => !closed && !exiting && !closeDialog && source == client &&
            generation == executionEntryGeneration && pane == currentPane && TerminalPage.Visibility == Visibility.Visible;
        if (pane.Session.LocalEnvironmentId is { } id)
        {
            if (pane.Source != source || !pane.Session.Writable || pane.Session.Instance != source.DiscoveryInstanceId)
            {
                ReportExecutionEntry("原本机终端或服务已变化，请重新选择目标。");
                return;
            }
            var window = ExecutionWindow.Show(source, snapshot.Hosts);
            string? selected = SelectionText();
            if (!await window.PrefillTerminal(source, id, string.IsNullOrWhiteSpace(selected) ? null : selected,
                () => Current() && pane.Session.Writable) && Current())
                ReportExecutionEntry($"环境 {id} 已失效或原草稿仍在使用，未切换执行目标。");
            return;
        }
        if (pane.Host == null) return;
        if (pane.Source != source)
        {
            if (pane.IsLocal) await ExecutionWindow.OpenSshDraft(source, snapshot.Hosts, null, null, pane.Host.Name, originCurrent: Current);
            else ReportExecutionEntry(RegisteredTerminalTarget.Changed);
            return;
        }

        // Capture the selection and identity together before any asynchronous directory read.
        string? selection = SelectionText();
        string? command = string.IsNullOrWhiteSpace(selection) ? null : selection;
        if (pane.RegisteredTarget is { } registered)
        {
            string raw = command == null ? JsonSerializer.Serialize(new { host = registered.Host.Name }) :
                JsonSerializer.Serialize(new { host = registered.Host.Name, command });
            var message = await PaletteWorkspace().OpenOperationAsync(registered.Binding, "ssh_exec", raw, registered.Route, Current);
            if (Current() && message != null) ReportExecutionEntry(message);
            return;
        }

        if (pane.ExecutionRoute is not { } bound)
        {
            await ExecutionWindow.OpenSshDraft(source, snapshot.Hosts, null, null, pane.Host.Name, originCurrent: Current);
            return;
        }

        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
            var current = await ReadExecutionDirectory(source, timeout.Token);
            if (!Current()) return;
            var route = ExecutionModel.ResolveEntryRoute(pane.Host, bound, current.Hosts, current.Proxies);
            await ExecutionWindow.OpenSshDraft(source, current.Hosts, current.Proxies, route, pane.Host.Name, command, Current);
        }
        catch (Exception ex)
        {
            if (!Current()) return;
            ReportExecutionEntry($"无法核对终端目标 {pane.Host.Name} · {ex.Message}");
            await ExecutionWindow.OpenSshDraft(source, snapshot.Hosts, null, null, pane.Host.Name, originCurrent: Current);
        }
    }

    private static async Task<(HostEntry[] Hosts, HostProxy[] Proxies)> ReadExecutionDirectory(DaemonClient source,
        CancellationToken ct)
    {
        await source.Verify(ct);
        var hosts = source.Hosts(ct);
        var proxies = source.Proxies(ct);
        await Task.WhenAll(hosts, proxies);
        return (await hosts, await proxies);
    }

    private bool TryExecutionDirectory(out DaemonClient source, out Inventory snapshot)
    {
        source = client!;
        snapshot = inventory!;
        if (closed || exiting || closeDialog) return false;
        if (source != null && snapshot != null) return true;
        ReportExecutionEntry("执行需要先连接本地 daemon");
        if (finding == null) _ = DiscoverHosts();
        return false;
    }

    private void ReportExecutionEntry(string message)
    {
        if (TerminalPage.Visibility == Visibility.Visible) Warn(message);
        else HostManagementNotice.Text = message;
    }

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
