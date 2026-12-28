using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private long independentHostRequest;

    internal void OpenIndependentFilesClick(object sender, RoutedEventArgs e) => OpenIndependentFiles();

    internal void OpenFilesForHost(HostEntry host) => _ = OpenFilesForHostAsync(host);

    private async Task OpenFilesForHostAsync(HostEntry host)
    {
        if (closed || exiting || closeDialog) return;
        long request = ++independentHostRequest;
        var opened = independentFiles;
        bool Current() => !closed && !exiting && !closeDialog && request == independentHostRequest &&
            ReferenceEquals(opened, independentFiles);

        const string changed = "主机已删除、SSH 路由或本机 daemon 实例已变化，请刷新主机后重新选择。";
        string label = $"查看文件 · {host.Name}";
        void Report(string reason)
        {
            SetStatusMessage($"{label} · {reason}");
            opened?.ReportHostNavigation($"{label} · {reason}");
        }

        if (IndependentFilesDaemon is not { } source ||
            IndependentFileHostTarget.Capture(source, inventory?.Hosts, host) is not { } target)
        {
            Report(changed);
            return;
        }

        var rightNavigation = opened?.RightNavigationVersion ?? default;
        try
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(opened?.Lifetime ?? CancellationToken.None);
            deadline.CancelAfter(TimeSpan.FromSeconds(15));
            var (hosts, proxies) = await IndependentFilesWindow.ReadHostDirectory(source, deadline.Token);
            if (!Current()) return;
            var route = target.Resolve(IndependentFilesDaemon, inventory?.Hosts, hosts, proxies);
            if (route == null) { Report(changed); return; }
            if (!source.SupportsIndependentSftp)
            {
                Report("当前本机 daemon 不支持绑定 SSH 路由的独立文件浏览。");
                return;
            }
            if (opened == null)
            {
                CreateIndependentFiles(source, route, IndependentFileHostTarget.Routes(hosts, proxies)).Activate();
                return;
            }

            if (opened.RedirectHost(source, route, rightNavigation, hosts, proxies) is { } issue) Report(issue);
        }
        catch (Exception error)
        {
            if (Current()) Report($"无法核对原主机 · {SharedCoreModel.ErrorText(error)}");
        }
    }

    internal bool IndependentHostTransferBusy => managedPlanBusy ||
        managedBatches.Runs.Any(run => run.Running || run.ActiveCount > 0 || run.Reconciling || run.HasUnknown);
}
