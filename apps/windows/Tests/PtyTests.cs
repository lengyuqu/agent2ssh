using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Agent2SSHNative;

internal static class PtyTests
{
    private static void Require(bool ok, string check)
    {
        if (!ok) throw new InvalidDataException(check);
    }

    private sealed class Probe : IAsyncDisposable
    {
        private readonly Task pump;
        private readonly MemoryStream output = new();
        internal readonly PtySession Session;
        internal readonly VtSession Vt = new(91, 29);
        internal string? Error;

        internal Probe(DaemonClient client, string alias = "w3-one")
        {
            Session = new(alias, Vt, 91, 29);
            Session.Output += bytes => { lock (output) output.Write(bytes.Span); };
            Session.Error += message => Volatile.Write(ref Error, message);
            pump = Session.Run(client);
        }

        internal void Write(string input) => Require(Session.Send(Encoding.UTF8.GetBytes(input)), "input refused");

        internal string Output
        {
            get { lock (output) return Encoding.UTF8.GetString(output.GetBuffer(), 0, (int)output.Length); }
        }

        internal async Task Wait(Func<bool> done, string check, int seconds = 12)
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(seconds));
            while (!done())
            {
                if (pump.IsCompleted || timeout.IsCancellationRequested)
                {
                    if (pump.IsCompleted) await pump;
                    throw new IOException($"{check} / {Session.Id} {Session.State} {Session.Received} B / {Error}");
                }
                await Task.Delay(30);
            }
        }

        internal async Task Ready()
        {
            await Wait(() => Output.EndsWith("W3> "), "SSH prompt");
            Require(Session.Id != null, "missing terminal_id");
            Console.WriteLine($"connected {Session.Id} {Session.Alias}");
        }

        public async ValueTask DisposeAsync()
        {
            Session.Dispose();
            try { await pump.WaitAsync(TimeSpan.FromSeconds(5)); }
            finally { Vt.Dispose(); output.Dispose(); }
            Require(!Session.Send("late"u8.ToArray()), "late input accepted");
        }
    }

    private static async Task<JsonElement> Pending(HttpClient admin)
    {
        for (int i = 0; i < 100; i++)
        {
            var cards = await admin.GetFromJsonAsync<JsonElement[]>("approvals");
            foreach (var card in cards!)
                if (card.GetProperty("status").GetString() == "pending") return card;
            await Task.Delay(50);
        }
        throw new IOException("No synthetic approval appeared");
    }

    private static async Task<bool> CheckCommand(DaemonClient daemon, HttpClient admin, string mode)
    {
        const string command = "echo W3CHECK 中文";
        await using var p = new Probe(daemon);
        await p.Ready();
        if (mode == "query")
        {
            p.Write("python3 probe.py query\r");
            await p.Wait(() => p.Output.Contains("HEX=1b5b") && p.Output.EndsWith("W3> "), "cursor reply");
            Console.WriteLine("PTY received CPR " + Regex.Match(p.Output, "HEX=([a-f0-9]+)").Groups[1].Value);
        }
        if (mode == "paste")
        {
            var paste = p.Vt.Paste(Encoding.UTF8.GetBytes(command))!;
            Require(p.Session.Send(paste), "paste");
            p.Write("\r");
        }
        else p.Write(command + "\r");
        var card = await Pending(admin);
        string actual = card.GetProperty("command").GetString()!;
        Require(actual.Contains(command), "unexpected test approval");
        using var response = await admin.PostAsync($"approvals/{card.GetProperty("id").GetString()}/approve", null);
        response.EnsureSuccessStatusCode();
        await p.Wait(() => p.Output.Contains("\rW3CHECK 中文\r\n") || p.Output.Contains("\nW3CHECK 中文\r\n"), "approved command output");
        var audit = await admin.GetFromJsonAsync<JsonElement[]>("audit?limit=50");
        string? written = audit!.Select(a => a.GetProperty("command").GetString())
            .FirstOrDefault(c => c!.StartsWith("terminal command ") && c.Contains("W3CHECK"));
        Require(written == "terminal command " + actual, "audit differs from approval");
        Console.WriteLine($"{(actual == command ? "PASS" : "MISMATCH")} {mode} approval/audit UTF8={Convert.ToHexString(Encoding.UTF8.GetBytes(actual))}");
        return actual == command;
    }

    private static async Task Decisions(DaemonClient daemon, HttpClient admin)
    {
        foreach (var decision in new[] { "approve", "reject", "timeout" })
        {
            const string command = "echo W3CHECK";
            var exec = admin.PostAsJsonAsync("exec", new { host = "w3-two", command });
            var card = await Pending(admin);
            Require(card.GetProperty("command").GetString() == command, "independent card");
            if (decision != "timeout")
                (await admin.PostAsync($"approvals/{card.GetProperty("id")}/{decision}", null)).EnsureSuccessStatusCode().Dispose();
            using var result = await exec;
            Require(result.IsSuccessStatusCode == (decision == "approve"), $"independent {decision} {result.StatusCode}");
            if (result.IsSuccessStatusCode)
                Require((await result.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("stdout").GetString() == "W3CHECK\n", "exec stdout");

            foreach (bool split in new[] { false, true })
            {
                await using var p = new Probe(daemon);
                await p.Ready();
                if (split)
                {
                    foreach (char c in command) p.Write(c.ToString());
                    await p.Wait(() => p.Output.Contains(command), "remote line editor");
                    p.Write("\r");
                }
                else p.Write(command + "\r");
                card = await Pending(admin);
                Require(card.GetProperty("command").GetString() == command, "PTY approval text");
                p.Write("~"); // Deliberately no CR. Never submit the rejected line.
                await Task.Delay(160);
                Require(!p.Output.Contains('~'), "queued input overtook approval");
                if (decision != "timeout")
                    (await admin.PostAsync($"approvals/{card.GetProperty("id")}/{decision}", null)).EnsureSuccessStatusCode().Dispose();
                await p.Wait(() => p.Output.Contains('~'), "queued character");
                Require(p.Output.Contains("\rW3CHECK\r\n") == (decision == "approve"), "PTY execution marker");
                if (decision != "approve")
                {
                    Require(p.Error != null && p.Output.Contains(command) == split, "denied input boundary");
                    Require(p.Vt.Text().Contains(split ? "W3CHECK~" : "W3> ~"), "remote pending line");
                }
            }
            Console.WriteLine($"PASS {decision} independent exec, whole line and separate CR");
        }
        await using var lines = new Probe(daemon);
        await lines.Ready();
        lines.Write("echo BEFORE\recho W3CHECK\recho AFTER\r");
        var multi = await Pending(admin);
        Require(multi.GetProperty("command").GetString() == "echo W3CHECK", "multiline approval");
        (await admin.PostAsync($"approvals/{multi.GetProperty("id")}/reject", null)).EnsureSuccessStatusCode().Dispose();
        await lines.Wait(() => lines.Error != null, "multiline rejection");
        lines.Write("~");
        await lines.Wait(() => lines.Output.EndsWith('~'), "post-reject marker");
        Require(!lines.Output.Contains("BEFORE") && !lines.Output.Contains("AFTER"), "partially forwarded denied message");
        Console.WriteLine("PASS rejection drops the whole multiline frame");
    }

    private static async Task Exercise(DaemonClient daemon, HttpClient admin)
    {
        Guid? old;
        // Keep the TUI batch on the other fixture alias so the approval matrix
        // and the view tests each fit the daemon's default per-host budget.
        await using (var p = new Probe(daemon, "w3-two"))
        {
            await p.Ready();
            old = p.Session.Id;
            p.Write("stty size\r");
            await p.Wait(() => p.Output.Contains("29 91\r\n"), "initial resize");
            p.Vt.Resize(103, 31, 10, 20);
            Require(p.Session.Resize(103, 31), "resize queue");
            await Task.Delay(250);
            p.Write("stty size\r");
            await p.Wait(() => p.Output.Contains("31 103\r\n"), "subsequent resize");
            p.Write("python3 probe.py input\r");
            await p.Wait(() => p.Output.Contains("RAW_READY"), "raw input");
            p.Write("中文");
            Require(p.Session.Send(p.Vt.Key(VtKey.Enter)), "CR");
            await p.Wait(() => p.Output.Contains("HEX=e4b8ade696870d"), "UTF8+CR");
            Console.WriteLine("PASS stty 29x91 -> 31x103, raw PTY E4B8ADE696870D");
            foreach (var (app, quit) in new[] { ("vim -Nu NONE -i NONE -n", ":q!\r"), ("seq 1000 | less", "q"), ("tmux -L demo new", "exit\r") })
            {
                p.Write(app + "\r");
                await p.Wait(() => p.Vt.Frame().Alternate, $"{app} alternate");
                await Task.Delay(1200);
                p.Write(quit);
                for (int i = 0; i < 30 && p.Vt.Frame().Alternate; i++)
                {
                    await Task.Delay(100);
                    var cards = await admin.GetFromJsonAsync<JsonElement[]>("approvals");
                    foreach (var card in cards!.Where(c => c.GetProperty("status").GetString() == "pending"))
                    {
                        var actual = card.GetProperty("command").GetString()!;
                        Require(card.GetProperty("host").GetString() == p.Session.Alias && actual.EndsWith(quit.Trim()), "unknown TUI card");
                        Console.WriteLine($"TUI exit approval: {actual.Length - quit.Trim().Length} extra characters");
                        (await admin.PostAsync($"approvals/{card.GetProperty("id")}/approve", null)).EnsureSuccessStatusCode().Dispose();
                    }
                }
                await p.Wait(() => !p.Vt.Frame().Alternate && p.Vt.Text().TrimEnd().EndsWith("W3>"), $"{app} return");
                Require(p.Vt.Frame().Rows.SelectMany(row => row).Any(c => c.Text == "W"), "primary content");
                Console.WriteLine($"PASS {app} -> primary");
            }
            p.Write("echo $$\r");
            await p.Wait(() => Regex.IsMatch(p.Output, @"\r\d+\r\n.*W3> "), "shell PID");
            string pid = Regex.Matches(p.Output, @"\r(\d+)\r\n")[^1].Groups[1].Value;
            long baseline = p.Session.Received;
            p.Write("seq 1 310000\r");
            await p.Wait(() => p.Session.Received > baseline + 2097152 && p.Output.EndsWith("W3> "), "background output", 45);
            Require(p.Vt.Text().Contains("310000") && p.Session.Id == old, "final VT marker");
            p.Write("echo PID=$$\r");
            await p.Wait(() => p.Output.Contains($"PID={pid}\r\n"), "same shell");
            Console.WriteLine($"PASS {p.Session.Received - baseline} B with no intermediate draws and same shell");
        }
        await using var next = new Probe(daemon, "w3-one");
        await next.Ready();
        Require(next.Session.Id != old && !next.Output.Contains("310000"), "cross-session contamination");
    }

    private static async Task Restart(string tools, DaemonClient daemon, HttpClient admin)
    {
        await using var prior = new Probe(daemon);
        await prior.Ready();
        prior.Write("not-submitted");
        await prior.Wait(() => prior.Output.Contains("not-submitted"), "pending input");
        using var response = await admin.PostAsJsonAsync("shutdown", new { expect_pid = daemon.Pid });
        response.EnsureSuccessStatusCode();
        await prior.Wait(() => prior.Session.State == PtyState.Closed, "closed after shutdown");
        Require(!prior.Session.Send("late"u8.ToArray()), "accepted input after shutdown");
        string pidFile = Path.Join(Environment.GetEnvironmentVariable("AGENT2SSH_CONFIG_DIR"), "daemon.pid");
        for (int i = 0; i < 100 && File.Exists(pidFile); i++) await Task.Delay(100);
        using var fresh = await DaemonClient.Discover(tools, CancellationToken.None);
        Require(fresh.Pid != daemon.Pid, "daemon did not change");
        bool stale = false;
        try { await daemon.Verify(CancellationToken.None); }
        catch (IOException) { stale = true; }
        Require(stale, "old client accepted new instance");
        await using var next = new Probe(fresh, "w3-two");
        await next.Ready();
        Require(prior.Session.Id != next.Session.Id && !next.Output.Contains("not-submitted"), "input replay");
        Console.WriteLine("PASS isolated daemon shutdown, rediscovery and no replay");
    }

    private static async Task ExpectConflict(string tools, string label)
    {
        try
        {
            using var unexpected = await DaemonClient.Discover(tools, CancellationToken.None);
            throw new InvalidOperationException($"Accepted {label}");
        }
        catch (IOException e) when (e.Message.Contains("daemon 状态"))
        {
            Console.WriteLine($"PASS refused {label}");
        }
    }

    private static async Task CheckDiscovery(string tools, string config)
    {
        using var port = new System.Net.Sockets.TcpListener(
            System.Net.IPEndPoint.Parse(Environment.GetEnvironmentVariable("AGENT2SSH_DAEMON_ADDR")!));
        port.Start();
        using var done = new CancellationTokenSource();
        var reject = Task.Run(async () =>
        {
            while (!done.IsCancellationRequested)
            {
                using var peer = await port.AcceptTcpClientAsync(done.Token);
            }
        });
        try
        {
            await ExpectConflict(tools, "occupied port");
            Require(!File.Exists(Path.Join(config, "daemon.pid")), "started on occupied port");
        }
        finally
        {
            done.Cancel();
            try { await reject; } catch (OperationCanceledException) { }
        }
    }

    internal static async Task<int> Run(string tools, bool viewOnly)
    {
        string config = Environment.GetEnvironmentVariable("AGENT2SSH_CONFIG_DIR")!;
        Require(config != null && Path.GetFileName(config).StartsWith("Agent2SSH-W3-") &&
            File.Exists(Path.Join(config, "client")), "Use the isolated test-pty.ps1 fixture");
        using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(60));
        var ct = stop.Token;
        if (!viewOnly) await CheckDiscovery(tools, config!);
        var clients = await Task.WhenAll(DaemonClient.Discover(tools, ct), DaemonClient.Discover(tools, ct));
        using var daemon = clients[0];
        using var other = clients[1];
        Require(daemon.Pid == other.Pid, "concurrent discovery");
        Console.WriteLine("PASS concurrent discovery and reuse");
        var inventory = await daemon.Inventory(ct);
        Require(!inventory.Paused && inventory.Hosts.Length == 2 && inventory.Hosts.All(h =>
            h.Host == "127.0.0.1" && h.Matches("demo") && h.Name is "w3-one" or "w3-two"), "fixture hosts/gate");
        using var admin = new HttpClient(new HttpClientHandler { UseProxy = false }) { BaseAddress = daemon.Endpoint };
        admin.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer",
            File.ReadAllText(Path.Join(config, "daemon.token")).Trim());
        bool aligned = true;
        if (!viewOnly)
        {
            var otherConfig = Directory.CreateDirectory(Path.Join(config, "other")).FullName;
            try
            {
                Environment.SetEnvironmentVariable("AGENT2SSH_CONFIG_DIR", otherConfig);
                await ExpectConflict(tools, "another configuration");
                File.WriteAllText(Path.Join(otherConfig, "daemon.pid"), Environment.ProcessId.ToString());
                await ExpectConflict(tools, "wrong PID");
            }
            finally { Environment.SetEnvironmentVariable("AGENT2SSH_CONFIG_DIR", config); }
            await daemon.Verify(ct);
            foreach (var mode in new[] { "plain", "query", "paste" })
                aligned &= await CheckCommand(daemon, admin, mode);
            await Decisions(daemon, admin);
        }
        await Exercise(daemon, admin);
        await Restart(tools, daemon, admin);
        return aligned ? 0 : 2;
    }
}
