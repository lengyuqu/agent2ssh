using System;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed class RegisteredCredentialsWindow : Window
{
    private readonly MainWindow owner;
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(900) };
    private readonly Grid root = new() { Padding = new Thickness(16), RowSpacing = 11 };
    private readonly ComboBox services = Id(new ComboBox { Header = "登记服务", MinWidth = 250,
        PlaceholderText = "选择登记服务" }, "Service");
    private readonly ComboBox hosts = Id(new ComboBox { Header = "已授权的 SSH 主机", MinWidth = 310,
        PlaceholderText = "选择主机" }, "Host");
    private readonly ListView prompts = Id(new ListView { SelectionMode = ListViewSelectionMode.Single,
        MaxHeight = 175, HorizontalContentAlignment = HorizontalAlignment.Stretch }, "PromptList");
    private readonly PasswordBox passphrase = Id(new PasswordBox { Header = "SSH 密钥口令",
        PasswordRevealMode = PasswordRevealMode.Hidden, MaxWidth = 390, HorizontalAlignment = HorizontalAlignment.Left }, "Passphrase");
    private readonly PasswordBox answer = Id(new PasswordBox { Header = "交互应答",
        PasswordRevealMode = PasswordRevealMode.Hidden, MaxWidth = 390, HorizontalAlignment = HorizontalAlignment.Left }, "Answer");
    private readonly StackPanel credentialPane = new() { Spacing = 9 };
    private readonly StackPanel promptPane = new() { Spacing = 9 };
    private readonly TextBlock sourceLabel = Text("Source");
    private readonly TextBlock status = Text("Status");
    private readonly TextBlock credentialStatus = Text("CredentialStatus");
    private readonly TextBlock recovery = Text("Recovery");
    private readonly TextBlock cacheNote = Text("CacheNote");
    private readonly TextBlock route = Text("Route");
    private readonly TextBlock promptCount = Text("PromptCount");
    private readonly TextBlock selectedPrompt = Text("SelectedPrompt");
    private readonly TextBlock result = Text("Result");
    private readonly Button registryRefresh = Button("刷新登记", "RegistryRefresh");
    private readonly Button refresh = Button("刷新状态", "Refresh");
    private readonly Button submitAnswer = Button("提交单次应答", "Respond");
    private readonly Button remember = Button("设置临时口令", "Remember");
    private readonly Button forget = Button("清除所选主机…", "Forget");
    private readonly Button clear = Button("清空服务缓存…", "Clear");
    private readonly Button review = Button("只读回查", "Review");
    private readonly Button acknowledge = Button("结束核对", "Acknowledge");
    private readonly Button close = Button("关闭", "Close");
    private readonly ToggleButton credentialsTab = Id(new ToggleButton { Content = "凭据与口令缓存" }, "CredentialsTab");
    private readonly ToggleButton promptsTab = Id(new ToggleButton { Content = "SSH 交互提示" }, "PromptsTab");

    private DaemonClient? broker;
    private RegisteredCredentialView? view;
    private CancellationTokenSource? operation, poll;
    private ContentDialog? dialog;
    private UnknownWrite? pending;
    private bool promptsSection, closed, forceClose, changing, listing, reviewed, promptsReadable;
    private RegisteredCredentialPrompt[] shownPrompts = [];

    private sealed record UnknownWrite(RegisteredCredentialPrompt? Prompt);

    internal bool Busy => operation != null || dialog != null;
    internal bool HasDraft => passphrase.Password.Length != 0 || answer.Password.Length != 0;
    internal bool HasUnknown => pending != null;

    internal RegisteredCredentialsWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "登记服务凭据 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(790, area.Width), Math.Min(675, area.Height)));
        AutomationProperties.SetName(prompts, "待处理 SSH 交互提示");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        AutomationProperties.SetLiveSetting(result, AutomationLiveSetting.Polite);
        Row(UiTheme.SourceBar(services, registryRefresh));
        Row(UiTheme.SourceDetails(sourceLabel));
        Row(Bar(credentialsTab, promptsTab, refresh));
        Row(status);
        Add(credentialPane, credentialStatus, recovery, cacheNote, hosts, route, passphrase, Bar(remember, forget, clear));
        Add(promptPane, TextWith("提示来自所选服务。请将编号和提示文字与正在进行的 SSH 操作核对，确认后再应答。"),
            promptCount, prompts, selectedPrompt, answer, submitAnswer);
        var body = new StackPanel { Spacing = 14 };
        Add(body, credentialPane, promptPane, result);
        Row(new ScrollViewer { Content = body, VerticalScrollBarVisibility = ScrollBarVisibility.Auto }, star: true);
        Row(Bar(review, acknowledge, close));
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [submitAnswer, remember], quiet: [registryRefresh, close], danger: [forget, clear]);
        UiTheme.ToolStatus(status, sourceLabel);
        UiTheme.ToolLists(prompts);

        root.Loaded += async (_, _) => { if (!listing && services.ItemsSource == null && !Busy) await Run(List); };
        timer.Tick += async (_, _) => await FollowPrompts();
        timer.Start();
        registryRefresh.Click += async (_, _) => await Run(List);
        refresh.Click += async (_, _) => await Run(Refresh);
        services.SelectionChanged += async (_, _) =>
        {
            if (changing || Busy) return;
            ClearView();
            if (services.SelectedItem is string alias) await Run(ct => Select(alias, null, ct));
        };
        hosts.SelectionChanged += (_, _) => { if (!changing) passphrase.Password = ""; Paint(); };
        prompts.SelectionChanged += (_, _) => { if (!changing) answer.Password = ""; Paint(); };
        passphrase.PasswordChanged += (_, _) => Paint();
        answer.PasswordChanged += (_, _) => Paint();
        credentialsTab.Click += (_, _) => ShowSection(false);
        promptsTab.Click += (_, _) => ShowSection(true);
        submitAnswer.Click += async (_, _) => await Run(Respond);
        remember.Click += async (_, _) => await Run(ct => ChangeCache(CacheAction.Remember, ct));
        forget.Click += async (_, _) => await Run(ct => ChangeCache(CacheAction.Forget, ct));
        clear.Click += async (_, _) => await Run(ct => ChangeCache(CacheAction.Clear, ct));
        review.Click += async (_, _) => await Run(Review);
        acknowledge.Click += (_, _) => { if (reviewed) { pending = null; reviewed = false; Paint(); } };
        close.Click += async (_, _) => await CloseWindow();
        AppWindow.Closing += async (_, args) =>
        {
            if (forceClose || (!Busy && !HasDraft && !HasUnknown)) return;
            args.Cancel = true;
            await CloseWindow();
        };
        Closed += (_, _) =>
        {
            closed = true;
            timer.Stop();
            operation?.Cancel();
            ClearView();
        };
        Set(status, "请选择登记服务。");
        Paint();
    }

    internal bool NavigationCurrent(RegisteredConnectionBinding binding) => !closed && !HasUnknown &&
        broker == owner.RegisteredSettingsSource && view?.Binding.Connection.SameTarget(binding) == true;

    internal async Task<string?> OpenAsync(RegisteredConnectionBinding binding, string tool, string arguments)
    {
        if (closed || Busy || HasUnknown) return "登记凭据窗口正在处理操作或仍有结果待核对。";
        if (HasDraft) return "登记凭据窗口有未提交的输入，请先处理或清空。";
        return await Run(async ct =>
        {
            bool openPrompts = RegisteredCredentialsModel.OpenPrompts(tool, arguments);
            ClearView();
            SetServices(binding.Registry, binding.Alias);
            await Select(binding.Alias, binding, ct);
            ShowSection(openPrompts);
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
        if (HasUnknown && !await Confirm("离开结果核对？", "请在原 SSH 操作中核对此次提交结果。", "关闭窗口")) return;
        if (HasDraft && !await Confirm("放弃已输入内容？", "关闭窗口会清除已输入的临时口令和应答。", "放弃并关闭")) return;
        ForceClose();
    }

    private async Task<string?> Run(Func<CancellationToken, Task> act)
    {
        if (closed || Busy) return "登记凭据窗口正在处理操作。";
        poll?.Cancel();
        using var work = new CancellationTokenSource();
        operation = work;
        Paint();
        try { await act(work.Token); return null; }
        catch (Exception error)
        {
            string message = RegisteredCredentialsModel.Failure(error);
            if (RegisteredCredentialsModel.ChangesBinding(error)) Invalidate(message);
            else if (!closed && !work.IsCancellationRequested) Set(status, message);
            return message;
        }
        finally { operation = null; Paint(); }
    }

    private async Task List(CancellationToken ct)
    {
        listing = true;
        try
        {
            var source = Source();
            var registry = await DaemonClient.ReadMonitorRegistry(ct);
            RequireSource(source, ct);
            string? selected = services.SelectedItem as string;
            if (view is { } current && (source != broker || current.Binding.Connection.Registry.Revision != registry.Revision))
            {
                ClearView();
                selected = null;
            }
            SetServices(registry, selected);
            if (services.SelectedItem is string alias) await Select(alias, view?.Binding.Connection, ct);
            else Set(status, registry.Entries.Length == 0 ? "本机暂无登记服务。" : "请选择登记服务。");
        }
        finally { listing = false; }
    }

    private Task Refresh(CancellationToken ct) => services.SelectedItem is string alias
        ? Select(alias, view?.Binding.Connection, ct) : List(ct);

    private async Task Select(string alias, RegisteredConnectionBinding? expected, CancellationToken ct)
    {
        var source = Source();
        var old = view;
        var host = hosts.SelectedItem as RegisteredCredentialHost;
        var prompt = prompts.SelectedItem as RegisteredCredentialPrompt;
        ClearView();
        Set(sourceLabel, $"登记服务「{alias}」");
        Set(status, "正在核对服务身份与凭据权限…");
        var current = await source.OpenRegisteredCredentials(alias, expected, ct);
        RequireSource(source, ct);
        broker = source;
        view = current;
        Set(sourceLabel, $"{current.Binding.Label} · 实例 {current.Binding.Connection.Peer.InstanceId:D}");
        ApplyHosts(current, host != null && old?.Binding.Connection.SameTarget(current.Binding.Connection) == true ? host : null);
        Set(status, "已核对所选登记服务的身份和权限。");
        await ReadPrompts(source, current, ct, prompt);
    }

    private async Task FollowPrompts()
    {
        if (closed) return;
        if (broker != null && broker != owner.RegisteredBroker)
        {
            operation?.Cancel();
            Invalidate("本机登记代理已变化。请重新选择服务。");
        }
        if (Busy || poll != null || owner.RegisteredSettingsSource == null || broker is not { } source || view is not { } current)
            return;
        using var request = new CancellationTokenSource();
        poll = request;
        try { await ReadPrompts(source, current, request.Token); }
        catch (Exception error)
        {
            if (!closed && !request.IsCancellationRequested && RegisteredCredentialsModel.ChangesBinding(error))
                Invalidate(RegisteredCredentialsModel.Failure(error));
        }
        finally { poll = null; Paint(); }
    }

    private async Task ReadPrompts(DaemonClient source, RegisteredCredentialView current, CancellationToken ct,
        RegisteredCredentialPrompt? restore = null)
    {
        try
        {
            var pendingPrompts = await source.ReadRegisteredCredentialPrompts(current.Binding, ct);
            RequireTarget(source, current, ct);
            var previous = prompts.SelectedItem as RegisteredCredentialPrompt ?? restore;
            SetPrompts(pendingPrompts.Where(prompt => !DaemonClient.RegisteredPromptAttempted(current.Binding, prompt)).ToArray(), previous, true);
        }
        catch (Exception error) when (!closed && !ct.IsCancellationRequested && !RegisteredCredentialsModel.ChangesBinding(error))
        {
            RequireTarget(source, current, ct);
            SetPrompts([], null, false);
        }
    }

    private async Task Respond(CancellationToken ct)
    {
        if (HasUnknown || prompts.SelectedItem is not RegisteredCredentialPrompt prompt || !promptsReadable || answer.Password.Length == 0) return;
        var (source, current) = CurrentTarget();
        var value = answer.Password;
        answer.Password = "";
        try
        {
            bool delivered = await source.AnswerRegisteredCredentialPrompt(current.Binding, prompt, value, ct);
            RequireTarget(source, current, ct);
            Set(result, delivered ? "已提交应答。请查看原 SSH 操作的认证结果。" : "该提示已过期或已被处理。");
            SetPrompts(shownPrompts.Where(row => row != prompt).ToArray(), null, promptsReadable);
        }
        catch (ManagementResultUnknownException) { MarkUnknown(source, current, new(prompt), ct); }
    }

    private enum CacheAction { Remember, Forget, Clear }

    private async Task ChangeCache(CacheAction action, CancellationToken ct)
    {
        if (HasUnknown) return;
        var (source, current) = CurrentTarget();
        var host = action == CacheAction.Clear ? null : hosts.SelectedItem as RegisteredCredentialHost;
        if (host == null && action != CacheAction.Clear) return;
        if (action == CacheAction.Clear && !await Confirm("清空登记服务的全部临时口令？",
            current.Binding.Label + "\n将清空此服务在内存中缓存的全部 SSH 密钥口令。", "清空缓存")) return;
        if (action == CacheAction.Forget && !await Confirm("清除所选主机的临时口令？",
            current.Binding.Label + "\n" + host, "清除口令")) return;
        RequireTarget(source, current, ct);
        string? value = action == CacheAction.Remember ? passphrase.Password : null;
        passphrase.Password = "";
        if (value is { Length: 0 }) return;
        try
        {
            await source.ChangeRegisteredPassphrase(current.Binding, host, value, ct);
            RequireTarget(source, current, ct);
            Set(result, action switch
            {
                CacheAction.Remember => $"已为 {host} 设置临时口令。",
                CacheAction.Forget => $"已清除 {host} 的临时口令。",
                _ => "已清空所选服务的临时口令缓存。"
            });
        }
        catch (ManagementResultUnknownException) { MarkUnknown(source, current, new(null), ct); }
    }

    private void MarkUnknown(DaemonClient source, RegisteredCredentialView current, UnknownWrite write, CancellationToken ct)
    {
        RequireTarget(source, current, ct);
        pending = write;
        reviewed = false;
        ClearDrafts();
        if (write.Prompt is { } prompt) SetPrompts(shownPrompts.Where(row => row != prompt).ToArray(), null, promptsReadable);
        Set(result, "结果待确认。请只读回查并查看原 SSH 操作的结果。");
    }

    private async Task Review(CancellationToken ct)
    {
        if (pending is not { } change) return;
        var (source, current) = CurrentTarget();
        var checkedView = await source.OpenRegisteredCredentials(current.Binding.Connection.Alias, current.Binding.Connection, ct);
        bool? present = null;
        if (change.Prompt is { } prompt)
        {
            var rows = await source.ReadRegisteredCredentialPrompts(checkedView.Binding, ct);
            present = rows.Any(row => row.Nonce == prompt.Nonce);
        }
        RequireTarget(source, current, ct);
        view = checkedView;
        ApplyHosts(checkedView, null);
        reviewed = true;
        Set(result, RegisteredCredentialsModel.ObserveUnknown(present));
    }

    private void ApplyHosts(RegisteredCredentialView current, RegisteredCredentialHost? previous)
    {
        changing = true;
        hosts.ItemsSource = current.Hosts;
        hosts.SelectedItem = previous == null ? null : current.Hosts.FirstOrDefault(previous.SameRoute);
        changing = false;
        Set(credentialStatus, current.Summary.Label);
        Set(recovery, current.Summary.RecoveryGuide ?? "");
        Set(cacheNote, current.Binding.PeerSupports(RegisteredCredentialsModel.CacheCapability)
            ? "临时口令仅保存在所选服务进程的内存中，服务重启后失效。"
            : "服务版本未提供临时口令缓存操作。");
    }

    private void SetPrompts(RegisteredCredentialPrompt[] rows, RegisteredCredentialPrompt? previous, bool readable)
    {
        promptsReadable = readable;
        var selection = previous == null ? null : rows.FirstOrDefault(row => row == previous);
        if (selection == null) answer.Password = "";
        if (!shownPrompts.SequenceEqual(rows) || prompts.SelectedItem as RegisteredCredentialPrompt != selection)
        {
            changing = true;
            prompts.ItemsSource = rows;
            prompts.SelectedItem = selection;
            changing = false;
        }
        shownPrompts = rows;
        Set(promptCount, readable ? $"当前等待中的提示：{rows.Length} 条" : "暂时无法确认待处理提示。");
        Paint();
    }

    private void SetServices(MonitorRegistry registry, string? selected)
    {
        changing = true;
        services.ItemsSource = registry.Entries.Select(entry => entry.Alias).ToArray();
        services.SelectedItem = selected;
        changing = false;
    }

    private void ShowSection(bool openPrompts)
    {
        if (promptsSection != openPrompts) ClearDrafts();
        promptsSection = openPrompts;
        Paint();
    }

    private DaemonClient Source() => owner.RegisteredSettingsSource ?? throw new DaemonInstanceChangedException();
    private (DaemonClient Source, RegisteredCredentialView Current) CurrentTarget() =>
        view is { } current && broker is { } source && source == owner.RegisteredSettingsSource
            ? (source, current) : throw new DaemonInstanceChangedException();

    private void RequireSource(DaemonClient source, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        if (closed || owner.RegisteredBroker != source) throw new DaemonInstanceChangedException();
    }

    private void RequireTarget(DaemonClient source, RegisteredCredentialView current, CancellationToken ct)
    {
        RequireSource(source, ct);
        if (broker != source || view != current) throw new DaemonInstanceChangedException();
    }

    private void ClearDrafts() { passphrase.Password = ""; answer.Password = ""; }

    private void ClearView()
    {
        poll?.Cancel();
        broker = null;
        view = null;
        pending = null;
        reviewed = false;
        ClearDrafts();
        hosts.ItemsSource = null;
        SetPrompts([], null, false);
        foreach (var label in new[] { sourceLabel, credentialStatus, recovery, cacheNote, promptCount, result }) Set(label, "");
    }

    private void Invalidate(string message)
    {
        if (closed) return;
        bool wasUnknown = HasUnknown;
        dialog?.Hide();
        ClearView();
        Set(status, wasUnknown ? message + " 请在原 SSH 操作中核对该服务的提交结果。" : message);
    }

    private async Task<bool> Confirm(string title, string message, string action)
    {
        if (root.XamlRoot == null || dialog != null || closed) return false;
        var confirm = Id(new ContentDialog { XamlRoot = root.XamlRoot, Title = title,
            Content = TextWith(message), PrimaryButtonText = action, CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close }, "Confirm");
        dialog = confirm;
        Paint();
        try { return await confirm.ShowThemedAsync() == ContentDialogResult.Primary; }
        finally { dialog = null; Paint(); }
    }

    private void Paint()
    {
        if (closed) return;
        bool idle = !Busy && owner.RegisteredSettingsSource != null;
        bool writable = idle && view != null && !HasUnknown && broker == owner.RegisteredSettingsSource;
        bool cache = writable && view?.Binding.PeerSupports(RegisteredCredentialsModel.CacheCapability) == true;
        var host = hosts.SelectedItem as RegisteredCredentialHost;
        var prompt = prompts.SelectedItem as RegisteredCredentialPrompt;
        services.IsEnabled = idle && !HasUnknown && services.Items.Count != 0;
        refresh.IsEnabled = registryRefresh.IsEnabled = idle && !HasUnknown;
        credentialsTab.IsEnabled = promptsTab.IsEnabled = !Busy;
        credentialsTab.IsChecked = !promptsSection;
        promptsTab.IsChecked = promptsSection;
        credentialPane.Visibility = promptsSection ? Visibility.Collapsed : Visibility.Visible;
        promptPane.Visibility = promptsSection ? Visibility.Visible : Visibility.Collapsed;
        hosts.IsEnabled = cache && hosts.Items.Count != 0;
        passphrase.IsEnabled = forget.IsEnabled = cache && host != null;
        remember.IsEnabled = passphrase.IsEnabled && passphrase.Password.Length != 0;
        clear.IsEnabled = cache;
        prompts.IsEnabled = writable && promptsReadable;
        answer.IsEnabled = prompts.IsEnabled && prompt != null;
        submitAnswer.IsEnabled = answer.IsEnabled && answer.Password.Length != 0;
        review.Visibility = acknowledge.Visibility = HasUnknown ? Visibility.Visible : Visibility.Collapsed;
        review.IsEnabled = idle && HasUnknown && view != null;
        acknowledge.IsEnabled = idle && HasUnknown && reviewed;
        close.IsEnabled = !Busy;
        Set(route, host == null ? "" : string.Join(" → ", host.Route.Profiles.Select(row => $"{row.Name} ({row.Address})")));
        Set(selectedPrompt, prompt?.ToString() ?? "");
    }

    private static T Id<T>(T element, string name) where T : DependencyObject
    {
        AutomationProperties.SetAutomationId(element, "RegisteredCredentials" + name);
        return element;
    }

    private static TextBlock Text(string name) => Id(TextWith(""), name);
    private static TextBlock TextWith(string value) => new() { Text = value, TextWrapping = TextWrapping.Wrap };
    private static Button Button(string label, string name) => Id(new Button { Content = label }, name);
    private static void Set(TextBlock target, string value) { target.Text = value; AutomationProperties.SetHelpText(target, value); }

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

    private void Row(FrameworkElement item, bool star = false)
    {
        Grid.SetRow(item, root.RowDefinitions.Count);
        root.RowDefinitions.Add(new RowDefinition { Height = star ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        root.Children.Add(item);
    }
}
