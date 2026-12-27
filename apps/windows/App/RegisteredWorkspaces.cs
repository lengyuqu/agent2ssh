using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private RegisteredPaletteWindow? registeredPalette;
    private RegisteredFilesWindow? registeredFiles;
    private RegisteredManagementWindow? registeredManagement;
    private bool registeredNavigating;

    private RegisteredPaletteWindow PaletteWorkspace()
    {
        if (registeredPalette is { } existing) return existing;
        RegisteredPaletteWindow? window = null;
        window = new RegisteredPaletteWindow(this, (target, tool, args) =>
            NavigateRegistered(target, tool, args, () => window == registeredPalette && window?.NavigationCurrent(target) == true, window));
        window.Closed += (_, _) => { if (window == registeredPalette) registeredPalette = null; };
        return registeredPalette = window;
    }

    private RegisteredManagementWindow ManagementWorkspace()
    {
        if (registeredManagement is { } existing) return existing;
        RegisteredManagementWindow? window = null;
        window = new RegisteredManagementWindow(this, (target, tool, args) =>
            NavigateRegistered(target, tool, args, () => window == registeredManagement && window?.NavigationCurrent(target) == true));
        window.Closed += (_, _) => { if (window == registeredManagement) registeredManagement = null; };
        return registeredManagement = window;
    }

    private RegisteredFilesWindow FilesWorkspace()
    {
        if (registeredFiles is { } existing) return existing;
        var window = new RegisteredFilesWindow(this);
        window.Closed += (_, _) => { if (window == registeredFiles) registeredFiles = null; };
        return registeredFiles = window;
    }

    private async void OpenRegisteredPalette()
    {
        if (!MayOpenServiceTools) return;
        bool first = registeredPalette == null;
        var window = PaletteWorkspace();
        window.Activate();
        if (first) await window.OpenAsync();
    }
    private void OpenRegisteredManagement() { if (MayOpenServiceTools) ManagementWorkspace().Activate(); }
    private void OpenRegisteredFiles() { if (MayOpenServiceTools) FilesWorkspace().Activate(); }
    private void OpenRegisteredPaletteClick(object sender, RoutedEventArgs e) => OpenRegisteredPalette();
    private void OpenRegisteredManagementClick(object sender, RoutedEventArgs e) => OpenRegisteredManagement();
    private void OpenRegisteredFilesClick(object sender, RoutedEventArgs e) => OpenRegisteredFiles();

    private void CloseServiceWorkspaces()
    {
        registeredPalette?.ForceClose();
        registeredManagement?.ForceClose();
        if (registeredFiles != null) registeredFiles.ForceClose();
        else RegisteredFilesWindow.StopQueue(this);
    }

    private async Task<string?> NavigateRegistered(RegisteredConnectionBinding target, string tool, string arguments,
        Func<bool> callerCurrent, RegisteredPaletteWindow? originatingPalette = null)
    {
        const string stale = "登记服务或来源选择已变化，请刷新后重试。";
        if (registeredNavigating || locatingRegisteredHost) return "正在定位另一项登记服务操作，请稍后重试。";
        if (RegisteredSettingsSource is not { } source || !target.Local.InstanceId.HasValue ||
            !target.Peer.InstanceId.HasValue) return stale;
        bool Current() => MayOpenServiceTools && source == RegisteredSettingsSource && callerCurrent();
        if (!Current()) return stale;

        registeredNavigating = true;
        try
        {
            using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(115));
            var ct = deadline.Token;
            var fresh = await source.ReadRegisteredConnections(target.Alias, ct, target.Registry.Revision,
                target.Local.InstanceId, target.Peer.InstanceId, includeDirectory: true);
            if (!Current() || !target.SameTarget(fresh.Binding)) return stale;
            var bound = fresh.Binding;
            switch (tool)
            {
                case "connections":
                case "ssh_list_hosts":
                case "ssh_connection_status":
                case "ssh_connect":
                case "ssh_disconnect":
                    string host = tool == "connections" ? RegisteredLink.Field(arguments, "host") : arguments;
                    if (originatingPalette != null && host.Length != 0 &&
                        (fresh.Find(host)?.Route is not { } route || !originatingPalette.NavigationRouteCurrent(target, host, route)))
                        return "所选 SSH 主机路由已变化，请从命令面板重新选择。";
                    return ConnectionsWindow().ShowDirectory(source, fresh, tool, host);
                case "keys":
                    return await KeysWorkspace().ShowInventory(source, bound,
                        RegisteredLink.Field(arguments, "name"), Current, ct);
                case "snapshots":
                case "recordings":
                    return await SettingsWorkspace().ShowSection(source, bound, tool == "recordings",
                        RegisteredLink.Field(arguments, "id"), Current, ct);
                case "activity":
                    return await ActivityWorkspace().ShowService(source, bound, Current, ct);
                case "containers":
                    return await ShowRegisteredContainers(source, bound, Current, ct);
                case "palette":
                    return await PaletteWorkspace().OpenAsync(bound, arguments);
                case "ssh_sftp_ls":
                case "ssh_sftp_upload":
                case "ssh_sftp_download":
                    var requested = RegisteredFilesPrefill.Parse(tool, arguments);
                    var expected = requested.Host == null ? null : fresh.Find(requested.Host)?.Route;
                    if (requested.Host != null && (expected == null ||
                        originatingPalette != null && !originatingPalette.NavigationRouteCurrent(target, requested.Host, expected)))
                        return "文件目标路由已变化，请重新选择。";
                    return await FilesWorkspace().OpenAsync(bound, tool, arguments, expected, Current);
                case "management":
                case "proxies":
                case "policies":
                case "resident":
                case "local_exec":
                case "webdav":
                case "webdav-push":
                    return await ManagementWorkspace().OpenAsync(bound, tool, arguments);
                default:
                    return "未找到此登记服务入口。";
            }
        }
        catch (Exception error)
        {
            return Current() ? DaemonClient.MonitorFailure(error).Message() : stale;
        }
        finally { registeredNavigating = false; }
    }

    private async Task<string?> ShowRegisteredContainers(DaemonClient source, RegisteredConnectionBinding target,
        Func<bool> current, CancellationToken ct)
    {
        if (containerStarting || containerRegistryLoading) return "容器窗口仍在处理操作。";
        var generation = containerRead;
        var service = await source.BindContainerService(target.Alias, target.Registry.Revision, ct);
        if (!current() || generation != containerRead || containerStarting || containerRegistryLoading ||
            !target.Matches(service.Alias, service.Revision, service.Local.InstanceId, service.Remote.InstanceId))
            return "容器目标已变化，请重试。";
        if (!service.CanDiscover) return "此登记服务无法读取容器。";
        var options = target.Registry.Entries.Select(entry => new ContainerServiceChoice(entry.Alias))
            .Prepend(LocalContainerService).ToArray();
        ClearContainerDiscovery();
        containerUiLoading = true;
        try
        {
            containerRegistry = target.Registry;
            containerRegistryNotice = null;
            ContainerServiceTarget.ItemsSource = options;
            ContainerServiceTarget.SelectedItem = options.Single(entry => entry.Alias == target.Alias);
            linkedContainerService = service;
        }
        finally { containerUiLoading = false; }
        Activate();
        ShowContainers();
        return null;
    }
}
