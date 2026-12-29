using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private enum AdvancedSftpOperation { Stat, Search, Link, Resolve }

    private sealed class AdvancedSftpSession(TerminalPane pane, AdvancedSftpScope scope, AdvancedSftpPanel view)
    {
        internal readonly TerminalPane Pane = pane;
        internal readonly AdvancedSftpScope Scope = scope;
        internal string Directory => Scope.Directory;
        internal string[] Paths => Scope.Paths;
        internal readonly AdvancedSftpPanel View = view;
        internal readonly AdvancedSftpApi Api = new(pane.Source, scope.Binding.TerminalId);
        internal readonly CancellationTokenSource Lifetime = new();
        internal readonly AdvancedSftpModeDraft Draft = new();
        internal SharedHostRoute? Route;
        internal bool Busy;
    }

    private AdvancedSftpSession? advancedSftp;

    private bool AdvancedCurrent(AdvancedSftpSession session)
    {
        var browser = session.Pane.Files.Remote;
        return advancedSftp == session && FilesVisible(session.Pane) && browser.Settled &&
            session.Pane.Source.Supports(AdvancedSftpApi.Capability) && CurrentFileBinding(session.Pane) is { } binding &&
            session.Scope.Matches(binding, filePanelRevision, browser.Path, browser.Revision, AdvancedPaths(browser.Path));
    }

    private string[] AdvancedPaths(string directory) => SelectedFiles(FileRemoteList).Select(entry => entry.Name)
        .Where(WindowsTerminalFiles.IsRemoteName).Order(StringComparer.Ordinal)
        .Select(name => WindowsTerminalFiles.Join(true, directory, name)).ToArray();

    private void UpdateAdvancedSftp(TerminalPane pane)
    {
        if (advancedSftp is { } session && !AdvancedCurrent(session)) CloseAdvancedSftp(false);
        bool capable = pane.Source.Supports(AdvancedSftpApi.Capability);
        bool available = FileApi(pane) != null && pane.Files.Remote.Settled && pane.Files.Remote.Path.StartsWith('/');
        var selection = SelectedFiles(FileRemoteList);
        bool validNames = selection.All(item => WindowsTerminalFiles.IsRemoteName(item.Name));
        FileAdvancedMenu.IsEnabled = capable && available;
        FileAdvancedMenu.Content = capable ? "高级…" : "高级不可用";
        FileAdvancedStat.IsEnabled = validNames && selection.Length is >= 1 and <= AdvancedSftpModel.SelectionLimit;
        FileAdvancedReadlink.IsEnabled = selection is [ { Kind: "symlink" } ];
        FileAdvancedResolve.IsEnabled = validNames && selection.Length <= 1;
        string tip = !capable ? "当前 daemon 未声明 sftp.terminal.advanced，高级 SFTP 不可用" :
            !available ? "终端连接成功且目录读取完成后可用" : "在当前终端附件上搜索、检查权限或解析远端路径";
        ToolTipService.SetToolTip(FileAdvancedMenu, tip);
        AutomationProperties.SetHelpText(FileAdvancedMenu, tip);
    }

    internal void OpenAdvancedStat(object sender, RoutedEventArgs e) => OpenAdvancedSftp(AdvancedSftpOperation.Stat);
    internal void OpenAdvancedSearch(object sender, RoutedEventArgs e) => OpenAdvancedSftp(AdvancedSftpOperation.Search);
    internal void OpenAdvancedLink(object sender, RoutedEventArgs e) => OpenAdvancedSftp(AdvancedSftpOperation.Link);
    internal void OpenAdvancedResolve(object sender, RoutedEventArgs e) => OpenAdvancedSftp(AdvancedSftpOperation.Resolve);

    private void OpenAdvancedSftp(AdvancedSftpOperation operation)
    {
        if (currentPane is not { } pane || !FilesVisible(pane) || !FileAdvancedMenu.IsEnabled ||
            CurrentFileBinding(pane) is not { } binding) return;
        var browser = pane.Files.Remote;
        var paths = AdvancedPaths(browser.Path);
        if (paths.Length != FileRemoteList.SelectedItems.Count ||
            (operation == AdvancedSftpOperation.Stat && !FileAdvancedStat.IsEnabled) ||
            (operation == AdvancedSftpOperation.Link && !FileAdvancedReadlink.IsEnabled) ||
            (operation == AdvancedSftpOperation.Resolve && !FileAdvancedResolve.IsEnabled)) return;
        string title = operation switch
        {
            AdvancedSftpOperation.Stat => "远端权限",
            AdvancedSftpOperation.Search => "按通配符搜索",
            AdvancedSftpOperation.Link => "链接目标",
            _ => "解析后的远端路径"
        };
        CloseFilePreview(restoreFocus: false);
        CloseAdvancedSftp(false);
        var view = new AdvancedSftpPanel(title, $"{pane.Label} · {browser.Path}",
            operation == AdvancedSftpOperation.Search, operation == AdvancedSftpOperation.Stat, () => CloseAdvancedSftp());
        var scope = new AdvancedSftpScope(binding, filePanelRevision, browser.Path, browser.Revision, paths);
        var session = new AdvancedSftpSession(pane, scope, view);
        advancedSftp = session;
        AdvancedSftpOverlay.Children.Add(view);
        AdvancedSftpOverlay.Visibility = Visibility.Visible;

        view.Glob.TextChanged += (_, _) => UpdateAdvancedForm(session);
        view.Glob.KeyDown += (_, args) =>
        {
            if (args.Key != VirtualKey.Enter || !view.Search.IsEnabled) return;
            args.Handled = true;
            _ = SearchAdvanced(session);
        };
        view.Search.Click += (_, _) => _ = SearchAdvanced(session);
        view.Mode.TextChanged += (_, _) =>
        {
            if (session.Draft.Preview == null) { UpdateAdvancedForm(session); return; }
            session.Draft.CancelPreview();
            PaintAdvancedStat(session, session.Draft.Stats);
            UpdateAdvancedForm(session);
        };
        view.Preview.Click += (_, _) => PreviewAdvancedMode(session);
        view.Confirm.Click += (_, _) => _ = SubmitAdvancedMode(session);
        view.Refresh.Click += (_, _) => _ = LoadAdvancedStat(session);
        UpdateAdvancedForm(session);
        if (operation == AdvancedSftpOperation.Search) view.Glob.Focus(FocusState.Programmatic);
        else view.CloseButton.Focus(FocusState.Programmatic);
        switch (operation)
        {
            case AdvancedSftpOperation.Stat: _ = LoadAdvancedStat(session); break;
            case AdvancedSftpOperation.Link:
            case AdvancedSftpOperation.Resolve: _ = ReadAdvancedPath(session, operation); break;
        }
    }

    private void CloseAdvancedSftp(bool restoreFocus = true)
    {
        if (advancedSftp is not { } session) return;
        advancedSftp = null;
        session.Lifetime.Cancel();
        if (!session.Busy) session.Lifetime.Dispose();
        AdvancedSftpOverlay.Children.Clear();
        AdvancedSftpOverlay.Visibility = Visibility.Collapsed;
        if (restoreFocus && FilesVisible(session.Pane)) FileAdvancedMenu.Focus(FocusState.Programmatic);
    }

    private async Task CheckAdvancedRoute(AdvancedSftpSession session, CancellationToken ct)
    {
        var source = session.Pane.Source;
        var hosts = source.Hosts(ct);
        var proxies = source.Proxies(ct);
        await Task.WhenAll(hosts, proxies);
        ct.ThrowIfCancellationRequested();
        if (session.Pane.Host == null) throw new InvalidOperationException("本机 Shell 没有 SSH 文件连接。");
        var current = SharedHostRoute.Create(session.Pane.Host.Name, await hosts, await proxies);
        if (current == null || !SharedHostRoute.SameConnection(current.Host, session.Pane.Host) ||
            (session.Route != null && !session.Route.Matches(await hosts, await proxies)))
            throw new InvalidOperationException("主机或跳板路由已变化，请重新打开终端。");
        session.Route ??= current;
        if (!AdvancedCurrent(session)) throw new OperationCanceledException(ct);
    }

    private void UpdateAdvancedForm(AdvancedSftpSession session)
    {
        var view = session.View;
        view.Glob.IsEnabled = !session.Busy;
        view.Search.IsEnabled = !session.Busy && AdvancedSftpModel.ValidPattern(view.Glob.Text);
        view.Mode.IsEnabled = !session.Busy && AdvancedSftpModel.Targets(session.Draft.Stats) != null;
        view.Preview.IsEnabled = !session.Busy && session.Draft.CanPreview(view.Mode.Text);
        view.Confirm.IsEnabled = !session.Busy && session.Draft.Preview != null;
        view.Refresh.IsEnabled = !session.Busy;
    }

    private async Task RunAdvanced(AdvancedSftpSession session, string status, Func<CancellationToken, Task> run)
    {
        if (!AdvancedCurrent(session) || session.Busy) return;
        var ct = session.Lifetime.Token;
        session.Busy = true;
        session.View.SetStatus(status);
        UpdateAdvancedForm(session);
        try
        {
            await CheckAdvancedRoute(session, ct);
            await run(ct);
        }
        catch (Exception error)
        {
            if (AdvancedCurrent(session)) session.View.SetStatus(error.Message);
        }
        finally
        {
            session.Busy = false;
            if (AdvancedCurrent(session)) UpdateAdvancedForm(session);
            else if (advancedSftp == session) CloseAdvancedSftp(false);
            else session.Lifetime.Dispose();
        }
    }

    private Task LoadAdvancedStat(AdvancedSftpSession session) => RunAdvanced(session, "正在读取权限…", async ct =>
    {
        session.Draft.Load([]);
        session.View.Results.Children.Clear();
        var stats = AdvancedSftpModel.MatchStat(await session.Api.Stat(session.Paths, ct), session.Paths);
        await CheckAdvancedRoute(session, ct);
        session.Draft.Load(stats);
        PaintAdvancedStat(session, stats);
    });

    private static void PaintAdvancedStat(AdvancedSftpSession session, AdvancedSftpStat[] stats)
    {
        session.View.Results.Children.Clear();
        for (int index = 0; index < stats.Length; index++)
        {
            var item = stats[index].Metadata;
            string mode = item.Mode is uint current ? AdvancedSftpModel.ModeText(current) : "未知";
            session.View.AddText($"FileAdvancedStat-{index}", $"{item.Path} · {item.Permissions} · {mode}");
        }
        session.View.SetStatus(AdvancedSftpModel.Targets(stats) == null
            ? $"已读取 {stats.Length} 项，所选项包含无法修改权限的目标。"
            : $"已读取 {stats.Length} 项。输入三或四位八进制权限，预览后确认。");
    }

    private Task SearchAdvanced(AdvancedSftpSession session)
    {
        var query = session.View.Glob.Text;
        if (!AdvancedSftpModel.ValidPattern(query)) return Task.CompletedTask;
        return RunAdvanced(session, "正在搜索…", async ct =>
        {
            session.View.Results.Children.Clear();
            var reply = await session.Api.Search(session.Directory, query, ct);
            await CheckAdvancedRoute(session, ct);
            if (reply.Pattern != query) throw new InvalidDataException("返回的通配符与搜索请求不一致。");
            session.View.SetStatus(reply.Truncated ? $"显示 {reply.Entries.Length} 项，结果已截断。" : $"找到 {reply.Entries.Length} 项。");
            for (int index = 0; index < reply.Entries.Length; index++)
            {
                var entry = reply.Entries[index];
                var location = AdvancedSftpModel.Locate(entry);
                session.View.AddResult(index, entry.Path, location.HasValue, () => _ = LocateAdvancedResult(session, location));
            }
        });
    }

    private Task LocateAdvancedResult(AdvancedSftpSession session, (string Directory, string Name)? location)
    {
        if (location is not { } target) return Task.CompletedTask;
        return RunAdvanced(session, "正在定位…", async _ =>
        {
            // The initial scope check in RunAdvanced also re-reads the route before leaving the panel.
            CloseAdvancedSftp(false);
            await ReadFiles(session.Pane, session.Pane.Files.Remote, target.Directory, target.Name);
        });
    }

    private Task ReadAdvancedPath(AdvancedSftpSession session, AdvancedSftpOperation operation) =>
        RunAdvanced(session, "正在读取路径…", async ct =>
    {
        string path = session.Paths.FirstOrDefault() ?? session.Directory;
        if (operation == AdvancedSftpOperation.Link)
        {
            var reply = await session.Api.ReadLink(path, ct);
            await CheckAdvancedRoute(session, ct);
            if (reply.Path != path) throw new InvalidDataException("返回的路径与所选文件不一致。");
            session.View.AddText("FileAdvancedPath", reply.Path);
            if (reply.LinkTarget is { } destination) session.View.AddText("FileAdvancedLinkTarget", destination);
            session.View.SetStatus(reply.LinkDangling == true ? "链接目标不存在。" : reply.LinkError ??
                (reply.LinkTarget == null ? "服务未返回链接目标。" : "已读取符号链接。"));
        }
        else
        {
            var reply = await session.Api.Resolve(path, ct);
            await CheckAdvancedRoute(session, ct);
            session.View.AddText("FileAdvancedPath", reply.Path);
            session.View.SetStatus("已解析远端真实路径。");
        }
    });

    private void PreviewAdvancedMode(AdvancedSftpSession session)
    {
        if (!AdvancedCurrent(session) || session.Busy) return;
        session.Draft.Stage(session.View.Mode.Text);
        if (session.Draft.Preview is not { } plan) return;
        session.View.Results.Children.Clear();
        for (int index = 0; index < plan.Targets.Length; index++)
        {
            var item = plan.Targets[index];
            session.View.AddText($"FileAdvancedChange-{index}",
                $"{item.Path} · {AdvancedSftpModel.ModeText(item.Mode)} → {AdvancedSftpModel.ModeText(plan.Mode)}");
        }
        session.View.SetStatus($"请核对 {plan.Targets.Length} 项权限变更。确认后提交审批。");
        UpdateAdvancedForm(session);
        session.View.Confirm.Focus(FocusState.Programmatic);
    }

    private Task SubmitAdvancedMode(AdvancedSftpSession session)
    {
        if (!AdvancedCurrent(session) || session.Busy || session.Draft.Take() is not { } plan) return Task.CompletedTask;
        return RunAdvanced(session, "正在等待权限审批，可在主窗口处理。关闭此面板可取消等待。", async ct =>
        {
            var approval = await session.Api.Prepare(plan.Targets, plan.Mode, ct);
            if (approval.Grant == Guid.Empty) throw new InvalidDataException("daemon 未返回有效的权限授权。");
            long receivedAt = Stopwatch.GetTimestamp();
            await CheckAdvancedRoute(session, ct);
            if (Stopwatch.GetElapsedTime(receivedAt) >= TimeSpan.FromSeconds(30))
            {
                session.View.SetStatus("权限授权已过期，请刷新权限后重新确认。");
                return;
            }
            session.View.SetStatus("已获授权，正在提交一次并核对逐项结果…");
            AdvancedSftpVerification[] result;
            try
            {
                result = AdvancedSftpModel.Verify(await session.Api.Commit(approval.Grant, ct), plan.Targets, plan.Mode);
            }
            catch (Exception error) when (error is ManagementResultUnknownException or InvalidDataException)
            {
                await ReadBackAdvancedMode(session, ct);
                return;
            }
            catch (DaemonApiException error) when (error.StatusCode == HttpStatusCode.Conflict)
            {
                if (AdvancedCurrent(session)) session.View.SetStatus($"权限变更被拒绝，请刷新权限 · {error.Message}");
                return;
            }
            await CheckAdvancedRoute(session, ct);
            session.View.Results.Children.Clear();
            for (int index = 0; index < result.Length; index++)
            {
                var item = result[index];
                session.View.AddText($"FileAdvancedReceipt-{index}", $"{item.Path} · " +
                    (item.Verified ? $"已验证 {AdvancedSftpModel.ModeText(plan.Mode)}" : item.Problem));
            }
            int verified = result.Count(item => item.Verified);
            session.View.SetStatus(verified == result.Length ? $"已验证 {verified} 项权限变更。" :
                $"仅验证 {verified}/{result.Length} 项权限变更，请刷新后逐项核对。");
        });
    }

    private async Task ReadBackAdvancedMode(AdvancedSftpSession session, CancellationToken ct)
    {
        if (!AdvancedCurrent(session)) return;
        session.View.SetStatus("提交回执丢失，正在只读核对当前权限…");
        try
        {
            await CheckAdvancedRoute(session, ct);
            var stats = AdvancedSftpModel.MatchStat(await session.Api.Stat(session.Paths, ct), session.Paths);
            await CheckAdvancedRoute(session, ct);
            PaintAdvancedStat(session, stats);
            session.View.SetStatus("提交回执丢失，以下为只读核对的当前权限。若需再次修改，请先刷新并重新确认。");
        }
        catch (Exception error)
        {
            if (AdvancedCurrent(session)) session.View.SetStatus($"提交回执丢失，无法读取当前权限 · {error.Message}");
        }
    }
}
