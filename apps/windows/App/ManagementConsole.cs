using System;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.Windows.Storage.Pickers;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    // Named pivot indices keep call sites from drifting when a page is inserted.
    private const int CredentialPaneIndex = 0;
    private const int KeyPaneIndex = 1;
    private const int ProxyPaneIndex = 3;
    private const int SnippetPaneIndex = 5;
    private const int RecordingPaneIndex = 6;
    private const int DiagnosticsPaneIndex = 7;
    private const int HelpPaneIndex = 8;
    private const int AgentPaneIndex = 9;

    private HostGroup[] hostGroups = [];
    private AuthPrompt[] authPrompts = [];
    private CredentialStatus? credentials;
    private bool managementBusy, readingPrompts, editDialogOpen;
    private int managementRead;
    private string? promptNotice;

    private string GroupName(string id) => hostGroups.FirstOrDefault(item => item.Id == id)?.Name ??
        (id == "default" ? "默认分组" : id);
    private int GroupOrder(string id) => hostGroups.FirstOrDefault(item => item.Id == id)?.SortOrder ?? 0;
    private bool Supports(string feature) => client?.Supports(feature) == true;

    private void ShowManagement(object sender, RoutedEventArgs e)
    {
        Page(ManagementPage);
        if (client is { } source) _ = LoadManagement(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    private void RefreshManagement(object sender, RoutedEventArgs e)
    {
        if (client is { } source) _ = LoadManagement(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    private void ManagementTabChanged(object sender, SelectionChangedEventArgs e)
    {
        // The Pivot reports the changed item as the source, not the Pivot itself, so comparing
        // against ManagementTabs would drop every selection change and no page would load.
        if (sender is not Pivot) return;
        // Paint the newly selected page before the read returns, so its empty state and its
        // controls are readable immediately instead of after a round trip.
        if (ManagementTabs.SelectedIndex == SnippetPaneIndex) PaintSnippets();
        // The newly selected page is painted from its own Loaded handler too, so a Pivot that
        // creates its content lazily still shows state before the read returns.
        if (ManagementTabs.SelectedIndex == RecordingPaneIndex) PaintRecordings();
        if (ManagementTabs.SelectedIndex == DiagnosticsPaneIndex) PaintDiagnostics();
        if (ManagementTabs.SelectedIndex == HelpPaneIndex) PaintHelp();
        if (ManagementPage.Visibility == Visibility.Visible && client is { } source) _ = LoadManagement(source);
    }

    private void ManagementSelectionChanged(object sender, SelectionChangedEventArgs e) => UpdateManagementActions();

    private void ResetManagement()
    {
        hostGroups = [];
        authPrompts = [];
        credentials = null;
        readingPrompts = false;
        promptNotice = null;
        managementRead++;
        if (closed) return;
        KeyList.ItemsSource = null;
        GroupList.ItemsSource = null;
        ProxyList.ItemsSource = null;
        PromptList.ItemsSource = null;
        PassphraseHost.ItemsSource = null;
        HostManagementNotice.Text = "";
        ManagementStatus.Text = "尚未连接本地 daemon";
        UpdateManagementActions();
    }

    private async Task LoadManagement(DaemonClient source, bool directoryOnly = false)
    {
        if (review is not { } connection || connection.Client != source || closed) return;
        int request = ++managementRead;
        var page = ManagementTabs.SelectedItem as PivotItem;
        var ct = connection.Token;
        if (!directoryOnly) ManagementStatus.Text = "正在读取…";
        try
        {
            await source.Verify(ct);
            if (source.Supports("hosts.write") || source.Supports("host-groups.write"))
            {
                var groups = await source.Groups(ct);
                if (!IsCurrentReview(connection) || request != managementRead) return;
                hostGroups = groups;
                SetItems(GroupList, groups.OrderBy(group => group.SortOrder).ThenBy(group => group.Name).ToArray(),
                    (GroupList.SelectedItem as HostGroup)?.Id, item => item.Id);
                RebuildList();
            }
            if (directoryOnly) return;
            await LoadManagementTab(connection, request, page, ct);
            if (IsCurrentReview(connection) && request == managementRead)
                ManagementStatus.Text = $"daemon {source.Pid}";
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception ex)
        {
            if (IsCurrentReview(connection) && request == managementRead)
                ManagementStatus.Text = $"读取失败 · {ex.Message}";
        }
        finally
        {
            if (IsCurrentReview(connection) && request == managementRead) UpdateManagementActions();
        }
    }

    private async Task LoadManagementTab(ReviewConnection connection, int request, PivotItem? page, CancellationToken ct)
    {
        var source = connection.Client;
        if (ReferenceEquals(page, CredentialsPane) && source.Supports("secrets.unlock"))
        {
            var status = await source.Credentials(ct);
            if (!IsCurrentReview(connection) || request != managementRead) return;
            credentials = status;
            await ReadPrompts(connection);
        }
        else if (ReferenceEquals(page, KeysPane) && source.Supports("keys.manage"))
        {
            var keys = await source.Keys(ct);
            if (!IsCurrentReview(connection) || request != managementRead) return;
            SetItems(KeyList, keys, (KeyList.SelectedItem as ManagedKey)?.Name, item => item.Name);
        }
        else if (ReferenceEquals(page, ProxyPane) && source.Supports("proxies.write"))
        {
            var proxies = await source.Proxies(ct);
            if (!IsCurrentReview(connection) || request != managementRead) return;
            SetItems(ProxyList, proxies, (ProxyList.SelectedItem as HostProxy)?.Id, item => item.Id);
        }
        else if (ReferenceEquals(page, RecordingPane))
        {
            await LoadRecordings(source);
            if (!IsCurrentReview(connection) || request != managementRead) return;
            PaintRecordings();
        }
        else if (ReferenceEquals(page, DiagnosticsPane))
        {
            await LoadDiagnostics(source);
            if (!IsCurrentReview(connection) || request != managementRead) return;
            PaintDiagnostics();
        }
        else if (ReferenceEquals(page, AgentPane))
        {
            await LoadAgentIntegration(source);
            if (!IsCurrentReview(connection) || request != managementRead) return;
            PaintAgentIntegration();
        }
        else if (ReferenceEquals(page, HelpPane))
        {
            PaintHelp();
        }
        else if (ReferenceEquals(page, SnippetPane))
        {
            await LoadSnippets(source, ct);
            if (!IsCurrentReview(connection) || request != managementRead) return;
            PaintSnippets();
        }
    }

    private void SyncPassphraseHosts()
    {
        if (PassphraseHost == null) return;
        var selection = (PassphraseHost.SelectedItem as string) ?? (HostList.SelectedItem as Item)?.Host.Name;
        var aliases = inventory?.Hosts.Select(item => item.Name).ToArray() ?? [];
        if (PassphraseHost.ItemsSource is not string[] before || !before.SequenceEqual(aliases))
            PassphraseHost.ItemsSource = aliases;
        if (PassphraseHost.SelectedItem == null && (aliases.Contains(selection) || aliases.Length == 1))
            PassphraseHost.SelectedItem = aliases.Contains(selection) ? selection : aliases[0];
    }

    private static void SetItems<T>(ListView list, T[] items, string? selected, Func<T, string> id) where T : class
    {
        if (list.ItemsSource is T[] previous && previous.SequenceEqual(items)) return;
        list.ItemsSource = items;
        if (selected != null) list.SelectedItem = items.FirstOrDefault(item => id(item) == selected);
    }

    private void UpdateManagementActions()
    {
        if (ManagementTab == null || TrustForget == null) return;
        var item = HostList.SelectedItem as Item;
        var selected = item?.Host;
        bool ready = !managementBusy && client != null;
        bool canWrite = ready && Supports("hosts.write");
        HostCreate.IsEnabled = canWrite;
        HostEdit.IsEnabled = canWrite && selected != null;
        HostDelete.IsEnabled = canWrite && selected != null && selected.Name is not ("." or ".." or "import");
        HostImport.IsEnabled = ready && Supports("hosts.import_path");
        // PW05: the Netcatty entry exists only when the daemon declares the capability, so an
        // older daemon never shows an action that would answer 404.
        HostImportNetcatty.Visibility = ready && Supports("netcatty.import")
            ? Visibility.Visible : Visibility.Collapsed;
        HostImportNetcatty.IsEnabled = ready && Supports("netcatty.import");
        HostFingerprint.IsEnabled = ready && Supports("hosts.fingerprint") &&
            selected != null && selected.Name is not ("." or "..");
        bool retained = selected != null && IsRetained(selected.Name);
        HostRetain.Text = retained ? "解除保持" : "保持连接";
        HostRetain.IsEnabled = ready && selected != null && (retained || CanOpenNewTerminal());

        VaultStatus.Text = credentials?.Label ?? "凭据库状态未知";
        if (credentials?.MigrationWarning is { Length: > 0 } warning) VaultStatus.Text += $"\n{warning}";
        VaultUnlock.Content = credentials?.Initialized == false ? "设置主密码" : "解锁凭据库";
        VaultUnlock.Visibility = credentials is { Ready: false, KeyMissing: false } ? Visibility.Visible : Visibility.Collapsed;
        VaultRotate.Visibility = credentials is { Automatic: false, Unlocked: true } ? Visibility.Visible : Visibility.Collapsed;
        VaultUnlock.IsEnabled = ready && Supports("secrets.unlock") && credentials is { Ready: false, KeyMissing: false };
        VaultRotate.IsEnabled = ready && Supports("secrets.change-password") && credentials is { Automatic: false, Unlocked: true };
        PromptAnswer.IsEnabled = ready && PromptList.SelectedItem is AuthPrompt;
        PromptStatus.Text = promptNotice ?? (authPrompts.Length == 0 ? "暂无认证提示" : "请确认所选提示属于自己发起的认证");
        ManagementTab.Content = authPrompts.Length == 0 ? "管理" : $"管理 ({authPrompts.Length})";
        PassphraseRemember.IsEnabled = PassphraseForget.IsEnabled =
            ready && Supports("passphrase-cache.write") && PassphraseHost.SelectedItem is string and not ("." or "..");
        PassphraseClear.IsEnabled = ready && Supports("passphrase-cache.write");

        KeyGenerate.IsEnabled = KeyImport.IsEnabled = ready && Supports("keys.manage");
        var key = KeyList.SelectedItem as ManagedKey;
        KeyDelete.IsEnabled = ready && Supports("keys.delete") && key != null;
        KeyDetails.Text = key == null ? "" : $"{key.PrivatePath}\n{key.PublicKey}\n{References(HostsReferencingKey(key))}";
        GroupCreate.IsEnabled = ready && Supports("host-groups.write");
        GroupEdit.IsEnabled = GroupCreate.IsEnabled && GroupList.SelectedItem is HostGroup;
        GroupDelete.IsEnabled = GroupEdit.IsEnabled && (GroupList.SelectedItem as HostGroup)?.Id != "default";
        ProxyCreate.IsEnabled = ready && Supports("proxies.write");
        ProxyEdit.IsEnabled = ProxyDelete.IsEnabled = ProxyCreate.IsEnabled && ProxyList.SelectedItem is HostProxy;
        TrustImport.IsEnabled = ready && Supports("known-hosts.import");
        TrustForget.IsEnabled = ready && Supports("known-hosts.system-forget");
    }

    private bool IsRetained(string name) => inventory?.Connections.Any(item => item.Host == name && item.Connected) == true;

    private string[] HostsReferencingKey(ManagedKey key) =>
        inventory?.Hosts.Where(item => SameKeyPath(item.KeyPath, key.PrivatePath)).Select(item => item.Name).ToArray() ?? [];

    private static bool SameKeyPath(string? a, string b)
    {
        if (a == null) return false;
        try
        {
            if (a.StartsWith("~/", StringComparison.Ordinal) || a.StartsWith(@"~\", StringComparison.Ordinal))
                a = System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), a[2..]);
            return StringComparer.OrdinalIgnoreCase.Equals(System.IO.Path.GetFullPath(a), System.IO.Path.GetFullPath(b));
        }
        catch (ArgumentException) { return false; }
    }

    private static string References(string[] hosts) => hosts.Length == 0 ? "没有主机引用" : $"引用主机 · {string.Join("、", hosts)}";

    private void TickManagement(ReviewConnection connection)
    {
        if (Panes.Any(tab => tab.Session.State == PtyState.Connecting) ||
            ManagementPage.Visibility == Visibility.Visible || authPrompts.Length > 0)
            _ = ReadPrompts(connection);
    }

    private async Task ReadPrompts(ReviewConnection connection)
    {
        if (readingPrompts || !connection.Client.Supports("secrets.unlock") || !IsCurrentReview(connection)) return;
        readingPrompts = true;
        var ct = connection.Token;
        try
        {
            var result = await connection.Client.Prompts(ct);
            if (!IsCurrentReview(connection)) return;
            authPrompts = result.Pending;
            if (promptNotice?.StartsWith("无法读取认证提示", StringComparison.Ordinal) == true ||
                authPrompts.Length > 0) promptNotice = null;
            SetItems(PromptList, authPrompts, (PromptList.SelectedItem as AuthPrompt)?.Nonce, item => item.Nonce);
            UpdateManagementActions();
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception ex)
        {
            if (!IsCurrentReview(connection)) return;
            promptNotice = $"无法读取认证提示 · {ex.Message}";
            UpdateManagementActions();
        }
        finally
        {
            if (IsCurrentReview(connection)) readingPrompts = false;
        }
    }

    private async Task RunManagement(Func<DaemonClient, CancellationToken, Task> operation, bool refresh = true)
    {
        if (managementBusy || review is not { } connection || closed) return;
        managementBusy = true;
        var source = connection.Client;
        var ct = connection.Token;
        var notice = ManagementPage.Visibility == Visibility.Visible ? ManagementStatus : HostManagementNotice;
        notice.Text = "";
        UpdateManagementActions();
        try
        {
            await operation(source, ct);
            if (refresh && IsCurrentReview(connection))
            {
                string feedback = notice.Text;
                var snapshot = await source.Inventory(ct);
                if (!IsCurrentReview(connection)) return;
                inventory = snapshot;
                UpdateService();
                RebuildList();
                await LoadManagement(source, ManagementPage.Visibility != Visibility.Visible);
                if (feedback.Length > 0 && IsCurrentReview(connection)) notice.Text = feedback;
            }
        }
        catch (Exception) when (ct.IsCancellationRequested) { }
        catch (Exception ex) when (IdentityFailure(ex)) { RediscoverReview(connection); }
        catch (Exception ex)
        {
            if (IsCurrentReview(connection)) notice.Text = ex.Message;
        }
        finally
        {
            managementBusy = false;
            if (!closed) UpdateManagementActions();
        }
    }

    private async Task<bool> EditDialog(string title, string primary, FrameworkElement fields, Func<Task> apply,
        CancellationToken ct)
    {
        // Two ContentDialogs on one XamlRoot crash the window inside combase (E_UNEXPECTED), so a
        // second request is refused rather than allowed to race the first. The flag is released
        // only after ShowAsync has returned, which is when the dialog is really gone.
        if (editDialogOpen || closeDialog) return false;
        editDialogOpen = true;
        var message = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(message, "ManagementDialogMessage");
        // A TextBlock's text is not its automation Name; publishing it as help text makes the
        // dialog body readable to a screen reader and to the window tests.
        message.RegisterPropertyChangedCallback(TextBlock.TextProperty, (sender, _) =>
            AutomationProperties.SetHelpText((TextBlock)sender!, ((TextBlock)sender!).Text));
        var stack = new StackPanel { Spacing = 10 };
        stack.Children.Add(fields);
        stack.Children.Add(message);
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot, Title = title, PrimaryButtonText = primary, CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
            Content = new ScrollViewer { Content = stack, Padding = new Thickness(0, 0, 10, 0), MaxHeight = 430 }
        };
        bool submitting = false, needsRefresh = false;
        dialog.Closing += (_, args) => args.Cancel = submitting;
        dialog.PrimaryButtonClick += async (_, args) =>
        {
            var deferral = args.GetDeferral();
            args.Cancel = true;
            submitting = true;
            dialog.IsPrimaryButtonEnabled = false;
            fields.IsHitTestVisible = false;
            message.Text = "正在处理…";
            try
            {
                ct.ThrowIfCancellationRequested();
                await apply();
                args.Cancel = false;
            }
            catch (ManagementResultUnknownException ex)
            {
                needsRefresh = true;
                message.Text = ex.Message;
            }
            catch (HttpRequestException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
            {
                needsRefresh = true;
                message.Text = $"{ex.Message}\n请关闭窗口并刷新后再核对。";
            }
            catch (Exception ex)
            {
                message.Text = ct.IsCancellationRequested ? "服务已变更，请关闭后重新发现" : ex.Message;
            }
            finally
            {
                fields.IsHitTestVisible = true;
                dialog.IsPrimaryButtonEnabled = !needsRefresh && !ct.IsCancellationRequested;
                // The Closing handler vetoes while a submission is in flight. Clear that flag
                // before completing the deferral, or the dialog stays up after a successful
                // apply and every later read of the window fails.
                submitting = false;
                deferral.Complete();
            }
        };
        try { return await dialog.ShowAsync() == ContentDialogResult.Primary; }
        finally { editDialogOpen = false; }
    }

    private Task<bool> ConfirmManagement(string title, string primary, string text, Func<Task> apply, CancellationToken ct,
        FrameworkElement? content = null)
    {
        // The body goes in the dialog's own message block, which is what the error path writes
        // into and what carries the accessible text; `content` adds a table or form above it.
        var body = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(body, "ManagementDialogBody");
        AutomationProperties.SetHelpText(body, text);
        body.Text = text;
        var fields = content == null ? (FrameworkElement)body : Form(content, body);
        return EditDialog(title, primary, fields, apply, ct);
    }

    private static TextBox Field(string id, string header, string? text = null)
    {
        var field = new TextBox { Header = header, Text = text ?? "" };
        AutomationProperties.SetAutomationId(field, id);
        return field;
    }

    private static PasswordBox SecretField(string id, string header)
    {
        var field = new PasswordBox { Header = header };
        AutomationProperties.SetAutomationId(field, id);
        return field;
    }

    private (StackPanel Container, TextBox Input) PathField(string id, string header, string? value = null)
    {
        var field = Field(id, header, value);
        var browse = new Button { Content = "浏览…", VerticalAlignment = VerticalAlignment.Bottom };
        AutomationProperties.SetAutomationId(browse, id + "Browse");
        browse.Click += async (_, _) =>
        {
            try
            {
                var picker = new FileOpenPicker(AppWindow.Id);
                picker.FileTypeFilter.Add("*");
                if (await picker.PickSingleFileAsync() is { } result) field.Text = result.Path;
            }
            catch (Exception ex) { field.PlaceholderText = ex.Message; }
        };
        var container = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        field.MinWidth = 260;
        container.Children.Add(field);
        container.Children.Add(browse);
        return (container, field);
    }

    private static StackPanel Form(params UIElement[] children)
    {
        var form = new StackPanel { Spacing = 10 };
        foreach (var child in children) form.Children.Add(child);
        return form;
    }

    private static string? Optional(TextBox input) => string.IsNullOrWhiteSpace(input.Text) ? null : input.Text.Trim();
    private static string Required(TextBox input) => Optional(input) ?? throw new ArgumentException($"请输入{input.Header}");

    private static int Port(TextBox input)
    {
        if (!ushort.TryParse(input.Text.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out ushort port) || port == 0)
            throw new ArgumentException("端口须为 1 到 65535 的整数");
        return port;
    }
}
