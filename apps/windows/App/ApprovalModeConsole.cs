using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>The review sidebar and settings read and update the same daemon approval posture.</summary>
public sealed partial class MainWindow
{
    private ApprovalMode? approvalMode;
    private bool approvalModeBusy, approvalModeReading, paintingApprovalMode;
    private string? approvalModeNotice;
    private int approvalModeRevision;

    private void ResetApprovalMode()
    {
        approvalModeRevision++;
        approvalMode = null;
        approvalModeBusy = approvalModeReading = false;
        approvalModeNotice = null;
        if (!closed && ApprovalModeRow != null) PaintApprovalMode();
    }

    private async Task LoadApprovalMode(DaemonClient source)
    {
        if (closed || client != source || approvalModeBusy || approvalModeReading) return;
        if (!source.Supports("approval.mode"))
        {
            approvalMode = null;
            PaintApprovalMode();
            return;
        }

        int revision = approvalModeRevision;
        approvalModeReading = true;
        PaintApprovalMode();
        try
        {
            var mode = await source.ReadApprovalMode(review?.Token ?? CancellationToken.None);
            if (closed || client != source) return;
            if (revision != approvalModeRevision) return;
            approvalMode = mode;
            approvalModeNotice = null;
        }
        catch (Exception)
        {
            if (closed || client != source) return;
            if (revision == approvalModeRevision)
                approvalModeNotice = "无法刷新审批姿态，请稍后重试。";
        }
        finally
        {
            if (!closed && client == source)
            {
                approvalModeReading = false;
                PaintApprovalMode();
            }
        }
    }

    private void PaintApprovalMode()
    {
        if (ApprovalModeRow == null) return;
        bool capable = client?.Supports("approval.mode") == true;
        var shortcut = ReviewSidebarViewHost.ApprovalModeJump;
        shortcut.Content = capable ? $"{approvalMode?.Title ?? "正在读取"} · 策略 ↓" : "审批策略 ↓";
        ApprovalModeRow.Visibility = capable ? Visibility.Visible : Visibility.Collapsed;
        if (!capable) ApprovalModeWarning.Visibility = Visibility.Collapsed;
        if (capable)
        {
            paintingApprovalMode = true;
            try
            {
                ApprovalModePicker.ItemsSource ??= ApprovalMode.Choices.Select(item => item.Title).ToArray();
                int index = Array.FindIndex(ApprovalMode.Choices, item => item.Id == approvalMode?.Mode);
                if (ApprovalModePicker.SelectedIndex != index) ApprovalModePicker.SelectedIndex = index;
                ApprovalModeDetail.Text = approvalMode?.Detail ?? "等待 daemon 报告当前审批姿态。";
                ApprovalModePicker.IsEnabled = index >= 0 && !approvalModeBusy;
                ApprovalModeWarning.Visibility = approvalMode?.IsFull == true ? Visibility.Visible : Visibility.Collapsed;
                AutomationProperties.SetName(ApprovalModeWarningText,
                    ApprovalModeWarning.Visibility == Visibility.Visible ? ApprovalModeWarningText.Text : "");
                AutomationProperties.SetHelpText(ApprovalModeDetail, ApprovalModeDetail.Text);
            }
            finally { paintingApprovalMode = false; }
        }
        PaintReviewSettings();
    }

    internal async void ApprovalModeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (paintingApprovalMode || ApprovalModePicker.SelectedIndex < 0) return;
        await ChangeApprovalModeAsync(ApprovalMode.Choices[ApprovalModePicker.SelectedIndex].Id);
    }

    private async Task ChangeApprovalModeAsync(string chosen)
    {
        if (approvalModeBusy || closed || exiting || closeDialog ||
            approvalMode is not { } original ||
            client is not { } source || !source.Supports("approval.mode") || original.Mode == chosen)
        {
            PaintApprovalMode();
            return;
        }

        approvalModeRevision++;
        approvalModeBusy = true;
        approvalModeNotice = null;
        PaintApprovalMode();
        var ct = review?.Token ?? CancellationToken.None;
        try
        {
            if (chosen == "full")
            {
                bool confirmed = await ConfirmManagement("全部放行审批？", "切换到全部放行",
                    "将跳过 Agent 常规及高风险审批。交互终端的高风险命令和所有内置极高风险命令仍需确认。禁止规则、门禁、限额和审计继续生效。已有请求仍需处理。",
                    () => Task.CompletedTask, ct);
                if (!confirmed || closed || exiting || source != client) return;

                var current = await source.ReadApprovalMode(ct);
                if (closed || exiting || source != client) return;
                if (current.Mode != original.Mode)
                {
                    approvalMode = current;
                    approvalModeNotice = "审批姿态已变化，请核对当前状态后再切换。";
                    GateNotice.Text = approvalModeNotice;
                    return;
                }
            }

            var saved = await source.SetApprovalMode(chosen, ct);
            if (closed || client != source) return;
            approvalMode = saved;
            approvalModeNotice = $"审批姿态已切换为「{saved.Title}」。";
            GateNotice.Text = approvalModeNotice;
        }
        catch (ManagementResultUnknownException)
        {
            if (closed || client != source) return;
            approvalMode = null;
            approvalModeNotice = "切换结果待确认。请刷新读取 daemon 当前状态。";
            GateNotice.Text = approvalModeNotice;
        }
        catch (Exception error)
        {
            if (closed || client != source) return;
            approvalModeNotice = $"切换审批姿态失败 · {error.Message}";
            GateNotice.Text = approvalModeNotice;
        }
        finally
        {
            if (!closed && client == source)
            {
                approvalModeBusy = false;
                PaintApprovalMode();
            }
        }
    }
}
