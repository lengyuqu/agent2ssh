using System;
using System.Collections.Generic;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private TextBlock? reviewSettingsMode, reviewSettingsStatus, reviewSettingsWarning;
    private Button? reviewSettingsRefresh;
    private readonly Dictionary<string, RadioButton> reviewSettingsOptions = new(StringComparer.Ordinal);

    private FrameworkElement CreateReviewSettingsPane()
    {
        var section = PreferenceSection("Agent 审批姿态",
            "控制经 daemon 接收的 Agent、MCP 与 CLI 命令何时弹出审批卡。");
        reviewSettingsMode = PreferenceText("");
        AutomationProperties.SetAutomationId(reviewSettingsMode, "SettingsApprovalMode");
        section.Children.Add(reviewSettingsMode);

        reviewSettingsWarning = PreferenceStatus("SettingsApprovalModeWarning");
        reviewSettingsWarning.Foreground = UiTheme.RiskMediumBrush;
        section.Children.Add(reviewSettingsWarning);

        reviewSettingsOptions.Clear();
        foreach (var option in ApprovalMode.Choices)
        {
            var content = new StackPanel { Spacing = 4 };
            content.Children.Add(new TextBlock { Text = option.Title, TextWrapping = TextWrapping.Wrap });
            content.Children.Add(PreferenceText(option.Detail));
            var radio = new RadioButton
            {
                Content = content,
                GroupName = "SettingsApprovalPosture",
                HorizontalAlignment = HorizontalAlignment.Stretch
            };
            AutomationProperties.SetAutomationId(radio, "SettingsApprovalMode_" + option.Id);
            AutomationProperties.SetName(radio, option.Title);
            AutomationProperties.SetHelpText(radio, option.Detail);
            radio.Click += async (_, _) => await ChangeApprovalModeAsync(option.Id);
            reviewSettingsOptions.Add(option.Id, radio);
            section.Children.Add(radio);
        }

        reviewSettingsRefresh = PreferenceButton("刷新状态", "SettingsApprovalModeRefresh");
        reviewSettingsRefresh.Click += async (_, _) =>
        {
            if (client is { } source) await LoadApprovalMode(source);
        };
        section.Children.Add(reviewSettingsRefresh);
        reviewSettingsStatus = PreferenceStatus("SettingsApprovalModeStatus");
        section.Children.Add(reviewSettingsStatus);

        var policies = PreferenceSection("审批策略",
            "编辑规则，或输入目标和命令预览命中的规则及审批结果。");
        var edit = PreferenceButton("编辑策略…", "SettingsApprovalPolicies");
        var preview = PreferenceButton("预览命令…", "SettingsApprovalPreview");
        edit.Click += (_, _) => OpenApprovalPolicies(preview: false);
        preview.Click += (_, _) => OpenApprovalPolicies(preview: true);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        actions.Children.Add(edit);
        actions.Children.Add(preview);
        policies.Children.Add(actions);
        PaintReviewSettings();
        return PreferencePage(section, policies);
    }

    private void PaintReviewSettings()
    {
        if (reviewSettingsMode == null || reviewSettingsStatus == null ||
            reviewSettingsRefresh == null || reviewSettingsWarning == null) return;

        bool connected = client != null;
        bool capable = client?.Supports("approval.mode") == true;
        bool known = approvalMode != null && reviewSettingsOptions.ContainsKey(approvalMode.Mode);
        reviewSettingsMode.Text = !connected ? "daemon 尚未连接"
            : !capable ? "当前 daemon 版本不提供审批姿态设置"
            : known ? $"当前姿态 · {approvalMode!.Title}"
            : approvalMode == null ? "尚未读取当前姿态" : $"当前姿态 · {approvalMode.Mode}（此版本无法识别）";
        reviewSettingsWarning.Text = capable && approvalMode?.IsFull == true
            ? "当前为全部放行。审批卡会被跳过，禁止规则、执行门禁、执行限额与审计仍然生效。"
            : "";
        foreach (var (id, radio) in reviewSettingsOptions)
        {
            radio.IsChecked = capable && approvalMode?.Mode == id;
            radio.IsEnabled = capable && known && !approvalModeBusy;
        }
        reviewSettingsRefresh.IsEnabled = capable && !approvalModeBusy && !approvalModeReading;
        reviewSettingsStatus.Text = approvalModeBusy ? "正在确认或切换审批姿态…"
            : approvalModeReading && approvalMode == null ? "正在读取当前姿态…" : approvalModeNotice ?? "";
    }
}
