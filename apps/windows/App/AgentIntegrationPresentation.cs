using System;
using System.Globalization;
using System.Linq;

namespace Agent2SSHNative;

internal sealed record AgentMcpRow(McpIntegration Client)
{
    public string DisplayName => Client.Name;
    public string StateLabel => Status(Client) + (!Client.Detected && Client.Configured ? " · 未检测到安装" : "");

    internal static string Status(McpIntegration client)
    {
        if (client.NeedsRebind) return "已配置，需重新绑定";
        if (client.Configured) return "已配置";
        return client.Detected ? "已检测，未配置" : "未检测到安装";
    }

    public override string ToString() =>
        $"{DisplayName} · {StateLabel}";
}

internal sealed record McpClientPresentation(AgentMcpRow[] Rows, int UndetectedCount, bool IsSearching)
{
    internal static McpClientPresentation Create(McpIntegration[] clients, string query, bool showUndetected)
    {
        string[] words = query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        bool isSearching = words.Length != 0;
        var compare = CultureInfo.CurrentCulture.CompareInfo;
        const CompareOptions options = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace | CompareOptions.IgnoreWidth;
        var ordered = clients
            .Where(client => words.All(word => compare.IndexOf($"{client.Name} {client.Id}", word, options) >= 0))
            .OrderBy(Rank)
            .ThenBy(client => client.Name, StringComparer.CurrentCultureIgnoreCase)
            .ThenBy(client => client.Id, StringComparer.Ordinal);
        var rows = ordered.Where(client => isSearching || showUndetected || Rank(client) < 3)
            .Select(client => new AgentMcpRow(client)).ToArray();
        int undetectedCount = clients.Count(client => Rank(client) == 3);
        return new(rows, undetectedCount, isSearching);
    }

    private static int Rank(McpIntegration client)
    {
        if (client.NeedsRebind) return 0;
        if (client.Configured) return 1;
        return client.Detected ? 2 : 3;
    }
}

internal sealed record AgentSkillRow(SkillIntegration Skill)
{
    public string DisplayName => Skill.Name;
    public string StateLabel => Status(Skill) + (!Skill.Detected && Skill.Installed ? " · 未检测到安装" : "");

    internal static string Status(SkillIntegration skill)
    {
        if (skill.Updatable) return "已安装，可更新";
        if (skill.Installed) return "已是最新";
        return skill.Detected ? "已检测，未安装" : "未检测到安装";
    }

    public override string ToString() =>
        $"{DisplayName} · {StateLabel}";
}

internal sealed record SkillHarnessPresentation(AgentSkillRow[] Rows, int UndetectedCount, bool IsSearching)
{
    internal static SkillHarnessPresentation Create(SkillIntegration[] skills, string query, bool showUndetected)
    {
        string[] words = query.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        bool isSearching = words.Length != 0;
        var compare = CultureInfo.CurrentCulture.CompareInfo;
        const CompareOptions options = CompareOptions.IgnoreCase | CompareOptions.IgnoreNonSpace | CompareOptions.IgnoreWidth;
        var ordered = skills
            .Where(skill => words.All(word => compare.IndexOf($"{skill.Name} {skill.HarnessId}", word, options) >= 0))
            .OrderBy(Rank)
            .ThenBy(skill => skill.Name, StringComparer.CurrentCultureIgnoreCase)
            .ThenBy(skill => skill.HarnessId, StringComparer.Ordinal);
        var rows = ordered.Where(skill => isSearching || showUndetected || Rank(skill) < 3)
            .Select(skill => new AgentSkillRow(skill)).ToArray();
        int undetectedCount = skills.Count(skill => Rank(skill) == 3);
        return new(rows, undetectedCount, isSearching);
    }

    private static int Rank(SkillIntegration skill)
    {
        if (skill.Updatable) return 0;
        if (skill.Installed) return 1;
        return skill.Detected ? 2 : 3;
    }
}
