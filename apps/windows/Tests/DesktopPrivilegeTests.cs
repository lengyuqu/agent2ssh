using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text.Json;
using Agent2SSHNative;

internal static class DesktopPrivilegeTests
{
    private const string Answer = "fixture-11-answer";
    private static readonly DateTimeOffset Now = DateTimeOffset.Parse("2026-12-30T00:01:00Z");

    internal static async Task Verify()
    {
        using var fixture = JsonDocument.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Fixtures", "privilege-v1.json")));
        var root = fixture.RootElement;
        Check(root.GetProperty("version").GetInt32() == 1, "fixture version");
        var state = Read<HostPrivilegeStateV1>(root.GetProperty("host_state"));
        Check(state.SuPassword == CredentialStateV1.Configured, "host state is descriptive");
        foreach (var row in root.GetProperty("host_updates").EnumerateArray())
        {
            var update = Read<HostPrivilegeUpdateV1>(row.GetProperty("input"));
            var action = Read<SuPasswordActionV1>(row.GetProperty("action"));
            Check(update.Action == action && update.ValidFor(state, action == SuPasswordActionV1.Replace ? Answer : null),
                "omitted, null, keep, clear and replace preserve distinct native semantics");
            Check(!update.ValidFor(state with { Revision = "changed" }, null), "stale host revision");
        }
        var capabilities = root.GetProperty("capabilities");
        Check(!DesktopPrivilege.SupportsReview(Read<string[]>(capabilities.GetProperty("current")).Contains) &&
            DesktopPrivilege.SupportsReview(Read<string[]>(capabilities.GetProperty("candidate")).Contains) &&
            !DesktopPrivilege.SupportsReview(Read<string[]>(capabilities.GetProperty("incompatible")).Contains),
            "exact capability gating");
        await VerifyHostWrite(state, root.GetProperty("legacy_host"));

        var prompts = root.GetProperty("desktop_prompts");
        var tasks = root.GetProperty("tasks").EnumerateObject().Select(row => Read<PrivilegeTaskViewV1>(row.Value)).ToArray();
        var su = Read<DesktopPrivilegePromptV1>(prompts.GetProperty("su_password"));
        var sudo = Read<DesktopPrivilegePromptV1>(prompts.GetProperty("sudo_password"));
        var otp = Read<DesktopPrivilegePromptV1>(prompts.GetProperty("one_time_code"));
        var full = new DesktopAuthentication(su, tasks.Single(task => task.TaskId == su.Binding.TaskId), CredentialStateV1.NotConfigured);
        var ask = new DesktopAuthentication(sudo, full.Task with { TaskId = sudo.Binding.TaskId, Approval = "user_approved" },
            CredentialStateV1.Configured);
        var code = new DesktopAuthentication(otp, ask.Task with { TaskId = otp.Binding.TaskId }, CredentialStateV1.NotConfigured);
        var approval = Read<DesktopApprovalViewV1>(root.GetProperty("desktop_approval"));
        Check(full.Task.Approval == "mode_skipped" && full.AllowedSave == DesktopSaveTargetV1.SuPassword &&
            full.SaveLabel!.Contains("su 密码"), "full proceeds directly to a save-eligible su prompt");
        Check(ask.SaveLabel!.Contains("替换已保存的登录账户密码") && ask.SaveLabel.Contains("SSH 密码兜底和 sudo"),
            "ask/auto saved sudo password names its replacement and both uses");
        Check(code.AllowedSave == null && (code with { Prompt = otp with { SaveTarget = DesktopSaveTargetV1.LoginPassword } }).AllowedSave == null,
            "OTP never has a save control");
        Check((full with { SavedCredential = CredentialStateV1.Unavailable }).AllowedSave == null &&
            (ask with { SavedCredential = null }).AllowedSave == null &&
            (full with { Prompt = su with { SaveTarget = DesktopSaveTargetV1.LoginPassword } }).AllowedSave == null,
            "unknown, unavailable and mismatched save targets are ineligible");

        var snapshot = new DesktopPrivilegeSnapshot(approval.DaemonInstanceId, [approval], [], tasks);
        Check(snapshot.PendingApprovals(Now).Single() == approval && snapshot.PendingPrompts(Now).Length == 0,
            "manual approval is the first card for ask and auto");
        var afterApproval = ask with
        {
            Prompt = ask.Prompt with
            {
                Binding = ask.Prompt.Binding with { TaskId = approval.TaskId, PlanId = approval.PlanId }
            },
            Task = ask.Task with { TaskId = approval.TaskId }
        };
        var advanced = snapshot with { Prompts = [afterApproval, full], Tasks = [afterApproval.Task, full.Task] };
        Check(advanced.PendingApprovals(Now).Length == 0 && advanced.PendingPrompts(Now).Length == 2,
            "same task replaces approval while full has an independent prompt");
        Check(advanced.MatchesRoute(approval.DaemonInstanceId, approval.TaskId) &&
            !advanced.MatchesRoute("restarted", approval.TaskId) && !advanced.MatchesRoute(approval.DaemonInstanceId, "another-task"),
            "notification can locate just the original instance and task after transition");
        Check((advanced with { Prompts = [full, full] }).PendingPrompts(Now).Length == 0,
            "ambiguous prompt cannot accept input");
        Check(!advanced.Contains(full, full.Deadline) &&
            !(advanced with { Instance = "restarted" }).Contains(full, Now) &&
            !(advanced with { Tasks = [full.Task with { Status = "cancelled" }] }).Contains(full, Now),
            "expiry, daemon restart and task cancellation invalidate the prompt");

        var saved = afterApproval with { SavedChoice = DesktopSaveTargetV1.LoginPassword };
        Check(saved.AllowedSavedChoice == DesktopSaveTargetV1.LoginPassword &&
            (saved with { SavedChoice = DesktopSaveTargetV1.SuPassword }).AllowedSavedChoice == null &&
            (code with { SavedCredential = CredentialStateV1.Configured, SavedChoice = DesktopSaveTargetV1.LoginPassword })
                .AllowedSavedChoice == null,
            "only the explicit saved choice for the exact account challenge is shown");
        var savedAdapter = new FixtureAdapter(advanced with { Prompts = [saved, full] }) { DropReceipt = true };
        var savedSession = new DesktopPrivilegeSession(savedAdapter, _ => Task.CompletedTask, () => Now);
        await Throws<IOException>(() => savedSession.UseSavedPassword(saved, default));
        Check(await savedSession.UseSavedPassword(saved, default) == DesktopPromptReceiptV1.AlreadyHandled &&
            await savedSession.Answer(saved, Answer, null, default) == DesktopPromptReceiptV1.AlreadyHandled &&
            savedAdapter.SavedUses == 1 && savedAdapter.Answers == 0 && savedAdapter.LastBinding == saved.Prompt.Binding,
            "saved choice sends one bound intent, and uncertainty never replays it as either input action");

        var transport = new FixtureAdapter(snapshot);
        var session = new DesktopPrivilegeSession(transport, _ => Task.CompletedTask, () => Now);
        Check(await session.Decide(approval, true, new("printf test"), default) &&
            !await session.Decide(approval, true, null, default) && transport.Decisions == 1 &&
            transport.Rewrite?.Command == "printf test", "approve/rewrite once on the captured plan");
        transport.Snapshot = advanced;
        Check(!await session.Decide(approval, false, null, default), "older approval cannot decide a waiting task");
        Check(await session.Answer(ask, Answer, null, default) == DesktopPromptReceiptV1.Stale && transport.Answers == 0,
            "a focus change cannot send an answer to a different task");
        transport.Receipt = DesktopPromptReceiptV1.AlreadyHandled;
        Check(await session.Answer(afterApproval, Answer, DesktopSaveTargetV1.LoginPassword, default) ==
            DesktopPromptReceiptV1.AlreadyHandled && transport.LastBinding == afterApproval.Prompt.Binding &&
            transport.LastSave == DesktopSaveTargetV1.LoginPassword,
            "second-window receipt preserves the bound prompt and the save target");

        transport.Snapshot = advanced with { Prompts = [afterApproval, full, code], Tasks = [afterApproval.Task, full.Task, code.Task] };
        await Throws<ArgumentException>(() => session.Answer(code, Answer, DesktopSaveTargetV1.LoginPassword, default));
        transport.Receipt = DesktopPromptReceiptV1.Received;
        Check(await session.Answer(code, Answer, null, default) == DesktopPromptReceiptV1.Received &&
            transport.LastSave == null && (await session.Read(default)).Contains(code, Now),
            "receipt confirms receipt only and OTP never writes back");
        transport.DropReceipt = true;
        await Throws<IOException>(() => session.Answer(full, Answer, null, default));
        int sent = transport.Answers;
        Check(await session.Answer(full, Answer, null, default) == DesktopPromptReceiptV1.AlreadyHandled &&
            transport.Answers == sent, "lost answer receipt is never replayed");
        var reconnectedWindow = new DesktopPrivilegeSession(transport, _ => Task.CompletedTask, () => Now, session.Attempts);
        Check(await reconnectedWindow.Answer(full, Answer, null, default) == DesktopPromptReceiptV1.AlreadyHandled &&
            transport.Answers == sent, "reconnecting to the same daemon retains its unresolved original answer");
        Check(await session.Cancel(full, default) && !await session.Cancel(full, default) &&
            transport.Cancellations == 1 && transport.LastBinding == full.Prompt.Binding,
            "cancel addresses only the original task once");
        Check(await new DesktopPrivilegeSession(transport, _ => Task.CompletedTask, () => full.Deadline)
            .Answer(full, Answer, null, default) == DesktopPromptReceiptV1.Expired, "deadline checked before dispatch");
        transport.Snapshot = advanced with { Instance = "new-instance" };
        await Throws<DaemonInstanceChangedException>(() => session.Read(default));

        var receipts = Read<DesktopPromptReceiptV1[]>(root.GetProperty("desktop_receipts"));
        Check(receipts.SequenceEqual(Enum.GetValues<DesktopPromptReceiptV1>()), "all desktop receipt categories");
        string redacted = JsonSerializer.Serialize(advanced, DesktopPrivilege.Json);
        Check(!redacted.Contains(Answer, StringComparison.Ordinal), "read model and test output contain no answer");
        Console.WriteLine("PASS AUTH-11 host writes, shared fixture, task transition, reply binding and reconciliation");
    }

