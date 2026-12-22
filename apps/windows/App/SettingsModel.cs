using System;
using System.Collections.Generic;
using System.Linq;

namespace Agent2SSHNative;

/// <summary>
/// PW22 / F55 offline algorithm knowledge. The daemon's `validate_algo_prefs` only checks shape
/// and compression; any other unknown name is persisted and then makes every new connection
/// fail closed. This mirrors the transport's advertised names so the settings pane can warn
/// before saving instead of letting a typo silently take SSH down.
/// </summary>
internal static class SshAlgoModel
{
    internal static readonly string[] KnownKex =
    [
        "curve25519-sha256", "curve25519-sha256@libssh.org", "ecdh-sha2-nistp256", "ecdh-sha2-nistp384",
        "ecdh-sha2-nistp521", "diffie-hellman-group16-sha512", "diffie-hellman-group18-sha512",
        "diffie-hellman-group14-sha256"
    ];

    internal static readonly string[] KnownHostkey =
    [
        "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521",
        "rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"
    ];

    internal static readonly string[] KnownCipher =
    [
        "chacha20-poly1305@openssh.com", "aes256-gcm@openssh.com", "aes128-gcm@openssh.com",
        "aes256-ctr", "aes192-ctr", "aes128-ctr"
    ];

    internal static readonly string[] KnownMac =
    [
        "hmac-sha2-256-etm@openssh.com", "hmac-sha2-512-etm@openssh.com",
        "hmac-sha2-256", "hmac-sha2-512"
    ];

    internal static readonly string[] KnownCompression = ["none"];

    internal static string[] Unknown(SshAlgoPrefs prefs)
    {
        var unknown = new List<string>();
        Check("KEX", prefs.Kex, KnownKex, unknown);
        Check("HostKey", prefs.Hostkey, KnownHostkey, unknown);
        Check("Cipher 客户端→服务端", prefs.CipherCs, KnownCipher, unknown);
        Check("Cipher 服务端→客户端", prefs.CipherSc, KnownCipher, unknown);
        Check("MAC 客户端→服务端", prefs.MacCs, KnownMac, unknown);
        Check("MAC 服务端→客户端", prefs.MacSc, KnownMac, unknown);
        Check("压缩 客户端→服务端", prefs.CompCs, KnownCompression, unknown);
        Check("压缩 服务端→客户端", prefs.CompSc, KnownCompression, unknown);
        return unknown.ToArray();
    }

    private static void Check(string label, string list, string[] known, List<string> unknown)
    {
        foreach (string name in list.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            if (!known.Contains(name, StringComparer.Ordinal)) unknown.Add($"{label}：{name}");
    }

    internal static string Warning(SshAlgoPrefs prefs)
    {
        var unknown = Unknown(prefs);
        return unknown.Length == 0 ? "" :
            "检测到未知算法（以下算法不在本构建声明支持的列表中）：保存后新建 SSH 连接可能在握手前失败（已有会话不受影响），可随时「恢复默认」：\n" +
            string.Join("\n", unknown.Select(item => "· " + item));
    }
}

/// <summary>O3: wording of the confirmation dialog while a management write is in flight.
/// Stopping the local wait never claims the daemon cancelled or failed the write; it says
/// the request may have taken effect and that the result is unknown.</summary>
internal static class ManagementDialogModel
{
    internal static string Waiting(string title, string target) =>
        $"正在提交给 daemon 并等待确认：{title}\n目标：{target}\n可点「停止等待」退出等待；若请求已发送，停止后结果可能已生效，需回读核对。";

    internal static string WaitingElapsed(string title, string target, long seconds) =>
        $"仍在等待 daemon 确认：{title}\n目标：{target}\n已等待 {seconds} 秒。可点「停止等待」退出；" +
        "若请求已发送，停止后结果可能已生效，不会自动重试，关闭后会回读/刷新实际状态供核对。";

    internal static string Stopping() =>
        "正在停止等待…不会自动重试；若请求已发送，结果可能已生效，稍后将显示结果状态。";

    internal static string StoppedWaiting(string title, string target) =>
        $"已停止等待：{title}\n目标：{target}\n请求可能已发送并生效，结果未知；不会自动重试，关闭后将回读/刷新实际状态供核对。";

    internal static string InstanceChanged(string title, string target) =>
        $"daemon 实例或连接已变更，等待已中止：{title}\n目标：{target}\n请求可能已发送并生效，结果未知；未向新实例重放，请重新连接后核对。";

    internal static string UnknownResult(string message, string title, string target) =>
        $"{message}\n仍在等待的操作：{title}\n目标：{target}\n未自动重试；请关闭后刷新/回读核对实际状态。";
}
