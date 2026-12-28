using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW12 / PW13. The Agent integration section: MCP client registration, the embedded skill for
/// each harness, and the CLI PATH toggle.
///
/// Three separate capabilities gate the three blocks independently — `integrations.mcp`,
/// `integrations.skills`, `cli.path` — so a daemon that has one shows that one and hides the rest
/// rather than presenting controls that cannot work.
/// </summary>
public sealed partial class MainWindow
{
    private McpIntegration[] mcpIntegrations = [];
    private SkillIntegration[] skillIntegrations = [];
    private CliPathStatus? cliPath;
    private bool agentBusy;
    private string? agentNotice;

    private void ResetAgentIntegration()
    {
        mcpIntegrations = [];
        skillIntegrations = [];
        cliPath = null;
        agentBusy = false;
        agentNotice = null;
        if (closed || AgentStatus == null) return;
        AgentMcpList.ItemsSource = null;
        AgentSkillList.ItemsSource = null;
        PaintAgentIntegration();
    }

    internal void AgentPaneLoaded(object sender, RoutedEventArgs e) => PaintAgentIntegration();

    private async Task LoadAgentIntegration(DaemonClient source)
    {
        try
        {
            if (source.Supports("integrations.mcp"))
                mcpIntegrations = await source.McpIntegrations(CancellationToken.None);
            if (source.Supports("integrations.skills"))
                skillIntegrations = await source.Skills(CancellationToken.None);
            if (source.Supports("cli.path"))
                cliPath = await source.CliPath(CancellationToken.None);
            if (closed || client != source) return;
            agentNotice = null;
        }
        catch (Exception error)
        {
            if (!closed && client == source) agentNotice = $"读取 Agent 集成失败 · {error.Message}";
        }
        if (!closed) PaintAgentIntegration();
    }

