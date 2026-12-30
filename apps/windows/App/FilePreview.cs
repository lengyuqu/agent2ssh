using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.UI;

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
    private const string PreviewInstructions = "只读预览。Esc 或「关闭」返回文件列表。";

    private bool previewOpen;
    private ListView? previewList;
    private CancellationTokenSource? previewRequest;
    private FilePreviewDocument? previewDocument;
    private PreviewSpan[] previewSpans = [];
    private int previewPaintVersion;
    private FilePreviewColors previewColors = new(TerminalPalette.Dark);

    internal void PreviewFile(object sender, RoutedEventArgs e) => _ = PreviewSelection();

    /// <summary>Space opens the preview for the focused list's selection, the way a file browser does.</summary>
    internal void PreviewKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Space) return;
        e.Handled = true;
        _ = PreviewSelection(sender as ListView);
    }

    private async Task PreviewSelection(ListView? requested = null)
    {
        if (currentPane is not { } tab || !FilesVisible(tab) || composing) return;
        bool preferRemote = FileRemoteList.SelectedItems.Count == 1 &&
            (FileLocalList.SelectedItems.Count != 1 || tab.Files.LastSelectionRemote);
        var list = requested ?? (preferRemote ? FileRemoteList : FileLocalList);
        bool remote = ReferenceEquals(list, FileRemoteList);
        if (list.SelectedItems.Count != 1 || list.SelectedItem is not TerminalFileEntry entry) return;
        if (!entry.Regular)
        {
            ReportFileStatus(tab, entry.Directory ? "目录不能预览；双击进入" : "只能预览普通文件");
            return;
        }
        var browser = tab.Files.Browser(remote);
        // The listing must exist, but the path box may hold an uncommitted draft; previewing uses
        // the directory the list actually shows, which is the file the row belongs to.
        if (!browser.HasListing || (tab.IsShell && !browser.Settled)) return;
        string path;
        try { path = WindowsTerminalFiles.Join(remote, browser.Path, entry.Name); }
        catch (ArgumentException error) { ReportFileStatus(tab, error.Message); return; }
        var api = remote ? FileApi(tab) : null;
        var binding = remote ? CurrentFileBinding(tab) : null;
        if (remote && (api == null || binding == null))
        {
            ReportFileStatus(tab, "等待 SSH 终端连接");
            return;
        }
        if (remote && !tab.Source.Supports("sftp.terminal.read"))
        {
            ReportFileStatus(tab, "当前 daemon 未声明只读预览能力");
            return;
        }
        previewRequest?.Cancel();
        CloseAdvancedSftp(false);
        using var request = new CancellationTokenSource();
        previewRequest = request;
        previewList = list;
        long revision = filePanelRevision;
        string directory = browser.Path;
        bool Current() => ReferenceEquals(previewRequest, request) && !request.IsCancellationRequested &&
            FilesVisible(tab) && filePanelRevision == revision && list.SelectedItem is TerminalFileEntry selected &&
            selected.Name == entry.Name && browser.Path == directory && browser.Entries.Contains(entry) &&
            (!tab.IsShell || browser.Settled) &&
            (!remote || CurrentFileBinding(tab) is { } current && binding!.Matches(current));
        previewOpen = true;
        FilePreview.Visibility = Visibility.Visible;
        FilePreviewTitle.Text = entry.Name;
        ToolTipService.SetToolTip(FilePreviewTitle, path);
        try
        {
            SetPreviewResult("正在读取…", null, null, PreviewInstructions);
            FilePreviewClose.Focus(FocusState.Programmatic);
            var result = remote ? await api!.Read(path, PreviewLimit, request.Token)
                : await Task.Run(() => ReadLocalPreview(path, request.Token), request.Token);
            if (!Current()) return;
            var language = FilePreviewSyntax.Detect(entry.Name);
            if (result.Content is not { } content || result.Truncated || result.Binary)
            {
                var note = result.Truncated ? "文件超过 1 MiB，只显示元数据。"
                    : result.Binary ? "二进制或无效 UTF-8，只显示元数据。" : "无法读取文件文本。";
                SetPreviewResult(result.Summary, null, null, note);
                return;
            }
            var document = await Task.Run(() => new FilePreviewDocument(content), request.Token);
            if (!Current()) return;
            SetPreviewResult($"{result.Summary} · UTF-8 · {FilePreviewSyntax.Label(language)}", document, language,
                PreviewInstructions);
            if (language == PreviewLanguage.Plain) return;
            var spans = await Task.Run(() => FilePreviewSyntax.Highlight(document.LexText(), language, request.Token),
                request.Token);
            if (!Current()) return;
            previewSpans = spans;
            RefreshPreviewColors();
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested) { }
        catch (Exception error)
        {
            if (Current() && previewDocument == null)
                SetPreviewResult($"无法预览 · {error.Message}", null, null, "");
            else if (Current()) FilePreviewNote.Text = $"只读预览 · 无法着色 · {error.Message}";
        }
        finally
        {
            if (ReferenceEquals(previewRequest, request))
            {
                if (!Current()) CloseFilePreview(restoreFocus: false);
                else previewRequest = null;
            }
        }
    }

    /// <summary>
    /// Local read with the same rules as the daemon: bound the size, and refuse to render a file
    /// that is not valid UTF-8 or contains a NUL byte as if it were text.
    /// </summary>
    private static TerminalFilePreview ReadLocalPreview(string path, CancellationToken ct)
    {
        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        long size = file.Length;
        if (size > PreviewLimit) return new(false, size, Truncated: true, Binary: false, Content: null);
        var buffer = new byte[PreviewLimit + 1];
        int read = file.ReadAtLeast(buffer, buffer.Length, false);
        ct.ThrowIfCancellationRequested();
        if (read > PreviewLimit) return new(false, file.Length, Truncated: true, Binary: false, Content: null);
        var bytes = buffer.AsSpan(0, read);
        if (bytes.Contains((byte)0)) return new(false, read, Truncated: false, Binary: true, Content: null);
        try
        {
            return new(true, read, Truncated: false, Binary: false,
                Content: new UTF8Encoding(false, throwOnInvalidBytes: true).GetString(bytes));
        }
        catch (DecoderFallbackException)
        {
            return new(false, read, Truncated: false, Binary: true, Content: null);
        }
    }

    /// <summary>Renders the preview layer. A metadata-only result keeps the name and size visible.</summary>
    // WinUI also rejects programmatic RichEdit writes while IsReadOnly is set.
    // Only mutate synchronously on the UI thread. Never yield with editing enabled.
    private void UpdatePreviewDocument(Action<RichEditTextDocument> update)
    {
        var editor = FilePreviewText.Document;
        FilePreviewText.IsReadOnly = false;
        try
        {
            editor.BatchDisplayUpdates();
            try { update(editor); }
            finally { editor.ApplyDisplayUpdates(); }
        }
        finally { FilePreviewText.IsReadOnly = true; }
    }

    private void SetPreviewResult(string summary, FilePreviewDocument? document, PreviewLanguage? language, string note)
    {
        ResetPreviewFind(clearField: true);
        CancelPreviewCopy();
        previewPaintVersion++;
        previewSpans = [];
        previewDocument = document;
        FilePreviewMeta.Text = summary;
        FilePreviewNote.Text = note;
        AutomationProperties.SetHelpText(FilePreviewMeta, summary);
        AutomationProperties.SetHelpText(FilePreviewText, language is { } grammar ? FilePreviewSyntax.Label(grammar) : "");
        UpdatePreviewDocument(editor =>
        {
            editor.SetText(TextSetOptions.None, document?.Display ?? "");
            editor.Selection.SetRange(0, 0);
        });
        FilePreviewText.Visibility = document == null ? Visibility.Collapsed : Visibility.Visible;
        RefreshPreviewColors();
        // RichEdit can reapply its native theme after the first SetText/Visible pass.
        // A plain document has no later syntax pass to repair the default ink.
        if (document != null) QueuePreviewColors();
        FilePreviewFind.IsEnabled = FilePreviewWrap.IsEnabled = document != null;
    }

    private CancellationTokenSource? previewCopyRequest;

    private void CancelPreviewCopy()
    {
        previewCopyRequest?.Cancel();
        previewCopyRequest = null;
    }

    internal async void CopyPreviewSelection(object sender, TextControlCopyingToClipboardEventArgs e)
    {
        e.Handled = true;
        if (previewDocument is not { } document) return;
        var selection = FilePreviewText.Document.Selection;
        if (selection.StartPosition == selection.EndPosition) return;
        CancelPreviewCopy();
        // Even when the file is from a registered remote daemon, clipboard rules belong to
        // this machine. The window's local discovery client owns those rules.
        if (client is not { } source || !source.Endpoint.IsLoopback || !source.Supports("redact.clipboard"))
        {
            FilePreviewNote.Text = "本地 daemon 的复制脱敏不可用，剪贴板保持不变。";
            return;
        }
        string text = document.OriginalRange(selection.StartPosition, selection.EndPosition);
        uint sequence = GetClipboardSequenceNumber();
        using var request = new CancellationTokenSource();
        previewCopyRequest = request;
        bool Current() => !closed && !exiting && active && previewOpen && document == previewDocument &&
            ReferenceEquals(client, source) && ReferenceEquals(previewCopyRequest, request);
        try
        {
            FilePreviewNote.Text = "正在按复制脱敏规则处理选区…";
            string? redacted = (await source.RedactClipboard(text, request.Token)).Redacted;
            if (!Current()) return;
            if (redacted == null)
            {
                FilePreviewNote.Text = "选区脱敏失败，剪贴板保持不变。";
                return;
            }
            bool copied = await PublishClipboardText(redacted, Current, sequence) != null;
            if (Current()) FilePreviewNote.Text = copied ? PreviewInstructions : "剪贴板暂不可用，请稍后重新复制。";
        }
        catch (Exception)
        {
            if (Current()) FilePreviewNote.Text = "选区脱敏失败，剪贴板保持不变。";
        }
        finally
        {
            if (ReferenceEquals(previewCopyRequest, request)) previewCopyRequest = null;
        }
    }

    internal void QueuePreviewColors()
    {
        if (!previewOpen || previewDocument is not { } document) return;
        // RichEdit applies theme foreground changes after the XAML theme notification. Paint
        // token runs after that pass, without reloading the document or moving the selection.
        int version = ++previewPaintVersion;
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (!closed && version == previewPaintVersion && ReferenceEquals(document, previewDocument))
                RefreshPreviewColors();
        });
    }

    private void RefreshPreviewColors()
    {
        if (!previewOpen || previewDocument is not { } document) return;
        _ = PaintPreviewColors(document, previewSpans, ++previewPaintVersion);
    }

    private async Task PaintPreviewColors(FilePreviewDocument document, PreviewSpan[] spans, int version)
    {
        bool Current() => !closed && version == previewPaintVersion && ReferenceEquals(document, previewDocument);
        try
        {
            previewColors = new FilePreviewColors(UiTheme.ActiveTerminalPalette);
            bool systemContrast = Microsoft.UI.System.ThemeSettings.CreateForWindowId(AppWindow.Id).HighContrast;
            var system = systemContrast ? new Windows.UI.ViewManagement.UISettings() : null;
            var ink = system?.UIElementColor(Windows.UI.ViewManagement.UIElementType.WindowText) ?? previewColors.Text.ToWinColor();
            var paper = system?.UIElementColor(Windows.UI.ViewManagement.UIElementType.Window) ?? Renderer.TerminalBackground;
            FilePreviewText.Foreground = new SolidColorBrush(ink);
            FilePreviewText.Background = new SolidColorBrush(paper);
            UpdatePreviewDocument(editor =>
            {
                var all = editor.GetRange(0, document.Display.Length).CharacterFormat;
                all.ForegroundColor = ink;
                all.BackgroundColor = paper;
                previousMatchBackground = paper;
                if (indicatedMatch is { } match) PaintMatch(editor, match, system);
            });
            if (systemContrast) return;
            // A newer palette, replacement document or close supersedes this pass at any yield.
            for (int offset = 0; offset < spans.Length && Current(); offset += 256)
            {
                UpdatePreviewDocument(editor =>
                {
                    var range = editor.GetRange(0, 0);
                    for (int index = offset; index < Math.Min(offset + 256, spans.Length); index++)
                    {
                        var span = spans[index];
                        range.SetRange(span.Start, span.Start + span.Length);
                        range.CharacterFormat.ForegroundColor = previewColors[span.Token].ToWinColor();
                    }
                });
                if (offset + 256 < spans.Length) await Task.Yield();
            }
        }
        catch (Exception error)
        {
            if (Current()) FilePreviewNote.Text = $"只读预览 · 无法着色 · {error.Message}";
        }
    }

    internal void ClosePreview(object sender, RoutedEventArgs e) => CloseFilePreview();

    private void CloseFilePreview(bool restoreFocus = true)
    {
        if (!previewOpen) return;
        previewOpen = false;
        previewRequest?.Cancel();
        previewRequest = null;
        ResetPreviewFind(clearField: true);
        CancelPreviewCopy();
        FilePreview.Visibility = Visibility.Collapsed;
        UpdatePreviewDocument(editor => editor.SetText(TextSetOptions.None, ""));
        previewDocument = null;
        previewSpans = [];
        previewPaintVersion++;
        var list = previewList;
        previewList = null;
        if (!restoreFocus) return;
        if (list != null && currentPane is { } tab && FilesVisible(tab)) list.Focus(FocusState.Programmatic);
        else FocusTerminal();
    }
}
