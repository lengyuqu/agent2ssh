using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW05 / F15 Netcatty import. The preview comes from the daemon's own dry run — this file never
/// maps a backup itself — so what the dialog shows is exactly what a confirmed import will do.
/// The entry is hidden when the daemon does not declare `netcatty.import`.
/// </summary>
public sealed partial class MainWindow
{
    private bool netcattyBusy;

    private void ImportNetcatty(object sender, RoutedEventArgs e) => _ = NetcattyDialog();

    private async Task NetcattyDialog()
    {
        if (client is not { } source || netcattyBusy || closeDialog) return;
        if (!source.Supports("netcatty.import"))
        {
            HostManagementNotice.Text = "当前 daemon 未声明 Netcatty 导入能力";
            return;
        }
        var (pathView, pathInput) = PathField("NetcattyPath", "Netcatty 备份文件");
        var preview = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(preview, "NetcattyPreview");
        preview.RegisterPropertyChangedCallback(TextBlock.TextProperty, (sender, _) =>
            AutomationProperties.SetHelpText((TextBlock)sender!, ((TextBlock)sender!).Text));
        var service = Field("NetcattyService", "凭据服务名（可选）");
        var skip = new CheckBox { Content = "不导入密码与被备份引用的密钥", IsChecked = false };
        AutomationProperties.SetAutomationId(skip, "NetcattySkipCredentials");
        var locked = new TextBlock { Foreground = Hint(), TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetAutomationId(locked, "NetcattyLocked");
        netcattyBusy = true;
        try
        {
            var credentials = await OpenVaultStatus(source, CancellationToken.None);
            locked.Text = credentials is { Unlocked: false }
                ? "凭据库已锁定：含密码的备份会被拒绝（零写入）。可先解锁凭据库，或勾选不导入密码。"
                : credentials == null ? "" : "凭据库已解锁，可导入备份中的密码。";
            await EditDialog("导入 Netcatty 备份", "导入", Form(new TextBlock
            {
                Text = "先预览再导入。已存在的同名主机、密钥和片段会被跳过，不会覆盖。",
                TextWrapping = TextWrapping.Wrap, Foreground = Hint()
            }, pathView, service, skip, locked, preview), async () =>
            {
                string file = Required(pathInput);
                // The confirm step is the preview itself: it runs dry, reports, and only a second
                // explicit action writes anything.
                var report = await source.ImportNetcatty(new NetcattyRequest(file, DryRun: true,
                    Optional(service), skip.IsChecked == true ? true : null), CancellationToken.None);
                preview.Text = Describe(report);
                if (!report.DryRun) return;
                await RunNetcattyImport(source, file, Optional(service), skip.IsChecked == true, preview);
            }, CancellationToken.None);
        }
        catch (Exception error) { HostManagementNotice.Text = error.Message; }
        finally
        {
            netcattyBusy = false;
            if (!closed) UpdateManagementActions();
        }
    }

    /// <summary>
    /// Runs the real import after the preview. It is a separate request because the daemon's
    /// dry run is read-only by contract; nothing is written until this call.
    /// </summary>
    private async Task RunNetcattyImport(DaemonClient source, string path, string? service, bool skip,
        TextBlock preview)
    {
        var report = await source.ImportNetcatty(new NetcattyRequest(path, DryRun: false, service,
            skip ? true : null), CancellationToken.None);
        preview.Text = Describe(report);
        HostManagementNotice.Text = report.Headline;
        var snapshot = await source.Inventory(CancellationToken.None);
        if (closed || client != source) return;
        inventory = snapshot;
        UpdateService();
        RebuildList();
    }

    /// <summary>The report as the dialog shows it: what happened, what was skipped, and why.</summary>
    private static string Describe(NetcattyReport report)
    {
        string[] Array(string[]? items) => items ?? [];
        var lines = new System.Collections.Generic.List<string>
        {
            report.DryRun ? "预览（未写入任何文件）" : "导入结果",
            $"主机 · 计划 {report.HostsPlanned} · 导入 {Array(report.HostsImported).Length} · 已存在跳过 {Array(report.HostsSkippedExisting).Length}",
            $"密钥 · 写入 {Array(report.KeysWritten).Length} · 已存在跳过 {Array(report.KeysSkippedExisting).Length}",
            $"密码 · 已加密写入 {report.PasswordsSealed}",
            $"分组新增 {Array(report.GroupsCreated).Length} · 片段导入 {Array(report.SnippetsImported).Length}" +
                $"（跳过 {Array(report.SnippetsSkippedExisting).Length}）· 跳板关联 {report.JumpHostsLinked}"
        };
        if (Array(report.HostsImported).Length > 0)
            lines.Add("新增主机 · " + string.Join("、", Array(report.HostsImported)));
        if (Array(report.HostsSkippedExisting).Length > 0)
            lines.Add("已存在跳过 · " + string.Join("、", Array(report.HostsSkippedExisting)));
        if (report.HostsRenamed is { Length: > 0 } renamed)
            lines.Add("重名主机已加后缀 · " + string.Join("、", renamed.Select(pair =>
                pair.Length >= 2 ? $"{pair[0]} → {pair[1]}" : string.Join(" → ", pair))));
        if (report.Warnings is { Length: > 0 } warnings) lines.Add("警告 · " + string.Join("；", warnings));
        // Forwards are runtime state in this app, so the backup's rules are not imported; the
        // report names each one so the user can recreate it deliberately.
        if (report.ForwardsNotImported is { Length: > 0 } forwards)
            lines.Add($"未导入的端口转发 {forwards.Length} 条（本应用把转发放在运行时状态，需手动重建）");
        return string.Join("\n", lines);
    }
}
