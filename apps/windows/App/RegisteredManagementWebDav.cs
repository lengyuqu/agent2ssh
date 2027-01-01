using System;
using System.IO;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed partial class RegisteredManagementWindow
{
    private async Task ShowRegisteredDataset(RegisteredManagementBinding selection)
    {
        if (broker is not { } source || root.XamlRoot is not { } xamlRoot) return;
        var fresh = await source.BindRegisteredManagement(selection.Connection.Alias, lifetime.Token, selection.Connection);
        var route = DaemonClient.BindRegisteredDataset(fresh);
        bool Current() => NavigationCurrent(selection.Connection);
        if (!Current()) return;
        var journal = new DatasetJournal(source.BackupConfigDirectory, selection.Connection.Alias);
        var dialog = new WebDavDatasetDialog(source, route, journal, xamlRoot, Current,
            async () =>
            {
                var updated = await source.BindRegisteredManagement(fresh.Connection.Alias, lifetime.Token, fresh.Connection);
                if (Current()) { current = updated; Paint(); }
            }, lifetime.Token);
        await dialog.Show();
    }

}
