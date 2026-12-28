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
        private readonly bool replaceDirectly;
        private string? Action => replaceDirectly ? "replace" : Selected(mode);
        internal StackPanel View { get; }
        internal bool Changed => Action != "keep";
        internal PasswordBox Input => input;
        internal string? MissingReplacement => Action == "replace" && input.Password.Length == 0
            ? $"请输入{input.Header}" : null;

        internal SecretChange(string id, string heading, bool replaceDirectly = false)
        {
            this.replaceDirectly = replaceDirectly;
            mode = SelectField(id + "Action", heading, [new("keep", "保留"), new("replace", "替换"), new("clear", "清除")], "keep");
            input = SecretField(id, heading);
            input.Visibility = replaceDirectly ? Visibility.Visible : Visibility.Collapsed;
            mode.SelectionChanged += (_, _) =>
            {
                input.Visibility = Selected(mode) == "replace" ? Visibility.Visible : Visibility.Collapsed;
                if (input.Visibility == Visibility.Collapsed) Clear();
            };
            View = replaceDirectly ? Form(input) : Form(mode, input);
        }

        internal void Clear() => input.Password = "";

        internal string? Read()
        {
            return Action switch
            {
                "clear" => "",
                "replace" when input.Password.Length > 0 => input.Password,
                "replace" => throw new ArgumentException($"请输入{input.Header}"),
                _ => null
            };
        }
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
        await Task.WhenAll(groupsTask, proxiesTask, keysTask, vaultTask);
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
        var methods = new Choice[]
        {
            new("prompt", "连接时认证"), new("key", "私钥"), new("password", "密码"),
            new("key-password", "私钥与密码")
        };
        var auth = SelectField("HostAuthenticationMethod", "认证方式",
            original == null ? methods[..3] : methods, initial.KeyPath == null ? "prompt" : "key");
        var password = new SecretChange("HostPassword", "SSH 密码", replaceDirectly: original == null);
        var passphrase = new SecretChange("HostPassphrase", "持久私钥口令");
        var (vault, clearUnlock) = InlineVault(source, vaultTask.Result, ct);
        var aliasField = new HostFormField(alias, alias, () => Optional(alias) == null ? "请输入别名" : null);
        var addressField = new HostFormField(address, address, () => Optional(address) == null ? "请输入主机地址" : null);
        var portField = new HostFormField(port, port, () => Optional(port) == null || TryPort(port, out _) ? null : InvalidPortMessage);
        bool UsesKey() => Selected(auth) is "key" or "key-password";
        bool UsesPassword() => Selected(auth) is "password" or "key-password";
        var privateKeyField = new HostFormField(keyField, keyPath, () =>
            UsesKey() && Optional(keyPath) == null ? "请选择私钥文件或受管密钥" : null);
        var passwordField = new HostFormField(password.View, password.Input, () =>
            UsesPassword() ? password.MissingReplacement : null);
        var passphraseField = new HostFormField(passphrase.View, passphrase.Input, () =>
            UsesKey() ? passphrase.MissingReplacement : null);
        var keyOptions = new Expander
        {
            Header = "私钥口令", Content = Form(passphraseField.View)
        };
        AutomationProperties.SetAutomationId(keyOptions, "HostKeyOptions");
        var keyControls = Form(privateKeyField.View, managed, keyOptions);
        var hint = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            Foreground = (Brush)Application.Current.Resources["Text2Brush"]
        };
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
        var fields = Form(addressField.View, userAndPort, aliasField.View, auth, hint, keyControls,
            passwordField.View, vault, routeOptions);
        fields.Spacing = 8;
        // Size from the available workspace, not the current field text. Long
        // paths scroll in the editor without moving the dialog or Browse column.
        void SizeHostForm(object? sender, SizeChangedEventArgs? args) =>
            fields.Width = Math.Clamp(Root.ActualWidth - 112, 250, 440);
        SizeHostForm(null, null);

        void UpdateAuth()
        {
            keyControls.Visibility = UsesKey() ? Visibility.Visible : Visibility.Collapsed;
            passwordField.View.Visibility = UsesPassword() ? Visibility.Visible : Visibility.Collapsed;
            vault.Visibility = (UsesPassword() || UsesKey() && keyOptions.IsExpanded) &&
                vaultTask.Result?.Ready != true ? Visibility.Visible : Visibility.Collapsed;
            hint.Text = Selected(auth) switch
            {
                "prompt" when original != null => "使用已保存的密码，或在连接时按提示认证。",
                "prompt" => "连接时按服务端提示认证。",
                _ => ""
            };
            hint.Visibility = hint.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        }
        auth.SelectionChanged += (_, _) => UpdateAuth();
        keyOptions.Expanding += (_, _) => UpdateAuth();
        keyOptions.Collapsed += (_, _) => UpdateAuth();
        UpdateAuth();

        HostFormField[] validated = [addressField, portField, aliasField, privateKeyField, passwordField, passphraseField];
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
            ai.IsChecked != initialAi || (initial.KeyPath != null && !UsesKey()) ||
            (original == null ? password.Input.Password.Length > 0 : password.Changed) || passphrase.Changed;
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
                    KeyPath = UsesKey() ? Optional(keyPath) : null, Group = Selected(group) ?? "default",
                    JumpHost = Selected(jump), ProxyId = Selected(proxy), RiskOverride = Selected(risk),
                    Tags = tags.Text.Split(new[] { ',', '，' }, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries)
                        .Distinct(StringComparer.Ordinal).ToArray(),
                    Env = Optional(env), Role = Optional(role), Owner = Optional(owner), InitCommand = Optional(init),
                    AiAllowed = ai.IsChecked == true
                };
                string? newPassword = UsesPassword() ? password.Read() : null;
                string? newPassphrase = UsesKey() ? passphrase.Read() : null;
                if (original != null && IsRetained(original.Name) &&
                    (profile.ChangesConnection(original) || newPassword != null || newPassphrase != null))
                    throw new InvalidOperationException("请先解除这台主机的保持连接");
                if (newPassword != null || newPassphrase != null)
                    await RequireUnlocked(source, ct);
                HostEntry saved;
                try
                {
                    saved = await source.SaveHost(original, profile, newPassword, newPassphrase, ct);
                }
                catch (HttpRequestException error) when (error.StatusCode == System.Net.HttpStatusCode.Conflict)
                {
                    // Keep the draft: the comparison needs it, and the user may still want it.
                    conflicted = profile;
                    throw;
                }
                savedHost = saved;
                password.Clear();
                passphrase.Clear();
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
            }, ct, validate: Validate, isDirty: IsDirty, initialFocus: address);
        }
        finally
        {
            Root.SizeChanged -= SizeHostForm;
            password.Clear();
            passphrase.Clear();
            clearUnlock();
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

    internal async void DeleteHost(object sender, RoutedEventArgs e)
    {
        if (HostList.SelectedItem is Item item)
            await DeleteHostEntry(item.Host);
    }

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

    internal async void ShowFingerprint(object sender, RoutedEventArgs e)
    {
        if (HostList.SelectedItem is not Item item) return;
        await RunManagement(async (source, ct) =>
        {
            var shown = await source.Fingerprint(item.Host.Name, ct);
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

    internal async void ToggleRetained(object sender, RoutedEventArgs e)
    {
        if (HostList.SelectedItem is not Item item) return;
        await RunManagement(async (source, ct) =>
        {
            bool retain = !IsRetained(item.Host.Name);
            await source.Retain(item.Host.Name, retain, ct);
            HostManagementNotice.Text = retain ? $"已保持 {item.Host.Name} 的连接" : $"已解除 {item.Host.Name} 的保持连接";
        });
    }

    private static async Task RequireUnlocked(DaemonClient source, CancellationToken ct)
    {
        if (!source.Supports("secrets.unlock") || !(await source.Credentials(ct)).Ready)
            throw new InvalidOperationException("请在「管理 → 凭据」检查凭据库状态");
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
            Text = status?.Label ?? "凭据库状态不可用，填写凭据前请在管理页核对。",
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
