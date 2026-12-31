using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record HostEntry(string Name, string Host, string? User = null, int? Port = null,
    string[]? Tags = null, string? KeyPath = null, string? JumpHost = null, string? ProxyId = null,
    string? RiskOverride = null, string Group = "default", string? Env = null, string? Role = null,
    string? Owner = null, string? InitCommand = null, bool AiAllowed = true)
{
    [System.Text.Json.Serialization.JsonIgnore]
    public string Address => $"{(User == null ? "" : User + "@")}{(Host.Contains(':') ? $"[{Host}]" : Host)}:{Port ?? 22}";

    internal bool Matches(string query, string? groupName = null) =>
        query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).All(term =>
            new[] { Name, Address, Env, Role, Owner, Group, groupName }.Concat(Tags ?? [])
                .Any(field => field?.Contains(term, StringComparison.OrdinalIgnoreCase) == true));

    internal bool ChangesConnection(HostEntry other) => Name != other.Name || Host != other.Host ||
        Port != other.Port || User != other.User || KeyPath != other.KeyPath ||
        JumpHost != other.JumpHost || ProxyId != other.ProxyId;
}

internal sealed record ConnectionPhase(string Host, string Address, int Hop, string Phase, ulong DurationMs, string? Error);
internal sealed record ConnectionAttempt(Guid Id, string Host, string Address, DateTimeOffset StartedAt, string Phase,
    int Hop, string HopHost, bool Finished, string? Error, ulong TotalMs, ConnectionPhase[]? Phases);
internal sealed record AutoReuseStatus(string State, ulong ActiveChannels, ulong ReusedChannels, ulong? IdleRemainingSecs);

internal sealed record Retained(string Host, bool Connected, bool Healthy)
{
    public bool Reconnecting { get; init; }
    public string? State { get; init; }
    public string? LastError { get; init; }
    public ulong? ActiveChannels { get; init; }
    public ulong? ReusedChannels { get; init; }
    public ulong? ReuseCount { get; init; }
    public ConnectionAttempt? Attempt { get; init; }
    public AutoReuseStatus? AutoReuse { get; init; }

    internal AutoReuseStatus? AutomaticTransport => Connected || Reconnecting ? null : AutoReuse;

    public string StateTitle => (Reconnecting, Connected, Healthy, State, AutomaticTransport?.State) switch
    {
        (true, _, _, _, _) => "显式保持 · 正在重连",
        (_, true, true, _, _) => "显式保持 · 已连接",
        (_, true, _, _, _) => "显式保持 · 连接异常",
        (_, _, _, "failed" or "recovery_failed" or "unhealthy", _) => "连接异常",
        (_, _, _, _, "connecting") => "自动复用 · 正在连接",
        (_, _, _, _, "active") => "自动复用 · 使用中",
        (_, _, _, _, "idle") => "自动复用 · 空闲",
        (_, _, _, _, not null) => "自动复用",
        _ => "未连接"
    };

    public string? ChannelSummary
    {
        get
        {
            if (AutomaticTransport is { } automatic)
            {
                string counts = $"活动通道 {automatic.ActiveChannels} · 已复用通道 {automatic.ReusedChannels}";
                return automatic.State == "idle" && automatic.IdleRemainingSecs is { } remaining
                    ? $"{counts} · 约 {remaining} 秒后回收" : counts;
            }
            return (Connected || Reconnecting) && ActiveChannels is { } active && ReusedChannels is { } reused
                ? $"活动通道 {active} · 已复用通道 {reused}" : null;
        }
    }
}
internal sealed record Inventory(HostEntry[] Hosts, bool Paused, Retained[] Connections);

internal sealed partial class DaemonClient : IDisposable
{
    private readonly HttpClient http;
    private readonly HttpClient managementHttp;
    private readonly HttpClient filesHttp;
    internal int Pid { get; }
    internal Guid? DiscoveryInstanceId { get; private set; }
    internal string? DaemonVersion { get; private set; }
    internal Uri Endpoint => http.BaseAddress!;
    private readonly string config;
    private readonly string version;
    private IReadOnlySet<string> capabilities = new HashSet<string>();
    private IReadOnlySet<string> privilegeMethods = new HashSet<string>();

