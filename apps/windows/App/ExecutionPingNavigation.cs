using System;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class ExecutionWindow
{
    private readonly PingNavigationModel pingResults = new();
    private CancellationTokenSource? pingNavigation;
    private bool paintingPing;
    private int pingSelectionGeneration;

    internal void SelectPingTargetFromEntry(string alias)
    {
        if (closed || running != null || !PingTargets.Items.Contains(alias)) return;
        PingTargets.SelectedItems.Clear();
        PingTargets.SelectedItems.Add(alias);
    }

    private void PingTargetSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!ready || closed || refreshingHosts) return;
        pingSelectionGeneration++;
        pingNavigation?.Cancel();
        pingResults.Clear();
        PingStatus.Text = "";
        PaintPingRows();
    }

    private void PingFilterChanged(object sender, RoutedEventArgs e)
    {
        if (ready && !closed) PaintPingRows();
    }

    private void PingResultContainerChanging(ListViewBase sender, ContainerContentChangingEventArgs e)
    {
        if (e.InRecycleQueue || e.Item is not PingNavigationRow row) return;
        AutomationProperties.SetAutomationId(e.ItemContainer, $"PingResult:{row.Host}");
        AutomationProperties.SetName(e.ItemContainer, row.Label);
    }

    private void PingResultSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!ready || closed || paintingPing) return;
        pingSelectionGeneration++;
        pingNavigation?.Cancel();
        PaintPingControls(ModeTabs.SelectedIndex == 2);
    }

    private void PaintPingRows()
    {
        string? selected = (PingList.SelectedItem as PingNavigationRow)?.Host;
        var shown = pingResults.VisibleRows(PingProblemsOnly.IsChecked == true);
        paintingPing = true;
        PingList.ItemsSource = shown;
        PingList.SelectedItem = shown.FirstOrDefault(row => row.Host == selected);
        paintingPing = false;
        if (selected != null && PingList.SelectedItem == null)
        {
            pingSelectionGeneration++;
            pingNavigation?.Cancel();
        }
        PaintPingControls(ModeTabs.SelectedIndex == 2);
    }

    private void PaintPingControls(bool active)
    {
        bool idle = running == null && pingNavigation == null;
        bool action = active && idle && PingList.SelectedItem is PingNavigationRow row && pingResults.CanAct(row);
        RunPingButton.IsEnabled = active && idle && routeProxiesLoaded;
        CancelPingButton.IsEnabled = active && activeRunKind == "ping" && running?.IsCancellationRequested == false;
        PingTargets.IsEnabled = activeRunKind != "ping";
        RecheckPingButton.IsEnabled = LocatePingButton.IsEnabled = OpenPingTerminalButton.IsEnabled = action;
    }

    private static bool PingIdentityChanged(Exception error) =>
        error is DaemonInstanceChangedException or DaemonApiException { Code: "remote_instance_changed" } or
            HttpRequestException { StatusCode: HttpStatusCode.Conflict } and not DaemonApiException;

    private async void RunPing(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || pingNavigation != null || ModeTabs.SelectedIndex != 2) return;
        var targets = PingTargets.SelectedItems.OfType<string>().ToArray();
        if (targets.Length == 0) { PingStatus.Text = "请选择至少一台主机"; return; }
        await ProbePing(pingResults.Begin(targets, hosts, routeProxies, TimeoutSeconds()));
    }

    private async void RecheckPing(object sender, RoutedEventArgs e)
    {
        if (closed || running != null || pingNavigation != null || ModeTabs.SelectedIndex != 2 ||
            PingList.SelectedItem is not PingNavigationRow row || pingResults.Recheck(row) is not { } probe) return;
        await ProbePing(probe);
    }

    private void CancelPing(object sender, RoutedEventArgs e)
    {
        if (activeRunKind != "ping" || running == null) return;
        running.Cancel();
        CancelPingButton.IsEnabled = false;
    }

    private async Task ProbePing(PingProbe probe)
    {
        var owner = MainWindow.Active;
        using var cancel = running = new CancellationTokenSource();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancel.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(Math.Min(3600L, (probe.TimeoutSecs ?? 5) + 15L)));
        var ct = deadline.Token;
        activeRunKind = "ping";
        PingStatus.Text = probe.Hosts.Length == 1 ? $"正在探测 {probe.Hosts[0]}…" : "正在探测…";
        PaintPingRows();
        UpdateMode();

        bool Current() => !closed && ReferenceEquals(MainWindow.Active, owner) &&
            owner?.LocalEnvironmentSource == client && pingResults.IsPending(probe);

        try
        {
            if (!Current()) throw new DaemonInstanceChangedException();
            var instance = await client.PingInstance(ct, pingResults.Instance);
            if (!Current() || !pingResults.Bind(probe, instance)) throw new DaemonInstanceChangedException();
            var directory = await client.PingDirectory(instance, ct);
            ct.ThrowIfCancellationRequested();
            if (!Current()) throw new DaemonInstanceChangedException();
            pingResults.InvalidateRoutes(directory.Hosts, directory.Proxies);
            var selected = probe.Hosts.Select(pingResults.Row)
                .OfType<PingNavigationRow>().Where(row => row.Problem == null && row.Route != null).ToArray();
            if (selected.Length == 0)
            {
                PingStatus.Text = pingResults.Row(probe.Hosts[0])?.Problem ?? PingNavigationModel.RouteChanged;
                return;
            }

            var results = await client.Ping(selected.Select(row => row.Host).ToArray(), probe.TimeoutSecs,
                selected.Select(row => new ExpectedExecRoute(row.Route!.Profiles, row.Route.Proxies)).ToArray(),
                instance, ct);
            directory = await client.PingDirectory(instance, ct);
            ct.ThrowIfCancellationRequested();
            if (!Current()) throw new DaemonInstanceChangedException();
            pingResults.InvalidateRoutes(directory.Hosts, directory.Proxies);
            if (!pingResults.Complete(probe, results)) return;

            var rows = pingResults.Rows.ToArray();
            PingStatus.Text = $"{rows.Length} 台 · 可达 {rows.Count(row => row is { Problem: null, Result.Reachable: true })} · " +
                $"不可达 {rows.Count(row => row is { Problem: null, Result.Reachable: false })} · " +
                $"无有效结果 {rows.Count(row => row.Problem != null || row.Result == null)}";
        }
        catch (OperationCanceledException)
        {
            if (!closed) PingStatus.Text = cancel.IsCancellationRequested ? "已取消等待探测结果。" : "等待探测结果超时。";
        }
        catch (Exception error) when (PingIdentityChanged(error))
        {
            if (!closed)
            {
                pingResults.InvalidateInstance();
                PingStatus.Text = PingNavigationModel.InstanceChanged;
            }
        }
        catch (DaemonApiException error) when (error.Code is "route_changed" or "route_unavailable")
        {
            if (!closed)
            {
                foreach (string host in probe.Hosts) pingResults.Invalidate(host, PingNavigationModel.RouteChanged);
                PingStatus.Text = PingNavigationModel.RouteChanged;
            }
        }
        catch (Exception error)
        {
            if (!closed) PingStatus.Text = $"探测失败 · {SharedCoreModel.ErrorText(error)}";
        }
        finally
        {
            pingResults.End(probe);
            running = null;
            activeRunKind = null;
            if (!closed)
            {
                PaintPingRows();
                UpdateMode();
            }
        }
    }

    private async void LocatePingHost(object sender, RoutedEventArgs e) =>
        await NavigatePingResult(TopologyAction.Locate);

    private async void OpenPingTerminal(object sender, RoutedEventArgs e) =>
        await NavigatePingResult(TopologyAction.Terminal);

    private async Task NavigatePingResult(TopologyAction action)
    {
        if (closed || ModeTabs.SelectedIndex != 2 || running != null || pingNavigation != null ||
            PingList.SelectedItem is not PingNavigationRow { Route: { } route } row ||
            !pingResults.CanAct(row) || pingResults.Instance is not { } instance) return;
        if (MainWindow.Active is not { } owner || owner.LocalEnvironmentSource != client)
        {
            pingResults.InvalidateInstance();
            PingStatus.Text = PingNavigationModel.InstanceChanged;
            PaintPingRows();
            return;
        }

        using var cancel = pingNavigation = new CancellationTokenSource(TimeSpan.FromSeconds(20));
        int selection = pingSelectionGeneration;
        bool Current() => !closed && selection == pingSelectionGeneration && ModeTabs.SelectedIndex == 2 &&
            pingNavigation == cancel && ReferenceEquals(PingList.SelectedItem, row) &&
            pingResults.CanAct(row) && pingResults.Instance == instance;
        PaintPingControls(active: true);
        try
        {
            var directory = await client.PingDirectory(instance, cancel.Token);
            if (!Current()) return;
            if (!route.Matches(TopologyHostBinding.Capture(row.Host, directory.Hosts, directory.Proxies)))
            {
                pingResults.Invalidate(row.Host, PingNavigationModel.RouteChanged);
                PingStatus.Text = PingNavigationModel.RouteChanged;
                return;
            }
            var message = await owner.ApplyTopologyAction(client, route, action, Current, cancel.Token, instance);
            if (Current()) PingStatus.Text = message;
        }
        catch (Exception error) when (PingIdentityChanged(error))
        {
            if (Current())
            {
                pingResults.InvalidateInstance();
                PingStatus.Text = PingNavigationModel.InstanceChanged;
            }
        }
        catch (OperationCanceledException)
        {
            if (Current()) PingStatus.Text = "复核检查目标超时，请重试。";
        }
        catch (Exception error)
        {
            if (Current()) PingStatus.Text = $"无法使用检查结果 · {SharedCoreModel.ErrorText(error)}";
        }
        finally
        {
            pingNavigation = null;
            if (!closed) PaintPingRows();
        }
    }
}
