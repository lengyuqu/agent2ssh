using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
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
    private TextBox Input = null!;

    private void BindInput()
    {
        Root.PreviewKeyDown += OnKey;
        ReplaceTerminalInput();
    }

    private void ReplaceTerminalInput()
    {
        // Give each activation a fresh IME host. A late committed composition
        // on the detached editor belongs to the pane that was left.
        var editor = new TextBox
        {
            MinWidth = 0, MinHeight = 0, Width = 80, Padding = new Thickness(0),
            BorderThickness = new Thickness(0), Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            Opacity = .01, FontFamily = new FontFamily("Cascadia Mono"), IsSpellCheckEnabled = false,
            IsTextPredictionEnabled = false, PreventKeyboardDisplayOnProgrammaticFocus = true
        };
        AutomationProperties.SetName(editor, "终端输入");
        AutomationProperties.SetAutomationId(editor, "Input");
        Input = editor;
        InputLayer.Children.Clear();
        InputLayer.Children.Add(editor);

        // Some IMEs finalize the raw phonetic spelling while focus is moving.
        // Invalidate that pending edit before the later LostFocus notification.
        editor.LosingFocus += (sender, _) =>
        {
            if (ReferenceEquals(Input, sender)) LeaveTerminalInput();
        };
        editor.LostFocus += (sender, _) =>
        {
            if (!ReferenceEquals(Input, sender)) return;
            CancelComposition();
            UpdateFocus();
        };
        editor.GotFocus += (sender, _) => { if (ReferenceEquals(Input, sender)) UpdateFocus(); };
        editor.Paste += (sender, e) =>
        {
            e.Handled = true;
            if (ReferenceEquals(Input, sender)) Paste(sender, new RoutedEventArgs());
        };
        editor.TextCompositionStarted += (sender, _) =>
        {
            if (!ReferenceEquals(Input, sender) || !focused) return;
            if (frame != null && frame.Offset != frame.History) ScrollTo(frame.History);
            composing = true;
            revision++;
            Record("组合开始");
        };
        editor.TextCompositionChanged += (sender, _) => { if (ReferenceEquals(Input, sender)) PreviewText("组合更新"); };
        editor.TextCompositionEnded += (sender, _) =>
        {
            if (!ReferenceEquals(Input, sender) || !focused || !composing) return;
            composing = false;
            preedit = "";
            Record("组合结束");
            Preview.Invalidate();
            QueueText();
        };
        editor.TextChanged += (sender, _) =>
        {
            if (!ReferenceEquals(Input, sender) || !focused) return;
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
        var editor = Input;
        editor.DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (Input == editor && token == revision && !closed && focused && !composing &&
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

    private void LeaveTerminalInput()
    {
        if (focused && terminal != null && (remote == null || remote.Writable))
            Capture("焦点", terminal.Focus(false));
        focused = false;
        CancelComposition();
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

    private async void OnKey(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Escape && CancelTerminalTabDrag()) { e.Handled = true; return; }
        bool ctrl = Held(VirtualKey.Control), shift = Held(VirtualKey.Shift), alt = Held(VirtualKey.Menu);
        bool previewFocused = PreviewOwnsKeyboard();
        if (previewFocused && previewFindComposing) return;
        // PW25 / PW18: the command palette and the settings overlay are reachable in every
        // layout mode, including when every rail and toolbar has been collapsed.
        if (PaletteKey(e.Key, ctrl, shift, alt, e.KeyStatus.WasKeyDown)) { e.Handled = true; return; }
        // Global settings shortcut: reachable from terminal/activity/credentials and every layout
        // mode, including when the rail and toolbars are collapsed. It only opens/focuses the
        // existing settings overlay.
        // 0xBC is VK_OEM_COMMA on a US layout (Windows.System.VirtualKey does not expose it by name).
        if (ctrl && !shift && !alt && (int)e.Key == 0xBC)
        {
            e.Handled = true;
            if (paletteOpen) ClosePalette();
            if (settingsOpen) FocusSettingsCategoryItem();
            else OpenSettings(settingsCategory);
            return;
        }
        if (settingsOpen)
        {
            // Modal settings surface: only Esc (to close) and focused-control input pass. Global
            // layout/terminal chords must not change the page underneath, and while an input is
            // composing Esc belongs to the IME, not to the overlay.
            if (SettingsKey(e.Key, ctrl, shift, alt)) { e.Handled = true; return; }
            if (ctrl && !shift && !alt && e.Key == VirtualKey.F)
            {
                SettingsSidebar.FocusSearch();
                e.Handled = true;
                return;
            }
            // Preserve editing shortcuts in settings forms and in the search box.
            if (ctrl && !alt && e.Key is VirtualKey.A or VirtualKey.C or VirtualKey.X or VirtualKey.V or VirtualKey.Z or VirtualKey.Y) return;
            if (ctrl || alt || e.Key is VirtualKey.F6 or VirtualKey.F11) { e.Handled = true; return; }
            return;
        }
        // The open palette owns keys while it is not composing, so typing and chords cannot leak
        // into the terminal or trigger layout shortcuts underneath.
        if (paletteOpen) return;
        if (SettingsKey(e.Key, ctrl, shift, alt)) { e.Handled = true; return; }
        if (commandPanelMode != null)
        {
            // While the command/history overlay owns the screen, no chord or keystroke falls
            // through to layout shortcuts or the PTY. CommandPanelPreviewKey decides what it uses.
            if (CommandPanelPreviewKey(e, ctrl, shift, alt)) e.Handled = true;
            return;
        }
        if (previewFocused && HandlePreviewKey(e.Key, ctrl, shift, alt))
        {
            e.Handled = true;
            return;
        }
        if (ctrl && !alt && !shift && e.Key == VirtualKey.R)
        {
            bool alternate = terminal == null || frame?.Alternate == true || terminal.GetData<int>(6) == 1;
            var route = CommandShortcutPolicy.RouteCtrlR(composing, !alternate,
                terminal?.CanSearchCommandHistory == true, terminal?.MouseTracking == true,
                focused || commandPanelMode == TerminalCommandPanelMode.History, active, AcceptInput);
            if (route == CommandKeyRoute.OpenHistory)
            {
                e.Handled = true;
                CommitText();
                OpenCommandPanel(TerminalCommandPanelMode.History);
                return;
            }
            // Otherwise fall through to the normal key encoder so vim/less/top receive 0x12.
        }
        // Layout keys run before the terminal sees the key, but never while an IME owns
        // the composition or a modal dialog is open.
        if (LayoutKey(e.Key, ctrl, shift, alt))
        {
            e.Handled = true;
            return;
        }
        if (e.Key == VirtualKey.Escape && !composing && !hostSearchComposing && !closeDialog && !editDialogOpen && gateDialog == null)
        {
            // A bare Esc still reaches the terminal after any temporary layout preview.
            if (DismissWorkspaceOverlay()) { e.Handled = true; return; }
        }
        if (ctrl && alt && !shift && !remotePage && currentPane?.Group.Layout is PaneBranch &&
            e.Key is VirtualKey.Left or VirtualKey.Right)
        {
            e.Handled = true;
            CyclePanes(e.Key == VirtualKey.Left ? -1 : 1);
            return;
        }
        if (ctrl && !alt)
        {
            if (shift && e.Key == VirtualKey.H)
            {
                e.Handled = true;
                SetHostSidebar(!sidebarOpen, focusSearch: true);
                return;
            }
            if (shift && !remotePage && currentPane != null && e.Key is VirtualKey.D or VirtualKey.E)
            {
                e.Handled = true;
                SplitCurrentHost(e.Key == VirtualKey.D ? SplitRight : SplitBelow, new RoutedEventArgs());
                return;
            }
            if (shift && e.Key == VirtualKey.F && !remotePage && currentPane != null)
            {
                e.Handled = true;
                ToggleFiles(FilesToggle, new RoutedEventArgs());
                return;
            }
            if (e.Key == VirtualKey.Tab && tabs.Count > 0)
            {
                e.Handled = true;
                CycleTerminalTabs(shift ? -1 : 1);
                return;
            }
            if (shift && e.Key == VirtualKey.T && (!remotePage || sidebarOpen))
            {
                e.Handled = true;
                NewTerminalTab();
                return;
            }
            if (shift && e.Key == VirtualKey.W && !remotePage && currentPane is { } tab)
            {
                e.Handled = true;
                await ClosePane(tab);
                return;
            }
        }
        if (e.Key == VirtualKey.F11 && !LayoutInputBlocked)
        {
            e.Handled = true;
            Fullscreen(Full, new RoutedEventArgs());
            return;
        }
        if (e.Key == VirtualKey.F6 && !LayoutInputBlocked)
        {
            e.Handled = true;
            if (remotePage || terminal == null || !AcceptInput) LayoutButton.Focus(FocusState.Keyboard);
            else if (focused)
            {
                var chrome = ResidentTarget.Visibility == Visibility.Visible ? ResidentTarget : LayoutButton;
                chrome.Focus(FocusState.Keyboard);
            }
            else FocusTerminal();
            return;
        }
        if (terminal == null || composing || !AcceptInput) return;
        if (!focused) return;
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
            bool queued = source is "按键" or "文本" or "粘贴" or "片段"
                ? remote.SendUserInput(bytes) : remote.Send(bytes);
            if (!queued) Warn("输入未发送，连接已关闭或队列已满。请核对远端当前行。");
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
        var editor = Input;
        if (target == null || composing || !AcceptInput) return;
        FocusTerminal();
        try
        {
            var data = Clipboard.GetContent();
            if (!data.Contains(StandardDataFormats.Text)) { Bytes.Text = "剪贴板中没有文本"; return; }
            string text = await data.GetTextAsync();
            if (Input != editor || !focused || composing || closed || terminal != target) return;
            CommitText();
            var encoded = target.Paste(Encoding.UTF8.GetBytes(text));
            if (encoded == null) { Bytes.Text = "终端拒绝了此次粘贴"; return; }
            Capture("粘贴", encoded);
            Echo(text);
        }
        catch (Exception error) { if (!closed && Input == editor) Bytes.Text = error.Message; }
    }
}
