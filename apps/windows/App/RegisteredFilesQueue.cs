using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed class RegisteredFilesQueue(Func<DaemonClient?> broker)
{
    private readonly CancellationTokenSource lifetime = new();
    private readonly List<RegisteredFilesRun> runs = [];
    internal IReadOnlyList<RegisteredFilesRun> Runs => runs;
    internal RegisteredFilesBatch? Batch { get; private set; }
    internal event Action? Changed;
    internal bool Busy => runs.Any(run => run.Busy) || Batch?.Busy == true;
    internal bool HasUnknown => runs.Any(run => run.HasUnknown) || Batch?.HasUnknown == true;
    internal bool Stopping => lifetime.IsCancellationRequested;

    internal void Start(DaemonClient source, RegisteredTransferPlan plan, bool parallel)
    {
        if (Stopping || Busy || HasUnknown || source != broker()) return;
        var run = new RegisteredFilesRun(source, plan, parallel ? 3 : 1);
        runs.Insert(0, run);
        _ = run.Start(Notify, () => source == broker(), lifetime.Token);
    }

    internal void Resume(RegisteredFilesRun run, RegisteredFileTransfer? row)
    {
        if (Stopping || Busy || HasUnknown || run.Source != broker()) return;
        run.Resume(row);
        _ = run.Start(Notify, () => run.Source == broker(), lifetime.Token);
    }

    internal async Task Reconcile(RegisteredFilesRun run, RegisteredFileTransfer row)
    {
        if (Stopping || Busy || row.State != ManagedFileState.Unknown || run.Source != broker()) return;
        await run.Reconcile(row, Notify, lifetime.Token);
    }

    internal void SubmitBatch(DaemonClient source, RegisteredFilesTarget target, RegisteredBatchRequest request)
    {
        if (Stopping || Busy || HasUnknown || source != broker()) return;
        Batch = new(source, target, request);
        _ = Batch.ReadOrSubmit(true, Notify, lifetime.Token);
    }

    internal async Task QueryBatch()
    {
        if (Stopping || Busy || Batch is not { } batch || batch.Source != broker()) return;
        await batch.ReadOrSubmit(false, Notify, lifetime.Token);
    }

    internal void Acknowledge(RegisteredFilesRun? run, RegisteredFileTransfer? row)
    {
        if (Busy) return;
        if (run == null) Batch?.Acknowledge();
        else run.Acknowledge(row);
        Notify();
    }

    internal void Remove(RegisteredFilesRun run)
    {
        if (run.Busy || run.HasUnknown) return;
        run.CancelRemaining();
        foreach (var row in run.Rows) row.DiscardStage();
        runs.Remove(run);
        Notify();
    }

    internal void Stop()
    {
        if (Stopping) return;
        lifetime.Cancel();
        foreach (var run in runs) run.CancelRemaining();
        Notify();
    }

    internal void Notify() => Changed?.Invoke();
}

internal sealed class RegisteredFilesRun(DaemonClient source, RegisteredTransferPlan plan, int concurrency)
{
    internal DaemonClient Source { get; } = source;
    internal RegisteredTransferPlan Plan { get; } = plan;
    internal RegisteredFileTransfer[] Rows { get; } = plan.Files.Select(file => new RegisteredFileTransfer(file)).ToArray();
    internal int DirectoryCount { get; private set; }
    internal int ActiveCount { get; private set; }
    internal int PeakCount { get; private set; }
    internal bool Busy { get; private set; }
    internal bool HasUnknown => UnknownDirectory || Rows.Any(row => row.State == ManagedFileState.Unknown);
    internal bool UnknownDirectory { get; private set; }
    internal bool Cancelled { get; private set; }
    internal string? Message { get; private set; }

