using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed class IndependentEditorWindow : Window
{
    private readonly IndependentEditorTarget target;
    private readonly Func<bool> instanceCurrent;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = Id(new Grid { Padding = new Thickness(16), RowSpacing = 8 }, "");
    private readonly TextBlock status = Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, "Status");
    private readonly TextBlock stateLabel = Id(new TextBlock(), "State");
    private readonly TextBox text = Id(new TextBox
    {
        AcceptsReturn = true, TextWrapping = TextWrapping.NoWrap,
        FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"),
        IsSpellCheckEnabled = false, IsTextPredictionEnabled = false, IsReadOnly = true
    }, "Text");
    private readonly Button save = Button("保存", "Save");
    private readonly Button reload = Button("重新读取", "Reload");
    private readonly Button verify = Button("读回核对", "Check");
    private readonly Button close = Button("关闭", "Close");
    private IndependentEditorDraft? draft;
    private ContentDialog? prompt;
    private bool reading, writing, closed, populating, forceClose;
    private volatile bool targetInvalidated;

    internal IndependentEditorWindow(IndependentEditorTarget target, Func<bool> instanceCurrent)
    {
        this.target = target;
        this.instanceCurrent = instanceCurrent;
        Title = "文本编辑 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(800, area.Width - 28), Math.Min(585, area.Height - 28)));
        AutomationProperties.SetName(text, "文件文本");
        ScrollViewer.SetHorizontalScrollMode(text, ScrollMode.Enabled);
        ScrollViewer.SetHorizontalScrollBarVisibility(text, ScrollBarVisibility.Auto);
        Add(Id(new TextBlock { Text = target.Label, IsTextSelectionEnabled = true, TextWrapping = TextWrapping.Wrap },
            "Target"), GridLength.Auto);
        Add(stateLabel, GridLength.Auto);
        Add(status, GridLength.Auto);
        Add(text, new GridLength(1, GridUnitType.Star));
        Add(IndependentFilesWindow.Bar(save, reload, verify, close), GridLength.Auto);
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [save], quiet: [reload, close]);
        UiTheme.ToolStatus(status, stateLabel);
        text.TextChanging += (_, _) =>
        {
            if (populating || draft == null || writing || reading) return;
            draft.Edit(text.Text);
            UpdateControls();
        };
        save.Click += async (_, _) => await Save();
        reload.Click += async (_, _) => await Reload(false);
        verify.Click += async (_, _) => await Check();
        close.Click += async (_, _) => { if (await ConfirmClose()) ForceClose(); };
        root.Loaded += async (_, _) => await Reload(true);
        AppWindow.Closing += async (_, args) =>
        {
            if (forceClose) return;
            args.Cancel = true;
            if (await ConfirmClose()) ForceClose();
        };
        Closed += (_, _) =>
        {
            closed = true;
            lifetime.Cancel();
            lifetime.Dispose();
        };
        UpdateControls();
    }

    internal bool HasUnfinishedWork => reading || prompt != null;

    internal IndependentEditorExitState State
    {
        get
        {
            SyncText();
            return new(draft?.Dirty == true, writing, draft?.Pending != null, target.Label);
        }
    }

    internal void SetTargetCurrent(bool current)
    {
        if (closed || current || targetInvalidated) return;
        targetInvalidated = true;
        if (!reading && !writing && draft?.Pending == null)
            Report("原端点或浏览目录已变化。草稿已保留，原编辑目标不可再保存。");
        UpdateControls();
    }

    private bool TargetCurrent => !targetInvalidated && instanceCurrent();

    private void RequireCurrent()
    {
        if (!TargetCurrent) throw new IOException("原端点或浏览目录已失效。草稿已保留。");
    }

    private async Task Reload(bool initial)
    {
        if (closed || reading || writing || prompt != null || draft?.Pending != null) return;
        if (initial && draft != null) return;
        SyncText();
        if (draft?.Dirty == true && !await ConfirmDiscard("放弃草稿并重新读取？",
            "重新读取会替换当前草稿。取消可继续编辑。", "放弃并读取")) return;
        if (closed) return;
        reading = true;
        Report("正在读取原文件…");
        UpdateControls();
        try
        {
            RequireCurrent();
            if (initial && target.Entry.Size > IndependentSftpRead.Limit) throw IndependentEditorText.TooLarge();
            using var request = Deadline();
            var content = await target.Read(initial, request.Token);
            if (closed) return;
            RequireCurrent();
            if (draft == null) draft = new(content);
            else draft.Reset(content);
            ShowDraft();
            Report("已读取原文件。");
        }
        catch (Exception ex)
        {
            if (!closed) Report($"无法读取 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            reading = false;
            UpdateControls();
        }
    }

    private async Task Save()
    {
        if (closed || writing || reading || prompt != null || draft == null || draft.Pending != null) return;
        SyncText();
        if (!draft.Dirty) return;
        IndependentEditorContent? attempted = null;
        int started = 0;
        writing = true;
        Report("正在核对原文件并保存。如需审批，请在主窗口处理。");
        UpdateControls();
        try
        {
            RequireCurrent();
            attempted = draft.Prepare();
            using var request = Deadline();
            bool verified = await target.Write(draft, attempted, RequireCurrent,
                () => Interlocked.Exchange(ref started, 1), request.Token);
            if (closed) return;
            if (verified)
            {
                draft.Reset(attempted);
                Report("已保存并读回验证。");
            }
            else draft.MarkUnknown(attempted);
        }
        catch (Exception ex)
        {
            if (closed) return;
            if (attempted != null && Volatile.Read(ref started) != 0 && !DaemonClient.IndependentEditorWriteRefused(ex))
                draft.MarkUnknown(attempted);
            else Report($"保存未提交或已拒绝 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            writing = false;
            if (!closed && draft.Pending != null) Report("保存结果待确认，可读回核对。");
            UpdateControls();
        }
        if (!closed && draft.Pending != null) await Check();
    }

    private async Task Check()
    {
        if (closed || reading || writing || prompt != null || draft?.Pending == null) return;
        reading = true;
        Report("正在只读核对原文件…");
        UpdateControls();
        try
        {
            if (!instanceCurrent()) throw new IOException("原 daemon 实例已失效。");
            using var request = Deadline();
            var current = await target.Read(false, request.Token);
            if (closed) return;
            if (!instanceCurrent()) throw new IOException("原 daemon 实例已失效。");
            if (draft.ConfirmByRead(current)) Report("已读回核对 · 原文件内容与草稿一致。");
            else Report("保存结果仍待确认 · 读回内容与草稿不同。");
        }
        catch (Exception ex)
        {
            if (!closed) Report($"保存结果仍待确认 · {SharedCoreModel.ErrorText(ex)}");
        }
        finally
        {
            reading = false;
            UpdateControls();
        }
    }

    internal async Task<bool> ConfirmClose()
    {
        if (closed) return true;
        if (writing)
        {
            Report("正在保存。请等待结果返回后再关闭。");
            Activate();
            return false;
        }
        if (prompt != null) return false;
        var state = State;
        if (!state.Dirty && !state.Unknown) return true;
        Activate();
        return await ConfirmDiscard("关闭文本编辑器？", state.Unknown
            ? "保存结果仍待确认。取消可继续在原目标读回核对。"
            : "当前有未保存的草稿。取消可保留草稿并继续编辑。", "放弃草稿并关闭");
    }

    private async Task<bool> ConfirmDiscard(string title, string message, string discard)
    {
        if (root.XamlRoot == null || prompt != null) return false;
        prompt = new ContentDialog
        {
            XamlRoot = root.XamlRoot, Title = title, Content = message, PrimaryButtonText = discard,
            CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close,
            PrimaryButtonStyle = DialogStyle("ConfirmDiscard"), CloseButtonStyle = DialogStyle("CancelDiscard")
        };
        UpdateControls();
        try { return await prompt.ShowThemedAsync() == ContentDialogResult.Primary; }
        finally
        {
            prompt = null;
            UpdateControls();
        }
    }

    internal void ForceClose()
    {
        if (closed) return;
        forceClose = true;
        prompt?.Hide();
        Close();
    }

    private void SyncText()
    {
        if (draft != null && !populating && !writing && !reading && draft.Pending == null)
            draft.Edit(text.Text);
    }

    private void UpdateControls()
    {
        if (closed) return;
        bool busy = writing || reading || prompt != null;
        bool unknown = draft?.Pending != null;
        stateLabel.Text = unknown ? "保存结果待确认" : draft == null ? ""
            : draft.Dirty ? "未保存草稿" : "无未保存更改";
        AutomationProperties.SetHelpText(text, stateLabel.Text);
        text.IsReadOnly = draft == null || busy || unknown;
        save.IsEnabled = !busy && !unknown && draft?.Dirty == true && TargetCurrent;
        reload.IsEnabled = !busy && !unknown && TargetCurrent;
        verify.IsEnabled = !busy && unknown && instanceCurrent();
        close.IsEnabled = !writing && prompt == null;
    }

    private void Report(string message) => status.Text = message;

    private void ShowDraft()
    {
        populating = true;
        try { text.Text = draft!.Text.Replace("\n", "\r\n"); }
        finally { populating = false; }
    }

    private CancellationTokenSource Deadline()
    {
        var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        request.CancelAfter(TimeSpan.FromMinutes(3));
        return request;
    }

    private void Add(FrameworkElement control, GridLength height)
    {
        Grid.SetRow(control, root.RowDefinitions.Count);
        root.RowDefinitions.Add(new RowDefinition { Height = height });
        root.Children.Add(control);
    }

    private static T Id<T>(T element, string suffix) where T : FrameworkElement =>
        IndependentFilesWindow.Id(element, "IndependentEditor" + suffix);

    private static Button Button(string label, string suffix) =>
        IndependentFilesWindow.Button(label, "IndependentEditor" + suffix);

    private static Style DialogStyle(string suffix)
    {
        var style = new Style(typeof(Button));
        style.Setters.Add(new Setter(AutomationProperties.AutomationIdProperty, "IndependentEditor" + suffix));
        return style;
    }
}
