using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace Agent2SSHNative;

internal sealed record LocalEnvironmentDefinition(string Id, string? Description, string? Base,
    string? Distro, string? Cwd, string? Prelude, Dictionary<string, string> Env);

internal sealed record LocalEnvironmentSnapshot(string Revision, LocalEnvironmentDefinition[] Definitions,
    string? Diagnostic);

internal sealed record LocalEnvironmentEdit(string Action, string? ExpectedRevision = null,
    string? OriginalId = null, LocalEnvironmentDefinition? Definition = null, string? Id = null);

internal sealed class LocalEnvironmentEditException(string code, string message) : IOException(message)
{
    internal string Code { get; } = code;
}

internal sealed record LocalEnvironmentEditorProfile(string ConfigDir, string DaemonInstance)
{
    internal string File => Path.Combine(ConfigDir, "environments.toml");
}

internal sealed partial class DaemonClient
{
    internal async Task<LocalEnvironmentEditorProfile> ReadLocalEnvironmentEditorProfile(CancellationToken ct)
    {
        if (!Endpoint.IsLoopback) throw new IOException("本机环境编辑需要本地 daemon。");
        var health = await VerifyHealth(ct).ConfigureAwait(false);
        if (!Supports("local-environments.list")) throw new IOException("当前 daemon 无法验证本机环境权限。");
        // The catalog requires an unscoped admin token. Only the CLI sees the edit payload.
        _ = await LocalEnvironments(ct).ConfigureAwait(false);
        string? directory = health.GetProperty("config_dir").GetString();
        if (string.IsNullOrEmpty(directory) || !Path.IsPathFullyQualified(directory) ||
            !health.TryGetProperty("instance_id", out var instance) || instance.GetString() is not { Length: > 0 } id)
            throw new IOException("无法识别本机 daemon 实例与配置目录。");
        // Keep the daemon's canonical Windows spelling, including the verbatim path prefix.
        return new(directory, id);
    }
}

internal static class LocalEnvironmentEditorApi
{
    internal static readonly JsonSerializerOptions EditorJson = new(DaemonClient.ReviewJson)
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    private sealed record Reply(bool Ok, LocalEnvironmentSnapshot? Snapshot, string? Code, string? Message);
    internal static string SerializeEdit(LocalEnvironmentEdit edit) => JsonSerializer.Serialize(edit, EditorJson);

    internal static async Task<LocalEnvironmentSnapshot> Edit(LocalEnvironmentEditorProfile profile,
        LocalEnvironmentEdit edit, CancellationToken ct)
    {
        string cli = Path.Combine(AppContext.BaseDirectory, "tools", "agent2ssh.exe");
        if (!File.Exists(cli)) throw new LocalEnvironmentEditException("missing_cli", "找不到包内 CLI。");
        string request = SerializeEdit(edit);
        if (Encoding.UTF8.GetByteCount(request) > 1024 * 1024)
            throw new LocalEnvironmentEditException("invalid", "环境定义超过包内 CLI 的请求大小限制。");

        var start = new ProcessStartInfo(cli)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false),
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        foreach (string arg in new[] { "local-environments", "edit", "--expected-config-dir", profile.ConfigDir, "--json" })
            start.ArgumentList.Add(arg);
        ct.ThrowIfCancellationRequested();
        using var process = Process.Start(start) ?? throw new IOException("无法启动包内 CLI。");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromSeconds(20));
        var output = process.StandardOutput.ReadToEndAsync(deadline.Token);
        var error = process.StandardError.ReadToEndAsync(deadline.Token);
        try
        {
            await process.StandardInput.WriteAsync(request.AsMemory(), deadline.Token).ConfigureAwait(false);
            process.StandardInput.Close();
            await process.WaitForExitAsync(deadline.Token).ConfigureAwait(false);
            await Task.WhenAll(output, error).ConfigureAwait(false);
        }
        catch
        {
            try { if (!process.HasExited) process.Kill(); } catch (InvalidOperationException) { }
            throw;
        }
        if (process.ExitCode != 0)
            throw new IOException($"本机环境 CLI 返回退出码 {process.ExitCode}。");
        var reply = JsonSerializer.Deserialize<Reply>(await output.ConfigureAwait(false), EditorJson);
        if (reply is { Ok: true, Snapshot: { } snapshot }) return snapshot;
        if (reply is { Ok: false, Code: { } code })
            throw new LocalEnvironmentEditException(code, reply.Message ?? "包内 CLI 拒绝了请求。");
        throw new IOException("包内 CLI 未返回本机环境结果。");
    }
}
