using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private readonly OverviewRefreshGate overviewRefresh = new();
    private OverviewCards? overviewView;
    private bool overviewSelected;
    private Inventory? overviewInventory;
    private Retained[]? overviewConnections;
    private ForwardStatus[]? overviewForwards;
    private OverviewAuditSample? overviewAudit;
    private OverviewAuditWindow? overviewAuditWindow;
    private string? overviewAuditError, overviewConnectionError, overviewForwardError, overviewCredentialError;
    private DateTimeOffset? overviewReadAt;
    private int overviewTerminalCount;

    internal Action? OverviewTopologyRequested { get; set; }

    private void BindOverview()
    {
        overviewView = new OverviewCards(OpenOverviewDestination,
            () => UpdateOverview(force: true), () => OverviewTopologyRequested?.Invoke(), OpenServiceMonitor);
        OverviewHost.Child = overviewView;
        AppWindow.Changed += (_, _) => UpdateOverview();
        OverviewHost.Loaded += (_, _) => UpdateOverview();
        OverviewHost.Unloaded += (_, _) => overviewRefresh.SetScope(null);
    }

    internal void ShowOverview()
    {
        PopulateActivityFilters();
        PopulateAuditFilters();
        ReviewTabs.SelectedIndex = ActivityPaneIndex;
        SelectOverview(true);
        Page(ActivityPage);
        OverviewOpen.Focus(FocusState.Programmatic);
    }

    internal void OpenOverviewClick(object sender, RoutedEventArgs e) => SelectOverview(true);
    internal void OpenActivityEventsClick(object sender, RoutedEventArgs e) => SelectOverview(false);

    private void SelectOverview(bool selected)
    {
        overviewSelected = selected;
        OverviewOpen.IsChecked = selected;
        OverviewEvents.IsChecked = !selected;
        OverviewHost.Visibility = selected ? Visibility.Visible : Visibility.Collapsed;
        ActivityEventsFilter.Visibility = ActivityEventsScroll.Visibility = selected ? Visibility.Collapsed : Visibility.Visible;
        UpdateOverview();
    }

    private bool IsOverviewVisible => !closed && overviewSelected && OverviewHost.IsLoaded &&
        ActivityPage.Visibility == Visibility.Visible && ReviewTabs.SelectedIndex == ActivityPaneIndex &&
        Root.XamlRoot?.IsHostVisible == true && AppWindow.IsVisible &&
        AppWindow.Presenter is not OverlappedPresenter { State: OverlappedPresenterState.Minimized };

    private void UpdateOverview(bool force = false)
    {
        if (overviewView == null) return;
        bool visible = IsOverviewVisible;
        var connection = review;
        bool online = connection is { Unreachable: false };
        overviewRefresh.SetScope(visible && online ? connection : null);
        if (!visible) return;
        var now = DateTimeOffset.UtcNow;
        if (online && inventory != null)
        {
            overviewInventory = inventory;
            overviewTerminalCount = Panes.Count(pane => pane.Session.State is PtyState.Connected or PtyState.Streaming);
        }
        var onlineAt = connection?.LastReadAt ?? overviewReadAt;
        if (overviewReadAt > onlineAt) onlineAt = overviewReadAt;
        overviewView.ShowSnapshot(new(online ? now : onlineAt ?? now,
            connection?.Client.Pid, connection?.Client.DaemonVersion,
            online, finding != null && onlineAt == null, overviewRefresh.IsLoading, connection?.Live == true,
            connection?.Gap == true, onlineAt, overviewInventory, overviewConnections, overviewTerminalCount,
            overviewConnectionError, connection?.Snapshot, connection?.SnapshotError, overviewForwards, overviewForwardError,
            overviewAudit, overviewAuditWindow, overviewAuditError, connection?.Client.Supports("secrets.unlock") == true,
            credentials, overviewCredentialError), OverviewTopologyRequested != null);
        if (connection != null && overviewRefresh.Begin(now, force) is { } attempt)
            _ = ReadOverview(connection, attempt, now);
        else if (force && !online && finding == null)
            _ = DiscoverHosts(allowStart: false);
    }

    private void ResetOverview()
    {
        overviewRefresh.SetScope(null);
        overviewInventory = null;
        overviewConnections = null;
        overviewForwards = null;
        overviewAudit = null;
        overviewAuditWindow = null;
        overviewAuditError = overviewConnectionError = overviewForwardError = overviewCredentialError = null;
        overviewReadAt = null;
        overviewTerminalCount = 0;
    }

    private static async Task<(T? Value, string? Error)> ReadOverviewPart<T>(
        Func<CancellationToken, Task<T>> read, CancellationToken ct, string errorLabel) where T : class
    {
        try { return (await read(ct), null); }
        catch (Exception ex) when (!ct.IsCancellationRequested && !IdentityFailure(ex))
        {
            return (null, errorLabel);
        }
    }

    private async Task ReadOverview(ReviewConnection connection, OverviewRefreshGate.Attempt attempt, DateTimeOffset now)
    {
        using var lifetime = attempt;
        var source = connection.Client;
        var ct = attempt.Token;
        var window = OverviewAuditWindow.EndingAt(now);
        var initialCredential = credentials;
        overviewAuditWindow = window;
        overviewAuditError = null;
        UpdateOverview();
        try
        {
            var audit = ReadOverviewPart(async token => OverviewAuditSample.From(await source.Audit(window.Query, token), window),
                ct, "无法读取这段时间内的审计记录。");
            var connections = ReadOverviewPart(source.Connections, ct, "无法读取当前连接状态。");
            var forwards = source.Supports("forwards.stats")
                ? ReadOverviewPart(source.ForwardStats, ct, "无法读取隧道状态。")
                : Task.FromResult<(ForwardStatus[]?, string?)>((null, null));
            var credential = source.Supports("secrets.unlock")
                ? ReadOverviewPart(source.Credentials, ct, "无法确认凭据库状态。")
                : Task.FromResult<(CredentialStatus?, string?)>((null, null));
            await Task.WhenAll(audit, connections, forwards, credential);
            await source.Verify(ct);
            if (!IsOverviewVisible || !IsCurrentReview(connection) || !overviewRefresh.IsCurrent(attempt)) return;
            var auditResult = await audit;
            var connectionResult = await connections;
            var (tunnelResult, tunnelError) = await forwards;
            var (credentialResult, credentialError) = await credential;
            overviewAudit = auditResult.Value ?? overviewAudit;
            overviewConnections = connectionResult.Value ?? overviewConnections;
            overviewForwards = tunnelResult ?? overviewForwards;
            overviewAuditError = auditResult.Error;
            overviewConnectionError = connectionResult.Error;
            overviewForwardError = tunnelError;
            if (ReferenceEquals(initialCredential, credentials))
            {
                credentials = credentialResult ?? credentials;
                overviewCredentialError = credentialError;
            }
            overviewReadAt = DateTimeOffset.UtcNow;
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex))
        {
            if (IsOverviewVisible && overviewRefresh.IsCurrent(attempt)) RediscoverReview(connection);
        }
        catch (Exception)
        {
            if (IsCurrentReview(connection) && overviewRefresh.IsCurrent(attempt))
                overviewAuditError = "无法核对 daemon，本次读取未能确认。";
        }
        finally
        {
            if (overviewRefresh.IsCurrent(attempt))
            {
                overviewRefresh.Complete(attempt, DateTimeOffset.UtcNow);
                UpdateOverview();
            }
        }
    }

    private void OpenOverviewDestination(OverviewKind kind)
    {
        switch (kind)
        {
            case OverviewKind.Hosts:
                Page(TerminalPage);
                SetWorkspaceSidebar(LayoutRegion.Side, true);
                Search.Focus(FocusState.Programmatic);
                break;
            case OverviewKind.Approvals:
                SetWorkspaceSidebar(LayoutRegion.Review, true);
                ReviewCloseButton.Focus(FocusState.Programmatic);
                break;
            case OverviewKind.Anomalies:
            case OverviewKind.Executions:
                PopulateAuditFilters();
                ReviewTabs.SelectedIndex = AuditPaneIndex;
                AuditSearch.Focus(FocusState.Programmatic);
                break;
            case OverviewKind.Credentials:
            case OverviewKind.Daemon:
                ManagementTabs.SelectedItem = kind == OverviewKind.Credentials ? CredentialsPane : DiagnosticsPane;
                Page(ManagementPage);
                SyncManagementSectionPicker();
                if (client is { } source) _ = LoadManagement(source);
                break;
        }
    }
}
