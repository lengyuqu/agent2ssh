using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private sealed record ApprovalPrefillRoute(HostEntry[] Hosts, HostProxy[] Proxies, SharedHostRoute Route);
    private bool readingApprovalPrefill;
    private bool ApprovalActionsAvailable => !closed && !exiting && !closeDialog && !editDialogOpen &&
        gateDialog == null && !readingApprovalPrefill && !rejectingVisibleApprovals && !reviewingApprovalKeyboard &&
        !copyingApprovalCommand;

    private bool ApprovalPrefillStillPending(ReviewConnection connection, Approval item, Guid instance) =>
        IsCurrentReview(connection) && !connection.Decisions.ContainsKey(item.Id) &&
        !connection.UncertainDecisions.Contains(item.Id) && !IsRewriteUncertain(connection, item.Id) &&
        connection is { SnapshotError: null, Snapshot: { } current } && current.ApprovalInstance == instance &&
        ApprovalRewritePlan.IsPending(item, DateTimeOffset.UtcNow) && ApprovalRewritePlan.HasExactRow(current, item);

    private async Task<ApprovalPrefillRoute> ReadApprovalPrefillRoute(ReviewConnection connection, Approval item,
        Guid instance, CancellationToken ct)
    {
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(TimeSpan.FromSeconds(8));
        var source = connection.Client;
        var hostsTask = source.Hosts(budget.Token);
        var proxiesTask = source.Proxies(budget.Token);
        var reviewTask = source.Review(budget.Token, instance);
        await Task.WhenAll(hostsTask, proxiesTask, reviewTask);
        var hosts = await hostsTask;
        var proxies = await proxiesTask;
        var snapshot = await reviewTask;
        if (!ApprovalPrefillStillPending(connection, item, instance) || !ApprovalRewritePlan.HasExactRow(snapshot, item))
            throw new InvalidOperationException("审批内容、状态或实例已变化。");
        if (ApprovalPrefillTarget.Resolve(item, hosts) == null ||
            SharedHostRoute.Create(item.Host, hosts, proxies) is not { } route ||
            route.Profiles.Any(profile => hosts.Count(host => host.Name == profile.Name) != 1) ||
            route.Proxies.Any(proxy => proxies.Count(entry => entry.Id == proxy.Id) != 1))
            throw new InvalidOperationException("无法核对审批的单机 SSH 目标。");
        return new(hosts, proxies, route);
    }

    private async Task PrefillApprovalExecution(Approval item, string command, ReviewConnection expectedConnection,
        Guid? expectedInstance, Action<string>? feedback = null, Func<bool>? editorCurrent = null,
        Func<string, Func<CancellationToken, Task>, Task>? editorConfirm = null)
    {
        var connection = expectedConnection;
        feedback ??= message => ShowApprovalActionStatus(ApprovalLocateStatus, message);
        if (!(editorCurrent?.Invoke() ?? ApprovalActionsAvailable) || readingApprovalPrefill ||
            expectedInstance is not Guid instance || connection.Decisions.ContainsValue(WriteStage.Sending) ||
            !ApprovalPrefillStillPending(connection, item, instance))
        {
            feedback("预填未完成 · 审批内容、状态或实例已变化。");
            return;
        }

        var source = connection.Client;
        var ct = connection.Token;
        bool OwnerCurrent() => !closed && !exiting && !closeDialog && gateDialog == null &&
            IsCurrentReview(connection) && (editorCurrent?.Invoke() ?? true);
        readingApprovalPrefill = true;
        UpdateCardActions(connection);
        try
        {
            var destination = await ReadApprovalPrefillRoute(connection, item, instance, ct);
            if (!OwnerCurrent() || (editorCurrent == null && editDialogOpen)) return;
            var current = ExecutionWindow.Open;
            if (current?.ApprovalPrefillRefusal(source) is { } refusal)
            {
                feedback(refusal);
                return;
            }

            var input = current?.ReadApprovalPrefillInput();
            bool keepStdin = current?.CanKeepApprovalStdin(destination.Route, destination.Hosts, destination.Proxies) == true;
            bool applied = false;
            void Apply(ApprovalPrefillRoute latest)
            {
                if (!OwnerCurrent() || !ApprovalPrefillStillPending(connection, item, instance) ||
                    ExecutionWindow.Open != current || current?.ReadApprovalPrefillInput() != input ||
                    current?.ApprovalPrefillRefusal(source) != null)
                    throw new InvalidOperationException("审批或工作台草稿已变化，请重新预填。");
                if (!destination.Route.Matches(latest.Hosts, latest.Proxies))
                    throw new InvalidOperationException("主机连接配置已变化，请重新核对审批目标。");

                var window = current ?? ExecutionWindow.Show(source, latest.Hosts, null);
                window.ApplyApprovalPrefill(latest.Route, latest.Hosts, latest.Proxies, command, keepStdin);
                applied = true;
            }

            if (input is { HasDraft: true })
            {
                string currentTarget = input.Target ?? "未选择单机目标";
                string stdin = input.HasStdin ? (keepStdin ? "将保留当前目标的标准输入。" : "切换目标会清除当前标准输入。") : "";
                var message = $"当前目标 · {currentTarget}\n目标 · {destination.Route.Host.Name} · {destination.Route.Address}\n\n{command}\n\n{stdin}";
                async Task ApplyConfirmed(CancellationToken dialogCancellation)
                {
                    var latest = await ReadApprovalPrefillRoute(connection, item, instance, dialogCancellation);
                    dialogCancellation.ThrowIfCancellationRequested();
                    Apply(latest);
                }
                if (editorConfirm != null)
                    await editorConfirm(message, ApplyConfirmed);
                else
                    await ConfirmManagement("替换执行草稿？", "替换草稿", message,
                        () => ApplyConfirmed(DaemonClient.DialogCancellation.Value), ct);
            }
            else Apply(destination);
            if (applied) feedback($"已预填 {item.Host} 的执行草稿。");
            else if (OwnerCurrent()) feedback("已取消预填 · 保留工作台草稿。");
        }
        catch (Exception ex)
        {
            if (OwnerCurrent()) feedback($"预填未完成 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            readingApprovalPrefill = false;
            if (!closed) UpdateCardActions(review);
        }
    }
}

