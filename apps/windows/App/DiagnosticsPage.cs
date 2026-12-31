using System;
using System.Reflection;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

/// <summary>
/// PW23 / F76–F81. Diagnostics, help and the daemon information the console can honestly report.
///
/// Two rules shape this page:
///  - it reads the daemon's own <c>app.log</c> and its own health snapshot rather than guessing, so
///    every number shown can be traced to a file or a route;
///  - it never stops or restarts the shared daemon. That daemon is owned by the app and may serve
///    other clients, so the page offers "start" and "rediscover" and says why it offers nothing
///    more.
/// </summary>
public sealed partial class MainWindow
{
    /// <summary>How much of app.log the tail shows; the whole file can be exported instead.</summary>
    private const int LogTailBytes = 64 * 1024;

    private string? diagnosticsNotice;

    internal void DiagnosticsPaneLoaded(object sender, RoutedEventArgs e) => PaintDiagnostics();

    private static string WindowsVersion => $"Agent2SSH Windows {typeof(MainWindow).Assembly.GetName().Version!.ToString(3)}";

    private static readonly string ClientBuild = BuildLabel();

    private static string BuildLabel()
    {
        var version = typeof(MainWindow).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        var stamp = version?.Split('+', 2).ElementAtOrDefault(1);
        var commit = stamp?.Split('.')[0];
        if (commit == null || commit.Length < 8 || !commit.All(Uri.IsHexDigit)) return "未标注提交";
        string state = stamp!.EndsWith(".dirty", StringComparison.Ordinal) ? "含本地修改" :
            stamp == commit ? "干净构建" : "测试构建";
        return $"{commit[..8]} · {state}";
    }

    internal void HelpPaneLoaded(object sender, RoutedEventArgs e) => PaintHelp();

    /// <summary>Reads health, config directory and the log tail in one pass.</summary>
    private async Task LoadDiagnostics(DaemonClient source)
    {
        try
        {
            var health = await source.Health(CancellationToken.None);
            if (closed || client != source) return;
            diagnosticsNotice = null;
            DiagnosticsVersion.Text = $"{WindowsVersion} · daemon {health.Version} · PID {health.Pid}";
            AutomationProperties.SetHelpText(DiagnosticsVersion, DiagnosticsVersion.Text);
            DiagnosticsEndpoint.Text = $"地址 {source.Endpoint}";
            DiagnosticsConfig.Text = $"配置目录 {health.ConfigDir}";
            AutomationProperties.SetHelpText(DiagnosticsEndpoint, DiagnosticsEndpoint.Text);
            AutomationProperties.SetHelpText(DiagnosticsConfig, DiagnosticsConfig.Text);
            DiagnosticsState.Text = health.Ok
                ? $"服务健康 · 已运行 {health.UptimeSecs}s · SSH {(health.SshAvailable ? "可用" : "不可用")} · " +
                  $"凭据库 {(health.SecretsAvailable ? "可用" : "不可用")}"
                : "daemon 报告自身不健康";
            AutomationProperties.SetHelpText(DiagnosticsState, DiagnosticsState.Text);
            ManagementPageViewHost.DiagnosticDetails.Header = $"配置目录与服务能力（{health.Capabilities.Length}）";
            DiagnosticsCapabilities.Text = health.Capabilities.Length == 0
                ? "能力：未声明"
                : $"能力（{health.Capabilities.Length}）：{string.Join(Environment.NewLine, health.Capabilities.OrderBy(name => name, StringComparer.Ordinal))}";
            AutomationProperties.SetHelpText(DiagnosticsCapabilities, DiagnosticsCapabilities.Text);
            LoadLogTail(health.ConfigDir);
            PaintDiagnostics();
        }
        catch (Exception ex)
        {
            if (closed || client != source) return;
            ManagementPageViewHost.DiagnosticDetails.Header = "配置目录与服务能力（读取失败）";
            DiagnosticsCapabilities.Text = DiagnosticsConfig.Text = DiagnosticsEndpoint.Text = DiagnosticsState.Text = "";
            foreach (var field in new[] { DiagnosticsCapabilities, DiagnosticsConfig, DiagnosticsEndpoint, DiagnosticsState })
                AutomationProperties.SetHelpText(field, "");
            diagnosticsNotice = $"读取诊断失败 · {ex.Message}";
            DiagnosticsVersion.Text = $"{WindowsVersion} · daemon 版本读取失败";
            AutomationProperties.SetHelpText(DiagnosticsVersion, DiagnosticsVersion.Text);
            PaintDiagnostics();
        }
    }

