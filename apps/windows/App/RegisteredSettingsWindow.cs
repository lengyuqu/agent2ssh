using System;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed partial class RegisteredSettingsWindow : Window
{
    private readonly MainWindow owner;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = new() { Padding = new Thickness(12), RowSpacing = 6 };
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", MinWidth = 230,
        PlaceholderText = "选择登记服务" }, "Service");
    private readonly Button refreshServices = Button("刷新服务", "RefreshServices");
    private readonly Button refresh = Button("刷新当前分区", "Refresh");
    private readonly Button review = Button("已核对结果…", "Review");
    private readonly Button close = Button("关闭", "Close");
    private readonly ToggleButton snapshotTab = Id(new ToggleButton { Content = "配置快照" }, "Snapshots");
    private readonly ToggleButton recordingTab = Id(new ToggleButton { Content = "终端录制" }, "Recordings");
    private readonly TextBlock registryStatus = Text("RegistryStatus");
    private readonly TextBlock sourceLabel = Text("Source");
    private readonly TextBlock status = Text("Status");
    private readonly TextBlock result = Text("Result");
    private readonly TextBlock detail = Text("Detail");
    private readonly Grid snapshotsPane = new() { RowSpacing = 6 };
    private readonly Grid recordingsPane = new() { RowSpacing = 6 };
    private readonly TextBox snapshotLabel = Id(new TextBox { PlaceholderText = "快照标签（可选）", MinWidth = 210 }, "SnapshotLabel");
    private readonly Button snapshotCreate = Button("创建快照…", "SnapshotCreate");
    private readonly Button snapshotRestore = Button("恢复所选快照…", "SnapshotRestore");
    private readonly Button snapshotDelete = Button("删除所选快照…", "SnapshotDelete");
    private readonly ListView snapshotList = Id(new ListView { SelectionMode = ListViewSelectionMode.Single }, "SnapshotList");
    private readonly TextBlock recordingState = Text("RecordingState");
    private readonly Button recordingToggle = Button("更改录制开关…", "RecordingToggle");
    private readonly Button recordingReplay = Button("回放…", "RecordingReplay");
    private readonly Button recordingDelete = Button("删除所选录制…", "RecordingDelete");
    private readonly ListView recordingList = Id(new ListView { SelectionMode = ListViewSelectionMode.Single }, "RecordingList");
    private RegisteredSettingsBinding? binding;
    private DaemonClient? bindingClient;
    private RegisteredSettingsData? data;
    private PendingWrite? pending;
    private ContentDialog? prompt;
    private string? alias;
    private long view;
    private bool recordingSection, writing, loading, listing, replaying, painting, changingServices, closed, forceClose, reviewed;

    private sealed record PendingWrite(RegisteredSettingsBinding Binding,
        RegisteredSettingsChange Change, RegisteredSettingsData Before);

    internal bool Busy => writing || prompt != null;
    internal bool HasUnknown => pending != null;

    internal RegisteredSettingsWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "登记服务设置 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(area.Width, 850), Math.Min(area.Height, 650)));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 620;
            presenter.PreferredMinimumHeight = 440;
        }
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(result, AutomationLiveSetting.Polite);
        AutomationProperties.SetName(snapshotLabel, "快照标签");
        AutomationProperties.SetName(snapshotList, "配置快照列表");
        AutomationProperties.SetName(recordingList, "终端录制列表");

        var header = new StackPanel { Spacing = 5 };
        header.Children.Add(UiTheme.SourceBar(services, refreshServices));
        header.Children.Add(registryStatus);
        header.Children.Add(UiTheme.SourceDetails(sourceLabel));
        header.Children.Add(Bar(snapshotTab, recordingTab, refresh));
        header.Children.Add(status);
        header.Children.Add(result);
        // A receipt or an unknown-outcome notice can add two lines after selection.
        // Reserve the action rows, a full list item, the footer and the surrounding gaps.
        header.SizeChanged += (_, args) => root.MinHeight = args.NewSize.Height + 220;
        Row(root, header, GridLength.Auto);
        var body = new Grid();
        body.Children.Add(snapshotsPane);
        body.Children.Add(recordingsPane);
        Row(root, body, new GridLength(1, GridUnitType.Star));
        var footer = new StackPanel { Spacing = 4 };
        footer.Children.Add(detail);
        footer.Children.Add(Bar(review, close));
        Row(root, footer, GridLength.Auto);
        Row(snapshotsPane, Bar(snapshotLabel, snapshotCreate), GridLength.Auto);
        Row(snapshotsPane, snapshotList, new GridLength(1, GridUnitType.Star));
        Row(snapshotsPane, Bar(snapshotRestore, snapshotDelete), GridLength.Auto);
        Row(recordingsPane, recordingState, GridLength.Auto);
        Row(recordingsPane, Bar(recordingToggle, recordingReplay, recordingDelete), GridLength.Auto);
        Row(recordingsPane, recordingList, new GridLength(1, GridUnitType.Star));
        foreach (var text in new[] { registryStatus, detail, status, recordingState })
            UiTheme.CompactInfo(text);
        UiTheme.CompactInfo(result, 2);
        Content = UiTheme.ToolViewport(root, width => width < 500 ? 555 : 396);
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [snapshotCreate, recordingReplay], quiet: [refreshServices, close], danger: [snapshotDelete, recordingDelete]);
        UiTheme.ToolStatus(status, sourceLabel);
        UiTheme.ToolLists(snapshotList, recordingList);

        services.SelectionChanged += async (_, _) =>
        {
            if (changingServices || Busy || HasUnknown || (services.SelectedItem as string) == alias) return;
            alias = services.SelectedItem as string;
            result.Text = snapshotLabel.Text = "";
            await ReadView(clear: true);
        };
        snapshotTab.Checked += async (_, _) => { if (!painting) await SelectSection(false); };
        recordingTab.Checked += async (_, _) => { if (!painting) await SelectSection(true); };
        snapshotTab.Unchecked += (_, _) => { if (!painting && !recordingSection) Paint(); };
        recordingTab.Unchecked += (_, _) => { if (!painting && recordingSection) Paint(); };
        refreshServices.Click += async (_, _) => await ListServices();
        refresh.Click += async (_, _) => await ReadView();
        snapshotList.SelectionChanged += (_, _) => Paint();
        recordingList.SelectionChanged += (_, _) => Paint();
        snapshotCreate.Click += async (_, _) => await Change(new(RegisteredSettingsAction.CreateSnapshot,
            Label: string.IsNullOrWhiteSpace(snapshotLabel.Text) ? null : snapshotLabel.Text.Trim()));
        snapshotRestore.Click += async (_, _) =>
        {
            if (snapshotList.SelectedItem is ConfigSnapshotInfo selected)
                await Change(new(RegisteredSettingsAction.RestoreSnapshot, Snapshot: selected));
        };
        snapshotDelete.Click += async (_, _) =>
        {
            if (snapshotList.SelectedItem is ConfigSnapshotInfo selected)
                await Change(new(RegisteredSettingsAction.DeleteSnapshot, Snapshot: selected));
        };
        recordingToggle.Click += async (_, _) =>
        {
            if (data?.Config is { } current)
                await Change(new(RegisteredSettingsAction.SetRecording, Enabled: !current.Enabled));
        };
        recordingDelete.Click += async (_, _) =>
        {
            if (recordingList.SelectedItem is RecordingInfo selected)
                await Change(new(RegisteredSettingsAction.DeleteRecording, Recording: selected));
        };
        recordingReplay.Click += async (_, _) => await Replay();
        review.Click += async (_, _) => await Acknowledge();
        close.Click += async (_, _) => await CloseWindow();
        root.Loaded += async (_, _) => { if (services.ItemsSource == null) await ListServices(); };
        AppWindow.Closing += async (_, args) =>
        {
            if (forceClose || (!Busy && !HasUnknown)) return;
            args.Cancel = true;
            await CloseWindow();
        };
        Closed += (_, _) => { closed = true; lifetime.Cancel(); lifetime.Dispose(); };
        SetStatus("请选择登记服务。");
        Paint();
    }

    internal void ForceClose()
    {
        if (closed) return;
        forceClose = true;
        prompt?.Hide();
        Close();
    }

    private async Task CloseWindow()
    {
        if (closed || Busy) return;
        if (pending is { } unknown && !await Confirm("关闭登记服务设置？",
            $"{unknown.Binding.DisplayTarget}\n{unknown.Change.Caption}的回执仍待核对。关闭后请在原服务上核对当前状态。", "关闭窗口")) return;
        ForceClose();
    }

    private async Task SelectSection(bool recordings)
    {
        if (Busy || HasUnknown || recordingSection == recordings) { Paint(); return; }
        recordingSection = recordings;
        result.Text = "";
        await ReadView(clear: true);
    }

    private async Task ListServices()
    {
        if (closed || listing || Busy || HasUnknown) return;
        listing = true;
        Paint();
        registryStatus.Text = "正在读取本机登记服务…";
        try
        {
            var registry = await DaemonClient.ReadMonitorRegistry(lifetime.Token);
            if (closed) return;
            var options = registry.Entries.Select(entry => entry.Alias).Order(StringComparer.Ordinal).ToArray();
            changingServices = true;
            services.ItemsSource = options;
            if (alias != null && !options.Contains(alias, StringComparer.Ordinal))
            {
                alias = null;
                result.Text = snapshotLabel.Text = "";
            }
            services.SelectedItem = alias;
            changingServices = false;
            registryStatus.Text = options.Length == 0 ? "本机暂无已登记的服务。" : "";
            if (alias != null) await ReadView();
            else ResetView();
        }
        catch (Exception error)
        {
            if (closed) return;
            alias = null;
            changingServices = true;
            services.ItemsSource = null;
            changingServices = false;
            result.Text = snapshotLabel.Text = "";
            ResetView();
            registryStatus.Text = $"无法读取登记服务 · {Failure(error)}";
        }
        finally
        {
            listing = false;
            if (!closed) Paint();
        }
    }

    private void ResetView()
    {
        ++view;
        loading = replaying = false;
        binding = null;
        bindingClient = null;
        data = null;
        snapshotList.ItemsSource = recordingList.ItemsSource = null;
        SetStatus("请选择登记服务。");
    }

    private async Task ReadView(bool clear = false)
    {
        if (closed || Busy) return;
        bool recordings = recordingSection;
        var previous = binding;
        var selectedSnapshot = clear ? null : (snapshotList.SelectedItem as ConfigSnapshotInfo)?.Id;
        var selectedRecording = clear ? null : (recordingList.SelectedItem as RecordingInfo)?.Id;
        ResetView();
        if (alias is not { } selected) { Paint(); return; }
        if (owner.RegisteredSettingsSource is not { } source)
        {
            SetStatus("本机 daemon 未连接。请连接后刷新当前分区。");
            Paint();
            return;
        }
        var generation = view;
        var unknown = pending;
        reviewed = false;
        loading = true;
        SetStatus("正在读取登记服务…");
        Paint();
        bool OwnsView() => !closed && view == generation;
        bool Current() => OwnsView() && owner.RegisteredSettingsSource == source;
        try
        {
            using var deadline = Deadline(75);
            var target = await source.BindRegisteredSettings(selected, deadline.Token);
            if (!Current()) return;
            if (unknown != null && !unknown.Binding.SameTarget(target))
                throw new DaemonInstanceChangedException();
            if (unknown == null && previous != null && !previous.SameTarget(target))
                result.Text = "";
            binding = target;
            bindingClient = source;
            target.RequireScope(recordings);
            var contents = await source.ReadRegisteredSettings(target, recordings, deadline.Token);
            if (!Current()) return;
            data = contents;
            snapshotList.ItemsSource = contents.Snapshots;
            recordingList.ItemsSource = contents.Recordings;
            snapshotList.SelectedItem = contents.Snapshots.FirstOrDefault(item => item.Id == selectedSnapshot);
            recordingList.SelectedItem = contents.Recordings.FirstOrDefault(item => item.Id == selectedRecording);
            SetStatus(recordings ? $"已连接 · {contents.Recordings.Length} 条录制" : $"已连接 · {contents.Snapshots.Length} 个配置快照");
            if (unknown != null)
            {
                reviewed = true;
                result.Text = $"{unknown.Change.Caption}结果待确认 · {unknown.Change.Observe(unknown.Before, contents)}。";
            }
        }
        catch (Exception error)
        {
            if (Current()) SetStatus(Failure(error));
        }
        finally
        {
            if (OwnsView())
            {
                loading = false;
                if (!Current()) SetStatus("本机 daemon 已变化。请刷新当前分区。");
                Paint();
            }
        }
    }

    private async Task Change(RegisteredSettingsChange change)
    {
        if (!Ready || Busy || pending != null || binding is not { } target ||
            bindingClient is not { } source || data is not { } before) return;
        var generation = view;
        RegisteredSettingsData? verified = null;
        int dispatched = 0;
        bool refreshAfter = false;
        writing = true;
        Paint();
        try
        {
            if (!await Confirm(change.Caption + "？", change.Describe(target), change.Caption))
            {
                if (!closed) result.Text = "操作已取消。";
                return;
            }
            VerifySource(source, generation);
            SetStatus("正在核对登记服务与目标…");
            using var deadline = Deadline(120);
            var current = await source.BindRegisteredSettings(target.Alias, deadline.Token);
            if (!target.SameTarget(current)) throw new DaemonInstanceChangedException();
            current.RequireScope(change.IsRecording);
            verified = await source.ReadRegisteredSettings(current, change.IsRecording, deadline.Token);
            VerifySource(source, generation);
            if (!change.TargetMatches(before, verified))
                throw new MonitorReadException(MonitorIssue.Changed);
            SetStatus("正在等待登记服务回执…");
            var receipt = await source.ChangeRegisteredSettings(current, change, deadline.Token, () =>
            {
                // Manage's final send callback can run off the dispatcher. It only checks
                // the main window's current client and records whether the send started.
                if (owner.RegisteredSettingsSource != source) throw new DaemonInstanceChangedException();
                Interlocked.Exchange(ref dispatched, 1);
            });
            if (closed) return;
            result.Text = $"{target.Alias} · {receipt}";
            if (change.Action == RegisteredSettingsAction.CreateSnapshot) snapshotLabel.Text = "";
            refreshAfter = true;
        }
        catch (Exception error)
        {
            if (closed) return;
            if (Volatile.Read(ref dispatched) != 0 && error is not DaemonApiException { StatusCode: < System.Net.HttpStatusCode.InternalServerError })
            {
                pending = new(target, change, verified!);
                reviewed = false;
                result.Text = $"{target.Alias} · {change.Caption}结果待确认。正在只读核对服务状态。";
                refreshAfter = true;
            }
            else
            {
                data = null;
                snapshotList.ItemsSource = recordingList.ItemsSource = null;
                result.Text = $"{change.Caption}未完成 · {Failure(error)}";
                SetStatus("请重新读取当前分区，再确认操作。");
            }
        }
        finally
        {
            writing = false;
            if (!closed)
            {
                if (refreshAfter) await ReadView();
                else Paint();
            }
        }
    }

    private async Task Replay()
    {
        if (!Ready || Busy || replaying || binding is not { } target || bindingClient is not { } source ||
            recordingList.SelectedItem is not RecordingInfo selected) return;
        var generation = view;
        replaying = true;
        Paint();
        try
        {
            using var deadline = Deadline(75);
            var content = await source.ReadRegisteredRecording(target, selected, deadline.Token);
            VerifySource(source, generation);
            new RecordingWindow(content.Info, content.Content, target.Alias).Activate();
            result.Text = $"{target.Alias} · 已打开录制回放";
        }
        catch (Exception error)
        {
            if (!closed && view == generation) result.Text = $"打开回放失败 · {Failure(error)}";
        }
        finally
        {
            if (!closed && view == generation) { replaying = false; Paint(); }
        }
    }

    private async Task Acknowledge()
    {
        if (Busy || !reviewed || pending is not { } unknown) return;
        if (!await Confirm("已核对登记服务状态？", $"{unknown.Binding.DisplayTarget}\n\n{result.Text}\n\n核对后可以重新编辑该服务。",
            "确认已核对")) return;
        if (closed || pending != unknown) return;
        pending = null;
        reviewed = false;
        result.Text = "已核对当前服务状态。";
        Paint();
    }

    private bool Ready => !closed && !loading && data != null && binding != null && bindingClient != null &&
        bindingClient == owner.RegisteredSettingsSource;

    private void VerifySource(DaemonClient source, long generation)
    {
        if (closed || view != generation || owner.RegisteredSettingsSource != source)
            throw new DaemonInstanceChangedException();
    }

    private CancellationTokenSource Deadline(int seconds)
    {
        var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        deadline.CancelAfter(TimeSpan.FromSeconds(seconds));
        return deadline;
    }

    private void Paint()
    {
        if (closed || painting) return;
        painting = true;
        bool canWrite = Ready && !Busy && !HasUnknown && !replaying && !listing;
        bool canSwitch = !Busy && !HasUnknown && !listing;
        bool hasSnapshot = snapshotList.SelectedItem is ConfigSnapshotInfo;
        bool hasRecording = recordingList.SelectedItem is RecordingInfo;
        services.IsEnabled = canSwitch && services.Items.Count > 0;
        refreshServices.IsEnabled = canSwitch;
        snapshotTab.IsEnabled = recordingTab.IsEnabled = canSwitch;
        snapshotTab.IsChecked = !recordingSection;
        recordingTab.IsChecked = recordingSection;
        snapshotsPane.Visibility = recordingSection ? Visibility.Collapsed : Visibility.Visible;
        recordingsPane.Visibility = recordingSection ? Visibility.Visible : Visibility.Collapsed;
        refresh.IsEnabled = alias != null && !Busy && !loading && !listing;
        review.Visibility = HasUnknown ? Visibility.Visible : Visibility.Collapsed;
        review.IsEnabled = Ready && reviewed && !Busy;
        close.IsEnabled = !Busy;
        snapshotLabel.IsEnabled = snapshotCreate.IsEnabled = canWrite && !recordingSection;
        snapshotRestore.IsEnabled = snapshotDelete.IsEnabled = canWrite && !recordingSection && hasSnapshot;
        recordingToggle.IsEnabled = canWrite && recordingSection && data?.Config != null;
        recordingDelete.IsEnabled = canWrite && recordingSection && hasRecording;
        recordingReplay.IsEnabled = Ready && recordingSection && hasRecording && !Busy && !replaying && !listing;
        snapshotList.IsEnabled = recordingList.IsEnabled = !Busy;
        recordingState.Text = data?.Config is { } config
            ? config.Enabled ? "录制已开启，适用于新终端会话。" : "录制已关闭。" : "";
        recordingToggle.Content = data?.Config is { } settings
            ? settings.Enabled ? "关闭录制…" : "开启录制…" : "更改录制开关…";
        detail.Text = recordingSection ? (recordingList.SelectedItem as RecordingInfo)?.Detail ?? "" :
            (snapshotList.SelectedItem as ConfigSnapshotInfo)?.ToString() ?? "";
        sourceLabel.Text = binding?.DisplayTarget ?? (alias == null ? "" : $"登记服务「{alias}」");
        AutomationProperties.SetHelpText(sourceLabel, sourceLabel.Text);
        AutomationProperties.SetHelpText(result, result.Text);
        AutomationProperties.SetHelpText(recordingState, recordingState.Text);
        painting = false;
    }

    private void SetStatus(string message)
    {
        status.Text = message;
        AutomationProperties.SetHelpText(status, message);
    }

    private async Task<bool> Confirm(string title, string message, string primary)
    {
        if (closed || prompt != null || root.XamlRoot == null) return false;
        var dialog = Id(new ContentDialog { XamlRoot = root.XamlRoot, Title = title,
            Content = Id(new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap, MaxWidth = 560 }, "ConfirmTarget"),
            PrimaryButtonText = primary, CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close }, "Confirm");
        prompt = dialog;
        Paint();
        try { return await dialog.ShowThemedAsync() == ContentDialogResult.Primary; }
        finally { prompt = null; if (!closed) Paint(); }
    }

    private static string Failure(Exception error) => error switch
    {
        DaemonApiException { Code: "remote_service_transport_required" } => "终端录制需要登记 HTTPS 或回环地址。",
        _ => DaemonClient.MonitorFailure(error) switch
        {
            MonitorIssue.Changed => "登记服务、daemon 实例或所选对象已变化。请刷新并重新选择。",
            MonitorIssue.Unsupported => "当前版本不支持登记服务设置。请更新本机和登记服务的 daemon。",
            MonitorIssue.Refused => "当前登记为只读或权限受限。查看或修改这些设置需要两端的完整管理员权限。",
            MonitorIssue.InvalidResponse => "登记服务返回的数据无法读取。",
            _ when error is InvalidOperationException or HttpRequestException { StatusCode: System.Net.HttpStatusCode.BadRequest } => error.Message,
            _ => "登记服务离线或未响应。请检查连接后刷新。"
        }
    };

    private static T Id<T>(T element, string name) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, "RegisteredSettings" + name);
        return element;
    }

    private static TextBlock Text(string name) => Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, name);
    private static Button Button(string label, string name) => Id(new Button { Content = label }, name);

    private static ActionRow Bar(params UIElement[] controls) => ActionRow.Create(controls);

    private static void Row(Grid grid, FrameworkElement element, GridLength height)
    {
        Grid.SetRow(element, grid.RowDefinitions.Count);
        grid.RowDefinitions.Add(new RowDefinition { Height = height });
        grid.Children.Add(element);
    }
}
