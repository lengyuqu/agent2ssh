using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.Windows.Storage.Pickers;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private bool paintingFiles;
    private TerminalPane? paintedFileTab;

    private bool filesOpen => ModePreferences.Shows(LayoutRegion.Files);

    private TerminalFileApi? FileApi(TerminalPane tab) =>
        !tab.Files.Closed && tab.Session.Writable && tab.Session.Id is Guid id && client == tab.Source &&
        tab.Source.Supports("sftp.terminal") ? new TerminalFileApi(tab.Source, id) : null;

    private void ToggleFiles(object sender, RoutedEventArgs e)
    {
        if (currentPane == null || remotePage) return;
        // The file panel is a layout region; its switch and this button share one preference.
        bool open = !ModePreferences.Shows(LayoutRegion.Files);
        ModePreferences[LayoutRegion.Files] = open ? RegionState.On : RegionState.Off;
        ApplyLayout();
        SaveLayout();
        SyncLayoutSwitches();
        if (!open) FocusTerminal();
    }

    private void SizeFilePanel()
    {
        if (FilesPanel == null || FilesPanel.Visibility != Visibility.Visible) return;
        // The stored ratio is the user's intent; a short window only compresses the
        // rendered height and never writes the compressed value back.
        double available = TerminalPage.ActualHeight;
        if (available <= 0) return;
        double wanted = available * ModePreferences.FileHeight;
        FilesPanel.Height = Math.Clamp(wanted, 135, Math.Max(135, available - 120));
    }

    private void SyncFiles()
    {
        if (closed) return;
        int transfers = Panes.Count(tab => tab.Files.Transfer != null);
        FilesToggle.IsEnabled = currentPane != null && !remotePage;
        FilesToggle.Content = transfers == 0 ? "文件" : $"文件 ({transfers})";
        // The transfer summary stays reachable after the panel or the strip collapses.
        if (ResidentTransfer != null && mode == LayoutMode.Focus)
        {
            ResidentTransfer.Text = transfers == 0 ? "" : $"传输 {transfers}";
            ResidentTransfer.Visibility = transfers == 0 ? Visibility.Collapsed : Visibility.Visible;
        }
        if (currentPane is not { } tab || remotePage || !filesOpen)
        {
            FilesPanel.Visibility = Visibility.Collapsed;
            paintedFileTab = null;
            return;
        }
        FilesPanel.Visibility = Visibility.Visible;
        SizeFilePanel();
        var api = FileApi(tab);
        var files = tab.Files;
        if (!files.Local.HasListing && files.Local.Reading == null && files.Local.Error == null)
            _ = ReadFiles(tab, files.Local, files.Local.Path);
        if (api != null && !files.Remote.HasListing && files.Remote.Reading == null && files.Remote.Error == null)
            _ = ReadFiles(tab, files.Remote, files.Remote.Path);
        PaintFiles(tab);
    }

    private bool FilesVisible(TerminalPane tab) =>
        !closed && !remotePage && filesOpen && currentPane == tab && FilesPanel.Visibility == Visibility.Visible;

    private async Task ReadFiles(TerminalPane tab, TerminalFileBrowser browser, string path)
    {
        var api = browser.Remote ? FileApi(tab) : null;
        if (tab.Files.Closed || (browser.Remote && api == null)) return;
        browser.Reading?.Cancel();
        using var reader = new CancellationTokenSource();
        browser.Reading = reader;
        browser.Draft = path;
        browser.Error = null;
        if (FilesVisible(tab)) PaintFiles(tab);
        try
        {
            var listing = await ListFiles(browser.Remote, path, api, reader.Token);
            if (reader.IsCancellationRequested || tab.Files.Closed) return;
            if (!StringComparer.Ordinal.Equals(browser.Path, listing.Path)) browser.Selection.Clear();
            browser.Path = browser.Draft = listing.Path;
            browser.Entries = listing.Entries;
            browser.Selection.IntersectWith(listing.Entries.Select(entry => entry.Name));
            browser.HasListing = true;
        }
        catch (Exception) when (reader.IsCancellationRequested) { }
        catch (Exception ex) { browser.Error = ex.Message; }
        finally
        {
            if (browser.Reading == reader)
            {
                browser.Reading = null;
                if (FilesVisible(tab)) PaintFiles(tab);
            }
        }
    }

    private static Task<TerminalFileListing> ListFiles(bool remote, string path, TerminalFileApi? api, CancellationToken ct) =>
        remote ? api!.List(path, ct) : Task.Run(() => WindowsTerminalFiles.List(path), ct);

    private void PaintFiles(TerminalPane tab)
    {
        if (!FilesVisible(tab)) return;
        var files = tab.Files;
        bool switched = paintedFileTab != tab;
        paintedFileTab = tab;
        paintingFiles = true;
        try
        {
            FileTarget.Text = $"文件 · {tab.Label} · {tab.Host.Address}";
            ToolTipService.SetToolTip(FileTarget, FileTarget.Text);
            FileFilter.Text = files.Filter;
            ShowHiddenFiles.IsChecked = files.ShowHidden;
            PaintBrowser(files, files.Local, FileLocalList, FileLocalPath, switched);
            PaintBrowser(files, files.Remote, FileRemoteList, FileRemotePath, switched);
        }
        finally { paintingFiles = false; }
        UpdateFileActions(tab);
    }

    private static void PaintBrowser(TerminalFileWorkspace files, TerminalFileBrowser browser,
        ListView list, TextBox path, bool switched)
    {
        if (path.Text != browser.Draft) path.Text = browser.Draft;
        var visible = browser.Entries.Where(item =>
                (files.ShowHidden || (!item.Hidden && !item.Name.StartsWith('.'))) &&
                item.Name.Contains(files.Filter, StringComparison.OrdinalIgnoreCase))
            .OrderByDescending(item => item.Directory).ThenBy(item => item.Name, StringComparer.OrdinalIgnoreCase)
            .ThenBy(item => item.Name, StringComparer.Ordinal).ToArray();
        if (!switched && list.ItemsSource is TerminalFileEntry[] current && current.SequenceEqual(visible)) return;
        list.ItemsSource = visible;
        foreach (var item in visible.Where(item => browser.Selection.Contains(item.Name))) list.SelectedItems.Add(item);
    }

    private static TerminalFileEntry[] SelectedFiles(ListView list) => list.SelectedItems.OfType<TerminalFileEntry>().ToArray();

    private void UpdateFileActions(TerminalPane tab)
    {
        var files = tab.Files;
        bool connected = FileApi(tab) != null;
        bool local = files.Local.Settled && !files.Working;
        bool remote = connected && files.Remote.Settled && !files.Working;
        int localCount = FileLocalList.SelectedItems.Count;
        int remoteCount = FileRemoteList.SelectedItems.Count;
        RemoteBrowserControls.IsHitTestVisible = connected;
        FileRemotePath.IsEnabled = FileRemoteUp.IsEnabled = FileRemoteGo.IsEnabled = connected;
        FileLocalNew.IsEnabled = local;
        FileRemoteNew.IsEnabled = remote;
        FileLocalRename.IsEnabled = local && localCount == 1;
        FileRemoteRename.IsEnabled = remote && remoteCount == 1;
        FileLocalDelete.IsEnabled = local && localCount > 0;
        FileRemoteDelete.IsEnabled = remote && remoteCount > 0;
        FileUpload.IsEnabled = local && remote && localCount > 0;
        FileDownload.IsEnabled = local && remote && remoteCount > 0;
        FileCancel.IsEnabled = files.Transfer is { Stop.IsCancellationRequested: false };
        // PW07: the continue button exists only when the daemon can resume and the failed job left
        // a resumable file; an older daemon hides it instead of failing on click.
        bool resumable = files.Pending != null && tab.Source.Supports("sftp.terminal.resume") && !files.Working;
        FileResume.Visibility = resumable ? Visibility.Visible : Visibility.Collapsed;
        InsertRemotePath.IsEnabled = connected && files.Remote.Settled && remoteCount == 1;
        SharedFilesButton.IsEnabled = !files.Working && client != null &&
            (client.Supports("sftp.batch") || client.Supports("sftp.managed_transfers"));
        // PW06: preview needs one regular file and, for the remote side, the daemon capability.
        bool previewable = files.Remote.Settled && remoteCount == 1 &&
            FileRemoteList.SelectedItem is TerminalFileEntry { Regular: true } &&
            tab.Source.Supports("sftp.terminal.read");
        bool localPreviewable = files.Local.Settled && localCount == 1 &&
            FileLocalList.SelectedItem is TerminalFileEntry { Regular: true };
        PreviewRemoteFile.IsEnabled = previewable || localPreviewable;
        UpdateTerminalDirectoryButton();
        FileStatus.Text = files.Status ?? files.Remote.Error ?? files.Local.Error ??
            (!tab.Source.Supports("sftp.terminal") ? "当前 daemon 未声明终端 SFTP 能力" :
                !connected ? "等待 SSH 终端连接" :
                files.Local.Reading != null || files.Remote.Reading != null ? "正在读取目录…" : "");
        ToolTipService.SetToolTip(FileStatus, FileStatus.Text);
    }

    private void UpdateTerminalDirectoryButton()
    {
        if (currentPane is { } tab && FilesVisible(tab))
            FileTerminalDirectory.IsEnabled = FileApi(tab) != null &&
                WindowsTerminalFiles.ShellDirectory(tab.Session.Vt.WorkingDirectory()) != null;
    }

    private void FilePathChanged(object sender, TextChangedEventArgs e)
    {
        if (paintingFiles || currentPane is not { } tab || !FilesVisible(tab) || sender is not TextBox input) return;
        tab.Files.Browser(Equals(input.Tag, "remote")).Draft = input.Text;
        UpdateFileActions(tab);
    }

    private void FileFilterChanged(object sender, RoutedEventArgs e)
    {
        if (paintingFiles || currentPane is not { } tab || !FilesVisible(tab)) return;
        tab.Files.Filter = FileFilter.Text;
        tab.Files.ShowHidden = ShowHiddenFiles.IsChecked == true;
        PaintFiles(tab);
    }

    private void FileSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (paintingFiles || currentPane is not { } tab || !FilesVisible(tab) || sender is not ListView list) return;
        var browser = tab.Files.Browser(Equals(list.Tag, "remote"));
        browser.Selection.Clear();
        browser.Selection.UnionWith(SelectedFiles(list).Select(item => item.Name));
        UpdateFileActions(tab);
    }

    private void FilePathKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Enter) return;
        e.Handled = true;
        FileGo(sender, e);
    }

    private void FileGo(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab) return;
        var browser = tab.Files.Browser(Equals((sender as FrameworkElement)?.Tag, "remote"));
        _ = ReadFiles(tab, browser, browser.Draft);
    }

    private void FileUp(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab) return;
        var browser = tab.Files.Browser(Equals((sender as FrameworkElement)?.Tag, "remote"));
        if (browser.HasListing) _ = ReadFiles(tab, browser, WindowsTerminalFiles.Parent(browser.Remote, browser.Path));
    }

    private void FileDoubleTap(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (currentPane is not { } tab || sender is not ListView { SelectedItem: TerminalFileEntry entry } list ||
            list.SelectedItems.Count != 1) return;
        // PW06: a directory still navigates; a regular file opens the read-only preview.
        if (entry.Regular) { _ = PreviewSelection(); return; }
        if (!entry.Directory) return;
        var browser = tab.Files.Browser(Equals(list.Tag, "remote"));
        if (!browser.Settled) return;
        try { _ = ReadFiles(tab, browser, WindowsTerminalFiles.Join(browser.Remote, browser.Path, entry.Name)); }
        catch (ArgumentException ex) { ReportFileStatus(tab, ex.Message); }
    }

    private async void BrowseLocalFiles(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab) return;
        try
        {
            var picker = new FolderPicker(AppWindow.Id);
            if (await picker.PickSingleFolderAsync() is { } result)
                await ReadFiles(tab, tab.Files.Local, result.Path);
        }
        catch (Exception ex) { ReportFileStatus(tab, ex.Message); }
    }

    private void OpenTerminalDirectory(object sender, RoutedEventArgs e)
    {
        if (currentPane is { } tab && FileApi(tab) != null &&
            WindowsTerminalFiles.ShellDirectory(tab.Session.Vt.WorkingDirectory()) is { } path)
            _ = ReadFiles(tab, tab.Files.Remote, path);
    }

    private void InsertFilePath(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || !tab.Session.Writable || composing ||
            !tab.Files.Remote.Settled || FileRemoteList.SelectedItem is not TerminalFileEntry item) return;
        try
        {
            string path = WindowsTerminalFiles.Join(true, tab.Files.Remote.Path, item.Name);
            if (WindowsTerminalFiles.ShellQuote(path) is { } safe)
            {
                FocusTerminal();
                CommitText();
                Capture("粘贴", Encoding.UTF8.GetBytes(safe));
            }
        }
        catch (ArgumentException ex) { ReportFileStatus(tab, ex.Message); }
    }

    private void ReportFileStatus(TerminalPane tab, string status)
    {
        tab.Files.Status = status;
        if (FilesVisible(tab)) UpdateFileActions(tab);
    }
}