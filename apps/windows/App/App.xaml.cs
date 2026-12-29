using System;
using System.IO;
using Microsoft.UI.Xaml;
using Microsoft.Windows.AppLifecycle;
using Microsoft.Windows.AppNotifications;

namespace Agent2SSHNative;

public partial class App : Application
{
    private Window? window;

    public App()
    {
        UnhandledException += (_, e) => LogStartupError("UnhandledException", e.Exception);
        try
        {
            InitializeComponent();
        }
        catch (Exception ex)
        {
            LogStartupError("InitializeComponent", ex);
            throw;
        }
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        try
        {
            var main = new MainWindow();
            window = main;
            main.LoadApprovalNotifications();
            window.Activate();
            try
            {
                var activation = AppInstance.GetCurrent().GetActivatedEventArgs();
                if (activation.Kind == ExtendedActivationKind.AppNotification && activation.Data is AppNotificationActivatedEventArgs notification)
                    main.HandleNotificationInvocation(notification);
            }
            catch (Exception) { } // Startup still works when the platform has no activation data.
        }
        catch (Exception ex)
        {
            LogStartupError("OnLaunched", ex);
            throw;
        }
    }

    private static void LogStartupError(string stage, Exception? ex)
    {
        try
        {
            var dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Agent2SSH");
            Directory.CreateDirectory(dir);
            var path = Path.Combine(dir, "startup-error.log");
            File.AppendAllText(path, $"[{DateTimeOffset.Now:O}] {stage}\n{ex}\n\n");
        }
        catch (Exception) { }
    }
}
