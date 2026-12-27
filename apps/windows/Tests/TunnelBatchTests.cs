using System.Net;
using Agent2SSHNative;

internal static class TunnelBatchTests
{
    private static readonly HostEntry[] Hosts =
    [
        new("target", "192.0.2.1", "operator", 22),
        new("bastion", "192.0.2.2", "operator", 2222),
        new("other", "192.0.2.3", "operator", 22),
        new("same-server", "192.0.2.1", "someone-else", 22)
    ];
    private static readonly TunnelBatchSnapshot Empty = new(Guid.NewGuid(), Hosts, [], [], []);

    internal static void Verify()
    {
        Preview();
        SequentialCancellation().GetAwaiter().GetResult();
        Recheck().GetAwaiter().GetResult();
        PartialAndUnknown().GetAwaiter().GetResult();
        Console.WriteLine("tunnel batch preview, binding, cancellation and receipts passed");
    }

    private static void Preview()
    {
        var model = new TunnelBatchModel();
        var first = Draft("13210");
        var second = Draft("13210");
        Check(!model.Preview("target", [first, second], Empty) && model.Error!.Contains("重复使用"),
            "fixed ports cannot collide within one direction");
        Check(model.Preview("target", [first, second with { Direction = "remote" }], Empty),
            "local and remote listeners are independent");
        model.Back();
        Check(model.Plan.Count == 0 && model.Stage == TunnelBatchStage.Editing, "back invalidates preview");
        Check(!model.Preview("target", [first with { BindPort = "65536" }], Empty), "bind port range");
        Check(!model.Preview("target", [first with { TargetPort = "0" }], Empty), "target port excludes zero");
        Check(!model.Preview("target", [first with { Direction = "remote", TargetHost = "127.example" }], Empty),
            "remote accepts loopback literals, not a lookalike hostname");
        Check(!model.Preview("target", [first with { Via = "target" }], Empty), "self jump refused");
        Check(!model.Preview("target", [first with { Via = "missing" }], Empty), "unknown jump refused");
        var existing = new ForwardRule(Guid.NewGuid(), "other", "local", 0, "127.0.0.1", 22, null, null, null);
        var listening = new ForwardStatus(existing.Id, existing.Host, "running", true, true, 0, 0, 0, 13210);
        var snapshot = Empty with { Rules = [existing], Statuses = [listening] };
        Check(!model.Preview("target", [first], snapshot) && model.Error!.Contains("现有隧道"),
            "a reported auto port conflicts with a fixed local bind even on another host");
        Check(model.Preview("target", [first], snapshot with { Statuses = [listening with { Listening = false }] }),
            "a stopped auto port is not a claimed listener");
        model.Back();
        var sameServer = snapshot with { Rules = [existing with { Host = "same-server", Direction = "remote", BindPort = 13210 }] };
        Check(!model.Preview("target", [first with { Direction = "remote" }], sameServer),
            "an equivalent SSH endpoint shares a remote listener");
        var automatic = new[] { first with { BindPort = "", Via = "bastion" }, second with { BindPort = "0" } };
        Check(model.Preview("target", automatic, snapshot), "blank and zero can both request automatic ports");
        automatic[0] = automatic[0] with { TargetPort = "40" };
        Check(model.Plan[0].Request.TargetPort == 22 && model.Plan[0].Summary.Contains("自动分配") &&
            model.Plan[0].Summary.Contains("bastion (operator@192.0.2.2:2222)"),
            "preview freezes target and shows effective SSH path");
    }

    private static async Task SequentialCancellation()
    {
        var first = Draft("0");
        var second = Draft("0");
        var model = new TunnelBatchModel();
        Check(model.Preview("target", [first, second], Empty), "preview cancellation fixture");
        var acknowledgement = new TaskCompletionSource<ForwardRule>(TaskCreationOptions.RunContinuationsAsynchronously);
        int sent = 0, reads = 0;
        Task<TunnelBatchSnapshot> Read(Guid instance)
        {
            Check(instance == Empty.Instance, "read binds expected instance");
            reads++;
            return Task.FromResult(Empty);
        }
        Task<ForwardRule> Send(Guid instance, TunnelBatchRow row)
        {
            Check(instance == Empty.Instance && row.Id == first.Id, "only the first row is dispatched");
            sent++;
            return acknowledgement.Task;
        }

        var submitting = model.Run(Read, Send, () => { }, () => true);
        Check(sent == 1 && reads == 1 && model.Stage == TunnelBatchStage.Running &&
            model.Receipts[first.Id].Outcome == TunnelBatchOutcome.Sending, "submit is sequential");
        await model.Run(Read, Send, () => { }, () => true);
        model.Cancel();
        Check(!submitting.IsCompleted && model.CancelRequested && sent == 1, "cancel waits for the in-flight row");
        acknowledgement.SetResult(Receipt(model.Plan[0]));
        await submitting;
        Check(model.Receipts[first.Id].Outcome == TunnelBatchOutcome.Created &&
            model.Receipts[second.Id].Outcome == TunnelBatchOutcome.Unsent && !model.CanRetry && reads == 1,
            "cancel keeps acknowledged row and leaves unsent row ineligible");
    }