    private static async Task VerifyHostWrite(HostPrivilegeStateV1 state, JsonElement legacy)
    {
        using var budget = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        var ct = budget.Token;
        using var listener = new HttpListener();
        using (var port = new TcpListener(IPAddress.Loopback, 0))
        {
            port.Start();
            listener.Prefixes.Add($"http://127.0.0.1:{((IPEndPoint)port.LocalEndpoint).Port}/");
        }
        listener.Start();
        var instance = Guid.NewGuid();
        const string config = "auth11-isolated-fixture";
        var status = JsonSerializer.SerializeToElement(new { record = new { pid = 11 }, config_dir = config });
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        using var client = (DaemonClient)Activator.CreateInstance(typeof(DaemonClient), flags, null,
            [new Uri(listener.Prefixes.Single()), status, "0.7.0"], null)!;
        typeof(DaemonClient).GetProperty("DiscoveryInstanceId", flags)!.SetValue(client, instance);

        async Task Health(string[] caps)
        {
            var context = await listener.GetContextAsync().WaitAsync(ct);
            Check(context.Request.RawUrl == "/health", "health verifies the original daemon");
            context.Response.ContentType = "application/json";
            context.Response.Close(JsonSerializer.SerializeToUtf8Bytes(new
            {
                ok = true, pid = 11, config_dir = config, version = "0.7.0", capabilities = caps, instance_id = instance
            }), false);
        }

        var adapter = new FixtureAdapter(new(instance.ToString(), [], [], [])) { HostState = state };
        var profile = Read<HostEntry>(legacy) with { KeyPath = "fixture-key-path" };
        foreach (var original in new HostEntry?[] { null, profile })
        {
            Check(await client.ReadHostPrivilege(adapter, original?.Name, ct) == null,
                "legacy host form has no privilege control even with an injected adapter");
            var saving = client.SaveHost(original, profile, Answer, null, ct);
            await Health([]);
            var context = await listener.GetContextAsync().WaitAsync(ct);
            Check(context.Request.RawUrl == "/hosts" && context.Request.HttpMethod == "PUT", "legacy write route");
            using var request = await JsonDocument.ParseAsync(context.Request.InputStream, cancellationToken: ct);
            var host = request.RootElement.GetProperty("host");
            Check(host.GetProperty("key_path").GetString() == "fixture-key-path" &&
                host.GetProperty("password").GetString() == Answer &&
                !host.TryGetProperty("su_password", out _) &&
                (original == null || !request.RootElement.GetProperty("expected").TryGetProperty("su_password", out _)),
                "legacy create and update keep key and password with no su field");
            context.Response.ContentType = "application/json";
            context.Response.Close(JsonSerializer.SerializeToUtf8Bytes(profile, DaemonClient.ReviewJson), false);
            Check((await saving).KeyPath == profile.KeyPath, "legacy host credential write completes");
        }

        var refreshing = client.Verify(ct);
        await Health([DesktopPrivilege.Hosts]);
        await refreshing;
        var draft = client.ReadHostPrivilege(adapter, null, ct);
        await Health([DesktopPrivilege.Hosts]);
        var createState = (await draft)!.Privilege;
        var create = client.SaveHostPrivilege(adapter, createState, null, profile, Answer, null, SuPasswordActionV1.Replace, Answer, ct);
        await Health([DesktopPrivilege.Hosts]);
        _ = await create;
        Check(adapter.HostWrites == 1 && adapter.PasswordProvided && adapter.ReplacementProvided && adapter.HostRevision == null &&
            adapter.KeyPath == profile.KeyPath && adapter.SuAction == SuPasswordActionV1.Replace,
            "capable create applies the key, login password and su password in one adapter call");
        var existing = profile with { Name = state.Host };
        var reading = client.ReadHostPrivilege(adapter, existing.Name, ct);
        await Health([DesktopPrivilege.Hosts]);
        Check((await reading)!.Privilege == state, "edit reads configuration state and revision");
        var edit = client.SaveHostPrivilege(adapter, state, existing, existing, Answer, null, SuPasswordActionV1.Keep, null, ct);
        await Health([DesktopPrivilege.Hosts]);
        _ = await edit;
        Check(adapter.HostWrites == 2 && adapter.HostRevision == state.Revision &&
            adapter.SuAction == SuPasswordActionV1.Keep && !adapter.ReplacementProvided,
            "edit keep and ordinary password share the same revision-checked write");
        var removed = client.SaveHostPrivilege(adapter, state, existing, existing, null, null, SuPasswordActionV1.Clear, null, ct);
        await Health([DesktopPrivilege.Hosts]);
        _ = await removed;
        Check(adapter.HostWrites == 3 && !adapter.PasswordProvided && adapter.SuAction == SuPasswordActionV1.Clear,
            "clear affects only the su credential");
        var downgraded = client.SaveHostPrivilege(adapter, state, existing, existing, null, null, SuPasswordActionV1.Clear, null, ct);
        await Health([]);
        await Throws<InvalidOperationException>(() => downgraded);
        Check(adapter.HostWrites == 3, "capability loss cannot send a privileged host update");

        refreshing = client.Verify(ct);
        await Health([DesktopPrivilege.Hosts]);
        await refreshing;
        var local = client.CreateHostPrivilegeAdapter();
        Check(local != null, "capable local service selects the production host adapter");
        var lost = client.SaveHostPrivilege(local, state, existing, existing, Answer, null, SuPasswordActionV1.Replace, Answer, ct);
        await Health([DesktopPrivilege.Hosts]);
        await Health([DesktopPrivilege.Hosts]);
        var attempted = await listener.GetContextAsync().WaitAsync(ct);
        Check(attempted.Request.RawUrl == "/desktop/host-privileges" && attempted.Request.HttpMethod == "PUT" &&
            attempted.Request.Headers["X-Agent2SSH-Workflow-Instance"] == instance.ToString("D"), "managed write is instance bound");
        using (var request = await JsonDocument.ParseAsync(attempted.Request.InputStream, cancellationToken: ct))
        {
            var data = request.RootElement;
            Check(data.GetProperty("action").GetString() == "replace" && data.GetProperty("expected_revision").GetString() == state.Revision &&
                data.GetProperty("replacement").GetString() == Answer &&
                !data.GetProperty("write").GetProperty("host").TryGetProperty("su_password", out _), "managed write uses the frozen envelope");
        }
        attempted.Response.Abort();
        await Throws<ManagementResultUnknownException>(() => lost);

        reading = client.ReadHostPrivilege(local, existing.Name, ct);
        await Health([DesktopPrivilege.Hosts]);
        await Health([DesktopPrivilege.Hosts]);
        var reconcile = await listener.GetContextAsync().WaitAsync(ct);
        Check(reconcile.Request.RawUrl == "/desktop/host-privileges/state" && reconcile.Request.HttpMethod == "POST" &&
            reconcile.Request.Headers["X-Agent2SSH-Workflow-Instance"] == instance.ToString("D"), "lost receipt is followed by a bound read only");
        reconcile.Response.ContentType = "application/json";
        reconcile.Response.Close(JsonSerializer.SerializeToUtf8Bytes(state, DesktopPrivilege.Json), false);
        Check((await reading)!.Privilege == state, "read-only reconciliation succeeds");

        reading = client.ReadHostPrivilege(local, existing.Name, ct);
        await Health([DesktopPrivilege.Hosts]);
        await Health([DesktopPrivilege.Hosts]);
        var changed = await listener.GetContextAsync().WaitAsync(ct);
        changed.Response.StatusCode = (int)HttpStatusCode.Conflict;
        changed.Response.ContentType = "application/json";
        changed.Response.Close(JsonSerializer.SerializeToUtf8Bytes(new { code = "remote_instance_changed", error = Answer }), false);
        await Throws<DaemonInstanceChangedException>(() => reading);
    }

