using System.Text.Json;
using System.Text.RegularExpressions;

namespace Agent2SSHNative;

internal static class ThirdBatchPaletteTests
{
    internal static void Run()
    {
        CatalogParity();
        SearchAndRoutes();
        ConnectionDiagnostics();
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new InvalidDataException(message);
    }

    private static void CatalogParity()
    {
        const string catalogPath = "src-tauri/src/bin/agent2ssh_mcp/catalog.rs";
        var root = new DirectoryInfo(AppContext.BaseDirectory);
        while (root != null && !File.Exists(Path.Combine(root.FullName, catalogPath))) root = root.Parent;
        if (root == null) throw new DirectoryNotFoundException("Cannot find the Agent2SSH MCP catalog above the test output.");
        string rust = File.ReadAllText(Path.Combine(root.FullName, catalogPath));
        string mac = File.ReadAllText(Path.Combine(root.FullName, "apps/macos/Sources/Agent2SSHNative/PaletteModel.swift"));
        var expected = Regex.Matches(rust, """^\s*\("([a-z0-9_]+)", (?:Core|Ops|Admin|Rules|Diagnostics),""", RegexOptions.Multiline)
            .Select(match => match.Groups[1].Value).ToArray();
        int defaults = Regex.Matches(rust, """^\s*\("[a-z0-9_]+", Core,""", RegexOptions.Multiline).Count;
        Check(defaults == 36 && expected.Distinct(StringComparer.Ordinal).Count() == expected.Length,
            "Rust default MCP catalog has 36 distinct core tools");
        using var fixture = JsonDocument.Parse(File.ReadAllText(Path.Combine(root.FullName,
            "src-tauri/tests/fixtures/host-context-v1.json")));
        var added = fixture.RootElement.GetProperty("tools").EnumerateArray()
            .Select(tool => tool.GetProperty("mcp").GetString()!).ToArray();
        bool frozenBaseline = expected.Length == 98 && !expected.Intersect(added).Any();
        var full = frozenBaseline ? expected.Take(1).Concat(added).Concat(expected.Skip(1)).ToArray() : expected;
        Check(full.Length == 104, "complete MCP catalog has 104 tools");
        string[] macNames = Regex.Matches(mac, """\bhost\("([a-z0-9_]+)", """)
            .Select(match => match.Groups[1].Value).ToArray();
        string[] windowsNames = CommandPaletteModel.BuiltIn.Where(row => row.Group == CommandPaletteModel.ToolsGroup)
            .Select(row => row.Title).ToArray();
        SameCatalog("Mac", expected, macNames);
        SameCatalog("Windows", full, windowsNames);
        Check(CommandPaletteModel.ToolNames.Skip(Array.IndexOf(CommandPaletteModel.ToolNames, "ssh_list_hosts") + 1)
            .Take(6).SequenceEqual(added), "six G1 operations follow ssh_list_hosts in the Windows catalog");
    }

    private static void SameCatalog(string surface, string[] expected, string[] actual)
    {
        var missing = expected.Except(actual, StringComparer.Ordinal);
        var extra = actual.Except(expected, StringComparer.Ordinal);
        var duplicates = actual.GroupBy(name => name, StringComparer.Ordinal)
            .Where(group => group.Count() > 1).Select(group => group.Key);
        Check(expected.Length == actual.Length && !missing.Any() && !extra.Any() && !duplicates.Any(),
            $"{surface} MCP parity · missing [{string.Join(", ", missing)}] · extra [{string.Join(", ", extra)}] · duplicates [{string.Join(", ", duplicates)}]");
    }

