using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record SettingsPage(string Id, string Title, string EnglishTitle, string Icon, string IconTint, params string[] Keywords);

internal sealed record SettingsGroup(string Id, string Title, SettingsPage[] Pages);

internal sealed record SettingsSearchResult(SettingsPage Page, string? Target, string Title)
{
    public string Id => Target ?? "Page_" + Page.Id;
    public string Icon => Page.Icon;
    public string IconTint => Page.IconTint;
    public string AccessibleName => Target == null ? Title : $"{Title} · {Page.Title}";
}

public static class SettingsNavigation
{
    // Same four groups and order as SettingsGroup in Agent2SSHNative.swift.
    internal static IReadOnlyList<SettingsGroup> Groups { get; } = (SettingsGroup[])
    [
        new("generalAppearance", "常规与外观",
        [
            new("lifecycle", "窗口与后台", "Windows & Background", "\uE737", "#3B82F6", "窗口", "后台", "关闭", "最小化", "任务栏", "退出", "window", "minimize", "taskbar", "close", "exit"),
            new("appearance", "外观", "Appearance", "\uE790", "#8B5CF6", "布局", "工作区", "layout", "workspace", "终端字体", "终端字号", "字号", "字体", "字体大小", "终端配色", "配色", "界面主题", "浅色", "深色", "跟随系统", "高对比度", "theme", "terminal font", "font size", "typeface", "terminal palette", "terminal colors", "colours"),
            new("terminal", "终端", "Terminal", "\uE756", "#475569", "shell", "terminal rules"),
            new("notifications", "通知", "Notifications", "\uEA8F", "#EF4444", "系统通知", "桌面通知", "Windows 通知", "system notifications", "desktop notifications", "alerts")
        ]),
        new("connectionSecurity", "连接与安全",
        [
            new("connection", "连接", "Connect", "\uE8A7", "#0EA5E9", "SSH 连接", "connection"),
            new("security", "安全", "Security", "\uEA18", "#10B981", "凭据", "主密码", "密码", "credentials", "master password"),
            new("review", "审阅", "Review", "\uE9D5", "#F59E0B", "复核", "审计", "audit"),
            new("keys", "SSH 密钥", "SSH Keys", "\uE8D7", "#D97706", "密钥", "私钥", "公钥", "private key", "public key"),
            new("groups", "主机分组", "Host Groups", "\uE8B7", "#2563EB", "分组", "服务器分组", "host group"),
            new("proxies", "代理", "Proxy", "\uE968", "#06B6D4", "SSH 代理", "代理配置", "跳板", "代理服务器", "SOCKS", "HTTP proxy", "SSH proxy", "jump host"),
            new("trust", "SSH 信任", "SSH Trust", "\uE73E", "#22C55E", "信任", "主机密钥", "主机指纹", "known_hosts", "known hosts", "host key", "fingerprint")
        ]),
        new("automationSync", "自动化与同步",
        [
            new("snippets", "命令片段", "Command Snippets", "\uE8A5", "#6366F1", "片段", "snippet"),
            new("integrations", "Agent 集成", "Agent Integration", "\uEA86", "#14B8A6", "代理集成", "集成", "自动化", "agent integrations"),
            new("configSync", "同步与配置", "Sync and Configuration", "\uE895", "#0284C7", "配置与同步", "同步", "sync", "config sync"),
            new("recordings", "录制", "Recording", "\uE7C8", "#E11D48", "录屏", "会话回放", "recordings", "replay", "asciicast"),
            new("netcatty", "导入", "Import", "\uE896", "#7C3AED", "迁移", "migration")
        ]),
        new("diagnosticsAbout", "诊断与关于",
        [
            new("diagnostics", "诊断", "Diagnostics", "\uE946", "#64748B", "日志", "排障", "故障", "logs", "troubleshoot"),
            new("maintenance", "维护", "Maintenance", "\uE90F", "#52525B", "清理", "校验", "配对快照", "配置修复", "配置目录", "cleanup", "repair"),
            new("about", "关于与帮助", "About & Help", "\uE897", "#38BDF8", "关于", "帮助", "版本", "about", "help", "version")
        ])
    ];

    private static readonly Dictionary<string, SettingsPage> Pages =
        Groups.SelectMany(group => group.Pages).ToDictionary(page => page.Id, StringComparer.Ordinal);