    /// <summary>Reads the tail of the daemon's log; the file is local to this machine.</summary>
    private void LoadLogTail(string configDir)
    {
        try
        {
            string path = Path.Combine(configDir, "app.log");
            DiagnosticsLogPath.Text = path;
            if (!File.Exists(path))
            {
                DiagnosticsLog.Text = "（还没有日志文件）";
                return;
            }
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            long start = Math.Max(0, stream.Length - LogTailBytes);
            stream.Seek(start, SeekOrigin.Begin);
            using var reader = new StreamReader(stream, Encoding.UTF8);
            string text = reader.ReadToEnd();
            DiagnosticsLog.Text = text.Length == 0 ? "（日志为空）" : text;
        }
        catch (Exception ex)
        {
            DiagnosticsLog.Text = $"无法读取日志 · {ex.Message}";
        }
    }

    private void PaintDiagnostics()
    {
        if (DiagnosticsLog == null) return;
        ManagementPageViewHost.DiagnosticBuild.Text = $"{WindowsVersion} · {ClientBuild}";
        DiagnosticsNotice.Text = diagnosticsNotice ?? "";
        ToolTipService.SetToolTip(DiagnosticsNotice, diagnosticsNotice);
        DiagnosticsNotice.Visibility = string.IsNullOrEmpty(diagnosticsNotice) ? Visibility.Collapsed : Visibility.Visible;
        bool ready = client != null;
        StartDaemonButton.Visibility = ready ? Visibility.Collapsed : Visibility.Visible;
        ManagementPageViewHost.DiagnosticExpandLog.Visibility = ready ? Visibility.Visible : Visibility.Collapsed;
        if (!ready) ManagementPageViewHost.SetLogExpanded(false);
        DiagnosticsRefresh.IsEnabled = ready;
        DiagnosticsExport.IsEnabled = ready;
        DiagnosticsClear.IsEnabled = ready;
        DiagnosticsConsole.IsEnabled = ready;
        DiagnosticsRediscover.IsEnabled = finding == null;
        AutomationProperties.SetHelpText(DiagnosticsLog, DiagnosticsLog.Text);
    }