    private static void SearchAndRoutes()
    {
        (string Tool, string Destination)[] added =
        [
            ("ssh_task_start", "open-execution-single"), ("ssh_task_start_multi", "open-execution-batch"),
            ("ssh_task_poll", "nav-jobs"), ("ssh_task_status", "nav-jobs"), ("ssh_task_stop", "nav-jobs"),
            ("ssh_task_list", "nav-jobs"), ("ssh_task_result", "nav-jobs"), ("ssh_sftp_read", "nav-files"),
            ("ssh_sftp_write", ""), ("ssh_sftp_file", "nav-file-batch"), ("ssh_sftp_chmod", ""), ("ssh_sftp_batch", "nav-file-batch"),
            ("ssh_transfer", "nav-transfers"), ("ssh_forward_control", "nav-tunnels"), ("ssh_session_usage", "nav-occupancy"),
            ("ssh_snippet_run", "nav-snippets"), ("ssh_playbook_save", "open-playbooks"), ("ssh_playbook_delete", "open-playbooks"),
            ("ssh_playbook_status", "nav-playbook-runs"), ("ssh_load_tools", "nav-agent"),
            ("ssh_host_info", "nav-host-context"), ("ssh_host_update", "nav-host-context"),
            ("ssh_memory_search", "nav-host-context"), ("ssh_memory_read", "nav-host-context"),
            ("ssh_memory_write", "nav-host-context"), ("ssh_memory_history", "nav-host-context")
        ];
        foreach (var (tool, destination) in added)
        {
            var hits = CommandPaletteModel.Filter(CommandPaletteModel.BuiltIn, $"> {tool.ToUpperInvariant()}");
            Check(hits.Count > 0 && hits[0].Title == tool, $"exact MCP search ranks {tool} first");
            Check(CommandPaletteModel.RouteForTool(tool).Id == destination, $"{tool} routes to {destination}");
        }
        var mixed = CommandPaletteModel.Filter(CommandPaletteModel.BuiltIn, "> TASK 批量");
        Check(mixed.Count == 1 && mixed[0].Title == "ssh_task_start_multi", "matching English and Chinese tokens");
        var multi = CommandPaletteModel.RouteForTool("ssh_task_start_multi");
        Check(multi.UnavailableReason(_ => false, 2, true)?.Contains("exec.multi_tasks") == true, "missing daemon capability");
        Check(multi.UnavailableReason(_ => true, 1, true)?.Contains("2 台") == true, "missing batch targets");
        Check(multi.UnavailableReason(_ => true, 2, true) == null, "task batch can be prefilled");
        var file = CommandPaletteModel.RouteForTool("ssh_sftp_batch");
        Check(file.UnavailableReason(_ => true, 2, false)?.Contains("文件窗格") == true, "no live file attachment");
        var write = CommandPaletteModel.RouteForTool("ssh_sftp_write");
        Check(write.UnavailableReason(_ => true, 2, true)?.Contains("MCP") == true, "direct SFTP write is copy-only");
    }

    private static void ConnectionDiagnostics()
    {
        static Retained Read(string details) =>
            JsonSerializer.Deserialize<Retained>("""{"host":"fixture","connected":false,"healthy":false""" + details + "}",
                DaemonClient.ReviewJson)!;

        var legacy = Read("");
        Check(legacy.AutoReuse == null && legacy.ChannelSummary == null && legacy.StateTitle == "未连接",
            "legacy connection status deserializes without auto_reuse");
        var opening = Read(""","auto_reuse":{"state":"connecting","active_channels":0,"reused_channels":0,"idle_remaining_secs":null}""");
        Check(opening.StateTitle == "自动复用 · 正在连接" && !opening.Connected, "automatic dial is not explicit retention");
        var active = Read(""","auto_reuse":{"state":"active","active_channels":2,"reused_channels":4294967296}""");
        Check(active.StateTitle == "自动复用 · 使用中" && !active.Connected &&
            active.ChannelSummary == "活动通道 2 · 已复用通道 4294967296", "live channels and 64-bit counts");
        var idle = active with { AutoReuse = new("idle", 0, 2, 118) };
        Check(idle.StateTitle == "自动复用 · 空闲" && idle.ChannelSummary == "活动通道 0 · 已复用通道 2 · 约 118 秒后回收",
            "idle time is only displayed on automatic idle status");
        var held = idle with { Connected = true, Healthy = true, State = "connected", ActiveChannels = 0, ReusedChannels = 4 };
        Check(held.AutomaticTransport == null && held.StateTitle == "显式保持 · 已连接" &&
            held.ChannelSummary == "活动通道 0 · 已复用通道 4", "explicit retention takes precedence");
        var recovering = held with { Reconnecting = true, Connected = false, Healthy = false };
        Check(recovering.AutomaticTransport == null && recovering.StateTitle == "显式保持 · 正在重连", "reconnect precedence");
        var failed = legacy with { State = "recovery_failed", LastError = "fixture failure" };
        Check(failed.StateTitle == "连接异常" && failed.ChannelSummary == null, "connection failure is distinct");
    }
}
