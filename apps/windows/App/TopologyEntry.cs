using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

internal enum TopologyAction { Locate, Prefill, Terminal }

internal sealed record TopologySnapshot(DaemonClient Source, Guid? Instance, HostEntry[] Hosts, HostProxy[] Proxies,
    ForwardRule[] Rules, TopologyGraph Graph, DateTimeOffset ReadAt, string[] RuntimeNotes)
{
    internal static async Task<TopologySnapshot> Read(DaemonClient source, CancellationToken ct)
    {
        var instance = await source.ReadTopologyInstance(ct);
        var hosts = source.ReadTopologyRows<HostEntry>("hosts", instance, ct);
        var proxies = source.ReadTopologyRows<HostProxy>("proxies", instance, ct);
        var rules = source.ReadTopologyRows<ForwardRule>("forwards", instance, ct);
        var connections = RuntimeRead(source.Connections(ct), "连接状态读取失败", ct);
        var stats = source.Supports("forwards.stats")
            ? RuntimeRead(source.ForwardStats(ct), "隧道状态读取失败", ct)
            : Task.FromResult<(ForwardStatus[]?, string?)>((null, "当前 daemon 未提供隧道状态"));
        await Task.WhenAll(hosts, proxies, rules, connections, stats);
        if (await source.ReadTopologyInstance(ct) != instance) throw new DaemonInstanceChangedException();
        var hostRows = await hosts;
        var proxyRows = await proxies;
        var (connectionRows, connectionNote) = await connections;
        var (statRows, statsNote) = await stats;
        var ruleRows = await rules;
        return new(source, instance, hostRows, proxyRows, ruleRows,
            TopologyModel.Build($"{source.Endpoint.Authority} · {source.DaemonVersion} · PID {source.Pid}",
                hostRows, proxyRows, ruleRows, connectionRows, statRows),
            DateTimeOffset.Now, new[] { connectionNote, statsNote }.OfType<string>().ToArray());
    }

    private static async Task<(T[]?, string?)> RuntimeRead<T>(Task<T[]> read, string failure, CancellationToken ct)
    {
        try { return (await read, null); }
        catch (Exception error) when (!ct.IsCancellationRequested && !MainWindow.TopologyIdentityFailure(error))
        {
            return (null, $"{failure} · {SharedCoreModel.ErrorText(error)}");
        }
    }
}

public sealed partial class MainWindow
{
    private TopologyWindow? topologyWindow;
    internal DaemonClient? TopologySource => closed || exiting ? null : client;
    internal static bool TopologyIdentityFailure(Exception error) => IdentityFailure(error);

    internal void ShowTopology(object sender, RoutedEventArgs e) => OpenTopology();

    public void OpenTopology()
    {
        if (closed || exiting || closeDialog) return;
        if (topologyWindow == null)
        {
            var window = new TopologyWindow(this);
            window.Closed += (_, _) =>
            {
                if (topologyWindow == window) topologyWindow = null;
            };
            topologyWindow = window;
        }
        topologyWindow.Activate();
        _ = topologyWindow.Refresh(supersedeNavigation: true);
    }

    internal Task<string> ApplyTopologyAction(DaemonClient source, TopologyHostBinding binding,
        TopologyAction action, Func<bool> selectionCurrent, CancellationToken ct) =>
        ApplyTopologyAction(source, binding, action, selectionCurrent, ct, null);

    internal async Task<string> ApplyTopologyAction(DaemonClient source, TopologyHostBinding binding,
        TopologyAction action, Func<bool> selectionCurrent, CancellationToken ct, Guid? expectedInstance)
    {
        var alias = binding.Profiles[0].Name;
        bool Current() => TopologySource == source && !closeDialog && !ct.IsCancellationRequested && selectionCurrent();
        const string changed = "主机或连接配置已变化，请刷新后重新选择。";
        if (!Current()) return "选中的节点或 daemon 实例已变化，请重新选择。";
        Guid? terminalInstance = null;
        if (action == TopologyAction.Terminal)
            terminalInstance = await source.BoundTerminalInstance(ct, expectedInstance);
        else if (expectedInstance != null)
            await source.PingInstance(ct, expectedInstance);
        else
            await source.Verify(ct);
        var hostRead = source.Hosts(ct);
        var proxyRead = source.Proxies(ct);
        await Task.WhenAll(hostRead, proxyRead);
        var hosts = await hostRead;
        var proxies = await proxyRead;
        if (terminalInstance != null) await source.BoundTerminalInstance(ct, terminalInstance);
        else if (expectedInstance != null) await source.PingInstance(ct, expectedInstance);
        else await source.Verify(ct);
        if (!Current()) return "选中的节点或 daemon 实例已变化，请重新选择。";
        if (!binding.Matches(TopologyHostBinding.Capture(alias, hosts, proxies))) return changed;

        var host = hosts.Single(item => item.Name == alias);
        if (action == TopologyAction.Prefill)
        {
            if (!binding.Routable) return "主机的跳板或代理配置无效。";
            return await ExecutionWindow.PrefillTopologyHost(source, hosts, proxies, alias)
                ? $"已为执行窗口预填 {alias}" : "已保留当前执行草稿或任务。";
        }
        if (action == TopologyAction.Terminal)
        {
            if (!binding.Routable) return "主机的跳板或代理配置无效。";
            var existing = Panes.Where(pane => pane.IsLocal && pane.Host != null && pane.CanReturn && pane.Source == source &&
                (pane.TopologyRoute is { } previous ? binding.Matches(previous) :
                    binding.Profiles.Length == 1 && binding.Proxies.Length == 0 &&
                    binding.Matches(new TopologyHostBinding([pane.Host], [], true))))
                .MaxBy(pane => pane.LastActive);
            if (existing != null)
            {
                Activate();
                SelectTerminalTab(existing);
                return $"已切换到 {alias} 的现有终端";
            }
            if (!CanOpenNewTerminal()) return "执行已暂停或 daemon 正在刷新，请稍后再试。";
            Activate();
            CreatePane(host, topologyRoute: binding, topologyInstance: terminalInstance);
            return $"已请求打开 {alias} 的终端，请在主窗口查看连接状态。";
        }

        if (batchMode) return "请先退出主机多选，再定位主机。";
        if (inventory is not { } current) return "主机目录正在刷新，请稍后定位。";
        inventory = current with { Hosts = hosts };
        Activate();
        if (remotePage) Page(TerminalPage);
        LocatePaletteHost(host, transient: expectedInstance.HasValue);
        return $"已在侧栏定位 {alias}";
    }
}
