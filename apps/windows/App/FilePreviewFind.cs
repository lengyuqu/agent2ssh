using System;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Windows.UI;
using Windows.UI.ViewManagement;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private CancellationTokenSource? previewFindRequest;
    private FilePreviewMatches previewMatches = new([]);
    private string? previewQuery;
    private bool previewFindComposing;
    private PreviewMatch? indicatedMatch;
    private Color previousMatchBackground;

    private bool PreviewOwnsKeyboard()
    {
        if (!previewOpen) return false;
        for (var element = FocusManager.GetFocusedElement(FilePreview.XamlRoot) as DependencyObject;
             element != null; element = VisualTreeHelper.GetParent(element))
        {
            if (ReferenceEquals(element, FilePreview)) return true;
        }
        return false;
    }

    private bool HandlePreviewKey(VirtualKey key, bool ctrl, bool shift, bool alt)
    {
        if (alt) return false;
        if (ctrl && !shift && key == VirtualKey.F && previewDocument != null)
        {
            OpenPreviewFind();
            return true;
        }
        if (!ctrl && !shift && key == VirtualKey.Escape)
        {
            if (FilePreviewFindBar.Visibility == Visibility.Visible) ResetPreviewFind(restoreFocus: true);
            else CloseFilePreview();
            return true;
        }
        if (!ctrl && key == VirtualKey.Enter && FilePreviewFindField.FocusState != FocusState.Unfocused)
        {
            MovePreviewMatch(forward: !shift);
            return true;
        }
        return false;
    }

    internal void ClickPreviewFind(object sender, RoutedEventArgs e) => OpenPreviewFind();

    private void OpenPreviewFind()
    {
        if (previewDocument == null) return;
        FilePreviewFindBar.Visibility = Visibility.Visible;
        FilePreviewFindField.Focus(FocusState.Programmatic);
        FilePreviewFindField.SelectAll();
        _ = SearchPreview();
    }

    internal void ClosePreviewFind(object sender, RoutedEventArgs e) => ResetPreviewFind(restoreFocus: true);
    internal void PreviousPreviewMatch(object sender, RoutedEventArgs e) => MovePreviewMatch(forward: false);
    internal void NextPreviewMatch(object sender, RoutedEventArgs e) => MovePreviewMatch(forward: true);
    internal void PreviewQueryChanged(object sender, TextChangedEventArgs e) => _ = SearchPreview();

    internal void PreviewQueryCompositionStarted(TextBox sender, TextCompositionStartedEventArgs args)
    {
        previewFindComposing = true;
        ClearPreviewMatches();
    }

    internal void PreviewQueryCompositionEnded(TextBox sender, TextCompositionEndedEventArgs args)
    {
        previewFindComposing = false;
        _ = SearchPreview();
    }

    internal void PreviewQueryLostFocus(object sender, RoutedEventArgs e)
    {
        if (!previewFindComposing) return;
        previewFindComposing = false;
        _ = SearchPreview();
    }

    private void ClearPreviewMatches()
    {
        previewFindRequest?.Cancel();
        previewFindRequest = null;
        previewQuery = null;
        previewMatches = new([]);
        IndicatePreviewMatch(null);
        PaintPreviewMatches();
    }

    private void ResetPreviewFind(bool restoreFocus = false, bool clearField = false)
    {
        FilePreviewFindBar.Visibility = Visibility.Collapsed;
        previewFindComposing = false;
        ClearPreviewMatches();
        if (clearField) FilePreviewFindField.Text = "";
        if (restoreFocus) FilePreviewText.Focus(FocusState.Programmatic);
    }

    private async Task SearchPreview()
    {
        if (previewDocument is not { } document || previewFindComposing ||
            FilePreviewFindBar.Visibility != Visibility.Visible || closed) return;
        string query = FilePreviewFindField.Text;
        if (query == previewQuery) return;
        ClearPreviewMatches();
        previewQuery = query;
        if (query.Length == 0) return;
        using var request = new CancellationTokenSource();
        previewFindRequest = request;
        PaintPreviewMatches();
        try
        {
            var matches = await Task.Run(() => FilePreviewMatches.Scan(document.Display, query, request.Token),
                request.Token);
            if (!ReferenceEquals(previewFindRequest, request) || document != previewDocument || closed) return;
            previewFindRequest = null;
            previewMatches = matches;
            PaintPreviewMatches();
            IndicatePreviewMatch(matches.Current);
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested) { }
        catch (ArgumentException)
        {
            if (!ReferenceEquals(previewFindRequest, request)) return;
            previewFindRequest = null;
            FilePreviewFindCount.Text = "无法查找该文本";
        }
    }

    private void MovePreviewMatch(bool forward)
    {
        previewMatches.Move(forward);
        PaintPreviewMatches();
        IndicatePreviewMatch(previewMatches.Current);
    }

    private void PaintPreviewMatches()
    {
        FilePreviewFindPrevious.IsEnabled = FilePreviewFindNext.IsEnabled = previewMatches.Count > 0;
        FilePreviewFindCount.Text = previewFindRequest != null ? "正在查找…"
            : previewMatches.Count > 0 ? $"第 {previewMatches.CurrentNumber} 项，共 {previewMatches.Count} 项"
            : string.IsNullOrEmpty(previewQuery) ? "" : "无匹配项";
    }

    private void IndicatePreviewMatch(PreviewMatch? next)
    {
        if (indicatedMatch != next)
        {
            UpdatePreviewDocument(editor =>
            {
                var system = Microsoft.UI.System.ThemeSettings.CreateForWindowId(AppWindow.Id).HighContrast
                    ? new UISettings() : null;
                if (indicatedMatch is { } previous)
                {
                    var format = editor.GetRange(previous.Start, previous.End).CharacterFormat;
                    format.BackgroundColor = previousMatchBackground;
                    if (system != null) format.ForegroundColor = system.UIElementColor(UIElementType.WindowText);
                }
                if (next is { } match) PaintMatch(editor, match, system);
            });
            indicatedMatch = next;
        }
        ScrollToPreviewMatch();
    }

    private void PaintMatch(RichEditTextDocument editor, PreviewMatch match, UISettings? system)
    {
        var format = editor.GetRange(match.Start, match.End).CharacterFormat;
        format.BackgroundColor = system?.UIElementColor(UIElementType.Highlight) ?? previewColors.Match.ToWinColor();
        if (system != null) format.ForegroundColor = system.UIElementColor(UIElementType.HighlightText);
    }

    private void ScrollToPreviewMatch()
    {
        if (indicatedMatch is { } match)
            FilePreviewText.Document.GetRange(match.Start, match.End).ScrollIntoView(PointOptions.Start);
    }

    internal void TogglePreviewWrap(object sender, RoutedEventArgs e)
    {
        bool wrap = FilePreviewWrap.IsChecked == true;
        FilePreviewText.TextWrapping = wrap ? TextWrapping.Wrap : TextWrapping.NoWrap;
        ScrollViewer.SetHorizontalScrollMode(FilePreviewText, wrap ? ScrollMode.Disabled : ScrollMode.Enabled);
        ScrollViewer.SetHorizontalScrollBarVisibility(FilePreviewText,
            wrap ? ScrollBarVisibility.Disabled : ScrollBarVisibility.Auto);
        FilePreviewText.UpdateLayout();
        ScrollToPreviewMatch();
    }
}
