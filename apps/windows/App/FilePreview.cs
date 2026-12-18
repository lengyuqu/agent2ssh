using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Agent2SSHNative;

/// <summary>
/// PW06 / F26 read-only file preview. A local file is read in-process; a remote file goes through
/// the terminal's own SFTP attachment (`operation: read`), so previewing never opens a second SSH
/// connection. Nothing here writes: there is no save action and no edit surface.
/// </summary>
public sealed partial class MainWindow
{
    /// <summary>The preview cap the daemon enforces; larger files report metadata instead of text.</summary>
    private const int PreviewLimit = 1024 * 1024;

    private bool previewOpen;

    private void PreviewFile(object sender, RoutedEventArgs e) => _ = PreviewSelection();

    /// <summary>Space opens the preview for the focused list's selection, the way a file browser does.</summary>
    private void PreviewKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Space) return;
        e.Handled = true;
        _ = PreviewSelection();
    }

    private async Task PreviewSelection()
    {
        // The button and the double-click both express "preview this file", so this does not
        // additionally require the panel to be counted as visible — a transfer refresh can
        // leave the panel mid-layout while its selection is still valid.
        if (currentPane is not { } tab || composing) return;
        // The focused list decides which side is previewed, so a local file needs no daemon.
        bool remote = FileRemoteList.SelectedItems.Count == 1 &&
            (FileLocalList.SelectedItems.Count != 1 ||
             ReferenceEquals(FocusManager.GetFocusedElement(Root.XamlRoot), FileRemoteList));
        var list = remote ? FileRemoteList : FileLocalList;
        if (list.SelectedItems.Count != 1 || list.SelectedItem is not TerminalFileEntry entry) return;
        if (!entry.Regular)
        {
            ReportFileStatus(tab, entry.Directory ? "目录不能预览；双击进入" : "只能预览普通文件");
            return;
        }
        var browser = tab.Files.Browser(remote);
        // The listing must exist, but the path box may hold an uncommitted draft; previewing uses
        // the directory the list actually shows, which is the file the row belongs to.
        if (!browser.HasListing) return;
        string path;
        try { path = WindowsTerminalFiles.Join(remote, browser.Path, entry.Name); }
        catch (ArgumentException error) { ReportFileStatus(tab, error.Message); return; }
        if (remote && FileApi(tab) is not { } api)
        {
            ReportFileStatus(tab, "等待 SSH 终端连接");
            return;
        }
        if (remote && !tab.Source.Supports("sftp.terminal.read"))
        {
            ReportFileStatus(tab, "当前 daemon 未声明只读预览能力");
            return;
        }
        ShowPreview(entry.Name, path, remote ? null : "正在读取…");
        try
        {
            if (remote)
            {
                var preview = await FileApi(tab)!.Read(path, PreviewLimit, CancellationToken.None);
                if (closed) return;
                ShowPreview(entry.Name, path, preview.Content, preview.Summary, preview.Truncated || preview.Binary);
            }
            else
            {
                var local = await Task.Run(() => ReadLocalPreview(path));
                if (closed) return;
                ShowPreview(entry.Name, path, local.Content, local.Summary, local.Truncated || local.Binary);
            }
        }
        catch (Exception error)
        {
            if (!closed) ShowPreview(entry.Name, path, null, $"无法预览 · {error.Message}", true);
        }
    }

    /// <summary>
    /// Local read with the same rules as the daemon: bound the size, and refuse to render a file
    /// that is not valid UTF-8 or contains a NUL byte as if it were text.
    /// </summary>
    private static TerminalFilePreview ReadLocalPreview(string path)
    {
        var file = new FileInfo(path);
        long size = file.Length;
        if (size > PreviewLimit) return new(false, size, Truncated: true, Binary: false, Content: null);
        var bytes = File.ReadAllBytes(path);
        if (bytes.Any(b => b == 0)) return new(false, size, Truncated: false, Binary: true, Content: null);
        try
        {
            return new(true, size, Truncated: false, Binary: false,
                Content: new UTF8Encoding(false, throwOnInvalidBytes: true).GetString(bytes));
        }
        catch (DecoderFallbackException)
        {
            return new(false, size, Truncated: false, Binary: true, Content: null);
        }
    }

    /// <summary>Renders the preview layer. A metadata-only result keeps the name and size visible.</summary>
    private void ShowPreview(string name, string path, string? content, string? summary = null, bool metadataOnly = false)
    {
        previewOpen = true;
        FilePreview.Visibility = Visibility.Visible;
        FilePreviewTitle.Text = name;
        ToolTipService.SetToolTip(FilePreviewTitle, path);
        FilePreviewMeta.Text = summary ?? "";
        FilePreviewText.Text = content ?? "";
        FilePreviewText.Visibility = content == null ? Visibility.Collapsed : Visibility.Visible;
        // The preview is read-only, so the metadata note is the only thing shown when there is no text.
        FilePreviewNote.Text = metadataOnly
            ? "仅显示元数据：文件过大或不是 UTF-8 文本。预览不会写入或修改文件。"
            : "只读预览。Esc 或「关闭」返回文件列表。";
        AutomationProperties.SetHelpText(FilePreviewText, content ?? "");
        AutomationProperties.SetHelpText(FilePreviewNote, FilePreviewNote.Text);
        FilePreviewText.Select(0, 0);
        FilePreviewClose.Focus(FocusState.Programmatic);
    }

    private void ClosePreview(object sender, RoutedEventArgs e) => CloseFilePreview();

    /// <summary>Esc closes the preview before it reaches the terminal, then focus returns to the list.</summary>
    private bool PreviewKeyEscape()
    {
        if (!previewOpen) return false;
        CloseFilePreview();
        return true;
    }

    private void CloseFilePreview()
    {
        if (!previewOpen) return;
        previewOpen = false;
        FilePreview.Visibility = Visibility.Collapsed;
        FilePreviewText.Text = "";
        if (!remotePage && currentPane is { } tab && FilesVisible(tab))
        {
            // Return to the row that was being looked at, not the top of the list.
            var list = FileRemoteList.SelectedItems.Count == 1 ? FileRemoteList : FileLocalList;
            list.Focus(FocusState.Programmatic);
        }
        else FocusTerminal();
    }
}
