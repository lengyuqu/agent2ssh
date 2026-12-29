using Agent2SSHNative;

int assertions = 0;
void Require(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException(message);
    assertions++;
}

void Top(string query, string page, string? target)
{
    var results = SettingsNavigation.Search(query);
    Require(results.Count > 0, $"Expected a result for {query}");
    var first = results[0];
    Require(first.Page.Id == page && first.Target == target,
        $"{query}: expected {page}/{target}, got {first.Page.Id}/{first.Target}");
    Require(results.Select(result => result.Id).Distinct().Count() == results.Count,
        $"Duplicate result IDs for {query}");
}

var expectedGroups = new[]
{
    ("常规与外观", "lifecycle appearance terminal notifications", "窗口与后台 外观 终端 通知"),
    ("连接与安全", "connection security review keys groups proxies trust", "连接 安全 审阅 SSH_密钥 主机分组 代理 SSH_信任"),
    ("自动化与同步", "snippets integrations configSync recordings netcatty", "命令片段 Agent_集成 同步与配置 录制 导入"),
    ("诊断与关于", "diagnostics maintenance about", "诊断 维护 关于与帮助")
};

Require(SettingsNavigation.Groups.Count == expectedGroups.Length, "Expected the four macOS groups");
for (int index = 0; index < expectedGroups.Length; index++)
{
    var expected = expectedGroups[index];
    var group = SettingsNavigation.Groups[index];
    Require(group.Title == expected.Item1, $"Unexpected group title {group.Title}");
    Require(group.Pages.Select(page => page.Id).SequenceEqual(expected.Item2.Split(' ')),
        $"Incorrect page ordering in {group.Title}");
    Require(group.Pages.Select(page => SettingsNavigation.Title(page.Id).Replace(' ', '_'))
        .SequenceEqual(expected.Item3.Split(' ')), $"Incorrect page titles in {group.Title}");
    Require(group.Pages.All(page => page.Icon.Length == 1), $"Missing page icon in {group.Title}");
}

Require(SettingsNavigation.Search(" \t\r\n　").Count == 0, "Whitespace must not show search results");
Require(SettingsNavigation.Search("没有对应的设置项 xyzzy").Count == 0, "A nonexistent term must have no results");
Require(SettingsNavigation.Title("future") == "future", "Unexpected navigation title fallback");

Top("MCP", "integrations", "mcp");
Top("最小化", "lifecycle", null);
Top("布局", "appearance", null);
Top("主题", "appearance", null);
Top("界面主题", "appearance", null);
Top("深色", "appearance", null);
Top("高对比度", "appearance", null);
Top("配置修复", "maintenance", null);
Top("　ＭＣＰ　客户端　", "integrations", "mcp");
Top("modèl cóntéxt prótocòl", "integrations", "mcp");
Top("CLI", "integrations", "cli");
Top("命令行工具", "integrations", "cli");
Top("PATH", "integrations", "cli");
Top("Skills", "integrations", "skills");
Top("安装技能", "integrations", "skills");
Top("WEBdav", "configSync", "webdav");
Top("webdav 备份", "configSync", "webdav");
Top("SSH 算法", "connection", "algo");
Top("SSH算法", "connection", "algo");
Top("MCP客户端", "integrations", "mcp");
Top("WebDAV备份", "configSync", "webdav");
Top("kex", "connection", "algo");
Top("算法   SSH", "connection", "algo");
Top("Webhook", "notifications", "webhook");
Top("通知回调", "notifications", "webhook");
Top(" terminal   highlight ", "terminal", "highlight");
Top("终端高亮", "terminal", "highlight");
Top("脱敏", "security", "redact");
Top("redaction", "security", "redact");
Top("Netcatty", "netcatty", "netcatty");
Top("导入 Netcatty", "netcatty", "netcatty");
Top("审批策略", "review", "review");
Top("approval policy", "review", "review");
Top("远程服务", "diagnostics", "services");
Top("remote services", "diagnostics", "services");
Top("配置 快照", "configSync", "config");
Top("配置快照", "configSync", "config");
Top("team config", "configSync", "config");
Top("终端 字号", "appearance", null);
Top("Terminal Font", "appearance", null);
Top("terminal colors", "appearance", null);
Top("系统通知", "notifications", null);
Top("代理", "proxies", null);
Top("ssh proxy", "proxies", null);
Top("SSH Keys", "keys", null);
Top("host groups", "groups", null);
Top("known_hosts", "trust", null);
Top("Review", "review", null);
Top("同步与配置", "configSync", null);
Top("about", "about", null);

Require(SettingsNavigation.Search("webdav").Count == 1, "A specific control must suppress its generic parent");
Require(SettingsNavigation.Search("agent").Any(result => result.Target == null && result.Page.Id == "integrations"),
    "A higher ranked parent match must remain available alongside weaker control matches");

Console.WriteLine($"Settings navigation: {assertions} assertions passed.");
