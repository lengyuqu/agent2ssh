using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW04 / F06 batch host deletion. The daemon has no bulk route, so this is a loop of
/// `DELETE /hosts/{name}` over a plan that was checked first: hosts still used as a jump host,
/// or kept open by the connection supervisor, are skipped with their reason instead of being
/// attempted and failing halfway.
/// </summary>
public sealed partial class MainWindow
{
    private bool batchMode, batchBusy;
    private readonly HashSet<string> batchHostNames = new(StringComparer.Ordinal);

    /// <summary>Whether the sidebar is collecting a batch instead of opening one host at a time.</summary>
    private bool BatchMode => batchMode;

    private Item[] BatchSelection => HostList.SelectedItems.OfType<Item>().ToArray();

    internal void ToggleBatchMode(object sender, RoutedEventArgs e)
    {
        // Follow the toggle's own state rather than negating the field: the batch is also turned
        // off programmatically after a delete, and a stale field would then flip it back on.
        SetBatchMode(HostMultiSelect.IsChecked == true);
    }

    private void SetBatchMode(bool on)
    {
        if (batchMode == on) return;
        rebuildingHosts = true;
        try
        {
            // A single browsed host is separate from a batch the user explicitly selected.
            if (on) HostList.SelectedItem = null;
            else HostList.SelectedItems.Clear();
            HostList.SelectionMode = on ? ListViewSelectionMode.Multiple : ListViewSelectionMode.Single;
            batchHostNames.Clear();
            batchMode = on;
        }
        finally { rebuildingHosts = false; }
        HostBatchBar.Visibility = on ? Visibility.Visible : Visibility.Collapsed;
        HostSingleBar.Visibility = on ? Visibility.Collapsed : Visibility.Visible;
        // Double-click opening is a single-target gesture; it stays off while a batch is collected.
        HostList.DoubleTapped -= DoubleOpen;
        if (!on) HostList.DoubleTapped += DoubleOpen;
        // SelectionChanged is shared with the single-host path, so the batch bar is refreshed
        // from there rather than by a second subscription.
        HostMultiSelect.IsChecked = on;
        AutomationProperties.SetHelpText(HostMultiSelect, on ? "多选已开启" : "多选已关闭");
        RebuildList();
    }

    private void UpdateBatchBar()
    {
        if (HostBatchBar == null) return;
        int count = BatchSelection.Length;
        var hidden = HostDirectoryView.HiddenSelection(batchHostNames, hostDirectory.VisibleHosts);
        HostBatchHidden.Visibility = hidden.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        HostBatchHidden.Content = $"查看隐藏的 {hidden.Length} 台";
        HostBatchHiddenNames.Text = string.Join("\n", hidden);
        HostBatchDelete.Content = count == 0 ? "删除所选…" : $"删除所选（{count}）…";
        HostBatchDelete.IsEnabled = count > 0 && !batchBusy && client != null && Supports("hosts.write");
        HostBatchClear.IsEnabled = batchHostNames.Count > 0 && !batchBusy;
        HostBatchCount.Text = batchBusy ? "正在删除…" :
            batchHostNames.Count == 0 ? "勾选主机" : $"已选 {batchHostNames.Count} 台";
        ToolTipService.SetToolTip(HostBatchDelete, "删除当前可见的所选主机");
    }

    internal void ClearBatch(object sender, RoutedEventArgs e)
    {
        batchHostNames.Clear();
        HostList.SelectedItems.Clear();
        UpdateBatchBar();
    }

