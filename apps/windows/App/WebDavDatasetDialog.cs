using System;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed class WebDavDatasetDialog
{
    private readonly WebDavDatasetPanel panel;
    private readonly CancellationToken hostToken;
    private readonly Func<bool> current;
    private readonly ContentDialog dialog;

    internal WebDavDatasetDialog(DaemonClient client, DatasetRoute route, DatasetJournal journal,
        XamlRoot root, Func<bool> current, Func<Task> refreshLocal, CancellationToken ct,
        AutoBackupProfile? automatic = null, Action? onAutoBackupChanged = null)
    {
        this.current = current;
        hostToken = ct;
        panel = new WebDavDatasetPanel(client, route, journal, current, refreshLocal, ct, automatic, onAutoBackupChanged);

        var scroll = new ScrollViewer
        {
            MaxHeight = 640,
            HorizontalScrollMode = ScrollMode.Disabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Padding = new Thickness(0, 0, 10, 0),
            Content = panel.Root
        };

        dialog = new ContentDialog
        {
            Title = $"WebDAV V2 · {route.Label}",
            XamlRoot = root,
            CloseButtonText = "关闭",
            Content = scroll
        };
        dialog.Resources["ContentDialogMaxWidth"] = 720.0;
        dialog.Resources["ContentDialogMinWidth"] = 560.0;
        AutomationProperties.SetAutomationId(dialog, "WebDavV2Dialog");

        dialog.Closing += (_, args) =>
        {
            if (!Current) return;
            args.Cancel = panel.IsBusy || panel.HasUnsavedDraft;
            if (panel.HasUnsavedDraft && !panel.IsBusy) panel.ShowDraftCloseWarning();
        };
        dialog.Closed += (_, _) => panel.CancelAndDispose();
        dialog.Opened += async (_, _) => await panel.LoadAsync(preserveDraft: false);
    }

    private bool Current => !hostToken.IsCancellationRequested && current();

    internal async Task Show()
    {
        try
        {
            var queue = dialog.DispatcherQueue;
            using var cancellation = hostToken.Register(() => queue.TryEnqueue(() =>
            {
                if (dialog.IsLoaded) dialog.Hide();
            }));
            await dialog.ShowThemedAsync();
        }
        finally
        {
            panel.CancelAndDispose();
        }
    }
}
