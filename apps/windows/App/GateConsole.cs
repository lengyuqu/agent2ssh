using System;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// WA04 C4: every pause/resume entry point goes through this single confirmation flow backed by
/// <see cref="GateControlModel"/>. Cancel writes nothing; confirm submits at most once (double-click
/// safe); after submit the daemon's real Gate state is re-read; refusals, timeouts and lost replies
/// never render as success and never auto-replay; stale replies from an old instance/epoch are dropped.
/// </summary>
public sealed partial class MainWindow
{
    internal async void ChangeGate(object sender, RoutedEventArgs e)
    {
        if (closed || exiting || closeDialog || editDialogOpen || gateDialog != null) return;
        if (review is not { GateReadFailed: false, SnapshotError: null, Snapshot.Gate: { } gate } connection) return;
        string instanceKey = connection.Client.IdentityKey;
        if (!gateModel.TryOpenPrompt(instanceKey, gate, out var session)) return;

        string explanation = session.Pause ? GateControlModel.BuildPauseExplanation()
            : GateControlModel.BuildResumeExplanation(gate);
        var explainText = new TextBlock
        {
            Text = explanation, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true
        };
        AutomationProperties.SetAutomationId(explainText, "GatePromptExplanation");
        var reasonBox = new TextBox
        {
            Header = "原因（可选，供审计追踪）",
            Text = GateReason.Text.Trim(),
            MaxLength = 200
        };
        AutomationProperties.SetAutomationId(reasonBox, "GatePromptReason");
        var dialogStatus = new TextBlock { Text = "", TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetAutomationId(dialogStatus, "GateDialogStatus");
        var stack = new StackPanel { Spacing = 10 };
        stack.Children.Add(explainText);
        stack.Children.Add(reasonBox);
        stack.Children.Add(dialogStatus);

        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot,
            Title = session.Pause ? "暂停执行？" : "恢复执行？",
            Content = new ScrollViewer { Content = stack, MaxHeight = 420 },
            PrimaryButtonText = session.Pause ? "确认暂停" : "确认恢复",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        gateDialog = dialog;
        bool allowDialogClose = false;

        dialog.Closing += (_, args) =>
        {
            if (!allowDialogClose && gateModel.State == GateControlState.Submitting &&
                Equals(gateModel.CurrentSession, session))
            {
                args.Cancel = true;
                dialogStatus.Text = "正在提交并回读执行状态，请稍候…";
            }
        };

        dialog.PrimaryButtonClick += async (dlg, args) =>
        {
            var deferral = args.GetDeferral();
            args.Cancel = true;
            try
            {
                if (!gateModel.TryBeginSubmit(session, reasonBox.Text))
                {
                    dialogStatus.Text = "正在提交中，不会重复发送请求。";
                    return;
                }
                dlg.IsPrimaryButtonEnabled = false;
                dlg.CloseButtonText = "提交中…";
                reasonBox.IsReadOnly = true;
                dialogStatus.Text = "正在提交…";
                RenderReview();
                await SubmitGateChangeAsync(connection, session, dialog, dialogStatus);
            }
            finally { deferral.Complete(); }
        };

        try
        {
            RenderReview();
            await dialog.ShowThemedAsync();
            // Returned to user (Cancel button, Esc, X) without a completed submit: zero writes.
            if (gateModel.CancelPrompt(session)) connection.GateMessage = null;
        }
        catch (Exception)
        {
            gateModel.CancelPrompt(session);
        }
        finally
        {
            allowDialogClose = true;
            if (ReferenceEquals(gateDialog, dialog)) gateDialog = null;
            RenderReview();
        }
    }

    private async Task SubmitGateChangeAsync(ReviewConnection connection, GatePromptSession session,
        ContentDialog dialog, TextBlock dialogStatus)
    {
        GateWriteOutcomeKind kind;
        string? detail = null;
        try
        {
            using var writeCts = CancellationTokenSource.CreateLinkedTokenSource(connection.Token);
            writeCts.CancelAfter(TimeSpan.FromSeconds(20));
            string? reason = gateModel.SubmittedReason;
            await connection.Client.SetGate(session.Pause, reason, writeCts.Token);
            kind = GateWriteOutcomeKind.Acknowledged;
            // Truth comes from the re-read below, not the write ack body.
        }
        catch (Exception ex)
        {
            if (IdentityFailure(ex))
            {
                RediscoverReview(connection);
                return;
            }
            kind = GateFailureClassifier.Classify(ex, CancellationToken.None);
            detail = ex.Message;
        }

        // Re-read actual Gate state from the daemon before reporting any outcome.
        GateStatus? actual = null;
        try
        {
            actual = await connection.Client.ReadGateAfterChange(connection.Token);
        }
        catch (Exception ex) when (IdentityFailure(ex))
        {
            RediscoverReview(connection);
            return;
        }
        catch (Exception readError)
        {
            detail = string.IsNullOrWhiteSpace(detail) ? readError.Message : detail + "；" + readError.Message;
        }

        // Old instance or superseded epoch: never paint its reply into the current window.
        if (!gateModel.IsCurrent(session, session.InstanceKey) ||
            !IsCurrentReview(connection) || client != connection.Client)
        {
            gateModel.CompleteSubmit(session);
            return;
        }

        // Discard older in-flight snapshots. A Gate read says nothing about the freshness
        // of the approval cards, so leave their error and reconciliation state alone.
        connection.Requested++;
        connection.GateReadFailed = actual == null;
        if (actual != null)
        {
            if (connection.Snapshot is { } snapshot) connection.Snapshot = snapshot with { Gate = actual };
            if (inventory != null) inventory = inventory with { Paused = actual.Paused };
        }
        connection.GateMessage = GateFailureClassifier.BuildNotice(session.Pause, kind, detail, actual, actual != null);
        dialogStatus.Text = connection.GateMessage;
        string? submittedReason = gateModel.SubmittedReason;
        gateModel.CompleteSubmit(session);
        if (kind == GateWriteOutcomeKind.Acknowledged && actual?.Paused == session.Pause &&
            string.Equals(GateReason.Text.Trim(), submittedReason ?? "", StringComparison.Ordinal))
        {
            GateReason.Text = "";
        }
        RenderReview();
        UpdateService();
        // Close the modal confirmation so the operator lands back on the updated Gate panel.
        // Result is already in GateNotice (and remains readable via UIA).
        dialog.Hide();
        _ = ReadReview(connection);
    }
}
