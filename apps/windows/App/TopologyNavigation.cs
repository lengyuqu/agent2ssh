using System;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

internal sealed partial class DaemonClient
{
    internal Task<Guid?> ReadTopologyInstance(CancellationToken ct) => TunnelInstance(ct);

    internal async Task<T[]> ReadTopologyRows<T>(string path, Guid? instance, CancellationToken ct)
    {
        try { return await MonitorGet<T[]>(path, instance, ct).ConfigureAwait(false); }
        catch (HttpRequestException error) when (error.StatusCode == HttpStatusCode.Conflict)
        {
            throw new DaemonInstanceChangedException();
        }
    }
}

public sealed partial class MainWindow
{
    internal async Task<string> ApplyTopologyNavigation(DaemonClient source, TopologyNavigationBinding target,
        Func<bool> selectionCurrent, CancellationToken ct)
    {
        const string superseded = "选中的节点或本机 daemon 已变化，请重新选择。";
        bool Current() => TopologySource == source && !closeDialog && !ct.IsCancellationRequested && selectionCurrent();
        if (!Current()) return superseded;
        if (await source.ReadTopologyInstance(ct) != target.Instance) throw new DaemonInstanceChangedException();
        if (!Current()) return superseded;

        switch (target.Node.Kind)
        {
            case TopologyKind.Daemon:
                ShowActivity(this, new RoutedEventArgs());
                Activate();
                return "已打开活动页";
            case TopologyKind.Proxy:
                var proxies = await source.ReadTopologyRows<HostProxy>("proxies", target.Instance, ct);
                if (await source.ReadTopologyInstance(ct) != target.Instance) throw new DaemonInstanceChangedException();
                if (!Current()) return superseded;
                if (!target.MatchesProxy(proxies)) return "代理定义或 ID 已变化，请刷新拓扑后重新选择。";
                ++managementRead;
                Page(ManagementPage);
                ManagementTabs.SelectedIndex = ProxyPaneIndex;
                SyncManagementSectionPicker();
                SetItems(ProxyList, proxies, (ProxyList.SelectedItem as HostProxy)?.Id, item => item.Id);
                var proxy = ProxyList.Items.OfType<HostProxy>().Single(item => item.Id == target.Node.Key);
                ProxyList.SelectedItem = proxy;
                ProxyList.ScrollIntoView(proxy);
                // The proxy page can already be selected. In that case no Pivot
                // change fires to load references for the freshly verified proxy.
                _ = LoadManagement(source);
                UpdateManagementActions();
                Activate();
                return $"已定位代理「{proxy.Name}」 · ID {proxy.Id}";
            case TopologyKind.Endpoint when target.Endpoint is { } endpoint:
                var page = await source.ReadTunnelPage(ct, target.Instance);
                if (!Current()) return superseded;
                if (!endpoint.Matches(page.Instance, page.Rules))
                    return "端点关联的隧道定义已变化，请刷新拓扑后重新选择。";
                if (tunnelBusy || tunnelBatchWindow != null || editDialogOpen)
                    return "隧道页正在处理操作，请结束后重试。";
                OpenTopologyTunnelScope(endpoint, page);
                Activate();
                return $"已打开端点 {endpoint.Node.Key} 的 {endpoint.Rules.Length} 条相关隧道";
            default:
                return "当前节点没有可用的关联导航。";
        }
    }
}
