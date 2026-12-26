using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public partial class App : Application
{
    private Window? window;

    public App() => InitializeComponent();

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var main = new MainWindow();
        window = main;
        main.LoadApprovalNotifications();
        window.Activate();
    }
}