    private DaemonClient(Uri endpoint, JsonElement status, string version)
    {
        Pid = status.GetProperty("record").GetProperty("pid").GetInt32();
        config = status.GetProperty("config_dir").GetString()!;
        this.version = version;
        http = NewHttp(endpoint, 10);
        managementHttp = NewHttp(endpoint, 45);
        filesHttp = NewHttp(endpoint, 3600);
    }

    private static HttpClient NewHttp(Uri endpoint, int seconds) =>
        new(new HttpClientHandler { UseProxy = false, AllowAutoRedirect = false })
        {
            BaseAddress = endpoint,
            Timeout = TimeSpan.FromSeconds(seconds)
        };

    public void Dispose()
    {
        http.Dispose();
        managementHttp.Dispose();
        filesHttp.Dispose();
    }

    internal bool Supports(string capability) => capabilities.Contains(capability);
    internal bool SupportsManagedMethod(string method) => Endpoint.IsLoopback &&
        Supports(DesktopPrivilege.Exec) && privilegeMethods.Contains(method);
    internal bool SupportsPrivilegeReview => DesktopPrivilege.SupportsReview(Supports, privilegeMethods.Contains);

    internal bool SameSession(DaemonClient other) => Pid == other.Pid && Endpoint == other.Endpoint && DiscoveryInstanceId == other.DiscoveryInstanceId &&
        StringComparer.OrdinalIgnoreCase.Equals(Normalize(config), Normalize(other.config)) &&
        Equals(http.DefaultRequestHeaders.Authorization, other.http.DefaultRequestHeaders.Authorization);

    /// <summary>Stable identity for scoping Gate prompts and late responses to one daemon instance.</summary>
    internal string IdentityKey => $"{Pid}@{Endpoint.Authority}|{Normalize(config)}";

