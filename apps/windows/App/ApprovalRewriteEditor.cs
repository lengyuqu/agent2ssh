using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private Action? refreshApprovalRewrite;
    private readonly HashSet<(Guid Instance, Guid Approval)> uncertainApprovalRewrites = new();

    private bool IsRewriteUncertain(ReviewConnection? connection, Guid id) =>
        connection?.Snapshot?.ApprovalInstance is Guid instance && uncertainApprovalRewrites.Contains((instance, id));

    private async Task OpenApprovalRewrite(Approval item)
    {
        if (!ApprovalActionsAvailable ||
            review is not { SnapshotError: null, Snapshot: { ApprovalInstance: Guid instance } snapshot } connection)
            return;
        var plan = new ApprovalRewritePlan(item, instance);
        if (!plan.Matches(snapshot, DateTimeOffset.UtcNow) || snapshot.Gate.Paused ||
            connection.Decisions.ContainsKey(item.Id) || IsRewriteUncertain(connection, item.Id))
            return;

        var draft = Field("ApprovalRewriteCommand", "改写命令", item.Command);
        draft.AcceptsReturn = true;
        draft.TextWrapping = TextWrapping.Wrap;
        draft.MinHeight = 92;
        draft.MaxHeight = 135;
        draft.FontFamily = new FontFamily("Cascadia Mono");
        var target = Label(Join(item.Host, item.Context?.HostAddress,
            $"本机 daemon · {item.ExpiresAt.ToLocalTime():HH:mm:ss} 到期"), strong: true);
        var original = Label(item.Command, command: true);
        var diff = Label(plan.Difference(draft.Text), command: true);
        var status = Label("");
        var actionStatus = Label("");
        var copy = ApprovalAction("复制命令", "ApprovalRewriteCopy");
        var prefill = ApprovalAction("预填执行", "ApprovalRewritePrefill");
        var copyPrefill = ApprovalAction("复制并预填", "ApprovalRewriteCopyPrefill");
        var confirmPrefill = ApprovalAction("替换草稿", "ApprovalRewritePrefillConfirm");
        var cancelPrefill = ApprovalAction("保留现有草稿", "ApprovalRewritePrefillCancel");
        var prefillMessage = Label("");
        AutomationProperties.SetAutomationId(prefillMessage, "ApprovalRewritePrefillSummary");
        var prefillPrompt = Form(prefillMessage, new StackPanel { Spacing = 6, Orientation = Orientation.Horizontal,
            Children = { confirmPrefill, cancelPrefill } });
        prefillPrompt.Visibility = Visibility.Collapsed;
        var actions = new StackPanel { Spacing = 6, Orientation = Orientation.Horizontal, Children = { copy, prefill } };
        var recheck = new Button { Content = "重新核对", Visibility = Visibility.Collapsed };
        AutomationProperties.SetAutomationId(target, "ApprovalRewriteTarget");
        AutomationProperties.SetAutomationId(original, "ApprovalRewriteOriginal");
        AutomationProperties.SetAutomationId(diff, "ApprovalRewriteDiff");
        AutomationProperties.SetAutomationId(status, "ApprovalRewriteStatus");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        AutomationProperties.SetAutomationId(actionStatus, "ApprovalRewriteActionStatus");
        AutomationProperties.SetLiveSetting(actionStatus, AutomationLiveSetting.Polite);
        AutomationProperties.SetAutomationId(recheck, "ApprovalRewriteRecheck");

        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot, Title = "改写审批", PrimaryButtonText = "批准改写命令",
            CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close,
            Content = new ScrollViewer { MaxHeight = 430, Content = Form(target, Label("请求原文"), original,
                draft, Label("差异"), diff, actions, copyPrefill, actionStatus, prefillPrompt, status, recheck) }
        };
        AutomationProperties.SetAutomationId(dialog, "ApprovalRewriteEditor");
        var lifetime = connection.Token;
        bool busy = false, invalidated = false, draftActionBusy = false, editorOpen = true;
        string? failure = null, unknownCommand = null, refusedCommand = null;
        TaskCompletionSource<bool>? pendingPrefill = null;

        bool DraftActionCurrent() => editorOpen && !closed && !exiting && !closeDialog && !invalidated &&
            unknownCommand == null && ApprovalPrefillStillPending(connection, item, instance);

        string? Refusal()
        {
            if (!IsCurrentReview(connection) || lifetime.IsCancellationRequested) return "审批所属 daemon 已变化。";
            if (invalidated || item.ExpiresAt <= DateTimeOffset.UtcNow) return "审批已变化或过期，请重新定位该请求。";
            if (connection.SnapshotError != null) return "暂时无法核对审批列表。";
            if (connection.Snapshot is not { } latest || !plan.Matches(latest, DateTimeOffset.UtcNow))
                return "审批内容或状态已变化，请重新核对。";
            if (latest.Gate.Paused) return "执行已暂停。";
            if (connection.Decisions.ContainsKey(item.Id)) return "审批正在处理中。";
            return null;
        }

        void Paint()
        {
            string? replacement = plan.Replacement(draft.Text);
            string? refusal = Refusal();
            bool unknown = unknownCommand != null;
            draft.IsReadOnly = busy || unknown || draftActionBusy;
            recheck.Visibility = unknown ? Visibility.Visible : Visibility.Collapsed;
            recheck.IsEnabled = unknown && !busy && IsCurrentReview(connection) && !lifetime.IsCancellationRequested;
            dialog.IsPrimaryButtonEnabled = !busy && !draftActionBusy && !unknown && refusal == null &&
                replacement != null && replacement != refusedCommand;
            copy.IsEnabled = !busy && !draftActionBusy && DraftActionCurrent();
            prefill.IsEnabled = copyPrefill.IsEnabled = copy.IsEnabled && inventory is { } hosts &&
                ApprovalPrefillTarget.Resolve(item, hosts.Hosts) != null;
            confirmPrefill.IsEnabled = pendingPrefill is { Task.IsCompleted: false } && DraftActionCurrent();
            dialog.CloseButtonText = unknown ? "关闭" : "取消";
            status.Text = busy ? "正在核对 daemon…" : failure ?? refusal ?? "";
            AutomationProperties.SetName(status, status.Text);
        }

        async Task ConfirmPrefill(string message, Func<CancellationToken, Task> apply)
        {
            var choice = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            pendingPrefill = choice;
            prefillMessage.Text = "替换执行草稿？\n" + message;
            prefillPrompt.Visibility = Visibility.Visible;
            prefillPrompt.StartBringIntoView();
            cancelPrefill.Focus(FocusState.Programmatic);
            Paint();
            try
            {
                if (await choice.Task.WaitAsync(lifetime))
                {
                    Paint();
                    await apply(lifetime);
                }
            }
            finally
            {
                pendingPrefill = null;
                prefillPrompt.Visibility = Visibility.Collapsed;
            }
        }

        async Task RunDraftAction(bool shouldCopy, bool shouldPrefill)
        {
            if (busy || draftActionBusy || !DraftActionCurrent()) return;
            string text = draft.Text;
            string command = ApprovalInteraction.Command(item, text);
            bool OwnerCurrent() => DraftActionCurrent() && draft.Text == text;
            void Feedback(string message)
            {
                if (editorOpen) ShowApprovalActionStatus(actionStatus, message);
            }

            draftActionBusy = true;
            Paint();
            try
            {
                if (shouldCopy && !await CopyApprovalCommand(connection, item, instance, command, Feedback, OwnerCurrent))
                    return;
                if (shouldPrefill)
                    await PrefillApprovalExecution(item, command, connection, instance, Feedback, OwnerCurrent, ConfirmPrefill);
            }
            finally
            {
                draftActionBusy = false;
                if (editorOpen) Paint();
            }
        }

        async Task CheckReceipt()
        {
            using var budget = CancellationTokenSource.CreateLinkedTokenSource(lifetime);
            budget.CancelAfter(TimeSpan.FromSeconds(6));
            try
            {
                var fresh = await connection.Client.Review(budget.Token, instance);
                if (plan.Confirmed(fresh, unknownCommand!))
                {
                    failure = "已从 daemon 核对到改写审批回执。可在审计中查看执行结果。";
                    connection.UncertainDecisions.Remove(item.Id);
                }
                else
                {
                    var decided = fresh.Approvals.FirstOrDefault(request => request.Id == item.Id && request.Status != "pending");
                    failure = decided == null
                        ? "改写结果待确认。daemon 尚未提供匹配的回执。"
                        : $"改写结果待确认。daemon 当前状态为「{DecisionLabel(decided.Status)}」，未找到匹配的改写回执。";
                }
            }
            catch (Exception ex)
            {
                failure = $"改写结果待确认 · {SharedCoreModel.ErrorText(ex)}";
            }
            ApprovalLocateStatus.Text = failure;
            if (IsCurrentReview(connection))
            {
                _ = ReadReview(connection);
                if (ActivityPage.Visibility == Visibility.Visible && ReviewTabs.SelectedIndex == AuditPaneIndex)
                    _ = ReadAudit(connection);
            }
        }

        draft.TextChanged += (_, _) =>
        {
            diff.Text = plan.Difference(draft.Text);
            if (!busy && unknownCommand == null && !invalidated) failure = null;
            if (!draftActionBusy) ShowApprovalActionStatus(actionStatus, "");
            Paint();
        };
        copy.Click += async (_, _) => await RunDraftAction(shouldCopy: true, shouldPrefill: false);
        prefill.Click += async (_, _) => await RunDraftAction(shouldCopy: false, shouldPrefill: true);
        copyPrefill.Click += async (_, _) => await RunDraftAction(shouldCopy: true, shouldPrefill: true);
        confirmPrefill.Click += (_, _) => pendingPrefill?.TrySetResult(true);
        cancelPrefill.Click += (_, _) => pendingPrefill?.TrySetResult(false);
        recheck.Click += async (_, _) =>
        {
            if (busy || unknownCommand == null || !IsCurrentReview(connection)) return;
            busy = true;
            Paint();
            try { await CheckReceipt(); }
            finally { busy = false; Paint(); }
        };
        dialog.Closing += (_, args) =>
        {
            args.Cancel = busy || draftActionBusy;
            if (args.Cancel && pendingPrefill is { Task.IsCompleted: false } choice)
                choice.TrySetResult(false);
        };
        dialog.PrimaryButtonClick += async (sender, args) =>
        {
            args.Cancel = true;
            string? replacement = plan.Replacement(draft.Text);
            if (busy || draftActionBusy || unknownCommand != null || replacement == null || replacement == refusedCommand ||
                Refusal() != null || !connection.Decisions.TryAdd(item.Id, WriteStage.Sending)) return;
            var deferral = args.GetDeferral();
            bool sending = false;
            busy = true;
            failure = null;
            managementDialogSubmitting = true;
            RenderReview();
            try
            {
                using var budget = CancellationTokenSource.CreateLinkedTokenSource(lifetime);
                budget.CancelAfter(TimeSpan.FromSeconds(12));
                var fresh = await connection.Client.Review(budget.Token, instance);
                if (!IsCurrentReview(connection) || !plan.Matches(fresh, DateTimeOffset.UtcNow))
                {
                    invalidated = true;
                    failure = "审批内容、状态或实例已变化。";
                    return;
                }
                if (fresh.Gate.Paused)
                {
                    failure = "执行已暂停。";
                    return;
                }
                await connection.Client.RewriteApproval(item.Id, replacement, instance, budget.Token, () =>
                {
                    if (item.ExpiresAt <= DateTimeOffset.UtcNow)
                        throw new InvalidOperationException("审批已过期。");
                    sending = true;
                });
                connection.Decisions[item.Id] = WriteStage.Acknowledged;
                ApprovalLocateStatus.Text = "改写审批已提交。请在审计中查看执行结果。";
                args.Cancel = false;
            }
            catch (DaemonApiException ex) when (ex.StatusCode is >= HttpStatusCode.BadRequest and < HttpStatusCode.InternalServerError
                and not HttpStatusCode.RequestTimeout)
            {
                refusedCommand = replacement;
                failure = $"daemon 拒绝改写 · {ex.Message}";
                invalidated |= ex.Code == "approval_instance_changed";
            }
            catch (Exception) when (sending)
            {
                unknownCommand = replacement;
                uncertainApprovalRewrites.Add((instance, item.Id));
                connection.UncertainDecisions.Add(item.Id);
                await CheckReceipt();
            }
            catch (Exception ex)
            {
                invalidated |= IdentityFailure(ex);
                failure = $"未能核对审批 · {SharedCoreModel.ErrorText(ex)}";
            }
            finally
            {
                if (args.Cancel) connection.Decisions.Remove(item.Id);
                busy = false;
                managementDialogSubmitting = false;
                if (IsCurrentReview(connection))
                {
                    RenderReview();
                    _ = ReadReview(connection);
                }
                else Paint();
                deferral.Complete();
            }
        };

        editDialogOpen = true;
        refreshApprovalRewrite = Paint;
        UpdateCardActions(connection);
        try { await dialog.ShowThemedAsync(); }
        catch (Exception ex) { ApprovalLocateStatus.Text = $"无法打开审批改写 · {ex.Message}"; }
        finally
        {
            editorOpen = false;
            refreshApprovalRewrite = null;
            editDialogOpen = false;
            if (!closed) UpdateCardActions(review);
        }
    }
}
