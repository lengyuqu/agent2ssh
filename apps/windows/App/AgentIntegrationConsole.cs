using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private sealed class AgentSection<T> where T : class?
    {
        private readonly T empty;
        internal string Capability { get; }
        internal T Value { get; set; }
        internal bool Loaded { get; set; }
        internal bool Loading { get; set; }
        internal bool Writing { get; set; }
        internal string? ReadError { get; set; }
        internal string? Notice { get; set; }
        internal string? RefreshReason { get; set; }
        internal bool Busy => Loading || Writing;
        internal bool CanWrite => Loaded && !Busy && RefreshReason == null && ReadError == null;

        internal AgentSection(string capability, T empty)
        {
            this.empty = empty;
            Capability = capability;
            Value = empty;
        }

        internal void Reset()
        {
            Value = empty;
            Loaded = Loading = Writing = false;
            ReadError = Notice = RefreshReason = null;
        }
    }

    private readonly AgentSection<McpIntegration[]> agentMcp = new("integrations.mcp", []);
    private readonly AgentSection<SkillIntegration[]> agentSkills = new("integrations.skills", []);
    private readonly AgentSection<CliPathStatus?> agentCli = new("cli.path", null);
    private readonly AgentSection<GuidedSetup?> guided = new("integrations.guided", null);
    private DaemonClient? agentSource;
    private string agentSection = "mcp";
    private bool paintingAgentIntegration;

    private void ResetAgentIntegration()
    {
        agentSource = null;
        agentMcp.Reset();
        agentSkills.Reset();
        agentCli.Reset();
        guided.Reset();
        if (closed || AgentStatus == null) return;
        ManagementPageViewHost.AgentReportOptIn.IsChecked = false;
        AgentMcpList.SelectedItem = null;
        AgentSkillList.SelectedItem = null;
        PaintAgentIntegration();
    }

    private bool IsCurrentAgentSource(DaemonClient source) =>
        !closed && client == source && agentSource == source;

    private void SelectAgentSection(string target)
    {
        if (target is not ("mcp" or "cli" or "skills")) return;
        bool changed = agentSection != target;
        if (changed) guided.Notice = null;
        agentSection = target;
        PaintAgentIntegration();
        if (changed && ManagementPageViewHost.AgentSectionScroll.IsLoaded)
            ManagementPageViewHost.AgentSectionScroll.ChangeView(null, 0, null, true);
    }

    internal void AgentSectionClick(string target)
    {
        SelectAgentSection(target);
        if (settingsOpen && settingsTool == AgentPane) settingsCategory = agentSection;
    }
    internal void AgentPaneLoaded(object sender, RoutedEventArgs e) => PaintAgentIntegration();
    internal void AgentMcpSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintAgentIntegration();
    internal void AgentSkillSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintAgentIntegration();
    internal void AgentMcpSearchChanged(object sender, TextChangedEventArgs e)
    {
        var view = ManagementPageViewHost;
        if (view.AgentMcpList != null) view.AgentMcpList.SelectedItem = null;
        PaintAgentIntegration();
    }
    internal void AgentMcpUndetectedClick(object sender, RoutedEventArgs e) => PaintAgentIntegration();
    internal void AgentSkillSearchChanged(object sender, TextChangedEventArgs e)
    {
        var view = ManagementPageViewHost;
        if (view.AgentSkillList != null) view.AgentSkillList.SelectedItem = null;
        PaintAgentIntegration();
    }
    internal void AgentSkillUndetectedClick(object sender, RoutedEventArgs e) => PaintAgentIntegration();

    private void PrepareAgentSource(DaemonClient source)
    {
        if (agentSource == source) return;
        ResetAgentIntegration();
        agentSource = source;
    }

    private async Task LoadAgentIntegration(DaemonClient source)
    {
        if (closed || client != source) return;
        PrepareAgentSource(source);
        await Task.WhenAll(RefreshAgentSection(source, "mcp"), RefreshAgentSection(source, "cli"),
            RefreshAgentSection(source, "skills"), RefreshAgentSection(source, "guided"));
        if (IsCurrentAgentSource(source)) PaintAgentIntegration();
    }

    internal async void AgentRefreshClick(string target)
    {
        if (closed || client is not { } source) return;
        PrepareAgentSource(source);
        await Task.WhenAll(RefreshAgentSection(source, target),
            target is "mcp" or "skills" ? RefreshAgentSection(source, "guided") : Task.CompletedTask);
    }

    private Task RefreshAgentSection(DaemonClient source, string target) => target switch
    {
        "guided" => ReadAgentSection<GuidedSetup?>(source, guided, async ct => await source.GuidedIntegration(ct)),
        "mcp" => ReadAgentSection(source, agentMcp, source.McpIntegrations),
        "cli" => ReadAgentSection<CliPathStatus?>(source, agentCli, async ct => await source.CliPath(ct)),
        "skills" => ReadAgentSection(source, agentSkills, source.Skills),
        _ => Task.CompletedTask,
    };

    private async Task ReadAgentSection<T>(DaemonClient source, AgentSection<T> section, Func<CancellationToken, Task<T>> read)
        where T : class?
    {
        if (!IsCurrentAgentSource(source) || !source.Supports(section.Capability) || section.Busy) return;
        section.Loading = true;
        section.ReadError = null;
        PaintAgentIntegration();
        try
        {
            var result = await read(CancellationToken.None);
            if (!IsCurrentAgentSource(source)) return;
            section.Value = result;
            section.Loaded = true;
            section.Notice = null;
            section.RefreshReason = null;
        }
        catch (Exception error)
        {
            if (IsCurrentAgentSource(source)) section.ReadError = $"读取失败 · {error.Message}";
        }
        finally
        {
            if (IsCurrentAgentSource(source))
            {
                section.Loading = false;
                PaintAgentIntegration();
            }
        }
    }

    private static string DescribeAgentSection<T>(DaemonClient? source, AgentSection<T> section, string state) where T : class?
    {
        if (source == null) return "尚未连接本地 daemon";
        if (!source.Supports(section.Capability)) return $"当前 daemon 不支持此功能（{section.Capability}）";
        if (section.Loading) return "正在读取…";
        if (section.Writing) return "正在应用更改…";
        return section.ReadError ?? section.RefreshReason ?? section.Notice ??
            (section.Loaded ? state : "等待获取状态，可点击刷新。");
    }

    private void PaintAgentIntegration()
    {
        if (closed || AgentStatus == null || paintingAgentIntegration) return;
        paintingAgentIntegration = true;
        try
        {
            var view = ManagementPageViewHost;
            bool mcp = agentSection == "mcp", skills = agentSection == "skills", cli = agentSection == "cli";
            view.AgentMcpTab.IsChecked = mcp;
            view.AgentSkillTab.IsChecked = skills;
            view.AgentCliTab.IsChecked = cli;
            view.AgentMcpCard.Visibility = mcp ? Visibility.Visible : Visibility.Collapsed;
            view.AgentMcpTools.Visibility = mcp ? Visibility.Visible : Visibility.Collapsed;
            view.AgentSkillCard.Visibility = skills ? Visibility.Visible : Visibility.Collapsed;
            view.AgentCliCard.Visibility = cli ? Visibility.Visible : Visibility.Collapsed;
            var source = client;
            PaintGuidedIntegration(source);
            view.AgentMcpRefresh.IsEnabled = source?.Supports(agentMcp.Capability) == true && !agentMcp.Busy;
            view.AgentSkillRefresh.IsEnabled = source?.Supports(agentSkills.Capability) == true && !agentSkills.Busy;
            view.AgentCliRefresh.IsEnabled = source?.Supports(agentCli.Capability) == true && !agentCli.Busy;
            int mcpCount = agentMcp.Value.Length;
            int mcpDetected = agentMcp.Value.Count(item => item.Detected);
            int skillCount = agentSkills.Value.Length;
            int skillDetected = agentSkills.Value.Count(item => item.Detected);
            ShowText(AgentStatus, agentSection switch
            {
                "cli" => DescribeAgentSection(source, agentCli, "命令行工具状态已读取"),
                "skills" => DescribeAgentSection(source, agentSkills,
                    skillCount == 0 ? "daemon 没有返回任何 Skill 目标。" : $"已检测到 {skillDetected} / 共 {skillCount} 个 Skill 目标"),
                _ => DescribeAgentSection(source, agentMcp,
                    mcpCount == 0 ? "daemon 没有返回任何 MCP 客户端。" : $"已检测到 {mcpDetected} / 共 {mcpCount} 个 MCP 客户端"),
            });
            PaintAgentMcp(source);
            PaintAgentSkills(source);
            PaintAgentCli(source);
        }
        finally
        {
            paintingAgentIntegration = false;
        }
    }

    private void PaintGuidedIntegration(DaemonClient? source)
    {
        var view = ManagementPageViewHost;
        bool visible = agentSection != "cli" && source?.Supports(guided.Capability) == true;
        view.AgentGuidedCard.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        view.AgentGuidedRefresh.IsEnabled = !guided.Busy;
        view.AgentPromptCopy.Content = agentSection == "mcp" ? "复制 MCP 提示词" : "复制 Skill 提示词";
        view.AgentBothCopy.IsEnabled = view.AgentPromptCopy.IsEnabled = CanWriteAgentSection(source, guided);
        var rows = guided.Value?.Reports ?? [];
        if (view.AgentReportRows.ItemsSource != rows) view.AgentReportRows.ItemsSource = rows;
        view.AgentReportRows.IsEnabled = CanWriteAgentSection(source, guided);
        var status = DescribeAgentSection(source, guided, "");
        if (guided.Value?.ReportError is string error) status += $"\n回报读取失败 · {error}";
        else if (rows.Length > 0) status += $"\n共 {rows.Length} 条 Agent 自报结果，未经本应用核验。";
        else if (status.Length == 0) status = "暂无回报。Agent 完成后可刷新查看。";
        ShowText(view.AgentGuidedStatus, status.TrimStart());
    }

    internal async void CopyAgentPrompt(bool both)
    {
        if (client is not { } source || !CanWriteAgentSection(source, guided) ||
            guided.Value is not { } setup || agentSection == "cli") return;
        string section = agentSection;
        bool report = ManagementPageViewHost.AgentReportOptIn.IsChecked == true;
        bool Current() => IsCurrentAgentSource(source) && ReferenceEquals(setup, guided.Value)
            && agentSection == section && (ManagementPageViewHost.AgentReportOptIn.IsChecked == true) == report;
        try
        {
            var sequence = await PublishClipboardText(setup.Prompts.Compose(both ? "both" : section, report), Current);
            if (!Current()) return;
            string name = both ? "MCP + Skill" : section == "mcp" ? "MCP" : "Skill";
            guided.Notice = sequence == null ? "剪贴板忙或内容已变化，请重新复制。"
                : $"已复制 {name} 提示词。" + (report ? "含本机回报步骤，完成后请刷新回报。" : "请粘贴给本机 Agent。");
        }
        catch (Exception error)
        {
            if (!Current()) return;
            guided.Notice = $"复制提示词失败 · {error.Message}";
        }
        PaintAgentIntegration();
    }

    internal async void ForgetAgentReport(IntegrationReport report)
    {
        if (client is not { } source) return;
        await ApplyAgentChange<GuidedSetup?>(source, guided, "忘记这条自报记录？", "忘记",
            $"{report.Summary}\n只删除本机记录，保留客户端配置和已安装的 Skill。", "已忘记记录。",
            async ct => await source.GuidedIntegration(ct),
            current => current?.Reports.Contains(report) == true, async (current, ct) =>
            {
                await source.ForgetIntegrationReport(report.Receipt, ct);
                return current! with { Reports = current.Reports.Where(row => row.Receipt != report.Receipt).ToArray() };
            });
    }

    private void PaintAgentMcp(DaemonClient? source)
    {
        var view = ManagementPageViewHost;
        bool expanded = view.AgentMcpUndetected.IsChecked == true;
        var presentation = McpClientPresentation.Create(agentMcp.Value, view.AgentMcpSearch.Text, expanded);
        var rows = presentation.Rows;
        if (AgentMcpList.ItemsSource is not AgentMcpRow[] current || !current.SequenceEqual(rows))
        {
            string? selectedId = SelectedAgentMcp?.Id;
            AgentMcpList.ItemsSource = rows;
            AgentMcpList.SelectedItem = rows.FirstOrDefault(row => row.Client.Id == selectedId);
        }

        view.AgentMcpUndetected.Visibility = !presentation.IsSearching && presentation.UndetectedCount > 0
            ? Visibility.Visible : Visibility.Collapsed;
        string foldText = $"{(expanded ? "收起" : "显示")}未检测到安装的客户端（{presentation.UndetectedCount}）";
        view.AgentMcpUndetectedLabel.Text = foldText;
        AutomationProperties.SetName(view.AgentMcpUndetected, foldText);
        var empty = view.AgentMcpEmpty;
        empty.Visibility = rows.Length == 0 && agentMcp.Value.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        ShowText(empty, presentation.IsSearching ? "没有匹配的 MCP 客户端。" : "当前没有检测到安装或已配置的 MCP 客户端。");

        var chosen = SelectedAgentMcp;
        bool canWrite = CanWriteAgentSection(source, agentMcp);
        bool canRebind = chosen is { Configured: true, NeedsRebind: false };
        AgentMcpInstall.Content = chosen is { NeedsRebind: true } ? "重新绑定…"
            : chosen is { Configured: true } ? "更新配置…" : "配置 MCP…";
        AgentMcpInstall.IsEnabled = canWrite && chosen != null;
        AgentMcpRemove.IsEnabled = canWrite && chosen is { Configured: true };
        view.AgentMcpRebind.Visibility = canRebind ? Visibility.Visible : Visibility.Collapsed;
        view.AgentMcpRebind.IsEnabled = canWrite && canRebind;
        AgentMcpCopyCommand.IsEnabled = chosen != null && source != null && IsCurrentAgentSource(source) && !agentMcp.Busy;
        ShowText(view.AgentMcpTarget, chosen is { } mcp ? $"{mcp.Name}（{mcp.Id}）" : "选择客户端以查看配置和操作");
        ShowText(AgentMcpDetail, chosen == null ? "" : $"配置文件 {chosen.ConfigPath}\n" +
            $"状态 {AgentMcpRow.Status(chosen)}\n备份 {chosen.BackupPath ?? "（原文件不存在，卸载只移除 agent2ssh 条目）"}");
        ShowText(AgentMcpRecommended, chosen == null ? "" :
            McpRegistrationModel.DescribeRecommended(chosen.RecommendedCommand) + "\n" +
            $"注册命令（随包 CLI，PowerShell）\n{AgentMcpCommand(chosen)}");
        AgentMcpDetail.Visibility = chosen != null ? Visibility.Visible : Visibility.Collapsed;
        AgentMcpRecommended.Visibility = AgentMcpDetail.Visibility;
    }

    private McpIntegration? SelectedAgentMcp => (AgentMcpList.SelectedItem as AgentMcpRow)?.Client;

    private SkillIntegration? SelectedAgentSkill => (AgentSkillList.SelectedItem as AgentSkillRow)?.Skill;

    private void PaintAgentSkills(DaemonClient? source)
    {
        var view = ManagementPageViewHost;
        bool expanded = view.AgentSkillUndetected.IsChecked == true;
        var presentation = SkillHarnessPresentation.Create(agentSkills.Value, view.AgentSkillSearch.Text, expanded);
        var rows = presentation.Rows;
        if (AgentSkillList.ItemsSource is not AgentSkillRow[] current || !current.SequenceEqual(rows))
        {
            string? selectedId = SelectedAgentSkill?.HarnessId;
            AgentSkillList.ItemsSource = rows;
            AgentSkillList.SelectedItem = rows.FirstOrDefault(row => row.Skill.HarnessId == selectedId);
        }

        view.AgentSkillUndetected.Visibility = !presentation.IsSearching && presentation.UndetectedCount > 0
            ? Visibility.Visible : Visibility.Collapsed;
        string foldText = $"{(expanded ? "收起" : "显示")}未检测到安装的 Agent（{presentation.UndetectedCount}）";
        view.AgentSkillUndetectedLabel.Text = foldText;
        AutomationProperties.SetName(view.AgentSkillUndetected, foldText);
        var empty = view.AgentSkillEmpty;
        empty.Visibility = rows.Length == 0 && agentSkills.Value.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        ShowText(empty, presentation.IsSearching ? "没有匹配的 Agent。" : "当前没有检测到安装或已安装 Skill 的 Agent。");

        var chosen = SelectedAgentSkill;
        bool canWrite = CanWriteAgentSection(source, agentSkills);
        AgentSkillInstall.Content = chosen is { Updatable: true } ? "更新 Skill…"
            : chosen is { Installed: true } ? "重新安装…" : "安装 Skill…";
        AgentSkillInstall.IsEnabled = canWrite && chosen is { Detected: true };
        AgentSkillRemove.IsEnabled = canWrite && chosen is { Installed: true };
        ShowText(view.AgentSkillTarget, chosen is { } skill
            ? $"{skill.Name}（{skill.HarnessId}）" : "选择 Agent 以查看 Skill 版本和操作");
        ShowText(AgentSkillDetail, chosen == null ? "" : $"状态 {AgentSkillRow.Status(chosen)}\n" +
            $"内置版本 {chosen.BundledVersion}\n已安装版本 {chosen.InstalledVersion ?? "未安装"}\n安装路径 {chosen.InstallPath ?? "（daemon 未提供）"}");
        AgentSkillDetail.Visibility = chosen != null ? Visibility.Visible : Visibility.Collapsed;
    }

    private void PaintAgentCli(DaemonClient? source)
    {
        var status = agentCli.Value;
        bool canWrite = CanWriteAgentSection(source, agentCli);
        AgentCliInstall.IsEnabled = canWrite && status is { Installed: false };
        AgentCliRemove.IsEnabled = canWrite && status is { Installed: true };
        ShowText(AgentCliState, status == null ? "" : status.State +
            (status.NeedsRestart ? " · 请重新打开终端以应用 PATH 更改" : ""));
        ShowText(AgentCliPath, status == null ? "" : $"目录 {status.PathEntry}\nPATH 位置 {status.ShellConfigPath}" +
            (status.BackupPath is { } backup ? $"\n备份 {backup}" : ""));
        AgentCliState.Visibility = status != null ? Visibility.Visible : Visibility.Collapsed;
        AgentCliPath.Visibility = AgentCliState.Visibility;
    }

    private bool CanWriteAgentSection<T>(DaemonClient? source, AgentSection<T> section) where T : class? =>
        source != null && IsCurrentAgentSource(source) && source.Supports(section.Capability) && section.CanWrite;

    internal async void InstallMcp(object sender, RoutedEventArgs e)
    {
        if (SelectedAgentMcp is { } chosen) await ConfigureAgentMcp(chosen, chosen.NeedsRebind);
    }

    internal async void RebindMcp(object sender, RoutedEventArgs e)
    {
        if (SelectedAgentMcp is { Configured: true } chosen) await ConfigureAgentMcp(chosen, true);
    }

    private Task ConfigureAgentMcp(McpIntegration chosen, bool rebind)
    {
        string label = rebind ? "重新绑定" : chosen.Configured ? "更新配置" : "配置";
        string detail = $"将写入 {chosen.ConfigPath}\n\n首次写入前会备份已有文件。写入后请重新加载客户端配置。" +
            (rebind ? "\n\n此操作会替换旧绑定。" : "") +
            (!chosen.Detected ? "\n\n当前未检测到此客户端。配置可供之后安装的客户端使用。" : "");
        return ApplyAgentMcp(chosen, $"{label} {chosen.Name} 的 MCP？", label, detail,
            rebind ? $"已重新绑定 {chosen.Name}" : $"已配置 {chosen.Name}",
            (source, ct) => source.ConfigureMcp(chosen.Id, rebind ? "rebind" : "configure", ct));
    }

    internal async void RemoveMcp(object sender, RoutedEventArgs e)
    {
        if (SelectedAgentMcp is not { Configured: true } chosen) return;
        string detail = chosen.BackupPath is { } backup
            ? $"配置文件：{chosen.ConfigPath}\n\n" +
              $"daemon 保存有首次写入前的原始备份：{backup}\n" +
              "卸载会恢复该备份的完整原始字节。安装后向同一文件新增的其他 MCP 服务或设置会被覆盖丢失（不是合并式移除）。\n" +
              "如需保留安装后新增的内容，请先备份该文件，或取消后手动移除 agent2ssh 条目。取消不会修改配置。"
            : $"配置文件：{chosen.ConfigPath}\n\n" +
              "安装前该文件不存在（没有原始备份），卸载只移除 agent2ssh 自己的条目；文件中的其他服务与键会保留，空文件才删除。";
        await ApplyAgentMcp(chosen, $"移除 {chosen.Name} 的 MCP 注册？", "移除", detail,
            $"已移除 {chosen.Name}", (source, ct) => source.UninstallMcp(chosen.Id, ct));
    }

    private Task ApplyAgentMcp(McpIntegration chosen, string title, string label, string detail, string notice,
        Func<DaemonClient, CancellationToken, Task<McpIntegration>> write)
    {
        if (client is not { } source) return Task.CompletedTask;
        return ApplyAgentChange(source, agentMcp, title, label, detail, notice, source.McpIntegrations,
            items => items.Any(item => item == chosen), async (items, ct) =>
            {
                var updated = await write(source, ct);
                return items.Select(item => item.Id == chosen.Id ? updated : item).ToArray();
            });
    }

    internal void CopyMcpCommandClick(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || !IsCurrentAgentSource(source) || agentMcp.Busy || SelectedAgentMcp is not { } chosen)
            return;
        try
        {
            var data = new Windows.ApplicationModel.DataTransfer.DataPackage();
            data.SetText(AgentMcpCommand(chosen));
            Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(data);
            agentMcp.Notice = $"已复制 {chosen.Id} 的注册命令。可在 PowerShell 中运行，命令不含密钥。";
        }
        catch (Exception error)
        {
            agentMcp.Notice = $"复制注册命令失败 · {error.Message}";
        }
        PaintAgentIntegration();
    }

    private static string AgentMcpCommand(McpIntegration chosen) =>
        McpRegistrationModel.RegistrationCommand(
            System.IO.Path.Combine(AppContext.BaseDirectory, "tools", "agent2ssh.exe"), chosen.Id);

    internal async void InstallSkill(object sender, RoutedEventArgs e)
    {
        if (SelectedAgentSkill is not { Detected: true } chosen) return;
        string label = chosen.Updatable ? "更新" : chosen.Installed ? "重新安装" : "安装";
        string path = chosen.InstallPath is { } installedPath ? $"\n安装目录 {installedPath}" : "";
        await ApplyAgentSkill(chosen, $"{label} {chosen.Name} 的 Skill？", label,
            $"将为 {chosen.Name} 写入 Agent2SSH 内置 Skill（版本 {chosen.BundledVersion}）。{path}",
            $"已安装 {chosen.Name} 的 skill", (source, ct) => source.InstallSkill(chosen.HarnessId, ct));
    }

    internal async void RemoveSkill(object sender, RoutedEventArgs e)
    {
        if (SelectedAgentSkill is not { Installed: true } chosen) return;
        await ApplyAgentSkill(chosen, $"卸载 {chosen.Name} 的 Skill？", "卸载",
            $"将卸载 {chosen.InstallPath ?? chosen.Name} 的 Agent2SSH Skill。目录内其他内容会保留。",
            $"已卸载 {chosen.Name} 的 skill", (source, ct) => source.UninstallSkill(chosen.HarnessId, ct));
    }

    private Task ApplyAgentSkill(SkillIntegration chosen, string title, string label, string detail, string notice,
        Func<DaemonClient, CancellationToken, Task<SkillIntegration>> write)
    {
        if (client is not { } source) return Task.CompletedTask;
        return ApplyAgentChange(source, agentSkills, title, label, detail, notice, source.Skills,
            items => items.Any(item => item == chosen), async (items, ct) =>
            {
                var updated = await write(source, ct);
                return items.Select(item => item.HarnessId == chosen.HarnessId ? updated : item).ToArray();
            });
    }

    internal async void InstallCli(object sender, RoutedEventArgs e)
    {
        if (agentCli.Value is not { Installed: false } chosen || client is not { } source) return;
        await ApplyAgentChange<CliPathStatus?>(source, agentCli, "把 agent2ssh 加入 PATH？", "加入",
            $"目录 {chosen.PathEntry}\nPATH 位置 {chosen.ShellConfigPath}\n先备份，再写入。请重新打开终端以应用更改。",
            "已加入 PATH，请重开终端", async ct => await source.CliPath(ct),
            status => status == chosen, async (_, ct) => await source.InstallCliPath(ct));
    }

    internal async void RemoveCli(object sender, RoutedEventArgs e)
    {
        if (agentCli.Value is not { Installed: true } chosen || client is not { } source) return;
        await ApplyAgentChange<CliPathStatus?>(source, agentCli, "从 PATH 移除 agent2ssh？", "移除",
            $"目录 {chosen.PathEntry}\nPATH 位置 {chosen.ShellConfigPath}\n只移除由 Agent2SSH 添加的条目。",
            "已从 PATH 移除", async ct => await source.CliPath(ct),
            status => status == chosen, async (_, ct) => await source.RemoveCliPath(ct));
    }

    private async Task ApplyAgentChange<T>(DaemonClient source, AgentSection<T> section,
        string title, string label, string detail, string notice, Func<CancellationToken, Task<T>> read,
        Func<T, bool> matchesTarget, Func<T, CancellationToken, Task<T>> write) where T : class?
    {
        if (!CanWriteAgentSection(source, section) || !matchesTarget(section.Value)) return;
        await ConfirmManagement(title, label, detail, async () =>
        {
            if (!IsCurrentAgentSource(source)) throw new DaemonInstanceChangedException();
            if (!CanWriteAgentSection(source, section) || !matchesTarget(section.Value))
                throw new InvalidOperationException("状态已变更，请关闭窗口并刷新后重新选择。");

            section.Writing = true;
            PaintAgentIntegration();
            bool writeStarted = false;
            var cancellation = DaemonClient.DialogCancellation.Value;
            try
            {
                var current = await read(cancellation);
                if (!IsCurrentAgentSource(source)) throw new DaemonInstanceChangedException();
                if (!matchesTarget(current))
                {
                    section.RefreshReason = "目标状态已变更，请刷新后核对。";
                    throw new InvalidOperationException(section.RefreshReason);
                }
                writeStarted = true;
                var updated = await write(current, cancellation);
                if (!IsCurrentAgentSource(source)) throw new DaemonInstanceChangedException();
                section.Value = updated;
                section.Notice = notice;
            }
            catch (Exception error) when (writeStarted && error is (ManagementResultUnknownException or OperationCanceledException))
            {
                if (IsCurrentAgentSource(source))
                    section.RefreshReason = "操作结果未确认，请刷新核对。";
                throw;
            }
            finally
            {
                if (IsCurrentAgentSource(source))
                {
                    section.Writing = false;
                    PaintAgentIntegration();
                }
            }
        }, CancellationToken.None);
    }
}
