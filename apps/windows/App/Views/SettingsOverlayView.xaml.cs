using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative.Views;

public sealed partial class SettingsOverlayView : UserControl
{
    private MainWindow? owner;

    public SettingsOverlayView() => InitializeComponent();

    internal void Bind(MainWindow main) => owner = main;

    private void CloseSettingsClick(object sender, RoutedEventArgs e) => owner?.CloseSettingsClick(sender, e);
    private void RefreshManagement(object sender, RoutedEventArgs e) => owner?.RefreshManagement(sender, e);
    private void ImportNetcatty(object sender, RoutedEventArgs e) => owner?.ImportNetcatty(sender, e);
    private void ImportHosts(object sender, RoutedEventArgs e) => owner?.ImportHosts(sender, e);
    private void ShowCredentials(object sender, RoutedEventArgs e) => owner?.OpenCredentialsFromSettings(sender, e);
    private void ShowConfig(object sender, RoutedEventArgs e) => owner?.OpenSettings("config");
    private void ShowWebDav(object sender, RoutedEventArgs e) => owner?.OpenSettings("webdav");
    private void ShowProxies(object sender, RoutedEventArgs e) => owner?.OpenSettings("proxies");
    private void ShowTrust(object sender, RoutedEventArgs e) => owner?.OpenSettings("trust");
    private void ShowKeys(object sender, RoutedEventArgs e) => owner?.OpenSettings("keys");

    private void ConfigImportPathChanged(object sender, TextChangedEventArgs e) => owner?.ConfigImportPathChanged(sender, e);
    private void BrowseConfigImport(object sender, RoutedEventArgs e) => owner?.BrowseConfigImport(sender, e);
    private void PickConfigImport(object sender, RoutedEventArgs e) => owner?.PickConfigImport(sender, e);
    private void ExportConfigClick(object sender, RoutedEventArgs e) => owner?.ExportConfigClick(sender, e);
    private void ApplyConfigImport(object sender, RoutedEventArgs e) => owner?.ApplyConfigImport(sender, e);
    private void RefreshSshSync(object sender, RoutedEventArgs e) => owner?.RefreshSshSync(sender, e);
    private void ExportSshSync(object sender, RoutedEventArgs e) => owner?.ExportSshSync(sender, e);

    private void CreateConfigSnapshotClick(object sender, RoutedEventArgs e) => owner?.CreateConfigSnapshotClick(sender, e);
    private void RefreshSnapshotClick(object sender, RoutedEventArgs e) => owner?.RefreshSnapshotClick(sender, e);
    private void ConfigSnapshotSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.ConfigSnapshotSelectionChanged(sender, e);
    private void RestoreConfigSnapshotClick(object sender, RoutedEventArgs e) => owner?.RestoreConfigSnapshotClick(sender, e);
    private void DeleteConfigSnapshotClick(object sender, RoutedEventArgs e) => owner?.DeleteConfigSnapshotClick(sender, e);
    private void UndoLastSnapshotClick(object sender, RoutedEventArgs e) => owner?.UndoLastSnapshotClick(sender, e);
    private void ApplyConfigTemplateClick(object sender, RoutedEventArgs e) => owner?.ApplyConfigTemplateClick(sender, e);

    private void SaveAlgoClick(object sender, RoutedEventArgs e) => owner?.SaveAlgoClick(sender, e);
    private void ResetAlgoClick(object sender, RoutedEventArgs e) => owner?.ResetAlgoClick(sender, e);
    private void RefreshAlgoClick(object sender, RoutedEventArgs e) => owner?.RefreshAlgoClick(sender, e);

    private void AddRedactClick(object sender, RoutedEventArgs e) => owner?.AddRedactClick(sender, e);
    private void EditRedactClick(object sender, RoutedEventArgs e) => owner?.EditRedactClick(sender, e);
    private void DeleteRedactClick(object sender, RoutedEventArgs e) => owner?.DeleteRedactClick(sender, e);
    private void ResetRedactClick(object sender, RoutedEventArgs e) => owner?.ResetRedactClick(sender, e);
    private void RefreshRedactClick(object sender, RoutedEventArgs e) => owner?.RefreshRedactClick(sender, e);
    private void RedactSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.RedactSelectionChanged(sender, e);

    private void WebhookDraftChanged(object sender, RoutedEventArgs e) => owner?.WebhookDraftChanged(sender, e);
    private void SaveWebhookClick(object sender, RoutedEventArgs e) => owner?.SaveWebhookClick(sender, e);
    private void RefreshWebhookClick(object sender, RoutedEventArgs e) => owner?.RefreshWebhookClick(sender, e);
    private void TestWebhookClick(object sender, RoutedEventArgs e) => owner?.TestWebhookClick(sender, e);

    private void AddHighlightClick(object sender, RoutedEventArgs e) => owner?.AddHighlightClick(sender, e);
    private void EditHighlightClick(object sender, RoutedEventArgs e) => owner?.EditHighlightClick(sender, e);
    private void ToggleHighlightClick(object sender, RoutedEventArgs e) => owner?.ToggleHighlightClick(sender, e);
    private void DeleteHighlightClick(object sender, RoutedEventArgs e) => owner?.DeleteHighlightClick(sender, e);
    private void ResetHighlightClick(object sender, RoutedEventArgs e) => owner?.ResetHighlightClick(sender, e);
    private void RefreshHighlightClick(object sender, RoutedEventArgs e) => owner?.RefreshHighlightClick(sender, e);
    private void HighlightSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.HighlightSelectionChanged(sender, e);

    private void SaveWebDavClick(object sender, RoutedEventArgs e) => owner?.SaveWebDavClick(sender, e);
    private void RefreshWebDavClick(object sender, RoutedEventArgs e) => owner?.RefreshWebDavClick(sender, e);
    private void TestWebDavClick(object sender, RoutedEventArgs e) => owner?.TestWebDavClick(sender, e);
    private void PushWebDavClick(object sender, RoutedEventArgs e) => owner?.PushWebDavClick(sender, e);
    private void SyncWebDavClick(object sender, RoutedEventArgs e) => owner?.OpenWebDavQuickSync(legacy: true);
    private void OpenWebDavDatasetClick(object sender, RoutedEventArgs e) => owner?.OpenWebDavQuickSync(dataset: true);
    private void ImportWebDavDatasetClick(object sender, RoutedEventArgs e) => owner?.OpenDatasetFromLegacyDownload();
    private void PullWebDavClick(object sender, RoutedEventArgs e) => owner?.PullWebDavClick(sender, e);
    private void RestoreWebDavDownloadClick(object sender, RoutedEventArgs e) => owner?.RestoreWebDavDownloadClick(sender, e);
    private void RestoreWebDavLatestClick(object sender, RoutedEventArgs e) => owner?.RestoreWebDavLatestClick(sender, e);
}