    private static async Task Recheck()
    {
        var draft = Draft("13210") with { Via = "bastion" };
        foreach (var changed in new[]
        {
            Empty with { Instance = Guid.NewGuid() },
            Empty with { Hosts = [Hosts[0], Hosts[1] with { Port = 2299 }] }
        })
        {
            var model = new TunnelBatchModel();
            Check(model.Preview("target", [draft], Empty), "preview drift fixture");
            await model.Run(_ => Task.FromResult(changed), (_, _) => throw new Exception("write on changed route"),
                () => { }, () => true);
            Check(model.Error!.Contains("已变化") && model.Receipts[draft.Id].Outcome == TunnelBatchOutcome.Unsent,
                "route or instance drift stops before sending");
        }

        var canceled = new TunnelBatchModel();
        Check(canceled.Preview("target", [draft], Empty), "preview close fixture");
        canceled.Back();
        await canceled.Run(_ => throw new Exception("read after abandoning preview"),
            (_, _) => throw new Exception("write after abandoning preview"), () => { }, () => true);
        Check(canceled.Stage == TunnelBatchStage.Editing && canceled.Receipts.Count == 0, "abandoning preview stays read-only");

        var conflict = new TunnelBatchModel();
        Check(conflict.Preview("target", [draft], Empty), "preview late conflict fixture");
        var occupied = new ForwardRule(Guid.NewGuid(), "other", "local", 13210, "127.0.0.1", 22, null, null, null);
        int calls = 0;
        await conflict.Run(_ => Task.FromResult(Empty with { Rules = [occupied] }),
            (_, row) => { calls++; return Task.FromResult(Receipt(row)); }, () => { }, () => true);
        Check(calls == 0 && conflict.CanRetry && conflict.Receipts[draft.Id].Text.Contains("已被现有隧道使用"),
            "late conflict is caught before the real write");
    }

    private static async Task PartialAndUnknown()
    {
        var drafts = new[] { Draft("13211"), Draft("13212"), Draft("13213"), Draft("13214") };
        var model = new TunnelBatchModel();
        Check(model.Preview("target", drafts, Empty), "preview partial fixture");
        var knownDuplicate = Receipt(model.Plan[2]);
        var observed = new List<ForwardRule> { knownDuplicate };
        var attempted = new List<int>();
        Guid maybeCreated = Guid.Empty;

        await model.Run(_ => Task.FromResult(Empty with { Rules = observed.ToArray() }), async (_, row) =>
        {
            attempted.Add(row.Request.BindPort);
            await Task.Yield();
            if (row.Id == drafts[1].Id)
                throw new DaemonApiException("bind refused", HttpStatusCode.BadRequest);
            var rule = Receipt(row);
            observed.Add(rule);
            if (row.Id != drafts[2].Id) return rule;
            maybeCreated = rule.Id;
            throw new ManagementResultUnknownException(new IOException("fixture disconnected"));
        }, () => { }, () => true);
        // One matching fixed-port rule would be rejected at preflight. Repeat
        // the ambiguity with auto ports so both similar rows may legitimately coexist.
        Check(attempted.SequenceEqual([13211, 13212, 13214]) &&
            model.Receipts[drafts[1].Id].Outcome == TunnelBatchOutcome.Failed &&
            model.Receipts[drafts[2].Id].Outcome == TunnelBatchOutcome.Failed && maybeCreated == Guid.Empty,
            "new conflicts are detected and explicit rejection does not discard successful rows");

        drafts[2] = drafts[2] with { BindPort = "0" };
        model = new TunnelBatchModel();
        Check(model.Preview("target", drafts, Empty), "preview unknown fixture");
        knownDuplicate = Receipt(model.Plan[2]);
        observed = [knownDuplicate];
        attempted.Clear();
        await model.Run(_ => Task.FromResult(Empty with { Rules = observed.ToArray() }), async (_, row) =>
        {
            attempted.Add(row.Request.BindPort);
            await Task.Yield();
            if (row.Id == drafts[1].Id)
                throw new DaemonApiException("bind refused", HttpStatusCode.BadRequest);
            var rule = Receipt(row);
            observed.Add(rule);
            if (row.Id != drafts[2].Id) return rule;
            maybeCreated = rule.Id;
            throw new ManagementResultUnknownException(new IOException("fixture disconnected"));
        }, () => { }, () => true);

        var unknown = model.Receipts[drafts[2].Id];
        Check(attempted.SequenceEqual([13211, 13212, 0]) && unknown.Outcome == TunnelBatchOutcome.Unknown &&
            unknown.Text.Contains(maybeCreated.ToString("D")) && !unknown.Text.Contains(knownDuplicate.Id.ToString("D")) &&
            model.Receipts[drafts[3].Id].Outcome == TunnelBatchOutcome.Unsent,
            "lost reply only reads back new candidates, stops the rest and never claims ownership");
        Check(model.CanRetry && model.Preview("target", drafts, Empty with { Rules = observed.ToArray() }) &&
            model.Plan.Count == 1 && model.Plan[0].Id == drafts[1].Id && attempted.Count == 3,
            "fresh retry preview includes only definite failure");
        model.Back();
        Check(model.Stage == TunnelBatchStage.Finished && model.Plan.Count == 0 && model.Receipts[drafts[2].Id] == unknown,
            "back from retry still preserves the original receipt");
    }

    private static TunnelBatchDraft Draft(string bind) => new(Guid.NewGuid(), "local", bind, "127.0.0.1", "22", null);
    private static ForwardRule Receipt(TunnelBatchRow row) => new(Guid.NewGuid(), row.Request.Host,
        row.Request.Direction, row.Request.BindPort, row.Request.TargetHost, row.Request.TargetPort, null, null, row.Via);
    private static void Check(bool condition, string message)
    {
        if (!condition) throw new Exception("tunnel batch: " + message);
    }
}
