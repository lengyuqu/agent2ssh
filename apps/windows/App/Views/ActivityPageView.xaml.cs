using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative.Views;

public sealed partial class ActivityPageView : UserControl
{
    private MainWindow? owner;

    public ActivityPageView()
    {
        InitializeComponent();
        TaskBatchResult.Visibility = Visibility.Collapsed;
        TaskBatchResult.TextChanged += (_, _) => TaskBatchResult.Visibility =
            string.IsNullOrWhiteSpace(TaskBatchResult.Text) ? Visibility.Collapsed : Visibility.Visible;
    }

    internal void Bind(MainWindow main) => owner = main;

    private void ActivityFilterChanged(object sender, RoutedEventArgs e) => owner?.ActivityFilterChanged(sender, e);
    private void AuditFilterChanged(object sender, RoutedEventArgs e) => owner?.AuditFilterChanged(sender, e);
    private void AuditResultChanged(object sender, SelectionChangedEventArgs e) => owner?.AuditResultChanged(sender, e);
    private void CancelAudit(object sender, RoutedEventArgs e) => owner?.CancelAudit(sender, e);
    private void CaptureContainerClick(object sender, RoutedEventArgs e) => owner?.CaptureContainerClick(sender, e);
    private void ClearTunnelHostFilter(object sender, RoutedEventArgs e) => owner?.ClearTunnelHostFilter(sender, e);
    private void ClearTunnelSelection(object sender, RoutedEventArgs e) => owner?.ClearTunnelSelection(sender, e);
    private void ClearTunnelTopologyScope(object sender, RoutedEventArgs e) => owner?.ClearTunnelTopologyScope(sender, e);
    private void CloseDaemonSession(object sender, RoutedEventArgs e) => owner?.CloseDaemonSession(sender, e);
    private void CloseOccupiedSession(object sender, RoutedEventArgs e) => owner?.CloseOccupiedSession(sender, e);
    private void CloseResidentSession(object sender, RoutedEventArgs e) => owner?.CloseResidentSession(sender, e);
    private void ConnectionSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.ConnectionSelectionChanged(sender, e);
    private void ContainerFilterChanged(object sender, RoutedEventArgs e) => owner?.ContainerFilterChanged(sender, e);
    private void ContainerIncludeStoppedChanged(object sender, RoutedEventArgs e) => owner?.ContainerIncludeStoppedChanged(sender, e);
    private void ContainerPaneLoaded(object sender, RoutedEventArgs e) => owner?.ContainerPaneLoaded(sender, e);
    private void ContainerSearchChanged(object sender, TextChangedEventArgs e) => owner?.ContainerSearchChanged(sender, e);
    private void ContainerSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.ContainerSelectionChanged(sender, e);
    private void ContainerServiceChanged(object sender, SelectionChangedEventArgs e) => owner?.ContainerServiceChanged(sender, e);
    private void ContainerStartRuntimeChanged(object sender, SelectionChangedEventArgs e) => owner?.ContainerStartRuntimeChanged(sender, e);
    private void CopyAuditSelection(object sender, RoutedEventArgs e) => owner?.CopyAuditSelection(sender, e);
    private void CopyContainerExecClick(object sender, RoutedEventArgs e) => owner?.CopyContainerExecClick(sender, e);
    private void CreateTunnel(object sender, RoutedEventArgs e) => owner?.CreateTunnel(sender, e);
    private void CreateTunnelBatch(object sender, RoutedEventArgs e) => owner?.CreateTunnelBatch(sender, e);
    private void DeleteTunnel(object sender, RoutedEventArgs e) => owner?.DeleteTunnel(sender, e);
    private void DisconnectConnectionClick(object sender, RoutedEventArgs e) => owner?.DisconnectConnectionClick(sender, e);
    private void DiscoverClick(object sender, RoutedEventArgs e) => owner?.DiscoverClick(sender, e);
    private void EditTunnel(object sender, RoutedEventArgs e) => owner?.EditTunnel(sender, e);
    private void ExportServerAudit(object sender, RoutedEventArgs e) => owner?.ExportServerAudit(sender, e);
    private void ExportVisibleAudit(object sender, RoutedEventArgs e) => owner?.ExportVisibleAudit(sender, e);
    private void JobsPaneLoaded(object sender, RoutedEventArgs e) => owner?.JobsPaneLoaded(sender, e);
    private void JobsSectionChanged(object sender, SelectionChangedEventArgs e) => owner?.JobsSectionChanged(sender, e);
    private void LocateTunnelHost(object sender, RoutedEventArgs e) => owner?.LocateTunnelHost(sender, e);
    private void LocateTypedEvent(object sender, RoutedEventArgs e) => owner?.LocateTypedEvent(sender, e);
    private void LookupTaskBatchClick(object sender, RoutedEventArgs e) => owner?.LookupTaskBatchClick(sender, e);
    private void NewManagedTransferClick(object sender, RoutedEventArgs e) => owner?.NewManagedTransferClick(sender, e);
    private void OpenActivityEventsClick(object sender, RoutedEventArgs e) => owner?.OpenActivityEventsClick(sender, e);
    private void OpenOverviewClick(object sender, RoutedEventArgs e) => owner?.OpenOverviewClick(sender, e);
    private void PauseTransferClick(object sender, RoutedEventArgs e) => owner?.PauseTransferClick(sender, e);
    private void PlaybookJobSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.PlaybookJobSelectionChanged(sender, e);
    private void ReadPtyOnce(object sender, RoutedEventArgs e) => owner?.ReadPtyOnce(sender, e);
    private void ReconnectConnectionClick(object sender, RoutedEventArgs e) => owner?.ReconnectConnectionClick(sender, e);
    private void RefreshAudit(object sender, RoutedEventArgs e) => owner?.RefreshAudit(sender, e);
    private void RefreshConsole(object sender, RoutedEventArgs e) => owner?.RefreshConsole(sender, e);
    private void RefreshContainerServicesClick(object sender, RoutedEventArgs e) => owner?.RefreshContainerServicesClick(sender, e);
    private void RefreshContainersClick(object sender, RoutedEventArgs e) => owner?.RefreshContainersClick(sender, e);
    private void RefreshSessions(object sender, RoutedEventArgs e) => owner?.RefreshSessions(sender, e);
    private void RefreshSharedJobsClick(object sender, RoutedEventArgs e) => owner?.RefreshSharedJobsClick(sender, e);
    private void ResidentSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.ResidentSelectionChanged(sender, e);
    private void ResumeTransferClick(object sender, RoutedEventArgs e) => owner?.ResumeTransferClick(sender, e);
    private void ReviewTabChanged(object sender, SelectionChangedEventArgs e) => owner?.ReviewTabChanged(sender, e);
    private void SaveCurrentTunnel(object sender, RoutedEventArgs e) => owner?.SaveCurrentTunnel(sender, e);
    private void SaveTunnelAutoStart(object sender, RoutedEventArgs e) => owner?.SaveTunnelAutoStart(sender, e);
    private void SelectAllTunnels(object sender, RoutedEventArgs e) => owner?.SelectAllTunnels(sender, e);
    private void SessionOccupancySelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.SessionOccupancySelectionChanged(sender, e);
    private void SessionPaneLoaded(object sender, RoutedEventArgs e) => owner?.SessionPaneLoaded(sender, e);
    private void SessionSectionChecked(object sender, RoutedEventArgs e) => owner?.SessionSectionChecked(sender, e);
    private void SessionSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.SessionSelectionChanged(sender, e);
    private void SharedTaskSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.SharedTaskSelectionChanged(sender, e);
    private void StartContainerServiceClick(object sender, RoutedEventArgs e) => owner?.StartContainerServiceClick(sender, e);
    private void StartTunnel(object sender, RoutedEventArgs e) => owner?.StartTunnel(sender, e);
    private void StopSharedTaskClick(object sender, RoutedEventArgs e) => owner?.StopSharedTaskClick(sender, e);
    private void StopTunnel(object sender, RoutedEventArgs e) => owner?.StopTunnel(sender, e);
    private void TaskBatchIdChanged(object sender, TextChangedEventArgs e) => owner?.TaskBatchIdChanged(sender, e);
    private void TransferTaskSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.TransferTaskSelectionChanged(sender, e);
    private void TunnelBatchAction(object sender, RoutedEventArgs e) => owner?.TunnelBatchAction(sender, e);
    private void TunnelHostFilterChanged(object sender, SelectionChangedEventArgs e) => owner?.TunnelHostFilterChanged(sender, e);
    private void TunnelPaneLoaded(object sender, RoutedEventArgs e) => owner?.TunnelPaneLoaded(sender, e);
    private void TunnelRowChanging(ListViewBase sender, ContainerContentChangingEventArgs args) => owner?.TunnelRowChanging(sender, args);
    private void TunnelSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.TunnelSelectionChanged(sender, e);
}
