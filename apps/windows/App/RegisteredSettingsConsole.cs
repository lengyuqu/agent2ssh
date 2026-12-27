using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private RegisteredSettingsWindow? registeredSettingsWindow;

    internal bool RegisteredSettingsBusy => registeredSettingsWindow?.Busy == true;
    internal bool RegisteredSettingsUnknown => registeredSettingsWindow?.HasUnknown == true;
    internal DaemonClient? RegisteredSettingsSource =>
        !closed && !exiting && !closeDialog && client is { Endpoint.IsLoopback: true } local ? local : null;

    internal void OpenRegisteredSettings()
    {
        if (closed || exiting || closeDialog) return;
        if (registeredSettingsWindow == null)
        {
            var window = new RegisteredSettingsWindow(this);
            window.Closed += (_, _) => { if (registeredSettingsWindow == window) registeredSettingsWindow = null; };
            registeredSettingsWindow = window;
        }
        registeredSettingsWindow.Activate();
    }

    internal void CloseRegisteredSettingsForExit() => registeredSettingsWindow?.ForceClose();

    private void OpenRegisteredSettingsClick(object sender, RoutedEventArgs e) => OpenRegisteredSettings();
}
