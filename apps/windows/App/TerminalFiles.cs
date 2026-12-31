using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.Windows.Storage.Pickers;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private bool paintingFiles;
    private TerminalPane? paintedFileTab;
    private long filePanelRevision;
    private string[] paintedQueue = [];
    private string[] paintedQueueDetails = [];

    private bool filesOpen => ModePreferences.Shows(LayoutRegion.Files);
    private bool filesShown => filesOpen || overlay.Region == LayoutRegion.Files;

    private TerminalFileApi? FileApi(TerminalPane tab) =>
        tab.IsLocal && !tab.IsShell && !tab.Files.Closed && tab.Session.Writable && tab.Session.Id is Guid id && client == tab.Source &&
        tab.Source.Supports("sftp.terminal") ? new TerminalFileApi(tab.Source, id) : null;

    private FileTransferBinding? CurrentFileBinding(TerminalPane tab) =>
        FileApi(tab) != null && tab.Session.Id is Guid id
            ? new FileTransferBinding(tab.ViewId, id, tab.Session.Alias, tab.Source.Endpoint.ToString(), tab.Source.Pid)
            : null;

    /// <summary>True only while the exact pane, terminal attachment and daemon instance the
    /// batch was frozen on are still alive. Switching tabs, splits or hosts leaves it true for
    /// the originating pane; a reconnected or replaced terminal makes it false.</summary>
    private bool BindingAlive(TerminalPane tab, TransferTask task)
    {
        return CurrentFileBinding(tab) is { } binding && task.Binding.Matches(binding);
    }

    internal async void ToggleFiles(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } pane || remotePage) return;
        if (pane.RegisteredTarget is { } registered)
        {
            try
            {
                if (!IsCurrentRegisteredPane(pane) || !MayOpenServiceTools) return;
                string arguments = JsonSerializer.Serialize(new { host = registered.Host.Name });
                string? error = await FilesWorkspace().OpenAsync(registered.Binding, "ssh_sftp_ls", arguments,
                    registered.Route, () => IsCurrentRegisteredPane(pane) && !remotePage);
                if (error != null && IsCurrentRegisteredPane(pane)) WarnTab(pane, error);
            }
            catch (Exception error)
            {
                if (IsCurrentRegisteredPane(pane)) WarnTab(pane, RegisteredTerminalError(error));
            }
            return;
        }
        // The file panel is a layout region; its switch and this button share one preference.
        bool open = !filesOpen;
        ToggleRegion(LayoutRegion.Files, open);
        SyncLayoutSwitches();
        if (!open) FocusTerminal();
    }

    private void ShowTerminalSurface(bool show)
    {
        var visibility = show ? Visibility.Visible : Visibility.Collapsed;
        if (TerminalSurfaceHost.Visibility == visibility) return;
        TerminalSurfaceHost.Visibility = visibility;
        Input.IsEnabled = AcceptInput;
        UpdateFocus();
    }

    internal void SizeFilePanel()
    {
        if (FilesPanel == null) return;
        if (FilesPanel.Visibility != Visibility.Visible)
        {
            ShowTerminalSurface(true);
            return;
        }
        // The stored ratio is the user's intent; a short window only compresses the
        // rendered height and never writes the compressed value back.
        double available = TerminalPage.ActualHeight;
        if (available <= 0) return;
        bool peek = overlay.Region == LayoutRegion.Files;
        double scale = Root.XamlRoot?.RasterizationScale ?? 1;
        var layout = FilePanelLayout.TerminalLayout(available, ModePreferences.FileHeight,
            TerminalFilesViewHost.Expanded, Math.Ceiling(fontSize * 1.5 * scale) / scale,
            TerminalFilesViewHost.Exclusive);
        bool exclusive = layout.Exclusive && !peek;
        TerminalFilesViewHost.SetExclusive(exclusive);
        ShowTerminalSurface(!exclusive);
        Grid.SetRow(FilesPanel, exclusive || overlay.Region == LayoutRegion.Files ? 0 : 1);
        FilesPanel.Height = peek ? FilePanelLayout.TerminalPanelHeight(
            available, ModePreferences.FileHeight, TerminalFilesViewHost.Expanded) : layout.Height;
    }

    private void SyncFiles()
    {
        if (closed) return;
        int transfers = Panes.Count(tab => tab.Files.Transfer != null);
        PaintWorkspaceTransfers();
        FilesToggle.IsEnabled = !remotePage && currentPane is { } active && (active.IsLocal || active.CanReturn);
        FilesToggle.Content = currentPane is { IsLocal: false } ? "登记服务文件" :
            transfers == 0 ? "文件" : $"文件 ({transfers})";
        if (currentPane is not { IsLocal: true } tab || remotePage || !filesShown)
        {
            FilesPanel.Visibility = Visibility.Collapsed;
            SizeFilePanel();
            TerminalFilesViewHost.ShowEndpoint(false, false);
            if (paintedFileTab != null)
            {
                filePanelRevision++;
                TerminalFilesViewHost.ResetExpansion();
            }
            paintedFileTab = null;
            CloseFilePreview(restoreFocus: false);
            CloseAdvancedSftp(false);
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
        !closed && !remotePage && filesShown && currentPane == tab && FilesPanel.Visibility == Visibility.Visible;

    private async Task ReadFiles(TerminalPane tab, TerminalFileBrowser browser, string path, string? reveal = null,
        bool goingBack = false, bool terminalDirectory = false)
    {
        var api = browser.Remote ? FileApi(tab) : null;
        if (tab.Files.Closed || (browser.Remote && api == null)) return;
        browser.Reading?.Cancel();
        using var reader = new CancellationTokenSource();
        browser.Reading = reader;
        if (reveal == null && !terminalDirectory) browser.SetDraft(path);
        if (tab.IsShell && !tab.Files.Working) tab.Files.Status = null;
        long draftRevision = browser.Revision;
        long panelRevision = filePanelRevision;
        bool RevealCurrent() => FilesVisible(tab) && panelRevision == filePanelRevision && browser.Revision == draftRevision;
        browser.Error = null;
        if (FilesVisible(tab)) PaintFiles(tab);
        try
        {
            var listing = await ListFiles(browser.Remote, path, api, reader.Token);
            if (reader.IsCancellationRequested || tab.Files.Closed) return;
            if (reveal != null && !RevealCurrent()) return;
            if (terminalDirectory && (!RevealCurrent() || LocalDirectoryHint(tab) != path))
            {
                tab.Files.Status = "终端目录或窗格已变化，保留原目录。";
                return;
            }
            browser.SetListing(listing, preserveDraft: browser.Revision != draftRevision, goingBack);
            if (reveal != null)
            {
                if (browser.Entries.FirstOrDefault(entry => entry.Name == reveal) is { } entry)
                {
                    tab.Files.Filter = "";
                    if (entry.Hidden || reveal.StartsWith('.')) tab.Files.ShowHidden = true;
                    browser.Selection.Clear();
                    browser.Selection.Add(reveal);
                }
                else tab.Files.Status = $"搜索结果已不在此目录 · {reveal}";
            }
        }
        catch (Exception) when (reader.IsCancellationRequested || (reveal != null && !RevealCurrent())) { }
        catch (Exception ex)
        {
            if (terminalDirectory)
                tab.Files.Status = $"无法定位到 {path}，保留原目录 · {ex.Message}";
            else browser.Error = ex.Message;
        }
        finally
        {
            if (browser.Reading == reader)
            {
                browser.Reading = null;
                if (FilesVisible(tab))
                {
                    PaintFiles(tab);
                    if (reveal != null && FileRemoteList.SelectedItem is TerminalFileEntry item && item.Name == reveal)
                        FileRemoteList.ScrollIntoView(item);
                }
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
        if (switched)
        {
            filePanelRevision++;
            TerminalFilesViewHost.CloseFilePopups();
            CloseFilePreview(restoreFocus: false);
            CloseAdvancedSftp(false);
        }
        paintedFileTab = tab;
        paintingFiles = true;
        try
        {
            FileFilter.Text = files.Filter;
            ShowHiddenFiles.IsChecked = files.ShowHidden;
            PaintBrowser(files, files.Local, FileLocalList, FileLocalPath, switched);
            PaintBrowser(files, files.Remote, FileRemoteList, FileRemotePath, switched);
            PaintFileSort(files.Local, FileLocalSortName, FileLocalSortSize, FileLocalSortModified);
            PaintFileSort(files.Remote, FileRemoteSortName, FileRemoteSortSize, FileRemoteSortModified);
        }
        finally { paintingFiles = false; }
        UpdateFileActions(tab);
        if (switched) TerminalFilesViewHost.RestoreFileSelection();
    }

    private static void PaintBrowser(TerminalFileWorkspace files, TerminalFileBrowser browser,
        ListView list, TextBox path, bool switched)
    {
        if (path.Text != browser.Draft) path.Text = browser.Draft;
        var visible = browser.Visible(files.Filter, files.ShowHidden);
        if (!switched && list.ItemsSource is TerminalFileEntry[] current && current.SequenceEqual(visible) &&
            SelectedFiles(list).Select(entry => entry.Name).ToHashSet(FileDragSnapshot.NameComparer(browser.Remote))
                .SetEquals(visible.Where(entry => browser.Selection.Contains(entry.Name)).Select(entry => entry.Name))) return;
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
        string target = tab.IsShell ? $"文件 · {tab.Label}" : $"文件 · {tab.Label} · {tab.Address}";
        string Selection(ListView list, int count, string side) =>
            count > 0 && list.SelectedItem is TerminalFileEntry entry ? $" · {side} {count} 项 · {entry.Name}" : "";
        string caption = target + Selection(FileLocalList, localCount, "本机") + Selection(FileRemoteList, remoteCount, "远端");
        if (caption != FileTarget.Text)
        {
            FileTarget.Text = caption;
            ToolTipService.SetToolTip(FileTarget, caption);
        }
        TerminalFilesViewHost.PaintLayoutSummary(caption, files.Local, files.Remote);
        RemoteBrowserControls.IsHitTestVisible = connected;
        FileRemotePath.IsEnabled = FileRemoteUp.IsEnabled = FileRemoteGo.IsEnabled = connected;
        AutomationProperties.SetHelpText(FileLocalPath, FilePathHelp(files.Local));
        AutomationProperties.SetHelpText(FileRemotePath, FilePathHelp(files.Remote));
        FileLocalNew.IsEnabled = local;
        FileRemoteNew.IsEnabled = remote;
        FileLocalRename.IsEnabled = local && localCount == 1;
        FileRemoteRename.IsEnabled = remote && remoteCount == 1;
        FileLocalDelete.IsEnabled = local && localCount > 0;
        FileRemoteDelete.IsEnabled = remote && remoteCount > 0;
        FileUpload.IsEnabled = local && remote && localCount > 0;
        FileDownload.IsEnabled = local && remote && remoteCount > 0;
        SetFileActionTarget(FileUpload, $"上传到 {tab.Session.Alias} · {files.Remote.Path}");
        SetFileActionTarget(FileDownload, $"下载到本机 · {files.Local.Path}");
        var localSelection = SelectedFiles(FileLocalList);
        var remoteSelection = SelectedFiles(FileRemoteList);
        bool mergeAvailable = local && remote && tab.Source.Supports("sftp.terminal.directory_copy");
        FileMergeUpload.IsEnabled = mergeAvailable && localSelection.Any(entry => entry.Directory) && localSelection.All(entry => entry.Transferable);
        FileMergeDownload.IsEnabled = mergeAvailable && remoteSelection.Any(entry => entry.Directory) && remoteSelection.All(entry => entry.Transferable);
        FileCancel.IsEnabled = files.Transfer is { Stop.IsCancellationRequested: false } ||
            files.MergePreparation is { IsCancellationRequested: false };
        FileCancel.Visibility = FileCancel.IsEnabled ? Visibility.Visible : Visibility.Collapsed;
        var task = files.Task;
        bool bindingAlive = task != null && !files.Working && BindingAlive(tab, task);
        // Continue / restart / check are offered only for rows that can really take that
        // action. An older daemon has no resumable rows, so Continue stays hidden for them.
        bool canContinue = bindingAlive && (task!.IsDirectoryMerge ? HasDirectoryMergeRemaining(task) : task.CanContinue);
        FileResume.Content = task is { IsDirectoryMerge: true } ? "继续合并" :
            task is { ContinuableCount: > 1 } ? $"继续传输 {task.ContinuableCount} 项" : "继续传输";
        FileResume.Visibility = canContinue ? Visibility.Visible : Visibility.Collapsed;
        bool canRestart = bindingAlive && task!.CanRestart;
        FileRestart.Visibility = canRestart ? Visibility.Visible : Visibility.Collapsed;
        bool canVerify = task != null && task.CanVerify && !files.Working;
        FileVerify.Visibility = canVerify ? Visibility.Visible : Visibility.Collapsed;
        InsertRemotePath.IsEnabled = connected && files.Remote.Settled && remoteCount == 1;
        SharedFilesButton.IsEnabled = !tab.IsShell && !files.Working && client != null &&
            (client.Supports("sftp.batch") || client.Supports("sftp.managed_transfers"));
        // Parallel mode and cross-host copy are offered only while the daemon declares the
        // matching managed capability; an older daemon leaves them disabled with a reason.
        bool parallelCapable = client != null && client.Supports("sftp.managed_transfers");
        FileParallelMode.IsEnabled = parallelCapable;
        FileParallelism.IsEnabled = parallelCapable && FileParallelMode.IsChecked == true;
        var parallelTip = parallelCapable
            ? "开启后上传/下载使用 daemon 托管并行传输（并发 1–3）；保持关闭为串行附件传输"
            : "当前 daemon 未声明 sftp.managed_transfers，并行传输不可用";
        ToolTipService.SetToolTip(FileParallelMode, parallelTip);
        AutomationProperties.SetHelpText(FileParallelMode, parallelTip);
        bool exchangeCapable = client != null && client.Supports("sftp.managed_exchange");
        var remoteSelected = SelectedFiles(FileRemoteList);
        FileCrossHostCopy.IsEnabled = connected && !files.Working && files.Remote.Settled &&
            remoteSelected.Length > 0 && remoteSelected.All(entry => entry.Transferable) && exchangeCapable;
        var exchangeTip = exchangeCapable
            ? "将所选远端文件或目录复制到另一台 SSH 主机"
            : "当前 daemon 未声明 sftp.managed_exchange，无法复制到其他主机";
        ToolTipService.SetToolTip(FileCrossHostCopy, exchangeTip);
        AutomationProperties.SetHelpText(FileCrossHostCopy, exchangeTip);
        // PW06: preview needs one regular file and, for the remote side, the daemon capability.
        bool previewable = files.Remote.Settled && remoteCount == 1 &&
            FileRemoteList.SelectedItem is TerminalFileEntry { Regular: true } &&
            tab.Source.Supports("sftp.terminal.read");
        bool localPreviewable = files.Local.Settled && localCount == 1 &&
            FileLocalList.SelectedItem is TerminalFileEntry { Regular: true };
        PreviewRemoteFile.IsEnabled = previewable || localPreviewable;
        UpdateTerminalDirectoryButton();
        FileStatus.Text = fileDragHint ?? files.Status ?? files.Local.Error ?? files.Remote.Error ??
            (tab.IsShell ? files.Local.Reading != null ? "正在读取本机目录…" : "" :
                !tab.Source.Supports("sftp.terminal") ? "当前 daemon 未声明终端 SFTP 能力" :
                !connected ? "等待 SSH 终端连接" :
                files.Local.Reading != null || files.Remote.Reading != null ? "正在读取目录…" :
                !parallelCapable && client != null ? "当前 daemon 未声明 sftp.managed_transfers（并行传输不可用）" : "");
        FileStatus.Visibility = FileStatus.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        ToolTipService.SetToolTip(FileStatus, FileStatus.Text);
        PaintFileBatchStrip(tab);
        PaintFileQueue(tab);
        UpdateAdvancedSftp(tab);
        bool hasPeer = false;
        if (tab.IsShell)
        {
            var view = TerminalFilesViewHost;
            view.FileLocalBack.IsEnabled = files.Local.Reading == null && !files.Working && files.Local.BackPath != null;
            view.FileLocalRefresh.IsEnabled = !files.Working && files.Local.Reading == null;
            view.FileLocalPreview.IsEnabled = view.FileLocalEdit.IsEnabled = local && localPreviewable;
            PaintLocalShellPeer(tab, view.LocalShellPeerPicker, view.LocalShellPeerBody, ref hasPeer,
                files.Local.SelectionRevision, files.Local.ListingRevision);
        }
        TerminalFilesViewHost.ShowEndpoint(tab.IsShell, hasPeer);
    }

    private static string FilePathHelp(TerminalFileBrowser browser) => browser.Settled
        ? $"当前目录 · {browser.Path}"
        : $"目录尚待确认 · {browser.Draft}";

    private static void SetFileActionTarget(Button button, string destination)
    {
        ToolTipService.SetToolTip(button, destination);
        AutomationProperties.SetHelpText(button, destination);
    }

    /// <summary>Shows each row of the batch with its own state, progress/offset and reason.
    /// Directories are shown as directory steps, never as waiting fake files.</summary>
    private void PaintFileQueue(TerminalPane tab)
    {
        var task = tab.Files.Task;
        if (task == null || task.Items.Count == 0)
        {
            FileTransferQueue.Children.Clear();
            paintedQueue = [];
            paintedQueueDetails = [];
            TerminalFilesViewHost.PaintQueueCaption(null);
            return;
        }
        string target = task.Upload ? $"{task.Binding.Host} · {task.RemoteRoot}" : $"本机 · {task.LocalRoot}";
        string summary = $"{task.Action} · {task.StateLabel} · {task.CompletedTopLevelCount}/{task.TopLevelCount}";
        string heading = $"{summary} · 原窗格 {task.PaneLabel} · 目标 {target}";
        var lines = new List<string> { heading };
        var details = new List<string>
        {
            $"kind=batch|batch_id={task.Id:D}|pane={task.PaneLabel}|host={task.Binding.Host}|" +
            $"terminal={task.Binding.TerminalId:D}|endpoint={task.Binding.Endpoint}|" +
            $"daemon_pid={task.Binding.DaemonPid}|state={task.State}|completed={task.CompletedTopLevelCount}/{task.TopLevelCount}"
        };
        foreach (var item in task.Items)
        {
            switch (item)
            {
                case TransferFile file:
                    string progress = file.State is TransferFileState.Transferring or TransferFileState.Resuming &&
                        file.Total is > 0
                        ? $" · {file.Bytes ?? 0:N0}/{file.Total:N0} B"
                        : "";
                    string resumed = file.ResumedFrom is { } offset && offset > 0
                        ? $" · 自 {ForwardStatus.Bytes((long)offset)} 继续"
                        : "";
                    string reason = string.IsNullOrEmpty(file.Reason) ? "" : $" · {file.Reason}";
                    lines.Add($"{file.StateLabel} · {file.Name}{progress}{resumed}{reason} · 目标 {file.Destination}");
                    details.Add($"kind=file|transfer_id={file.Id:D}|operation={(file.Upload ? "upload" : "download")}|" +
                        $"state={file.State}|name={file.Name}|source={file.Source}|destination={file.Destination}|" +
                        $"replace={(file.Replace ? "true" : "false")}|resume={(file.ResumeCapable ? "true" : "false")}|" +
                        $"bytes={file.Bytes?.ToString() ?? "-"}|total={file.Total?.ToString() ?? "-"}|" +
                        $"resumed_from={file.ResumedFrom?.ToString() ?? "-"}|sha256={file.Sha256 ?? "-"}|" +
                        $"reason={file.Reason ?? "-"}");
                    break;
                case TransferDirectory directory:
                    string directoryReason = string.IsNullOrEmpty(directory.Reason)
                        ? "" : $" · {directory.Reason}";
                    lines.Add($"目录 · {directory.StateLabel} · {directory.Name}{directoryReason}");
                    details.Add($"kind=directory|state={directory.State}|name={directory.Name}|" +
                        $"local={directory.LocalPath}|remote={directory.RemotePath}|" +
                        $"expanded={(directory.Expanded ? "true" : "false")}|reason={directory.Reason ?? "-"}");
                    break;
            }
        }
        TerminalFilesViewHost.PaintQueueCaption(summary, heading);
        if (paintedQueue.SequenceEqual(lines) && paintedQueueDetails.SequenceEqual(details)) return;
        paintedQueue = lines.ToArray();
        paintedQueueDetails = details.ToArray();
        bool rebuild = FileTransferQueue.Children.Count != lines.Count;
        if (rebuild) FileTransferQueue.Children.Clear();
        for (int index = 0; index < lines.Count; index++)
        {
            if (!rebuild && FileTransferQueue.Children[index] is TextBlock existing)
            {
                if (existing.Text != lines[index]) existing.Text = lines[index];
                AutomationProperties.SetName(existing, lines[index]);
                AutomationProperties.SetHelpText(existing, details[index]);
                ToolTipService.SetToolTip(existing, lines[index]);
                continue;
            }
            var line = new TextBlock
            {
                Text = lines[index],
                FontSize = 11,
                TextWrapping = TextWrapping.Wrap
            };
            AutomationProperties.SetAutomationId(line, index == 0 ? "FileQueueSummary" : $"FileQueueItem{index}");
            AutomationProperties.SetName(line, lines[index]);
            AutomationProperties.SetHelpText(line, details[index]);
            ToolTipService.SetToolTip(line, lines[index]);
            FileTransferQueue.Children.Add(line);
        }
    }

    private string? LocalDirectoryHint(TerminalPane tab) =>
        tab is { IsLocal: true, IsShell: true, Session.Writable: true } &&
        tab.Source == client && tab.Session.Instance is Guid instance && instance == tab.Source.DiscoveryInstanceId
            ? WindowsTerminalFiles.LocalShellDirectory(tab.Session.Shell, tab.Session.Vt.WorkingDirectory())
            : null;

    private void UpdateTerminalDirectoryButton()
    {
        if (currentPane is { } tab && FilesVisible(tab))
        {
            if (tab.IsShell)
            {
                var button = TerminalFilesViewHost.FileLocalTerminalDirectory;
                string? path = LocalDirectoryHint(tab);
                string help = path == null ? "没有可用的本机 Windows 目录报告，仍可手动浏览。" :
                    $"定位到终端目录 · {path}";
                button.IsEnabled = path != null && !tab.Files.Working && tab.Files.Local.Reading == null;
                ToolTipService.SetToolTip(button, help);
                AutomationProperties.SetHelpText(button, help);
                return;
            }
            FileTerminalDirectory.IsEnabled = FileApi(tab) != null &&
                WindowsTerminalFiles.ShellDirectory(tab.Session.Vt.WorkingDirectory()) != null;
        }
    }

    // TextChanged is queued. A listing completion may repaint the old draft before
    // that event arrives. Capture the user's text synchronously, as in the independent browser.
    internal void FilePathChanging(TextBox input)
    {
        if (paintingFiles || currentPane is not { } tab || !FilesVisible(tab)) return;
        tab.Files.Browser(Equals(input.Tag, "remote")).SetDraft(input.Text);
        UpdateFileActions(tab);
    }

    internal void FileFilterChanged(object sender, RoutedEventArgs e)
    {
        if (paintingFiles || currentPane is not { } tab || !FilesVisible(tab)) return;
        tab.Files.Filter = FileFilter.Text;
        tab.Files.ShowHidden = ShowHiddenFiles.IsChecked == true;
        PaintFiles(tab);
    }

    internal void FileSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (paintingFiles || currentPane is not { } tab || !FilesVisible(tab) || sender is not ListView list) return;
        var browser = tab.Files.Browser(Equals(list.Tag, "remote"));
        browser.ChangeSelection(e.RemovedItems.OfType<TerminalFileEntry>(), e.AddedItems.OfType<TerminalFileEntry>());
        tab.Files.LastSelectionRemote = browser.Remote;
        UpdateFileActions(tab);
    }

    internal void FilePathKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Enter) return;
        e.Handled = true;
        FileGo(sender, e);
    }

    internal void FileGo(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab) return;
        var browser = tab.Files.Browser(Equals((sender as FrameworkElement)?.Tag, "remote"));
        _ = ReadFiles(tab, browser, browser.Draft);
    }

    internal void FileUp(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab) return;
        var browser = tab.Files.Browser(Equals((sender as FrameworkElement)?.Tag, "remote"));
        if (browser.HasListing) _ = ReadFiles(tab, browser, WindowsTerminalFiles.Parent(browser.Remote, browser.Path));
    }

    internal void FileDoubleTap(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (currentPane is not { } tab || sender is not ListView { SelectedItem: TerminalFileEntry entry } list ||
            list.SelectedItems.Count != 1) return;
        // PW06: a directory still navigates; a regular file opens the read-only preview.
        if (entry.Regular) { _ = PreviewSelection(list); return; }
        if (!entry.Directory) return;
        var browser = tab.Files.Browser(Equals(list.Tag, "remote"));
        if (!browser.Settled) return;
        try { _ = ReadFiles(tab, browser, WindowsTerminalFiles.Join(browser.Remote, browser.Path, entry.Name)); }
        catch (ArgumentException ex) { ReportFileStatus(tab, ex.Message); }
    }

    internal async void BrowseLocalFiles(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab) return;
        var panel = filePanelRevision;
        var revision = tab.Files.Local.Revision;
        try
        {
            var picker = new FolderPicker(AppWindow.Id);
            if (await picker.PickSingleFolderAsync() is { } result &&
                FilesVisible(tab) && panel == filePanelRevision && revision == tab.Files.Local.Revision)
                await ReadFiles(tab, tab.Files.Local, result.Path);
        }
        catch (Exception ex) { ReportFileStatus(tab, ex.Message); }
    }

    internal void OpenTerminalDirectory(object sender, RoutedEventArgs e)
    {
        if (currentPane is { IsShell: true } shell)
        {
            if (FilesVisible(shell) && LocalDirectoryHint(shell) is { } hint)
                _ = ReadFiles(shell, shell.Files.Local, hint, terminalDirectory: true);
            return;
        }
        if (currentPane is { } tab && FileApi(tab) != null &&
            WindowsTerminalFiles.ShellDirectory(tab.Session.Vt.WorkingDirectory()) is { } path)
            _ = ReadFiles(tab, tab.Files.Remote, path);
    }

    internal void LocalFileBack()
    {
        if (currentPane is { IsShell: true } tab && FilesVisible(tab) &&
            !tab.Files.Working && tab.Files.Local.BackPath is { } path)
            _ = ReadFiles(tab, tab.Files.Local, path, goingBack: true);
    }

    internal void LocalFileRefresh()
    {
        if (currentPane is { IsShell: true } tab && FilesVisible(tab) && !tab.Files.Working)
            _ = ReadFiles(tab, tab.Files.Local, tab.Files.Local.Path);
    }

    private IndependentEditorWindow? localShellEditor;

    internal void EditLocalShellFile()
    {
        if (currentPane is not { IsShell: true, IsLocal: true } tab || !FilesVisible(tab) ||
            tab.Files.Working || !tab.Files.Local.Settled ||
            SelectedFiles(FileLocalList) is not [{ Regular: true } entry]) return;
        if (localShellEditor is { } active)
        {
            ReportFileStatus(tab, "已有本机文件编辑器打开，请先完成当前编辑。");
            active.Activate();
            return;
        }
        // The editor owns a fixed local path and its draft independently of
        // the terminal's lifetime, current selection, and any SSH peer.
        var browser = tab.Files.Local;
        var location = new IndependentFileLocation(null, ManagedFileEndpoint.Local, browser.Path,
            browser.ListingRevision, browser.Revision);
        try
        {
            var target = new IndependentEditorTarget(location, entry, location.Join(entry.Name));
            var editor = new IndependentEditorWindow(target, () => !closed && !exiting);
            localShellEditor = editor;
            editor.Closed += (_, _) =>
            {
                if (localShellEditor != editor) return;
                localShellEditor = null;
                if (!closed && !exiting && !tab.Files.Closed && !tab.Files.Working && browser.Settled &&
                    browser.Revision == location.DraftVersion && browser.ListingRevision == location.Navigation)
                    _ = ReadFiles(tab, browser, location.Directory);
            };
            editor.Activate();
        }
        catch (Exception error) { ReportFileStatus(tab, $"无法编辑 · {error.Message}"); }
    }

    internal void InsertFilePath(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { IsShell: false } tab || !tab.Session.Writable || composing ||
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
        if (tab.Files.Task != null) PaintWorkspaceTransfers();
        if (FilesVisible(tab)) UpdateFileActions(tab);
    }

    internal void FileSortClick(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || !FilesVisible(tab) ||
            sender is not Button { Tag: string tag }) return;
        var browser = tab.Files.Browser(tag.StartsWith("remote", StringComparison.Ordinal));
        var key = tag.EndsWith("size", StringComparison.Ordinal) ? FileSortKey.Size :
            tag.EndsWith("modified", StringComparison.Ordinal) ? FileSortKey.Modified : FileSortKey.Name;
        browser.Sort = browser.Sort.Toggle(key);
        PaintFiles(tab);
    }

    private static void PaintFileSort(TerminalFileBrowser browser, Button name, Button size, Button modified)
    {
        Set(name, FileSortKey.Name, "名称");
        Set(size, FileSortKey.Size, "大小");
        Set(modified, FileSortKey.Modified, "修改时间");
        void Set(Button button, FileSortKey key, string title)
        {
            bool active = browser.Sort.Key == key;
            bool descending = browser.Sort.Descending;
            var text = active ? $"{title} {(descending ? "↓" : "↑")}" : title;
            if (Equals(button.Content, text)) return;
            button.Content = text;
            var description = active ? $"按{title}{(descending ? "降序" : "升序")}排列" : $"按{title}排序";
            AutomationProperties.SetName(button, text);
            AutomationProperties.SetHelpText(button, description);
            ToolTipService.SetToolTip(button, description);
        }
    }
}