    private static readonly SearchEntry[] SearchEntries =
    [
        Target("integrations", "mcp", "MCP 客户端", "MCP Client", "MCP 配置", "MCP 集成", "MCP 注册", "绑定客户端", "MCP setup", "model context protocol", "client registration", "rebind", "提示词", "自行接入", "回报", "harness", "prompt"),
        Target("integrations", "cli", "命令行工具", "Command Line Tools", "命令行", "CLI", "PATH", "command line", "command-line", "命令路径"),
        Target("integrations", "skills", "Skills", "Skills", "Skill", "技能", "安装技能", "agent skills", "提示词", "自行接入", "回报", "harness", "prompt"),
        Target("configSync", "webdav", "WebDAV", "WebDAV", "DAV", "WebDAV 同步", "WebDAV 备份", "WebDAV backup", "云备份", "cloud backup"),
        Target("connection", "algo", "SSH 算法偏好", "SSH Algorithm Preferences", "算法", "SSH 算法", "密钥交换", "高级连接", "KEX", "cipher", "ciphers", "SSH algorithms", "SSH algorithm", "key exchange"),
        Target("notifications", "webhook", "Webhook", "Webhook", "Webhook 通知", "回调", "通知回调", "notification callback", "Webhook URL"),
        Target("terminal", "highlight", "终端高亮", "Terminal Highlighting", "高亮", "高亮规则", "terminal highlight", "highlighting rules"),
        Target("security", "redact", "脱敏规则", "Redaction Rules", "脱敏", "屏蔽敏感信息", "日志脱敏", "redaction", "redact", "masking"),
        Target("netcatty", "netcatty", "Netcatty 导入", "Netcatty Import", "导入 Netcatty", "Netcatty 迁移", "Netcatty 备份", "Netcatty backup"),
        Target("review", "review", "审批策略", "Approval Policy", "审批", "权限策略", "批准", "approval rules", "approvals", "approval"),
        Target("diagnostics", "services", "远程服务", "Remote Services", "登记服务", "远程 daemon", "已登记服务", "注册服务", "remote service", "registered services", "daemon registry"),
        Target("configSync", "config", "配置管理", "Configuration Management", "配置", "快照", "配置快照", "团队配置", "配置备份", "导入配置", "导出配置", "configuration", "backup", "snapshot", "team config", "configuration backup"),
        .. Groups.SelectMany(group => group.Pages).Select(page =>
            new SearchEntry(new SettingsSearchResult(page, null, page.Title), page.EnglishTitle, page.Keywords))
    ];

    private static readonly CompareInfo SearchComparer = CultureInfo.InvariantCulture.CompareInfo;
    private const CompareOptions SearchOptions = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace | CompareOptions.IgnoreWidth;

    public static string Title(string page) => Pages.TryGetValue(page, out var definition) ? definition.Title : page;

    public static string Icon(string page) => Pages.TryGetValue(page, out var definition) ? definition.Icon : "\uE713";

    public static string IconTint(string page) => Pages.TryGetValue(page, out var definition) ? definition.IconTint : "#14B8A6";

    internal static IReadOnlyList<SettingsSearchResult> Search(string query)
    {
        var words = query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (words.Length == 0) return [];

        string phrase = string.Join(' ', words);
        var matches = SearchEntries
            .Select(entry => (entry.Result, Rank: entry.Rank(phrase, words)))
            .Where(match => match.Rank >= 0)
            .ToArray();
        var bestTargetByPage = matches
            .Where(match => match.Result.Target != null)
            .GroupBy(match => match.Result.Page.Id)
            .ToDictionary(group => group.Key, group => group.Min(match => match.Rank), StringComparer.Ordinal);

        return matches
            .Where(match => match.Result.Target != null ||
                !bestTargetByPage.TryGetValue(match.Result.Page.Id, out int targetRank) || match.Rank < targetRank)
            .OrderBy(match => match.Rank)
            .Select(match => match.Result)
            .ToArray();
    }

    private static SearchEntry Target(string page, string target, string title, string englishTitle, params string[] keywords) =>
        new(new SettingsSearchResult(Pages[page], target, title), englishTitle, keywords);

    private sealed class SearchEntry(SettingsSearchResult result, string englishTitle, string[] keywords)
    {
        public SettingsSearchResult Result { get; } = result;
        private readonly string titles = $"{result.Title} {englishTitle} {result.Target ?? result.Page.Id}";
        private readonly string index = $"{result.Title} {englishTitle} {result.Target ?? result.Page.Id} {string.Join(' ', keywords)}";

        public int Rank(string phrase, string[] words)
        {
            if (Matches(phrase, Result.Title) || Matches(phrase, englishTitle))
                return 0;
            if (Matches(phrase, Result.Target ?? Result.Page.Id) || keywords.Any(keyword => Matches(phrase, keyword))) return 1;
            if (ContainsAll(titles, words)) return 2;
            return ContainsAll(index, words) ? 3 : -1;
        }

        private static bool Matches(string query, string value) =>
            SearchComparer.Compare(query, value, SearchOptions | CompareOptions.IgnoreSymbols) == 0;

        private static bool ContainsAll(string value, string[] words) =>
            words.All(word => SearchComparer.IndexOf(value, word, SearchOptions) >= 0);
    }
}