    private static T Read<T>(JsonElement value) => value.Deserialize<T>(DesktopPrivilege.Json)!;

    private static void Check(bool condition, string description)
    {
        if (!condition) throw new InvalidOperationException(description);
    }

    private static async Task Throws<T>(Func<Task> operation) where T : Exception
    {
        try { await operation(); }
        catch (T) { return; }
        throw new InvalidOperationException($"Expected {typeof(T).Name}");
    }

    private sealed class FixtureAdapter(DesktopPrivilegeSnapshot snapshot) : ISavedDesktopPrivilegeAdapter
    {
        public string Instance { get; } = snapshot.Instance;
        internal DesktopPrivilegeSnapshot Snapshot = snapshot;
        internal HostPrivilegeStateV1? HostState;
        internal DesktopPromptReceiptV1 Receipt;
        internal DesktopPromptBindingV1? LastBinding;
        internal DesktopSaveTargetV1? LastSave;
        internal DesktopApprovalRewriteV1? Rewrite;
        internal bool DropReceipt, PasswordProvided, ReplacementProvided;
        internal int Answers, SavedUses, Decisions, Cancellations, HostWrites;
        internal string? HostRevision, KeyPath;
        internal SuPasswordActionV1 SuAction;

        public Task<DesktopHostCredentials> ReadHost(string host, CancellationToken ct) =>
            Task.FromResult(new DesktopHostCredentials(HostState!));

