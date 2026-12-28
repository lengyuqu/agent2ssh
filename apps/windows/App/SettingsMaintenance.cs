using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private FrameworkElement CreateMaintenanceSettingsPane()
    {
        var profileSection = new StackPanel();
        profileSection.Children.Add(UiTheme.SettingsSectionTitle("本机配置目录"));
        var open = PreferenceButton("打开目录", "SettingsMaintenanceOpenProfile");
        UiTheme.StyleButton(open, "SettingsSecondaryButtonStyle");
        var directory = new TextBlock
        {
            Text = LocalMaintenanceDirectory,
            FontFamily = new FontFamily("Cascadia Mono"),
            FontSize = 12,
            Foreground = UiTheme.Text2Brush,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true
        };
        var openStatus = PreferenceStatus("SettingsMaintenanceProfileStatus");
        open.Click += (_, _) =>
        {
            try
            {
                string path = LocalMaintenanceDirectory;
                if (!Directory.Exists(path))
                {
                    openStatus.Text = "本机配置目录尚不存在。";
                    return;
                }
                Process.Start(new ProcessStartInfo(path) { UseShellExecute = true })?.Dispose();
                openStatus.Text = "";
            }
            catch (Exception error) { openStatus.Text = "无法打开配置目录 · " + error.Message; }
        };
        var pathBody = new StackPanel { Spacing = 8, Padding = new Thickness(18, 12, 18, 16) };
        pathBody.Children.Add(UiTheme.SettingsMonoBox(directory));
        pathBody.Children.Add(openStatus);
        profileSection.Children.Add(UiTheme.SettingsGroup(
            UiTheme.SettingsRow(
                "本机配置",
                "以下维护检查由随包 CLI 执行，daemon 离线时也可使用。",
                open),
            pathBody));

        var repairSection = new StackPanel();
        repairSection.Children.Add(UiTheme.SettingsSectionTitle("修复与清理"));

        var list = PreferenceButton("检查配对快照", "SettingsMaintenanceListSnapshots");
        UiTheme.StyleButton(list, "SettingsSecondaryButtonStyle");
        var listStatus = PreferenceStatus("SettingsMaintenanceSnapshotStatus");
        listStatus.FontFamily = new FontFamily("Cascadia Mono");
        listStatus.FontSize = 11.5;
        listStatus.IsTextSelectionEnabled = true;
        var listBox = UiTheme.SettingsMonoBox(listStatus);
        listBox.Visibility = Visibility.Collapsed;
        listBox.Margin = new Thickness(18, 0, 18, 14);
        listStatus.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
            listBox.Visibility = string.IsNullOrEmpty(listStatus.Text) ? Visibility.Collapsed : Visibility.Visible);
        list.Click += async (_, _) => await RunMaintenanceCheck(listStatus, [list], async ct =>
        {
            var items = await DaemonClient.ReadLocalMaintenance("config-repair", ct, "--list", "--json");
            var lines = items.EnumerateArray().Reverse().Select(pair =>
            {
                var time = DateTimeOffset.FromUnixTimeSeconds(pair.GetProperty("created_at").GetInt64()).ToLocalTime();
                return $"快照 {pair.GetProperty("index").GetInt32()} · {time:g} · 凭据代次 {pair.GetProperty("secrets_generation").GetUInt64()}";
            }).ToArray();
            return lines.Length == 0 ? "没有记录到配对快照。" : string.Join(Environment.NewLine, lines);
        });
        var snapshotWrap = new StackPanel();
        snapshotWrap.Children.Add(UiTheme.SettingsRow(
            "配置修复",
            "检查主机与凭据的配对快照。",
            list));
        snapshotWrap.Children.Add(listBox);

        var clean = PreferenceButton("预览清理", "SettingsMaintenancePreviewCleanup");
        UiTheme.StyleButton(clean, "SettingsSecondaryButtonStyle");
        var cleanStatus = PreferenceStatus("SettingsMaintenanceCleanupStatus");
        cleanStatus.Margin = new Thickness(18, 0, 18, 14);
        clean.Click += async (_, _) => await RunMaintenanceCheck(cleanStatus, [clean], async ct =>
        {
            var result = await DaemonClient.ReadLocalMaintenance("approvals", ct, "clean", "--dry-run", "--json");
            if (!result.GetProperty("dry_run").GetBoolean()) throw new InvalidDataException("CLI 未返回预览结果。");
            return $"可移除 {result.GetProperty("dropped").GetUInt64()} 行 · 保留 {result.GetProperty("kept").GetUInt64()} 条审批记录";
        });
        var historyWrap = new StackPanel();
        historyWrap.Children.Add(UiTheme.SettingsRow(
            "审批历史",
            "估算清理时移除的历史行和保留的审批记录。",
            clean));
        historyWrap.Children.Add(cleanStatus);

        repairSection.Children.Add(UiTheme.SettingsGroup(snapshotWrap, historyWrap));

        var policySection = new StackPanel();
        policySection.Children.Add(UiTheme.SettingsSectionTitle("统一策略校验"));
        var validate = PreferenceButton("校验当前文件", "SettingsMaintenanceValidatePolicy");
        UiTheme.StyleButton(validate, "SettingsPrimaryButtonStyle");
        var select = PreferenceButton("选择文件…", "SettingsMaintenanceChoosePolicy");
        UiTheme.StyleButton(select, "SettingsSecondaryButtonStyle");
        var policyStatus = PreferenceStatus("SettingsMaintenancePolicyStatus");
        policyStatus.FontFamily = new FontFamily("Cascadia Mono");
        policyStatus.FontSize = 11.5;
        policyStatus.IsTextSelectionEnabled = true;
        var policyBox = UiTheme.SettingsMonoBox(policyStatus);
        policyBox.Visibility = Visibility.Collapsed;
        policyBox.Margin = new Thickness(18, 0, 18, 14);
        policyStatus.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
            policyBox.Visibility = string.IsNullOrEmpty(policyStatus.Text) ? Visibility.Collapsed : Visibility.Visible);
        Button[] policyButtons = [validate, select];
        validate.Click += async (_, _) => await RunMaintenanceCheck(policyStatus, policyButtons, ct => ValidateMaintenancePolicy(null, ct));
        select.Click += async (_, _) => await RunMaintenanceCheck(policyStatus, policyButtons, async ct =>
        {
            var picker = new Microsoft.Windows.Storage.Pickers.FileOpenPicker(PickerWindowId(preferSettings: true));
            picker.FileTypeFilter.Add(".toml");
            picker.FileTypeFilter.Add(".json");
            var file = await picker.PickSingleFileAsync();
            return file == null ? null : await ValidateMaintenancePolicy(file.Path, ct);
        });
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        actions.Children.Add(select);
        actions.Children.Add(validate);
        var policyWrap = new StackPanel();
        policyWrap.Children.Add(UiTheme.SettingsRow(
            "统一策略文件校验",
            "检查 TOML 或 JSON 格式并统计审批策略与风险规则。",
            actions));
        policyWrap.Children.Add(policyBox);
        policySection.Children.Add(UiTheme.SettingsGroup(policyWrap));

        return PreferencePage(profileSection, repairSection, policySection);
    }

    private static string LocalMaintenanceDirectory
    {
        get
        {
            var configured = Environment.GetEnvironmentVariable("AGENT2SSH_CONFIG_DIR");
            return string.IsNullOrWhiteSpace(configured)
                ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".agent2ssh")
                : configured;
        }
    }

    private static async Task<string?> ValidateMaintenancePolicy(string? path, CancellationToken ct)
    {
        string[] arguments = path == null ? ["validate", "--json"] : ["validate", "--json", "--path", path];
        var result = await DaemonClient.ReadLocalMaintenance("policy", ct, arguments);
        if (!result.GetProperty("valid").GetBoolean()) return "策略文件校验未通过。";
        var rules = result.GetProperty("risk_rules");
        string file = path == null ? "当前策略文件" : Path.GetFileName(path);
        return $"{file}有效。审批策略 {result.GetProperty("approval_policies").GetUInt64()} · " +
            $"阻止 {rules.GetProperty("blocked").GetUInt64()} · 高风险 {rules.GetProperty("high").GetUInt64()} · " +
            $"中风险 {rules.GetProperty("medium").GetUInt64()}";
    }

    private async Task RunMaintenanceCheck(TextBlock status, Button[] actions, Func<CancellationToken, Task<string?>> check)
    {
        string previous = status.Text;
        foreach (var action in actions) action.IsEnabled = false;
        status.Text = "正在检查…";
        // Pair listing, cleanup dry run, and policy validation make no configuration changes.
        // Let a slow picker finish before applying the subprocess timeout.
        try { status.Text = await check(CancellationToken.None) ?? previous; }
        catch (OperationCanceledException) { if (!closed) status.Text = "本机检查超时，请重试。"; }
        catch (Exception error) { if (!closed) status.Text = "检查失败 · " + error.Message; }
        finally
        {
            if (!closed) foreach (var action in actions) action.IsEnabled = true;
        }
    }
}

internal sealed partial class DaemonClient
{
    internal static async Task<JsonElement> ReadLocalMaintenance(string command, CancellationToken ct, params string[] arguments)
    {
        string cli = Path.Combine(AppContext.BaseDirectory, "tools", "agent2ssh.exe");
        if (!File.Exists(cli)) throw new FileNotFoundException("找不到包内 Agent2SSH CLI。");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromSeconds(15));
        return JsonSerializer.Deserialize<JsonElement>(await Cli(cli, deadline.Token, [command, .. arguments])
            .ConfigureAwait(false));
    }
}
