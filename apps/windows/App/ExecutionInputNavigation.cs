namespace Agent2SSHNative;

public sealed partial class ExecutionWindow
{
    internal string? OpenInputFromPalette(DaemonClient source)
    {
        if (closed || client != source) return "执行工作台绑定的服务已更改，请关闭后重新打开。";
        if (running != null || previewing || choosingCapture)
            return "执行工作台正在处理请求，已保留当前视图。";
        if (ModeTabs.SelectedIndex != 0 || captureSelection != null)
            return "请先切换到单机执行并清除容器目标，再选择标准输入文件。";
        OpenInputOptions();
        return null;
    }
}