        public Task<HostEntry> SaveHost(HostEntry? original, HostEntry profile, string? password, string? passphrase,
            string? expectedRevision, SuPasswordActionV1 action, string? replacement, CancellationToken ct)
        {
            HostWrites++;
            HostRevision = expectedRevision;
            PasswordProvided = password == DesktopPrivilegeTests.Answer;
            ReplacementProvided = replacement == DesktopPrivilegeTests.Answer;
            KeyPath = profile.KeyPath;
            SuAction = action;
            return Task.FromResult(profile);
        }

        public Task<DesktopPrivilegeSnapshot> ReadReview(CancellationToken ct) => Task.FromResult(Snapshot);
        public Task Decide(DesktopApprovalViewV1 approval, bool approve, DesktopApprovalRewriteV1? rewrite, CancellationToken ct)
        {
            Decisions++;
            Rewrite = rewrite;
            return Task.CompletedTask;
        }

        public Task<DesktopPromptReceiptV1> Answer(DesktopPromptBindingV1 binding, string answer,
            DesktopSaveTargetV1? save, CancellationToken ct)
        {
            Answers++;
            LastBinding = binding;
            LastSave = save;
            return DropReceipt ? Task.FromException<DesktopPromptReceiptV1>(new IOException("synthetic lost receipt"))
                : Task.FromResult(Receipt);
        }

        public Task<DesktopPromptReceiptV1> UseSavedPassword(DesktopPromptBindingV1 binding, CancellationToken ct)
        {
            SavedUses++;
            LastBinding = binding;
            return DropReceipt ? Task.FromException<DesktopPromptReceiptV1>(new IOException("synthetic lost receipt"))
                : Task.FromResult(Receipt);
        }

        public Task Cancel(DesktopPromptBindingV1 binding, CancellationToken ct)
        {
            Cancellations++;
            LastBinding = binding;
            return Task.CompletedTask;
        }
    }
}