    private void PaintAgentIntegration()
    {
        if (AgentStatus == null) return;
        bool mcp = client?.Supports("integrations.mcp") == true;
        bool skills = client?.Supports("integrations.skills") == true;
        bool cli = client?.Supports("cli.path") == true;

        AgentMcpBlock.Visibility = mcp ? Visibility.Visible : Visibility.Collapsed;
        AgentSkillBlock.Visibility = skills ? Visibility.Visible : Visibility.Collapsed;
        AgentCliBlock.Visibility = cli ? Visibility.Visible : Visibility.Collapsed;

        var selectedMcpId = (AgentMcpList.SelectedItem as McpIntegration)?.Id;
        var orderedMcp = mcpIntegrations.OrderBy(item => item.Name, StringComparer.Ordinal).ToArray();
        if (AgentMcpList.ItemsSource is not McpIntegration[] currentMcp || !currentMcp.SequenceEqual(orderedMcp))
        {
            AgentMcpList.ItemsSource = orderedMcp;
            if (selectedMcpId != null)
                AgentMcpList.SelectedItem = orderedMcp.FirstOrDefault(item => item.Id == selectedMcpId);
        }
        if (AgentSkillList.ItemsSource is not SkillIntegration[] currentSkill || !currentSkill.SequenceEqual(skillIntegrations))
            AgentSkillList.ItemsSource = skillIntegrations.OrderBy(item => item.Name, StringComparer.Ordinal).ToArray();

        AgentMcpInstall.IsEnabled = mcp && !agentBusy && AgentMcpList.SelectedItem is McpIntegration;
        AgentMcpRemove.IsEnabled = mcp && !agentBusy && AgentMcpList.SelectedItem is McpIntegration { Configured: true };
        AgentMcpCopyCommand.IsEnabled = mcp && !agentBusy && AgentMcpList.SelectedItem is McpIntegration;
        AgentSkillInstall.IsEnabled = skills && !agentBusy && AgentSkillList.SelectedItem is SkillIntegration { Detected: true };
        AgentSkillRemove.IsEnabled = skills && !agentBusy && AgentSkillList.SelectedItem is SkillIntegration { Installed: true };
        AgentCliInstall.IsEnabled = cli && !agentBusy && cliPath?.Installed != true;
        AgentCliRemove.IsEnabled = cli && !agentBusy && cliPath?.Installed == true;

        AgentCliState.Text = cliPath == null
            ? (cli ? "读取 CLI 状态…" : "当前 daemon 没有 CLI 路径接口")
            : $"{cliPath.State}{(cliPath.NeedsRestart ? " · 需重开终端" : "")}";
        AgentCliPath.Text = cliPath == null ? "" : $"{cliPath.ShellConfigPath}  ←  {cliPath.PathEntry}";

        var missing = new[] { ("MCP 客户端", mcp), ("Agent Skill", skills), ("CLI 路径", cli) }
            .Where(item => !item.Item2).Select(item => item.Item1).ToArray();
        AgentStatus.Text = agentNotice ?? (missing.Length == 3
            ? "当前 daemon 没有 Agent 集成接口"
            : missing.Length > 0
                ? $"不可用：{string.Join("、", missing)}（daemon 未声明对应能力）"
                : $"{mcpIntegrations.Length} 个 MCP 客户端 · {skillIntegrations.Length} 个 harness · CLI {cliPath?.State ?? "未知"}");
        AgentMcpDetail.Text = AgentMcpList.SelectedItem is McpIntegration mcpItem
            ? $"配置文件 {mcpItem.ConfigPath}" + Environment.NewLine + $"状态 {mcpItem.State}" + Environment.NewLine + $"备份 {(mcpItem.BackupPath ?? "（原文件不存在，无原始备份；卸载只移除 agent2ssh 条目）")}"
            : "";
        if (AgentMcpList.SelectedItem is McpIntegration selectedMcp)
        {
            string cliPath = System.IO.Path.Combine(AppContext.BaseDirectory, "tools", "agent2ssh.exe");
            string command = McpRegistrationModel.RegistrationCommand(cliPath, selectedMcp.Id);
            AgentMcpRecommended.Text = McpRegistrationModel.DescribeRecommended(selectedMcp.RecommendedCommand) + Environment.NewLine +
                $"注册命令（随包 CLI，PowerShell 引用；仅复制，不自动执行，不含密钥）：{command}";
        }
        else
        {
            AgentMcpRecommended.Text = "";
        }
        ShowText(AgentMcpRecommended, AgentMcpRecommended.Text);
        AutomationProperties.SetHelpText(AgentMcpDetail, AgentMcpDetail.Text);
        AgentSkillDetail.Text = AgentSkillList.SelectedItem is SkillIntegration skill
            ? $"版本 {skill.Version}\n安装路径 {skill.InstallPath ?? "（尚未安装）"}"
            : "";
        AutomationProperties.SetHelpText(AgentStatus, AgentStatus.Text);
        AutomationProperties.SetHelpText(AgentCliState, AgentCliState.Text);
    }

    internal void AgentMcpSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintAgentIntegration();

    internal void AgentSkillSelectionChanged(object sender, SelectionChangedEventArgs e) => PaintAgentIntegration();

