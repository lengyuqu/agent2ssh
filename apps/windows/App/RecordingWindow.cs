using System;
using System.Collections.Generic;
using System.Linq;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace Agent2SSHNative;

/// <summary>
/// PW20 / F66. One replay window per recording, rendered by the same Ghostty VT the live terminal
/// uses, so a replay goes through the identical parser instead of a second renderer.
///
/// Playback is a timer that feeds the frames whose offset has passed. Seeking backwards rebuilds
/// the screen from zero, because a VT cannot be rewound; seeking forwards replays the frames in
/// between. Nothing here talks to the daemon beyond the one fetch that loaded the recording.
/// </summary>
public sealed partial class RecordingWindow : Window
{
    private readonly List<CastFrame> frames;
    private readonly VtSession vt;
    private readonly TerminalSurface surface = new();
    private readonly DispatcherTimer clock = new() { Interval = TimeSpan.FromMilliseconds(50) };
    private double position;
    // Monotonic wall clock for the play timeline. A DispatcherTimer fires late under load, so
    // accumulating its nominal interval makes a long replay drift behind real time.
    private readonly System.Diagnostics.Stopwatch elapsed = new();
    private double timelineBase;
    private double lastFed;
    private double speed = 1;
    private bool playing, closed;
    private static readonly HashSet<RecordingWindow> openWindows = new();

    internal static int OpenCount => openWindows.Count;

    internal static void CloseAll()
    {
        foreach (var window in openWindows.ToArray())
        {
            try { window.Close(); } catch { }
        }
        openWindows.Clear();
    }

