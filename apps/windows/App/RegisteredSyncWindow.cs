using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed class RegisteredSyncWindow : Window
{
    private readonly MainWindow owner;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = new() { Padding = new Thickness(16), RowSpacing = 10 };
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", MinWidth = 235,
        PlaceholderText = "明确选择登记服务" }, "Service");
    private readonly Button refreshServices = Button("刷新服务列表", "RefreshServices");
    private readonly Button sync = Button("SSH 同步", "Sync");
    private readonly Button doctor = Button("Doctor", "Doctor");
    private readonly Button refresh = Button("读取 SSH 差异", "Refresh");
    private readonly Button export = Button("导出 Include…", "Export");
    private readonly Button readback = Button("回查原服务", "Readback");
    private readonly Button acknowledge = Button("确认已核对…", "Acknowledge");
    private readonly Button close = Button("关闭", "Close");
    private readonly TextBlock sourceText = Message("Source");
    private readonly TextBlock status = Message("Status");
    private readonly TextBlock result = Message("Result");
    private readonly TextBlock include = Message("Include");
    private readonly TextBlock diff = Message("Diff");
    private readonly TextBlock doctorReport = Message("DoctorReport");
    private DaemonClient? broker;
    private RegisteredManagementBinding? current;
    private RegisteredSyncPreview? preview;
    private Pending? pending;
    private ContentDialog? dialog;
    private bool busy, closed, forceClose, painting, doctorPage;

    private sealed record Pending(DaemonClient Source, RegisteredSyncPreview Preview);

    internal bool Busy => busy || dialog != null;
    internal bool HasUnknown => pending != null;

    internal RegisteredSyncWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "登记服务 SSH 同步与 Doctor · Agent2SSH";
        AppWindow.ResizeClient(new SizeInt32(850, 660));
        Row(root, UiTheme.SourceBar(services, refreshServices));
        Row(root, UiTheme.SourceDetails(sourceText));
        Row(root, Bar(sync, doctor, refresh, export));
        Row(root, status);
        Row(root, result);
        var page = new StackPanel { Spacing = 12, Children = { include, diff, doctorReport } };
        Row(root, new ScrollViewer { Content = page, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
            new GridLength(1, GridUnitType.Star));
        Row(root, Bar(readback, acknowledge, close));
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [export], quiet: [refreshServices, close]);
        UiTheme.ToolStatus(status, sourceText);

        refreshServices.Click += async (_, _) => await Run(ListServices);
        services.SelectionChanged += async (_, _) =>
        {
            if (painting || services.SelectedItem is not string alias) return;
            await Run(async () =>
            {
                ResetBinding();
                var source = Source();
                var target = await Bind(source, alias);
                SetBinding(source, target);
                status.Text = RegisteredSyncModel.Block(target) ?? Ready();
            });
        };
        sync.Click += (_, _) =>
        {
            if (doctorPage) SetPage(false);
            status.Text = Notice();
            Paint();
        };
        doctor.Click += async (_, _) =>
        {
            if (!doctorPage) SetPage(true);
            await Run(ReadPage);
        };
        refresh.Click += async (_, _) => await Run(ReadPage);
        export.Click += async (_, _) => await Run(Export);
        readback.Click += async (_, _) => await Run(ReadPending);
        acknowledge.Click += async (_, _) => await Run(Acknowledge);
        close.Click += async (_, _) => await CloseWindow();
        root.Loaded += async (_, _) =>
        {
            if (services.ItemsSource == null && !Busy) await Run(ListServices);
        };
        AppWindow.Closing += async (_, args) =>
        {
            if (forceClose || !Busy && !HasUnknown) return;
            args.Cancel = true;
            await CloseWindow();
        };
        Closed += (_, _) => { closed = true; lifetime.Cancel(); lifetime.Dispose(); };
        status.Text = "请选择登记服务。";
        Paint();
    }

    internal async Task<string?> OpenAsync(RegisteredConnectionBinding binding, string tool, string arguments)
    {
        if (closed || Busy || HasUnknown) return "登记服务 SSH 同步窗口有操作进行中或结果待核对。";
        return await Run(async () =>
        {
            if (tool is not ("sync" or "ssh_sync_diff" or "ssh_sync_export" or "ssh_doctor"))
                throw new ArgumentException("此窗口不提供该操作。");
            // These tools have fixed service-relative paths and take no arguments.
            var args = RegisteredManagementModel.Arguments(arguments);
            if (args.ValueKind != System.Text.Json.JsonValueKind.Undefined && args.EnumerateObject().MoveNext())
                throw new ArgumentException("SSH 同步与 Doctor 不接受主机或路径参数。");
            var source = Source();
            var target = await Bind(source, binding.Alias, binding);
            if (RegisteredSyncModel.Block(target) is { } problem) throw new InvalidOperationException(problem);
            SetBinding(source, target);
            SetPage(tool == "ssh_doctor");
            if (tool is "ssh_doctor" or "ssh_sync_diff") await ReadBoundPage(source, target);
            else status.Text = Ready();
            if (!closed) Activate();
        });
    }

    internal void ForceClose()
    {
        if (closed) return;
        forceClose = true;
        dialog?.Hide();
        Close();
    }

    private async Task ListServices()
    {
        var registry = await DaemonClient.ReadMonitorRegistry(lifetime.Token);
        if (closed) return;
        // A refresh lets the user explicitly bind again after a restart under the same alias.
        ResetBinding();
        Select(registry, null);
        status.Text = registry.Entries.Length == 0 ? "本机没有可选的登记服务。" : "请选择登记服务。";
    }

    private DaemonClient Source() => owner.RegisteredSettingsSource ??
        throw new InvalidOperationException("请先连接本机登记代理。");

    private async Task<RegisteredManagementBinding> Bind(DaemonClient source, string alias,
        RegisteredConnectionBinding? expected = null, CancellationToken ct = default)
    {
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, ct);
        budget.CancelAfter(TimeSpan.FromSeconds(20));
        var target = await source.BindRegisteredManagement(alias, budget.Token, expected);
        VerifyCurrentSource(source);
        return target;
    }

    private void VerifyCurrentSource(DaemonClient source)
    {
        if (closed || owner.RegisteredSettingsSource != source) throw new DaemonInstanceChangedException();
    }

    private void SetBinding(DaemonClient source, RegisteredManagementBinding target)
    {
        VerifyCurrentSource(source);
        if (broker != source || current?.Connection.SameTarget(target.Connection) != true) ClearPage();
        broker = source;
        current = target;
        var binding = target.Connection;
        Select(binding.Registry, binding.Alias);
        sourceText.Text = $"对端 {target.Label} · 实例 {binding.Peer.InstanceId:D}\n" +
            $"本机登记代理 {binding.Local.ConfigDir} · 实例 {binding.Local.InstanceId:D}";
        include.Text = $"对端服务账户的配置文件  {RegisteredSyncPreview.SshConfig}\n" +
            $"对端 Include 目标  {RegisteredSyncPreview.Include}";
    }

    private void Select(MonitorRegistry registry, string? alias)
    {
        painting = true;
        services.ItemsSource = registry.Entries.Select(item => item.Alias).Order(StringComparer.Ordinal).ToArray();
        services.SelectedItem = alias;
        painting = false;
    }

    private void ResetBinding()
    {
        broker = null;
        current = null;
        sourceText.Text = include.Text = "";
        ClearPage();
    }

    private void SetPage(bool showDoctor)
    {
        doctorPage = showDoctor;
        ClearPage();
    }

    private void ClearPage()
    {
        preview = null;
        diff.Text = doctorReport.Text = result.Text = "";
    }

    private string Ready() => doctorPage ? "可读取所选登记服务进程的 Doctor 报告。" :
        "请选择读取 SSH 差异，核对所选服务账户的配置。";

    private string Notice() => current is { } target ? RegisteredSyncModel.Block(target) ?? Ready() : "请选择登记服务。";

    private async Task ReadPage()
    {
        if (services.SelectedItem is not string alias) { status.Text = Notice(); return; }
        ClearPage();
        var source = Source();
        var target = await Bind(source, alias, current?.Connection);
        SetBinding(source, target);
        await ReadBoundPage(source, target);
    }

    private async Task ReadBoundPage(DaemonClient source, RegisteredManagementBinding target)
    {
        status.Text = doctorPage ? "正在读取所选服务的 Doctor…" : "正在读取所选服务账户的 SSH 差异…";
        if (doctorPage)
        {
            var report = await source.ReadRegisteredDoctor(target, lifetime.Token);
            VerifyCurrentSource(source);
            doctorReport.Text = $"服务版本  {report.Version}\n已运行 {report.UptimeSecs} 秒\n" +
                $"体检结果  {RegisteredSyncModel.DoctorStatus(report.OverallStatus)}\n\n" +
                string.Join("\n\n", report.Checks.Select(item =>
                    $"{item.Label} · {RegisteredSyncModel.DoctorStatus(item.Status)}\n{item.Explanation}"));
            status.Text = "已读取对端服务进程的只读诊断。";
        }
        else
        {
            var latest = await source.ReadRegisteredSync(target, lifetime.Token);
            VerifyCurrentSource(source);
            ShowDiff(latest);
            status.Text = latest.HasCompleteHosts ? "已读取对端 SSH 差异。" :
                "差异与登记服务返回的主机清单不一致。请刷新核对后再导出。";
        }
    }

    private void ShowDiff(RegisteredSyncPreview latest)
    {
        preview = latest;
        diff.Text = ConfigSyncModel.DescribeSshDiff(latest.Diff);
    }

    private async Task Export()
    {
        if (broker is not { } source || current is not { } target || preview is not { HasCompleteHosts: true } reviewed ||
            !reviewed.Binding.SameTarget(target.Connection)) return;
        VerifyCurrentSource(source);
        result.Text = "";
        if (!await Confirm("导出 SSH Include？", $"{target.Label}\n对端实例 {target.Connection.Peer.InstanceId:D}\n" +
            $"写入对端服务账户  {RegisteredSyncPreview.Include}\n导出 {reviewed.Hosts.Length} 台主机\n\n" +
            "导出会替换该 Include 文件。OpenSSH 主配置保持原样。", "导出 Include", "ExportConfirm"))
        {
            status.Text = "已取消导出。";
            return;
        }

        bool sent = false;
        using var budget = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        budget.CancelAfter(TimeSpan.FromSeconds(95));
        try
        {
            status.Text = "正在复核登记服务、Include 目标和 SSH 差异…";
            var fresh = await Bind(source, reviewed.Binding.Alias, reviewed.Binding, budget.Token);
            // A changed diff carries this fresh binding. Retain it for the next
            // confirmation so an older view uptime cannot look like a restart.
            SetBinding(source, fresh);
            var receipt = await source.ExportRegisteredSync(fresh, reviewed, budget.Token, () =>
            {
                budget.Token.ThrowIfCancellationRequested();
                VerifyCurrentSource(source);
                sent = true;
            });
            VerifyCurrentSource(source);
            ClearPage();
            result.Text = $"已导出 {receipt.HostsExported} 台主机到对端 {receipt.Path}";
            status.Text = "已收到对端导出回执。可重新读取差异。";
        }
        catch (RegisteredSyncChangedException changed)
        {
            VerifyCurrentSource(source);
            ShowDiff(changed.Latest);
            status.Text = changed.Message;
        }
        catch (Exception error) when (sent && !RegisteredManagementModel.DefinitiveRefusal(error))
        {
            if (closed) return;
            pending = new(source, reviewed);
            preview = null;
            status.Text = "导出结果待核对。";
            await ReadPending();
        }
        catch
        {
            if (!closed) ClearPage();
            throw;
        }
    }

    private async Task ReadPending()
    {
        if (pending is not { } saved) return;
        var expected = saved.Preview.Binding;
        result.Text = $"{expected.Label}\n待核对的对端路径  {RegisteredSyncPreview.Include}";
        try
        {
            var target = await Bind(saved.Source, expected.Alias, expected);
            var observed = await saved.Source.ReadRegisteredSync(target, lifetime.Token);
            VerifyCurrentSource(saved.Source);
            diff.Text = ConfigSyncModel.DescribeSshDiff(observed.Diff);
            result.Text += "\n已只读回查原服务的 SSH 差异。缺少可关联的回执，请在对端核对 Include 文件。";
        }
        catch (Exception error)
        {
            if (!closed) result.Text += "\n原服务暂不可回查。" + RegisteredSyncModel.Describe(error);
        }
    }

    private async Task Acknowledge()
    {
        if (pending is not { } saved) return;
        if (!await Confirm("确认已人工核对？", $"{saved.Preview.Binding.Label}\n对端 {RegisteredSyncPreview.Include}",
            "确认已核对", "AcknowledgeConfirm")) return;
        pending = null;
        ClearPage();
        status.Text = "已标记人工核对。请重新读取差异。";
    }

    private async Task CloseWindow()
    {
        if (closed || Busy) return;
        if (pending is { } saved && !await Confirm("导出结果待核对，关闭窗口？",
            $"{saved.Preview.Binding.Label}\n对端 {RegisteredSyncPreview.Include}", "关闭窗口", "CloseConfirm")) return;
        ForceClose();
    }

    private async Task<bool> Confirm(string title, string message, string primary, string id)
    {
        if (closed || root.XamlRoot == null || dialog != null) return false;
        var prompt = Id(new ContentDialog
        {
            Title = title, Content = new TextBlock { Text = message, TextWrapping = TextWrapping.Wrap,
                IsTextSelectionEnabled = true },
            PrimaryButtonText = primary, CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close,
            XamlRoot = root.XamlRoot
        }, id);
        dialog = prompt;
        Paint();
        try { return await prompt.ShowThemedAsync() == ContentDialogResult.Primary && !closed; }
        finally { dialog = null; if (!closed) Paint(); }
    }

    private async Task<string?> Run(Func<Task> work)
    {
        if (closed || Busy) return "登记服务 SSH 同步窗口正在处理操作。";
        busy = true;
        Paint();
        try { await work(); return null; }
        catch (Exception error)
        {
            var description = RegisteredSyncModel.Describe(error);
            if (!closed) status.Text = description;
            return description;
        }
        finally { busy = false; if (!closed) Paint(); }
    }

    private void Paint()
    {
        bool available = !Busy && !HasUnknown;
        bool bound = current is { } target && RegisteredSyncModel.Block(target) == null;
        refreshServices.IsEnabled = services.IsEnabled = sync.IsEnabled = doctor.IsEnabled = available;
        refresh.IsEnabled = available && (bound || current == null && services.SelectedItem is string);
        export.IsEnabled = available && bound && !doctorPage && preview?.HasCompleteHosts == true;
        readback.IsEnabled = acknowledge.IsEnabled = !Busy && HasUnknown;
        close.IsEnabled = !Busy;
        refresh.Content = doctorPage ? "重新运行 Doctor" : "读取 SSH 差异";
        include.Visibility = diff.Visibility = doctorPage ? Visibility.Collapsed : Visibility.Visible;
        export.Visibility = doctorPage ? Visibility.Collapsed : Visibility.Visible;
        doctorReport.Visibility = doctorPage ? Visibility.Visible : Visibility.Collapsed;
    }

    private static T Id<T>(T control, string id) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(control, "RegisteredSync" + id);
        return control;
    }

    private static Button Button(string caption, string id) => Id(new Button { Content = caption }, id);

    private static TextBlock Message(string id)
    {
        var text = Id(new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, id);
        AutomationProperties.SetLiveSetting(text, AutomationLiveSetting.Polite);
        return text;
    }

    private static ActionRow Bar(params UIElement[] controls) => ActionRow.Create(controls);

    private static void Row(Grid grid, FrameworkElement item, GridLength? height = null)
    {
        var index = grid.RowDefinitions.Count;
        grid.RowDefinitions.Add(new RowDefinition { Height = height ?? GridLength.Auto });
        Grid.SetRow(item, index);
        grid.Children.Add(item);
    }
}
