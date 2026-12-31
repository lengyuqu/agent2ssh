using System;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;
using Windows.UI.Core;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private Guid? keyboardApprovalId;
    private bool reviewingApprovalKeyboard;
    private bool copyingApprovalCommand;

    private static Button ApprovalAction(string label, string id)
    {
        var button = new Button { Content = label };
        AutomationProperties.SetAutomationId(button, id);
        return button;
    }

    private static void ShowApprovalActionStatus(TextBlock status, string message)
    {
        if (status.Text != message) status.Text = message;
        // Use the TextBlock's implicit accessible name. Existing locate and filter
        // handlers also update Text, and an explicit Name would mask those changes.
    }

    private async Task<bool> CopyApprovalCommand(ReviewConnection connection, Approval item, Guid? instance,
        string command, Action<string> feedback, Func<bool> ownerCurrent)
    {
        if (copyingApprovalCommand || !ownerCurrent()) return false;
        var source = connection.Client;
        if (!source.Endpoint.IsLoopback || !source.Supports("redact.clipboard"))
        {
            feedback("复制失败 · 本地 daemon 的复制脱敏不可用。");
            return false;
        }

        bool Current() => ownerCurrent() && !exiting && !closeDialog && gateDialog == null &&
            IsCurrentReview(connection) && connection is { SnapshotError: null, Snapshot: { } snapshot } &&
            ApprovalInteraction.Matches(snapshot, item, instance, DateTimeOffset.UtcNow);
        if (!Current()) return false;

        using var budget = CancellationTokenSource.CreateLinkedTokenSource(connection.Token);
        budget.CancelAfter(TimeSpan.FromSeconds(8));
        uint sequence = GetClipboardSequenceNumber();
        copyingApprovalCommand = true;
        UpdateCardActions(connection);
        try
        {
            feedback("正在按复制规则脱敏…");
            var result = await source.RedactClipboard(command, budget.Token);
            var fresh = await source.Review(budget.Token, instance);
            if (!Current() || !ApprovalInteraction.Matches(fresh, item, instance, DateTimeOffset.UtcNow))
            {
                if (ownerCurrent()) feedback("复制失败 · 审批内容、状态或实例已变化。");
                return false;
            }
            if (result.Redacted == null)
            {
                feedback("复制失败 · daemon 未返回脱敏结果。");
                return false;
            }
            bool copied = await PublishClipboardText(result.Redacted, Current, sequence) != null;
            if (ownerCurrent()) feedback(copied ? "已复制脱敏命令。" : "复制失败 · 剪贴板或审批状态已变化。");
            return copied;
        }
        catch (Exception)
        {
            if (ownerCurrent()) feedback("复制失败 · 无法获取脱敏结果或核对原请求。");
            return false;
        }
        finally
        {
            copyingApprovalCommand = false;
            if (!closed) UpdateCardActions(review);
        }
    }

    private async Task RunApprovalCardAction(Approval item, bool copy, bool prefill)
    {
        if (!ApprovalActionsAvailable || review is not { SnapshotError: null, Snapshot: { } snapshot } connection ||
            !ApprovalInteraction.Matches(snapshot, item, snapshot.ApprovalInstance, DateTimeOffset.UtcNow)) return;
        Guid? instance = snapshot.ApprovalInstance;
        string command = ApprovalInteraction.Command(item, null);
        if (copy && !await CopyApprovalCommand(connection, item, instance, command,
                message => ShowApprovalActionStatus(ApprovalLocateStatus, message), () => IsCurrentReview(connection)))
            return;
        if (prefill) await PrefillApprovalExecution(item, command, expectedConnection: connection, expectedInstance: instance);
    }

    internal void OpenApprovalKeyboardReview()
    {
        if (!ApprovalActionsAvailable) return;
        SetWorkspaceSidebar(LayoutRegion.Review, true);
        OpenReview();
        // The palette has just collapsed. Materialize the sidebar before transferring
        // focus, while we still own this key event and before any subsequent user input.
        ReviewSidebar.UpdateLayout();
        if (ApprovalActionsAvailable && ReviewSidebar.Visibility == Visibility.Visible &&
            ApprovalKeyboardList.Focus(FocusState.Keyboard))
            PaintApprovalKeyboardSelection();
    }

    private Approval[] VisibleKeyboardApprovals() => PendingCards.Children.OfType<Border>()
        .Select(view => (Approval)view.Tag)
        .Where(item => ApprovalRewritePlan.IsPending(item, DateTimeOffset.UtcNow)).ToArray();

    private void PaintApprovalKeyboardSelection(bool bringIntoView = false)
    {
        var visible = VisibleKeyboardApprovals();
        var selected = visible.FirstOrDefault(item => item.Id == keyboardApprovalId);
        var focused = ApprovalKeyboardList.FocusState != FocusState.Unfocused;
        if (focused && selected == null)
        {
            selected = visible.FirstOrDefault();
            keyboardApprovalId = selected?.Id;
        }
        string description = selected == null ? "" : $"复核选中 · 本机 · {selected.Host} · {Shorten(selected.Command)}";
        ShowApprovalActionStatus(ApprovalKeyboardSelected, description);
        ApprovalKeyboardSelected.Visibility = !focused || description.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (bringIntoView && selected != null && cards.TryGetValue(selected.Id, out var card))
            card.View.StartBringIntoView();
    }

    internal void ApprovalKeyboardFocused(object sender, RoutedEventArgs e) => PaintApprovalKeyboardSelection();

    internal async void ApprovalKeyboardClick(object sender, RoutedEventArgs e)
    {
        if (!ApprovalActionsAvailable) return;
        ApprovalKeyboardList.Focus(FocusState.Programmatic);
        PaintApprovalKeyboardSelection();
        if (VisibleKeyboardApprovals().FirstOrDefault(item => item.Id == keyboardApprovalId) is { } item)
            await ReviewApprovalFromKeyboard(item, null);
    }

    private static bool ApprovalKeyHeld(VirtualKey key) =>
        (InputKeyboardSource.GetKeyStateForCurrentThread(key) & CoreVirtualKeyStates.Down) != 0;

    internal async void ApprovalKeyboardKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (!ApprovalActionsAvailable || !ReferenceEquals(FocusManager.GetFocusedElement(Root.XamlRoot), ApprovalKeyboardList) ||
            ApprovalKeyHeld(VirtualKey.Shift) || ApprovalKeyHeld(VirtualKey.Menu) ||
            ApprovalKeyHeld(VirtualKey.LeftWindows) || ApprovalKeyHeld(VirtualKey.RightWindows)) return;

        bool ctrl = ApprovalKeyHeld(VirtualKey.Control);
        var visible = VisibleKeyboardApprovals();
        if (!ctrl && e.Key is VirtualKey.Up or VirtualKey.Down)
        {
            e.Handled = true;
            keyboardApprovalId = ApprovalInteraction.Adjacent(keyboardApprovalId, visible.Select(item => item.Id).ToArray(),
                e.Key == VirtualKey.Up ? -1 : 1);
            PaintApprovalKeyboardSelection(bringIntoView: true);
            return;
        }

        if (e.Key != VirtualKey.Enter && (ctrl || e.Key != VirtualKey.Back)) return;
        e.Handled = true;
        if (e.KeyStatus.WasKeyDown || visible.FirstOrDefault(item => item.Id == keyboardApprovalId) is not { } selected)
            return;
        bool? approve = e.Key == VirtualKey.Back ? false : ctrl ? true : null;
        await ReviewApprovalFromKeyboard(selected, approve);
    }

    private async Task ReviewApprovalFromKeyboard(Approval request, bool? approve)
    {
        if (review?.PrivilegeApprovalIds.Contains(request.Id) == true || !ApprovalActionsAvailable ||
            review is not { SnapshotError: null, Snapshot: { } snapshot } connection ||
            !ApprovalInteraction.Matches(snapshot, request, snapshot.ApprovalInstance, DateTimeOffset.UtcNow)) return;
        Guid? instance = snapshot.ApprovalInstance;
        bool Unavailable() => connection.Decisions.ContainsKey(request.Id) ||
            connection.UncertainDecisions.Contains(request.Id) || IsRewriteUncertain(connection, request.Id);
        if (approve.HasValue && (instance == null || Unavailable()))
        {
            ShowApprovalActionStatus(ApprovalLocateStatus, "无法提交决定 · 请求仍在处理、结果待确认，或无法核对 daemon 实例。");
            return;
        }

        var summary = Label($"请求 ID · {request.Id:D}\n本机 · {request.Host} · {request.Context?.HostAddress}\n" +
            $"有效期至 {request.ExpiresAt.ToLocalTime():HH:mm:ss}\n\n{request.Command}", command: true);
        reviewingApprovalKeyboard = true;
        UpdateCardActions(connection);
        try
        {
            if (approve is not bool decision)
            {
                AutomationProperties.SetAutomationId(summary, "ApprovalKeyboardReview");
                editDialogOpen = true;
                try
                {
                    await new ContentDialog
                    {
                        XamlRoot = Root.XamlRoot, Title = "复核待审批请求", CloseButtonText = "关闭",
                        DefaultButton = ContentDialogButton.Close,
                        Content = new ScrollViewer { MaxHeight = 390, Content = summary }
                    }.ShowThemedAsync();
                }
                finally { editDialogOpen = false; }
                return;
            }

            AutomationProperties.SetAutomationId(summary, "ApprovalKeyboardDecision");
            string action = decision ? "批准" : "拒绝";
            await ConfirmManagement($"{action}此请求？", $"确认{action}", "", async () =>
            {
                await SubmitReviewedDecision(connection, request, instance!.Value, decision, DaemonClient.DialogCancellation.Value);
            }, connection.Token, content: summary, target: request.Host);
        }
        catch (Exception ex)
        {
            if (IsCurrentReview(connection))
                ShowApprovalActionStatus(ApprovalLocateStatus, $"复核未完成 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            reviewingApprovalKeyboard = false;
            if (!closed) UpdateCardActions(review);
        }
    }

    private async Task SubmitReviewedDecision(ReviewConnection connection, Approval request, Guid instance,
        bool decision, CancellationToken ct)
    {
        string action = decision ? "批准" : "拒绝";
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct, connection.Token);
        budget.CancelAfter(TimeSpan.FromSeconds(10));
        var fresh = await connection.Client.Review(budget.Token, instance);
        if (connection.Decisions.ContainsKey(request.Id) || connection.UncertainDecisions.Contains(request.Id) || IsRewriteUncertain(connection, request.Id) || !IsCurrentReview(connection) || connection.PrivilegeApprovalIds.Contains(request.Id) ||
            !ApprovalInteraction.Matches(fresh, request, instance, DateTimeOffset.UtcNow))
            throw new InvalidOperationException("审批内容、状态、实例或有效期已变化。");
        if (decision && fresh.Gate.Paused) throw new InvalidOperationException("执行已暂停。");

        connection.Decisions.Add(request.Id, WriteStage.Sending);
        bool sending = false;
        try
        {
            await connection.Client.DecideConfirmed(request.Id, decision, instance, budget.Token, () =>
            {
                if (request.ExpiresAt <= DateTimeOffset.UtcNow)
                    throw new InvalidOperationException("审批已过期。");
                budget.Token.ThrowIfCancellationRequested();
                sending = true;
            });
            connection.Decisions[request.Id] = WriteStage.Acknowledged;
            ShowApprovalActionStatus(ApprovalLocateStatus, $"已提交{action} · 正在回查。");
        }
        catch (DaemonApiException ex) when (ex.StatusCode is >= HttpStatusCode.BadRequest and
            < HttpStatusCode.InternalServerError and not HttpStatusCode.RequestTimeout)
        {
            connection.Decisions.Remove(request.Id);
            throw;
        }
        catch (Exception) when (sending)
        {
            connection.Decisions[request.Id] = WriteStage.AwaitingConfirmation;
            connection.UncertainDecisions.Add(request.Id);
            ShowApprovalActionStatus(ApprovalLocateStatus, "决定结果待确认 · 正在回查请求与审计。");
        }
        catch
        {
            connection.Decisions.Remove(request.Id);
            throw;
        }
        finally
        {
            if (IsCurrentReview(connection)) _ = ReadReview(connection);
        }
    }

    private ContentDialog? riskPrompt;
    private (ReviewConnection Connection, Approval Request, Guid Instance)? riskReview;

    private void UpdateApprovalPrompt(ReviewConnection connection)
    {
        if (riskReview is { } active)
        {
            if (active.Connection != connection ||
                !ApprovalPrefillStillPending(connection, active.Request, active.Instance)) riskPrompt?.Hide();
            return;
        }
        if (!ApprovalActionsAvailable || !IsCurrentReview(connection) || Root.XamlRoot == null ||
            connection is not { SnapshotError: null, Snapshot: { ApprovalInstance: Guid instance } snapshot }) return;
        var eligible = snapshot with { Approvals = snapshot.Approvals.Where(row =>
            !connection.PrivilegeApprovalIds.Contains(row.Id) && !connection.Decisions.ContainsKey(row.Id) &&
            !connection.UncertainDecisions.Contains(row.Id) && !IsRewriteUncertain(connection, row.Id)).ToArray() };
        if (ApprovalInteraction.NextPrompt(eligible, connection.PresentedPrompts, DateTimeOffset.UtcNow) is { } request)
            _ = ShowRiskPrompt(connection, request, instance);
    }

    private async Task ShowRiskPrompt(ReviewConnection connection, Approval request, Guid instance)
    {
        bool critical = request.RiskLevel == "blocked";
        var details = Form(
            Label(critical ? "极高风险。执行可能导致连接中断、服务停止或数据丢失。请核对目标和完整命令。" : "请核对目标和完整命令。", strong: true),
            Label($"目标 · {request.Host}  {request.Context?.HostAddress}\n来源 · {request.Context?.Source ?? "未记录"}\n" +
                  $"有效期至 {request.ExpiresAt.ToLocalTime():HH:mm:ss} · {request.Id:D}"),
            Label(request.Command, command: true));
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot, Title = critical ? "确认执行极高风险命令？" : "确认执行高风险命令？",
            PrimaryButtonText = "确认批准", CloseButtonText = "拒绝执行", DefaultButton = ContentDialogButton.Close,
            Content = new ScrollViewer { MaxHeight = 390, Content = details }
        };
        AutomationProperties.SetAutomationId(dialog, "CommandRiskApproval");
        riskReview = (connection, request, instance);
        riskPrompt = dialog;
        editDialogOpen = true;
        connection.PresentedPrompts.Add(request.Id);
        try
        {
            using var registration = connection.Token.Register(() => DispatcherQueue.TryEnqueue(() =>
            {
                if (riskPrompt == dialog) dialog.Hide();
            }));
            var result = await dialog.ShowThemedAsync();
            if (!ApprovalPrefillStillPending(connection, request, instance) ||
                connection.PrivilegeApprovalIds.Contains(request.Id) || exiting || closed) return;
            await SubmitReviewedDecision(connection, request, instance, result == ContentDialogResult.Primary, connection.Token);
        }
        catch (Exception ex)
        {
            if (IsCurrentReview(connection))
                ShowApprovalActionStatus(ApprovalLocateStatus, $"审批未完成 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            editDialogOpen = false;
            riskPrompt = null;
            riskReview = null;
            if (!closed) UpdateCardActions(review);
        }
    }
}
