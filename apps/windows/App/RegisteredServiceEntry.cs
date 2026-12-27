using System;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private RegisteredConnectionsWindow? registeredConnections;
    private RegisteredKeysWindow? registeredKeys;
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

    private void OpenRegisteredConnections()
    {
        if (MayOpenServiceTools) ConnectionsWindow().Activate();
    }

    private void OpenRegisteredKeys()
    {
        if (!MayOpenServiceTools) return;
        if (registeredKeys == null)
        {
            var window = new RegisteredKeysWindow(this, LocateRegisteredKeyHost);
            window.Closed += (_, _) =>
            {
                if (ReferenceEquals(registeredKeys, window)) registeredKeys = null;
            };
            registeredKeys = window;
        }
        registeredKeys.Activate();
    }

    // Follow the originating service binding, never a local host with the same alias.
    private async Task<string?> LocateRegisteredKeyHost(DaemonClient source, string alias, string revision,
        Guid localId, Guid peerId, HostEntry host, Func<bool> current)
    {
        const string stale = "登记服务或密钥引用已变化，请刷新后重新选择。";
        var keys = registeredKeys;
        bool StillCurrent() => MayOpenServiceTools && keys != null && keys == registeredKeys &&
            source == RegisteredSettingsSource && current();
        if (!StillCurrent()) return stale;
        if (locatingRegisteredHost || registeredConnections?.Busy == true)
            return "登记服务连接窗口有操作进行中，请完成后再定位。";

        locatingRegisteredHost = true;
        try
        {
            var target = ConnectionsWindow();
            bool Valid() => StillCurrent() && target == registeredConnections;
            var failure = await target.LocateAsync(source, alias, revision, localId, peerId, host, Valid);
            if (!Valid()) return stale;
            if (failure != null) return failure;
            target.Activate();
            return null;
        }
        finally { locatingRegisteredHost = false; }
    }

    private void OpenRegisteredConnectionsClick(object sender, RoutedEventArgs e) => OpenRegisteredConnections();
    private void OpenRegisteredKeysClick(object sender, RoutedEventArgs e) => OpenRegisteredKeys();
    private void OpenWebDavQuickSyncClick(object sender, RoutedEventArgs e)
    {
        // Start confirmation after the navigation flyout has relinquished focus.
        DispatcherQueue.TryEnqueue(() =>
        {
            if (MayOpenServiceTools) OpenWebDavQuickSync();
        });
    }
}
