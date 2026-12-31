using System;
using System.IO;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed partial class RegisteredManagementWindow
{
    private readonly CheckBox davEnabled = Id(new CheckBox { Content = "启用对端 WebDAV" }, "WebDavEnabled");
    private readonly TextBox davUrl = Id(new TextBox { Header = "WebDAV 服务器 URL", MinWidth = 380 }, "WebDavUrl");
    private readonly TextBox davUser = Id(new TextBox { Header = "账号", MinWidth = 200 }, "WebDavUser");
    private readonly TextBox davPath = Id(new TextBox { Header = "远端备份路径", MinWidth = 280 }, "WebDavRemotePath");
    private readonly PasswordBox davPassword = Id(new PasswordBox { Header = "WebDAV 密码（留空保留）", MinWidth = 240 }, "WebDavPassword");
    private readonly PasswordBox davSync = Id(new PasswordBox { Header = "同步加密密码（留空保留）", MinWidth = 240 }, "WebDavSyncPassword");
    private readonly CheckBox davClearPassword = Id(new CheckBox { Content = "清除 WebDAV 密码" }, "WebDavClearPassword");
    private readonly CheckBox davClearSync = Id(new CheckBox { Content = "清除同步加密密码" }, "WebDavClearSyncPassword");
    private readonly TextBlock davState = Message("WebDavState");
    private readonly TextBlock davSavedDownload = Message("WebDavDownload");
    private readonly Button davSave = Button("保存配置…", "WebDavSave");
    private readonly Button davTest = Button("测试连接…", "WebDavTest");
    private readonly Button davPull = Button("下载并校验…", "WebDavPull");
    private readonly Button davRestore = Button("恢复所下载备份…", "WebDavRestoreDownload");
    private readonly Button davLatest = Button("恢复云端最新备份…", "WebDavRestoreLatest");
    private StackPanel? davForm;
    private DesktopWebDavConfigView? dav;
    private RegisteredWebDavDownload? downloaded;

    private WebDavTarget WebDavDraft => new(davUrl.Text, davUser.Text, davPath.Text, davEnabled.IsChecked == true);
    private async Task ShowRegisteredDataset(RegisteredManagementBinding selection)
    {
        if (broker is not { } source || root.XamlRoot is not { } xamlRoot) return;
        var fresh = await source.BindRegisteredManagement(selection.Connection.Alias, lifetime.Token, selection.Connection);
        var route = DaemonClient.BindRegisteredDataset(fresh);
        bool Current() => NavigationCurrent(selection.Connection);
        if (!Current()) return;
        var journal = new DatasetJournal(source.BackupConfigDirectory, selection.Connection.Alias);
        var dialog = new WebDavDatasetDialog(source, route, journal, xamlRoot, Current,
            async () =>
            {
                var updated = await source.BindRegisteredManagement(fresh.Connection.Alias, lifetime.Token, fresh.Connection);
                if (Current()) { current = updated; Paint(); }
            }, lifetime.Token, legacyDownload: downloaded?.Result.Id);
        await dialog.Show();
    }

    private bool WebDavEdited => section == "webdav" && dav != null &&
        WebDavModel.FormEdited(dav.Target, WebDavDraft, davPassword.Password.Length != 0 || davSync.Password.Length != 0,
            davClearPassword.IsChecked == true || davClearSync.IsChecked == true);

    private async Task ShowWebDav(RegisteredManagementBinding target)
    {
        if (broker is not { } source) throw new DaemonInstanceChangedException();
        var view = await source.ReadRegisteredWebDav(target, lifetime.Token);
        if (!NavigationCurrent(target.Connection)) throw new DaemonInstanceChangedException();
        pane.Children.Add(davForm ??= BuildWebDavForm());
        ShowSavedWebDav(view);
    }

    private StackPanel BuildWebDavForm()
    {
        var form = new StackPanel { Spacing = 8 };
        form.Children.Add(new TextBlock { Text = "登记服务 WebDAV · 配置和备份属于对端 daemon" });
        form.Children.Add(davEnabled);
        form.Children.Add(Bar(davUrl, davUser));
        form.Children.Add(davPath);
        form.Children.Add(Bar(davPassword, davClearPassword));
        form.Children.Add(Bar(davSync, davClearSync));
        form.Children.Add(Bar(davSave, davTest, davPull));
        form.Children.Add(Bar(davRestore, davLatest));
        form.Children.Add(davState);
        form.Children.Add(davSavedDownload);
        davSave.Click += async (_, _) => await Run(() => ChangeWebDav(RegisteredWebDavAction.Save));
        davTest.Click += async (_, _) => await Run(() => ChangeWebDav(RegisteredWebDavAction.Test));
        davPull.Click += async (_, _) => await Run(() => ChangeWebDav(RegisteredWebDavAction.Pull));
        davRestore.Click += async (_, _) => await Run(() => ChangeWebDav(RegisteredWebDavAction.RestoreDownload));
        davLatest.Click += async (_, _) => await Run(() => ChangeWebDav(RegisteredWebDavAction.RestoreLatest));
        foreach (var box in new[] { davUrl, davUser, davPath }) box.TextChanged += (_, _) => Paint();
        foreach (var box in new[] { davPassword, davSync }) box.PasswordChanged += (_, _) => Paint();
        foreach (var box in new[] { davEnabled, davClearPassword, davClearSync })
        {
            box.Checked += (_, _) => Paint();
            box.Unchecked += (_, _) => Paint();
        }
        return form;
    }

    private void ClearWebDav()
    {
        dav = null;
        davPassword.Password = davSync.Password = "";
    }

    private void ShowSavedWebDav(DesktopWebDavConfigView view)
    {
        dav = view;
        davUrl.Text = view.Url;
        davUser.Text = view.Username ?? "";
        davPath.Text = view.RemotePath;
        davEnabled.IsChecked = view.Enabled;
        davPassword.Password = davSync.Password = "";
        davClearPassword.IsChecked = davClearSync.IsChecked = false;
        PaintWebDav();
    }

    private void PaintWebDav()
    {
        if (section != "webdav" || dav is not { } view || current is not { } target) return;
        bool ready = !Busy && !HasUnknown && target.CanWebDav;
        bool saved = ready && !WebDavEdited;
        davSave.IsEnabled = ready && WebDavEdited;
        davTest.IsEnabled = saved && RegisteredManagementModel.WebDavBlock(view, RegisteredWebDavAction.Test) == null;
        davPull.IsEnabled = davLatest.IsEnabled = saved &&
            RegisteredManagementModel.WebDavBlock(view, RegisteredWebDavAction.Pull) == null;
        davRestore.IsEnabled = davLatest.IsEnabled && downloaded?.Matches(target.Connection, view.Target) == true;
        davState.Text = WebDavModel.DescribeConfig(view) + "\n" + WebDavModel.DescribeStatus(view.Status) +
            (WebDavEdited ? "\n" + WebDavModel.DraftNotice : "");
        davSavedDownload.Text = downloaded is { } backup && backup.Matches(target.Connection, view.Target)
            ? $"所下载备份 {backup.Result.Id} · 对端暂存路径 {backup.Result.Path}\n{WebDavModel.DescribeComparison(backup.Result.Comparison)}" : "";
    }

    private async Task ChangeWebDav(RegisteredWebDavAction action)
    {
        if (broker is not { } source || current is not { CanWebDav: true } target || dav is not { } before)
            throw new InvalidOperationException("请先读取登记服务 WebDAV 配置。");
        bool saving = action == RegisteredWebDavAction.Save;
        if (saving ? !WebDavEdited : WebDavEdited) throw new InvalidOperationException(WebDavModel.DraftNotice);
        if (RegisteredManagementModel.WebDavBlock(before, action) is { } block) throw new InvalidOperationException(block);

        var proposed = saving ? new WebDavTarget(davUrl.Text.Trim(), davUser.Text.Trim(), davPath.Text.Trim(),
            davEnabled.IsChecked == true) : before.Target;
        if (saving && (proposed.Url.Length != 0 || proposed.RemotePath.Length != 0) &&
            (!WebDavModel.TryUploadDestination(proposed, out var proposedUri) ||
                !RegisteredManagementModel.TrustedDestination(proposedUri)))
            throw new InvalidOperationException("请填写 HTTPS 或回环 HTTP 地址及有效的备份路径。");
        var update = saving ? WebDavModel.BuildUpdate(proposed.Enabled, proposed.Url, proposed.Username, proposed.RemotePath,
            davPassword.Password, davClearPassword.IsChecked == true, davSync.Password, davClearSync.IsChecked == true) : null;
        var download = downloaded;
        string caption = action switch
        {
            RegisteredWebDavAction.Save => "保存 WebDAV 配置",
            RegisteredWebDavAction.Test => "测试 WebDAV",
            RegisteredWebDavAction.Push => "上传加密备份",
            RegisteredWebDavAction.Pull => "下载并校验备份",
            RegisteredWebDavAction.RestoreDownload => "恢复所下载备份",
            _ => "恢复云端最新备份"
        };
        WebDavModel.TryUploadDestination(proposed, out var address);
        string details = $"对端实例 {target.Connection.Peer.InstanceId:D}\nWebDAV 服务器 {proposed.Url}\n" +
            $"账号 {proposed.Username}\n备份路径 {proposed.RemotePath}\n备份地址 {address}";
        details += action switch
        {
            RegisteredWebDavAction.Push => "\n将对端便携配置加密并上传，覆盖此地址的同名备份。",
            RegisteredWebDavAction.RestoreDownload => $"\n下载 ID {download?.Result.Id}\n恢复会覆盖对端配置并创建回退快照。",
            RegisteredWebDavAction.RestoreLatest => "\n恢复会覆盖对端配置并创建回退快照。",
            RegisteredWebDavAction.Pull => "\n下载的文件暂存于对端 daemon，供另行确认恢复。",
            _ => ""
        };
        await Write(caption, details, "WebDavConfirm", async (fresh, ct, send) =>
        {
            var latest = await source.ReadRegisteredWebDav(fresh, ct);
            if (!NavigationCurrent(target.Connection) || !WebDavModel.SameUploadConfig(before, latest))
                throw new DaemonInstanceChangedException();
            switch (action)
            {
                case RegisteredWebDavAction.Save:
                    var saved = await source.SaveRegisteredWebDav(fresh, update!, ct, send);
                    RegisteredManagementModel.CheckWebDavView(saved);
                    if (saved.Target != proposed) throw new InvalidDataException("配置回执与确认目标不一致。");
                    ShowSavedWebDav(saved);
                    return "已保存对端 WebDAV 配置。";
                case RegisteredWebDavAction.Test:
                    var tested = await source.TestRegisteredWebDav(fresh, latest, ct, send);
                    if (tested.LastAction != "test" || tested.LastRemotePath != latest.RemotePath)
                        throw new InvalidDataException("测试回执与确认目标不一致。");
                    ShowSavedWebDav(latest with { Status = tested });
                    return tested.LastSuccess == true ? "对端 WebDAV 连接测试通过。" : "对端 WebDAV 连接测试失败。";
                case RegisteredWebDavAction.Push:
                    var pushed = await source.PushRegisteredWebDav(fresh, latest, ct, send);
                    if (!WebDavModel.UploadConfirmed(latest.Target, pushed))
                        throw new InvalidDataException("上传回执与确认目标不一致。");
                    ShowSavedWebDav(latest with { Status = pushed });
                    return $"已上传对端加密备份（{pushed.LastUploadedBytes} 字节）至 {address}。";
                case RegisteredWebDavAction.Pull:
                    var pull = await source.PullRegisteredWebDav(fresh, latest, ct, send);
                    if (pull.RemotePath != latest.RemotePath || !WebDavModel.RestoreDownloadIdUsable(pull.Id, out _) ||
                        string.IsNullOrWhiteSpace(pull.Path) || pull.Bytes <= 0)
                        throw new InvalidDataException("下载回执与确认目标不一致。");
                    // Compare the receipt with the just-verified snapshot. The older view can
                    // have a lower uptime for the same instance, which correctly looks like
                    // a restart if passed as the *new* side of SameTarget.
                    if (!NavigationCurrent(target.Connection) || !target.Connection.SameTarget(fresh.Connection))
                        throw new DaemonInstanceChangedException();
                    current = fresh;
                    downloaded = new RegisteredWebDavDownload(fresh.Connection, latest.Target, pull);
                    ShowSavedWebDav(latest);
                    return $"已校验备份 {pull.Id} · {pull.FileCount} 个文件 · 对端暂存路径 {pull.Path}。";
                default:
                    bool cloud = action == RegisteredWebDavAction.RestoreLatest;
                    var restored = await source.RestoreRegisteredWebDav(fresh, latest, download, cloud, ct, send);
                    if (string.IsNullOrWhiteSpace(restored.BackupId) ||
                        (cloud ? restored.Source != "remote" : restored.Source != "download" || restored.DownloadId != download?.Result.Id))
                        throw new InvalidDataException("恢复回执与确认目标不一致。");
                    return WebDavModel.DescribeRestore(restored);
            }
        }, async (fresh, ct) =>
        {
            var observed = await source.ReadRegisteredWebDav(fresh, ct);
            return action == RegisteredWebDavAction.Push ? WebDavModel.DescribeUploadReadback(before, observed) :
                WebDavModel.DescribeConfig(observed) + "\n" + WebDavModel.DescribeStatus(observed.Status);
        });
    }
}
