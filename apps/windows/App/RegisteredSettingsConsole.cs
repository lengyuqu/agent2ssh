using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private RegisteredSettingsWindow? registeredSettingsWindow;

    internal bool RegisteredSettingsBusy => registeredSettingsWindow?.Busy == true;
    internal bool RegisteredSettingsUnknown => registeredSettingsWindow?.HasUnknown == true;
    // A pending owner exit disables actions, but does not replace the broker.
    // Keep the identity available for existing read-only views and receipt checks.
    internal DaemonClient? RegisteredBroker =>
        !closed && !exiting && client is { Endpoint.IsLoopback: true } local ? local : null;
    internal DaemonClient? RegisteredSettingsSource => closeDialog ? null : RegisteredBroker;

    internal void OpenRegisteredSettings()
    {
        if (closed || exiting || closeDialog) return;
        SettingsWorkspace().Activate();
    }

    private RegisteredSettingsWindow SettingsWorkspace()
    {
        if (registeredSettingsWindow == null)
        {
            var window = new RegisteredSettingsWindow(this);
            window.Closed += (_, _) => { if (registeredSettingsWindow == window) registeredSettingsWindow = null; };
            registeredSettingsWindow = window;
        }
        return registeredSettingsWindow;
    }

    internal void CloseRegisteredSettingsForExit() => registeredSettingsWindow?.ForceClose();

    internal void OpenRegisteredSettingsClick(object sender, RoutedEventArgs e) => OpenRegisteredSettings();
}
