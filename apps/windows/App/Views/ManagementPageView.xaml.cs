using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative.Views;

public sealed partial class ManagementPageView : UserControl
{
    private MainWindow? owner;
    public ManagementPageView() => InitializeComponent();

    private void OpenRegisteredSettingsClick(object sender, RoutedEventArgs e) => owner?.OpenRegisteredSettingsClick(sender, e);
    private void OpenOfflineDemo(object sender, RoutedEventArgs e) => owner?.OpenOfflineDemo(sender, e);

    internal void Bind(MainWindow main) => owner = main;

    private void ToggleLog(object sender, RoutedEventArgs args) => SetLogExpanded(DiagnosticExpandLog.IsChecked == true);

    internal void SetLogExpanded(bool expanded)
    {
        DiagnosticExpandLog.IsChecked = expanded;
        DiagnosticExpandLog.Content = expanded ? "还原概览" : "展开日志";
        DiagnosticSummary.Visibility = expanded ? Visibility.Collapsed : Visibility.Visible;
    }

    private void LayoutShortcuts(object sender, SizeChangedEventArgs args)
    {
        var grid = (Grid)sender;
        int columns = args.NewSize.Width >= 508 ? 2 : 1;
        int rows = (grid.Children.Count + columns - 1) / columns;
        while (grid.RowDefinitions.Count < rows)
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        while (grid.RowDefinitions.Count > rows) grid.RowDefinitions.RemoveAt(grid.RowDefinitions.Count - 1);
        grid.ColumnDefinitions[1].Width = columns == 1 ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        grid.ColumnSpacing = columns == 1 ? 0 : 20;
        for (int i = 0; i < grid.Children.Count; i++)
        {
            var cell = (Grid)grid.Children[i];
            Grid.SetRow(cell, i / columns);
            Grid.SetColumn(cell, i % columns);
        }
    }

    private void AgentSectionClick(object sender, RoutedEventArgs e)
    {
        if (sender is ToggleButton { Tag: string target }) owner?.AgentSectionClick(target);
    }

    private void AgentRefreshClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: string target }) owner?.AgentRefreshClick(target);
    }

    private void CopyAgentPrompt(object sender, RoutedEventArgs e) =>
        owner?.CopyAgentPrompt(sender is Button { Tag: "both" });

    private void ForgetAgentReport(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: IntegrationReport report }) owner?.ForgetAgentReport(report);
    }

    private void AgentMcpSearchChanged(object sender, TextChangedEventArgs e) => owner?.AgentMcpSearchChanged(sender, e);
    private void AgentMcpUndetectedClick(object sender, RoutedEventArgs e) => owner?.AgentMcpUndetectedClick(sender, e);
    private void AgentMcpSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.AgentMcpSelectionChanged(sender, e);
    private void AgentPaneLoaded(object sender, RoutedEventArgs e) => owner?.AgentPaneLoaded(sender, e);
    private void AgentSkillSearchChanged(object sender, TextChangedEventArgs e) => owner?.AgentSkillSearchChanged(sender, e);
    private void AgentSkillUndetectedClick(object sender, RoutedEventArgs e) => owner?.AgentSkillUndetectedClick(sender, e);
    private void AgentSkillSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.AgentSkillSelectionChanged(sender, e);
    private void ClearDiagnostics(object sender, RoutedEventArgs e) => owner?.ClearDiagnostics(sender, e);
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
    private void GenerateKey(object sender, RoutedEventArgs e) => owner?.GenerateKey(sender, e);
    private void HelpPaneLoaded(object sender, RoutedEventArgs e) => owner?.HelpPaneLoaded(sender, e);
    private void ImportKey(object sender, RoutedEventArgs e) => owner?.ImportKey(sender, e);
    private void ImportOpenSshTrust(object sender, RoutedEventArgs e) => owner?.ImportOpenSshTrust(sender, e);
    private void InsertSelectedSnippet(object sender, RoutedEventArgs e) => owner?.InsertSelectedSnippet(sender, e);
    private void InstallCli(object sender, RoutedEventArgs e) => owner?.InstallCli(sender, e);
    private void InstallMcp(object sender, RoutedEventArgs e) => owner?.InstallMcp(sender, e);
    private void InstallSkill(object sender, RoutedEventArgs e) => owner?.InstallSkill(sender, e);
    private void ManagementSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.ManagementSelectionChanged(sender, e);
    private void OpenConsole(object sender, RoutedEventArgs e) => owner?.OpenConsole(sender, e);
    private void RecordingPaneLoaded(object sender, RoutedEventArgs e) => owner?.RecordingPaneLoaded(sender, e);
    private void RecordingSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.RecordingSelectionChanged(sender, e);
    private void RediscoverDiagnostics(object sender, RoutedEventArgs e) => owner?.RediscoverDiagnostics(sender, e);
    private void RefreshDiagnostics(object sender, RoutedEventArgs e) => owner?.RefreshDiagnostics(sender, e);
    private void RefreshManagement(object sender, RoutedEventArgs e) => owner?.RefreshManagement(sender, e);
    private void RefreshRecordings(object sender, RoutedEventArgs e) => owner?.RefreshRecordings(sender, e);
    private void RemoveCli(object sender, RoutedEventArgs e) => owner?.RemoveCli(sender, e);
    private void RebindMcp(object sender, RoutedEventArgs e) => owner?.RebindMcp(sender, e);
    private void RemoveMcp(object sender, RoutedEventArgs e) => owner?.RemoveMcp(sender, e);
    private void RemoveSkill(object sender, RoutedEventArgs e) => owner?.RemoveSkill(sender, e);
    private void ReplayRecording(object sender, RoutedEventArgs e) => owner?.ReplayRecording(sender, e);
    private void RunRegisteredSnippet(object sender, RoutedEventArgs e) => owner?.RunRegisteredSnippet(sender, e);
    private void RunSelectedSnippet(object sender, RoutedEventArgs e) => owner?.RunSelectedSnippet(sender, e);
    private void ShowServiceMonitor(object sender, RoutedEventArgs e) => owner?.ShowServiceMonitor(sender, e);
    private void SnippetFilterChanged(object sender, TextChangedEventArgs e) => owner?.SnippetFilterChanged(sender, e);
    private void SnippetPaneLoaded(object sender, RoutedEventArgs e) => owner?.SnippetPaneLoaded(sender, e);
    private void SnippetSelectionChanged(object sender, SelectionChangedEventArgs e) => owner?.SnippetSelectionChanged(sender, e);
    private void StartDaemon(object sender, RoutedEventArgs e) => owner?.StartDaemon(sender, e);
    private void ToggleManagementReferences(object sender, RoutedEventArgs e) => owner?.ToggleManagementReferences(sender, e);
    private void ToggleRecording(object sender, RoutedEventArgs e) => owner?.ToggleRecording(sender, e);
}
