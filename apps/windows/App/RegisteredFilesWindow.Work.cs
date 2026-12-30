using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed partial class RegisteredFilesWindow
{
    private readonly ComboBox runPicker = Id(new ComboBox { PlaceholderText = "传输批次", MinWidth = 190 }, "Run");
    private readonly ListView queueRows = Id(new ListView { SelectionMode = ListViewSelectionMode.Single }, "QueueRows");
    private readonly TextBlock queueStatus = Status("QueueStatus");
    private readonly Button pause = Button("暂停文件", "Pause");
    private readonly Button resume = Button("继续", "Resume");
    private readonly Button cancel = Button("取消剩余", "Cancel");
    private readonly Button readback = Button("核对回执", "Readback");
    private readonly Button review = Button("标记已核对…", "Review");
    private readonly Button remove = Button("移除批次…", "Remove");
    private readonly Button batchReport = Button("批处理回执…", "BatchReport");
    private bool paintingQueue;
    private RegisteredFilesRun? shownRun;

    private async Task PrepareCopy(bool isUpload)
    {
        if (source is not { } current || target is not { } selected || link is not { } attached ||
            local.Listing is not { } here || remote.Listing is not { } there ||
            !selected.Inventory.CanStream || queue.Busy || queue.HasUnknown) return;
        var entries = (isUpload ? local : remote).Selected;
        if (entries.Length == 0 || !AllowsTransfer(isUpload, there.Path, entries)) return;
        bool useParallel = parallel.IsChecked == true;
        await Perform(async ct =>
        {
            if (entries.Any(entry => entry.Directory) && !selected.Inventory.CanCreateDirectories)
                throw new IOException("该登记服务缺少绑定目录复制能力，请更新 daemon。");
            SetStatus("正在预览文件和目标冲突…");
            var planner = new RegisteredFilesPlanner(current, selected, attached);
            var ssh = ManagedFileEndpoint.Remote(planner.Route);
            var pc = ManagedFileEndpoint.Local;
            var from = new ManagedFileBatchSource(isUpload ? pc : ssh, isUpload ? here.Path : there.Path, entries,
                selected.Binding.Peer.InstanceId!.Value, current.IdentityKey);
            var preview = await ManagedFilePlanner.BuildAsync(planner, from, isUpload ? ssh : pc,
                isUpload ? there.Path : here.Path, ct);
            CheckOwner(current, ct);
            var review = preview.Preview ?? throw new IOException("缺少复制预览。");
            var choiceViews = new List<ComboBox>();
            var panel = new StackPanel { Spacing = 8 };
            panel.Children.Add(Paragraph($"{selected.Label}\n{preview.SourceDirectory} → {preview.DestinationDirectory}\n" +
                $"{review.Steps.Count(step => step.Entry.Regular)} 个文件 · {review.Steps.Count(step => step.Entry.Directory)} 个目录" +
                $" · {(useParallel ? "最多三个文件并行" : "逐个传输")}"));
            foreach (var (conflict, index) in review.Conflicts.Select((value, index) => (value, index)))
            {
                var picker = Id(new ComboBox { Header = $"已有同名项目 · {conflict.RelativePath}", SelectedIndex = 0 }, $"Conflict{index}");
                picker.ItemsSource = conflict.CanReplace ? new[] { "跳过", "保留两份", "替换目标文件" } : new[] { "跳过", "保留两份" };
                picker.SelectedIndex = 0;
                choiceViews.Add(picker);
                panel.Children.Add(picker);
                panel.Children.Add(Paragraph($"保留两份时保存到 {conflict.Alternate}"));
            }
            if (review.Conflicts.Length == 0)
                panel.Children.Add(Paragraph(string.Join("\n", review.Steps.Take(12).Select(step => step.RelativePath))));
            if (!await Confirm(isUpload ? "确认上传到登记主机" : "确认下载到本机", Scroller(panel), "加入后台队列", "TransferConfirm"))
            {
                SetStatus("已取消传输预览。");
                return;
            }
            var choices = choiceViews.Select((picker, index) => (index, choice: picker.SelectedIndex switch
            {
                1 => ManagedConflictChoice.KeepBoth, 2 => ManagedConflictChoice.Replace, _ => ManagedConflictChoice.Skip
            })).ToDictionary(item => item.index, item => item.choice);
            var confirmed = await ManagedFilePlanner.ConfirmAsync(planner, preview, choices, ct);
            CheckOwner(current, ct);
            if (confirmed.ItemCount == 0) { SetStatus("没有需要传输的项目。"); return; }
            queue.Start(current, RegisteredTransferPlan.From(selected, confirmed, attached.HostKey), useParallel);
            SetStatus("已加入后台队列。目录可手动刷新。");
        }, timeoutSeconds: 600);
    }

    private string[] SelectedBatchPaths() => remote.Listing is not { } listing ? [] :
        remote.Selected.Select(entry => RegisteredFilesPath.Join(listing.Path, entry.Name)).ToArray();

    private async Task OpenBatch(string[] paths)
    {
        if (source is not { } current || target is not { } selected || link == null || queue.Busy || queue.HasUnknown)
        {
            SetStatus("请完成当前队列后再预填批处理。");
            return;
        }
        if (!selected.Inventory.CanBatch)
        {
            SetStatus("当前登记或服务版本不支持绑定 SSH 路由的有序批处理。");
            return;
        }
        var listing = remote.Listing;
        var entries = listing?.Entries.ToDictionary(entry => RegisteredFilesPath.Join(listing.Path, entry.Name), StringComparer.Ordinal) ?? [];
        var panel = new StackPanel { Spacing = 8 };
        string[] operations = ["查看属性", "读取内容", "校验 SHA-256", "永久删除"];
        var action = Id(new ComboBox { Header = "默认操作" }, "BatchAction");
        action.ItemsSource = paths.All(entries.ContainsKey) ? operations : operations[..3];
        action.SelectedIndex = 0;
        panel.Children.Add(Paragraph(selected.Label));
        panel.Children.Add(Paragraph("按下列顺序执行，遇到首个失败即停止。目录删除会永久移除其内容。"));
        panel.Children.Add(action);
        var overrides = paths.Select((path, index) => Id(new ComboBox
        {
            Header = $"{index + 1}. {path}",
            ItemsSource = new[] { "使用默认操作" }.Concat(entries.ContainsKey(path) ? operations : operations[..3]).ToArray(),
            SelectedIndex = 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        }, $"BatchItem{index}")).ToArray();
        foreach (var picker in overrides) panel.Children.Add(picker);
        await Perform(async ct =>
        {
            if (!await Confirm("确认有序文件批处理", Scroller(panel), "执行所选操作", "BatchConfirm")) return;
            CheckOwner(current, ct);
            var steps = paths.Select((path, index) => (Path: path, Operation:
                (overrides[index].SelectedIndex > 0 ? overrides[index].SelectedIndex - 1 : action.SelectedIndex) switch
                { 1 => "read", 2 => "checksum", 3 => "delete", _ => "stat" })).ToArray();
            var deletions = steps.Where(step => step.Operation == "delete").Select(step => step.Path).ToArray();
            if (deletions.Length > 0)
            {
                var attached = link ?? throw new DaemonInstanceChangedException();
                var latest = await attached.List(listing!.Path, ct);
                if (latest.Path != listing.Path || deletions.Any(path => !latest.Entries.Contains(entries[path])))
                    throw new IOException("所选项目已变化，请刷新后重新选择。");
                if (!await Confirm("永久删除所选项目", Paragraph(selected.Label + "\n" + string.Join("\n", deletions)),
                    "确认永久删除", "DeleteConfirm")) return;
                CheckOwner(current, ct);
                latest = await attached.List(listing.Path, ct);
                if (latest.Path != listing.Path || deletions.Any(path => !latest.Entries.Contains(entries[path])))
                    throw new IOException("所选项目已变化，请刷新后重新选择。");
                CheckOwner(current, ct);
            }
            queue.SubmitBatch(current, selected,
                RegisteredBatchRequest.Build(selected, steps, path => entries.GetValueOrDefault(path)?.Directory == true));
        });
    }

    private Grid BuildQueue()
    {
        var panel = new Grid { RowSpacing = 4 };
        panel.RowDefinitions.Add(new() { Height = GridLength.Auto });
        panel.RowDefinitions.Add(new() { Height = GridLength.Auto });
        panel.RowDefinitions.Add(new() { Height = new GridLength(1, GridUnitType.Star) });
        // Keep receipt recovery visible. The less frequent commands keep their own instances
        // and enabled-state bindings in a single flyout, even across a window resize.
        var more = Button("更多…", "QueueMore");
        var extra = new StackPanel { Spacing = 6, MinWidth = 168 };
        var flyout = new Flyout { Content = extra };
        foreach (var action in new[] { review, remove, batchReport })
        {
            action.HorizontalAlignment = HorizontalAlignment.Stretch;
            action.Click += (_, _) => flyout.Hide();
            extra.Children.Add(action);
        }
        more.Flyout = flyout;
        var controls = Bar(runPicker, pause, resume, cancel, readback, more);
        UiTheme.CompactInfo(queueStatus, 2);
        UiTheme.ToolLists(queueRows);
        panel.Children.Add(controls);
        Grid.SetRow(queueStatus, 1);
        panel.Children.Add(queueStatus);
        Grid.SetRow(queueRows, 2);
        panel.Children.Add(queueRows);
        runPicker.SelectionChanged += (_, _) =>
        {
            if (paintingQueue) return;
            shownRun = runPicker.SelectedItem is RunChoice choice ? choice.Run : null;
            QueueChanged();
        };
        queueRows.SelectionChanged += (_, _) => PaintQueueButtons();
        pause.Click += (_, _) =>
        {
            if (SelectedTransfer is { State: ManagedFileState.Running } row) row.PauseRequested = true;
            QueueChanged();
        };
        resume.Click += (_, _) => { if (shownRun is { } run) queue.Resume(run, SelectedTransfer); };
        cancel.Click += (_, _) => { shownRun?.CancelRemaining(); QueueChanged(); };
        readback.Click += async (_, _) =>
        {
            if (shownRun is { } run && SelectedTransfer is { } row) await queue.Reconcile(run, row);
        };
        review.Click += async (_, _) =>
        {
            var run = shownRun;
            var row = SelectedTransfer;
            if (await Confirm("标记结果已核对", Paragraph("请先在原目标上核对状态。标记后会关闭本项的回执追踪。"), "已核对", "ReviewConfirm"))
                queue.Acknowledge(run, row?.State == ManagedFileState.Unknown ? row : null);
        };
        remove.Click += async (_, _) =>
        {
            if (shownRun is { } run && await Confirm("移除批次", Paragraph("移除后将清理本机暂存文件，未完成的文件不能从此队列继续。"),
                "移除", "RemoveConfirm")) queue.Remove(run);
        };
        batchReport.Click += async (_, _) => await ShowBatchReport();
        return panel;
    }

    private RegisteredFileTransfer? SelectedTransfer => (queueRows.SelectedItem as TransferChoice)?.Row;

    private void QueueChanged()
    {
        if (closed) return;
        var latest = queue.Runs.FirstOrDefault();
        var selected = SelectedTransfer;
        paintingQueue = true;
        try
        {
            if (runPicker.Items.Count != queue.Runs.Count)
            {
                if (shownRun == null || latest?.Busy == true || !queue.Runs.Contains(shownRun)) shownRun = latest;
                var choices = queue.Runs.Select(run => new RunChoice(run)).ToArray();
                runPicker.ItemsSource = choices;
                runPicker.SelectedItem = choices.FirstOrDefault(choice => choice.Run == shownRun);
            }
            if (shownRun is { } run)
            {
                var choices = run.Rows.Select(row => new TransferChoice(row)).ToArray();
                queueRows.ItemsSource = choices;
                queueRows.SelectedItem = choices.FirstOrDefault(choice => choice.Row == selected);
                queueStatus.Text = $"{run.Plan.Target.Label} · 并行 {run.ActiveCount} · 峰值 {run.PeakCount} · " +
                    $"目录 {run.DirectoryCount}/{run.Plan.Directories.Length} · 文件 {run.Rows.Count(row => row.State == ManagedFileState.Succeeded)}/{run.Rows.Length}" +
                    (run.UnknownDirectory ? " · 创建目录结果待核对" : "") +
                    (run.Message is { } message ? $" · {message}" : "");
            }
            else
            {
                queueRows.ItemsSource = null;
                queueStatus.Text = queue.Batch?.Message ?? "后台队列为空。";
            }
        }
        finally { paintingQueue = false; Paint(); }
    }

    private void PaintQueueButtons()
    {
        var row = SelectedTransfer;
        var run = shownRun;
        bool free = !queue.Busy && prompt == null;
        bool current = run != null && run.Source == owner.RegisteredSettingsSource;
        pause.IsEnabled = row is { State: ManagedFileState.Running, PauseRequested: false };
        resume.IsEnabled = free && current && !queue.HasUnknown &&
            (row?.State == ManagedFileState.Paused || run!.Rows.Any(item => item.State == ManagedFileState.Waiting));
        cancel.IsEnabled = run != null && !run.Cancelled && (run.Busy || run.Rows.Any(item => item.State == ManagedFileState.Waiting));
        readback.IsEnabled = free && current && row?.State == ManagedFileState.Unknown;
        review.IsEnabled = free && (run?.UnknownDirectory == true || row?.State == ManagedFileState.Unknown);
        remove.IsEnabled = free && run is { HasUnknown: false };
        batchReport.IsEnabled = queue.Batch is { Busy: false } && prompt == null;
    }

    private async Task ShowBatchReport()
    {
        if (queue.Batch is not { } current) return;
        var info = current.Request.Items.Select((item, index) =>
        {
            var row = current.Report?.Results.FirstOrDefault(result => result.Index == index);
            string detail = row?.Result is { } payload ? Truncate(payload.GetRawText()) : row?.Error?.Text ?? "";
            return $"{index + 1}. {item.Path} · {row?.Outcome ?? "待回执"}\n{detail}";
        });
        var text = Id(Paragraph($"{current.Target.Label}\n批次 {current.Request.BatchId:D}\n{current.Message}\n\n{string.Join("\n\n", info)}"),
            "BatchReceiptText");
        bool canLookup = !queue.Busy && current.Source == owner.RegisteredSettingsSource;
        if (await Confirm("有序文件批处理回执", Scroller(text), canLookup ? "查询原批次" : "", "Report"))
            await queue.QueryBatch();
        if (current.HasUnknown && !queue.Busy && !closed &&
            await Confirm("批处理结果待核对", Paragraph("请在原登记主机核对执行结果。也可关闭此提示，稍后再次查询原批次。"),
                "标记已核对", "BatchReviewConfirm")) queue.Acknowledge(null, null);
    }

    private async Task<bool> Confirm(string title, object content, string primary, string id)
    {
        if (closed || prompt != null || root.XamlRoot == null) return false;
        var dialog = Id(new ContentDialog
        {
            XamlRoot = root.XamlRoot, Title = title, Content = content, PrimaryButtonText = primary,
            CloseButtonText = "关闭", DefaultButton = ContentDialogButton.Close
        }, id);
        prompt = dialog;
        Paint();
        try { return await dialog.ShowThemedAsync() == ContentDialogResult.Primary && !closed; }
        finally { prompt = null; Paint(); }
    }

    private static string Truncate(string text) => text.Length > 16384 ? text[..16384] + "…" : text;
    private static TextBlock Paragraph(string text) => new() { Text = text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
    private static ScrollViewer Scroller(UIElement child) => new() { Content = child, MaxHeight = 430 };

    private sealed record RunChoice(RegisteredFilesRun Run)
    {
        public override string ToString() => $"{(Run.Plan.Upload ? "上传" : "下载")} · {Run.Plan.Target.Host.Name} · {Run.Plan.Target.Binding.Alias}";
    }

    private sealed record TransferChoice(RegisteredFileTransfer Row)
    {
        public override string ToString()
        {
            string state = Row.State switch
            {
                ManagedFileState.Waiting => "等待", ManagedFileState.Running => Row.PauseRequested ? "正在暂停" : "传输中",
                ManagedFileState.Paused => "已暂停", ManagedFileState.Succeeded => "已完成",
                ManagedFileState.Unknown => "结果待核对", ManagedFileState.Cancelled => "已取消", _ => "失败"
            };
            return $"{Row.File.RelativePath} · {state} · {Row.Bytes:N0}/{Row.File.Size:N0} B" +
                (Row.ResumedFrom > 0 ? $" · 续传起点 {Row.ResumedFrom:N0} B" : "") +
                (Row.Message is { } message ? $" · {message}" : "");
        }
    }
}
