using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Controls.Primitives;
using Windows.System;

namespace Agent2SSHNative;

internal sealed partial class IndependentFilesPane
{
    private sealed record HostChoice(string Label, ManagedFileEndpoint Endpoint, DaemonClient? Client, bool Available = true)
    {
        public string DisplayLabel => Available ? Label : $"{Label}（原端点不可用）";
    }

    private readonly IndependentFilesWindow window;
    private readonly string id;
    private readonly ComboBox endpoint;
    private readonly TextBox path;
    private readonly TextBox search;
    private readonly ComboBox sort;
    private readonly TextBlock address;
    private readonly TextBlock status;
    private readonly ListView rows;
    private readonly Button go, up, refresh, open, preview, mkdir, rename, delete, lookup;
    private readonly Button quickOpen, quickRefresh;
    private readonly Flyout actionFlyout = new();
    private readonly Button more;
    private TerminalFileBrowser browser = new(WindowsTerminalFiles.Home(), false);
    private HostChoice active = new("本机", ManagedFileEndpoint.Local, null);
    private DaemonClient? listedClient;
    private long navigation, draftVersion;
    private bool painting, activeChange, readingPreview;
    private (DaemonClient Client, IndependentSftpBatch Batch)? pendingReceipt;

    internal Grid Root { get; }
    internal bool ActiveChange => activeChange;
    internal bool HasUnknown => pendingReceipt != null;
    internal bool HasWork => activeChange || HasUnknown;
    internal bool BusyForHostRedirect => activeChange || readingPreview;
    internal (long Navigation, long Draft) NavigationVersion => (navigation, draftVersion);
    internal long SelectionVersion { get; private set; }
    internal string EndpointSummary =>
        $"{active.DisplayLabel} · {browser.Path}" + (browser.Settled ? "" : "（路径待确认）");
    internal TerminalFileEntry[] Selected => rows.SelectedItems.OfType<ListViewItem>()
        .Select(item => item.Tag).OfType<TerminalFileEntry>().OrderBy(item => item.Name, StringComparer.Ordinal).ToArray();
    internal IndependentFileLocation? CurrentLocation => !window.ClosedWindow && browser.Settled &&
        ReferenceEquals(listedClient, window.CurrentDaemon) &&
        active.Available && (!active.Endpoint.IsRemote || ReferenceEquals(active.Client, listedClient))
        ? new(listedClient, active.Endpoint, browser.Path, navigation, draftVersion)
        : null;

