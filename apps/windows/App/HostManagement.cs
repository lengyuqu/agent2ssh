using System;
using System.Linq;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private sealed record Choice(string? Value, string Label)
    {
        public override string ToString() => Label;
    }

    private static ComboBox SelectField(string id, string title, Choice[] choices, string? value)
    {
        var field = new ComboBox { Header = title, ItemsSource = choices, MinWidth = 250 };
        field.SelectedItem = choices.FirstOrDefault(item => item.Value == value);
        AutomationProperties.SetAutomationId(field, id);
        return field;
    }

    private static string? Selected(ComboBox box) => (box.SelectedItem as Choice)?.Value;

    private static Choice[] IncludeExisting(Choice[] choices, string? value) => value != null &&
        !choices.Any(item => item.Value == value) ? [.. choices, new(value, value)] : choices;

    private sealed class SecretChange
    {
        private readonly ComboBox mode;
        private readonly PasswordBox input;
        private readonly bool optionalNewValue;
        internal SuPasswordActionV1 Action => optionalNewValue
            ? (input.Password.Length > 0 ? SuPasswordActionV1.Replace : SuPasswordActionV1.Keep)
            : Selected(mode) switch
        {
            "replace" => SuPasswordActionV1.Replace,
            "clear" => SuPasswordActionV1.Clear,
            _ => SuPasswordActionV1.Keep
        };
        internal StackPanel View { get; }
        internal bool Changed => optionalNewValue ? input.Password.Length > 0 : Action != SuPasswordActionV1.Keep;
        internal PasswordBox Input => input;
        internal string? MissingReplacement => Action == SuPasswordActionV1.Replace && input.Password.Length == 0
            ? $"请输入{input.Header}" : null;

        internal SecretChange(string id, string heading, bool optionalNewValue = false, bool canClear = true)
        {
            this.optionalNewValue = optionalNewValue;
            Choice[] choices = [new("keep", "保留"), new("replace", "替换")];
            if (canClear) choices = [.. choices, new("clear", "清除")];
            mode = SelectField(id + "Action", heading, choices, "keep");
            mode.MinWidth = 0;
            input = SecretField(id, heading);
            input.PasswordRevealMode = PasswordRevealMode.Hidden;
            input.Visibility = optionalNewValue ? Visibility.Visible : Visibility.Collapsed;
            mode.SelectionChanged += (_, _) => input.Visibility = Action == SuPasswordActionV1.Replace
                ? Visibility.Visible : Visibility.Collapsed;
            View = optionalNewValue ? Form(input) : Form(mode, input);
        }

        internal void Clear() => input.Password = "";

        internal string? Read() => Action switch
        {
            SuPasswordActionV1.Clear => "",
            SuPasswordActionV1.Replace when input.Password.Length == 0 => throw new ArgumentException($"请输入{input.Header}"),
            SuPasswordActionV1.Replace => input.Password,
            _ => null
        };
    }

    private sealed class HostFormField
    {
        private readonly Func<string?> validate;
        private readonly TextBlock error = new()
        {
            TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed,
            Foreground = (Brush)Application.Current.Resources["RiskHighBrush"]
        };
        internal Control Input { get; }
        internal StackPanel View { get; }

        internal HostFormField(FrameworkElement view, Control input, Func<string?> validate)
        {
            this.validate = validate;
            Input = input;
            AutomationProperties.SetAutomationId(error, AutomationProperties.GetAutomationId(input) + "Error");
            AutomationProperties.SetLiveSetting(error, AutomationLiveSetting.Polite);
            View = Form(view, error);
            View.Spacing = 4;
            if (input is TextBox text) text.TextChanged += (_, _) => RefreshError();
            if (input is PasswordBox password) password.PasswordChanged += (_, _) => RefreshError();
            input.RegisterPropertyChangedCallback(UIElement.VisibilityProperty, (_, _) => RefreshError());
        }

        private void RefreshError()
        {
            if (error.Visibility == Visibility.Visible) Validate();
        }

        internal bool Validate()
        {
            string? reason = validate();
            error.Text = reason ?? "";
            error.Visibility = reason == null ? Visibility.Collapsed : Visibility.Visible;
            AutomationProperties.SetHelpText(Input, error.Text);
            return reason == null;
        }
    }

    internal async void CreateHost(object sender, RoutedEventArgs e) =>
        await RunManagement((source, ct) => HostForm(source, null, ct));

    internal async void EditHost(object sender, RoutedEventArgs e)
    {
        if (HostList.SelectedItem is Item item)
            await EditHostEntry(item.Host);
    }

    private Task EditHostEntry(HostEntry host) =>
        RunManagement((source, ct) => HostForm(source, host, ct));

    private async Task HostForm(DaemonClient source, HostEntry? original, CancellationToken ct)
    {
        var groupsTask = source.Groups(ct);
        var proxiesTask = source.Proxies(ct);
        var keysTask = source.Supports("keys.manage") ? source.Keys(ct) : Task.FromResult(Array.Empty<ManagedKey>());
        var vaultTask = OpenVaultStatus(source, ct);
        var adapter = review is { } connection && connection.Client == source ? connection.HostPrivilegeAdapter : null;
        var privilegeTask = source.ReadHostPrivilege(adapter, original?.Name, ct);
        await Task.WhenAll(groupsTask, proxiesTask, keysTask, vaultTask, privilegeTask);
        var managedCredentials = await privilegeTask;
        var privilege = managedCredentials?.Privilege;
        var initial = original ?? new HostEntry("", "");
        var alias = Field("HostAliasInput", "别名", initial.Name);
        var address = Field("HostAddressInput", "主机地址", initial.Host);
        var user = Field("HostUserInput", "SSH 用户名", initial.User);
        var port = Field("HostPortInput", "端口", initial.Port?.ToString());
        port.InputScope = new Microsoft.UI.Xaml.Input.InputScope
        {
            Names = { new Microsoft.UI.Xaml.Input.InputScopeName { NameValue = Microsoft.UI.Xaml.Input.InputScopeNameValue.Number } }
        };
        port.PlaceholderText = "22";
        var (keyField, keyPath) = PathField("HostKeyPathInput", "私钥文件", initial.KeyPath);
        var managed = SelectField("HostManagedKey", "受管密钥",
            [new(null, "选择密钥…"), .. keysTask.Result.Select(item => new Choice(item.PrivatePath, item.ToString()))],
            null);
        managed.SelectionChanged += (_, _) =>
        {
            if (Selected(managed) is { } path) keyPath.Text = path;
        };
        keyPath.TextChanged += (_, _) =>
        {
            if (Selected(managed) is { } path && path != keyPath.Text) managed.SelectedIndex = 0;
        };
        var group = SelectField("HostGroupInput", "分组", IncludeExisting(
            groupsTask.Result.Select(value => new Choice(value.Id, value.Name)).ToArray(), initial.Group), initial.Group);
        var proxy = SelectField("HostProxyInput", "代理", IncludeExisting(
            [new(null, "直接连接"), .. proxiesTask.Result.Select(value => new Choice(value.Id, value.ToString()))],
            initial.ProxyId), initial.ProxyId);
        var jump = SelectField("HostJumpInput", "跳板主机", IncludeExisting(
            [new(null, "无"), .. (inventory?.Hosts ?? []).Where(item => item.Name != original?.Name)
                .Select(item => new Choice(item.Name, item.Name))], initial.JumpHost), initial.JumpHost);
        var tags = Field("HostTagsInput", "标签（逗号分隔）", string.Join(", ", initial.Tags ?? []));
        var env = Field("HostEnvironmentInput", "环境", initial.Env);
        var role = Field("HostRoleInput", "角色", initial.Role);
        var owner = Field("HostOwnerInput", "负责人", initial.Owner);
        var init = Field("HostInitInput", "连接后执行", initial.InitCommand);
        var risk = SelectField("HostRiskInput", "风险覆盖", IncludeExisting(
            [new(null, "跟随规则"), new("low", "低"), new("medium", "中"), new("high", "高"), new("blocked", "禁止")],
            initial.RiskOverride), initial.RiskOverride);
        var ai = new CheckBox { Content = "允许 Agent 执行", IsChecked = initial.AiAllowed };
        AutomationProperties.SetAutomationId(ai, "HostAiAllowed");
        var password = new SecretChange("HostPassword", "登录账户密码", optionalNewValue: original == null);
        var passphrase = new SecretChange("HostPassphrase", "私钥口令", optionalNewValue: original == null);
        var su = privilege != null
            ? new SecretChange("HostSuPassword", "su 密码", optionalNewValue: original == null,
                canClear: privilege.SuPassword != CredentialStateV1.NotConfigured)
            : null;
        var (vault, clearUnlock) = InlineVault(source, vaultTask.Result, ct);
        void ClearDraftSecrets()
        {
            password.Clear();
            passphrase.Clear();
            su?.Clear();
            clearUnlock();
        }
        var aliasField = new HostFormField(alias, alias, () => Optional(alias) == null ? "请输入别名" : null);
        var addressField = new HostFormField(address, address, () => Optional(address) == null ? "请输入主机地址" : null);
        var portField = new HostFormField(port, port, () => Optional(port) == null || TryPort(port, out _) ? null : InvalidPortMessage);
        var passwordField = new HostFormField(password.View, password.Input, () => password.MissingReplacement);
        var passphraseField = new HostFormField(passphrase.View, passphrase.Input, () => passphrase.MissingReplacement);
        var suField = su == null ? null : new HostFormField(su.View, su.Input, () => su.MissingReplacement);
        var keyOptions = new Expander
        {
            Header = "私钥口令", Content = Form(passphraseField.View, HostCredentialHint("用于解锁私钥。", managedCredentials?.Passphrase)),
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        AutomationProperties.SetAutomationId(keyOptions, "HostKeyOptions");
        var keyControls = Form(keyField, AuthenticationHint("优先尝试此密钥，其次尝试 SSH Agent 和默认密钥。"), managed, keyOptions);
        var loginHint = HostCredentialHint(source.SupportsManagedMethod("sudo")
            ? "密钥登录失败时用于 SSH 登录。托管 sudo 需要验证时会自动使用此密码。"
            : "密钥未能登录时用于 SSH 登录。", managedCredentials?.LoginPassword);
        AutomationProperties.SetAutomationId(loginHint, "HostLoginPasswordHint");
        var passwordControls = Form(passwordField.View, loginHint);
        var bindingHint = AuthenticationHint("保留会沿用旧目标的绑定，原 su 密码在新目标不可用。可替换为新目标的密码或清除原值。");
        bindingHint.Visibility = Visibility.Collapsed;
        AutomationProperties.SetAutomationId(bindingHint, "HostSuBindingHint");
        var suControls = new StackPanel { Spacing = 6, Visibility = privilege == null ? Visibility.Collapsed : Visibility.Visible };
        if (privilege is { } state)
        {
            var label = AuthenticationHint(state.SuPassword switch
            {
                CredentialStateV1.Configured => "su 密码已配置",
                CredentialStateV1.NotConfigured => "su 密码未配置",
                _ => "su 密码不可用"
            });
            AutomationProperties.SetAutomationId(label, "HostSuPasswordState");
            suControls.Children.Add(label);
            if (suField != null) suControls.Children.Add(suField.View);
            var suHint = AuthenticationHint(source.SupportsManagedMethod("su")
                ? "托管 su 切换到 root 时会自动使用此密码。它与登录密码分开保存，普通终端不会自动填写。"
                : "仅保存此主机的 su 密码。当前服务不支持自动验证。");
            AutomationProperties.SetAutomationId(suHint, "HostSuPasswordHint");
            suControls.Children.Add(suHint);
            suControls.Children.Add(bindingHint);
        }
        bool ConnectionTargetChanged() => original != null &&
            (Optional(address) != initial.Host || Optional(user) != initial.User ||
             (TryPort(port, out ushort newPort) ? newPort : 22) != (initial.Port ?? 22));
        void UpdateSuBinding()
        {
            bindingHint.Visibility = privilege is { SuPassword: not CredentialStateV1.NotConfigured } && ConnectionTargetChanged()
                ? Visibility.Visible : Visibility.Collapsed;
        }
        address.TextChanged += (_, _) => UpdateSuBinding();
        user.TextChanged += (_, _) => UpdateSuBinding();
        port.TextChanged += (_, _) => UpdateSuBinding();
        var routeOptions = new Expander
        {
            Header = "代理、跳板与其他选项",
            Content = Form(group, proxy, jump, tags, env, role, owner, init, risk, ai),
            HorizontalAlignment = HorizontalAlignment.Stretch
        };
        AutomationProperties.SetAutomationId(routeOptions, "HostAdvancedOptions");
        var userAndPort = new Grid { ColumnSpacing = 8 };
        userAndPort.ColumnDefinitions.Add(new ColumnDefinition());
        userAndPort.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(88) });
        userAndPort.Children.Add(user);
        Grid.SetColumn(portField.View, 1);
        userAndPort.Children.Add(portField.View);
        var fields = Form(addressField.View, userAndPort, aliasField.View, keyControls,
            passwordControls, suControls, vault, routeOptions);
        var related = new System.Collections.Generic.List<(Button, Func<Task>)>();
        if (original != null && source.HasHostContext())
        {
            var links = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            void AddContext(string label, string capability, HostContextTab tab)
            {
                if (!source.HasHostContext(capability)) return;
                var button = new Button { Content = label };
                AutomationProperties.SetAutomationId(button, $"HostEditor{tab}");
                ToolTipService.SetToolTip(button, HostContextCopy.L($"查看已保存连接 {original.Name} 的资料，保留当前编辑。",
                    $"View the saved connection {original.Name} without losing edits."));
                links.Children.Add(button);
                related.Add((button, () => HostContextDialog(source, original, ct, tab)));
            }
            AddContext(HostContextCopy.ProfileLabel, DaemonClient.HostContextCapability, HostContextTab.Profile);
            AddContext(HostContextCopy.MemoryLabel(), DaemonClient.HostMemoryCapability, HostContextTab.Memory);
            fields.Children.Insert(0, links);
        }
        fields.Spacing = 8;
        // Size from the available workspace, not the current field text. Long
        // paths scroll in the editor without moving the dialog or Browse column.
        void SizeHostForm(object? sender, SizeChangedEventArgs? args) =>
            fields.Width = Math.Clamp(Root.ActualWidth - 112, 250, 440);
        SizeHostForm(null, null);

        vault.Visibility = vaultTask.Result?.Ready == true ? Visibility.Collapsed : Visibility.Visible;

        HostFormField[] validated = [addressField, portField, aliasField, passwordField, passphraseField];
        if (suField != null) validated = [.. validated, suField];
        bool Validate()
        {
            HostFormField? first = null;
            foreach (var field in validated)
                if (!field.Validate()) first ??= field;
            if (first == null) return true;
            if (first == passphraseField) keyOptions.IsExpanded = true;
            DispatcherQueue.TryEnqueue(() =>
            {
                first.Input.Focus(FocusState.Programmatic);
                first.View.StartBringIntoView();
            });
            return false;
        }

        TextBox[] textFields = [alias, address, user, port, keyPath, tags, env, role, owner, init];
        ComboBox[] choiceFields = [group, proxy, jump, risk];
        var initialText = textFields.Select(field => field.Text).ToArray();
        var initialChoices = choiceFields.Select(Selected).ToArray();
        bool? initialAi = ai.IsChecked;
        bool IsDirty() => !textFields.Select(field => field.Text).SequenceEqual(initialText, StringComparer.Ordinal) ||
            !choiceFields.Select(Selected).SequenceEqual(initialChoices, StringComparer.Ordinal) ||
            ai.IsChecked != initialAi || password.Changed || passphrase.Changed || su?.Changed == true;
        // A conflict is detected inside the dialog (the daemon answers 409) but explained after it
        // closes: a second ContentDialog cannot open while the first is still up.
        HostEntry? conflicted = null;
        HostEntry? savedHost = null;
        Root.SizeChanged += SizeHostForm;
        try
        {
            await EditDialog(original == null ? "新增 SSH 主机" : $"编辑 {original.Name}", "保存", fields, async () =>
            {
                var profile = initial with
                {
                    Name = Required(alias), Host = Required(address), User = Optional(user),
                    Port = Optional(port) == null ? null : Port(port),
                    KeyPath = Optional(keyPath), Group = Selected(group) ?? "default",
                    JumpHost = Selected(jump), ProxyId = Selected(proxy), RiskOverride = Selected(risk),
                    Tags = tags.Text.Split(new[] { ',', '，' }, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)
                        .Distinct(StringComparer.Ordinal).ToArray(),
                    Env = Optional(env), Role = Optional(role), Owner = Optional(owner), InitCommand = Optional(init),
                    AiAllowed = ai.IsChecked == true
                };
                string? newPassword = password.Read();
                string? newPassphrase = passphrase.Read();
                var suAction = su?.Action ?? SuPasswordActionV1.Keep;
                string? replacementSu = suAction == SuPasswordActionV1.Replace ? su!.Read() : null;
                if (original != null && IsRetained(original.Name) &&
                    (profile.ChangesConnection(original) || newPassword != null || newPassphrase != null))
                    throw new InvalidOperationException("请先解除这台主机的保持连接");
                var saving = DaemonClient.DialogCancellation.Value;
                if (newPassword != null || newPassphrase != null || suAction != SuPasswordActionV1.Keep)
                    await RequireUnlocked(source, saving);
                HostEntry saved;
                try
                {
                    saved = privilege == null
                        ? await source.SaveHost(original, profile, newPassword, newPassphrase, saving)
                        : await source.SaveHostPrivilege(adapter, privilege!, original, profile, newPassword, newPassphrase,
                            suAction, replacementSu, saving);
                }
                catch (HttpRequestException error) when (error.StatusCode == System.Net.HttpStatusCode.Conflict)
                {
                    // Keep the draft: the comparison needs it, and the user may still want it.
                    conflicted = profile;
                    throw;
                }
                catch (ManagementResultUnknownException)
                {
                    ClearDraftSecrets();
                    throw;
                }
                saving.ThrowIfCancellationRequested();
                if (closed || review?.Client != source) throw new DaemonInstanceChangedException();
                savedHost = saved;
                ClearDraftSecrets();
                HostManagementNotice.Text = $"已保存 {saved.Name}";
                if (!remotePage && !TerminalContentVisible) WorkspaceHostNotice.Text = HostManagementNotice.Text;
                if (inventory != null)
                {
                    inventory = inventory with
                    {
                        Hosts = inventory.Hosts.Where(item => item.Name != original?.Name && item.Name != saved.Name)
                            .Append(saved).ToArray()
                    };
                    browsedHost = locatedHost = saved.Name;
                    RebuildList();
                }
            }, ct, validate: Validate, isDirty: IsDirty, initialFocus: address, onInvalidated: ClearDraftSecrets,
                relatedPages: related.ToArray());
        }
        finally
        {
            Root.SizeChanged -= SizeHostForm;
            ClearDraftSecrets();
        }
        if (savedHost is { } savedProfile && !closed && !ct.IsCancellationRequested && client == source)
        {
            if (!remotePage && !TerminalContentVisible) FocusWorkspaceAction();
            else if (original == null) LocatePaletteHost(savedProfile, transient: true);
            else if (HostSidebar.Visibility == Visibility.Visible && HostList.SelectedItem is Item selected)
                HostList.ScrollIntoView(selected);
        }
        // PW27: the daemon refused because the profile moved underneath the editor, so show the
        // three columns instead of leaving the user with a one-line rejection.
        if (conflicted is { } draft && original is { } before && !closed && client == source)
        {
            HostEntry? current = null;
            try { current = (await source.Hosts(ct)).FirstOrDefault(item => item.Name == before.Name); }
            catch (Exception) { }
            if (current != null) await ShowHostConflict(source, before, current, draft, ct);
        }
    }

    private static TextBlock HostCredentialHint(string description, CredentialStateV1? state) =>
        AuthenticationHint(state switch
        {
            CredentialStateV1.Configured => "已配置。 " + description,
            CredentialStateV1.NotConfigured => "未配置。 " + description,
            CredentialStateV1.Unavailable => "当前凭据不可用。 " + description,
            _ => description
        });

    private static TextBlock AuthenticationHint(string text) => new()
    {
        Text = text, TextWrapping = TextWrapping.Wrap,
        Foreground = (Brush)Application.Current.Resources["Text2Brush"]
    };

    private Task DeleteHostEntry(HostEntry host) =>
        RunManagement(async (source, ct) =>
        {
            if (IsRetained(host.Name)) throw new InvalidOperationException("请先解除这台主机的保持连接");
            var dependents = inventory?.Hosts.Where(other => other.JumpHost == host.Name).Select(other => other.Name).ToArray() ?? [];
            if (dependents.Length > 0) throw new InvalidOperationException($"请先解除跳板引用 · {string.Join("、", dependents)}");
            await ConfirmManagement($"删除 {host.Name}？", "删除",
                $"删除 {host.Address} 的主机配置。已打开的 SSH 终端可继续使用。",
                async () =>
                {
                    await source.DeleteHost(host.Name, ct);
                    HostManagementNotice.Text = $"已删除 {host.Name}";
                }, ct);
        });

    internal async Task ShowFingerprintForHost(HostEntry host)
    {
        if (host.Name is "." or "..") return;
        await RunManagement(async (source, ct) =>
        {
            var shown = await source.Fingerprint(host.Name, ct);
            if (string.IsNullOrEmpty(shown.HostKeyAlgorithm) || string.IsNullOrEmpty(shown.FingerprintSha256))
                throw new InvalidOperationException("daemon 未返回可核对的 SSH 指纹");
            var summary = $"目标 · {shown.Address}\n当前 · {shown.HostKeyAlgorithm} {shown.FingerprintSha256}\n" +
                $"已保存 · {shown.ExpectedHostKeyAlgorithm} {shown.ExpectedFingerprintSha256 ?? "暂无"}";
            if (shown.Trusted)
            {
                await ConfirmManagement("SSH 指纹已匹配", "完成", summary, () => Task.CompletedTask, ct);
                return;
            }
            await ConfirmManagement("确认 SSH 指纹", "信任此指纹",
                summary + "\n请先通过可信渠道核对当前指纹。",
                async () =>
                {
                    await source.TrustFingerprint(shown, ct);
                    HostManagementNotice.Text = $"已确认 {shown.Host} 的 SSH 指纹";
                }, ct);
        }, refresh: false);
    }

    internal async Task ToggleRetainedForHost(HostEntry host)
    {
        await RunManagement(async (source, ct) =>
        {
            bool retain = !IsRetained(host.Name);
            await source.Retain(host.Name, retain, ct);
            HostManagementNotice.Text = retain ? $"已保持 {host.Name} 的连接" : $"已解除 {host.Name} 的保持连接";
        });
    }

    private static async Task RequireUnlocked(DaemonClient source, CancellationToken ct)
    {
        if (!source.Supports("secrets.unlock") || !(await source.Credentials(ct)).Ready)
            throw new InvalidOperationException("请在「凭据」检查凭据库状态");
    }

    private static async Task<CredentialStatus?> OpenVaultStatus(DaemonClient source, CancellationToken ct)
    {
        if (!source.Supports("secrets.unlock")) return null;
        try { return await source.Credentials(ct); }
        catch (HttpRequestException ex) when (!IdentityFailure(ex)) { return null; }
    }

    private (FrameworkElement View, Action Clear) InlineVault(DaemonClient source, CredentialStatus? status, CancellationToken ct)
    {
        var label = new TextBlock
        {
            Text = status?.Label ?? "凭据库状态不可用，请先在「凭据」中检查凭据库状态。",
            TextWrapping = TextWrapping.Wrap
        };
        if (status == null || status.Ready || status.KeyMissing) return (label, () => { });
        bool initialize = !status.Initialized;
        var unlock = new Button { Content = initialize ? "设置主密码" : "解锁", HorizontalAlignment = HorizontalAlignment.Left };
        var password = SecretField("HostVaultPassword", "主密码");
        var confirm = SecretField("HostVaultConfirm", "再次输入主密码");
        var form = initialize ? Form(password, confirm, unlock) : Form(password, unlock);
        var expander = new Expander { Header = initialize ? "设置凭据库" : "解锁凭据库", Content = form };
        void Clear() => password.Password = confirm.Password = "";
        unlock.Click += async (_, _) =>
        {
            unlock.IsEnabled = false;
            try
            {
                var result = await source.Unlock(initialize, ReadPassword(password, initialize ? confirm : null), ct);
                credentials = result;
                label.Text = result.MigrationWarning ?? result.Label;
                if (result.Unlocked) expander.Visibility = Visibility.Collapsed;
                Clear();
            }
            catch (ManagementResultUnknownException ex)
            {
                Clear();
                label.Text = ex.Message;
                try
                {
                    if (!ct.IsCancellationRequested && await OpenVaultStatus(source, ct) is { Unlocked: true } current)
                        label.Text = current.Label;
                }
                catch (Exception) { } // Preserve the unknown-result notice if read-back is also unavailable.
                expander.Visibility = Visibility.Collapsed;
            }
            catch (Exception ex) { label.Text = ct.IsCancellationRequested ? "服务已变更" : ex.Message; }
            finally { unlock.IsEnabled = !ct.IsCancellationRequested; }
        };
        return (Form(label, expander), Clear);
    }
}