    internal RecordingWindow(RecordingInfo info, string body, string? serviceAlias = null)
    {
        InitializeComponent();
        openWindows.Add(this);
        var source = serviceAlias == null ? "" : $"登记服务「{serviceAlias}」 · ";
        Title = $"回放 · {source}{info.Target}";
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleRegion);
        UiTheme.ApplyWindowChrome(this, customTitleBar: true);
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 640;
            presenter.PreferredMinimumHeight = 400;
        }
        AppWindow.ResizeClient(new SizeInt32(900, 600));

        var (width, height, parsed) = CastModel.Parse(body);
        frames = parsed;
        int columns = Math.Clamp(width > 0 ? width : 100, 20, 400);
        int rows = Math.Clamp(height > 0 ? height : 30, 5, 200);
        vt = new VtSession((ushort)columns, (ushort)rows);
        vt.Resize((ushort)columns, (ushort)rows, 9, 18);
        surface.Frame = vt.Frame(true);
        surface.History.Visibility = Visibility.Collapsed;
        AutomationProperties.SetAutomationId(surface.Preview, "RecordingPreview");
        surface.Preview.CreateResources += (_, _) => surface.Renderer.Dispose();
        surface.Preview.Draw += (canvas, args) =>
        {
            if (closed || surface.Frame is not { } frame) return;
            // Keep the recorded grid fixed. Fit it into the available space without reflowing VT output.
            float scale = (float)Math.Min(1, Math.Min(canvas.ActualWidth / (columns * 9), canvas.ActualHeight / (rows * 18)));
            if (scale <= 0) return;
            var dc = args.DrawingSession;
            dc.Transform = System.Numerics.Matrix3x2.CreateScale(scale);
            surface.Renderer.Draw(canvas, dc, frame, 15, 9, 18, null, false, "");
        };
        Host.Children.Add(surface);

        RecordingLabel.Text = $"{source}{info.Target} · {info.CreatedAt.ToLocalTime():yyyy-MM-dd HH:mm}";
        Metadata.Text = $"{RecordingInfo.FormatDuration(info.DurationSeconds)} · {info.Width}×{info.Height} · " +
            $"{ForwardMetrics(info.SizeBytes)} · {frames.Count} 帧";
        TotalLabel.Text = RecordingInfo.FormatDuration(CastModel.Total(frames));
        Scrubber.Maximum = Math.Max(0.1, CastModel.Total(frames));
        Scrubber.Value = 0;
        AutomationProperties.SetHelpText(Metadata, Metadata.Text);
        if (frames.Count == 0) Status.Text = "这条录制没有可回放的输出帧";

        // The speeds the task card asks for. 1x is selected by default in the XAML.
        SpeedPicker.ItemsSource = new[] { "0.5x", "1x", "1.5x", "2x", "4x" };
        SpeedPicker.SelectedIndex = 1;
        clock.Tick += (_, _) => Advance();
        PlayPause.Click += (_, _) => TogglePlay();
        Scrubber.ValueChanged += (_, args) =>
        {
            if (Math.Abs(args.NewValue - position) > 0.001) Seek(args.NewValue);
        };
        UiTheme.ThemeChanged += OnThemeChanged;
        Closed += (_, _) => { openWindows.Remove(this); closed = true; UiTheme.ThemeChanged -= OnThemeChanged; clock.Stop(); vt.Dispose(); surface.Dispose(); };
    }

    private void OnThemeChanged()
    {
        if (!closed) surface.Preview.Invalidate();
    }

    private static string ForwardMetrics(long bytes) => ForwardStatus.Bytes(bytes);

    /// <summary>Feeds one tick's worth of frames.</summary>
    private void Advance()
    {
        if (closed || !playing) return;
        // The tick is wall-clock; the recording advances by the playback rate, so a 2x replay
        // consumes twice the recorded time per tick without changing the frame order.
        // The recorded position follows real elapsed time times the rate, so a late tick is
        // absorbed by the next one instead of shortening the replay.
        position = timelineBase + elapsed.Elapsed.TotalSeconds * speed;
        double total = CastModel.Total(frames);
        if (position >= total)
        {
            position = total;
            playing = false;
            PlayPause.Content = "播放";
            clock.Stop();
            Status.Text = "回放结束";
        }
        FeedTo(position);
        UpdatePosition();
    }

    private void FeedTo(double target)
    {
        var step = CastModel.Step(frames, lastFed, target);
        if (step.Rebuild) vt.Feed("\u001b[2J\u001b[H"u8);
        if (step.Chunk.Length > 0) vt.Feed(System.Text.Encoding.UTF8.GetBytes(step.Chunk));
        lastFed = step.NextFed;
        surface.Frame = vt.Frame(true);
        surface.Preview.Invalidate();
    }

    private void Seek(double target)
    {
        if (closed) return;
        double total = CastModel.Total(frames);
        position = Math.Clamp(target, 0, total);
        // Re-anchor: the timeline is measured from wherever the user dropped the handle. This has
        // to happen while paused too, or the next play would start from a stale anchor.
        timelineBase = position;
        if (playing) elapsed.Restart();
        FeedTo(position);
        UpdatePosition();
    }

    /// <summary>
    /// Changes the replay rate. The position is untouched, so switching mid-replay continues from
    /// the same frame at the new speed rather than jumping.
    /// </summary>
    private void SpeedChanged(object sender, SelectionChangedEventArgs e)
    {
        // Read the selected item, not the index: during SelectionChanged the index may still be
        // the outgoing one, which silently keeps the previous rate.
        speed = (SpeedPicker.SelectedItem as string) switch
        {
            "0.5x" => 0.5,
            "1.5x" => 1.5,
            "2x" => 2.0,
            "4x" => 4.0,
            _ => 1.0
        };
        if (closed) return;
        // Re-anchor at the current position: the new rate applies from now on, not retroactively.
        timelineBase = position;
        if (playing) elapsed.Restart();
        Status.Text = playing ? $"回放中 · {speed}x" : $"已暂停 · {speed}x";
    }

    private void TogglePlay()
    {
        if (frames.Count == 0) return;
        if (!playing && position >= CastModel.Total(frames))
        {
            // Replaying a finished recording starts over rather than doing nothing.
            Seek(0);
        }
        playing = !playing;
        PlayPause.Content = playing ? "暂停" : "播放";
        Status.Text = playing ? "回放中" : "已暂停";
        if (playing)
        {
            // Anchor the timeline at the current position and restart the clock, so pausing and
            // resuming never loses or repeats time.
            timelineBase = position;
            elapsed.Restart();
            clock.Start();
        }
        else
        {
            elapsed.Stop();
            clock.Stop();
        }
    }

    private void UpdatePosition()
    {
        if (Math.Abs(Scrubber.Value - position) > 0.001) Scrubber.Value = position;
        PositionLabel.Text = $"{RecordingInfo.FormatDuration(position)} / {RecordingInfo.FormatDuration(CastModel.Total(frames))}";
    }

    private void CloseWindow(object sender, RoutedEventArgs e) => Close();
}
