using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed partial class RegisteredTeamWindow : Window
{
    private readonly MainWindow owner;
    private readonly Func<RegisteredConnectionBinding, string, string, Task<string?>> navigate;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = new() { Padding = new Thickness(16), RowSpacing = 12 };
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", MinWidth = 235,
        PlaceholderText = "选择登记服务" }, "Service");
    private readonly TextBlock sourceText = Text("Source");
    private readonly TextBlock status = Text("Status");
    private readonly TextBlock result = Text("Result");
    private readonly TextBlock diff = Text("Diff");
    private readonly TextBlock templateDetails = Text("TemplateDetails");
    private readonly TextBlock snapshotDetails = Text("SnapshotDetails");
    private readonly Button refresh = Button("刷新登记", "Refresh");
    private readonly Button team = Button("团队配置", "Team");
    private readonly Button templates = Button("配置模板", "Templates");
    private readonly Button browse = Button("选择 JSON 文件…", "Browse");
    private readonly Button previewButton = Button("预览差异", "Preview");
    private readonly Button import = Button("确认导入…", "Import");
    private readonly Button export = Button("导出并另存为…", "Export");
    private readonly Button discard = Button("清空导入草稿…", "Discard");
    private readonly Button refreshTemplates = Button("刷新模板", "TemplateRefresh");
    private readonly Button applyTemplate = Button("应用所选模板…", "TemplateApply");
    private readonly Button rollback = Button("定位回滚快照…", "Rollback");
    private readonly Button review = Button("回读对端状态", "Review");
    private readonly Button acknowledge = Button("结束结果核对…", "Acknowledge");
    private readonly Button close = Button("关闭", "Close");
    private readonly TextBox importPath = Id(new TextBox { Header = "Windows 上的导入文件", PlaceholderText = "选择文件或填写完整路径" }, "ImportPath");
    private readonly ListView templateList = Id(new ListView { SelectionMode = ListViewSelectionMode.Single, MaxHeight = 250 }, "TemplateList");
    private readonly StackPanel teamPane = new() { Spacing = 10 };
    private readonly StackPanel templatePane = new() { Spacing = 10 };

    private DaemonClient? broker;
    private RegisteredManagementBinding? target;
    private RegisteredTeamSection section;
    private RegisteredTeamInput? inline;
    private RegisteredTeamPreview? plan;
    private ConfigSnapshotInfo? rollbackSnapshot;
    private PendingTeamWrite? pending;
    private ContentDialog? dialog;
    private bool busy, setting, closed, forceClose, reviewed;

    private abstract record PendingTeamWrite(RegisteredManagementBinding Target, string Label);
    private sealed record PendingImport(RegisteredManagementBinding Target, RegisteredTeamPreview Plan) :
        PendingTeamWrite(Target, $"导入 {Plan.Input.Label} · SHA-256 {Plan.Input.Fingerprint}");
    private sealed record PendingTemplate(RegisteredManagementBinding Target, ConfigTemplateInfo Template,
        ConfigSnapshotInfo[] Before) : PendingTeamWrite(Target, $"应用模板 {Template.Name}（{Template.Id}）");

    internal bool Busy => busy || dialog != null;
    internal bool HasDraft => inline != null || !string.IsNullOrWhiteSpace(importPath.Text);
    internal bool HasUnknown => pending != null;

    internal RegisteredTeamWindow(MainWindow owner, Func<RegisteredConnectionBinding, string, string, Task<string?>> navigate)
    {
        this.owner = owner;
        this.navigate = navigate;
        Title = "登记团队配置 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(850, area.Width), Math.Min(690, area.Height)));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = 630;
            presenter.PreferredMinimumHeight = 430;
        }
        AutomationProperties.SetName(templateList, "登记服务配置模板");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(result, AutomationLiveSetting.Polite);
        Row(UiTheme.SourceBar(services, refresh));
        Row(UiTheme.SourceDetails(sourceText));
        Row(Bar(team, templates));
        Row(status);
        var body = new StackPanel { Spacing = 16 };
        Add(teamPane, new TextBlock { Text = "文件在此 Windows 设备选择与保存。导入会更新所选登记服务。", TextWrapping = TextWrapping.Wrap },
            export, importPath, Bar(browse, previewButton, import, discard), diff);
        Add(templatePane, Bar(refreshTemplates, applyTemplate), templateList, templateDetails, snapshotDetails, rollback);
        Add(body, teamPane, templatePane, result);
        Row(new ScrollViewer { Content = body, VerticalScrollBarVisibility = ScrollBarVisibility.Auto }, star: true);
        Row(Bar(review, acknowledge, close));
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [previewButton, applyTemplate], quiet: [refresh, refreshTemplates, close], danger: [discard]);
        UiTheme.ToolStatus(status, sourceText);
        UiTheme.ToolLists(templateList);

        services.SelectionChanged += async (_, _) =>
        {
            if (!setting && !Busy && !HasDraft && !HasUnknown && services.SelectedItem is string alias)
                await Run(ct => SelectService(alias, ct));
        };
        refresh.Click += async (_, _) => await Run(ListServices);
        team.Click += (_, _) => { section = RegisteredTeamSection.Team; Paint(); };
        templates.Click += async (_, _) => await Run(ShowTemplates);
        browse.Click += async (_, _) => await Run(Browse);
        previewButton.Click += async (_, _) => await Run(Preview);
        import.Click += async (_, _) => await Run(Import);
        export.Click += async (_, _) => await Run(Export);
        discard.Click += async (_, _) => await Run(Discard);
        refreshTemplates.Click += async (_, _) => await Run(ShowTemplates);
        applyTemplate.Click += async (_, _) => await Run(ApplyTemplate);
        rollback.Click += async (_, _) => await Run(LocateRollback);
        review.Click += async (_, _) => await Run(ct => ReviewPending(ct));
        acknowledge.Click += async (_, _) => await Run(Acknowledge);
        close.Click += async (_, _) => await CloseWindow();
        templateList.SelectionChanged += (_, _) => Paint();
        importPath.TextChanged += (_, _) =>
        {
            if (setting || closed) return;
            inline = null;
            ClearPlan();
            Set(result, "");
            Set(status, "请预览当前文件的差异。");
            Paint();
        };
        root.Loaded += async (_, _) => { if (services.ItemsSource == null && !Busy) await Run(ListServices); };
        AppWindow.Closing += async (_, args) =>
        {
            if (forceClose || (!Busy && !HasDraft && !HasUnknown)) return;
            args.Cancel = true;
            await CloseWindow();
        };
        Closed += (_, _) => { closed = true; lifetime.Cancel(); lifetime.Dispose(); };
        Set(status, "请选择登记服务。");
        Paint();
    }

    internal bool NavigationCurrent(RegisteredConnectionBinding binding) => !closed && !HasUnknown &&
        owner.RegisteredSettingsSource is { } source && broker == source &&
        services.SelectedItem as string == binding.Alias && target?.Connection.SameTarget(binding) == true;

    internal async Task<string?> OpenAsync(RegisteredConnectionBinding binding, string tool, string arguments)
    {
        if (closed || Busy || HasUnknown) return "登记团队配置窗口正在处理操作或仍有结果待核对。";
        if (HasDraft) return "登记团队配置有未提交的导入草稿，请先处理草稿。";
        return await Run(async ct =>
        {
            var request = RegisteredTeamPrefill.Parse(tool, arguments);
            var source = owner.RegisteredSettingsSource ?? throw new DaemonInstanceChangedException();
            var bound = await Bind(source, binding.Alias, ct, binding, request.Section == RegisteredTeamSection.Templates);
            ConfigTemplateInfo[]? rows = null;
            ConfigTemplateInfo? selected = null;
            if (request.Section == RegisteredTeamSection.Templates)
            {
                using var deadline = Deadline(ct, 18);
                rows = await source.ReadRegisteredTeamTemplates(bound, deadline.Token);
                if (request.Template is { } id)
                    selected = rows.FirstOrDefault(row => row.Id == id) ??
                        throw new InvalidOperationException("指定模板已不在登记服务列表中。");
            }
            EnsureBroker(source);
            SetTarget(source, bound);
            section = request.Section;
            if (rows != null) SetTemplates(rows, selected?.Id);
            SetDraft(request.Path ?? "", request.Config is { } config ? RegisteredTeamInput.FromConfig(config) : null);
            Set(status, request.Section == RegisteredTeamSection.Export ? "已定位导出。点击「导出并另存为」选择 Windows 保存位置。" :
                HasDraft ? "已预填导入来源。请选择预览差异。" : request.Section == RegisteredTeamSection.Templates
                    ? $"已读取所选服务的 {rows!.Length} 个模板。" : "已绑定登记服务。请选择导入文件或导出团队配置。");
            Activate();
        });
    }

    internal void ForceClose()
    {
        if (closed) return;
        forceClose = true;
        dialog?.Hide();
        Close();
    }

    private async Task CloseWindow()
    {
        if (closed || Busy) return;
        if (HasUnknown && !await Confirm("离开结果核对？", PendingDescription() +
            "\n关闭后请在此登记服务上完成核对。", "关闭窗口")) return;
        if (!HasUnknown && HasDraft && !await Confirm("放弃导入草稿？", DraftDescription(), "放弃并关闭")) return;
        ForceClose();
    }

    private async Task<string?> Run(Func<CancellationToken, Task> action)
    {
        if (closed || Busy) return "登记团队配置窗口正在处理操作。";
        busy = true;
        Paint();
        try { await action(lifetime.Token); return null; }
        catch (Exception error)
        {
            string message = Failure(error);
            if (!closed) Set(status, message);
            return message;
        }
        finally { busy = false; Paint(); }
    }

    private async Task ListServices(CancellationToken ct)
    {
        var source = owner.RegisteredSettingsSource ?? throw new DaemonInstanceChangedException();
        var registry = await DaemonClient.ReadMonitorRegistry(ct);
        EnsureBroker(source);
        var selected = services.SelectedItem as string;
        if (target is { } bound && (broker != source || bound.Connection.Registry.Revision != registry.Revision))
        {
            SetTarget(null, null);
            selected = null;
        }
        SetServices(registry, selected);
        if (selected != null) await SelectService(selected, ct);
        else Set(status, registry.Entries.Length == 0 ? "本机暂无登记服务。" : "请选择登记服务。");
    }

    private async Task SelectService(string alias, CancellationToken ct)
    {
        var source = owner.RegisteredSettingsSource ?? throw new DaemonInstanceChangedException();
        if (target?.Connection.Alias != alias) SetTarget(null, null);
        Set(sourceText, $"登记服务「{alias}」");
        Set(status, "正在核对所选登记服务…");
        RegisteredManagementBinding bound;
        try { bound = await Bind(source, alias, ct); }
        catch
        {
            SetTarget(null, null);
            Set(sourceText, $"登记服务「{alias}」");
            throw;
        }
        SetTarget(source, bound);
        if (section == RegisteredTeamSection.Templates) await ShowTemplates(ct);
        else Set(status, "已绑定登记服务。请选择导入文件或导出团队配置。");
    }

    private async Task<RegisteredManagementBinding> Bind(DaemonClient source, string alias, CancellationToken ct,
        RegisteredConnectionBinding? expected = null, bool template = false)
    {
        using var deadline = Deadline(ct, 18);
        var bound = await source.BindRegisteredManagement(alias, deadline.Token, expected);
        EnsureBroker(source);
        RegisteredTeamModel.RequireAccess(bound, template);
        return bound;
    }

    private void EnsureBroker(DaemonClient source)
    {
        if (closed || owner.RegisteredSettingsSource != source) throw new DaemonInstanceChangedException();
    }

    private void RequireCurrent(DaemonClient source, RegisteredManagementBinding bound)
    {
        RequireBoundTarget(source, bound);
        if (services.SelectedItem as string != bound.Connection.Alias) throw new DaemonInstanceChangedException();
    }

    private void RequireBoundTarget(DaemonClient source, RegisteredManagementBinding bound)
    {
        // The HTTP client's send hook may run on a worker thread.
        EnsureBroker(source);
        if (broker != source || target?.Connection.SameTarget(bound.Connection) != true)
            throw new DaemonInstanceChangedException();
    }

    private (DaemonClient Source, RegisteredManagementBinding Target) Selected()
    {
        if (broker is not { } source || target is not { } bound) throw new DaemonInstanceChangedException();
        RequireCurrent(source, bound);
        return (source, bound);
    }

    private void SetTarget(DaemonClient? source, RegisteredManagementBinding? bound)
    {
        var previous = target;
        target = bound;
        broker = source;
        if (bound == null || previous?.Connection.SameTarget(bound.Connection) != true)
        {
            SetTemplates([], null);
            Set(result, "");
            rollbackSnapshot = null;
            ClearPlan();
        }
        if (bound != null)
        {
            SetServices(bound.Connection.Registry, bound.Connection.Alias);
            Set(sourceText, Identity(bound));
        }
        else Set(sourceText, "");
    }

    private void SetServices(MonitorRegistry registry, string? alias)
    {
        setting = true;
        try
        {
            services.ItemsSource = registry.Entries.Select(item => item.Alias).Order(StringComparer.Ordinal).ToArray();
            services.SelectedItem = alias;
        }
        finally { setting = false; }
    }

    private void SetTemplates(ConfigTemplateInfo[] rows, string? id)
    {
        templateList.ItemsSource = rows;
        var selected = rows.FirstOrDefault(row => row.Id == id);
        templateList.SelectedItem = selected;
        if (selected != null) templateList.ScrollIntoView(selected);
    }

    private static string Identity(RegisteredManagementBinding target) =>
        $"{target.Label}\n对端实例 {target.Connection.Peer.InstanceId:D} · 本机登记代理 {target.Connection.Local.InstanceId:D}";

    private static CancellationTokenSource Deadline(CancellationToken ct, int seconds)
    {
        var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromSeconds(seconds));
        return deadline;
    }

    private async Task<bool> Confirm(string title, string message, string primary)
    {
        if (closed || dialog != null || root.XamlRoot == null) return false;
        var details = Text("ConfirmTarget");
        Set(details, message);
        var prompt = Id(new ContentDialog { XamlRoot = root.XamlRoot, Title = title, Content = new ScrollViewer
            { Content = details, MaxHeight = 340, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
            PrimaryButtonText = primary, CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close }, "Confirm");
        dialog = prompt;
        try { return await prompt.ShowThemedAsync() == ContentDialogResult.Primary; }
        finally { dialog = null; Paint(); }
    }

    private static string Failure(Exception error) => error switch
    {
        DaemonApiException { Code: "remote_service_transport_required" } => "团队配置和模板需要登记 HTTPS 或回环地址。",
        InvalidOperationException or ArgumentException or FormatException => error.Message,
        InvalidDataException => error.Message,
        FileNotFoundException or DirectoryNotFoundException => "找不到 Windows 导入文件。请检查路径并重新预览。",
        UnauthorizedAccessException => "Windows 无法访问所选文件。",
        JsonException => "团队配置 JSON 无法解析，请检查文件或预填参数。",
        OperationCanceledException => "等待操作已结束。请检查所选服务和文件。",
        DaemonApiException { StatusCode: HttpStatusCode.BadRequest } => "登记服务拒绝了该配置或模板。请检查输入并刷新。",
        _ => DaemonClient.MonitorFailure(error) switch
        {
            MonitorIssue.Changed => "登记信息、服务实例或选择已变化。请刷新后重新选择。",
            MonitorIssue.Unsupported => "团队配置和模板需要两端 daemon 支持登记服务扩展设置。",
            MonitorIssue.Refused => "团队配置和模板需要完整管理员权限，当前登记或服务令牌受限。",
            MonitorIssue.InvalidResponse => "登记服务返回的数据无法读取。",
            _ when error is IOException => "文件读写失败，请检查路径、权限及可用空间。",
            _ => "登记服务离线或未响应。请检查连接后刷新。"
        }
    };

    private void Paint()
    {
        if (closed) return;
        bool canSelect = !Busy && !HasDraft && !HasUnknown;
        bool ready = !Busy && !HasUnknown && target != null && broker != null && broker == owner.RegisteredSettingsSource;
        bool templatePage = section == RegisteredTeamSection.Templates;
        services.IsEnabled = canSelect && services.Items.Count > 0;
        refresh.IsEnabled = canSelect;
        team.IsEnabled = !Busy && !HasUnknown && section != RegisteredTeamSection.Team;
        templates.IsEnabled = ready && !HasDraft && !templatePage;
        teamPane.Visibility = templatePage ? Visibility.Collapsed : Visibility.Visible;
        templatePane.Visibility = templatePage ? Visibility.Visible : Visibility.Collapsed;
        importPath.IsEnabled = ready;
        browse.IsEnabled = export.IsEnabled = ready;
        previewButton.IsEnabled = ready && HasDraft;
        import.Visibility = section == RegisteredTeamSection.ImportPreview ? Visibility.Collapsed : Visibility.Visible;
        import.IsEnabled = ready && plan != null && section != RegisteredTeamSection.ImportPreview;
        discard.IsEnabled = !Busy && !HasUnknown && HasDraft;
        refreshTemplates.IsEnabled = templateList.IsEnabled = ready;
        applyTemplate.IsEnabled = ready && !HasDraft && templateList.SelectedItem is ConfigTemplateInfo;
        rollback.IsEnabled = ready && rollbackSnapshot != null;
        rollback.Visibility = rollbackSnapshot == null ? Visibility.Collapsed : Visibility.Visible;
        review.IsEnabled = HasUnknown && !Busy;
        acknowledge.IsEnabled = HasUnknown && reviewed && !Busy;
        review.Visibility = acknowledge.Visibility = HasUnknown ? Visibility.Visible : Visibility.Collapsed;
        close.IsEnabled = !Busy;
        Set(templateDetails, templateList.SelectedItem is ConfigTemplateInfo item ? RegisteredTeamModel.DescribeTemplate(item) : "");
        Set(snapshotDetails, rollbackSnapshot is { } snapshot ? $"可回滚的快照：{snapshot}" : "");
    }

    private static T Id<T>(T element, string name) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, "RegisteredTeam" + name);
        return element;
    }

    private static TextBlock Text(string name) => Id(new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, name);
    private static Button Button(string label, string name) => Id(new Button { Content = label }, name);

    private static void Set(TextBlock target, string value)
    {
        target.Text = value;
        AutomationProperties.SetHelpText(target, value);
    }

    private static void Add(StackPanel panel, params UIElement[] children)
    {
        foreach (var child in children) panel.Children.Add(child);
    }

    private static StackPanel Bar(params UIElement[] children)
    {
        var panel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        Add(panel, children);
        return panel;
    }

    private void Row(FrameworkElement element, bool star = false)
    {
        Grid.SetRow(element, root.RowDefinitions.Count);
        root.RowDefinitions.Add(new RowDefinition { Height = star ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        root.Children.Add(element);
    }
}
