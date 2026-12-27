using System;
using System.Linq;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private string? ShowHostPing(HostEntry? target)
    {
        if (closed || exiting || closeDialog) return null;
        string? error = client is not { } source || inventory is not { } shown
            ? "请等待本机服务与主机目录就绪。"
            : ExecutionWindow.OpenPingView(source, shown.Hosts, target);
        if (target != null && error != null) SetStatusMessage(error);
        return error;
    }
}

public sealed partial class ExecutionWindow
{
    // Preselecting the full workbench would replace the target of an unrelated command draft.
    internal static string? OpenPingView(DaemonClient source, HostEntry[] shown, HostEntry? target)
    {
        if (target != null && !shown.Any(host => !host.ChangesConnection(target)))
            return "所选主机配置已变化，请刷新后重试。";
        var window = Open ?? Show(source, shown, null);
        if (window.client != source || window.closed)
            return "执行工作台所属的服务已变化，请重新打开。";
        if (target != null && !window.hosts.Any(host => !host.ChangesConnection(target)))
            return "执行工作台的主机快照已变化，请刷新后重试。";
        if (window.previewing || window.confirmingSingleBackground ||
            !window.NavigateFromPalette("open-execution-ping"))
            return "工作台有进行中的请求，当前选择已保留。";
        if (target != null) window.SelectPingTargetFromEntry(target.Name);
        window.Activate();
        return null;
    }
}
