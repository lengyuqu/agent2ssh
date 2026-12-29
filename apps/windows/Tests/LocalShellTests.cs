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

        internal async Task Health(bool support = true, bool replaced = false)
        {
            var request = await Listener.GetContextAsync().WaitAsync(Token);
            Check(request.Request.RawUrl == "/health", "expected health check");
            var body = JsonSerializer.SerializeToUtf8Bytes(new { ok = true, pid = 421, config_dir = Config, version = "0.6.0",
                capabilities = support ? new[] { "terminal.local" } : [], instance_id = replaced ? Guid.NewGuid() : Instance });
            request.Response.ContentType = "application/json";
            request.Response.Close(body, false);
        }

        internal async Task<WebSocket> Accept(bool local = true)
        {
            await Health();
            var ctx = await Listener.GetContextAsync().WaitAsync(Token);
            var req = ctx.Request;
            Check(req.RawUrl == (local ? "/local-terminal?host=local" : "/terminal?host=local"), "wrong route");
            Check(req.Headers["Authorization"] == "Bearer synthetic" && req.Headers["x-agent2ssh-terminal-route"] == null,
                "authentication or SSH route");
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

        internal async Task Ready(WebSocket server, Guid id, Guid? recording)
        {
            await Text(server, new { type = "connected", host = "local", target_kind = "local", shell = "pwsh.exe",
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

    internal static async Task Verify()
    {
        await Denied(false);
        await Denied(true);
        await Stale(false);
        await Stale(true);
        await Mixed();
        Console.WriteLine("PASS L1 local shell WebSocket fixture (5 scenarios incl. same-name SSH and split)");
    }
}