    /// <summary>Decides, before any write, which hosts can be deleted and why the rest cannot.</summary>
    private (List<HostEntry> Ready, List<(string Name, string Reason)> Skipped) PlanBatchDelete(HostEntry[] hosts)
    {
        var chosen = hosts.Select(host => host.Name).ToHashSet(StringComparer.Ordinal);
        var all = inventory?.Hosts ?? [];
        var ready = new List<HostEntry>();
        var skipped = new List<(string, string)>();
        foreach (var host in hosts.OrderBy(item => item.Name, StringComparer.Ordinal))
        {
            if (IsRetained(host.Name))
            {
                skipped.Add((host.Name, "保持连接中，请先解除"));
                continue;
            }
            // A jump host that some other host still names, inside or outside the selection,
            // cannot be removed: the daemon refuses and the reference would dangle.
            var dependents = all.Where(other => other.JumpHost == host.Name && other.Name != host.Name)
                .Select(other => other.Name).ToArray();
            var remaining = dependents.Where(name => !chosen.Contains(name)).ToArray();
            if (remaining.Length > 0)
            {
                skipped.Add((host.Name, $"被跳板引用 · {string.Join("、", remaining)}"));
                continue;
            }
            ready.Add(host);
        }
        // A jump host whose dependents are all being deleted too is removable, but only after
        // them: the daemon refuses while any reference is still in the config. Ordering the batch
        // dependents-first is what makes the plan the confirmation promised actually executable.
        ready.Sort((left, right) =>
        {
            bool leftIsJump = all.Any(other => other.JumpHost == left.Name && other.Name != left.Name);
            bool rightIsJump = all.Any(other => other.JumpHost == right.Name && other.Name != right.Name);
            if (leftIsJump != rightIsJump) return leftIsJump ? 1 : -1;
            return string.CompareOrdinal(left.Name, right.Name);
        });
        return (ready, skipped);
    }

    internal async void DeleteBatch(object sender, RoutedEventArgs e)
    {
        if (batchBusy || client is not { } source || !Supports("hosts.write")) return;
        var selection = BatchSelection.Select(item => item.Host).ToArray();
        if (selection.Length == 0) return;
        var (ready, skipped) = PlanBatchDelete(selection);
        var summary = new List<string>();
        summary.Add($"将删除 {ready.Count} 台主机：");
        summary.Add(ready.Count == 0 ? "（无可删除项）" : string.Join("\n", ready.Select(host => $"· {host.Name}   {host.Address}")));
        var hidden = HostDirectoryView.HiddenSelection(batchHostNames, hostDirectory.VisibleHosts);
        if (hidden.Length > 0) summary.Add($"这 {hidden.Length} 台隐藏主机不会删除：{string.Join("、", hidden)}");
        if (skipped.Count > 0)
        {
            summary.Add("");
            summary.Add($"跳过 {skipped.Count} 台：");
            summary.Add(string.Join("\n", skipped.Select(item => $"· {item.Name}   {item.Reason}")));
        }
        if (ready.Count == 0)
        {
            HostManagementNotice.Text = "所选主机都被引用或保持连接，未删除任何主机。";
            return;
        }
        batchBusy = true;
        UpdateBatchBar();
        try
        {
            // The confirmation lists both halves: what will be deleted and what will be skipped.
            // It runs before RunManagement, because that helper refreshes the host list and would
            // otherwise reopen a dialog while this one is still on screen.
            if (review is not { } connection) return;
            var ct = connection.Token;
            if (!await ConfirmManagement($"删除 {ready.Count} 台主机？", "删除",
                    string.Join("\n", summary), () => Task.CompletedTask, ct)) return;
            var deleted = new List<string>();
            var failed = new List<string>();
            foreach (var host in ready)
            {
                try
                {
                    await source.DeleteHost(host.Name, ct);
                    deleted.Add(host.Name);
                }
                catch (Exception error) when (error is not ManagementResultUnknownException)
                {
                    failed.Add($"{host.Name} · {error.Message}");
                }
            }
            var lines = new List<string>();
            lines.Add(deleted.Count == 0 ? "未删除任何主机"
                : $"已删除 {deleted.Count} 台 · {string.Join("、", deleted)}");
            if (failed.Count > 0) lines.Add($"失败 {failed.Count} 台：\n{string.Join("\n", failed)}");
            if (skipped.Count > 0)
                lines.Add($"跳过 {skipped.Count} 台 · {string.Join("、", skipped.Select(item => item.Name))}");
            SetBatchMode(false);
            // Re-read the list once, after the dialog is gone: this is the same reconcile the
            // management helper performs, without its second dialog.
            try
            {
                var snapshot = await source.Inventory(ct);
                if (!closed && client == source)
                {
                    inventory = snapshot;
                    UpdateService();
                    RebuildList();
                }
            }
            catch (Exception) { }
            // The summary is written last: rebuilding the list resets the notice, so writing it
            // earlier would leave the user with no record of what happened.
            HostManagementNotice.Text = string.Join("\n", lines);
            AutomationProperties.SetHelpText(HostManagementNotice, HostManagementNotice.Text);
        }
        finally
        {
            batchBusy = false;
            if (!closed) UpdateBatchBar();
        }
    }
}
