using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative.Views;

public sealed partial class ManagementPageView : UserControl
{
    private MainWindow? owner;
    private FrameworkElement? pivotHeader;

    public ManagementPageView()
    {
        InitializeComponent();
        ManagementTabs.Loaded += (_, _) =>
        {
            pivotHeader = FindHeader(ManagementTabs);
            AdaptNavigation();
        };
        SizeChanged += (_, _) => AdaptNavigation();
    }

    // Hide only the header of the native Pivot. Its lazy items, editors and
    // selection stay alive when the host or approval sidebar changes the width.
    private void AdaptNavigation()
    {
        if (!ManagementTabs.IsLoaded || ActualWidth <= 0) return;
        var header = pivotHeader ??= FindHeader(ManagementTabs);
        bool compact = ActualWidth < 830;
        bool toPicker = compact && ManagementTabs.FocusState != FocusState.Unfocused;
        bool toTabs = !compact && ManagementSectionPicker.FocusState != FocusState.Unfocused;
        ManagementShortcuts.Visibility = ActualWidth >= 550 ? Visibility.Visible : Visibility.Collapsed;
        ManagementSectionPicker.Visibility = compact ? Visibility.Visible : Visibility.Collapsed;
        if (header != null)
        {
            header.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
            // The previous/next buttons also participate in measuring this row.
            if (VisualTreeHelper.GetParent(header) is Grid { Name: "PivotLayoutElement" } grid &&
                grid.RowDefinitions.Count > 0)
                grid.RowDefinitions[0].Height = compact ? new GridLength(0) : GridLength.Auto;
        }
        if (toPicker) ManagementSectionPicker.Focus(FocusState.Programmatic);
        if (toTabs) ManagementTabs.Focus(FocusState.Programmatic);
    }

    private static FrameworkElement? FindHeader(DependencyObject root)
    {
        for (int i = 0; i < VisualTreeHelper.GetChildrenCount(root); ++i)
        {
            var child = VisualTreeHelper.GetChild(root, i);
            if (child is FrameworkElement { Name: "HeaderClipper" } header) return header;
            if (child is not ItemsPresenter && FindHeader(child) is { } found) return found;
        }
        return null;
    }

    private void OpenOfflineDemo(object sender, RoutedEventArgs e) => owner?.OpenOfflineDemo(sender, e);

    internal void Bind(MainWindow main) => owner = main;

    private void AgentSectionClick(object sender, RoutedEventArgs e)
    {
        if (sender is ToggleButton { Tag: string target }) owner?.AgentSectionClick(target);
    }

