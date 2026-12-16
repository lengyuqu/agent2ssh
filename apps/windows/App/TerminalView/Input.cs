using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Input;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;
using Windows.UI.Core;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private bool focused, composing;
    private int revision, sequence;
    private string preedit = "";
    private readonly Queue<string> records = new();

    private void BindInput()
    {
        Root.PreviewKeyDown += OnKey;
        // Some IMEs finalize the raw phonetic spelling while focus is moving.
        // Invalidate that pending edit before the later LostFocus notification.
        Input.LosingFocus += (_, _) =>
        {
            if (focused && terminal != null) Capture("焦点", terminal.Focus(false));
            focused = false;
            CancelComposition();
        };
        Input.LostFocus += (_, _) =>
        {
            CancelComposition();
            UpdateFocus();
        };
        Input.GotFocus += (_, _) => UpdateFocus();
        Input.Paste += (_, e) => { e.Handled = true; Paste(Input, new RoutedEventArgs()); };
        Input.TextCompositionStarted += (_, _) =>
        {
            if (!focused) return;
            if (frame != null && frame.Offset != frame.History) ScrollTo(frame.History);
            composing = true;
            revision++;
            Record("组合开始");
        };
        Input.TextCompositionChanged += (_, _) => PreviewText("组合更新");
        Input.TextCompositionEnded += (_, _) =>
        {
            if (!focused || !composing) return;
            composing = false;
            preedit = "";
            Record("组合结束");
            Preview.Invalidate();
            QueueText();
        };
        Input.TextChanged += (_, _) =>
        {
            if (!focused) return;
            if (composing) PreviewText("文本更新");
            else if (Input.Text.Length > 0) QueueText();
        };
    }

    private void PreviewText(string label)
    {
        if (!focused || !composing) return;
        preedit = Input.Text;
        Record($"{label}  {preedit.Length}");
        Preview.Invalidate();
    }

    // WinUI can deliver the last TextChanged on either side of CompositionEnded.
    // Read the final buffer once after both, never commit a cached preedit.
    private void QueueText()
    {
        int token = ++revision;
        Input.DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (token == revision && !closed && focused && !composing &&
                ReferenceEquals(FocusManager.GetFocusedElement(Root.XamlRoot), Input)) CommitText();
        });
    }

    private void CommitText()
    {
        if (composing || terminal == null || !focused) return;
        string text = Input.Text;
        revision++;
        if (text.Length == 0) return;
        Input.Text = "";
        Capture("文本", Encoding.UTF8.GetBytes(text));
        Echo(text);
    }

    private void CancelComposition()
    {
        revision++;
        if (composing) Record("取消组合");
        composing = false;
        preedit = "";
        if (Input.Text.Length != 0) Input.Text = "";
    }

    private void FocusTerminal()
    {
        if (closed || terminal == null || !AcceptInput) return;
        Input.Focus(FocusState.Programmatic);
        UpdateFocus();
    }

    private void UpdateFocus()
    {
        if (closed) return;
        bool next = active && AcceptInput && Input.FocusState != FocusState.Unfocused && terminal != null;
        // WeType may refill Text after LosingFocus with the cancelled spelling.
        // Clear it on the next focus boundary too, before accepting new edits.
        if (focused != next) CancelComposition();
        if (next != focused && terminal != null) Capture("焦点", terminal.Focus(next));
        focused = next;
        FocusLabel.Text = !AcceptInput ? "暂停输入" : focused ? "终端已聚焦" : "点击终端输入";
        Preview.Invalidate();
    }

    private static bool Held(VirtualKey key) =>
        (InputKeyboardSource.GetKeyStateForCurrentThread(key) & CoreVirtualKeyStates.Down) != 0;

    private void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (terminal == null || composing || !AcceptInput) return;
        if (e.Key == VirtualKey.F6)
        {
            e.Handled = true;
            if (focused) HostsTab.Focus(FocusState.Keyboard); else FocusTerminal();
            return;
        }
        if (e.Key == VirtualKey.F11)
        {
            e.Handled = true;
            Fullscreen(Full, new RoutedEventArgs());
            return;
        }
        if (!focused) return;
        bool ctrl = Held(VirtualKey.Control), shift = Held(VirtualKey.Shift), alt = Held(VirtualKey.Menu);
        if (ctrl && shift && e.Key is VirtualKey.C or VirtualKey.V)
        {
            e.Handled = true;
            if (e.Key == VirtualKey.C) Copy(Input, new RoutedEventArgs()); else Paste(Input, new RoutedEventArgs());
            return;
        }
        VtKey? key = e.Key switch
        {
            VirtualKey.Up => VtKey.Up,
            VirtualKey.Down => VtKey.Down,
            VirtualKey.Left => VtKey.Left,
            VirtualKey.Right => VtKey.Right,
            VirtualKey.Escape => VtKey.Escape,
            VirtualKey.Enter => VtKey.Enter,
            VirtualKey.Tab => VtKey.Tab,
            VirtualKey.Back => VtKey.Backspace,
            VirtualKey.Delete => VtKey.Delete,
            VirtualKey.Home => VtKey.Home,
            VirtualKey.End => VtKey.End,
            VirtualKey.Insert => VtKey.Insert,
            VirtualKey.PageUp => VtKey.PageUp,
            VirtualKey.PageDown => VtKey.PageDown,
            >= VirtualKey.F1 and <= VirtualKey.F12 => VtKey.F1 + (e.Key - VirtualKey.F1),
            >= VirtualKey.A and <= VirtualKey.Z when ctrl && !alt => VtKey.A + (e.Key - VirtualKey.A),
            _ => null
        };
        if (!key.HasValue) return;
        e.Handled = true;
        CommitText();
        Capture("按键", terminal.Key(key.Value, ctrl, shift, alt));
        if (key == VtKey.Enter) Echo("\r\n" + Prompt, true);
        else if (key == VtKey.C && ctrl) Echo("^C\r\n" + Prompt, true);
        else if (key == VtKey.Backspace && frame is { X: > 0, Visible: true } current)
        {
            int width = current.Rows[current.Y][current.X - 1].Width == CellWidth.Tail ? 2 : 1;
            Echo($"\u001b[{width}D\u001b[{width}X", true);
        }
    }

    private void Echo(string text, bool control = false)
    {
        if (terminal == null || frame == null || remote != null) return;
        if (!control)
        {
            // Simulate local echo only. Pasted control sequences cannot drive the VT.
            text = new string(text.Where(c => !char.IsControl(c) || c is '\n' or '\r' or '\t').ToArray())
                .ReplaceLineEndings("\r\n");
        }
        selection = null;
        if (frame.Offset != frame.History) terminal.ScrollTo(frame.History);
        Capture("协议", terminal.Feed(Encoding.UTF8.GetBytes(text)));
        Refresh();
    }

    private void Record(string description)
    {
        if (remote != null) return;
        if (records.Count == 32) records.Dequeue();
        records.Enqueue($"{++sequence,3}   {description}");
        Log.Text = string.Join("\n", records.Reverse());
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(Bytes, Log.Text);
    }

    private void Capture(string source, byte[] bytes)
    {
        if (bytes.Length == 0) return;
        if (remote != null)
        {
            if (!remote.Send(bytes)) Warn("输入未发送，连接已关闭或队列已满。请核对远端当前行。");
            else if (frame != null && frame.History != frame.Offset && source is "按键" or "文本" or "粘贴")
                ScrollTo(frame.History);
            return;
        }
        string hex = string.Join(" ", bytes.Take(128).Select(b => b.ToString("X2")));
        if (bytes.Length > 128) hex += $" … ({bytes.Length} B)";
        Record($"{source}   {hex}");
        Bytes.Text = hex;
    }

    private void ShowEvents(object sender, RoutedEventArgs e)
    {
        if (records.Count == 0) Log.Text = "等待输入";
    }

    private void ReturnFocus(object sender, object e) => FocusTerminal();

    private async void Paste(object sender, RoutedEventArgs e)
    {
        var target = terminal;
        if (target == null || composing || !AcceptInput) return;
        FocusTerminal();
        try
        {
            var data = Clipboard.GetContent();
            if (!data.Contains(StandardDataFormats.Text)) { Bytes.Text = "剪贴板中没有文本"; return; }
            string text = await data.GetTextAsync();
            if (!focused || composing || closed || terminal != target) return;
            CommitText();
            var encoded = target.Paste(Encoding.UTF8.GetBytes(text));
            if (encoded == null) { Bytes.Text = "终端拒绝了此次粘贴"; return; }
            Capture("粘贴", encoded);
            Echo(text);
        }
        catch (Exception error) { if (!closed) Bytes.Text = error.Message; }
    }
}
