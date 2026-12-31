using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Agent2SSHNative;

internal static class HostContextTests
{
    private const string Host = "lab-a";
    private const string Binding = "b1";
    private const string PathPrefix = "/host-context/";

    internal static async Task Verify()
    {
        await VerifyCursorRecovery();
        VerifyProfileDraft();
        VerifyLocalization();
        Console.WriteLine("PASS HM-11 profile draft refresh, per-field rebase, binding and bilingual copy");
        using var contract = JsonDocument.Parse(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Fixtures", "host-context-v1.json")));
        var samples = contract.RootElement.GetProperty("success").EnumerateObject().Select(sample => sample.Value).ToArray();
        using var fixture = new Fixture();
        using var client = await fixture.Connect(["hosts.context.v1", "hosts.memory.v1"]);
        var ct = fixture.Token;

        async Task<T> ContractCall<T>(int index, string route, Task<T> call)
        {
            var message = samples[index];
            await fixture.Exchange(route, message.GetProperty("request"), message.GetProperty("response"));
            return await call.WaitAsync(ct);
        }

        var summaries = await ContractCall(0, "summaries", client.HostContextList([Host, "lab-b"], ct));
        Check(summaries.Hosts[1].Memory?.Count == 0 && summaries.Hosts[0].Profile?.Sudo == "available", "batch read");
        var info = await ContractCall(1, "get", client.HostContextRead(Host, ct));
        Check(info.Binding == Binding && info.Profile?.System?.Name == "Example Linux", "host info");
        var patch = await ContractCall(2, "patch", client.HostContextUpdate(Host, Binding, "r4", "example-profile-1", null, "available", ct));
        Check(patch.Profile.Su == "available" && patch.Receipt.Revision == "r5", "patch and outcome");
        var search = await ContractCall(3, "memory/search", client.HostMemoryQuery(Host, Binding, "部署", ["部署"], false, null, ct, 1));
        Check(search.Entries[0].Title == "部署目录" && search.NextCursor == "search-next-1", "Unicode search and pagination");
        var entry = await ContractCall(4, "memory/read", client.HostMemoryRead(Host, Binding, "e7", null, ct));
        Check(entry.Body.Contains("\n\n-"), "Markdown preservation");
        const string requestId = "example-entry-1";
        var request = samples[5].GetProperty("request");
        string newBody = request.GetProperty("body").GetString()!;
        var write = await ContractCall(5, "memory/write", client.HostMemoryWrite(Host, Binding, "replace", requestId, entry,
            entry.Title, newBody, entry.Category, entry.Tags, null, ct));
        Check(write.EntryId == entry.EntryId && write.Revision == "v3", "conditional write");
        var history = await ContractCall(6, "memory/history", client.HostMemoryVersions(Host, Binding, "e7", null, ct, 1));
        Check(history.EntryId == entry.EntryId && history.Revisions.Length == 1 && history.NextCursor == "history-next-1", "version pagination");
        var found = await ContractCall(7, "receipts/lookup", client.HostContextReceiptLookup(Host, "profile_patch", "example-profile-1", ct));
        Check(found == patch.Receipt, "profile receipt readback");

        var pin = client.HostMemoryPin(Host, Binding, entry, "pin-request", true, ct);
        await fixture.Exchange("/desktop/host-context/memory/pin",
            Json("""{"host":"lab-a","binding":"b1","entry_id":"e7","expected_revision":"v2","request_id":"pin-request","pinned":true}"""),
            Json("""{"operation":"memory_write","request_id":"pin-request","outcome":"applied","revision":"v3","entry_id":"e7"}"""));
        Check((await pin).Revision == "v3", "desktop-only pin receipt");

        var suspended = client.HostContextRead(Host, ct);
        await fixture.Exchange("get", samples[1].GetProperty("request"),
            Json("""{"error":{"code":"binding_suspended"}}"""), HttpStatusCode.Conflict);
        await Error(suspended, "binding_suspended");
        var reviewing = client.HostContextReviewRoute(Host, ct);
        await fixture.Exchange("/desktop/host-context/route/review", Json("""{"host":"lab-a"}"""),
            Json("""{"host":"lab-a","review_token":"review-1","route":{"profiles":[{"name":"lab-a","host":"192.0.2.1","user":"fixture","port":22,"key_path":null,"jump_host":null,"proxy_id":null}],"proxies":[]}}"""));
        var review = await reviewing;
        Check(review.Route.Profiles[0].Address == "fixture@192.0.2.1:22", "public route review");
        var confirm = client.HostContextConfirmRoute(review, ct);
        await fixture.Exchange("/desktop/host-context/route/confirm", Json("""{"host":"lab-a","review_token":"review-1"}"""),
            Json("""{"host":"lab-a","binding":"b2"}"""));
        await confirm;

        var conflict = client.HostMemoryWrite(Host, Binding, "replace", requestId, entry, entry.Title, newBody, entry.Category, entry.Tags, null, ct);
        await fixture.Exchange("memory/write", request, Json("""{"error":{"code":"revision_conflict","current_revision":"v3"}}"""), HttpStatusCode.Conflict);
        Check((await Error(conflict, "revision_conflict")).CurrentRevision == "v3", "visible current revision");
        var forbidden = client.HostContextRead(Host, ct);
        await fixture.Exchange("get", samples[1].GetProperty("request"), Json("""{"error":{"code":"forbidden"}}"""), HttpStatusCode.Forbidden);
        await Error(forbidden, "forbidden");

        var uncertain = client.HostMemoryWrite(Host, Binding, "replace", requestId, entry, entry.Title, newBody, entry.Category, entry.Tags, null, ct);
        await fixture.Exchange("memory/write", request, Json("""{"error":{"code":"data_unavailable"}}"""), HttpStatusCode.ServiceUnavailable);
        try { await uncertain; throw new InvalidOperationException("ambiguous write was accepted"); }
        catch (ManagementResultUnknownException) { }
        var recovered = client.HostContextReceiptLookup(Host, "memory_write", requestId, ct);
        var lookup = contract.RootElement.GetProperty("other_writes").GetProperty("memory_receipt_lookup");
        await fixture.Exchange("receipts/lookup", lookup.GetProperty("request"), lookup.GetProperty("response"));
        Check(await recovered == write, "uncertain write used one read-only lookup with the original id");

        var late = client.HostContextRead(Host, ct);
        await fixture.Exchange("get", samples[1].GetProperty("request"), samples[1].GetProperty("response"), replaced: true);
        try { await late; throw new InvalidOperationException("late response was applied to a new service"); }
        catch (DaemonInstanceChangedException) { }

        using var oldFixture = new Fixture();
        using var old = await oldFixture.Connect([]);
        Check(!old.HasHostContext(), "older service hides the entry");
        await Error(old.HostContextRead(Host, oldFixture.Token), "unsupported");

        using var partialFixture = new Fixture();
        using var partial = await partialFixture.Connect(["hosts.memory.v1"]);
        Check(partial.HasHostContext() && !partial.HasHostContext(DaemonClient.HostContextCapability), "capabilities are independent");
        await Error(partial.HostContextUpdate(Host, Binding, "r4", "id", "unknown", null, partialFixture.Token), "unsupported");

        Console.WriteLine("PASS HM-11 G1 fixtures, desktop routes, typed failures, instance change and uncertain write readback");
    }

    private static void VerifyProfileDraft()
    {
        var original = new HostContextProfile("r1", "user", "unknown", "unknown", null);
        var updated = original with { Revision = "r2", Su = "unavailable" };
        var draft = new HostContextProfileDraft();
        draft.Observe("binding-1", original);
        draft.Sudo = "available";
        draft.Observe("binding-1", original);
        Check(draft.IsDirty && draft.Prepare("binding-1") is { Revision: "r1", Sudo: "available", Su: null },
            "refresh preserves uncommitted sudo and sends only that field");
        draft.Observe("binding-1", updated);
        Check(draft.IsDirty && draft.CanRebase && draft.ConflictProfile == updated && draft.Sudo == "available",
            "concurrent update remains visible and leaves the draft untouched");
        Refused("binding-1", "revision_conflict");
        draft.Rebase();
        Check(draft.Su == "unavailable" && draft.Prepare("binding-1") is { Revision: "r2", Sudo: "available", Su: null },
            "explicit rebase picks up the other writer's su");
        Refused("binding-2", "binding_conflict");
        draft.Observe(null, null);
        Check(draft.IsDirty && !draft.CanEdit, "route suspension preserves the draft");
        draft.Observe("binding-2", updated);
        Check(draft.IsDirty && !draft.CanRebase && !draft.CanEdit, "matching revision on replacement binding cannot adopt draft");
        Refused("binding-2", "binding_conflict");
        draft.Rebase();
        Check(draft.Sudo == "available" && !draft.CanEdit, "rebase alone cannot transfer a draft to another binding");
        draft.Discard();
        Check(!draft.IsDirty && draft.CanEdit && draft.Sudo == "unknown" && draft.Su == "unavailable" &&
            draft.Prepare("binding-2") == null, "discard adopts the current binding without writing");
        draft.Su = "available";
        Check(draft.Prepare("binding-2") is { Binding: "binding-2", Revision: "r2", Sudo: null, Su: "available" },
            "new edits use only the verified current binding");
        draft.Observe("binding-2", updated with { Revision = "r3", Su = "available" });
        draft.Discard();
        Check(!draft.IsDirty && draft.CanEdit && draft.Su == "available", "confirmed write resets the old draft");

        void Refused(string binding, string code)
        {
            try { draft.Prepare(binding); }
            catch (HostContextApiException ex) when (ex.Error.Code == code) { return; }
            throw new InvalidOperationException($"Expected profile draft rejection {code}");
        }
    }

    private static async Task VerifyCursorRecovery()
    {
        foreach (var route in new[] { "search", "history" })
        {
            var calls = new List<string?>();
            int resets = 0;
            Task<string> Read(string? cursor)
            {
                calls.Add(cursor);
                return cursor == null ? Task.FromResult("first") :
                    Task.FromException<string>(new HostContextApiException(new("invalid_request", null)));
            }
            var page = await HostContextPages.Read("expired", Read, () => resets++);
            Check(page == "first" && resets == 1 && calls.SequenceEqual(["expired", null]), route + " restarts once");
        }
        foreach (var (cursor, code, expected) in new[] { ("old", "invalid_request", 2), ("old", "binding_conflict", 1),
            ((string?)null, "invalid_request", 1), ("old", "data_unavailable", 1) })
        {
            int count = 0;
            try
            {
                await HostContextPages.Read<string>(cursor, _ =>
                {
                    count++;
                    throw new HostContextApiException(new(code, null));
                }, () => { });
                throw new InvalidOperationException("expected read refusal");
            }
            catch (HostContextApiException ex) when (ex.Error.Code == code)
            {
                Check(count == expected, "no retry loop or unrelated error retry");
            }
        }
        Console.WriteLine("PASS cursor recovery and single retry bound");
    }

    private static void VerifyLocalization()
    {
        var saved = CultureInfo.CurrentUICulture;
        try
        {
            CultureInfo.CurrentUICulture = new("zh-CN");
            VerifySidebarBatches();
            string chinese = new HostContextError("binding_conflict", null).Text;
            Check(HostContextCopy.ContextLabel == "连接档案与共享记忆" && chinese.Contains("草稿", StringComparison.Ordinal),
                "Chinese connection context menu and binding conflict");
            CultureInfo.CurrentUICulture = new("en-US");
            string english = new HostContextError("binding_conflict", null).Text;
            Check(HostContextCopy.ContextLabel == "Connection profile and shared memory" &&
                english.Contains("draft", StringComparison.Ordinal), "English connection context menu and binding conflict");
            var row = new HostMemoryRow("entry", "r1", "Test memory", "", null, [], true, false);
            Check(row.ToString() == "Test memory · pinned", "English pinned memory label");
        }
        finally { CultureInfo.CurrentUICulture = saved; }
        Console.WriteLine("PASS HM-11 sidebar scope, stale batches, display and refresh");
    }

    private static void VerifySidebarBatches()
    {
        var a = new HostEntry("visible-a", "192.0.2.31");
        var b = new HostEntry("visible-b", "192.0.2.32");
        var hidden = new HostEntry("hidden", "192.0.2.33");
        var source = new object();
        var replacement = new object();
        var directory = new HostDirectoryContext();
        var first = directory.Begin(source, [b, a], "", 0, a.Name, refresh: false)!;
        Check(first.Hosts.Select(host => host.Name).SequenceEqual([a.Name, b.Name]), "one deterministic batch for the visible rows");
        Check(directory.Begin(source, [a, b], "", 0, a.Name, refresh: false) == null, "sorting and repaint do not post again");

        var newSelection = directory.Begin(source, [a, b], "", 0, b.Name, refresh: false)!;
        var available = new HostContextSummary(a.Name, new("user", "available", "unknown"), new(0), null, null);
        Check(!directory.Complete(first, [available]) && directory.Hint(a.Name) == null, "reject late selection");
        Check(directory.Complete(newSelection, [available, available with { Host = hidden.Name }]), "publish current visible results");
        Check(HostContextCopy.Summary(directory.Summary(a.Name)!.Profile!) == "普通用户 · sudo 可用 · su 未知" &&
            HostContextCopy.MemoryLabel(directory.Summary(a.Name)?.Memory?.Count) == "共享记忆 · 0" &&
            HostContextCopy.MemoryLabel(directory.Summary(hidden.Name)?.Memory?.Count) == "共享记忆",
            "selected host summary distinguishes a confirmed zero from a missing count");
        Check(directory.Hint(a.Name)?.Contains("sudo 可用", StringComparison.Ordinal) == true &&
            directory.Hint(a.Name)?.Contains("记忆 0 条", StringComparison.Ordinal) == true &&
            directory.Hint(hidden.Name) == null, "show only visible metadata, including a real zero");
        Check(directory.Begin(source, [a, b], "", 0, a.Name, refresh: false) == null, "reuse a settled batch on selection");

        var filtered = directory.Begin(source, [a], "visible-a", 0, a.Name, refresh: false)!;
        var filterChange = directory.Begin(source, [a], "visible-a", 1, a.Name, refresh: false)!;
        Check(!directory.Complete(filtered, [available]), "reject late filter on the same aliases");
        var serviceChange = directory.Begin(replacement, [a], "visible-a", 1, a.Name, refresh: false)!;
        Check(!directory.Complete(filterChange, [available]), "reject late previous service response");
        var unavailable = available with { Profile = null, Memory = null, MemoryError = new("data_unavailable", null) };
        Check(directory.Complete(serviceChange, [unavailable]) &&
            directory.Hint(a.Name)?.Contains("暂时无法读取", StringComparison.Ordinal) == true, "data failure remains visible");
        Check(directory.Begin(replacement, [a], "visible-a", 1, a.Name, refresh: false) == null, "failed batch is not polled");
        var refresh = directory.Begin(replacement, [a], "visible-a", 1, a.Name, refresh: true)!;
        Check(directory.Hint(a.Name) == null, "confirmed write invalidates stale count");
        var moved = a with { Host = "192.0.2.77" };
        var newBinding = directory.Begin(replacement, [moved], "visible-a", 1, a.Name, refresh: false)!;
        Check(!directory.Complete(refresh, [available]) && directory.Complete(newBinding, [available]),
            "same alias with a new route replaces the in-flight batch");
        directory.Clear();
        Check(!directory.Complete(newBinding, [available]) && directory.Hint(a.Name) == null,
            "closed or unsupported sidebar ignores late metadata");
    }

    private static async Task<HostContextError> Error(Task task, string code)
    {
        try { await task; }
        catch (HostContextApiException ex) when (ex.Error.Code == code) { return ex.Error; }
        throw new InvalidOperationException($"Expected {code}.");
    }

    private static JsonElement Json(string text) => JsonSerializer.Deserialize<JsonElement>(text);
    private static void Check(bool result, string message)
    {
        if (!result) throw new InvalidOperationException(message);
    }

    private sealed class Fixture : IDisposable
    {
        private readonly HttpListener listener = new();
        private readonly CancellationTokenSource budget = new(TimeSpan.FromSeconds(20));
        private readonly Guid instance = Guid.NewGuid();
        private readonly string directory = Directory.CreateTempSubdirectory("hm11-contract-").FullName;
        private readonly Uri address;
        private string[] capabilities = [];

        internal Fixture()
        {
            using var port = new TcpListener(IPAddress.Loopback, 0);
            port.Start();
            address = new($"http://127.0.0.1:{((IPEndPoint)port.LocalEndpoint).Port}/");
            port.Stop();
            listener.Prefixes.Add(address.AbsoluteUri);
            listener.Start();
        }

        internal CancellationToken Token => budget.Token;

        internal async Task<DaemonClient> Connect(string[] supported)
        {
            capabilities = supported;
            var tokenPath = Path.Combine(directory, "token");
            await File.WriteAllTextAsync(tokenPath, "hm11-fixture", Token);
            var status = JsonSerializer.SerializeToElement(new { record = new { pid = 991 }, config_dir = directory, token_path = tokenPath });
            var connected = DaemonClient.ConnectDiscoveredLocal(address, status, "0.7.0", Token);
            await Health();
            return await connected;
        }

        internal async Task Exchange(string route, JsonElement expected, JsonElement reply,
            HttpStatusCode status = HttpStatusCode.OK, bool replaced = false)
        {
            await Health();
            var connection = await listener.GetContextAsync().WaitAsync(Token);
            var request = connection.Request;
            Check(request.Url?.AbsolutePath == (route.StartsWith('/') ? route : PathPrefix + route) &&
                request.HttpMethod == "POST", $"unexpected route {request.RawUrl}");
            Check(request.Headers["Authorization"] == "Bearer hm11-fixture" &&
                request.Headers["X-Agent2SSH-Workflow-Instance"] == instance.ToString("D"), "loopback workflow authentication");
            using var actual = await JsonDocument.ParseAsync(request.InputStream, cancellationToken: Token);
            Check(JsonElement.DeepEquals(actual.RootElement, expected), $"payload differs for {route}: {actual.RootElement}");
            connection.Response.StatusCode = (int)status;
            Respond(connection, reply);
            await Health(replaced);
        }

        private async Task Health(bool replaced = false)
        {
            var connection = await listener.GetContextAsync().WaitAsync(Token);
            Check(connection.Request.Url?.AbsolutePath == "/health", "instance health check");
            Respond(connection, JsonSerializer.SerializeToElement(new
            {
                ok = true, pid = 991, config_dir = directory, version = "0.7.0", capabilities,
                instance_id = replaced ? Guid.NewGuid() : instance
            }));
        }

        private static void Respond(HttpListenerContext connection, JsonElement body)
        {
            connection.Response.ContentType = "application/json";
            connection.Response.Close(Encoding.UTF8.GetBytes(body.GetRawText()), false);
        }

        public void Dispose()
        {
            listener.Close();
            budget.Dispose();
            Directory.Delete(directory, true);
        }
    }
}
