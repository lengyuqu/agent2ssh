using System;
using System.IO;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    // A owns the browser and job, B owns its SSH session. Never install B as A's
    // FileApi: that would enable command insertion and unrelated SSH-only actions.
    private readonly ConditionalWeakTable<TerminalPane, ShellPeerPanel> shellPeers = new();

    partial void PaintLocalShellPeer(TerminalPane tab, ContentControl picker, ContentControl body, ref bool hasPeer,
        long selectionRevision, long listingRevision)
    {
        var panel = shellPeers.GetValue(tab, pane => new ShellPeerPanel(this, pane));
        panel.Mount(picker, body, selectionRevision, listingRevision);
        hasPeer = panel.Peer != null;
    }

    private bool ShellOwnerReady(TerminalPane tab) =>
        !closed && !exiting && tab.IsLocal && tab.IsShell && !tab.Files.Closed && tab.Source == client &&
        tab.Source.DiscoveryInstanceId is Guid instance && instance != Guid.Empty &&
        tab.Session.Instance == instance && tab.Session.Writable && tab.Session.Id is Guid id && id != Guid.Empty &&
        Panes.Contains(tab);

    private bool ShellPeerCurrent(TerminalPane tab, ShellFilePeer peer) =>
        ShellOwnerReady(tab) && shellPeers.TryGetValue(tab, out var panel) && ReferenceEquals(panel.Peer, peer) &&
        peer.OwnerMatches(tab.Source.DiscoveryInstanceId, HostRevision(), tab.ViewId, tab.Session.Id, tab.Session.Alias) &&
        (!peer.Borrowed || Panes.Any(p => p.Source == tab.Source && FileApi(p) != null &&
            peer.AttachmentMatches(p.ViewId, p.Session.Id, p.ExecutionRoute)));

    private async Task VerifyShellPeer(TerminalPane tab, ShellFilePeer peer, CancellationToken ct)
    {
        if (!ShellPeerCurrent(tab, peer)) throw new TransferConnectionLostException("原窗格或服务已失效，请重新连接远端。");
        await tab.Source.VerifyTerminalWorkspace(ct);
        await tab.Source.VerifySharedHostRoutes([peer.Route], ct);
        if (!ShellPeerCurrent(tab, peer)) throw new TransferConnectionLostException("原连接已变化，请重新选择远端。");
    }

    private FileTransferBinding? ActiveTransferBinding(TerminalPane tab)
    {
        if (!tab.IsShell) return CurrentFileBinding(tab);
        return shellPeers.TryGetValue(tab, out var panel) && panel.Peer is { Borrowed: true } peer &&
            ShellPeerCurrent(tab, peer) ? peer.Borrow(tab.Source.Endpoint.ToString(), tab.Source.Pid) : null;
    }

    private TerminalFileApi? TransferApi(TerminalPane tab) =>
        ActiveTransferBinding(tab) is { } binding ? new TerminalFileApi(tab.Source, binding.TerminalId) : null;

    private bool TransferStillBound(TerminalPane tab, TransferTask task) =>
        WorkspaceTransferModel.Owns(task.Binding, ActiveTransferBinding(tab));

    private void RefreshShellPeer(TerminalPane tab, ShellFilePeer? peer)
    {
        if (peer != null && ShellPeerCurrent(tab, peer) && shellPeers.TryGetValue(tab, out var panel))
            panel.RefreshIfSettled();
    }

    private sealed partial class ShellPeerPanel
    {
        private readonly MainWindow owner;
        private readonly TerminalPane pane;
        private readonly Button picker = Button("连接远端", "LocalShellConnectPeer");
        private readonly Grid body = new() { RowSpacing = 3 };
        private readonly Button up = Button("↑", "LocalPeerUp");
        private readonly Button go = Button("前往", "LocalPeerGo");
        private readonly Button upload = Button("上传 →", "LocalPeerUpload");
        private readonly Button download = Button("← 下载", "LocalPeerDownload");
        private readonly TextBox path = new() { MinWidth = 0, Padding = new Thickness(6, 3, 6, 3), MinHeight = 28 };
        private readonly ListView list = new() { SelectionMode = ListViewSelectionMode.Extended };
        private readonly TextBlock caption = new() { VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
        private readonly TerminalFileBrowser remote = new(".", true);
        private TerminalFileEntry[]? visible;
        private long selectionRevision, listingRevision, remoteRevision;
        private bool painting, reviewing, choosing;
        internal ShellFilePeer? Peer { get; private set; }
        private bool Visible => owner.FilesVisible(pane);
        private bool Working => pane.Files.Working || reviewing || choosing;
        private bool Bound => Peer != null && owner.ShellPeerCurrent(pane, Peer);
        private string Destination => Peer == null ? "" : Peer.Borrowed
            ? $"借用 SSH · {Peer.Route.Host.Name} · 窗格 {Peer.SshView}"
            : $"独立 SSH · {Peer.Route.Host.Name}";
        private TerminalFileEntry[] Selection(bool sending) => sending
            ? SelectedFiles(owner.FileLocalList) : list.SelectedItems.OfType<PeerRow>().Select(r => r.Entry).ToArray();

        private sealed record PeerRow(TerminalFileEntry Entry)
        {
            public string FileGlyph => Entry.FileGlyph;
            public string Name => Entry.Name;
            public string Detail => Entry.Detail;
            public string Modified => Entry.ModifiedDisplay;
            public override string ToString() => $"{Name}    {Detail}";
        }

        private static Button Button(string title, string id)
        {
            var button = new Button { Content = title, Padding = new Thickness(7, 3, 7, 3), MinHeight = 28, FontSize = 12 };
            AutomationProperties.SetAutomationId(button, id);
            return button;
        }

        private static Grid Bar(FrameworkElement center, Button first, Button last)
        {
            var row = new Grid { ColumnSpacing = 4 };
            foreach (var element in new FrameworkElement[] { first, center, last })
            {
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = element == center ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
                Grid.SetColumn(element, row.Children.Count);
                row.Children.Add(element);
            }
            return row;
        }

        internal ShellPeerPanel(MainWindow owner, TerminalPane pane)
        {
            this.owner = owner;
            this.pane = pane;
            AutomationProperties.SetAutomationId(path, "LocalPeerPath");
            AutomationProperties.SetName(path, "远端目录");
            AutomationProperties.SetName(up, "远端上一级");
            AutomationProperties.SetAutomationId(caption, "LocalPeerTarget");
            AutomationProperties.SetAutomationId(list, "LocalPeerList");
            AutomationProperties.SetName(list, "已连接的 SSH 目录");
            list.ItemTemplate = (DataTemplate)Application.Current.Resources["RegisteredFileTemplate"];
            list.ItemContainerStyle = (Style)Application.Current.Resources["FileListItemStyle"];
            UiTheme.ToolLists(list);
            foreach (var row in new FrameworkElement[] { Bar(path, up, go), list, Bar(caption, upload, download) })
            {
                body.RowDefinitions.Add(new RowDefinition { Height = row == list ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
                Grid.SetRow(row, body.Children.Count);
                body.Children.Add(row);
            }
            picker.Click += async (_, _) => await Choose();
            go.Click += async (_, _) => await Navigate(path.Text);
            up.Click += async (_, _) => await Navigate(WindowsTerminalFiles.Parent(true, remote.Path));
            path.KeyDown += async (_, e) =>
            {
                if (e.Key != VirtualKey.Enter) return;
                e.Handled = true;
                await Navigate(path.Text);
            };
            path.TextChanged += (_, _) =>
            {
                if (painting || remote.Draft == path.Text) return;
                remote.SetDraft(path.Text);
                Paint();
            };
            list.SelectionChanged += (_, _) => { if (!painting) { remoteRevision++; Paint(); } };
            list.DoubleTapped += async (_, _) =>
            {
                if (remote.Settled && Selection(false) is [{ Directory: true } entry])
                    await Navigate(WindowsTerminalFiles.Join(true, remote.Path, entry.Name));
            };
            upload.Click += async (_, _) => await Transfer(true);
            download.Click += async (_, _) => await Transfer(false);
        }

        internal void Mount(ContentControl header, ContentControl host, long selection, long listing)
        {
            selectionRevision = selection;
            listingRevision = listing;
            host.HorizontalContentAlignment = HorizontalAlignment.Stretch;
            host.VerticalContentAlignment = VerticalAlignment.Stretch;
            if (!ReferenceEquals(header.Content, picker)) header.Content = picker;
            if (!ReferenceEquals(host.Content, body)) host.Content = body;
            Paint();
        }

        private void Paint()
        {
            if (painting || !Visible) return;
            painting = true;
            try
            {
                bool bound = Bound;
                picker.Content = Peer == null ? "连接远端" : "切换远端";
                picker.IsEnabled = !Working && (Peer != null || owner.ShellOwnerReady(pane));
                if (Peer == null) { AutomationProperties.SetHelpText(picker, "选择已连接的 SSH 窗格或独立文件连接"); return; }
                string target = $"{Destination} · {Peer.Route.Address} · {remote.Path}";
                caption.Text = !bound ? "原连接已失效，请重新选择" :
                    remote.Reading != null ? "正在读取远端…" : remote.Error ?? target;
                ToolTipService.SetToolTip(caption, caption.Text);
                AutomationProperties.SetHelpText(caption, caption.Text);
                AutomationProperties.SetHelpText(path, FilePathHelp(remote));
                AutomationProperties.SetHelpText(picker, target);
                up.IsEnabled = go.IsEnabled = path.IsEnabled = bound && !Working;
                list.IsEnabled = bound && !Working && remote.Settled;
                var entries = remote.Visible(pane.Files.Filter, pane.Files.ShowHidden);
                if (visible == null || !visible.SequenceEqual(entries))
                {
                    visible = entries;
                    list.ItemsSource = entries.Select(e => new PeerRow(e)).ToArray();
                    remoteRevision++;
                }
                bool ready = list.IsEnabled && pane.Files.Local.Settled && path.Text == remote.Path;
                upload.IsEnabled = ready && Selection(true).Length > 0;
                download.IsEnabled = ready && Selection(false).Length > 0;
                SetFileActionTarget(upload, $"上传到 {target}");
                SetFileActionTarget(download, $"从 {target} 下载到 {pane.Files.Local.Path}");
            }
            finally { painting = false; }
        }
    }
}