    private void AgentRefreshClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string target }) owner?.AgentRefreshClick(target);
    }

    private void AgentMcpSearchChanged(object sender, TextChangedEventArgs e) => owner?.AgentMcpSearchChanged(sender, e);
    private void AgentMcpUndetectedClick(object sender, RoutedEventArgs e) => owner?.AgentMcpUndetectedClick(sender, e);
    private void AgentMcpSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.AgentMcpSelectionChanged(sender, e);
    private void AgentPaneLoaded(object sender, RoutedEventArgs e) => owner?.AgentPaneLoaded(sender, e);
    private void AgentSkillSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.AgentSkillSelectionChanged(sender, e);
    private void AnswerAuthentication(object sender, RoutedEventArgs e) => owner?.AnswerAuthentication(sender, e);
    private void ClearDiagnostics(object sender, RoutedEventArgs e) => owner?.ClearDiagnostics(sender, e);
    private void ClearPassphrases(object sender, RoutedEventArgs e) => owner?.ClearPassphrases(sender, e);
    private void CopyMcpCommandClick(object sender, RoutedEventArgs e) => owner?.CopyMcpCommandClick(sender, e);
    private void CreateGroup(object sender, RoutedEventArgs e) => owner?.CreateGroup(sender, e);
    private void CreateProxy(object sender, RoutedEventArgs e) => owner?.CreateProxy(sender, e);
    private void CreateSnippet(object sender, RoutedEventArgs e) => owner?.CreateSnippet(sender, e);
    private void DeleteGroup(object sender, RoutedEventArgs e) => owner?.DeleteGroup(sender, e);
    private void DeleteKey(object sender, RoutedEventArgs e) => owner?.DeleteKey(sender, e);
    private void DeleteProxy(object sender, RoutedEventArgs e) => owner?.DeleteProxy(sender, e);
    private void DeleteRecording(object sender, RoutedEventArgs e) => owner?.DeleteRecording(sender, e);
    private void DeleteSnippet(object sender, RoutedEventArgs e) => owner?.DeleteSnippet(sender, e);
    private void DiagnosticsPaneLoaded(object sender, RoutedEventArgs e) => owner?.DiagnosticsPaneLoaded(sender, e);
    private void EditGroup(object sender, RoutedEventArgs e) => owner?.EditGroup(sender, e);
    private void EditProxy(object sender, RoutedEventArgs e) => owner?.EditProxy(sender, e);
    private void EditSnippet(object sender, RoutedEventArgs e) => owner?.EditSnippet(sender, e);
    private void ExportDiagnostics(object sender, RoutedEventArgs e) => owner?.ExportDiagnostics(sender, e);
    private void ForgetOpenSshTrust(object sender, RoutedEventArgs e) => owner?.ForgetOpenSshTrust(sender, e);
    private void ForgetPassphrase(object sender, RoutedEventArgs e) => owner?.ForgetPassphrase(sender, e);
    private void GenerateKey(object sender, RoutedEventArgs e) => owner?.GenerateKey(sender, e);
    private void HelpPaneLoaded(object sender, RoutedEventArgs e) => owner?.HelpPaneLoaded(sender, e);
    private void ImportKey(object sender, RoutedEventArgs e) => owner?.ImportKey(sender, e);
    private void ImportOpenSshTrust(object sender, RoutedEventArgs e) => owner?.ImportOpenSshTrust(sender, e);
    private void InsertSelectedSnippet(object sender, RoutedEventArgs e) => owner?.InsertSelectedSnippet(sender, e);
    private void InstallCli(object sender, RoutedEventArgs e) => owner?.InstallCli(sender, e);
    private void InstallMcp(object sender, RoutedEventArgs e) => owner?.InstallMcp(sender, e);
    private void InstallSkill(object sender, RoutedEventArgs e) => owner?.InstallSkill(sender, e);
    private void ManagementSectionPickerChanged(object sender, SelectionChangedEventArgs e) => owner?.ManagementSectionPickerChanged(sender, e);
    private void ManagementSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.ManagementSelectionChanged(sender, e);
    private void ManagementTabChanged(object sender, SelectionChangedEventArgs e) => owner?.ManagementTabChanged(sender, e);
    private void OpenConsole(object sender, RoutedEventArgs e) => owner?.OpenConsole(sender, e);
    private void OpenIndependentFilesClick(object sender, RoutedEventArgs e) => owner?.OpenIndependentFilesClick(sender, e);
    private void OpenSettingsClick(object sender, RoutedEventArgs e) => owner?.OpenSettingsClick(sender, e);
    private void RecordingPaneLoaded(object sender, RoutedEventArgs e) => owner?.RecordingPaneLoaded(sender, e);
    private void RecordingSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.RecordingSelectionChanged(sender, e);
    private void RediscoverDiagnostics(object sender, RoutedEventArgs e) => owner?.RediscoverDiagnostics(sender, e);
    private void RefreshDiagnostics(object sender, RoutedEventArgs e) => owner?.RefreshDiagnostics(sender, e);
    private void RefreshManagement(object sender, RoutedEventArgs e) => owner?.RefreshManagement(sender, e);
    private void RefreshRecordings(object sender, RoutedEventArgs e) => owner?.RefreshRecordings(sender, e);
    private void RememberPassphrase(object sender, RoutedEventArgs e) => owner?.RememberPassphrase(sender, e);
    private void RemoveCli(object sender, RoutedEventArgs e) => owner?.RemoveCli(sender, e);
    private void RebindMcp(object sender, RoutedEventArgs e) => owner?.RebindMcp(sender, e);
    private void RemoveMcp(object sender, RoutedEventArgs e) => owner?.RemoveMcp(sender, e);
    private void RemoveSkill(object sender, RoutedEventArgs e) => owner?.RemoveSkill(sender, e);
    private void ReplayRecording(object sender, RoutedEventArgs e) => owner?.ReplayRecording(sender, e);
    private void RotatePassword(object sender, RoutedEventArgs e) => owner?.RotatePassword(sender, e);
    private void RunRegisteredSnippet(object sender, RoutedEventArgs e) => owner?.RunRegisteredSnippet(sender, e);
    private void RunSelectedSnippet(object sender, RoutedEventArgs e) => owner?.RunSelectedSnippet(sender, e);
    private void ShowServiceMonitor(object sender, RoutedEventArgs e) => owner?.ShowServiceMonitor(sender, e);
    private void SnippetFilterChanged(object sender, TextChangedEventArgs e) => owner?.SnippetFilterChanged(sender, e);
    private void SnippetPaneLoaded(object sender, RoutedEventArgs e) => owner?.SnippetPaneLoaded(sender, e);
    private void SnippetSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.SnippetSelectionChanged(sender, e);
    private void StartDaemon(object sender, RoutedEventArgs e) => owner?.StartDaemon(sender, e);
    private void ToggleManagementReferences(object sender, RoutedEventArgs e) => owner?.ToggleManagementReferences(sender, e);
    private void ToggleRecording(object sender, RoutedEventArgs e) => owner?.ToggleRecording(sender, e);
    private void UnlockVault(object sender, RoutedEventArgs e) => owner?.UnlockVault(sender, e);
}