    internal IndependentFilesPane(IndependentFilesWindow window, string heading, string id)
    {
        this.window = window;
        this.id = id;
        Root = Id(new Grid
        {
            RowSpacing = 7, Padding = new Thickness(10), CornerRadius = new CornerRadius(10),
            Background = UiTheme.SharedBrush("SettingsCardBrush", UiTheme.CurrentPalette.SettingsCard),
            BorderBrush = UiTheme.EdgeBrush, BorderThickness = new Thickness(1)
        }, "");
        endpoint = Id(new ComboBox
        {
            DisplayMemberPath = nameof(HostChoice.DisplayLabel),
            HorizontalAlignment = HorizontalAlignment.Stretch, MinWidth = 0
        }, "Endpoint");
        AutomationProperties.SetName(endpoint, heading + "文件端点");
        address = Text("Address");
        path = Id(new TextBox { Text = browser.Path, MinWidth = 0 }, "Path");
        AutomationProperties.SetName(path, heading + "目录路径");
        search = Id(new TextBox { PlaceholderText = "筛选文件名", MinWidth = 0 }, "Search");
        AutomationProperties.SetName(search, heading + "筛选文件名");
        sort = Id(new ComboBox { ItemsSource = new[] { "名称 ↑", "名称 ↓", "大小 ↑", "大小 ↓", "修改时间 ↑", "修改时间 ↓" },
            SelectedIndex = 0 }, "Sort");
        status = Text("Status");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        status.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) =>
        {
            status.Visibility = status.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            ToolTipService.SetToolTip(status, status.Text);
        });
        status.Visibility = Visibility.Collapsed;
        rows = Id(new ListView { SelectionMode = ListViewSelectionMode.Extended }, "Entries");
        AutomationProperties.SetName(rows, heading + "文件列表");
        go = Button("前往", "Go");
        up = Button("上级", "Up");
        refresh = Button("刷新", "Refresh");
        open = Button("打开", "Open");
        quickOpen = Button("打开", "OpenInline");
        quickRefresh = Button("刷新", "RefreshInline");
        preview = Button("预览", "Preview");
        editButton = Button("编辑", "Edit");
        mkdir = Button("新建目录", "Mkdir");
        rename = Button("重命名", "Rename");
        delete = Button("删除", "Delete");
        lookup = Button("查询回执", "Lookup");
        lookup.Visibility = Visibility.Collapsed;
        more = Button("更多…", "More");
        AutomationProperties.SetName(more, heading + "更多文件操作");
        address.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) => ToolTipService.SetToolTip(address, address.Text));

        UiTheme.ToolActions(primary: [open, quickOpen], quiet: [refresh, quickRefresh, up, more], danger: [delete]);
        UiTheme.ToolStatus(status);
        address.Foreground = UiTheme.Text2Brush;
        address.FontSize = 12;
        path.FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Cascadia Mono");
        path.FontSize = 12;
        rows.Background = UiTheme.SharedBrush("SettingsInsetSurfaceBrush", UiTheme.CurrentPalette.SettingsInsetSurface);
        rows.CornerRadius = new CornerRadius(8);
        rows.Padding = new Thickness(3);
        Add(EndpointControls(heading));
        Add(FilePathControls());
        Add(FileFilterControls());
        Add(ActionControls());
        Root.SizeChanged += (_, e) =>
        {
            LayoutActions(e.NewSize.Width);
            bool tight = e.NewSize.Height < 475;
            Root.RowSpacing = tight ? 3 : 7;
            Root.Padding = new Thickness(tight ? 5 : 10);
            if (tight == compactRows) return;
            compactRows = tight;
            foreach (ListViewItem item in rows.Items) SetRowDensity(item);
        };
        Add(status);
        Add(FileRowCells(null));
        Add(rows, fills: true);
        rows.SizeChanged += (_, _) =>
        {
            if (rows.ActualHeight > 0 && rows.SelectedItem is ListViewItem item)
                rows.ScrollIntoView(item);
        };
        endpoint.ItemsSource = new[] { active };
        endpoint.SelectedIndex = 0;
        address.Text = active.Endpoint.Title;

        endpoint.SelectionChanged += async (_, _) =>
        {
            if (painting || endpoint.SelectedItem is not HostChoice choice || choice == active) return;
            if (!choice.Available)
            {
                painting = true;
                endpoint.SelectedItem = active;
                painting = false;
                return;
            }
            Switch(choice);
            await Load(browser.Draft);
        };
        // Invalidate the outstanding listing synchronously. Its response can be
        // queued ahead of TextChanged and must not overwrite a newly typed path.
        path.TextChanging += (_, _) =>
        {
            if (painting || string.Equals(path.Text, browser.Draft, StringComparison.Ordinal)) return;
            StopRead();
            browser.SetDraft(path.Text);
            status.Text = "按 Enter 或点击「前往」读取目录。";
            draftVersion++;
            UpdateButtons();
        };
        path.KeyDown += async (_, args) =>
        {
            if (args.Key == VirtualKey.Enter && go.IsEnabled)
            {
                args.Handled = true;
                await Navigate(path.Text);
            }
        };
        go.Click += async (_, _) => await Navigate(path.Text);
        up.Click += async (_, _) => await Load(WindowsTerminalFiles.Parent(active.Endpoint.IsRemote, browser.Path));
        refresh.Click += async (_, _) => { CloseActions(); await Refresh(); };
        quickRefresh.Click += async (_, _) => await Refresh();
        search.TextChanged += (_, _) => ViewChanged();
        sort.SelectionChanged += (_, _) =>
        {
            if (sort.SelectedIndex < 0) return;
            browser.Sort = new((FileSortKey)(sort.SelectedIndex / 2), sort.SelectedIndex % 2 == 1);
            ViewChanged();
        };
        rows.SelectionChanged += (_, _) =>
        {
            if (painting) return;
            SelectionVersion++;
            UpdateButtons();
        };
        rows.KeyDown += async (_, args) =>
        {
            if (args.Key != VirtualKey.Enter) return;
            if (open.IsEnabled)
            {
                args.Handled = true;
                await OpenDirectory();
            }
            else if (preview.IsEnabled)
            {
                args.Handled = true;
                await Preview();
            }
        };
        rows.DoubleTapped += async (_, _) =>
        {
            if (open.IsEnabled) await OpenDirectory();
            else if (preview.IsEnabled) await Preview();
        };
        open.Click += async (_, _) => { CloseActions(); await OpenDirectory(); };
        quickOpen.Click += async (_, _) => await OpenDirectory();
        preview.Click += async (_, _) => await Preview();
        editButton.Click += (_, _) => EditSelected();
        mkdir.Click += async (_, _) => { CloseActions(); await Change(IndependentFileChange.Mkdir); };
        rename.Click += async (_, _) => { CloseActions(); await Change(IndependentFileChange.Rename); };
        delete.Click += async (_, _) => { CloseActions(); await Change(IndependentFileChange.Delete); };
        lookup.Click += async (_, _) => await CheckReceipt();
    }

    private bool compactRows;

    private void SetRowDensity(ListViewItem item)
    {
        item.MinHeight = compactRows ? 26 : 32;
        item.Padding = new Thickness(8, compactRows ? 2 : 5, 8, compactRows ? 2 : 5);
    }

    private Grid EndpointControls(string heading)
    {
        var controls = new Grid { ColumnSpacing = 5 };
        controls.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        controls.ColumnDefinitions.Add(new() { Width = new GridLength(3, GridUnitType.Star) });
        controls.ColumnDefinitions.Add(new() { Width = new GridLength(2, GridUnitType.Star) });
        controls.Children.Add(new TextBlock { Text = heading, VerticalAlignment = VerticalAlignment.Center });
        Grid.SetColumn(endpoint, 1);
        controls.Children.Add(endpoint);
        void ShowAddress()
        {
            bool show = active.Endpoint.IsRemote || !string.Equals(active.DisplayLabel, address.Text, StringComparison.Ordinal);
            address.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
            controls.ColumnDefinitions[2].Width = show ? new GridLength(2, GridUnitType.Star) : new GridLength(0);
        }
        address.RegisterPropertyChangedCallback(TextBlock.TextProperty, (_, _) => ShowAddress());
        ShowAddress();
        Grid.SetColumn(address, 2);
        controls.Children.Add(address);
        return controls;
    }

    private StackPanel ActionControls()
    {
        var extra = new StackPanel { Spacing = 4, MinWidth = 150 };
        foreach (var item in new[] { open, refresh, chooseDirectory, pickFiles, mkdir, rename, delete })
        {
            item.HorizontalAlignment = HorizontalAlignment.Stretch;
            extra.Children.Add(item);
        }

        actionFlyout.Placement = FlyoutPlacementMode.Top;
        actionFlyout.Content = new ScrollViewer
        {
            Content = extra, MaxHeight = 320,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        more.Flyout = actionFlyout;

        var toolbar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        foreach (var item in new[] { quickOpen, quickRefresh, preview, editButton, lookup, more })
            toolbar.Children.Add(item);
        LayoutActions(0);
        return toolbar;
    }

    private void LayoutActions(double width)
    {
        SetActionVisibility(quickOpen, open, width >= 340);
        SetActionVisibility(quickRefresh, refresh, width >= 440);
    }

    private void SetActionVisibility(Button inline, Button overflow, bool inlineVisible)
    {
        if (!inlineVisible && inline.FocusState != FocusState.Unfocused)
            more.Focus(FocusState.Programmatic);
        if (inlineVisible && overflow.FocusState != FocusState.Unfocused)
            CloseActions();
        // Flyout content has a separate visual root. Both controls keep a permanent
        // parent so crossing a width breakpoint only changes their visibility.
        inline.Visibility = inlineVisible ? Visibility.Visible : Visibility.Collapsed;
        overflow.Visibility = inlineVisible ? Visibility.Collapsed : Visibility.Visible;
    }

    private void CloseActions()
    {
        if (actionFlyout.IsOpen) actionFlyout.Hide();
    }

    internal Task Start()
    {
        UpdateButtons();
        return Load(browser.Draft);
    }

    internal void SetHosts(SharedHostRoute[] routes, DaemonClient client)
    {
        var choices = routes.Select(route => new HostChoice(route.Host.Name, ManagedFileEndpoint.Remote(route), client))
            .Prepend(new HostChoice("本机", ManagedFileEndpoint.Local, null)).ToList();
        var matching = choices.FindIndex(choice => choice.Endpoint.Route is { } route
            ? IsBoundTo(client, route)
            : !active.Endpoint.IsRemote);
        if (matching >= 0)
        {
            active = active with { Available = true };
            choices[matching] = active;
        }
        else
        {
            // A refreshed catalog may include a different route for this same alias.
            // Keep the pane and its directory bound to the original endpoint.
            if (active.Available) { StopRead(); navigation++; listedClient = null; }
            active = active with { Available = false };
            choices.Add(active);
            if (!HasWork) status.Text = "原主机或 daemon 实例已变化。请核对后重新选择端点。";
        }
        ShowHostChoices(choices);
    }

    internal bool HasHost(DaemonClient source, SharedHostRoute route) => active.Available && IsBoundTo(source, route);

    private bool IsBoundTo(DaemonClient source, SharedHostRoute route) =>
        ReferenceEquals(active.Client, source) && active.Endpoint.Route is { } previous &&
        IndependentFileHostTarget.SameRoute(previous, route);

    internal void UseHost(DaemonClient source, SharedHostRoute route)
    {
        var choices = ((IEnumerable<HostChoice>)endpoint.ItemsSource)
            .Where(choice => choice.Available && (!choice.Endpoint.IsRemote || choice.Label != route.Host.Name)).ToList();
        var chosen = new HostChoice(route.Host.Name, ManagedFileEndpoint.Remote(route), source);
        choices.Add(chosen);
        Switch(chosen);
        ShowHostChoices(choices);
    }

    internal void FocusPath() => path.Focus(FocusState.Programmatic);

    private void ShowHostChoices(IEnumerable<HostChoice> choices)
    {
        painting = true;
        endpoint.ItemsSource = choices;
        endpoint.SelectedItem = active;
        painting = false;
        UpdateButtons();
    }

    private void Switch(HostChoice choice)
    {
        StopRead();
        navigation++;
        active = choice;
        listedClient = null;
        browser = new(choice.Endpoint.IsRemote ? "." : WindowsTerminalFiles.Home(), choice.Endpoint.IsRemote)
        {
            Sort = browser.Sort
        };
        address.Text = choice.Endpoint.Route is { } route
            ? (choice.Client != null ? $"{route.Address} · {route.ChainSummary()}" : $"{route.Address} · 主机不可用")
            : "本机 Windows";
        ShowPath();
        ShowEntries(preserveSelection: false);
    }

    private Task Navigate(string requested)
    {
        if (activeChange) return Task.CompletedTask;
        if (active.Endpoint.IsRemote && browser.HasListing && !requested.StartsWith('/') && requested.Length > 0)
            requested = browser.Path.TrimEnd('/') + "/" + requested;
        return Load(requested);
    }

    internal Task Refresh() => activeChange ? Task.CompletedTask :
        Load(browser.HasListing ? browser.Path : browser.Draft);

    internal void StopRead()
    {
        var read = browser.Reading;
        browser.Reading = null;
        read?.Cancel();
    }

    private async Task<TerminalFileListing> Read(HostChoice choice, DaemonClient? client, string directory,
        CancellationToken ct)
    {
        if (choice.Endpoint.Route is not { } route)
            return await Task.Run(() => WindowsTerminalFiles.List(directory), ct);
        if (!choice.Available || client == null || !ReferenceEquals(choice.Client, client))
            throw new IOException("已配置的 SSH 路由不可用，请刷新主机。");
        return await client.ListIndependentSftp(route, directory, ct);
    }

    private async Task Load(string requested, string? message = null)
    {
        if (window.ClosedWindow) return;
        StopRead();
        long generation = ++navigation;
        var client = window.CurrentDaemon;
        var choice = active;
        bool preserveSelection = browser.HasListing && requested == browser.Path &&
            ReferenceEquals(client, listedClient);
        using var read = CancellationTokenSource.CreateLinkedTokenSource(window.Lifetime);
        var ct = read.Token;
        browser.Reading = read;
        browser.Error = null;
        browser.SetDraft(requested);
        ShowPath();
        if (!preserveSelection) ClearEntries();
        status.Text = "正在读取目录…";
        UpdateButtons();
        bool OwnsRead() => !window.ClosedWindow && generation == navigation && ReferenceEquals(read, browser.Reading);

        try
        {
            if (string.IsNullOrWhiteSpace(requested) || requested.Any(char.IsControl))
                throw new IOException("请输入有效的目录路径。");
            var listing = await Read(choice, client, requested, ct);
            if (!OwnsRead()) return;
            if (!ReferenceEquals(client, window.CurrentDaemon))
                throw new IOException("本机 daemon 实例已变化，请刷新目录。");
            listedClient = client;
            browser.SetListing(listing, preserveDraft: false);
            ShowPath();
            ShowEntries(preserveSelection);
            status.Text = message ?? (listing.Entries.Length == 0 ? "目录为空" : $"共 {listing.Entries.Length} 项");
        }
        catch (Exception ex)
        {
            if (!OwnsRead()) return;
            browser.Error = SharedCoreModel.ErrorText(ex);
            status.Text = $"读取目录失败 · {browser.Error} · 可修改路径后重试。";
        }
        finally
        {
            if (OwnsRead())
            {
                browser.Reading = null;
                UpdateButtons();
            }
        }
    }

    private void ClearEntries()
    {
        browser.HasListing = false;
        browser.Entries = [];
        ShowEntries(preserveSelection: false);
    }

    private void ShowEntries(bool preserveSelection = true)
    {
        var selected = preserveSelection ? Selected : [];
        painting = true;
        rows.Items.Clear();
        foreach (var entry in browser.Visible(search.Text, showHidden: true).Where(FileTypeMatches))
        {
            var cells = FileRowCells(entry);
            var item = Id(new ListViewItem { Content = cells, Tag = entry }, "Entry:" + entry.Name);
            AutomationProperties.SetName(item, entry.Name);
            SetRowDensity(item);
            BindDragRow(cells, item, entry);
            rows.Items.Add(item);
            if (selected.Contains(entry)) rows.SelectedItems.Add(item);
        }
        painting = false;
        if (!selected.SequenceEqual(Selected)) SelectionVersion++;
        UpdateButtons();
    }

    private void ShowPath()
    {
        painting = true;
        path.Text = browser.Draft;
        painting = false;
    }

    private void UpdateButtons()
    {
        if (window.ClosedWindow) return;
        bool settled = CurrentLocation != null;
        var client = window.CurrentDaemon;
        var selected = Selected;
        bool remote = active.Endpoint.IsRemote;
        bool writable = settled && !HasWork && client != null && (!remote || client.SupportsIndependentSftpChanges);
        endpoint.IsEnabled = path.IsEnabled = search.IsEnabled = sort.IsEnabled = !activeChange;
        rows.IsEnabled = settled && !activeChange;
        go.IsEnabled = refresh.IsEnabled = quickRefresh.IsEnabled = !activeChange;
        up.IsEnabled = settled && !activeChange && WindowsTerminalFiles.Parent(remote, browser.Path) != browser.Path;
        open.IsEnabled = quickOpen.IsEnabled = settled && !activeChange && selected is [{ Directory: true }];
        preview.IsEnabled = settled && !activeChange && !readingPreview && selected is [{ Regular: true }] &&
            (!remote || client?.Supports("sftp.content.bound_route") == true);
        mkdir.IsEnabled = writable && (!remote || client?.Supports("sftp.mkdir_exclusive") == true);
        rename.IsEnabled = writable && selected is [{ Transferable: true }];
        delete.IsEnabled = writable && selected.Length is > 0 and <= IndependentSftpBatch.ItemLimit &&
            selected.All(item => item.Transferable);
        lookup.Visibility = pendingReceipt == null ? Visibility.Collapsed : Visibility.Visible;
        lookup.IsEnabled = pendingReceipt != null && !activeChange;
        UpdateEditButton(settled, selected);
        UpdateFileChoiceButtons();
        window.UpdateCopyButtons();
    }

    private Task OpenDirectory() => CurrentLocation is { } location && Selected is [{ Directory: true } entry]
        ? Load(location.Join(entry.Name)) : Task.CompletedTask;

    private async Task Preview()
    {
        if (readingPreview || CurrentLocation is not { } location || Selected is not [{ Regular: true } entry]) return;
        long selected = SelectionVersion;
        readingPreview = true;
        UpdateButtons();
        status.Text = "正在读取文本预览…";
        try
        {
            if (entry.Size > IndependentSftpRead.Limit) throw new IOException("文件超过 1 MiB 预览上限。");
            string file = location.Join(entry.Name);
            string text;
            if (location.Endpoint.Route is { } route && location.Client is { } client)
            {
                var reply = await client.ReadIndependentSftp(route, file, window.Lifetime);
                text = reply.Text(file, entry);
            }
            else
            {
                var listing = await Read(active, location.Client, location.Directory, window.Lifetime);
                if (CurrentLocation != location || !location.VerifyListing(listing, [entry]))
                    throw new IOException("文件已变化，请刷新后重新选择。");
                var reply = await Task.Run(() => MainWindow.IndependentFilesLocalPreview(file, window.Lifetime),
                    window.Lifetime);
                if (!reply.Ok) throw new IOException(reply.Truncated ? "文件超过 1 MiB 预览上限。" : "只能预览普通 UTF-8 文本。");
                text = reply.Content ?? "";
            }

            if (!window.ClosedWindow && CurrentLocation == location && selected == SelectionVersion)
            {
                status.Text = $"文本预览已读取 · {entry.Name}";
                var body = Id(new TextBox
                {
                    IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
                    Width = 470, MaxHeight = 360, Text = text
                }, "PreviewText");
                await window.ShowPrompt(new ContentDialog
                {
                    Title = $"文本预览 · {entry.Name}",
                    Content = new StackPanel
                    {
                        Spacing = 7, Children = { new TextBlock
                        {
                            Text = $"{location.Endpoint.Title} · {file}", TextWrapping = TextWrapping.Wrap
                        }, body }
                    },
                    CloseButtonText = "关闭", CloseButtonStyle = DialogButtonStyle("ClosePreview")
                });
            }
        }
        catch (Exception ex)
        {
            if (!window.ClosedWindow && CurrentLocation == location && selected == SelectionVersion)
                status.Text = $"无法预览 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            readingPreview = false;
            UpdateButtons();
        }
    }

    private async Task Change(IndependentFileChange action)
    {
        if (HasWork || CurrentLocation is not { Client: { } daemon } location) return;
        var entries = action == IndependentFileChange.Mkdir ? [] : Selected;
        if (action == IndependentFileChange.Rename && entries is not [{ Transferable: true }] ||
            action == IndependentFileChange.Delete && (entries.Length is 0 or > IndependentSftpBatch.ItemLimit ||
                entries.Any(entry => !entry.Transferable))) return;
        var edit = new IndependentFileEdit(action, location, entries, SelectionVersion);
        var label = action switch
        {
            IndependentFileChange.Mkdir => "新建目录", IndependentFileChange.Rename => "重命名", _ => "删除"
        };
        var summary = new StackPanel { Spacing = 8 };
        summary.Children.Add(new TextBlock
        {
            Text = $"{location.Endpoint.Title} · {location.Directory}", TextWrapping = TextWrapping.Wrap
        });
        var name = Id(new TextBox { Header = "名称", Text = action == IndependentFileChange.Rename ? entries[0].Name : "" },
            "MutationName");
        if (edit.NeedsName) summary.Children.Add(name);
        else
        {
            if (entries.Any(entry => entry.Directory))
                summary.Children.Add(new TextBlock { Text = "所选目录及其内容将被永久删除。" });
            summary.Children.Add(new ScrollViewer
            {
                MaxHeight = 160, Content = new TextBlock { Text = string.Join("\n", entries.Select(item => item.Name)) }
            });
        }
        var dialog = Id(new ContentDialog
        {
            Title = action == IndependentFileChange.Delete ? "确认删除文件" : label,
            Content = summary, PrimaryButtonText = label, CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close, IsPrimaryButtonEnabled = edit.ValidName(name.Text),
            PrimaryButtonStyle = DialogButtonStyle("ConfirmMutation"),
            CloseButtonStyle = DialogButtonStyle("CancelMutation")
        }, "MutationDialog");
        name.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = edit.ValidName(name.Text);
        if (await window.ShowPrompt(dialog) != ContentDialogResult.Primary) return;

        bool Current() => CurrentLocation == location && (action == IndependentFileChange.Mkdir ||
            SelectionVersion == edit.SelectionVersion && Selected.SequenceEqual(edit.Entries));
        if (!Current())
        {
            if (!window.ClosedWindow) status.Text = "文件端点、目录或选区已变化，操作已取消。";
            return;
        }

        activeChange = true;
        UpdateButtons();
        string? result = null;
        IndependentSftpBatch? batch = null;
        int sent = 0;
        try
        {
            status.Text = $"正在核对{label}目标…";
            var requests = edit.Requests(name.Text);
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(window.Lifetime);
            deadline.CancelAfter(TimeSpan.FromMinutes(3));
            var ct = deadline.Token;
            await daemon.Verify(ct);
            var latest = await Read(active, daemon, location.Directory, ct);
            var proposedName = edit.NeedsName ? name.Text : null;
            if (!Current() || !location.VerifyListing(latest, entries, proposedName))
                throw new IOException("目录、所选文件或拟用名称已变化，请刷新后重新选择。");
            ct.ThrowIfCancellationRequested();

            if (location.Endpoint.IsRemote)
            {
                batch = edit.RemoteBatch(requests);
                status.Text = $"正在{label} · 批次 {batch.BatchId:D}；如需审批，请在主窗口处理。";
                var report = await daemon.ChangeIndependentSftp(batch, () => Interlocked.Exchange(ref sent, 1), ct);
                result = batch.Outcome(report);
                if (result == null) pendingReceipt = (daemon, batch);
            }
            else
            {
                int completed = await Task.Run(() =>
                {
                    foreach (var request in requests) WindowsTerminalFiles.Change(request);
                    return requests.Length;
                }, ct);
                result = $"{label}已完成 · {completed} 项";
            }
        }
        catch (Exception ex)
        {
            if (batch != null && Volatile.Read(ref sent) != 0 && ex is not HttpRequestException { StatusCode: not null })
                pendingReceipt = (daemon, batch);
            else result = $"{label}失败 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            activeChange = false;
            if (!window.ClosedWindow)
            {
                if (pendingReceipt != null)
                    ShowUnknown(label);
                else if (Current() && result != null)
                    await Load(location.Directory, result);
                else if (result != null)
                    status.Text = result;
                UpdateButtons();
            }
        }
    }

    private async Task CheckReceipt()
    {
        if (activeChange || pendingReceipt is not { } pending) return;
        if (window.CurrentDaemon is not { } current || !pending.Client.SameSession(current))
        {
            status.Text = $"原 daemon 已变化，无法查询批次 {pending.Batch.BatchId:D}。结果仍待确认。";
            return;
        }
        activeChange = true;
        UpdateButtons();
        try
        {
            var report = await current.SftpBatchStatus(pending.Batch.BatchId, window.Lifetime);
            if (window.ClosedWindow) return;
            if (pending.Batch.Outcome(report) is { } result)
            {
                pendingReceipt = null;
                var location = CurrentLocation;
                if (location != null) await Load(location.Directory, result);
                else status.Text = result;
            }
            else ShowUnknown("文件操作");
        }
        catch (Exception ex)
        {
            if (!window.ClosedWindow)
                status.Text = $"批次 {pending.Batch.BatchId:D} 结果待确认 · {SharedCoreModel.ErrorText(ex)}";
        }
        finally
        {
            activeChange = false;
            UpdateButtons();
        }
    }

    private void ShowUnknown(string label) =>
        status.Text = $"{label}结果待确认 · 批次 {pendingReceipt!.Value.Batch.BatchId:D} · 请查询回执。";

    private Style DialogButtonStyle(string suffix)
    {
        var style = new Style(typeof(Button));
        style.Setters.Add(new Setter(AutomationProperties.AutomationIdProperty, id + suffix));
        return style;
    }

    private T Id<T>(T element, string suffix) where T : FrameworkElement =>
        IndependentFilesWindow.Id(element, id + suffix);

    private Button Button(string label, string suffix) => IndependentFilesWindow.Button(label, id + suffix);

    private TextBlock Text(string suffix) => Id(new TextBlock
    {
        TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center
    }, suffix);

    private void Add(FrameworkElement child, bool fills = false)
    {
        Grid.SetRow(child, Root.RowDefinitions.Count);
        Root.RowDefinitions.Add(new RowDefinition { Height = fills ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        Root.Children.Add(child);
    }
}
