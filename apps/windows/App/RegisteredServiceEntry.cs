using System;
using System.IO;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private RegisteredConnectionsWindow? registeredConnections;
    private RegisteredKeysWindow? registeredKeys;
    private RegisteredActivityWindow? registeredActivity;
    private bool locatingRegisteredHost;

    private bool MayOpenServiceTools => !closed && !exiting && !closeDialog && !closeFlowRunning &&
        !editDialogOpen && gateDialog == null;

    private RegisteredConnectionsWindow ConnectionsWindow()
    {
        if (registeredConnections is { } existing) return existing;
        var window = new RegisteredConnectionsWindow(this);
        window.Closed += (_, _) =>
        {
            if (ReferenceEquals(registeredConnections, window)) registeredConnections = null;
        };
        registeredConnections = window;
        return window;
    }

    internal void OpenRegisteredConnections()
    {
        if (MayOpenServiceTools) ConnectionsWindow().Activate();
    }

    internal string RegisteredRegistryDirectory => RegisteredBroker?.BackupConfigDirectory ??
        Environment.GetEnvironmentVariable("AGENT2SSH_CONFIG_DIR") ??
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".agent2ssh");

    internal Task RefreshRegisteredHubBroker() => RegisteredBroker == null && MayOpenServiceTools
        ? DiscoverHosts() : Task.CompletedTask;

    internal void ShowRegisteredHub() => ShowServices(this, new RoutedEventArgs());

    internal async Task<string?> OpenRegisteredConnectionsForAlias(string alias, string registryRevision)
    {
        if (!MayOpenServiceTools || RegisteredSettingsSource == null)
            return "请先连接本机服务。";
        var window = ConnectionsWindow();
        var browse = window.BrowseService(alias, registryRevision);
        window.Activate();
        return await browse;
    }

    internal void OpenRegisteredKeys()
    {
        if (MayOpenServiceTools) KeysWorkspace().Activate();
    }

    private RegisteredKeysWindow KeysWorkspace()
    {
        if (registeredKeys == null)
        {
            var window = new RegisteredKeysWindow(this, LocateRegisteredKeyHost);
            window.Closed += (_, _) =>
            {
                if (ReferenceEquals(registeredKeys, window)) registeredKeys = null;
            };
            registeredKeys = window;
        }
        return registeredKeys;
    }

    internal void OpenRegisteredActivity()
    {
        if (MayOpenServiceTools) ActivityWorkspace().Activate();
    }

    private RegisteredActivityWindow ActivityWorkspace()
    {
        if (registeredActivity == null)
        {
            var window = new RegisteredActivityWindow(this, LocateRegisteredActivityHost);
            window.Closed += (_, _) =>
            {
                if (ReferenceEquals(registeredActivity, window)) registeredActivity = null;
            };
            registeredActivity = window;
        }
        return registeredActivity;
    }

    private Task<string?> LocateRegisteredKeyHost(DaemonClient source, string alias, string revision,
        Guid localId, Guid peerId, HostEntry host, Func<bool> current) =>
        LocateRegisteredHost(registeredKeys, source, alias, revision, localId, peerId, host, current);

    private Task<string?> LocateRegisteredActivityHost(DaemonClient source, string alias, string revision,
        Guid localId, Guid peerId, HostEntry host, Func<bool> current) =>
        LocateRegisteredHost(registeredActivity, source, alias, revision, localId, peerId, host, current);

    // Keep the originating window and the bound peer together across both remote reads.
    private async Task<string?> LocateRegisteredHost(Window? origin, DaemonClient source, string alias, string revision,
        Guid localId, Guid peerId, HostEntry host, Func<bool> current)
    {
        const string stale = "登记服务、来源窗口或目标主机已变化，请刷新后重新选择。";
        bool StillCurrent() => MayOpenServiceTools && origin != null &&
            (ReferenceEquals(origin, registeredKeys) || ReferenceEquals(origin, registeredActivity)) &&
            source == RegisteredSettingsSource && current();
        if (!StillCurrent()) return stale;
        if (registeredNavigating || locatingRegisteredHost || registeredConnections?.Busy == true)
            return "登记服务连接窗口有操作进行中，请完成后再定位。";

        locatingRegisteredHost = true;
        try
        {
            var target = ConnectionsWindow();
            bool Valid() => StillCurrent() && target == registeredConnections;
            var failure = await target.LocateAsync(source, alias, revision, localId, peerId, host, Valid,
                () => ReturnTo(origin, Valid));
            if (!Valid()) return stale;
            if (failure != null) return failure;
            target.Activate();
            return null;
        }
        finally { locatingRegisteredHost = false; }
    }

    private void OpenRegisteredConnectionsClick(object sender, RoutedEventArgs e) => OpenRegisteredConnections();
    private void OpenRegisteredKeysClick(object sender, RoutedEventArgs e) => OpenRegisteredKeys();
    private void OpenRegisteredActivityClick(object sender, RoutedEventArgs e) => OpenRegisteredActivity();
    private void OpenWebDavQuickSyncClick(object sender, RoutedEventArgs e)
    {
        // Start confirmation after the navigation flyout has relinquished focus.
        DispatcherQueue.TryEnqueue(() =>
        {
            if (MayOpenServiceTools) OpenWebDavQuickSync();
        });
    }
}