    internal async Task Start(Action changed, Func<bool> current, CancellationToken ct)
    {
        if (Busy || HasUnknown || Cancelled) return;
        Busy = true;
        Message = null;
        changed();
        bool directorySent = false;
        try
        {
            using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
            budget.CancelAfter(TimeSpan.FromMinutes(5));
            await Plan.Target.Check(Source, budget.Token);
            if (!current()) throw new DaemonInstanceChangedException();
            if (DirectoryCount < Plan.Directories.Length && !Cancelled)
            {
                using var link = Plan.Upload ? new RegisteredFilesLink(Source, Plan.Target) : null;
                if (link != null)
                {
                    await link.Open(budget.Token);
                    if (link.HostKey != Plan.HostKey) throw new IOException("SSH 主机密钥与预览不一致。");
                }
                while (DirectoryCount < Plan.Directories.Length && !Cancelled)
                {
                    if (!current()) throw new DaemonInstanceChangedException();
                    directorySent = false;
                    await Plan.CreateDirectory(Source, link, Plan.Directories[DirectoryCount], budget.Token, () => directorySent = true);
                    directorySent = false;
                    DirectoryCount++;
                    changed();
                }
            }

            await Task.WhenAll(Enumerable.Range(0, concurrency).Select(_ => Worker()));
        }
        catch (Exception error)
        {
            UnknownDirectory = directorySent && RegisteredFilesError.Uncertain(error);
            Message = RegisteredFilesError.Describe(error);
            CancelRemaining();
        }
        finally { Busy = false; changed(); }

        async Task Worker()
        {
            while (!Cancelled && !HasUnknown && current() && !ct.IsCancellationRequested &&
                Rows.FirstOrDefault(row => row.State == ManagedFileState.Waiting) is { } row)
            {
                ActiveCount++;
                PeakCount = Math.Max(PeakCount, ActiveCount);
                try { await row.Run(Source, Plan, changed, ct); }
                finally { ActiveCount--; changed(); }
            }
        }
    }

    internal void CancelRemaining()
    {
        Cancelled = true;
        foreach (var row in Rows)
        {
            if (row.State == ManagedFileState.Waiting) row.State = ManagedFileState.Cancelled;
            if (row.State == ManagedFileState.Running) row.PauseRequested = true;
        }
    }

    internal void Resume(RegisteredFileTransfer? row)
    {
        if (row is { State: ManagedFileState.Paused })
        {
            row.PauseRequested = false;
            row.State = ManagedFileState.Waiting;
        }
        Cancelled = false;
    }

    internal async Task Reconcile(RegisteredFileTransfer row, Action changed, CancellationToken ct)
    {
        Busy = true;
        changed();
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(TimeSpan.FromMinutes(5));
        try { await row.Reconcile(Source, Plan, changed, budget.Token); }
        finally { Busy = false; changed(); }
    }

    internal void Acknowledge(RegisteredFileTransfer? row)
    {
        if (row is { State: ManagedFileState.Unknown })
        {
            row.State = ManagedFileState.Cancelled;
            row.DiscardStage();
        }
        else if (row == null) UnknownDirectory = false;
    }
}

internal sealed class RegisteredFilesBatch(DaemonClient source, RegisteredFilesTarget target, RegisteredBatchRequest request)
{
    internal DaemonClient Source { get; } = source;
    internal RegisteredFilesTarget Target { get; } = target;
    internal RegisteredBatchRequest Request { get; } = request;
    internal SftpBatchReport? Report { get; private set; }
    internal string? Message { get; private set; }
    internal bool Busy { get; private set; }
    internal bool HasUnknown { get; private set; }

    internal async Task ReadOrSubmit(bool submit, Action changed, CancellationToken ct)
    {
        bool sent = false;
        Busy = true;
        Message = submit ? "正在执行有序文件批处理…" : "正在查询原批次…";
        changed();
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(TimeSpan.FromMinutes(submit ? 5 : 1));
        try
        {
            await Target.Check(Source, budget.Token);
            var report = await Source.RegisteredFileRequest<SftpBatchReport>(Target,
                submit ? HttpMethod.Post : HttpMethod.Get,
                submit ? "sftp/batch" : $"sftp/batch/{Request.BatchId:D}", submit ? Request : null,
                budget.Token, submit ? () => sent = true : null);
            if (!Request.Matches(report)) throw new InvalidDataException("批处理回执与原项目不一致。");
            Report = report;
            HasUnknown = !report.Finished || report.Results.Any(row =>
                !row.Ok && (row.Status >= 500 || row.Error?.Code is "result_unknown" or "sftp_write_unverified"));
            Message = $"{(report.Finished ? "已结束" : "进行中")} · {report.Completed}/{report.Total} 项 · 成功 {report.Successful} · 失败 {report.Failed}";
        }
        catch (Exception error)
        {
            if (submit) HasUnknown = sent && RegisteredFilesError.Uncertain(error);
            Message = RegisteredFilesError.Describe(error);
        }
        finally { Busy = false; changed(); }
    }

    internal void Acknowledge() => HasUnknown = false;
}