public sealed partial class ExecutionWindow
{
    internal sealed record ApprovalPrefillInput(int Revision, string? Target, string Command, string Stdin,
        string StdinPath, bool FileInput, bool Force)
    {
        internal bool HasStdin => FileInput || Stdin.Length != 0 || StdinPath.Length != 0;
        internal bool HasDraft => Command.Length != 0 || HasStdin || Force;
    }

    internal string? ApprovalPrefillRefusal(DaemonClient source)
    {
        if (closed || client != source) return "执行工作台绑定的服务已变化。";
        if (!ready || running != null || previewing || choosingCapture || choosingStdin || loadingStdin || confirmingSingleBackground)
            return "执行工作台正在处理请求，已保留当前草稿和任务。";
        return null;
    }

    internal ApprovalPrefillInput ReadApprovalPrefillInput() => new(previewGeneration, CurrentStdinScope()?.Host,
        CommandInput.Text, StdinBox.Text, stdinPathText, fileInput, ForceToggle.IsChecked == true);

    internal bool CanKeepApprovalStdin(SharedHostRoute requested, HostEntry[] currentHosts, HostProxy[] currentProxies) =>
        CurrentStdinScope() == (false, requested.Host.Name) &&
        SelectedRoute(requested.Host.Name) is { } currentRoute && currentRoute.Matches(currentHosts, currentProxies);

    internal void ApplyApprovalPrefill(SharedHostRoute route, HostEntry[] currentHosts, HostProxy[] currentProxies,
        string command, bool keepStdin)
    {
        if (!keepStdin)
        {
            StdinBox.Text = "";
            fileInput = false;
            stdinScope = null;
            ForgetStdinFile("");
            SetStdinPath("");
        }
        ++proxyGeneration;
        RefreshHosts(currentHosts, currentProxies);
        routeProxiesLoaded = true;
        captureSelection = null;
        LocalMode.IsChecked = false;
        ModeTabs.SelectedIndex = 0;
        SingleTarget.SelectedItem = route.Host.Name;
        ForceToggle.IsChecked = false;
        CommandInput.Text = command;
        InvalidatePreview();
        ResultStatus.Text = $"已预填 {route.Host.Name} 的执行草稿。";
        AutomationProperties.SetHelpText(ResultStatus, ResultStatus.Text);
        Activate();
        CommandInput.Focus(FocusState.Programmatic);
    }
}