    internal void RefreshDiagnostics(object sender, RoutedEventArgs e)
    {
        if (client is { } source) _ = LoadDiagnostics(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    /// <summary>Writes the log to a file the user picks. Nothing is sent anywhere.</summary>
    internal async void ExportDiagnostics(object sender, RoutedEventArgs e)
    {
        try
        {
            // Same picker package the file panel uses: it is bound to this window, which the
            // WinRT one would need interop for.
            var picker = new Microsoft.Windows.Storage.Pickers.FileSavePicker(PickerWindowId(preferSettings: true));
            picker.SuggestedFileName = $"agent2ssh-diagnostics-{DateTime.Now:yyyyMMdd-HHmmss}.log";
            picker.FileTypeChoices.Add("日志", new[] { ".log" });
            var file = await picker.PickSaveFileAsync();
            if (file == null) return;
            var body = new StringBuilder();
            body.AppendLine(DiagnosticsVersion.Text);
            body.AppendLine(DiagnosticsEndpoint.Text);
            body.AppendLine(DiagnosticsConfig.Text);
            body.AppendLine(DiagnosticsState.Text);
            body.AppendLine(DiagnosticsCapabilities.Text);
            body.AppendLine(new string('-', 60));
            body.AppendLine(DiagnosticsLog.Text);
            await File.WriteAllTextAsync(file.Path, body.ToString(), Encoding.UTF8);
            diagnosticsNotice = $"已导出到 {file.Path}";
        }
        catch (Exception ex) { diagnosticsNotice = $"导出失败 · {ex.Message}"; }
        PaintDiagnostics();
    }

    /// <summary>
    /// Clears the log. It is confirmed and it truncates rather than deletes, so the daemon keeps
    /// writing to the same handle.
    /// </summary>
    internal async void ClearDiagnostics(object sender, RoutedEventArgs e)
    {
        if (client is not { } source || closeDialog) return;
        string path = DiagnosticsLogPath.Text;
        await ConfirmManagement("清空本地诊断日志？", "清空",
            $"{path}\n日志只用于排查问题，清空后无法恢复。",
            () =>
            {
                try
                {
                    if (File.Exists(path))
                    {
                        using var stream = new FileStream(path, FileMode.Truncate, FileAccess.Write, FileShare.ReadWrite);
                    }
                    diagnosticsNotice = "已清空本地日志";
                }
                catch (Exception ex) { diagnosticsNotice = $"清空失败 · {ex.Message}"; }
                return Task.CompletedTask;
            }, CancellationToken.None);
        _ = LoadDiagnostics(source);
    }

    /// <summary>
    /// Opens the daemon's own web console in the default browser. `UseShellExecute` hands the URL
    /// to the shell, which is what "open in the default browser" means on Windows and avoids a
    /// WinRT projection that differs between SDK versions.
    /// </summary>
    internal void OpenConsole(object sender, RoutedEventArgs e)
    {
        if (client is not { } source) return;
        try
        {
            string console = source.Endpoint.GetLeftPart(System.UriPartial.Authority).TrimEnd('/') + "/console";
            System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(console)
            {
                UseShellExecute = true
            });
            diagnosticsNotice = $"已在浏览器打开 {console}";
        }
        catch (Exception ex) { diagnosticsNotice = $"无法打开控制台 · {ex.Message}"; }
        PaintDiagnostics();
    }

    internal void RediscoverDiagnostics(object sender, RoutedEventArgs e)
    {
        // WA04 C5: manual rediscovery reuses an existing daemon and never starts one.
        _ = DiscoverHosts(allowStart: false, restartIfRunning: true);
        diagnosticsNotice = "正在重新发现本地服务…";
        PaintDiagnostics();
    }

    /// <summary>
    /// Starts the bundled daemon (explicit user action only; healthy existing instances are reused,
    /// never duplicated). There is deliberately no stop or restart: the daemon may serve other
    /// clients, so its lifetime is not this window's to end.
    /// </summary>
    internal async void StartDaemon(object sender, RoutedEventArgs e)
    {
        bool alreadyOnline = client != null && review != null;
        diagnosticsNotice = alreadyOnline ? "正在核对本地服务…" : "正在启动本地服务…";
        PaintDiagnostics();
        await DiscoverHosts(allowStart: true, restartIfRunning: true);
        diagnosticsNotice = client == null ? "未能启动本地服务" : "本地服务已就绪";
        PaintDiagnostics();
    }

    private void PaintHelp()
    {
        if (HelpChecklist == null) return;
        HelpVersion.Text = WindowsVersion;
        ManagementPageViewHost.HelpBuild.Text = ClientBuild + (client?.DaemonVersion is { } version
            ? $"\ndaemon {version}" : "\ndaemon 未连接");
        // The checklist is derived from state, not stored: an item is done when it is true.
        var items = new[]
        {
            (inventory?.Hosts.Length > 0, "添加或导入一台 SSH 主机"),
            (client != null, "连接本地 daemon（打开终端时会自动发现）"),
            (Panes.Any(), "打开一个终端会话"),
            (recordingConfig?.Enabled == true, "按需开启终端录制（默认关闭）")
        };
        HelpChecklist.Text = string.Join("\n", items.Select(item =>
            $"{(item.Item1 ? "✓" : "·")} {item.Item2}"));
        HelpDaemon.Text = client is { } source
            ? $"daemon {source.DaemonVersion ?? "未知版本"} · PID {source.Pid} · {source.Endpoint} · 共享服务，关闭窗口不会停止它"
            : "尚未连接本地 daemon";
        AutomationProperties.SetHelpText(HelpChecklist, HelpChecklist.Text);
    }

}
