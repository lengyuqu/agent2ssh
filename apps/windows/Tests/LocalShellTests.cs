using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Reflection;
using System.Text;
using System.Text.Json;
using Agent2SSHNative;

internal static class LocalShellTests
{
    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidOperationException(message);
    }

    private sealed class Fixture : IDisposable
    {
        internal readonly Guid Instance = Guid.NewGuid();
        internal readonly DaemonClient Client;
        internal readonly HttpListener Listener = new();
        private readonly CancellationTokenSource budget = new(TimeSpan.FromSeconds(12));
        internal CancellationToken Token => budget.Token;
        private const string Config = @"C:\l1-isolated";
        internal Fixture()
        {
            using var port = new TcpListener(IPAddress.Loopback, 0);
            port.Start();
            var uri = new Uri($"http://127.0.0.1:{((IPEndPoint)port.LocalEndpoint).Port}/");
            port.Stop();
            Listener.Prefixes.Add(uri.AbsoluteUri);
            Listener.Start();
            const BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
            var status = JsonSerializer.SerializeToElement(new { record = new { pid = 421 }, config_dir = Config });
            Client = (DaemonClient)Activator.CreateInstance(typeof(DaemonClient), flags, null, [uri, status, "0.6.0"], null)!;
            typeof(DaemonClient).GetProperty("DiscoveryInstanceId", flags)!.SetValue(Client, Instance);
            var http = (HttpClient)typeof(DaemonClient).GetField("http", flags)!.GetValue(Client)!;
            http.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", "synthetic");
        }

        internal async Task Health(bool support = true, bool replaced = false, bool named = false)
        {
            var request = await Listener.GetContextAsync().WaitAsync(Token);
            Check(request.Request.RawUrl == "/health", "expected health check");
            var body = JsonSerializer.SerializeToUtf8Bytes(new { ok = true, pid = 421, config_dir = Config, version = "0.6.0",
                capabilities = !support ? Array.Empty<string>() : named ? ["terminal.local", "terminal.local.environments"] : ["terminal.local"], instance_id = replaced ? Guid.NewGuid() : Instance });
            request.Response.ContentType = "application/json";
            request.Response.Close(body, false);
        }

        internal async Task Catalog(object[] rows, bool replaced = false)
        {
            await Health(named: true);
            var ctx = await Listener.GetContextAsync().WaitAsync(Token);
            Check(ctx.Request.RawUrl == "/local-environments" && ctx.Request.Headers["Authorization"] == "Bearer synthetic",
                "wrong catalog path or authentication");
            ctx.Response.ContentType = "application/json";
            ctx.Response.Close(JsonSerializer.SerializeToUtf8Bytes(new { environments = rows }), false);
            await Health(named: true, replaced: replaced);
        }

        internal async Task<WebSocket> Accept(bool local = true, string host = "local")
        {
            if (!local || host == "local") await Health();
            else await Catalog([Row(host)]);
            var ctx = await Listener.GetContextAsync().WaitAsync(Token);
            var req = ctx.Request;
            Check(req.RawUrl == $"/{(local ? "local-terminal" : "terminal")}?host={Uri.EscapeDataString(host)}", $"wrong route {req.RawUrl}");
            Check(req.Headers["Authorization"] == "Bearer synthetic" && req.Headers["x-agent2ssh-terminal-route"] == null,
                "authentication or SSH route");
            Check(req.Headers["X-Agent2SSH-Cancel-Line"] == "ctrl-c", "clear a partially typed line after rejection");
            Check(req.Headers["X-Agent2SSH-Workflow-Instance"] == (local ? Instance.ToString() : null), "instance binding");
            return (await ctx.AcceptWebSocketAsync(null).WaitAsync(Token)).WebSocket;
        }

        internal Task Text(WebSocket server, object value) =>
            server.SendAsync(JsonSerializer.SerializeToUtf8Bytes(value).AsMemory(), WebSocketMessageType.Text, true, Token).AsTask();

        internal async Task<string> Read(WebSocket server, WebSocketMessageType type)
        {
            var b = new byte[2048];
            var msg = await server.ReceiveAsync(b.AsMemory(), Token);
            Check(msg.EndOfMessage && msg.MessageType == type, "unexpected frame");
            return Encoding.UTF8.GetString(b, 0, msg.Count);
        }

        internal async Task Ready(WebSocket server, Guid id, Guid? recording, string host = "local")
        {
            await Text(server, new { type = "connected", host, target_kind = "local", shell = "pwsh.exe",
                terminal_id = id, recording_id = recording });
            var size = JsonSerializer.Deserialize<JsonElement>(await Read(server, WebSocketMessageType.Text));
            Check(size.GetProperty("type").GetString() == "resize" && size.GetProperty("cols").GetInt32() == 100 &&
                size.GetProperty("rows").GetInt32() == 32, "initial size");
        }
        public void Dispose() { Client.Dispose(); Listener.Close(); budget.Dispose(); }
    }

    private static async Task Denied(bool replaced)
    {
        using var f = new Fixture();
        using var vt = new VtSession(80, 24);
        using var session = new PtySession("local", vt, 80, 24, TerminalKind.LocalShell, f.Instance);
        var run = session.Run(f.Client);
        await f.Health(replaced, replaced);
        try { await run.WaitAsync(f.Token); throw new Exception("unsupported terminal accepted"); }
        catch (DaemonInstanceChangedException) when (replaced) { }
        catch (InvalidDataException e) when (!replaced && e.Message == DaemonClient.LocalUnsupported) { }
        Check(session.State == PtyState.Closed && session.Id == null && !session.Send([1]), "fallback");
    }

    private static async Task Mixed()
    {
        using var f = new Fixture();
        using var a = new VtSession(100, 32);
        using var b = new VtSession(100, 32);
        using var c = new VtSession(100, 32);
        using var one = new PtySession("local", a, 100, 32, TerminalKind.LocalShell, f.Instance);
        using var two = new PtySession("local", b, 100, 32, TerminalKind.LocalShell, f.Instance);
        using var ssh = new PtySession("local", c, 100, 32);
        var run = one.Run(f.Client);
        using var s1 = await f.Accept();
        Check(!one.SendUserInput([13]), "pre-ready input");
        var rid = Guid.NewGuid();
        await f.Ready(s1, Guid.NewGuid(), rid);
        var run2 = two.Run(f.Client);
        using var s2 = await f.Accept();
        await f.Ready(s2, Guid.NewGuid(), null);
        var runSsh = ssh.Run(f.Client);
        using var s3 = await f.Accept(false);
        await f.Text(s3, new { type = "connected", host = "local", terminal_id = Guid.NewGuid() });
        await f.Read(s3, WebSocketMessageType.Text);
        Check(one.RecordingId == rid && two.RecordingId == null && one.Id != two.Id &&
            one.Target == "本机 · pwsh.exe" && ssh.Target == "SSH · local", "endpoint collision");
        var refused = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        one.Error += message => refused.TrySetResult(message);
        await f.Text(s1, new { type = "error", error = "审批拒绝" });
        Check(await refused.Task.WaitAsync(f.Token) == "审批拒绝" && one.Writable, "recoverable refusal");
        Check(one.Insert("中文\r\n") && two.Insert("two") && ssh.Insert("ssh"), "insert failed");
        Check(await f.Read(s1, WebSocketMessageType.Binary) == "中文" &&
            await f.Read(s2, WebSocketMessageType.Binary) == "two" &&
            await f.Read(s3, WebSocketMessageType.Binary) == "ssh", "wrong pane or extra submit");
        await s1.SendAsync("output"u8.ToArray().AsMemory(), WebSocketMessageType.Binary, true, f.Token);
        await f.Text(s1, new { type = "shutdown" });
        while (one.State != PtyState.Draining) await Task.Delay(5, f.Token);
        Check(!one.Insert("old") && one.Received == 6 && two.Received == 0, "late input");
        foreach (var socket in new[] { s1, s2, s3 })
            await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "", f.Token);
        await Task.WhenAll(run, run2, runSsh).WaitAsync(f.Token);
        Check(one.State == PtyState.Closed && !two.Writable && !ssh.Writable, "session leak");
    }

    private static async Task Stale(bool close)
    {
        using var f = new Fixture();
        using var vt = new VtSession(100, 32);
        using var session = new PtySession("local", vt, 100, 32, TerminalKind.LocalShell, f.Instance);
        var run = session.Run(f.Client);
        using var socket = await f.Accept();
        if (close) session.Dispose();
        try
        {
            await f.Text(socket, new { type = "connected", host = "local", target_kind = close ? "local" : "ssh",
                terminal_id = Guid.NewGuid(), shell = "pwsh" });
        }
        catch (WebSocketException) when (close) { }
        try { await run.WaitAsync(f.Token); Check(close, "wrong target accepted"); }
        catch (InvalidDataException) when (!close) { }
        Check(!session.Writable && session.Id == null, "late ready resurrected session");
    }

    private static object Row(string id, bool available = true, bool valid = true, bool terminal = true) =>
        new { id, description = "fixture", @base = "pwsh", env_count = 0, source = "user",
            available, valid, terminal_available = terminal, terminal_problem = terminal ? null : "exec only" };

    private static async Task InvalidNamed(string reason)
    {
        using var f = new Fixture();
        using var vt = new VtSession(100, 32);
        const string id = "local:dev";
        using var session = new PtySession(id, vt, 100, 32, TerminalKind.LocalShell, f.Instance);
        var run = session.Run(f.Client);
        var old = new { id, available = true, valid = true };
        WebSocket? server = null;
        switch (reason)
        {
            case "unsupported": await f.Health(); break;
            case "missing field": await f.Catalog([old]); break;
            case "invalid": await f.Catalog([Row(id, valid: false)]); break;
            case "unavailable": await f.Catalog([Row(id, available: false)]); break;
            case "exec only": await f.Catalog([Row(id, terminal: false)]); break;
            case "removed": await f.Catalog([Row("local:DEV"), Row("local")]); break;
            case "duplicate": await f.Catalog([Row(id), Row(id)]); break;
            case "replaced": await f.Catalog([Row(id)], replaced: true); break;
            default:
                server = await f.Accept(host: id);
                Check(!session.Send([13]) && session.Id == null, "input accepted during initialization");
                if (reason == "init failure") await f.Text(server, new { type = "error", error = "startup failed" });
                else await f.Text(server, new { type = "connected", host = reason, shell = "pwsh", target_kind = "local",
                    terminal_id = Guid.NewGuid() });
                break;
        }
        try
        {
            await run.WaitAsync(f.Token);
            throw new Exception($"accepted {reason}");
        }
        catch (DaemonInstanceChangedException) when (reason == "replaced") { }
        catch (InvalidDataException e) when (reason != "replaced")
        {
            if (reason == "exec only") Check(e.Message.Contains("exec only"), "missing problem");
            if (reason == "init failure") Check(e.Message.Contains("startup failed"), "startup reason");
        }
        finally { server?.Dispose(); }
        Check(session.State == PtyState.Closed && !session.Writable && session.Id == null, "failed named terminal survived");
    }

    private static async Task Named()
    {
        using var f = new Fixture();
        using var a = new VtSession(100, 32);
        using var b = new VtSession(100, 32);
        using var c = new VtSession(100, 32);
        const string first = "local:dev", second = "local:qa";
        using var one = new PtySession(first, a, 100, 32, TerminalKind.LocalShell, f.Instance);
        using var two = new PtySession(second, b, 100, 32, TerminalKind.LocalShell, f.Instance);
        using var ssh = new PtySession(first, c, 100, 32);
        var run = one.Run(f.Client);
        using var s1 = await f.Accept(host: first);
        var recording = Guid.NewGuid();
        await f.Ready(s1, Guid.NewGuid(), recording, first);
        var run2 = two.Run(f.Client);
        using var s2 = await f.Accept(host: second);
        await f.Ready(s2, Guid.NewGuid(), null, second);
        var runSsh = ssh.Run(f.Client);
        using var s3 = await f.Accept(false, first);
        await f.Text(s3, new { type = "connected", host = first, terminal_id = Guid.NewGuid() });
        await f.Read(s3, WebSocketMessageType.Text);
        Check(one.LocalEnvironmentId == first && one.LocalEnvironmentBase == "pwsh" && two.LocalEnvironmentId == second && ssh.LocalEnvironmentId == null &&
            ssh.Target == "SSH · local:dev" && one.Target.Contains(first) && two.Target.Contains(second) &&
            one.Shell == two.Shell && one.RecordingId == recording && one.Id != two.Id, "lost environment identity");
        Check(one.Insert("first") && two.Insert("second") && ssh.Insert("ssh"), "named insert");
        Check(await f.Read(s1, WebSocketMessageType.Binary) == "first" &&
            await f.Read(s2, WebSocketMessageType.Binary) == "second" &&
            await f.Read(s3, WebSocketMessageType.Binary) == "ssh", "named panes cross-delivered");

        // A removed definition cannot reopen as local. Existing processes stay usable.
        using var d = new VtSession(100, 32);
        using var reopened = new PtySession(first, d, 100, 32, TerminalKind.LocalShell, f.Instance);
        var reopen = reopened.Run(f.Client);
        await f.Catalog([Row(second)]);
        try { await reopen.WaitAsync(f.Token); throw new Exception("deleted target reopened"); }
        catch (InvalidDataException) { }
        Check(one.Insert("still live") && await f.Read(s1, WebSocketMessageType.Binary) == "still live", "hot edit rebound session");
        foreach (var socket in new[] { s1, s2, s3 })
            await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "", f.Token);
        await Task.WhenAll(run, run2, runSsh).WaitAsync(f.Token);
    }

    private static async Task Distribution()
    {
        using var f = new Fixture();
        using var vt = new VtSession(100, 32);
        const string id = "local:wsl:Ubuntu 测试";
        using var session = new PtySession(id, vt, 100, 32, TerminalKind.LocalShell, f.Instance);
        var run = session.Run(f.Client);
        using var socket = await f.Accept(host: id);
        await f.Ready(socket, Guid.NewGuid(), null, id);
        Check(session.Writable && session.Alias == id, "WSL distribution identity");
        await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "", f.Token);
        await run.WaitAsync(f.Token);
    }

    private static void Metadata()
    {
        using var f = new Fixture();
        var bookmark = new LocalShellBookmark(f.Client.BackupConfigDirectory, f.Instance, "local:qa");
        Check(bookmark.Matches(f.Client) && !(bookmark with { Instance = Guid.NewGuid() }).Matches(f.Client)
            && !(bookmark with { ConfigDirectory = "other" }).Matches(f.Client)
            && !(bookmark with { Id = "local:docker:abc" }).Matches(f.Client), "offline target lost binding");
        var legacy = JsonSerializer.Deserialize<RecordingInfo>("""{"host":"local:qa"}""", DaemonClient.ReviewJson)!;
        var recorded = JsonSerializer.Deserialize<RecordingInfo>(
            """{"host":"local:qa","localShell":"pwsh.exe"}""", DaemonClient.ReviewJson)!;
        Check(legacy.Target == "local:qa" && recorded.Target == "本机 · local:qa · pwsh.exe" &&
            (recorded with { Host = "local" }).Target == "本机 · pwsh.exe", "recording source");
        var input = JsonSerializer.Deserialize<AuditEntry>(
            """{"action":"terminal_send","command":"terminal command echo task"}""", DaemonClient.ReviewJson)!;
        Check(input.InsertableCommand == "echo task" && (input with { Action = "exec" }).InsertableCommand == input.Command,
            "audit command differs");
        var row = new LocalEnvironment("local:qa", "pwsh", "", 1, "user", true, null, true, null, true);
        var catalog = LocalTerminalCatalog.Choices([row, row with { Id = "local" },
            row with { Id = "local:cmd", Source = "builtin" }, row with { Id = "local:ab" }]);
        Check(catalog.Select(r => r.Id).SequenceEqual(["local:cmd", "local:ab", "local:qa"]) &&
            LocalTerminalCatalog.Require(catalog, row.Id).TerminalDisabledReason == null, "catalog order");
        var duplicate = row with { Valid = false, TerminalAvailable = false, Problem = "duplicate id" };
        var diagnosticRows = LocalTerminalCatalog.Choices([duplicate, row]);
        Check(diagnosticRows.Length == 2 && diagnosticRows.Count(r => r.TerminalDisabledReason == null) == 1 &&
            LocalTerminalCatalog.Require(diagnosticRows, row.Id) == row, "diagnostic masked the valid target");
        Check(LocalTerminalCatalog.Choices([row, row]).All(r => r.TerminalDisabledReason != null),
            "two valid rows cannot be resolved by guessing");
        var execOnly = row with { TerminalAvailable = false };
        Check(execOnly.Unusable == "" && execOnly.TerminalDisabledReason != null, "terminal availability changed exec");
    }

    internal static async Task Verify()
    {
        Metadata();
        await Denied(false);
        await Denied(true);
        await Stale(false);
        await Stale(true);
        await Mixed();
        Console.WriteLine("PASS L1 local shell WebSocket fixture (5 scenarios incl. same-name SSH and split)");
        foreach (var name in new[] { "local:", "Local:dev", "local:DEV", "local:wsl:", "local:cmd:x", "local:docker:123",
            "local:wslc:123", "local:apple:123", "local:wsl:debian:foo", "local:zsh", "local:sh" })
            Check(!LocalTerminalCatalog.IsNamedId(name), $"invalid environment {name}");
        foreach (var reason in new[] { "unsupported", "missing field", "invalid", "unavailable", "exec only",
            "removed", "duplicate", "replaced", "init failure", "local", "local:DEV", "local:qa" })
            await InvalidNamed(reason);
        await Named();
        await Distribution();
        Console.WriteLine("PASS L2 named terminal WebSocket fixture (14 scenarios incl. WSL, mixed SSH, stale catalog, initialization)");
    }
}
