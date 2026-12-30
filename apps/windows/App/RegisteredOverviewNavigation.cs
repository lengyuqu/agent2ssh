using System;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private RegisteredTunnelsWindow? registeredTunnels;
    private const string ChangedOverview = "来源选择、登记服务或对象已变化，请刷新后重新定位。";

    private RegisteredTunnelsWindow TunnelWorkspace()
    {
        if (registeredTunnels is { } current) return current;
        var window = new RegisteredTunnelsWindow(this);
        window.Closed += (_, _) => { if (registeredTunnels == window) registeredTunnels = null; };
        return registeredTunnels = window;
    }

    internal void OpenRegisteredTunnels()
    {
        if (MayOpenServiceTools) TunnelWorkspace().OpenDirect();
    }

    private static bool ReturnTo(Window? origin, Func<bool> current)
    {
        if (origin == null || !current()) return false;
        origin.Activate();
        return true;
    }

    internal async Task<string?> NavigateRegisteredOverview(RegisteredActivitySnapshot snapshot,
        string action, TopologyId? node, Func<bool> current)
    {
        var binding = snapshot.Binding.Target;
        if (RegisteredSettingsSource is not { } source || registeredActivity is not { } origin)
            return ChangedOverview;
        bool Current() => origin == registeredActivity && source == RegisteredSettingsSource &&
            MayOpenServiceTools && current();
        if (!Current()) return ChangedOverview;
        if (registeredNavigating || locatingRegisteredHost) return "请先完成当前登记服务定位。";
        if (action is "hosts" or "credentials")
            return await NavigateRegistered(binding, action == "hosts" ? "connections" : "credentials", "", Current);
        registeredNavigating = true;
        try
        {
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(90));
            var ct = deadline.Token;
            switch (action)
            {
                case "focus":
                case "terminal":
                case "execute":
                    if (node is not { Kind: TopologyKind.Host } host ||
                        snapshot.Connections.Find(host.Key) is not { Route: { } route } row) return ChangedOverview;
                    // Capture the exact pane before the terminal's asynchronous revalidation.
                    if (action != "execute")
                        return await OpenRegisteredTerminal(binding, row.Host, route, action == "focus", Current);
                    return await PaletteWorkspace().OpenOperationAsync(binding, "ssh_exec",
                        JsonSerializer.Serialize(new { host = row.Host.Name }), route, Current);
                case "approvals":
                case "anomalies":
                case "audit":
                    return await PaletteWorkspace().OpenOperationAsync(binding,
                        action == "approvals" ? "ssh_approval_list" : "ssh_audit", "{}", null, Current);
                case "proxy":
                    if (node is not { Kind: TopologyKind.Proxy } proxyId || snapshot.ProxyRead.Value == null)
                        return ChangedOverview;
                    return await ManagementWorkspace().LocateOverviewProxy(source, binding, proxyId,
                        snapshot.ProxyRead.Value, Current);
                case "tunnels":
                    var selection = node is { } id ? RegisteredTunnelScope.Capture(binding, id,
                        snapshot.ForwardRead.Value, snapshot.Rules) : null;
                    if (node != null && selection == null) return ChangedOverview;
                    var live = await source.RefreshRegisteredActivity(snapshot.Binding, ct);
                    if (!Current() || !binding.SameTarget(live.Binding.Target)) return ChangedOverview;
                    if (selection != null && selection.Rules.Any(rule =>
                        !RegisteredOverviewRoute.SameHost(snapshot.Connections, live.Connections, rule.Host)))
                        return ChangedOverview;
                    return TunnelWorkspace().Present(live, selection);
                default:
                    return "没有对应的登记服务操作。";
            }
        }
        catch (Exception error)
        {
            return Current() ? DaemonClient.MonitorFailure(error).Message() : ChangedOverview;
        }
        finally { registeredNavigating = false; }
    }

    internal async Task<string?> OpenRegisteredRule(RegisteredTunnelsWindow origin,
        RegisteredActivitySnapshot snapshot, ForwardRule rule, bool control, Func<bool> current)
    {
        if (registeredNavigating || locatingRegisteredHost || RegisteredSettingsSource is not { } source)
            return ChangedOverview;
        bool Current() => origin == registeredTunnels && source == RegisteredSettingsSource &&
            MayOpenServiceTools && current();
        if (!Current() || snapshot.Connections.Find(rule.Host) is not { Route: { } route }) return ChangedOverview;
        var binding = snapshot.Binding.Target;
        if (control)
        {
            registeredNavigating = true;
            try
            {
                return await PaletteWorkspace().OpenOperationAsync(binding, "ssh_forward_control",
                    JsonSerializer.Serialize(new { id = rule.Id }), route, Current, rule);
            }
            finally { registeredNavigating = false; }
        }
        return await NavigateRegistered(binding, "connections",
            JsonSerializer.Serialize(new { host = rule.Host }), Current, returnWindow: origin, expectedRoute: route);
    }
}

internal sealed partial class RegisteredPaletteWindow
{
    internal Func<bool> CaptureDirectoryOrigin()
    {
        var original = scope;
        var query = input.Text;
        var selected = hostRows.SelectedItem;
        var tool = results.SelectedItem;
        return () => !closed && operation == null && original == scope && query == input.Text &&
            ReferenceEquals(selected, hostRows.SelectedItem) && ReferenceEquals(tool, results.SelectedItem);
    }
}

internal sealed partial class RegisteredManagementWindow
{
    internal async Task<string?> LocateOverviewProxy(DaemonClient source, RegisteredConnectionBinding binding,
        TopologyId node, HostProxy[] original, Func<bool> currentSelection)
    {
        if (closed || Busy || HasDraft || HasUnknown)
            return "登记服务管理有未完成的操作、草稿或结果待核对。";
        return await Run(async () =>
        {
            var target = await Bind(source, binding.Alias, binding);
            if (target.RouteBlock("proxies") is { } block) throw new InvalidOperationException(block);
            var rows = await source.ReadRegisteredProxies(target, lifetime.Token);
            if (closed || !currentSelection() || source != owner.RegisteredSettingsSource ||
                RegisteredOverviewRoute.Proxy(binding, node, original, rows) is not { } chosen)
                throw new DaemonInstanceChangedException();
            SetCurrent(source, target);
            ClearSection();
            section = "proxies";
            PaintProxyRows(source, target, rows, chosen.Id, null);
            status.Text = $"已定位代理「{chosen.Name}」· {chosen.Id}";
            Activate();
        });
    }
}