    internal async void InstallMcp(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || agentBusy || AgentMcpList.SelectedItem is not McpIntegration chosen) return;
        // Configure writes into the client's own config file, so the target path is shown first.
        if (!await ConfirmAgent($"配置 {chosen.Name} 的 MCP？", "配置",
                $"将写入 {chosen.ConfigPath}\n\n原文件会先备份。写入后需要重启该客户端才会生效。")) return;
        await RunAgentAction(source, async () =>
        {
            await source.ConfigureMcp(chosen.Id, chosen.NeedsRebind ? "rebind" : "configure", CancellationToken.None);
            mcpIntegrations = await source.McpIntegrations(CancellationToken.None);
            agentNotice = $"已配置 {chosen.Name}";
        });
    }

    internal async void RemoveMcp(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || agentBusy || AgentMcpList.SelectedItem is not McpIntegration chosen) return;
        string detail = chosen.BackupPath is { } backup
            ? $"配置文件：{chosen.ConfigPath}\n\n" +
              $"daemon 保存有首次写入前的原始备份：{backup}\n" +
              "卸载会恢复该备份的完整原始字节。安装后向同一文件新增的其他 MCP 服务或设置会被覆盖丢失（不是合并式移除）。\n" +
              "如需保留安装后新增的内容，请先备份该文件，或取消后手动移除 agent2ssh 条目。取消不会修改配置。"
            : $"配置文件：{chosen.ConfigPath}\n\n" +
              "安装前该文件不存在（没有原始备份），卸载只移除 agent2ssh 自己的条目；文件中的其他服务与键会保留，空文件才删除。";
        if (!await ConfirmAgent($"移除 {chosen.Name} 的 MCP 注册？", "移除", detail)) return;
        await RunAgentAction(source, async () =>
        {
            await source.UninstallMcp(chosen.Id, CancellationToken.None);
            mcpIntegrations = await source.McpIntegrations(CancellationToken.None);
            agentNotice = $"已移除 {chosen.Name}";
        });
    }

    internal void CopyMcpCommandClick(object sender, RoutedEventArgs e)
    {
        if (agentBusy || AgentMcpList.SelectedItem is not McpIntegration chosen) return;
        string cliPath = System.IO.Path.Combine(AppContext.BaseDirectory, "tools", "agent2ssh.exe");
        string command = McpRegistrationModel.RegistrationCommand(cliPath, chosen.Id);
        try
        {
            var data = new Windows.ApplicationModel.DataTransfer.DataPackage();
            data.SetText(command);
            Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(data);
            agentNotice = $"已复制 {chosen.Id} 的注册命令（未执行；请在终端手动运行，不含密钥）。";
        }
        catch (Exception error)
        {
            agentNotice = $"复制注册命令失败 · {error.Message}";
        }
        PaintAgentIntegration();
    }

    internal async void InstallSkill(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || agentBusy || AgentSkillList.SelectedItem is not SkillIntegration chosen) return;
        await RunAgentAction(source, async () =>
        {
            await source.InstallSkill(chosen.HarnessId, CancellationToken.None);
            skillIntegrations = await source.Skills(CancellationToken.None);
            agentNotice = $"已安装 {chosen.Name} 的 skill";
        });
    }

    internal async void RemoveSkill(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || agentBusy || AgentSkillList.SelectedItem is not SkillIntegration chosen) return;
        if (!await ConfirmAgent($"卸载 {chosen.Name} 的 skill？", "卸载",
                $"将删除 {chosen.InstallPath}\n只删除 agent2ssh 自己的文件，目录内其他内容保留。")) return;
        await RunAgentAction(source, async () =>
        {
            await source.UninstallSkill(chosen.HarnessId, CancellationToken.None);
            skillIntegrations = await source.Skills(CancellationToken.None);
            agentNotice = $"已卸载 {chosen.Name} 的 skill";
        });
    }

    internal async void InstallCli(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || agentBusy) return;
        if (!await ConfirmAgent("把 agent2ssh 加入 PATH？", "加入",
                $"将写入 {cliPath?.ShellConfigPath}" + Environment.NewLine + "修改前会备份，重复执行不会重复写入。加入后需要重开终端。")) return;
        await RunAgentAction(source, async () =>
        {
            cliPath = await source.InstallCliPath(CancellationToken.None);
            agentNotice = "已加入 PATH，请重开终端";
        });
    }

    internal async void RemoveCli(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || agentBusy) return;
        if (!await ConfirmAgent("从 PATH 移除 agent2ssh？", "移除",
                "只移除自己添加的条目，用户 PATH 中的其他内容不受影响。")) return;
        await RunAgentAction(source, async () =>
        {
            cliPath = await source.RemoveCliPath(CancellationToken.None);
            agentNotice = "已从 PATH 移除";
        });
    }

    private async Task RunAgentAction(DaemonClient source, Func<Task> action)
    {
        agentBusy = true;
        PaintAgentIntegration();
        try
        {
            await action();
        }
        catch (Exception error)
        {
            if (!closed) agentNotice = $"操作失败 · {error.Message}";
        }
        finally
        {
            agentBusy = false;
            if (!closed) PaintAgentIntegration();
        }
    }

    private Task<bool> ConfirmAgent(string title, string confirm, string detail) =>
        ConfirmManagement(title, confirm, detail, () => Task.CompletedTask, CancellationToken.None);

}
