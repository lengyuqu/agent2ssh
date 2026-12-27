using System;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed partial class IndependentFilesPane
{
    private readonly Button editButton;

    private void UpdateEditButton(bool settled, TerminalFileEntry[] selected)
    {
        bool remote = active.Endpoint.IsRemote;
        editButton.IsEnabled = settled && !activeChange && selected is [{ Regular: true }] &&
            (!remote || window.CurrentDaemon?.SupportsIndependentEditor == true);
        AutomationProperties.SetHelpText(editButton, selected is [{ Kind: "symlink" }]
            ? "链接不能编辑。" : "选择一个普通 UTF-8 文件后编辑。");
        window.UpdateIndependentEditorBinding(this);
    }

    private void EditSelected()
    {
        if (!editButton.IsEnabled || CurrentLocation is not { } location || Selected is not [{ Regular: true } entry])
            return;
        try
        {
            window.OpenEditor(this, new(location, entry, location.Join(entry.Name)));
        }
        catch (Exception ex)
        {
            if (!window.ClosedWindow) status.Text = $"无法编辑 · {SharedCoreModel.ErrorText(ex)}";
        }
    }
}
