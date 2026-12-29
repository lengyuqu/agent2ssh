using System;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private sealed partial class ShellPeerPanel
    {
        private async Task Choose()
        {
            if (Working || !Visible) return;
            var menu = new MenuFlyout();
            if (Peer != null)
            {
                var clear = new MenuFlyoutItem { Text = "断开文件关联（保留 SSH 终端）" };
                AutomationProperties.SetAutomationId(clear, "LocalPeerDisconnect");
                clear.Click += (_, _) => Select(null);
                menu.Items.Add(clear);
            }
            choosing = true;
            var source = pane.Source;
            var revision = owner.HostRevision();
            var panelVersion = owner.filePanelRevision;
            try
            {
                if (owner.ShellOwnerReady(pane))
                {
                    ShellFilePeer Target(SharedHostRoute route, TerminalPane? ssh = null) =>
                        new(source.DiscoveryInstanceId!.Value, revision, pane.ViewId, pane.Session.Id!.Value,
                            pane.Session.Alias, route, ssh?.ViewId, ssh?.Session.Id);

                    void Option(ShellFilePeer target, string title, string id)
                    {
                        var item = new MenuFlyoutItem { Text = title };
                        AutomationProperties.SetAutomationId(item, id);
                        item.Click += (_, _) =>
                        {
                            if (!Visible || owner.filePanelRevision != panelVersion || owner.HostRevision() != revision)
                            {
                                owner.ReportFileStatus(pane, "窗格或服务已变化，请重新选择远端。");
                                return;
                            }
                            Select(target);
                        };
                        menu.Items.Add(item);
                    }

                    foreach (var ssh in owner.Panes.Where(p => p.Source == source && owner.FileApi(p) != null))
                        if (ssh.ExecutionRoute is { } route)
                            Option(Target(route, ssh), $"借用 SSH · {ssh.Label} · 窗格 {ssh.ViewId} · {route.Address}",
                                $"LocalPeerBorrow-{ssh.ViewId}");

                    if (source.SupportsIndependentSftp && source.Supports("sftp.managed_transfers"))
                    {
                        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(12));
                        await source.VerifyTerminalWorkspace(timeout.Token);
                        var hosts = await source.Hosts(timeout.Token);
                        var proxies = await source.Proxies(timeout.Token);
                        foreach (var route in IndependentFileHostTarget.Routes(hosts, proxies))
                            Option(Target(route), $"独立 SSH · {route.Host.Name} · {route.Address}",
                                $"LocalPeerIndependent-{route.Host.Name}");
                    }
                }
            }
            catch (Exception error) { owner.ReportFileStatus(pane, $"读取 SSH 清单失败 · {error.Message}"); }
            finally { choosing = false; Paint(); }
            if (!Visible || owner.filePanelRevision != panelVersion || owner.HostRevision() != revision) return;
            if (menu.Items.Count == 0) menu.Items.Add(new MenuFlyoutItem { Text = "没有可用的 SSH 窗格或独立连接", IsEnabled = false });
            menu.ShowAt(picker, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
        }

        private void Select(ShellFilePeer? peer)
        {
            if (Working || !Visible) return;
            remote.Reading?.Cancel();
            remote.Reading = null;
            remote.HasListing = false;
            remote.Entries = [];
            remote.Error = null;
            remote.Selection.Clear();
            visible = null;
            remoteRevision++;
            Peer = peer;
            pane.Files.Status = null;
            if (peer != null && !Bound)
            {
                Peer = null;
                pane.Files.Status = "原窗格或服务已变化，请重新选择远端。";
            }
            owner.PaintFiles(pane);
            if (Peer != null) _ = Navigate(".");
        }

        private async Task<TerminalFileListing> Read(ShellFilePeer peer, string directory, CancellationToken ct)
        {
            await owner.VerifyShellPeer(pane, peer, ct);
            if (peer.SshTerminal is Guid id)
                return await new TerminalFileApi(pane.Source, id).List(directory, ct);
            return await pane.Source.ListIndependentSftp(peer.Route, directory, ct);
        }

        internal void RefreshIfSettled()
        {
            if (remote.Settled && Bound && path.Text == remote.Path) _ = Navigate(remote.Path);
        }

        private async Task Navigate(string directory)
        {
            if (Peer is not { } peer || !Bound || pane.Files.Working) { Paint(); return; }
            if (remote.HasListing && !directory.StartsWith('/'))
                directory = remote.Path.TrimEnd('/') + "/" + directory;
            remote.Reading?.Cancel();
            using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(30));
            remote.Reading = stop;
            remote.SetDraft(directory);
            remote.Error = null;
            path.Text = directory;
            remoteRevision++;
            Paint();
            bool Current() => remote.Reading == stop && ReferenceEquals(Peer, peer) && !pane.Files.Closed;
            try
            {
                var result = await Read(peer, directory, stop.Token);
                if (!Current() || !Bound) return;
                bool edited = path.Text != directory;
                remote.SetListing(result, edited);
                if (!edited) path.Text = result.Path;
                visible = null;
            }
            catch (Exception error)
            {
                if (Current()) remote.Error = $"远端读取失败 · {error.Message}";
            }
            finally
            {
                if (Current()) { remote.Reading = null; Paint(); }
            }
        }

        private async Task Transfer(bool sending)
        {
            var files = pane.Files;
            if (!Visible || !Bound || Working || Peer is not { } peer || !files.Local.Settled ||
                !remote.Settled || path.Text != remote.Path) return;
            var selected = Selection(sending);
            if (selected.Length == 0) return;
            var capture = new ShellFileSelection(peer, sending,
                new(files.Local.Path, files.Local.Entries), new(remote.Path, remote.Entries),
                files.Local.Revision, remote.Revision, selectionRevision, listingRevision, remoteRevision, selected);
            long panelVersion = owner.filePanelRevision;
            bool Current() => Visible && panelVersion == owner.filePanelRevision && !files.Working && Bound &&
                path.Text == remote.Path && capture.Current(Peer, files.Local, remote, selectionRevision,
                    listingRevision, remoteRevision, Selection(sending));
            void Require()
            {
                if (!Current()) throw new IOException("原连接、目录或选择已变化，未派发。");
            }
            reviewing = true;
            Paint();
            try
            {
                using var check = new CancellationTokenSource(TimeSpan.FromSeconds(20));
                await owner.VerifyShellPeer(pane, peer, check.Token);
                Require();
                if (!peer.Borrowed)
                {
                    var remoteEndpoint = ManagedFileEndpoint.Remote(peer.Route);
                    var source = new ManagedFileBatchSource(sending ? ManagedFileEndpoint.Local : remoteEndpoint,
                        sending ? capture.Local.Path : capture.Remote.Path, selected, peer.Revision, DaemonInstanceLabel(pane.Source));
                    var message = await owner.PreviewIndependentTransferAsync(source,
                        sending ? remoteEndpoint : ManagedFileEndpoint.Local, sending ? capture.Remote.Path : capture.Local.Path,
                        Current, () => owner.DispatcherQueue.TryEnqueue(() =>
                        {
                            if (pane.Files.Closed || !ReferenceEquals(peer, Peer)) return;
                            if (sending && remote.Path == capture.Remote.Path) RefreshIfSettled();
                        }), peer);
                    if (!files.Closed && ReferenceEquals(Peer, peer)) owner.ReportFileStatus(pane, message);
                    return;
                }

                var binding = peer.Borrow(pane.Source.Endpoint.ToString(), pane.Source.Pid);
                string label = $"{pane.Label} ↔ {Destination}";
                var plan = PlanTransfer(files, selected, sending, remote);
                var reviewed = await owner.PreviewSerialTransfer(pane, plan, null, label);
                if (reviewed == null) return;
                Require();
                if (files.Task is { } previous && (previous.CanContinue || previous.CanVerify || previous.CanRestart) &&
                    !await owner.ConfirmTerminalAction("替换本窗格的传输记录？",
                        "先前任务仍可在工作区队列中核对。新任务不会续传或重发原请求。", "替换")) return;
                Require();

                // Validate source metadata and conflict decisions again after the modal prompt.
                using var verify = new CancellationTokenSource(TimeSpan.FromSeconds(30));
                var actualRemote = await Read(peer, capture.Remote.Path, verify.Token);
                var actualLocal = await Task.Run(() => WindowsTerminalFiles.List(capture.Local.Path), verify.Token);
                Require();
                if (!capture.Unchanged(actualLocal, actualRemote))
                    throw new IOException("源文件或同名目标已变化，请刷新两侧目录后重试。");
                var task = TransferTask.Create(binding, label, sending, reviewed.Local, reviewed.Remote,
                    reviewed.Entries, reviewed.Replacements, pane.Source.Supports("sftp.terminal.resume"));
                files.Task = task;
                await owner.RunTransferBatch(pane, new TerminalFileApi(pane.Source, binding.TerminalId), task, false);
            }
            catch (Exception error)
            {
                if (!files.Closed) owner.ReportFileStatus(pane, $"传输未开始 · {error.Message}");
            }
            finally { reviewing = false; Paint(); }
        }
    }
}
