using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private const string ReferencesLoading = "正在读取引用主机…";
    private const string ReferencesReadFailed = "引用主机读取失败，请刷新后重试。";
    private const string ReferencesStale = "引用、资源或主机定义已变化，请刷新后重新选择。";
    private const string ReferencesBatch = "请先退出主机多选，再定位主机。";

    private FrameworkElement? referencePane;
    private object? referenceResource;
    private HostReferenceSnapshot? referenceSnapshot;
    private string? referenceUnavailable;
    private bool referenceExpanded, replacingReferenceItems;
    private CancellationTokenSource? referenceLocate;
    private int referenceGeneration;

    private sealed record ReferenceControls(TextBlock Status, Button Toggle, ScrollViewer Scroll,
        StackPanel Rows, TextBlock Notice, string Prefix);
    private sealed record ReferenceRow(HostReferenceSnapshot Snapshot, HostReferenceTarget Target);

    private bool IsReferencePane(FrameworkElement? pane) => pane != null && (pane == KeysPane || pane == ProxyPane);

    private ReferenceControls? CurrentReferenceControls() => referencePane switch
    {
        var pane when pane == KeysPane && KeyReferenceStatus != null =>
            new(KeyReferenceStatus, KeyReferenceToggle, KeyReferenceScroll, KeyReferenceRows, KeyReferenceNotice, "Key"),
        var pane when pane == ProxyPane && ProxyReferenceStatus != null =>
            new(ProxyReferenceStatus, ProxyReferenceToggle, ProxyReferenceScroll, ProxyReferenceRows, ProxyReferenceNotice, "Proxy"),
        _ => null
    };

    private object? SelectedReferenceResource() => referencePane == KeysPane ? KeyList?.SelectedItem : ProxyList?.SelectedItem;

    private void BeginManagementReferences(FrameworkElement? pane)
    {
        if (referencePane != pane)
        {
            referencePane = IsReferencePane(pane) ? pane : null;
            referenceExpanded = false;
            referenceResource = referencePane == null ? null : SelectedReferenceResource();
        }
        InvalidateManagementReferences(ReferencesLoading);
    }

    private void CancelManagementReferenceLocation()
    {
        if (referenceLocate is not { } pending) return;
        pending.Cancel();
        if (CurrentReferenceControls() is { } controls)
            controls.Notice.Visibility = Visibility.Collapsed;
    }

    private void InvalidateManagementReferences(string message)
    {
        referenceGeneration++;
        CancelManagementReferenceLocation();
        referenceSnapshot = null;
        referenceUnavailable = message;
        PaintManagementReferences();
    }

    private void ReferenceSelectionChanged(object sender)
    {
        if (!replacingReferenceItems &&
            (referencePane == KeysPane && ReferenceEquals(sender, KeyList) ||
             referencePane == ProxyPane && ReferenceEquals(sender, ProxyList)))
            SyncReferenceSelection();
    }

    private void SyncReferenceSelection()
    {
        var selected = SelectedReferenceResource();
        if (Equals(referenceResource, selected)) return;
        referenceLocate?.Cancel();
        referenceResource = selected;
        referenceExpanded = false;
        PaintManagementReferences();
    }

    private async Task LoadManagementReferences(ReviewConnection connection, int request,
        FrameworkElement pane, CancellationToken ct)
    {
        var source = connection.Client;
        int generation = referenceGeneration;
        bool Current() => IsCurrentReview(connection) && request == managementRead && referencePane == pane;
        var instance = await source.ManagementReferenceInstance(ct);
        var keys = pane == KeysPane ? await source.Keys(ct) : [];
        var proxies = pane == ProxyPane ? await source.Proxies(ct) : [];
        if (!Current()) return;
        replacingReferenceItems = true;
        try
        {
            if (pane == KeysPane)
                SetItems(KeyList, keys, (KeyList.SelectedItem as ManagedKey)?.Name, item => item.Name);
            else
                SetItems(ProxyList, proxies, (ProxyList.SelectedItem as HostProxy)?.Id, item => item.Id);
        }
        finally { replacingReferenceItems = false; }
        SyncReferenceSelection();
        if (generation != referenceGeneration) return;
        if (instance == null)
        {
            InvalidateManagementReferences("当前 daemon 未提供可核对的实例标识。");
            return;
        }

        try
        {
            var hosts = await source.Hosts(ct);
            if (await source.ManagementReferenceInstance(ct) != instance)
                throw new DaemonInstanceChangedException();
            if (!Current() || generation != referenceGeneration) return;
            referenceSnapshot = new(instance.Value, hosts, proxies, keys);
            referenceUnavailable = null;
            PaintManagementReferences();
        }
        catch (Exception ex) when (!IdentityFailure(ex) && !ct.IsCancellationRequested)
        {
            if (Current() && generation == referenceGeneration)
                InvalidateManagementReferences(ReferencesReadFailed);
        }
    }

    private void PaintManagementReferences()
    {
        if (CurrentReferenceControls() is not { } controls) return;
        controls.Notice.Text = "";
        controls.Notice.Visibility = Visibility.Collapsed;
        controls.Rows.Children.Clear();
        controls.Toggle.Visibility = controls.Scroll.Visibility = Visibility.Collapsed;
        if (referenceResource == null)
        {
            bool keys = referencePane == KeysPane;
            bool empty = (keys ? KeyList : ProxyList).Items.Count == 0;
            controls.Status.Text = referenceSnapshot == null ? referenceUnavailable ?? ReferencesReadFailed :
                empty ? (keys ? "还没有密钥。可生成新密钥或导入已有密钥。" : "还没有代理。点击“新建代理”添加。") :
                keys ? "请选择受管密钥。" : "请选择代理。";
            return;
        }
        if (referenceSnapshot == null)
        {
            controls.Status.Text = referenceUnavailable ?? ReferencesReadFailed;
            return;
        }
        if (!referenceSnapshot.ContainsResource(referenceResource))
        {
            controls.Status.Text = ReferencesStale;
            return;
        }

        var rows = referenceSnapshot.References(referenceResource);
        controls.Status.Text = rows.Length == 0 ? "暂无主机引用" : $"引用主机 · {rows.Length} 台";
        if (rows.Length == 0) return;
        controls.Toggle.Content = referenceExpanded ? "收起引用主机" : "展开引用主机";
        controls.Toggle.Visibility = Visibility.Visible;
        if (!referenceExpanded) return;
        foreach (var target in rows)
        {
            var row = new Button
            {
                Content = new TextBlock { Text = target.Host.Name, TextTrimming = TextTrimming.CharacterEllipsis },
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Tag = new ReferenceRow(referenceSnapshot, target)
            };
            string action = $"定位主机 · {target.Host.Name}";
            ToolTipService.SetToolTip(row, action);
            AutomationProperties.SetName(row, action);
            AutomationProperties.SetAutomationId(row, $"{controls.Prefix}ReferenceHost-{target.Host.Name}");
            row.Click += LocateManagementReference;
            controls.Rows.Children.Add(row);
        }
        controls.Scroll.Visibility = Visibility.Visible;
    }

    internal void ToggleManagementReferences(object sender, RoutedEventArgs e)
    {
        if (!ReferenceEquals(CurrentReferenceControls()?.Toggle, sender) || referenceSnapshot == null) return;
        referenceExpanded = !referenceExpanded;
        if (!referenceExpanded) referenceLocate?.Cancel();
        PaintManagementReferences();
    }

    private static void ShowReferenceNotice(ReferenceControls controls, string text)
    {
        controls.Notice.Text = text;
        controls.Notice.Visibility = Visibility.Visible;
    }

    private async void LocateManagementReference(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { Tag: ReferenceRow row } ||
            review is not { } connection || CurrentReferenceControls() is not { } controls) return;
        if (!ReferenceEquals(referenceSnapshot, row.Snapshot) || !Equals(referenceResource, row.Target.Resource))
        {
            ShowReferenceNotice(controls, ReferencesStale);
            return;
        }
        if (batchMode)
        {
            ShowReferenceNotice(controls, ReferencesBatch);
            return;
        }
        if (managementBusy || inventory == null)
        {
            ShowReferenceNotice(controls, "正在核对目录，请稍后再定位。");
            return;
        }

        referenceLocate?.Cancel();
        using var request = CancellationTokenSource.CreateLinkedTokenSource(connection.Token);
        referenceLocate = request;
        var ct = request.Token;
        var source = connection.Client;
        bool Current() => !ct.IsCancellationRequested && referenceLocate == request &&
            IsCurrentReview(connection) && client == source && !exiting && !closeDialog &&
            !managementBusy && referenceExpanded && ReferenceEquals(referencePane, ActiveManagementPane) && settingsOpen &&
            ReferenceEquals(referenceSnapshot, row.Snapshot) && Equals(SelectedReferenceResource(), row.Target.Resource);

        ShowReferenceNotice(controls, "正在核对引用…");
        try
        {
            var instance = await source.ManagementReferenceInstance(ct);
            if (instance != row.Target.Instance) throw new DaemonInstanceChangedException();
            var keys = row.Target.Resource is ManagedKey ? await source.Keys(ct) : [];
            var proxies = row.Target.Resource is HostProxy ? await source.Proxies(ct) : [];
            var hosts = await source.Hosts(ct);
            if (await source.ManagementReferenceInstance(ct) != instance)
                throw new DaemonInstanceChangedException();
            if (!Current()) return;
            if (batchMode)
            {
                ShowReferenceNotice(controls, ReferencesBatch);
                return;
            }
            if (row.Target.Resolve(new(instance.Value, hosts, proxies, keys)) is not { } host)
            {
                InvalidateManagementReferences(ReferencesStale);
                return;
            }
            if (inventory is not { } current)
            {
                ShowReferenceNotice(controls, "正在核对目录，请稍后再定位。");
                return;
            }

            inventory = current with { Hosts = hosts };
            CloseSettings();
            ActivateMainWindow();
            LocatePaletteHost(host, transient: true);
            ShowReferenceNotice(controls, $"已在侧栏定位 {host.Name}");
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex))
        {
            if (Current())
            {
                InvalidateManagementReferences("本地 daemon 实例或认证已变化，请刷新后重新选择。");
                RediscoverReview(connection);
            }
        }
        catch (Exception)
        {
            if (Current()) InvalidateManagementReferences(ReferencesReadFailed);
        }
        finally
        {
            if (referenceLocate == request) referenceLocate = null;
        }
    }
}
