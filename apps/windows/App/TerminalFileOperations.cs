using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    internal async void CreateFileDirectory(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || tab.Files.Working) return;
        bool remote = Equals((sender as FrameworkElement)?.Tag, "remote");
        var browser = tab.Files.Browser(remote);
        if (!browser.Settled) return;
        var api = remote ? FileApi(tab) : null;
        if (remote && api == null) return;
        string parent = browser.Path;
        var name = Field("SftpNewDirectoryName", "目录名称");
        await EditDialog(remote ? $"远端新建目录 · {tab.Label}" : "本机新建目录", "创建", name,
            () => ChangeFiles(tab, browser, api, [new("mkdir", WindowsTerminalFiles.Join(remote, parent, Required(name)))], "已新建目录"),
            CancellationToken.None);
    }

    internal async void RenameFileEntry(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || tab.Files.Working) return;
        bool remote = Equals((sender as FrameworkElement)?.Tag, "remote");
        var browser = tab.Files.Browser(remote);
        if (!browser.Settled || (remote ? FileRemoteList : FileLocalList).SelectedItem is not TerminalFileEntry entry) return;
        var api = remote ? FileApi(tab) : null;
        if (remote && api == null) return;
        string parent = browser.Path;
        var name = Field("SftpRenameName", "新名称", entry.Name);
        await EditDialog(remote ? $"远端重命名 · {tab.Label}" : "本机重命名", "重命名", name,
            () => ChangeFiles(tab, browser, api, [new("rename", WindowsTerminalFiles.Join(remote, parent, entry.Name),
                To: WindowsTerminalFiles.Join(remote, parent, Required(name)), Directory: entry.Directory)], "已重命名"),
            CancellationToken.None);
    }

    internal async void DeleteFileEntries(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || tab.Files.Working) return;
        bool remote = Equals((sender as FrameworkElement)?.Tag, "remote");
        var browser = tab.Files.Browser(remote);
        var entries = SelectedFiles(remote ? FileRemoteList : FileLocalList);
        if (!browser.Settled || entries.Length == 0) return;
        var api = remote ? FileApi(tab) : null;
        if (remote && api == null) return;
        string parent = browser.Path;
        try
        {
            var requests = entries.Select(entry => new TerminalFileRequest("remove",
                WindowsTerminalFiles.Join(remote, parent, entry.Name), Directory: entry.Directory,
                Recursive: entry.Directory)).ToArray();
            await ConfirmManagement(remote ? $"远端删除 · {tab.Label}" : "本机删除", "删除",
                $"{parent}\n{string.Join("\n", entries.Select(entry => entry.Name))}\n目录会连同其内容删除。",
                () => ChangeFiles(tab, browser, api, requests, $"已删除 {requests.Length} 项"), CancellationToken.None);
        }
        catch (Exception error) { ReportFileStatus(tab, error.Message); }
    }

    private async Task ChangeFiles(TerminalPane tab, TerminalFileBrowser browser, TerminalFileApi? api,
        TerminalFileRequest[] requests, string success)
    {
        var files = tab.Files;
        if (files.Working || files.Closed || (browser.Remote && FileApi(tab) == null))
            throw new InvalidOperationException("此窗格已断开或有文件操作正在进行");
        files.Working = true;
        ReportFileStatus(tab, "正在处理文件…");
        int completed = 0;
        try
        {
            foreach (var request in requests)
            {
                if (files.Closed || (browser.Remote && FileApi(tab) == null))
                    throw new IOException("此终端已断开");
                await ApplyFileChange(browser.Remote, api, request);
                completed++;
            }
            ReportFileStatus(tab, success);
        }
        catch (Exception error)
        {
            string message = completed == 0 ? error.Message : $"已处理 {completed}/{requests.Length} 项 · {error.Message}";
            ReportFileStatus(tab, message);
            if (completed == 0) throw;
        }
        finally
        {
            files.Working = false;
            if (!files.Closed)
            {
                // Reconcile even when the daemon's reply did not arrive.
                _ = ReadFiles(tab, browser, browser.Path);
                if (FilesVisible(tab)) UpdateFileActions(tab);
            }
        }
    }

    private static Task ApplyFileChange(bool remote, TerminalFileApi? api, TerminalFileRequest request) =>
        remote ? api!.Run(request, CancellationToken.None) : Task.Run(() => WindowsTerminalFiles.Change(request));

    internal async void StartFileTransfer(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab) return;
        bool upload = !Equals((sender as FrameworkElement)?.Tag, "remote");
        await StartFileTransfer(tab, upload, SelectedFiles(upload ? FileLocalList : FileRemoteList));
    }

    private async Task StartFileTransfer(TerminalPane tab, bool upload, TerminalFileEntry[] entries,
        FileDragSnapshot? drag = null)
    {
        var files = tab.Files;
        try
        {
            RequireFileDrag(tab, drag);
            if (files.Working || !files.Local.Settled || !files.Remote.Settled || entries.Length == 0 ||
                FileApi(tab) is not { } api || CurrentFileBinding(tab) is not { } binding) return;
            if (FileParallelMode.IsChecked == true)
            {
                await StartParallelTransfer(tab, upload, entries, drag);
                return;
            }
            var plan = PlanTransfer(files, entries, upload);
            if (drag != null || plan.Replacements.Count > 0)
            {
                var reviewed = await PreviewSerialTransfer(tab, plan, drag);
                if (reviewed == null) return;
                plan = reviewed;
            }
            if (files.Task is { } previous && (previous.CanContinue || previous.CanVerify || HasDirectoryMergeRemaining(previous)) &&
                !await ConfirmTerminalAction($"替换未完成的{(upload ? "上传" : "下载")}记录？",
                    "当前窗格还有可继续的传输项。开始新的传输会替换这些继续记录；已写入的部分文件和正式目标都保持原样。", "替换"))
                return;
            RequireFileDrag(tab, drag);
            if (files.Working || CurrentFileBinding(tab) is not { } current || !binding.Matches(current)) return;
            bool resumeCapable = tab.Source.Supports("sftp.terminal.resume");
            var task = TransferTask.Create(binding, tab.Label, plan.Upload, plan.Local, plan.Remote,
                plan.Entries, plan.Replacements, resumeCapable);
            files.Task = task;
            await RunTransferBatch(tab, api, task, continuing: false);
        }
        catch (Exception error) { ReportFileStatus(tab, error.Message); }
    }

    private async Task<FileTransferPlan?> PreviewSerialTransfer(TerminalPane tab, FileTransferPlan plan,
        FileDragSnapshot? drag, string? endpoint = null)
    {
        string direction = plan.Upload ? "上传" : "下载";
        var fields = new StackPanel { Spacing = 8 };
        var summary = new TextBlock
        {
            Text = $"{direction} · {endpoint ?? tab.Label}\n源：{(plan.Upload ? plan.Local : plan.Remote)}\n" +
                $"目标：{(plan.Upload ? plan.Remote : plan.Local)}\n{plan.Entries.Length} 项\n" +
                string.Join("\n", plan.Entries.Take(12).Select(entry => entry.Name)) +
                (plan.Entries.Length > 12 ? "\n…" : ""),
            TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true
        };
        AutomationProperties.SetAutomationId(summary, "FileSerialTransferSummary");
        AutomationProperties.SetHelpText(summary, summary.Text);
        fields.Children.Add(summary);
        var approved = new HashSet<string>(plan.Replacements, StringComparer.Ordinal);
        if (approved.Count > 0)
            AddFileReplacementChoices(fields, plan.Entries.Where(entry => approved.Contains(entry.Name))
                .Select(entry => (entry.Name, entry.Name)).ToArray(), approved, "FileSerial");
        bool accepted = await EditDialog($"{direction} · {endpoint ?? tab.Label}", "开始传输", fields, () =>
        {
            RequireFileDrag(tab, drag);
            return Task.CompletedTask;
        }, CancellationToken.None);
        if (!accepted)
        {
            ReportFileStatus(tab, "已取消，未派发任何文件");
            return null;
        }
        var reviewed = plan.WithReplacements(approved);
        if (reviewed.Entries.Length > 0) return reviewed;
        ReportFileStatus(tab, "已跳过所有同名文件");
        return null;
    }

    private static FileTransferPlan PlanTransfer(TerminalFileWorkspace files, TerminalFileEntry[] entries, bool upload,
        TerminalFileBrowser? peer = null)
    {
        var remote = peer ?? files.Remote;
        var destination = upload ? remote : files.Local;
        var equality = upload ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase;
        var replacements = new HashSet<string>(StringComparer.Ordinal);
        var names = new HashSet<string>(equality);
        foreach (var entry in entries)
        {
            if (!entry.Transferable) throw new IOException($"无法复制链接或特殊文件 · {entry.Name}");
            _ = WindowsTerminalFiles.Join(false, files.Local.Path, entry.Name);
            _ = WindowsTerminalFiles.Join(true, remote.Path, entry.Name);
            if (!names.Add(entry.Name)) throw new IOException($"多个源文件对应同一个目标名 · {entry.Name}");
            var existing = destination.Entries.FirstOrDefault(item => equality.Equals(item.Name, entry.Name));
            if (existing == null) continue;
            if (!entry.Regular || !existing.Regular) throw new IOException($"目标已有同名目录或链接 · {entry.Name}");
            replacements.Add(entry.Name);
        }
        return new(upload, files.Local.Path, remote.Path, entries, replacements);
    }

    /// <summary>
    /// Runs one attempt over a frozen batch. Every file keeps its own record and transfer_id
    /// across attempts: done rows are skipped, unfinished rows keep their state and reason,
    /// and the summary is derived from those rows rather than from this attempt alone.
    /// </summary>
    private async Task RunTransferBatch(TerminalPane tab, TerminalFileApi api, TransferTask task, bool continuing)
    {
        var files = tab.Files;
        if (files.Working) return;
        using var job = new FileTransferJob(task);
        files.Transfer = job;
        files.Working = true;
        TrackWorkspaceTransfer(task);
        string action = task.Action;
        SyncFiles();
        try
        {
            if (directoryMerges.TryGetValue(task, out var merge))
            {
                await ExecuteDirectoryMerge(tab, api, job, merge);
                ReportFileStatus(tab, $"{action}完成 · 已处理 {merge.Completed} 项 · 跳过 {merge.Skipped} 项" +
                    (task.CanVerify ? " · 有结果待核对" : ""));
                return;
            }
            await ExecuteBatch(tab, api, job);
            if (continuing)
            {
                string status = job.LastResumedFile is { } resumed && job.LastResumedFrom is { } offset
                    ? $"{action}继续完成 · {resumed.Name}（自 {ForwardStatus.Bytes((long)offset)} 继续）"
                    : $"{action}继续完成 · {task.CompletedTopLevelCount}/{task.TopLevelCount} 项";
                if (task.State != TransferTaskState.Finished) status += $" · {task.StateLabel}";
                ReportFileStatus(tab, status);
            }
            else
            {
                ReportFileStatus(tab, $"{action}完成 · {task.CompletedTopLevelCount} 项");
            }
        }
        catch (Exception error)
        {
            RecordBatchFailure(task, job, error);
            if (directoryMerges.TryGetValue(task, out var merge))
            {
                string detail = job.Stop.IsCancellationRequested ? "已取消" : merge.ReviewRow != null ? "需要复核" : "已停止";
                ReportFileStatus(tab, $"{action}{detail} · 已处理 {merge.Completed} 项 · {error.Message}");
            }
            else ReportFileStatus(tab, DescribeFailure(task, job, error, continuing));
        }
        finally
        {
            files.Transfer = null;
            files.Working = false;
            if (!files.Closed)
            {
                // A completion must not replace an edit or cancel newer navigation.
                if (files.Local.Settled) _ = ReadFiles(tab, files.Local, files.Local.Path);
                if (tab.IsShell && job.RefreshAfter <= DateTime.UtcNow) RefreshShellPeer(tab, task.Binding.Peer);
                else if (files.Remote.Settled && FileApi(tab) != null && job.RefreshAfter <= DateTime.UtcNow)
                    _ = ReadFiles(tab, files.Remote, files.Remote.Path);
            }
            SyncFiles();
        }
    }

    private async Task ExecuteBatch(TerminalPane tab, TerminalFileApi api, FileTransferJob job)
    {
        var task = job.Task;
        string action = task.Action;
        for (int index = 0; index < task.Items.Count; index++)
        {
            RequireTransfer(tab, job);
            var item = task.Items[index];
            if (item is TransferDirectory directory)
            {
                await ExecuteDirectory(tab, api, job, directory);
                continue;
            }
            var file = (TransferFile)item;
            if (!file.NeedsWork) continue;
            bool resuming = file.State != TransferFileState.Waiting;
            file.BeginAttempt(resuming);
            job.ActiveFile = file;
            job.StartedCount++;
            string label = $"{action} {file.TopLevel + 1}/{task.TopLevelCount} · {file.Name}";
            ReportFileStatus(tab, label);
            try
            {
                await TransferStep(tab, job, task.TopLevelCount > 1 || file.DirectoryChild, label,
                    () => CopyFile(tab, api, job, file, label));
            }
            catch (Exception error)
            {
                bool stopping = job.Stop.IsCancellationRequested;
                file.State = FileTransferFailure.Classify(error, file.ResumeCapable, stopping);
                file.Reason = error.Message;
                throw;
            }
        }
    }

    private async Task ExecuteDirectory(TerminalPane tab, TerminalFileApi api, FileTransferJob job, TransferDirectory directory)
    {
        var task = job.Task;
        string action = task.Action;
        if (directory.IsCreated) return;
        job.ActiveDirectory = directory;
        if (!directory.Expanded)
        {
            directory.State = TransferDirectoryState.Planning;
            directory.Reason = null;
            string planLabel = $"{action} {directory.TopLevel + 1}/{task.TopLevelCount} · {directory.Name}";
            ReportFileStatus(tab, planLabel);
            try
            {
                var planned = await PlanTree(tab, api, job, directory, planLabel);
                task.ApplyDirectoryPlan(directory, planned);
                directory.State = TransferDirectoryState.Waiting;
            }
            catch (Exception error)
            {
                bool stopping = job.Stop.IsCancellationRequested;
                directory.State = stopping || FileTransferFailure.IsCancellation(error)
                    ? TransferDirectoryState.Cancelled : TransferDirectoryState.Failed;
                directory.Reason = directory.State == TransferDirectoryState.Cancelled ? "传输已停止" : error.Message;
                throw;
            }
        }
        if (directory.IsCreated) return;
        directory.State = TransferDirectoryState.Creating;
        directory.Reason = null;
        string label = $"{action} {directory.TopLevel + 1}/{task.TopLevelCount} · 目录 · {directory.Name}";
        ReportFileStatus(tab, label);
        try
        {
            await TransferStep(tab, job, true, label, () =>
                ApplyFileChange(task.Upload, api, new("mkdir", task.Upload ? directory.RemotePath : directory.LocalPath)));
            directory.State = TransferDirectoryState.Created;
        }
        catch (Exception error)
        {
            bool stopping = job.Stop.IsCancellationRequested;
            directory.State = stopping || FileTransferFailure.IsCancellation(error)
                ? TransferDirectoryState.Cancelled : TransferDirectoryState.Failed;
            directory.Reason = directory.State == TransferDirectoryState.Cancelled ? "传输已停止" : error.Message;
            throw;
        }
    }

    private static void RecordBatchFailure(TransferTask task, FileTransferJob job, Exception error)
    {
        bool hasItemOutcome = task.Items.Any(item => item switch
        {
            TransferFile file => file.State is TransferFileState.Failed or TransferFileState.RestartRequired
                or TransferFileState.Unconfirmed or TransferFileState.Resumable or TransferFileState.Cancelled,
            TransferDirectory directory => directory.State is TransferDirectoryState.Failed
                or TransferDirectoryState.Cancelled,
            _ => false
        });
        if (hasItemOutcome) return;
        if (error is ManagementResultUnknownException) task.BatchUnconfirmed = true;
        else if (job.Stop.IsCancellationRequested) task.BatchCancelled = true;
        else task.BatchFailure = error.Message;
    }

    private static string DescribeFailure(TransferTask task, FileTransferJob job, Exception error, bool continuing)
    {
        string action = task.Action;
        bool cancelled = job.Stop.IsCancellationRequested || task.BatchCancelled ||
            task.State == TransferTaskState.Cancelled;
        string detail;
        if (cancelled) detail = "传输已停止";
        else if (job.ActiveFile is { } file && file.State != TransferFileState.Done)
            detail = DescribeFileFailure(file);
        else if (job.ActiveDirectory is { } directory && !directory.IsCreated)
        {
            if (directory.State == TransferDirectoryState.Cancelled) detail = "传输已停止";
            else if (!directory.Expanded)
                detail = $"目录读取失败 · {directory.Name} · {directory.Reason ?? error.Message}";
            else detail = $"目录创建失败 · {directory.Name} · {directory.Reason ?? error.Message}";
        }
        else detail = error.Message;
        if (!cancelled && task.ContinuableCount > 0 && !detail.Contains("可继续", StringComparison.Ordinal))
            detail += $" · 可继续 {task.ContinuableCount} 项";
        string prefix = continuing
            ? $"{action}继续失败 {task.CompletedTopLevelCount}/{task.TopLevelCount} 项"
            : $"{action}已完成 {task.CompletedTopLevelCount}/{task.TopLevelCount} 项";
        return $"{prefix} · {detail}";
    }

    private static string DescribeFileFailure(TransferFile file) => file.State switch
    {
        TransferFileState.Unconfirmed => $"结果待确认 · {file.Reason}",
        TransferFileState.RestartRequired => $"需重新开始 · {file.Reason}",
        TransferFileState.Resumable => $"可继续传输 · {file.Reason}",
        TransferFileState.Failed => $"失败 · {file.Reason}",
        TransferFileState.Cancelled => "传输已停止",
        _ => file.Reason ?? file.StateLabel
    };

    /// <summary>
    /// Continues every unfinished item in plan order. A waiting file runs its first attempt
    /// with the id it was already given; a resumable/cancelled/failed file presents its
    /// original id with resume capability when the daemon supports it; done files are never
    /// sent again; unknown or restart-required rows are left for their explicit action.
    /// </summary>
    internal async void ResumeFileTransfer(object sender, RoutedEventArgs e)
    {
        if (currentPane is { } tab) await ResumeFileTransfer(tab);
    }

    private async Task ResumeFileTransfer(TerminalPane tab)
    {
        if (tab.Files.Working || tab.Files.Task is not { } task) return;
        var files = tab.Files;
        if (!TransferStillBound(tab, task))
        {
            task.InvalidateConnection("原终端连接已失效，无法在这条连接上继续。请重新开始。");
            ReportFileStatus(tab, "原终端连接已失效 · 需重新开始");
            SyncFiles();
            return;
        }
        if (TransferApi(tab) is not { } api) { ReportFileStatus(tab, "等待 SSH 终端连接"); return; }
        if (directoryMerges.TryGetValue(task, out var merge))
        {
            await ContinueDirectoryMerge(tab, api, task, merge);
            return;
        }
        if (!task.CanContinue)
        {
            ReportFileStatus(tab, "没有可继续的传输项");
            return;
        }
        task.BatchFailure = null;
        task.BatchCancelled = false;
        task.BatchUnconfirmed = false;
        SyncFiles();
        await RunTransferBatch(tab, api, task, continuing: true);
    }

    /// <summary>Explicit restart: gives the first restart-required file a brand-new transfer
    /// id (the old partial stays on disk) and runs the unfinished items from there.</summary>
    internal async void RestartFileTransfer(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || tab.Files.Working || tab.Files.Task is not { } task || task.IsDirectoryMerge) return;
        if (!TransferStillBound(tab, task))
        {
            task.InvalidateConnection("原终端连接已失效，无法在这条连接上继续。请重新开始传输。");
            ReportFileStatus(tab, "原终端连接已失效 · 需重新开始");
            SyncFiles();
            return;
        }
        if (TransferApi(tab) is not { } api) { ReportFileStatus(tab, "等待 SSH 终端连接"); return; }
        var file = task.Files.FirstOrDefault(item => item.State == TransferFileState.RestartRequired);
        if (file == null)
        {
            ReportFileStatus(tab, "没有需要重新开始的项");
            return;
        }
        file.Restart();
        task.BatchFailure = null;
        task.BatchCancelled = false;
        task.BatchUnconfirmed = false;
        ReportFileStatus(tab, $"重新开始{task.Action} · {file.Name}");
        SyncFiles();
        await RunTransferBatch(tab, api, task, continuing: true);
    }

    /// <summary>Checks the daemon's own transfer record/receipt (or, on an older daemon, the
    /// destination listing) for rows whose reply was lost. Never re-sends the copy.</summary>
    internal async void VerifyFileTransfer(object sender, RoutedEventArgs e)
    {
        if (currentPane is { } tab) await VerifyFileTransfer(tab);
    }

    private async Task VerifyFileTransfer(TerminalPane tab)
    {
        if (tab.Files.Working || tab.Files.Task is not { } task) return;
        if (!task.CanVerify) { ReportFileStatus(tab, "没有结果待确认的项"); return; }
        var files = tab.Files;
        files.Working = true;
        ReportFileStatus(tab, "正在核对结果…");
        SyncFiles();
        try
        {
            if (task.IsDirectoryMerge)
            {
                await ReconcileDirectoryMerge(task, new TerminalFileApi(tab.Source, task.Binding.TerminalId), CancellationToken.None);
                ReportFileStatus(tab, task.CanVerify ? "核对完成 · 有合并结果仍待确认" : "核对完成 · 可继续合并");
                return;
            }
            await ReconcileUnknown(task, tab.Source, TransferStillBound(tab, task) ? TransferApi(tab) : null);
            int pending = task.Files.Count(file => file.State == TransferFileState.Unconfirmed);
            int done = task.Files.Count(file => file.State == TransferFileState.Done);
            string message = pending > 0
                ? $"核对完成 · {done} 项已完成 · {pending} 项结果仍待确认"
                : $"核对完成 · {done} 项已完成 · {task.StateLabel}";
            ReportFileStatus(tab, message);
        }
        catch (Exception error)
        {
            ReportFileStatus(tab, $"核对失败 · {error.Message}");
        }
        finally
        {
            files.Working = false;
            if (!files.Closed)
            {
                _ = ReadFiles(tab, files.Local, files.Local.Path);
                if (FileApi(tab) != null) _ = ReadFiles(tab, files.Remote, files.Remote.Path);
            }
            SyncFiles();
        }
    }

    private static async Task ReconcileUnknown(TransferTask task, DaemonClient source, TerminalFileApi? api)
    {
        var unknown = task.Files.Where(file => file.State == TransferFileState.Unconfirmed).ToArray();
        var lookup = new TerminalFileApi(source, task.Binding.TerminalId);
        foreach (var file in unknown)
        {
            try
            {
                var found = await lookup.LookupTransfer(file.Id, CancellationToken.None);
                if (found.Transfer != null || found.PreviousStatus != null)
                {
                    TransferReconciliation.Apply(file, found.Transfer, found.PreviousStatus);
                    if (file.State == TransferFileState.Unconfirmed && string.IsNullOrEmpty(file.Reason))
                        file.Reason = "daemon 仍无法确认结果";
                    continue;
                }
                if (api == null)
                {
                    file.Reason = "daemon 无该传输记录且当前无法列出目标目录";
                    continue;
                }
                await ReconcileFromListing(file, task, api);
            }
            catch (Exception error)
            {
                file.Reason = $"核对失败 · {error.Message}";
            }
        }
    }

    private static async Task ReconcileFromListing(TransferFile file, TransferTask task, TerminalFileApi api)
    {
        bool remoteDestination = task.Upload;
        string destination = remoteDestination ? file.RemotePath : file.LocalPath;
        string parent = WindowsTerminalFiles.Parent(remoteDestination, destination);
        string targetName = remoteDestination
            ? destination[(destination.LastIndexOf('/') + 1)..]
            : Path.GetFileName(destination);
        TerminalFileListing listing;
        try
        {
            listing = remoteDestination
                ? await api.List(parent, CancellationToken.None)
                : WindowsTerminalFiles.List(parent);
        }
        catch (Exception error)
        {
            file.Reason = $"核对目标目录失败 · {error.Message}";
            return;
        }
        var comparer = remoteDestination ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase;
        var target = listing.Entries.FirstOrDefault(entry => comparer.Equals(entry.Name, targetName));
        string partName = $".agent2ssh-{file.Id:D}.resume.part";
        var partial = listing.Entries.FirstOrDefault(entry =>
            string.Equals(entry.Name, partName, StringComparison.Ordinal));
        if (target != null)
        {
            file.Bytes = target.Size;
            if (!file.Replace && target.Regular)
            {
                // The daemon publishes the formal destination atomically only after the
                // whole file verified, so a non-replacement target at rest is the finished copy.
                file.State = TransferFileState.Done;
                file.Reason = null;
                file.ResumedFrom ??= 0;
                file.Total = target.Size ?? file.Total;
                return;
            }
            file.Reason = "目标已存在且本次为覆盖传输，结果仍待确认";
            return;
        }
        if (partial != null)
        {
            file.State = file.ResumeCapable ? TransferFileState.Resumable : TransferFileState.Failed;
            file.Bytes = partial.Size;
            file.Reason = "目标尚未生成，部分文件仍在，可按原 transfer_id 继续";
            return;
        }
        file.State = file.ResumeCapable ? TransferFileState.Resumable : TransferFileState.Failed;
        file.Bytes = 0;
        file.Reason = "daemon 无该传输记录且目标尚未生成";
    }

    internal void CancelFileTransfer(object sender, RoutedEventArgs e)
    {
        if (currentPane is { } tab) CancelFileTransfer(tab);
    }

    private void CancelFileTransfer(TerminalPane tab)
    {
        if (tab.Files.MergePreparation is { IsCancellationRequested: false } preparation)
        {
            preparation.Cancel();
            ReportFileStatus(tab, "正在取消合并预览…");
            return;
        }
        if (tab.Files.Transfer is not { } job || job.Stop.IsCancellationRequested) return;
        job.Stop.Cancel();
        if (job.ActiveFile is { } file && file.State is TransferFileState.Transferring or TransferFileState.Resuming)
            file.State = TransferFileState.Cancelling;
        if (job.ActiveDirectory is { } directory &&
            directory.State is TransferDirectoryState.Planning or TransferDirectoryState.Creating)
            directory.Reason = "正在取消";
        ReportFileStatus(tab, "正在取消传输…");
    }

    private void RequireTransfer(TerminalPane tab, FileTransferJob job)
    {
        job.Stop.Token.ThrowIfCancellationRequested();
        if (tab.Files.Closed) throw new TransferConnectionLostException("此窗格已关闭，无法继续传输");
        if (TransferApi(tab) == null) throw new TransferConnectionLostException("原终端已断开，请核对文件");
        if (!TransferStillBound(tab, job.Task))
            throw new TransferConnectionLostException("原终端连接已失效，请重新开始传输");
    }

    private async Task<T> TransferStep<T>(TerminalPane tab, FileTransferJob job, bool canWait, string label, Func<Task<T>> step)
    {
        for (int waited = 0; ; waited++)
        {
            RequireTransfer(tab, job);
            if (job.Task.Binding.Peer is { } peer)
            {
                await VerifyShellPeer(tab, peer, job.Stop.Token);
                RequireTransfer(tab, job);
            }
            try { return await step(); }
            catch (TerminalFileRateLimitException error) when (canWait && waited < 3)
            {
                job.RefreshAfter = DateTime.UtcNow.AddSeconds(error.Seconds);
                ReportFileStatus(tab, $"执行限额 · 等待 {error.Seconds} 秒后继续 · {label}");
                await Task.Delay(TimeSpan.FromSeconds(error.Seconds), job.Stop.Token);
                ReportFileStatus(tab, label);
            }
        }
    }

    private Task TransferStep(TerminalPane tab, FileTransferJob job, bool canWait, string label, Func<Task> step) =>
        TransferStep(tab, job, canWait, label, async () => { await step(); return true; });

    /// <summary>Plans one directory tree into ordered items. A failed listing leaves the
    /// directory itself failed and creates no fake file rows; a later continue lists it again.</summary>
    private async Task<List<PlannedTransferEntry>> PlanTree(TerminalPane tab, TerminalFileApi api,
        FileTransferJob job, TransferDirectory root, string label)
    {
        var task = job.Task;
        var items = new List<(string Local, string Remote, bool Directory, string Relative, int Depth, ulong? Size)>
        {
            (root.LocalPath, root.RemotePath, true, "", 0, null)
        };
        for (int i = 0; i < items.Count; i++)
        {
            var directory = items[i];
            if (!directory.Directory) continue;
            RequireTransfer(tab, job);
            if (directory.Depth >= 64) throw new IOException("目录深度超过 64 层");
            var listing = await TransferStep(tab, job, true, label,
                () => ListFiles(!task.Upload, task.Upload ? directory.Local : directory.Remote,
                    api, job.Stop.Token));
            foreach (var entry in listing.Entries)
            {
                if (!entry.Transferable) throw new IOException($"目录包含链接或特殊文件 · {entry.Name}");
                string relative = directory.Relative.Length == 0 ? entry.Name : directory.Relative + "/" + entry.Name;
                items.Add((WindowsTerminalFiles.Join(false, directory.Local, entry.Name),
                    WindowsTerminalFiles.Join(true, directory.Remote, entry.Name), entry.Directory,
                    relative, directory.Depth + 1, entry.Size));
                if (items.Count > 10_000) throw new IOException("单个目录最多传输 10,000 项");
            }
        }
        return items.Skip(1).Select(item =>
            new PlannedTransferEntry(item.Local, item.Remote, item.Directory, item.Relative, item.Size)).ToList();
    }

    /// <summary>
    /// Copies one file using its own frozen record. Every capable transfer runs in resume mode
    /// (the only mode where the daemon keeps a partial); an older daemon without the capability
    /// gets no `resume` field at all. The record owns the id, so a later attempt reuses it.
    /// </summary>
    private async Task CopyFile(TerminalPane tab, TerminalFileApi api, FileTransferJob job,
        TransferFile file, string label, DirectoryCopyCondition? directoryCopy = null)
    {
        bool resuming = file.Attempts > 1;
        var copy = api.Run(file.CopyRequest(directoryCopy), CancellationToken.None);
        using var stopPolling = new CancellationTokenSource();
        var poll = PollFileProgress(tab, api, job, file, label, stopPolling.Token);
        try
        {
            var result = await copy;
            ulong? offset = result.ResumedFrom ?? file.ResumedFrom;
            file.ResumedFrom = offset;
            if (resuming && result.ResumedFrom is { } resumedFrom)
            {
                job.LastResumedFile = file;
                job.LastResumedFrom = resumedFrom;
            }
            file.Complete(offset, result.Bytes);
        }
        finally
        {
            stopPolling.Cancel();
            await poll;
        }
    }

    private async Task PollFileProgress(TerminalPane tab, TerminalFileApi api, FileTransferJob job,
        TransferFile file, string label, CancellationToken ct)
    {
        bool cancelSent = false;
        while (!ct.IsCancellationRequested && (!tab.Files.Closed || job.Task.Binding.Peer != null))
        {
            try
            {
                await Task.Delay(250, ct);
                var progress = await api.Progress(file.Id, ct);
                file.DaemonObserved = true;
                file.Bytes = progress.Bytes;
                if (progress.Total is { } total) file.Total = total;
                if (progress.ResumedFrom is { } offset) file.ResumedFrom = offset;
                if (job.Stop.IsCancellationRequested)
                {
                    if (file.State is TransferFileState.Transferring or TransferFileState.Resuming)
                        file.State = TransferFileState.Cancelling;
                    if (!cancelSent)
                    {
                        cancelSent = true;
                        await api.Cancel(file.Id, ct);
                    }
                }
                else
                {
                    string totalText = progress.Total is { } size ? $" / {size:N0}" : "";
                    ReportFileStatus(tab, $"{label} · {progress.Bytes:N0}{totalText} B");
                }
            }
            catch (Exception) when (ct.IsCancellationRequested) { return; }
            catch (HttpRequestException error) when (error.StatusCode == System.Net.HttpStatusCode.NotFound)
            {
                // The transfer can be between starting and registration, or already complete.
            }
            catch (Exception error)
            {
                if (cancelSent) ReportFileStatus(tab, $"取消结果待确认 · {error.Message}");
            }
        }
    }
}
