using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class ExecutionWindow
{
    private ExecutionBatchScope? batchScope;
    private bool confirmingBatchScope;

    private ExecutionBatchSelection ReadBatchSelection() =>
        ExecutionBatchSelection.Create(batchSelection, BatchTargets.Items.OfType<string>());

    private void InvalidateBatchScope()
    {
        batchScope = null;
        InvalidatePreview();
    }

    private void PaintBatchScope(bool editable)
    {
        var selection = ReadBatchSelection();
        int hidden = selection.All.Length - selection.Visible.Length;
        BatchSelectionNote.Text = $"已选 {selection.All.Length} 台" + (hidden == 0 ? "" : $"（{hidden} 台被筛选隐藏）");
        if (hidden > 0)
            BatchSelectionNote.Text += batchScope is { } scope
                ? $" · 已确认{scope.Label} {scope.Targets.Length} 台"
                : " · 待确认执行范围";
        AutomationProperties.SetName(BatchSelectionNote, BatchSelectionNote.Text);
        BatchTargetList.Text = string.Join("\n", selection.All.Select(host =>
            selection.Visible.Contains(host, StringComparer.Ordinal) ? host : $"{host}（隐藏）"));
        AutomationProperties.SetName(BatchTargetList, BatchTargetList.Text);
        BatchTargetsExpander.Visibility = selection.All.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        BatchScopeButton.Visibility = hidden > 0 ? Visibility.Visible : Visibility.Collapsed;
        ClearHiddenTargets.Visibility = BatchScopeButton.Visibility;
        ClearHiddenTargets.IsEnabled = editable;
        BatchScopeButton.IsEnabled = editable && selection.All.All(name => SelectedRoute(name) != null);
    }

    private void ClearHiddenBatchSelection(object sender, RoutedEventArgs e)
    {
        if (DraftTransitionBusy || ModeTabs.SelectedIndex != 1) return;
        // Filtering already applied the visible selection to the list. Only the backing set changes.
        batchSelection.IntersectWith(ReadBatchSelection().Visible);
        InvalidateBatchScope();
    }

    private async void ChooseBatchScope(object sender, RoutedEventArgs e) => await GetBatchScope(reselect: true);

    private async Task<ExecutionBatchScope?> GetBatchScope(bool reselect = false)
    {
        if (closed || DraftTransitionBusy || ModeTabs.SelectedIndex != 1) return null;
        var selection = ReadBatchSelection();
        if (selection.All.Length == 0) return null;
        if (!reselect && batchScope is { } confirmed && confirmed.IsCurrent(selection, hosts, routeProxies))
            return confirmed;

        var allRoutes = selection.All.Select(SelectedRoute).OfType<SharedHostRoute>().ToArray();
        if (allRoutes.Length != selection.All.Length) return null;
        var choice = ExecutionBatchChoice.All;
        if (selection.Visible.Length != selection.All.Length)
        {
            confirmingBatchScope = true;
            UpdateMode();
            try { choice = await ConfirmBatchScope(selection, allRoutes); }
            finally
            {
                confirmingBatchScope = false;
                if (!closed) UpdateMode();
            }
        }
        if (choice == ExecutionBatchChoice.Cancel || closed || ModeTabs.SelectedIndex != 1) return null;
        if (!selection.SameAs(ReadBatchSelection()) || !allRoutes.All(route => route.Matches(hosts, routeProxies)))
        {
            InvalidateBatchScope();
            ResultStatus.Text = "批量目标或连接配置已变化，请重新核对；未执行命令。";
            return null;
        }

        var next = ExecutionBatchScope.Create(selection, allRoutes, choice);
        if (next == null) return null;
        if (batchScope?.Choice == next.Choice && batchScope.IsCurrent(selection, hosts, routeProxies))
            return batchScope;
        batchScope = next;
        InvalidatePreview();
        return next;
    }

    private async Task<ExecutionBatchChoice> ConfirmBatchScope(ExecutionBatchSelection selection, SharedHostRoute[] routes)
    {
        string entries = string.Join("\n", routes.Select(route =>
            $"· {route.Host.Name} · {route.Address} · {route.ChainSummary()}" +
            (selection.Visible.Contains(route.Host.Name, StringComparer.Ordinal) ? "" : "（隐藏）")));
        var summary = new TextBlock
        {
            Text = $"可见已选 {selection.Visible.Length} 台，筛选隐藏 {selection.All.Length - selection.Visible.Length} 台。\n\n{entries}",
            TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true
        };
        AutomationProperties.SetAutomationId(summary, "ExecBatchScopeSummary");
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot, Title = "核对批量执行目标",
            Content = new ScrollViewer { MaxHeight = 360, Content = summary },
            PrimaryButtonText = $"仅当前可见 {selection.Visible.Length} 台",
            SecondaryButtonText = $"全部已选 {selection.All.Length} 台", CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close, IsPrimaryButtonEnabled = selection.Visible.Length != 0
        };
        return (await dialog.ShowThemedAsync()) switch
        {
            ContentDialogResult.Primary => ExecutionBatchChoice.Visible,
            ContentDialogResult.Secondary => ExecutionBatchChoice.All,
            _ => ExecutionBatchChoice.Cancel
        };
    }

    private async Task VerifyBatchScope(ExecutionBatchScope scope, CancellationToken ct)
    {
        await client.Verify(ct);
        var currentHosts = await client.Hosts(ct);
        var currentProxies = scope.AllRoutes.Any(route => route.Proxies.Length > 0)
            ? await client.Proxies(ct) : routeProxies;
        // Even the hidden routes were shown in the scope confirmation. If those change,
        // show the updated selection and ask the operator to confirm its scope again.
        if (!scope.AllRoutes.All(route => route.Matches(currentHosts, currentProxies)))
            throw new ForegroundRouteChanged(currentHosts, currentProxies);
    }

    private bool IsCurrentBatch(int generation, ExecutionBatchScope scope) => !closed &&
        generation == previewGeneration && ModeTabs.SelectedIndex == 1 && ReferenceEquals(batchScope, scope) &&
        scope.IsCurrent(ReadBatchSelection(), hosts, routeProxies);

    private void BatchRouteChanged(ForegroundRouteChanged change)
    {
        AcceptFreshRouteDirectory(change);
        InvalidateBatchScope();
        ResultStatus.Text = "主机、跳板或代理配置已变化，请重新选择并核对批量范围；未执行命令。";
    }
}
