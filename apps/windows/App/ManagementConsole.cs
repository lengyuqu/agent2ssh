using System;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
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
    private bool managementBusy, readingPrompts, editDialogOpen, managementDialogSubmitting;
    private Action? stopActiveManagementDialog;
    private Action? requestCloseHostDialog;
    private int managementRead;
    private string? promptNotice;

    private string GroupName(string id) => hostGroups.FirstOrDefault(item => item.Id == id)?.Name ??
        (id == "default" ? "默认分组" : id);
    private int GroupOrder(string id) => hostGroups.FirstOrDefault(item => item.Id == id)?.SortOrder ?? 0;
    private bool Supports(string feature) => client?.Supports(feature) == true;

    private void ShowManagement(object sender, RoutedEventArgs e)
    {
        Page(ManagementPage);
        SyncManagementSectionPicker();
        if (client is { } source) _ = LoadManagement(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    internal void RefreshManagement(object sender, RoutedEventArgs e)
    {
        if (client is { } source) _ = LoadManagement(source);
        else if (finding == null) _ = DiscoverHosts();
    }

    internal void ManagementTabChanged(object sender, SelectionChangedEventArgs e)
    {
        // The Pivot reports the changed item as the source, not the Pivot itself, so comparing
        // against ManagementTabs would drop every selection change and no page would load.
        if (sender is not Pivot) return;
        SyncManagementSectionPicker();
        if (ManagementPage.Visibility == Visibility.Visible) UpdateNavHighlight();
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

    internal void ManagementSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        UpdateManagementActions();
        ReferenceSelectionChanged(sender);
    }

    private bool syncingManagementPicker;

    /// <summary>Visible overflow/jump menu for the management sections: at narrow width or high
    /// DPI the Pivot header scrolls and can hide the first/last tabs. Selecting here changes the
    /// same Pivot selection, so page state, focus and every PivotItem AutomationId stay intact.</summary>
    internal void ManagementSectionPickerChanged(object sender, SelectionChangedEventArgs e)
    {
        if (syncingManagementPicker || ManagementTabs == null) return;
        int index = ManagementSectionPicker.SelectedIndex;
        if (index >= 0 && index < ManagementTabs.Items.Count && ManagementTabs.SelectedIndex != index)
            ManagementTabs.SelectedIndex = index;
    }

    private void SyncManagementSectionPicker()
    {
        if (ManagementSectionPicker == null || ManagementTabs == null) return;
        int index = ManagementTabs.SelectedIndex;
        if (index < 0 || ManagementSectionPicker.SelectedIndex == index) return;
        syncingManagementPicker = true;
        try { ManagementSectionPicker.SelectedIndex = index; }
        finally { syncingManagementPicker = false; }
    }

    private void ResetManagement()
    {
        hostGroups = [];
        authPrompts = [];
        credentials = null;
        readingPrompts = false;
        promptNotice = null;
        managementRead++;
        if (closed) return;
        BeginManagementReferences(ManagementTabs.SelectedItem as PivotItem);
        InvalidateManagementReferences("本地 daemon 已断开，请重新连接。");
        KeyList.ItemsSource = null;
        GroupList.ItemsSource = null;
        ProxyList.ItemsSource = null;
        PromptList.ItemsSource = null;
        PassphraseHost.ItemsSource = null;
        HostManagementNotice.Text = "";
        ManagementStatus.Text = "尚未连接本地 daemon";
        ResetSettings();
        ResetContainers();
        UpdateManagementActions();
    }

    private async Task LoadManagement(DaemonClient source, bool directoryOnly = false)
    {
        if (review is not { } connection || connection.Client != source || closed) return;
        int request = ++managementRead;
        var page = ManagementTabs.SelectedItem as PivotItem;
        var ct = connection.Token;
        BeginManagementReferences(directoryOnly ? null : page);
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
            {
                ManagementStatus.Text = $"读取失败 · {ex.Message}";
                InvalidateManagementReferences(ReferencesReadFailed);
            }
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
        else if (page != null && IsReferencePane(page))
        {
            if (source.Supports(page == KeysPane ? "keys.manage" : "proxies.write"))
                await LoadManagementReferences(connection, request, page, ct);
            else
                InvalidateManagementReferences("当前 daemon 未提供此资源目录。");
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

    private (DaemonClient Source, HostEntry Host)? hostMenuTarget;

    internal void HostActionsOpening(object sender, object e)
    {
        hostMenuTarget = !batchMode && !managementBusy && client is { } source &&
            HostList.SelectedItem is Item item ? (source, item.Host) : null;
        HostPingForSelection.IsEnabled = HostFilesForSelection.IsEnabled =
            HostTunnelsForSelection.IsEnabled = hostMenuTarget.HasValue;
    }

    internal void OpenSelectedHostView(object sender, RoutedEventArgs e)
    {
        if (closed || exiting || closeDialog) return;
        if (batchMode || managementBusy || hostMenuTarget is not { } target ||
            client != target.Source || HostList.SelectedItem is not Item item ||
            target.Host.ChangesConnection(item.Host) ||
            inventory?.Hosts.Any(row => !row.ChangesConnection(target.Host)) != true)
        {
            SetStatusMessage("主机、连接配置或服务已变化，请重新选择主机。");
            return;
        }
        if (ReferenceEquals(sender, HostPingForSelection)) ShowHostPing(target.Host);
        else if (ReferenceEquals(sender, HostFilesForSelection)) OpenFilesForHost(target.Host);
        else if (ReferenceEquals(sender, HostTunnelsForSelection)) OpenTunnelsForHost(target.Host);
    }

    private void UpdateManagementActions()
    {
        if (ManagementTab == null || TrustForget == null) return;
        var item = HostList.SelectedItem as Item;
        var selected = item?.Host;
        bool ready = !managementBusy && client != null;
        bool canWrite = ready && Supports("hosts.write");
        HostCreate.IsEnabled = canWrite;
        PaintWorkspaceOnboarding();
        HostEdit.IsEnabled = canWrite && selected != null;
        HostSidebarViewHost.HostEditSelected.IsEnabled = HostEdit.IsEnabled;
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
        string managementLabel = authPrompts.Length == 0 ? "管理" : $"管理 ({authPrompts.Length})";
        ManagementNavLabel.Text = authPrompts.Length == 0 ? "管理" : $"管理 {authPrompts.Length}";
        AutomationProperties.SetName(ManagementTab, managementLabel);
        ToolTipService.SetToolTip(ManagementTab, authPrompts.Length == 0 ? "管理" : $"管理 · {authPrompts.Length} 项待认证提示");
        PassphraseRemember.IsEnabled = PassphraseForget.IsEnabled =
            ready && Supports("passphrase-cache.write") && PassphraseHost.SelectedItem is string and not ("." or "..");
        PassphraseClear.IsEnabled = ready && Supports("passphrase-cache.write");

        KeyGenerate.IsEnabled = KeyImport.IsEnabled = ready && Supports("keys.manage");
        var key = KeyList.SelectedItem as ManagedKey;
        KeyDelete.IsEnabled = ready && Supports("keys.delete") && key != null;
        KeyDetails.Text = key == null ? "" : $"{key.PrivatePath}\n{key.PublicKey}";
        GroupCreate.IsEnabled = ready && Supports("host-groups.write");
        GroupEdit.IsEnabled = GroupCreate.IsEnabled && GroupList.SelectedItem is HostGroup;
        GroupDelete.IsEnabled = GroupEdit.IsEnabled && (GroupList.SelectedItem as HostGroup)?.Id != "default";
        ProxyCreate.IsEnabled = ready && Supports("proxies.write");
        ProxyEdit.IsEnabled = ProxyDelete.IsEnabled = ProxyCreate.IsEnabled && ProxyList.SelectedItem is HostProxy;
        TrustImport.IsEnabled = ready && Supports("known-hosts.import");
        TrustForget.IsEnabled = ready && Supports("known-hosts.system-forget");
    }

    private bool IsRetained(string name) => inventory?.Connections.Any(item => item.Host == name && item.Connected) == true;

    private string[] HostsReferencingKey(ManagedKey key) => key.HostReferences is { } reported
        ? reported.Where(reference => !string.IsNullOrWhiteSpace(reference?.Alias)).Select(reference => reference.Alias)
            .Distinct(StringComparer.Ordinal).ToArray()
        : inventory?.Hosts.Where(item => SameKeyPath(item.KeyPath, key.PrivatePath)).Select(item => item.Name).ToArray() ?? [];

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
        CancelManagementReferenceLocation();
        var source = connection.Client;
        var ct = connection.Token;
        var notice = ManagementPage.Visibility == Visibility.Visible ? ManagementStatus :
            !remotePage && !TerminalContentVisible ? WorkspaceHostNotice : HostManagementNotice;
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
        CancellationToken ct, string? target = null, Func<bool>? validate = null, Func<bool>? isDirty = null,
        Control? initialFocus = null)
    {
        // Two ContentDialogs on one XamlRoot crash the window inside combase (E_UNEXPECTED), so a
        // second request is refused rather than allowed to race the first. The flag is released
        // only after ShowAsync has returned, which is when the dialog is really gone.
        if (editDialogOpen || closeDialog || exiting || gateDialog != null) return false;
        editDialogOpen = true;
        string targetText = string.IsNullOrWhiteSpace(target) ? title : target!;
        var message = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(message, "ManagementDialogMessage");
        AutomationProperties.SetLiveSetting(message, AutomationLiveSetting.Polite);
        // A TextBlock's text is not its automation Name; publishing it as help text makes the
        // dialog body readable to a screen reader and to the window tests.
        message.RegisterPropertyChangedCallback(TextBlock.TextProperty, (sender, _) =>
            AutomationProperties.SetHelpText((TextBlock)sender!, ((TextBlock)sender!).Text));
        // In-content stop button: a footer SecondaryButton whose text changes after the dialog
        // is shown did not reliably deliver SecondaryButtonClick on WinUI 3, and this button
        // keeps a stable AutomationId while the dialog is open.
        var stopWait = new Button
        {
            Content = "停止等待", Visibility = Visibility.Collapsed, HorizontalAlignment = HorizontalAlignment.Left
        };
        AutomationProperties.SetAutomationId(stopWait, "ManagementDialogStopWait");
        AutomationProperties.SetName(stopWait, "停止等待");
        var scroller = new ScrollViewer { Content = fields, Padding = new Thickness(0, 0, 10, 0), MaxHeight = 430 };
        var feedback = new StackPanel { Spacing = 6 };
        feedback.Children.Add(message);
        feedback.Children.Add(stopWait);
        var content = new Grid { RowSpacing = 8 };
        content.RowDefinitions.Add(new RowDefinition());
        content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        content.Children.Add(scroller);
        Grid.SetRow(feedback, 1);
        content.Children.Add(feedback);
        var dialog = new ContentDialog
        {
            XamlRoot = Root.XamlRoot, Title = title, PrimaryButtonText = primary, CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
            Content = content
        };
        if (initialFocus != null)
            dialog.Opened += (_, _) => initialFocus.Focus(FocusState.Programmatic);
        // The confirmation window observes the current daemon connection even when a caller
        // passed CancellationToken.None: switching daemon/disconnecting cancels the attempt and
        // is reported differently from an operator choosing to stop waiting.
        CancellationToken lifecycle = ct.CanBeCanceled ? ct : (review?.Token ?? CancellationToken.None);
        bool submitting = false, needsRefresh = false, stopRequested = false, closeAfterStop = false, instanceLost = false;
        bool succeeded = false;
        CancellationTokenSource? attemptCts = null;
        int attemptSerial = 0;
        bool confirmingDiscard = false, discardConfirmed = false;
        Control? beforeDiscardFocus = null;
        var keepEditing = new Button { Content = "继续编辑" };
        var discardDraft = new Button { Content = "放弃更改" };
        var discardPrompt = new StackPanel { Visibility = Visibility.Collapsed, Spacing = 6 };
        if (isDirty != null)
        {
            var discardText = new TextBlock { Text = "主机资料有未保存的更改。", TextWrapping = TextWrapping.Wrap };
            AutomationProperties.SetAutomationId(discardText, "ManagementDialogDiscardPrompt");
            AutomationProperties.SetLiveSetting(discardText, AutomationLiveSetting.Polite);
            AutomationProperties.SetAutomationId(keepEditing, "ManagementDialogKeepEditing");
            AutomationProperties.SetAutomationId(discardDraft, "ManagementDialogDiscardDraft");
            var discardActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            discardActions.Children.Add(keepEditing);
            discardActions.Children.Add(discardDraft);
            discardPrompt.Children.Add(discardText);
            discardPrompt.Children.Add(discardActions);
            feedback.Children.Add(discardPrompt);
        }
        void ContinueEditing()
        {
            confirmingDiscard = false;
            discardPrompt.Visibility = Visibility.Collapsed;
            scroller.IsEnabled = true;
            dialog.DefaultButton = ContentDialogButton.Close;
            dialog.IsPrimaryButtonEnabled = !needsRefresh && !lifecycle.IsCancellationRequested;
            beforeDiscardFocus?.Focus(FocusState.Programmatic);
            beforeDiscardFocus = null;
        }
        void RequestStop(bool close)
        {
            if (!submitting || stopRequested) return;
            stopRequested = true;
            closeAfterStop |= close;
            message.Text = ManagementDialogModel.Stopping();
            try { attemptCts?.Cancel(); } catch (ObjectDisposedException) { }
            DispatcherQueue.TryEnqueue(() =>
            {
                if (!submitting) return;
                try
                {
                    stopWait.IsEnabled = false;
                    stopWait.Content = "正在停止…";
                }
                catch { }
            });
        }
        stopWait.Click += (_, _) => RequestStop(close: true);
        stopActiveManagementDialog = () => RequestStop(close: true);
        if (isDirty != null)
            requestCloseHostDialog = () => { if (CanDismiss()) dialog.Hide(); };
        keepEditing.Click += (_, _) => ContinueEditing();
        discardDraft.Click += (_, _) =>
        {
            discardConfirmed = true;
            dialog.Hide();
        };
        bool CanDismiss()
        {
            if (submitting)
            {
                RequestStop(close: true);
                return false;
            }
            if (succeeded || stopRequested || instanceLost || lifecycle.IsCancellationRequested || discardConfirmed ||
                isDirty?.Invoke() != true) return true;
            if (confirmingDiscard)
            {
                ContinueEditing();
                return false;
            }
            confirmingDiscard = true;
            beforeDiscardFocus = FocusManager.GetFocusedElement(Root.XamlRoot) as Control;
            scroller.IsEnabled = false;
            dialog.IsPrimaryButtonEnabled = false;
            dialog.DefaultButton = ContentDialogButton.None;
            discardPrompt.Visibility = Visibility.Visible;
            DispatcherQueue.TryEnqueue(() =>
            {
                if (confirmingDiscard) keepEditing.Focus(FocusState.Programmatic);
            });
            return false;
        }
        dialog.Closing += (_, args) => args.Cancel = !CanDismiss();
        dialog.PrimaryButtonClick += async (sender, args) =>
        {
            if (submitting || confirmingDiscard || needsRefresh || lifecycle.IsCancellationRequested)
            {
                args.Cancel = true;
                return;
            }
            if (validate != null)
            {
                message.Text = "";
                if (!validate())
                {
                    args.Cancel = true;
                    return;
                }
            }
            var deferral = args.GetDeferral();
            args.Cancel = true;
            succeeded = false;
            submitting = true;
            managementDialogSubmitting = true;
            needsRefresh = false;
            stopRequested = false;
            closeAfterStop = false;
            int serial = ++attemptSerial;
            attemptCts?.Dispose();
            var localCts = CancellationTokenSource.CreateLinkedTokenSource(lifecycle);
            attemptCts = localCts;
            var started = Environment.TickCount64;
            dialog.IsPrimaryButtonEnabled = false;
            stopWait.Content = "停止等待";
            stopWait.IsEnabled = true;
            stopWait.Visibility = Visibility.Visible;
            dialog.CloseButtonText = "关闭";
            fields.IsHitTestVisible = false;
            message.Text = ManagementDialogModel.Waiting(title, targetText);
            _ = PumpWait();
            async Task PumpWait()
            {
                try
                {
                    while (!localCts.IsCancellationRequested && !stopRequested)
                    {
                        await Task.Delay(500, localCts.Token);
                        if (!submitting || attemptSerial != serial || localCts.IsCancellationRequested || stopRequested) break;
                        long elapsed = (Environment.TickCount64 - started) / 1000;
                        if (elapsed < 1) continue;
                        string text = ManagementDialogModel.WaitingElapsed(title, targetText, elapsed);
                        DispatcherQueue.TryEnqueue(() =>
                        {
                            if (submitting && attemptSerial == serial && !localCts.IsCancellationRequested && !stopRequested)
                                message.Text = text;
                        });
                    }
                }
                catch (OperationCanceledException) { }
                catch (ObjectDisposedException) { }
            }
            bool closeAfter = false;
            try
            {
                lifecycle.ThrowIfCancellationRequested();
                localCts.Token.ThrowIfCancellationRequested();
                var previousAmbient = DaemonClient.DialogCancellation.Value;
                try
                {
                    // Calls made by the apply closure with CancellationToken.None pick this up in
                    // DaemonClient.Manage, so stopping the wait aborts the HTTP request itself.
                    DaemonClient.DialogCancellation.Value = localCts.Token;
                    await apply().WaitAsync(localCts.Token);
                }
                finally
                {
                    DaemonClient.DialogCancellation.Value = previousAmbient;
                }
                if (lifecycle.IsCancellationRequested)
                {
                    needsRefresh = true;
                    closeAfter = true;
                    args.Cancel = false;
                    message.Text = ManagementDialogModel.InstanceChanged(title, targetText);
                }
                else if (stopRequested || localCts.IsCancellationRequested)
                {
                    needsRefresh = true;
                    args.Cancel = false;
                    message.Text = ManagementDialogModel.StoppedWaiting(title, targetText);
                }
                else
                {
                    args.Cancel = false;
                    succeeded = true;
                }
            }
            catch (ManagementResultUnknownException ex)
            {
                needsRefresh = true;
                message.Text = ManagementDialogModel.UnknownResult(ex.Message, title, targetText);
            }
            catch (HttpRequestException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
            {
                needsRefresh = true;
                message.Text = $"{ex.Message}\n请关闭窗口并刷新后再核对。";
            }
            catch (OperationCanceledException) when (localCts.IsCancellationRequested)
            {
                needsRefresh = true;
                closeAfter = closeAfterStop || stopRequested || lifecycle.IsCancellationRequested;
                args.Cancel = false;
                message.Text = lifecycle.IsCancellationRequested
                    ? ManagementDialogModel.InstanceChanged(title, targetText)
                    : ManagementDialogModel.StoppedWaiting(title, targetText);
            }
            catch (DaemonInstanceChangedException)
            {
                needsRefresh = true;
                instanceLost = true;
                closeAfter = true;
                args.Cancel = false;
                message.Text = ManagementDialogModel.InstanceChanged(title, targetText);
            }
            catch (Exception ex)
            {
                needsRefresh = lifecycle.IsCancellationRequested || closeAfterStop;
                message.Text = lifecycle.IsCancellationRequested ? "服务已变更，请关闭后重新发现" : ex.Message;
                if (needsRefresh) { closeAfter = lifecycle.IsCancellationRequested || closeAfterStop; args.Cancel = false; }
            }
            finally
            {
                submitting = false;
                managementDialogSubmitting = false;
                fields.IsHitTestVisible = true;
                stopWait.Visibility = Visibility.Collapsed;
                stopWait.IsEnabled = false;
                dialog.IsPrimaryButtonEnabled = !needsRefresh && !lifecycle.IsCancellationRequested;
                dialog.CloseButtonText = needsRefresh || lifecycle.IsCancellationRequested ? "关闭" : "取消";
                // The Closing handler vetoes while a submission is in flight. Clear that flag
                // before completing the deferral, or the dialog stays up after a successful
                // apply and every later read of the window fails.
                if (attemptCts == localCts)
                {
                    attemptCts = null;
                    localCts.Dispose();
                }
                deferral.Complete();
                if (instanceLost && !closed)
                {
                    // Rediscover after the dialog callback has released; StopReview cancels the
                    // connection token and clears every per-instance state.
                    DispatcherQueue.TryEnqueue(() =>
                    {
                        if (review is { } connection && IsCurrentReview(connection)) RediscoverReview(connection);
                    });
                }
            }
        };
        try
        {
            bool accepted = await dialog.ShowAsync() == ContentDialogResult.Primary;
            return succeeded && accepted;
        }
        finally
        {
            managementDialogSubmitting = false;
            stopActiveManagementDialog = null;
            requestCloseHostDialog = null;
            editDialogOpen = false;
        }
    }

    private Task<bool> ConfirmManagement(string title, string primary, string text, Func<Task> apply, CancellationToken ct,
        FrameworkElement? content = null, string? target = null)
    {
        // The body goes in the dialog's own message block, which is what the error path writes
        // into and what carries the accessible text; `content` adds a table or form above it.
        var body = new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        AutomationProperties.SetAutomationId(body, "ManagementDialogBody");
        AutomationProperties.SetHelpText(body, text);
        body.Text = text;
        var fields = content == null ? (FrameworkElement)body : Form(content, body);
        return EditDialog(title, primary, fields, apply, ct, target);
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

    private (Grid Container, TextBox Input) PathField(string id, string header, string? value = null)
    {
        var field = Field(id, header, value);
        field.TextWrapping = TextWrapping.NoWrap;
        ScrollViewer.SetHorizontalScrollMode(field, ScrollMode.Enabled);
        ScrollViewer.SetHorizontalScrollBarVisibility(field, ScrollBarVisibility.Hidden);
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
        var container = new Grid { ColumnSpacing = 8 };
        container.ColumnDefinitions.Add(new ColumnDefinition());
        container.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        container.Children.Add(field);
        Grid.SetColumn(browse, 1);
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
        if (!TryPort(input, out ushort port)) throw new ArgumentException(InvalidPortMessage);
        return port;
    }

    private const string InvalidPortMessage = "端口须为 1 到 65535 的整数";

    private static bool TryPort(TextBox input, out ushort port) =>
        ushort.TryParse(input.Text.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out port) && port > 0;
}