    private static async Task<string> Cli(string path, CancellationToken ct, params string[] args)
    {
        // The Windows daemon child can inherit pipe handles past CLI exit.
        // Start only needs the exit status. Read JSON from a separate status call.
        bool redirect = args is not ["daemon", "start"];
        var start = new ProcessStartInfo(path)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = redirect,
            StandardOutputEncoding = redirect ? Encoding.UTF8 : null,
            RedirectStandardError = redirect,
            StandardErrorEncoding = redirect ? Encoding.UTF8 : null
        };
        foreach (var arg in args) start.ArgumentList.Add(arg);
        using var process = Process.Start(start) ?? throw new IOException("无法启动包内 CLI");
        var output = redirect ? process.StandardOutput.ReadToEndAsync(ct) : Task.FromResult("");
        var error = redirect ? process.StandardError.ReadToEndAsync(ct) : Task.FromResult("daemon 启动失败");
        try { await process.WaitForExitAsync(ct); }
        catch (OperationCanceledException)
        {
            if (!process.HasExited) process.Kill(); // Never kill the shared daemon child.
            throw;
        }
        if (process.ExitCode != 0) throw new IOException((await error).Trim());
        return (await output).Trim();
    }

    private static Uri LocalEndpoint()
    {
        string? address = Environment.GetEnvironmentVariable("AGENT2SSH_DAEMON_ADDR")?.Trim();
        if (string.IsNullOrEmpty(address)) address = "127.0.0.1:7722";
        if (address.StartsWith("localhost:", StringComparison.OrdinalIgnoreCase))
            address = "127.0.0.1" + address[9..];
        if (!IPEndPoint.TryParse(address, out var ep) || ep.Port == 0)
            throw new InvalidDataException("daemon 地址格式错误");
        if (ep.Address.Equals(IPAddress.Any)) ep.Address = IPAddress.Loopback;
        if (ep.Address.Equals(IPAddress.IPv6Any)) ep.Address = IPAddress.IPv6Loopback;
        if (!IPAddress.IsLoopback(ep.Address)) throw new InvalidDataException("仅支持本机 daemon");
        return new Uri($"http://{ep}/");
    }

    private static async Task<bool> Listening(Uri endpoint, CancellationToken ct)
    {
        using var socket = new TcpClient();
        try { await socket.ConnectAsync(endpoint.IdnHost, endpoint.Port, ct); return true; }
        catch (SocketException ex) when (ex.SocketErrorCode == SocketError.ConnectionRefused) { return false; }
    }

    internal static async Task<DaemonClient> Discover(string tools, CancellationToken cancel, bool allowStart = true)
    {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancel);
        deadline.CancelAfter(TimeSpan.FromSeconds(30));
        var ct = deadline.Token;
        string cli = Path.Combine(tools, "agent2ssh.exe");
        string version = (await Cli(cli, ct, "--version")).Split(' ')[1];
        var endpoint = LocalEndpoint();
        // Serialize the status -> start decision across local windows. The daemon
        // still arbitrates its own PID record with other clients (CLI, Tauri).
        using var gate = new Semaphore(1, 1, $@"Local\Agent2SSHNative-{endpoint.Port}");
        while (!gate.WaitOne(0)) await Task.Delay(150, ct);
        try
        {
            string? startError = null;
            bool clearedStale = false;
            bool attempted = false;
            for (int poll = 0; ; poll++)
            {
                var status = JsonSerializer.Deserialize<JsonElement>(await Cli(cli, ct, "daemon", "status", "--json"));
                string? verdict = status.GetProperty("verdict").GetString();
                if (verdict == "healthy")
                    return await ConnectDiscoveredLocal(endpoint, status, version, ct);

                string pidLock = status.GetProperty("pid_lock").GetString() ?? "";
                string healthState = status.GetProperty("health").GetProperty("state").GetString() ?? "";
                string observationState = status.TryGetProperty("observation", out var obs) &&
                    obs.ValueKind == JsonValueKind.Object &&
                    obs.TryGetProperty("state", out var obsState) ? obsState.GetString() ?? "" : "";
                bool listening = await Listening(endpoint, ct);
                if (DaemonDiscoveryPolicy.ShouldClearStaleDaemon(verdict, pidLock, observationState,
                    healthState, clearedStale, allowStart, listening) &&
                    TryBuildClearStaleArgs(status, out var clearArgs))
                {
                    clearedStale = true;
                    try
                    {
                        await Cli(cli, ct, clearArgs);
                        continue;
                    }
                    catch (IOException ex) { startError = ex.Message; }
                }
                if (DaemonDiscoveryPolicy.ShouldStartDaemon(verdict, pidLock, healthState,
                    attempted, allowStart, listening))
                {
                    attempted = true;
                    try { await Cli(cli, ct, "daemon", "start"); }
                    catch (IOException ex) { startError = ex.Message; }
                }
                else if (pidLock == "free" && (poll >= 6 || verdict is "damaged" or "stale"))
                {
                    throw new IOException(startError ?? $"daemon 状态 {verdict}，请检查端口、PID 和配置目录");
                }
                await Task.Delay(250, ct);
            }
        }
        finally { gate.Release(); }
    }

    internal static async Task<DaemonClient> ConnectDiscoveredLocal(Uri endpoint, JsonElement status, string version,
        CancellationToken ct)
    {
        if (!endpoint.IsLoopback) throw new InvalidDataException("仅支持本机 daemon");
        var client = new DaemonClient(endpoint, status, version);
        try
        {
            var health = await client.VerifyHealth(ct).ConfigureAwait(false);
            client.DiscoveryInstanceId = MonitorInstanceId(health);
            string token = (await File.ReadAllTextAsync(status.GetProperty("token_path").GetString()!, ct)
                .ConfigureAwait(false)).Trim();
            client.http.DefaultRequestHeaders.Authorization =
                client.managementHttp.DefaultRequestHeaders.Authorization =
                client.filesHttp.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
            return client;
        }
        catch { client.Dispose(); throw; }
    }

    private static bool TryBuildClearStaleArgs(JsonElement status, out string[] args)
    {
        args = [];
        if (!status.TryGetProperty("record", out var record) ||
            !record.TryGetProperty("pid", out var pidProp) ||
            !pidProp.TryGetInt32(out int pid) || pid <= 0)
            return false;
        if (!status.TryGetProperty("config_dir", out var cfgProp) ||
            cfgProp.ValueKind != JsonValueKind.String ||
            cfgProp.GetString() is not { Length: > 0 } configDir)
            return false;

        string instancePath = Path.Combine(configDir, "daemon.instance.json");
        if (File.Exists(instancePath))
        {
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(instancePath));
                var root = doc.RootElement;
                if (root.TryGetProperty("pid", out var instPid) && instPid.TryGetInt32(out int instPidVal) &&
                    instPidVal == pid &&
                    root.TryGetProperty("instance_id", out var idProp) && idProp.ValueKind == JsonValueKind.String &&
                    idProp.GetString() is { Length: > 0 } instanceId)
                {
                    args = ["daemon", "clear-stale", "--expect-pid", pid.ToString(), "--expect-instance", instanceId];
                    return true;
                }
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException) { }
            return false;
        }
        args = ["daemon", "clear-stale", "--expect-pid", pid.ToString()];
        return true;
    }

    private static string Normalize(string path)
    {
        if (path.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase)) path = @"\\" + path[8..];
        else if (path.StartsWith(@"\\?\", StringComparison.Ordinal)) path = path[4..];
        return Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
    }

    internal async Task Verify(CancellationToken ct) => _ = await VerifyHealth(ct).ConfigureAwait(false);

    internal async Task VerifyTerminalWorkspace(CancellationToken ct)
    {
        var health = await VerifyHealth(ct).ConfigureAwait(false);
        if (DiscoveryInstanceId != MonitorInstanceId(health)) throw new DaemonInstanceChangedException();
    }

    private static Guid? MonitorInstanceId(JsonElement health) =>
        health.TryGetProperty("instance_id", out var value) && value.ValueKind == JsonValueKind.String &&
        value.TryGetGuid(out var instance) && instance != Guid.Empty ? instance : null;

    private async Task<JsonElement> VerifyHealth(CancellationToken ct)
    {
        var health = await Get<JsonElement>("health", ct);
        // WA04 C5: process identity (PID + config_dir) mismatch is an instance change; a version
        // difference is checked against the SemVer range (MAC-FIX-07 parity) instead of exact match.
        if (!health.GetProperty("ok").GetBoolean() || health.GetProperty("pid").GetInt32() != Pid ||
            !StringComparer.OrdinalIgnoreCase.Equals(Normalize(config), Normalize(health.GetProperty("config_dir").GetString()!)))
            throw new DaemonInstanceChangedException();
        string? daemonVersion = health.TryGetProperty("version", out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString() : null;
        if (!DaemonVersionPolicy.IsCompatibleVersion(daemonVersion))
            throw new DaemonVersionMismatchException(daemonVersion ?? "(缺失)", version);
        DaemonVersion = daemonVersion;
        LocalTerminalProblem = health.TryGetProperty("local_terminal_problem", out var issue) &&
            issue.ValueKind == JsonValueKind.String ? issue.GetString() : null;
        capabilities = HealthStringSet(health, "capabilities");
        privilegeMethods = HealthStringSet(health, "privilege_methods");
        return health;
    }

    private static IReadOnlySet<string> HealthStringSet(JsonElement health, string name) =>
        health.TryGetProperty(name, out var supported) && supported.ValueKind == JsonValueKind.Array
            ? supported.EnumerateArray().Where(item => item.ValueKind == JsonValueKind.String)
                .Select(item => item.GetString()!).ToHashSet(StringComparer.Ordinal)
            : new HashSet<string>();

    internal async Task<T> Get<T>(string path, CancellationToken ct) =>
        await http.GetFromJsonAsync<T>(path, ct) ?? throw new InvalidDataException($"空响应 {path}");

    internal async Task<Inventory> Inventory(CancellationToken ct)
    {
        await Verify(ct);
        var hosts = await Hosts(ct);
        var gate = await Get<JsonElement>("gate", ct);
        var connections = await Get<Retained[]>("connections", ct);
        return new(hosts, gate.GetProperty("mode").GetString() == "paused", connections);
    }

    internal string? LocalTerminalProblem { get; private set; }
    internal string LocalUnavailable => LocalTerminalProblem is { Length: > 0 } problem ?
        $"随包 ConPTY 不可用。请修复安装后重启本机服务。{problem}" : LocalUnsupported;
    internal const string LocalUnsupported = "当前服务不支持本机终端，请升级并重启本机 daemon。";

    internal const string NamedTerminalCapability = "terminal.local.environments";
    internal const string NamedTerminalUnsupported = "当前服务仅支持默认 Shell，请升级并重启本机 daemon。";

    private async Task VerifyLocalTerminal(Guid? instance, bool named, CancellationToken ct)
    {
        if (!Endpoint.IsLoopback || instance == null || instance == Guid.Empty || instance != DiscoveryInstanceId)
            throw new DaemonInstanceChangedException();
        var health = await VerifyHealth(ct);
        if (instance != MonitorInstanceId(health)) throw new DaemonInstanceChangedException();
        if (!health.TryGetProperty("capabilities", out var caps) || caps.ValueKind != JsonValueKind.Array ||
            !caps.EnumerateArray().Any(v => v.ValueKind == JsonValueKind.String && v.GetString() == "terminal.local"))
            throw new InvalidDataException(LocalUnavailable);
        if (named && !caps.EnumerateArray().Any(v => v.ValueKind == JsonValueKind.String &&
                v.GetString() == NamedTerminalCapability))
            throw new InvalidDataException(NamedTerminalUnsupported);
    }

    internal async Task<LocalEnvironment[]> TerminalEnvironments(Guid? instance, CancellationToken ct)
    {
        await VerifyLocalTerminal(instance, true, ct).ConfigureAwait(false);
        // Never use ExecutionEnvironments: it supplements the list with WSL
        // distributions inferred by this client, not confirmed by the daemon.
        var rows = await LocalEnvironments(ct).ConfigureAwait(false);
        await VerifyLocalTerminal(instance, true, ct).ConfigureAwait(false);
        return LocalTerminalCatalog.Choices(rows);
    }

    internal async Task<string?> ConnectLocal(ClientWebSocket socket, Guid? instance, string id, CancellationToken ct)
    {
        string? environmentBase = null;
        if (id == "local") await VerifyLocalTerminal(instance, false, ct);
        else environmentBase = LocalTerminalCatalog.Require(await TerminalEnvironments(instance, ct), id).Base;
        socket.Options.SetRequestHeader("X-Agent2SSH-Workflow-Instance", instance!.Value.ToString("D"));
        await Attach(socket, "local-terminal", id, ct);
        return environmentBase;
    }

    internal async Task Connect(ClientWebSocket socket, string alias, CancellationToken ct,
        ExpectedExecRoute? expectedRoute = null, Guid? expectedInstance = null)
    {
        if (expectedRoute == null) await Verify(ct);
        else
        {
            if (expectedInstance == null) throw new InvalidDataException(TerminalBindingUnsupported);
            await BoundTerminalInstance(ct, expectedInstance);
            socket.Options.SetRequestHeader("x-agent2ssh-workflow-instance", expectedInstance.Value.ToString("D"));
            socket.Options.SetRequestHeader("x-agent2ssh-terminal-route", BoundTerminalRouteHeader(expectedRoute));
        }
        await Attach(socket, "terminal", alias, ct);
    }

    private async Task Attach(ClientWebSocket socket, string path, string alias, CancellationToken ct)
    {
        socket.Options.SetRequestHeader("X-Agent2SSH-Cancel-Line", "ctrl-c");
        socket.Options.CollectHttpResponseDetails = true;
        socket.Options.Proxy = null;
        socket.Options.SetRequestHeader("Authorization", http.DefaultRequestHeaders.Authorization!.ToString());
        var uri = new UriBuilder(Endpoint) { Scheme = "ws", Path = path, Query = "host=" + Uri.EscapeDataString(alias) };
        await socket.ConnectAsync(uri.Uri, ct);
    }
}
