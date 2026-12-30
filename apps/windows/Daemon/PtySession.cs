using System;
using System.IO;
using System.Net;
using System.Net.WebSockets;
using System.Text.Json;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal enum TerminalKind { Ssh, LocalShell }

internal enum PtyState { Connecting, Connected, Streaming, Draining, Closing, Closed }

// One object per WebSocket. Never reuse the queue, parser or callbacks after close.
internal sealed class PtySession : IDisposable
{
    private readonly ClientWebSocket socket = new();
    private readonly CancellationTokenSource stop = new();
    private readonly Channel<byte[]> outgoing = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(128)
    {
        SingleReader = true,
        AllowSynchronousContinuations = false
    });
    private readonly object sync = new();
    private (ushort Cols, ushort Rows) size;
    private bool resizePending;
    private volatile bool requestedClose;
    private volatile PtyState state;
    private long received;
    internal readonly VtSession Vt;
    internal readonly string Alias;
    internal readonly TerminalKind Kind;
    internal readonly Guid? Instance;
    internal string? Shell { get; private set; }
    internal string? Login { get; private set; }
    internal bool HasQueuedInput => outgoing.Reader.TryPeek(out _);
    internal Guid? RecordingId { get; private set; }
    internal string? LocalEnvironmentBase { get; private set; }
    internal string? LocalEnvironmentId => Kind == TerminalKind.LocalShell ? Alias : null;
    internal string Target => Kind == TerminalKind.LocalShell
        ? LocalTerminalCatalog.LocalTargetLabel(Alias, Shell)
        : Alias is "local" or "本机" || Alias.StartsWith("local:", StringComparison.Ordinal) ? $"SSH · {Alias}" : Alias;

    internal Guid? Id { get; private set; }
    internal PtyState State => state;
    internal bool Writable => state is PtyState.Connected or PtyState.Streaming;
    internal long Received => Interlocked.Read(ref received);
    internal HttpStatusCode HttpStatus => socket.HttpStatusCode;
    internal event Action<string>? Error;
    // Synchronous observer for the isolated test probe, never retained by the UI.
    internal event Action<ReadOnlyMemory<byte>>? Output;

    internal PtySession(string alias, VtSession vt, ushort cols, ushort rows,
        TerminalKind kind = TerminalKind.Ssh, Guid? instance = null)
    {
        Kind = kind;
        Instance = instance;
        Alias = alias;
        Vt = vt;
        size = (cols, rows);
    }

    internal bool Send(byte[] bytes)
    {
        lock (sync)
            return Writable && (bytes.Length == 0 || outgoing.Writer.TryWrite(bytes));
    }

    /// <summary>User-authored input that actually entered the PTY send queue. Protocol replies,
    /// mouse reports and focus events must keep using Send so they never pollute shell history.</summary>
    internal bool SendUserInput(byte[] bytes)
    {
        lock (sync)
        {
            bool queued = Writable && (bytes.Length == 0 || outgoing.Writer.TryWrite(bytes));
            if (queued && bytes.Length > 0) Vt.AcceptedUserInput(bytes);
            return queued;
        }
    }

    // Insertion never submits a line. Multi-line text needs a paste envelope.
    internal bool Insert(string command)
    {
        var text = CommandShortcutPolicy.PrepareHistoryInsertion(command);
        if (text == null || !Writable || text.Contains('\x1b')) return false;
        var bytes = Vt.Paste(System.Text.Encoding.UTF8.GetBytes(text));
        if (bytes == null || bytes.Length == 0 || bytes[^1] is (byte)'\n' or (byte)'\r') return false;
        if ((text.Contains('\n') || text.Contains('\r')) &&
            (!bytes.AsSpan().StartsWith("\x1b[200~"u8) || !bytes.AsSpan().EndsWith("\x1b[201~"u8))) return false;
        return SendUserInput(bytes);
    }

    internal bool Resize(ushort cols, ushort rows)
    {
        lock (sync)
        {
            size = (cols, rows);
            if (!Writable || resizePending) return true;
            // Empty is a wakeup, never a binary message on the wire.
            return resizePending = outgoing.Writer.TryWrite([]);
        }
    }

    private async Task SendLoop()
    {
        await foreach (var bytes in outgoing.Reader.ReadAllAsync(stop.Token))
        {
            if (!Writable) break;
            if (bytes.Length == 0)
            {
                (ushort cols, ushort rows) current;
                lock (sync) { current = size; resizePending = false; }
                var dimensions = JsonSerializer.SerializeToUtf8Bytes(new { type = "resize", current.cols, current.rows });
                await socket.SendAsync(dimensions.AsMemory(), WebSocketMessageType.Text, true, stop.Token);
            }
            else
            {
                // Each key, IME commit, paste or protocol reply is one WS message.
                await socket.SendAsync(bytes.AsMemory(), WebSocketMessageType.Binary, true, stop.Token);
            }
        }
        if (socket.State is WebSocketState.Open or WebSocketState.CloseReceived)
            await socket.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "", stop.Token);
    }

    private void Control(ReadOnlyMemory<byte> payload)
    {
        using var doc = JsonDocument.Parse(payload);
        var msg = doc.RootElement;
        switch (msg.GetProperty("type").GetString())
        {
            case "connected":
                lock (sync)
                {
                    if (requestedClose) return;
                    if (state != PtyState.Connecting) throw new InvalidDataException("终端重复就绪");
                    var id = msg.GetProperty("terminal_id").GetGuid();
                    if (id == Guid.Empty) throw new InvalidDataException("终端 ID 无效");
                    var kind = msg.TryGetProperty("target_kind", out var target) ? target.GetString() : null;
                    if (Kind == TerminalKind.LocalShell)
                    {
                        if (kind != "local" || msg.GetProperty("host").GetString() != Alias ||
                            msg.GetProperty("shell").GetString() is not { } shell || string.IsNullOrWhiteSpace(shell) ||
                            shell.IndexOfAny(['/', '\\']) >= 0 || System.Linq.Enumerable.Any(shell, char.IsControl))
                            throw new InvalidDataException("本机终端目标不匹配");
                        Shell = shell;
                    }
                    else if (kind == "local") throw new InvalidDataException("SSH 终端目标不匹配");
                    if (msg.TryGetProperty("username", out var login) && login.ValueKind == JsonValueKind.String)
                        Login = login.GetString();
                    if (msg.TryGetProperty("recording_id", out var recording) && recording.ValueKind == JsonValueKind.String &&
                        recording.TryGetGuid(out var rid) && rid != Guid.Empty) RecordingId = rid;
                    Id = id;
                    state = PtyState.Connected;
                    Resize(size.Cols, size.Rows);
                }
                break;
            case "error":
                var message = msg.GetProperty("error").GetString() ?? "终端请求失败";
                if (Kind == TerminalKind.LocalShell && state == PtyState.Connecting)
                    throw new InvalidDataException($"{Alias} 初始化失败 · {message}");
                Error?.Invoke(message);
                break;
            case "shutdown":
                lock (sync) if (!requestedClose) state = PtyState.Draining;
                break;
        }
    }

    private async Task ReceiveLoop()
    {
        byte[] buffer = new byte[32768];
        using var text = new MemoryStream();
        while (true)
        {
            var read = await socket.ReceiveAsync(buffer.AsMemory(), stop.Token);
            if (read.MessageType == WebSocketMessageType.Close) return;
            if (read.MessageType == WebSocketMessageType.Text)
            {
                text.Write(buffer, 0, read.Count);
                if (read.EndOfMessage)
                {
                    Control(text.GetBuffer().AsMemory(0, (int)text.Length));
                    text.SetLength(0);
                }
                continue;
            }
            if (read.Count == 0) continue;
            // Consume before reading again. Backpressure is the socket itself,
            // not a dispatcher queue of borrowed buffers or a lossy frame queue.
            lock (sync)
            {
                if (Kind == TerminalKind.LocalShell && state == PtyState.Connecting)
                    throw new InvalidDataException("本机终端尚未就绪");
                if (state == PtyState.Connected) state = PtyState.Streaming;
                byte[] reply = Vt.Feed(buffer.AsSpan(0, read.Count));
                if (Writable && reply.Length > 0 && !Send(reply))
                    throw new IOException("协议回复队列已满，已中止终端");
            }
            Interlocked.Add(ref received, read.Count);
            Output?.Invoke(buffer.AsMemory(0, read.Count));
        }
    }

    internal async Task Run(DaemonClient daemon, Func<CancellationToken, Task>? checkRoute = null,
        ExpectedExecRoute? expectedRoute = null, Guid? expectedInstance = null,
        RegisteredTerminalTarget? registered = null)
    {
        try
        {
            using (var handshake = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
            {
                handshake.CancelAfter(TimeSpan.FromSeconds(30));
                if (checkRoute != null) await checkRoute(handshake.Token);
                if (Kind == TerminalKind.LocalShell)
                {
                    if (registered != null || expectedRoute != null || expectedInstance != null || (Alias != "local" && !LocalTerminalCatalog.IsNamedId(Alias)))
                        throw new InvalidDataException("本机终端不接受 SSH 或登记服务目标");
                    LocalEnvironmentBase = await daemon.ConnectLocal(socket, Instance, Alias, handshake.Token);
                }
                else if (registered == null)
                    await daemon.Connect(socket, Alias, handshake.Token, expectedRoute, expectedInstance);
                else
                    await daemon.ConnectRegisteredTerminal(socket, registered, handshake.Token);
            }
            var send = SendLoop();
            var receive = ReceiveLoop();
            var finished = await Task.WhenAny(send, receive);
            if (finished == receive)
            {
                lock (sync)
                {
                    if (receive.IsCompletedSuccessfully) state = PtyState.Closing;
                    outgoing.Writer.TryComplete();
                }
                stop.CancelAfter(TimeSpan.FromSeconds(2));
            }
            if (!finished.IsCompletedSuccessfully) stop.Cancel();
            await Task.WhenAll(send, receive);
        }
        catch (OperationCanceledException) when (requestedClose) { }
        // The daemon drops its split sink on a client Close without echoing
        // a Close frame. Unsolicited EOF must still be reported as a failure.
        catch (WebSocketException ex) when (requestedClose &&
            ex.WebSocketErrorCode == WebSocketError.ConnectionClosedPrematurely)
        { }
        finally
        {
            lock (sync)
            {
                state = PtyState.Closed;
                outgoing.Writer.TryComplete();
                socket.Dispose();
                stop.Dispose();
            }
            try { Vt.NotifyConnectionEnded(); } catch { /* Terminal may already be disposed. */ }
        }
    }

    public void Dispose()
    {
        lock (sync)
        {
            if (state is PtyState.Closing or PtyState.Closed) return;
            requestedClose = true;
            bool connecting = state == PtyState.Connecting;
            state = PtyState.Closing;
            outgoing.Writer.TryComplete();
            if (connecting) stop.Cancel();
            else stop.CancelAfter(TimeSpan.FromSeconds(2));
        }
    }
}
