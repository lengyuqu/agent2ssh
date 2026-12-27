using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private readonly ConditionalWeakTable<TransferTask, DirectoryMergeRun> directoryMerges = new();

    private sealed class DirectoryMergeRun(DirectoryMergePlan plan, IReadOnlyList<DirectoryMergeStep> steps)
    {
        internal DirectoryMergePlan Plan { get; } = plan;
        internal IReadOnlyList<DirectoryMergeStep> Steps { get; } = steps;
        internal HashSet<int> Excluded { get; } = [];
        internal HashSet<int> UnknownDirectories { get; } = [];
        internal int Next { get; set; }
        internal int? ReviewRow { get; set; }
        internal int Completed { get; set; }
        internal int Skipped => Plan.Rows.Count - Steps.Count + Excluded.Count;
    }

    private async void PreviewDirectoryMerge(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || tab.Files.Working || !tab.Files.Local.Settled || !tab.Files.Remote.Settled ||
            !tab.Source.Supports("sftp.terminal.directory_copy") ||
            FileApi(tab) is not { } api || CurrentFileBinding(tab) is not { } binding) return;
        bool upload = ReferenceEquals(sender, FileMergeUpload);
        var entries = SelectedFiles(upload ? FileLocalList : FileRemoteList);
        if (!entries.Any(entry => entry.Directory) || entries.Any(entry => !entry.Transferable)) return;
        var files = tab.Files;
        string local = files.Local.Path;
        string remote = files.Remote.Path;
        long localRevision = files.Local.Revision, remoteRevision = files.Remote.Revision;
        string action = upload ? "合并上传" : "合并下载";
        using var stop = new CancellationTokenSource();
        files.MergePreparation = stop;
        files.Working = true;
        ReportFileStatus(tab, $"正在读取{action}预览…");
        SyncFiles();
        TransferTask? accepted = null;
        try
        {
            string canonicalLocal = await Task.Run(() => DirectoryMergeLocal.CanonicalDirectory(local), stop.Token);
            var plan = await DirectoryMergePlan.Build(upload, upload ? canonicalLocal : remote,
                upload ? remote : canonicalLocal, entries,
                (side, path) => ReadMergeStep(() => CheckedMergeList(side, path, api, stop.Token)),
                (side, path) => ReadMergeStep(() => side ? api.DirectoryFingerprint(path, stop.Token) :
                    Task.Run(() => DirectoryMergeLocal.Fingerprint(path), stop.Token)),
                path => ReadMergeStep(() => Task.Run(() => DirectoryMergeLocal.Version(path), stop.Token)));
            RequirePreview();
            var choices = new Dictionary<int, DirectoryMergeChoice>();
            var content = DirectoryMergePreviewFields(tab, plan, choices, action);
            if (files.Task is { } previous && (previous.CanContinue || previous.CanVerify || HasDirectoryMergeRemaining(previous)))
                content.Children.Insert(1, new TextBlock
                {
                    Text = "开始合并会替换此窗格的继续记录。请先核对需要保留的任务。",
                    TextWrapping = TextWrapping.Wrap
                });
            IReadOnlyList<DirectoryMergeStep>? steps = null;
            bool confirmed = await EditDialog($"{action}预览 · {tab.Label}", "开始合并", content, () =>
            {
                RequirePreview();
                steps = plan.Resolve(choices);
                return Task.CompletedTask;
            }, stop.Token);
            if (!confirmed || steps == null)
            {
                ReportFileStatus(tab, "已取消合并 · 未派发写入");
                return;
            }
            RequirePreview();
            if (steps.Count == 0)
            {
                ReportFileStatus(tab, $"已跳过 {plan.Rows.Count} 项 · 未派发写入");
                return;
            }
            bool resume = tab.Source.Supports("sftp.terminal.resume");
            accepted = new TransferTask(binding, tab.Label, upload, canonicalLocal, remote, plan.Rows.Count, resume)
                { IsDirectoryMerge = true };
            foreach (var step in steps)
            {
                var row = plan.Rows[step.Row];
                string fromLocal = upload ? row.Source : step.Destination;
                string fromRemote = upload ? step.Destination : row.Source;
                if (row.Entry.Directory)
                    accepted.Items.Add(new TransferDirectory(binding, step.Row, row.Relative, fromLocal, fromRemote,
                        row.Relative, expanded: true, isTopLevelRoot: row.Parent == null));
                else
                    accepted.Items.Add(new TransferFile(Guid.NewGuid(), binding, upload, fromLocal, fromRemote,
                        row.Relative, step.Choice == DirectoryMergeChoice.Overwrite, resume, row.Entry.Size,
                        step.Row, row.Relative, directoryChild: row.Parent != null));
            }
            directoryMerges.Add(accepted, new(plan, steps));
            files.Task = accepted;
        }
        catch (OperationCanceledException) { ReportFileStatus(tab, "已取消合并 · 未派发写入"); }
        catch (Exception error) { ReportFileStatus(tab, $"合并预览失败 · {error.Message}"); }
        finally
        {
            files.MergePreparation = null;
            files.Working = false;
            SyncFiles();
        }
        if (accepted != null) await RunTransferBatch(tab, api, accepted, continuing: false);

        void RequirePreview()
        {
            stop.Token.ThrowIfCancellationRequested();
            if (closed || exiting || currentPane != tab || CurrentFileBinding(tab) is not { } current || !binding.Matches(current) ||
                files.Local.Revision != localRevision || files.Remote.Revision != remoteRevision)
                throw new IOException("窗格、终端或目录已变化，请重新预览");
        }

        async Task<T> ReadMergeStep<T>(Func<Task<T>> read)
        {
            for (int waited = 0; ; waited++)
            {
                RequirePreview();
                try { return await read(); }
                catch (TerminalFileRateLimitException error) when (waited < 3)
                {
                    ReportFileStatus(tab, $"执行限额 · {error.Seconds} 秒后继续预览");
                    await Task.Delay(TimeSpan.FromSeconds(error.Seconds), stop.Token);
                }
            }
        }
    }

    private static StackPanel DirectoryMergePreviewFields(TerminalPane tab, DirectoryMergePlan plan,
        Dictionary<int, DirectoryMergeChoice> choices, string action)
    {
        var content = new StackPanel { Spacing = 8 };
        string summary = $"{action} · {tab.Label} · {tab.Host.Address}\n源 · {plan.Source}\n目标 · {plan.Destination}\n" +
            $"{plan.Rows.Count} 项 · {plan.Rows.Count(row => row.Conflict)} 冲突 · 冲突默认跳过";
        var header = new TextBlock { Text = summary, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(header, "FileMergeSummary");
        AutomationProperties.SetHelpText(header, summary);
        content.Children.Add(header);
        var bulk = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        content.Children.Add(bulk);
        var rows = new StackPanel { Spacing = 6 };
        content.Children.Add(rows);
        var navigation = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var previous = MergeButton("上一页", "FileMergePrevious");
        var next = MergeButton("下一页", "FileMergeNext");
        var pageLabel = new TextBlock { VerticalAlignment = VerticalAlignment.Center };
        navigation.Children.Add(previous);
        navigation.Children.Add(next);
        navigation.Children.Add(pageLabel);
        const int pageSize = 24;
        int page = 0, pages = (plan.Rows.Count + pageSize - 1) / pageSize;
        if (pages > 1) content.Children.Add(navigation);
        previous.Click += (_, _) => { page--; Paint(); };
        next.Click += (_, _) => { page++; Paint(); };
        foreach (var option in Enum.GetValues<DirectoryMergeChoice>())
        {
            var button = MergeButton(option switch
            {
                DirectoryMergeChoice.Skip => "全部跳过",
                DirectoryMergeChoice.Overwrite => "覆盖普通文件",
                _ => "为可复制项保留两份"
            }, $"FileMergeBulk{option}");
            button.IsEnabled = plan.Rows.Any(row => row.Conflict && row.Allows(option));
            button.Click += (_, _) =>
            {
                for (int index = 0; index < plan.Rows.Count; index++)
                    if (plan.Rows[index].Conflict && plan.Rows[index].Allows(option)) choices[index] = option;
                Paint();
            };
            bulk.Children.Add(button);
        }
        Paint();
        return content;

        void Paint()
        {
            rows.Children.Clear();
            previous.IsEnabled = page > 0;
            next.IsEnabled = page + 1 < pages;
            pageLabel.Text = $"{page + 1}/{pages}";
            for (int index = page * pageSize; index < Math.Min(plan.Rows.Count, (page + 1) * pageSize); index++)
            {
                int captured = index;
                var row = plan.Rows[index];
                string detail = row.Conflict ? $"冲突 · {MergeKind(row.Entry)} → {(row.Existing is { } existing ? MergeKind(existing) : "跳过")}" :
                    row.ReusesDirectory ? "沿用目标目录" : row.Entry.Directory ? row.Empty ? "新建空目录" : "新建目录" : $"复制文件 · {row.Entry.Detail}";
                var description = new TextBlock { Text = $"{row.Relative} · {detail}", TextWrapping = TextWrapping.Wrap };
                AutomationProperties.SetAutomationId(description, $"FileMergeRow{index}");
                AutomationProperties.SetHelpText(description, description.Text);
                rows.Children.Add(description);
                if (!row.Conflict) continue;
                var options = Enum.GetValues<DirectoryMergeChoice>().Where(row.Allows).ToArray();
                var box = new ComboBox { ItemsSource = options.Select(MergeChoiceTitle).ToArray() };
                AutomationProperties.SetAutomationId(box, $"FileMergeChoice{index}");
                AutomationProperties.SetName(box, $"处理 {row.Relative}");
                box.SelectedIndex = Array.IndexOf(options, choices.GetValueOrDefault(index));
                box.IsEnabled = options.Length > 1;
                box.SelectionChanged += (_, _) =>
                {
                    if (box.SelectedIndex >= 0) choices[captured] = options[box.SelectedIndex];
                };
                rows.Children.Add(box);
            }
        }
    }

    private static Button MergeButton(string title, string id)
    {
        var button = new Button { Content = title };
        AutomationProperties.SetAutomationId(button, id);
        return button;
    }

    private static string MergeKind(TerminalFileEntry entry) => entry.Kind switch
    {
        "directory" => "目录", "regular" => "普通文件", "symlink" => "链接", _ => "特殊文件"
    };

    private static string MergeChoiceTitle(DirectoryMergeChoice choice) => choice switch
    {
        DirectoryMergeChoice.Overwrite => "覆盖普通文件", DirectoryMergeChoice.KeepBoth => "保留两份", _ => "跳过"
    };

    private static async Task<TerminalFileListing> CheckedMergeList(bool remote, string path, TerminalFileApi api, CancellationToken ct)
    {
        var listing = remote ? await api.List(path, ct) : await Task.Run(() => DirectoryMergeLocal.List(path), ct);
        if (!string.Equals(path, listing.Path, StringComparison.Ordinal)) throw DirectoryMergePlan.Changed(path);
        return listing;
    }

    private bool HasDirectoryMergeRemaining(TransferTask task) =>
        directoryMerges.TryGetValue(task, out var merge) && merge.Next < merge.Steps.Count;

    private async Task ContinueDirectoryMerge(TerminalPane tab, TerminalFileApi api, TransferTask task, DirectoryMergeRun run)
    {
        if (run.Next >= run.Steps.Count) return;
        if (run.ReviewRow is int row)
        {
            var field = new StackPanel { Spacing = 8 };
            field.Children.Add(new TextBlock
            {
                Text = $"{run.Plan.Rows[row].Relative}\n{task.BatchFailure}\n" +
                    "继续前会核对原预览。可跳过此项及其子项，继续其余项目。",
                TextWrapping = TextWrapping.Wrap
            });
            var skip = new CheckBox { Content = "跳过此项及其子项" };
            AutomationProperties.SetAutomationId(skip, "FileMergeSkipChanged");
            field.Children.Add(skip);
            if (!await EditDialog($"复核合并 · {tab.Label}", "核对并继续", field, () => Task.CompletedTask, CancellationToken.None))
                return;
            if (tab.Files.Working || tab.Files.Task != task || !BindingAlive(tab, task)) return;
            if (skip.IsChecked == true)
            {
                var excluded = run.Excluded;
                excluded.Add(row);
                for (int index = run.Next; index < run.Steps.Count; index++)
                {
                    var step = run.Steps[index];
                    if (step.Parent is int parent && excluded.Contains(parent)) excluded.Add(step.Row);
                    if (!excluded.Contains(step.Row)) continue;
                    if (task.Items[index] is TransferFile { State: not TransferFileState.Unconfirmed } file)
                        file.State = TransferFileState.Skipped;
                    if (task.Items[index] is TransferDirectory directory && !run.UnknownDirectories.Contains(step.Row))
                        directory.State = TransferDirectoryState.Skipped;
                }
            }
        }
        run.ReviewRow = null;
        task.BatchFailure = null;
        task.BatchCancelled = false;
        await RunTransferBatch(tab, api, task, continuing: true);
    }

    private async Task ExecuteDirectoryMerge(TerminalPane tab, TerminalFileApi api, FileTransferJob job, DirectoryMergeRun run)
    {
        var task = job.Task;
        for (; run.Next < run.Steps.Count; run.Next++)
        {
            RequireTransfer(tab, job);
            var step = run.Steps[run.Next];
            var row = run.Plan.Rows[step.Row];
            if (run.Excluded.Contains(step.Row)) continue;
            string label = $"{task.Action} {run.Next + 1}/{run.Steps.Count} · {row.Relative}";
            ReportFileStatus(tab, label);
            job.ActiveDirectory = task.Items[run.Next] as TransferDirectory;
            job.ActiveFile = task.Items[run.Next] as TransferFile;
            bool dispatching = false;
            try
            {
                if (run.UnknownDirectories.Contains(step.Row))
                    throw new ManagementResultUnknownException(new IOException("上次目录创建结果待确认"));
                if (job.ActiveFile is { Attempts: > 0 } attempted)
                {
                    await TransferStep(tab, job, true, label, () => InspectMergeReceipt(api, attempted, job.Stop.Token));
                    if (attempted.State == TransferFileState.Done)
                    {
                        run.Completed++;
                        continue;
                    }
                    if (attempted.State == TransferFileState.Unconfirmed)
                        throw new ManagementResultUnknownException(new IOException(attempted.Reason));
                }
                await TransferStep(tab, job, true, label, async () =>
                {
                    dispatching = false;
                    await ValidateMergeStep(tab, api, job, run, step, row);
                    RequireTransfer(tab, job);
                    if (job.ActiveDirectory is { } directory)
                    {
                        if (row.ReusesDirectory)
                        {
                            _ = await CheckedMergeList(task.Upload, step.Destination, api, job.Stop.Token);
                            directory.State = TransferDirectoryState.Reused;
                            return;
                        }
                        dispatching = true;
                        directory.State = TransferDirectoryState.Creating;
                        var request = new TerminalFileRequest("mkdir", step.Destination, DirectoryCopy: new());
                        if (task.Upload) await api.Run(request, CancellationToken.None);
                        else await Task.Run(() =>
                        {
                            DirectoryMergeLocal.RequireDirectory(Path.GetDirectoryName(step.Destination)!);
                            WindowsTerminalFiles.Change(request);
                        });
                        directory.State = TransferDirectoryState.Created;
                    }
                    else if (job.ActiveFile is { } file)
                    {
                        dispatching = true;
                        file.BeginAttempt(file.Attempts > 0);
                        var condition = new DirectoryCopyCondition(row.Version, file.Replace ? row.OverwriteHash : null);
                        await CopyFile(tab, api, job, file, label, condition);
                    }
                });
                run.Completed++;
            }
            catch (Exception error)
            {
                bool stopping = job.Stop.IsCancellationRequested;
                bool unknown = error is ManagementResultUnknownException;
                bool changed = error is DirectoryMergeChangedException ||
                    error is DaemonApiException { StatusCode: HttpStatusCode.Conflict };
                if (job.ActiveFile is { } file)
                {
                    if (dispatching || unknown) file.State = FileTransferFailure.Classify(error, file.ResumeCapable, stopping);
                    else file.State = stopping ? TransferFileState.Cancelled : TransferFileState.Failed;
                    file.Reason = error.Message;
                }
                if (job.ActiveDirectory is { } directory)
                {
                    if (unknown && dispatching) run.UnknownDirectories.Add(step.Row);
                    directory.State = stopping ? TransferDirectoryState.Cancelled : TransferDirectoryState.Failed;
                    directory.Reason = error.Message;
                }
                task.BatchUnconfirmed = run.UnknownDirectories.Count > 0;
                task.BatchFailure = $"{row.Relative} · {error.Message}";
                if (changed || unknown || (!dispatching && !stopping)) run.ReviewRow = step.Row;
                if (changed) throw DirectoryMergePlan.Changed(row.Relative);
                throw;
            }
        }
        job.ActiveFile = null;
        job.ActiveDirectory = null;
    }

    private async Task ValidateMergeStep(TerminalPane tab, TerminalFileApi api, FileTransferJob job,
        DirectoryMergeRun run, DirectoryMergeStep step, DirectoryMergeRow row)
    {
        bool upload = run.Plan.Upload;
        var ct = job.Stop.Token;
        string sourceParent = WindowsTerminalFiles.Parent(!upload, row.Source);
        var sourceListing = await CheckedMergeList(!upload, sourceParent, api, ct);
        string targetParent = WindowsTerminalFiles.Parent(upload, step.Destination);
        var targetListing = await CheckedMergeList(upload, targetParent, api, ct);
        RequireTransfer(tab, job);
        if (!sourceListing.Entries.Any(entry => entry.Name == row.Entry.Name && entry.Kind == row.Entry.Kind))
            throw DirectoryMergePlan.Changed(row.Source);
        var target = targetListing.Entries.FirstOrDefault(entry => DirectoryMergePlan.Comparer(upload).Equals(entry.Name,
            upload ? step.Destination[(step.Destination.LastIndexOf('/') + 1)..] : Path.GetFileName(step.Destination)));
        if (step.Expected == null ? target != null : target?.Kind != step.Expected.Kind || target?.Name != step.Expected.Name)
            throw DirectoryMergePlan.Changed(step.Destination);
        if (step.Choice == DirectoryMergeChoice.Overwrite)
        {
            string actual = upload ? await api.DirectoryFingerprint(step.Destination, ct) :
                await Task.Run(() => DirectoryMergeLocal.Fingerprint(step.Destination), ct);
            if (!string.Equals(actual, row.OverwriteHash, StringComparison.Ordinal))
                throw DirectoryMergePlan.Changed(step.Destination);
        }
        if (row.Entry.Regular)
        {
            var version = upload ? await Task.Run(() => DirectoryMergeLocal.Version(row.Source), ct) :
                DirectoryMergePlan.Version(sourceListing.Entries.Single(entry => entry.Name == row.Entry.Name));
            if (version != row.Version) throw DirectoryMergePlan.Changed(row.Source);
        }
    }

    private static async Task InspectMergeReceipt(TerminalFileApi api, TransferFile file, CancellationToken ct)
    {
        var found = await api.LookupTransfer(file.Id, ct);
        var receipt = found.Transfer;
        if (receipt != null && (receipt.TransferId != file.Id || receipt.TerminalId != file.Binding.TerminalId ||
            receipt.Host != file.Binding.Host || receipt.Operation.Path != file.RemotePath ||
            receipt.Operation.LocalPath != file.LocalPath || receipt.Operation.Operation != (file.Upload ? "upload" : "download")))
        {
            file.State = TransferFileState.Unconfirmed;
            file.Reason = "daemon 回执的目标绑定与原合并不一致";
            return;
        }
        string? status = receipt?.Status ?? found.PreviousStatus;
        switch (status)
        {
            case "succeeded":
                file.Complete(0, receipt?.Bytes ?? file.KnownSize);
                return;
            case "failed":
            case "paused":
                file.State = file.ResumeCapable ? TransferFileState.Resumable : TransferFileState.Failed;
                file.Reason = "daemon 已确认上次写入未完成";
                return;
            case null when !found.Unavailable && file.State != TransferFileState.Unconfirmed:
                return;
            default:
                file.State = TransferFileState.Unconfirmed;
                file.Reason = status is "running" or "active" ? "上次写入仍在进行，请稍后核对" : "无法确认上次写入";
                return;
        }
    }

    private async Task ReconcileDirectoryMerge(TransferTask task, TerminalFileApi api, CancellationToken ct)
    {
        foreach (var file in task.Files.Where(file => file.State == TransferFileState.Unconfirmed && file.Attempts > 0))
            await InspectMergeReceipt(api, file, ct);
        if (!directoryMerges.TryGetValue(task, out var run)) return;
        foreach (int row in run.UnknownDirectories)
        {
            int index = task.Items.FindIndex(item => item.TopLevel == row);
            if (index < 0 || task.Items[index] is not TransferDirectory directory) continue;
            var step = run.Steps[index];
            string parent = WindowsTerminalFiles.Parent(task.Upload, step.Destination);
            var listing = await CheckedMergeList(task.Upload, parent, api, ct);
            string name = task.Upload ? step.Destination[(step.Destination.LastIndexOf('/') + 1)..] : Path.GetFileName(step.Destination);
            var entry = listing.Entries.FirstOrDefault(entry => DirectoryMergePlan.Comparer(task.Upload).Equals(entry.Name, name));
            directory.Reason = entry == null ? "目标尚未出现，目录创建结果仍待确认" :
                $"目前目标为{MergeKind(entry)}，目录创建结果仍待确认";
        }
    }
}
