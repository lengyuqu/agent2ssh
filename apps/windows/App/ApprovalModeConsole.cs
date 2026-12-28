
using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW11 / F48. The approval posture decides whether a request raises a card at all, so it is
/// shown in the approval sidebar itself rather than buried in settings — the operator has to be
/// able to see, at the moment a request arrives, which posture is in force.
///
/// `full` raises no cards. That is exactly why it gets a standing warning: silence must never be
/// mistaken for "nothing needed approval". Blocked rules refuse in every posture.
/// </summary>
public sealed partial class MainWindow
{
    private ApprovalMode? approvalMode;
    private bool approvalModeBusy;

    private void ResetApprovalMode()
    {
        approvalMode = null;
        approvalModeBusy = false;
        if (closed || ApprovalModeRow == null) return;
        PaintApprovalMode();
    }

    /// <summary>
    /// Loads the posture when the daemon advertises it. A daemon without the capability hides
    /// the row entirely instead of showing a control that cannot work.
    /// </summary>
    private async Task LoadApprovalMode(DaemonClient source)
    {
        if (!source.Supports("approval.mode"))
        {
            if (!closed && ApprovalModeRow != null) ApprovalModeRow.Visibility = Visibility.Collapsed;
            approvalMode = null;
            return;
        }
        try
        {
            var mode = await source.ReadApprovalMode(CancellationToken.None);
            if (closed || client != source) return;
            approvalMode = mode;
        }
        catch (Exception)
        {
            // A read failure leaves the last known value alone; the picker stays usable.
        }
        if (!closed) PaintApprovalMode();
    }

    private void PaintApprovalMode()
    {
        if (ApprovalModeRow == null) return;
        bool capable = client?.Supports("approval.mode") == true;
        ApprovalModeRow.Visibility = capable ? Visibility.Visible : Visibility.Collapsed;
        if (!capable) return;

        // The picker is filled once from the three known postures.
        if (ApprovalModePicker.ItemsSource == null)
        {
            ApprovalModePicker.ItemsSource = ApprovalMode.Choices.Select(item => item.Title).ToArray();
        }
        if (approvalMode is { } mode)
        {
            int index = Array.FindIndex(ApprovalMode.Choices, item => item.Id == mode.Mode);
            if (index >= 0 && ApprovalModePicker.SelectedIndex != index && !approvalModeBusy)
                ApprovalModePicker.SelectedIndex = index;
            ApprovalModeDetail.Text = mode.Detail;
        }
        else if (ApprovalModeDetail.Text.Length == 0)
        {
            ApprovalModeDetail.Text = "读取审批姿态…";
        }
        ApprovalModePicker.IsEnabled = !approvalModeBusy && client != null;
        ApprovalModeWarning.Visibility = approvalMode?.IsFull == true ? Visibility.Visible : Visibility.Collapsed;
        // The border itself has no automation peer, so the warning text is what a test can read.
        AutomationProperties.SetName(ApprovalModeWarningText,
            ApprovalModeWarning.Visibility == Visibility.Visible ? ApprovalModeWarningText.Text : "");
        AutomationProperties.SetHelpText(ApprovalModeDetail, ApprovalModeDetail.Text);
    }

    /// <summary>
    /// Applies a newly chosen posture and reads it back. The daemon echoes what it persisted, so
    /// the picker is set from that answer rather than from the click — a rejected write must not
    /// leave the UI claiming a posture that is not in force.
    /// </summary>
    internal async void ApprovalModeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (approvalModeBusy || client is not { } source || ApprovalModePicker.SelectedIndex < 0) return;
        string chosen = ApprovalMode.Choices[ApprovalModePicker.SelectedIndex].Id;
        if (approvalMode?.Mode == chosen) return;
        approvalModeBusy = true;
        try
        {
            var saved = await source.SetApprovalMode(chosen, CancellationToken.None);
            if (closed || client != source) return;
            approvalMode = saved;
            GateNotice.Text = $"审批姿态已切换为「{saved.Title}」";
        }
        catch (Exception error)
        {
            if (closed) return;
            GateNotice.Text = $"切换审批姿态失败 · {error.Message}";
            // Restore the picker to the posture that is actually in force.
            if (approvalMode is { } current)
            {
                int index = Array.FindIndex(ApprovalMode.Choices, item => item.Id == current.Mode);
                if (index >= 0) ApprovalModePicker.SelectedIndex = index;
            }
        }
        finally
        {
            approvalModeBusy = false;
            if (!closed) PaintApprovalMode();
        }
    }
}
