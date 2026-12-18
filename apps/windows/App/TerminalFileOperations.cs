using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private async void CreateFileDirectory(object sender, RoutedEventArgs e)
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

    private async void RenameFileEntry(object sender, RoutedEventArgs e)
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

    private async void DeleteFileEntries(object sender, RoutedEventArgs e)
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

    private async void StartFileTransfer(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || tab.Files.Working || FileApi(tab) is not { } api) return;
        bool upload = !Equals((sender as FrameworkElement)?.Tag, "remote");
        var files = tab.Files;
        var entries = SelectedFiles(upload ? FileLocalList : FileRemoteList);
        if (!files.Local.Settled || !files.Remote.Settled || entries.Length == 0) return;
        try
        {
            var plan = PlanTransfer(files, entries, upload);
            if (plan.Replacements.Count > 0 &&
                !await ConfirmTerminalAction($"{(upload ? "上传" : "下载")} · {tab.Label}",
                    $"{(upload ? plan.Remote : plan.Local)}\n替换以下文件？\n{string.Join("\n", plan.Replacements)}", "替换"))
                return;
            // Plan and API were captured before confirmation. A later UI
            // selection cannot change either side of the move.
            if (files.Working || FileApi(tab) == null) return;
            await TransferFiles(tab, api, plan);
        }
        catch (Exception error) { ReportFileStatus(tab, error.Message); }
    }

    private static FileTransferPlan PlanTransfer(TerminalFileWorkspace files, TerminalFileEntry[] entries, bool upload)
    {
        var destination = files.Browser(upload);
        var equality = upload ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase;
        var replacements = new HashSet<string>(StringComparer.Ordinal);
        var names = new HashSet<string>(equality);
        foreach (var entry in entries)
        {
            if (!entry.Transferable) throw new IOException($"无法复制链接或特殊文件 · {entry.Name}");
            _ = WindowsTerminalFiles.Join(false, files.Local.Path, entry.Name);
            _ = WindowsTerminalFiles.Join(true, files.Remote.Path, entry.Name);
            if (!names.Add(entry.Name)) throw new IOException($"多个源文件对应同一个目标名 · {entry.Name}");
            var existing = destination.Entries.FirstOrDefault(item => equality.Equals(item.Name, entry.Name));
            if (existing == null) continue;
            if (!entry.Regular || !existing.Regular) throw new IOException($"目标已有同名目录或链接 · {entry.Name}");
            replacements.Add(entry.Name);
        }
        return new(upload, files.Local.Path, files.Remote.Path, entries, replacements);
    }

    private async Task TransferFiles(TerminalPane tab, TerminalFileApi api, FileTransferPlan plan)
    {
        using var job = new FileTransferJob(plan);
        var files = tab.Files;
        files.Transfer = job;
        files.Working = true;
        string action = plan.Upload ? "上传" : "下载";
        SyncFiles();
        try
        {
            foreach (var entry in plan.Entries)
            {
                RequireTransfer(tab, job);
                var local = WindowsTerminalFiles.Join(false, plan.Local, entry.Name);
                var remote = WindowsTerminalFiles.Join(true, plan.Remote, entry.Name);
                string label = $"{action} {job.Completed + 1}/{plan.Entries.Length} · {entry.Name}";
                ReportFileStatus(tab, label);
                if (!entry.Directory)
                {
                    await TransferStep(tab, job, plan.Entries.Length > 1, label,
                        () => CopyFile(tab, api, job, local, remote, plan.Replacements.Contains(entry.Name), label));
                }
                else
                {
                    var steps = await ReadTree(tab, api, job, new CopyEntry(local, remote, true, 0), label);
                    for (int i = 0; i < steps.Count; i++)
                    {
                        var step = steps[i];
                        string detail = $"{label} · {i + 1}/{steps.Count}";
                        ReportFileStatus(tab, detail);
                        await TransferStep(tab, job, true, detail, () => step.Directory
                            ? ApplyFileChange(plan.Upload, api, new("mkdir", plan.Upload ? step.Remote : step.Local))
                            : CopyFile(tab, api, job, step.Local, step.Remote, false, detail));
                    }
                }
                job.Completed++;
            }
            ReportFileStatus(tab, $"{action}完成 · {job.Completed} 项");
        }
        catch (Exception ex)
        {
            bool cancelled = job.Stop.IsCancellationRequested &&
                (ex is OperationCanceledException or HttpRequestException { StatusCode: System.Net.HttpStatusCode.Gone });
            string detail = cancelled ? "传输已停止" : ex.Message;
            // A cancelled or interrupted transfer can be continued; a refusal (409, 400) cannot,
            // because the daemon rejected the request rather than leaving a partial behind.
            if ((cancelled || ex is HttpRequestException { StatusCode: null }) && plan.Entries.Length == 1)
            {
                var only = plan.Entries[0];
                job.ResumableFile = only.Name;
                job.ResumableLocal = WindowsTerminalFiles.Join(false, plan.Local, only.Name);
                job.ResumableRemote = WindowsTerminalFiles.Join(true, plan.Remote, only.Name);
                job.ResumableReplace = plan.Replacements.Contains(only.Name);
                detail += " · 可继续传输";
            }
            ReportFileStatus(tab, $"{action}已完成 {job.Completed}/{plan.Entries.Length} 项 · {detail}");
        }
        finally
        {
            files.Transfer = null;
            files.Working = false;
            if (!files.Closed)
            {
                _ = ReadFiles(tab, files.Local, files.Local.Path);
                if (FileApi(tab) != null && job.RefreshAfter <= DateTime.UtcNow)
                    _ = ReadFiles(tab, files.Remote, files.Remote.Path);
            }
            SyncFiles();
        }
    }

    /// <summary>
    /// PW07: retries the one file the failed job left resumable. The plan, the paths and the
    /// replace flag are the captured ones, so a later selection cannot redirect the retry.
    /// </summary>
    private async void ResumeFileTransfer(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { } tab || tab.Files.Working || tab.Files.Transfer is not { CanResume: true } previous)
            return;
        if (FileApi(tab) is not { } api) { ReportFileStatus(tab, "等待 SSH 终端连接"); return; }
        if (!tab.Source.Supports("sftp.terminal.resume"))
        {
            ReportFileStatus(tab, "当前 daemon 未声明断点续传能力");
            return;
        }
        var entry = previous.Plan.Entries.FirstOrDefault(item => item.Name == previous.ResumableFile);
        if (entry == null || previous.ResumableLocal == null || previous.ResumableRemote == null)
        {
            ReportFileStatus(tab, "无法确定继续传输的目标，请重新开始");
            return;
        }
        bool upload = previous.Plan.Upload;
        string local = previous.ResumableLocal, remote = previous.ResumableRemote;
        bool replace = previous.ResumableReplace;
        var plan = new FileTransferPlan(upload, previous.Plan.Local, previous.Plan.Remote, [entry],
            replace ? new HashSet<string>(StringComparer.Ordinal) { entry.Name } : []);
        // The old job is spent: its cancellation source fired when it failed.
        previous.Dispose();
        tab.Files.Transfer = null;
        using var job = new FileTransferJob(plan);
        tab.Files.Transfer = job;
        tab.Files.Working = true;
        string label = $"继续{(upload ? "上传" : "下载")} · {entry.Name}";
        SyncFiles();
        ReportFileStatus(tab, label);
        try
        {
            await TransferStep(tab, job, false, label, () => CopyFile(tab, api, job, local, remote, replace, label, resume: true));
            ReportFileStatus(tab, $"{(upload ? "上传" : "下载")}已完成 · {entry.Name}（已续传）");
        }
        catch (Exception ex)
        {
            ReportFileStatus(tab, $"{label} 失败 · {ex.Message}");
        }
        finally
        {
            tab.Files.Transfer = null;
            tab.Files.Working = false;
            if (!tab.Files.Closed)
            {
                _ = ReadFiles(tab, tab.Files.Local, tab.Files.Local.Path);
                if (FileApi(tab) != null) _ = ReadFiles(tab, tab.Files.Remote, tab.Files.Remote.Path);
            }
            SyncFiles();
        }
    }

    private void CancelFileTransfer(object sender, RoutedEventArgs e)
    {
        if (currentPane is not { Files.Transfer: { } job } tab) return;
        job.Stop.Cancel();
        ReportFileStatus(tab, "正在取消传输…");
    }

    private void RequireTransfer(TerminalPane tab, FileTransferJob job)
    {
        job.Stop.Token.ThrowIfCancellationRequested();
        if (FileApi(tab) == null) throw new IOException("原终端已断开，请核对文件");
    }

    private async Task<T> TransferStep<T>(TerminalPane tab, FileTransferJob job, bool canWait, string label, Func<Task<T>> step)
    {
        for (int waited = 0; ; waited++)
        {
            RequireTransfer(tab, job);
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

    private sealed record CopyEntry(string Local, string Remote, bool Directory, int Depth);

    private async Task<List<CopyEntry>> ReadTree(TerminalPane tab, TerminalFileApi api, FileTransferJob job,
        CopyEntry root, string label)
    {
        var items = new List<CopyEntry> { root };
        for (int i = 0; i < items.Count; i++)
        {
            var directory = items[i];
            if (!directory.Directory) continue;
            RequireTransfer(tab, job);
            if (directory.Depth >= 64) throw new IOException("目录深度超过 64 层");
            var listing = await TransferStep(tab, job, true, label,
                () => ListFiles(!job.Plan.Upload, job.Plan.Upload ? directory.Local : directory.Remote,
                    api, job.Stop.Token));
            foreach (var entry in listing.Entries)
            {
                if (!entry.Transferable) throw new IOException($"目录包含链接或特殊文件 · {entry.Name}");
                items.Add(new(WindowsTerminalFiles.Join(false, directory.Local, entry.Name),
                    WindowsTerminalFiles.Join(true, directory.Remote, entry.Name), entry.Directory, directory.Depth + 1));
                if (items.Count > 10_000) throw new IOException("单个目录最多传输 10,000 项");
            }
        }
        return items;
    }

    private async Task CopyFile(TerminalPane tab, TerminalFileApi api, FileTransferJob job,
        string local, string remote, bool replace, string label, bool resume = false)
    {
        var id = Guid.NewGuid();
        // HTTP stays alive to report the actual outcome. Cancelling a transfer
        // means asking the daemon to cancel this ID, not aborting the response.
        // PA03: `resume` continues from the daemon's partial for this destination.
        var copy = api.Run(new(job.Plan.Upload ? "upload" : "download", remote, LocalPath: local,
            TransferId: id, Replace: replace, Resume: resume ? true : null), CancellationToken.None);
        using var stopPolling = new CancellationTokenSource();
        var poll = PollFileProgress(tab, api, job, label, id, stopPolling.Token);
        try { await copy; }
        finally
        {
            stopPolling.Cancel();
            await poll;
        }
    }

    private async Task PollFileProgress(TerminalPane tab, TerminalFileApi api, FileTransferJob job,
        string label, Guid id, CancellationToken ct)
    {
        bool cancelSent = false;
        while (!ct.IsCancellationRequested && !tab.Files.Closed)
        {
            try
            {
                await Task.Delay(250, ct);
                var progress = await api.Progress(id, ct);
                if (job.Stop.IsCancellationRequested)
                {
                    if (!cancelSent)
                    {
                        cancelSent = true;
                        await api.Cancel(id, ct);
                    }
                }
                else
                {
                    string total = progress.Total is { } size ? $" / {size:N0}" : "";
                    ReportFileStatus(tab, $"{label} · {progress.Bytes:N0}{total} B");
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
