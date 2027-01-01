using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

internal sealed class WebDavDatasetDialog
{
    private readonly DaemonClient client;
    private readonly DatasetRoute route;
    private readonly DatasetJournal journal;
    private readonly Func<bool> current;
    private readonly Func<Task> refreshLocal;
    private readonly AutoBackupProfile? automatic;
    private readonly CancellationTokenSource lifetime;
    private readonly CancellationToken hostToken;
    private readonly ContentDialog dialog;
    private readonly StackPanel panel = new() { Spacing = 10, MinWidth = 420 };
    private readonly TextBlock status = Text("正在读取 WebDAV V2 配置…", "WebDavV2Status");
    private readonly TextBlock pendingText = Text("", "WebDavV2Pending");
    private readonly TextBlock saved = Text("", "WebDavV2Target");
    private readonly TextBlock planText = Text("", "WebDavV2Preview");
    private readonly TextBlock downloadText = Text("", "WebDavV2DownloadState");
    private readonly TextBlock autoText = Text("", "WebDavV2AutoState");
    private readonly StackPanel choices = new() { Spacing = 8 };
    private readonly CheckBox enabled = new() { Content = "启用 WebDAV V2" };
    private readonly CheckBox clearPassword = new() { Content = "清除 WebDAV 登录密码" };
    private readonly TextBox url = Input("服务器 URL", "WebDavV2Url");
    private readonly TextBox account = Input("账号", "WebDavV2Account");
    private readonly TextBox path = Input("V2 同步头路径", "WebDavV2Path");
    private readonly PasswordBox password = Id(new PasswordBox { Header = "WebDAV 登录密码（留空保留）" }, "WebDavV2Password");
    private readonly PasswordBox passphrase = Id(new PasswordBox { Header = "同步加密口令（留空保留）" }, "WebDavV2SyncPassword");
    private readonly TextBox downloadId = Input("下载 ID", "WebDavV2DownloadId");
    private readonly TextBox sourceId = Input("备份 ID / 旧版下载 ID / 旧 CLI URL", "WebDavV2SourceId");
    private readonly TextBox operationId = Input("操作 ID", "WebDavV2OperationId");
    private readonly ComboBox localVersions = Id(new ComboBox { Header = "本机版本", HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2LocalVersions");
    private readonly TextBox localLimit = Input("保留份数（1–100）", "WebDavV2LocalLimit");
    private readonly Expander localSection = Id(new Expander { Header = "本机自动备份", HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2LocalHistory");
    private readonly StackPanel localPane = new() { Spacing = 8 };
    private readonly TextBlock localScope = Text("", "WebDavV2LocalScope");
    private readonly ComboBox backups = Id(new ComboBox { Header = "云端备份历史", HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2Backups");
    private readonly ComboBox actions = Id(new ComboBox { Header = "操作", HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2Action");
    private readonly ComboBox sources = Id(new ComboBox { Header = "下载来源", HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2Source");
    private readonly CheckBox confirmUndo = Id(new CheckBox { Content = "确认按原操作 ID 撤销最近一次本机提交（云端保留）" }, "WebDavV2UndoConfirm");
    private readonly CheckBox consent = Id(new CheckBox { Content = "同意在本机按此目标和范围自动合并" }, "WebDavV2AutoConsent");
    private readonly CheckBox[] scopes = DatasetModel.Kinds.Select(kind => Id(new CheckBox
    { Content = DatasetModel.Kind(kind), Tag = kind, IsChecked = DatasetModel.DefaultScope.Contains(kind) }, "WebDavV2Scope-" + kind)).ToArray();
    private readonly List<(Guid Id, ComboBox Combo)> decisions = [];
    private readonly Button discardButton, saveButton, planButton, applyButton, historyButton, downloadButton, undoButton, lookupButton, autoButton, acknowledgeButton, lastAppliedButton;
    private DatasetSettings shown = new(false, "", "", "dataset-v2/default/head.a2ssh-v2", null, null, false, false);
    private DatasetConfig? config;
    private DatasetStatus? health;
    private DatasetPlan? plan;
    private DatasetLocalVersion? plannedVersion;
    private DatasetPlan? confirmedSync;
    private DatasetDownload? download;
    private DatasetJournalEntry? pending;
    private Guid? missingOperation, lastApplied;
    private bool busy, painting, loaded;
    private readonly bool importing;
    private string? readFailure;

    internal WebDavDatasetDialog(DaemonClient client, DatasetRoute route, DatasetJournal journal,
        XamlRoot root, Func<bool> current, Func<Task> refreshLocal, CancellationToken ct,
        AutoBackupProfile? automatic = null, string? legacyDownload = null)
    {
        this.client = client;
        this.route = route;
        this.journal = journal;
        this.current = current;
        this.refreshLocal = refreshLocal;
        this.automatic = automatic;
        importing = legacyDownload != null;
        hostToken = ct;
        lifetime = CancellationTokenSource.CreateLinkedTokenSource(ct);
        dialog = Id(new ContentDialog
        {
            Title = $"WebDAV V2 · {route.Label}", XamlRoot = root, CloseButtonText = "关闭",
            Content = new ScrollViewer { MaxHeight = 630, Content = panel }
        }, "WebDavV2Dialog");
        dialog.Closing += (_, args) =>
        {
            if (!Current) return;
            args.Cancel = busy || Dirty;
            if (Dirty && !busy) status.Text = "请先保存 V2 设置或放弃草稿。";
        };
        dialog.Closed += (_, _) => lifetime.Cancel();
        panel.Children.Add(saved);
        panel.Children.Add(status);
        panel.Children.Add(pendingText);
        saveButton = Button("保存 V2 配置", "WebDavV2Save", Save);
        discardButton = Button("放弃草稿", "WebDavV2Discard", async () =>
        {
            Fill(config);
            Invalidate();
            await Read(preserveDraft: false);
        });
        var refresh = Button("刷新 V2 状态", "WebDavV2Refresh", () => Read(preserveDraft: true));
        if (route.Local)
        {
            var settings = new StackPanel { Spacing = 8 };
            var passphraseHelp = Text("其他设备完成口令轮换后，可保存新同步口令继续接入。主动轮换使用专用 V2 轮换入口。", "WebDavV2PassphraseHelp");
            foreach (var field in new UIElement[] { enabled, url, account, path, password, clearPassword, passphrase, passphraseHelp,
                Row(saveButton, discardButton, refresh) })
                settings.Children.Add(field);
            panel.Children.Add(new Expander { Header = "V2 目标和口令", Content = settings, HorizontalAlignment = HorizontalAlignment.Stretch });
        }
        else
        {
            panel.Children.Add(Text("配置与口令请在该服务本机保存。", "WebDavV2RemoteConfigNotice"));
            panel.Children.Add(refresh);
        }
        foreach (var field in new[] { url, account, path }) field.TextChanged += (_, _) => DraftChanged();
        foreach (var field in new[] { password, passphrase }) field.PasswordChanged += (_, _) => DraftChanged();
        enabled.Checked += (_, _) => DraftChanged(); enabled.Unchecked += (_, _) => DraftChanged();
        clearPassword.Checked += (_, _) => DraftChanged(); clearPassword.Unchecked += (_, _) => DraftChanged();

        AddOptions(actions, [("join", "首次接入 · 合并两端"), ("sync", "立即同步"), ("create_backup", "创建加密备份"),
            ("restore_merge", "合并恢复指定下载"), ("restore_replace_scope", "覆盖恢复所选范围")]);
        actions.SelectionChanged += (_, _) => Invalidate();
        if (legacyDownload != null) actions.SelectedIndex = 3;
        panel.Children.Add(actions);
        var scopePanel = new StackPanel { Spacing = 4 };
        for (int offset = 0; offset < scopes.Length; offset += 3)
            scopePanel.Children.Add(Row(scopes.Skip(offset).Take(3).Cast<UIElement>().ToArray()));
        foreach (var box in scopes) { box.Checked += (_, _) => Invalidate(); box.Unchecked += (_, _) => Invalidate(); }
        panel.Children.Add(new Expander { Header = "同步范围（默认包含凭据）", Content = scopePanel, HorizontalAlignment = HorizontalAlignment.Stretch });

        if (route.Local)
        {
            var reload = Button("读取本机历史", "WebDavV2LoadLocal", () => LocalHistory(false));
            var save = Button("保存并清理超出份数的旧版本", "WebDavV2SaveLimit", () => LocalHistory(true));
            var merge = Button("预览合并恢复", "WebDavV2LocalMerge", () => PreviewLocal(false));
            var replace = Button("预览替换恢复", "WebDavV2LocalReplace", () => PreviewLocal(true));
            localVersions.SelectionChanged += (_, _) =>
            {
                if (plannedVersion != null) Invalidate();
                var version = (localVersions.SelectedItem as ComboBoxItem)?.Tag as DatasetLocalVersion;
                localScope.Text = version == null ? "" : string.Join("、", version.Scope.Select(DatasetModel.Kind));
                merge.IsEnabled = replace.IsEnabled = version != null;
            };
            merge.IsEnabled = replace.IsEnabled = false;
            localLimit.PlaceholderText = "默认 20";
            save.IsEnabled = false;
            localLimit.TextChanged += (_, _) => save.IsEnabled = int.TryParse(localLimit.Text, out int n) && n is >= 1 and <= 100;
            foreach (var field in new UIElement[] {
                Text("同步有变更时先在本机备份。恢复取当前勾选范围与备份范围的交集，确认后暂停自动同步，云端不变。", "WebDavV2LocalHelp"),
                reload, localVersions, localScope, Row(merge, replace), localLimit, save })
                localPane.Children.Add(field);
            localSection.Content = localPane;
            panel.Children.Add(localSection);
        }

        AddOptions(sources, [("backup", "V2 备份 ID"), ("legacy_download", "旧版桌面下载 ID"), ("legacy_cli", "旧版 CLI 已保存 URL")]);
        sources.SelectedIndex = legacyDownload == null ? 0 : 1;
        sourceId.Text = legacyDownload ?? "";
        historyButton = Button("加载备份历史", "WebDavV2LoadBackups", LoadHistory);
        downloadButton = Button("下载并校验", "WebDavV2Download", Download);
        backups.SelectionChanged += (_, _) =>
        {
            if (backups.SelectedItem is ComboBoxItem { Tag: string id }) { sources.SelectedIndex = 0; sourceId.Text = id; }
        };
        downloadId.TextChanged += (_, _) => Invalidate();
        var historyPane = new StackPanel { Spacing = 8 };
        foreach (var field in new UIElement[] { historyButton, backups, sources, sourceId, downloadButton, downloadText, downloadId })
            historyPane.Children.Add(field);
        panel.Children.Add(Id(new Expander
        {
            Header = "备份历史与指定下载恢复", Content = historyPane, IsExpanded = legacyDownload != null,
            HorizontalAlignment = HorizontalAlignment.Stretch
        }, "WebDavV2History"));

        planButton = Button("生成差异预览", "WebDavV2Plan", Preview);
        applyButton = Button("确认并应用预览", "WebDavV2Apply", Apply);
        panel.Children.Add(Row(planButton, applyButton));
        panel.Children.Add(planText);
        panel.Children.Add(choices);
        lookupButton = Button("按操作 ID 回查", "WebDavV2Lookup", Lookup);
        acknowledgeButton = Button("确认未找到并解除等待", "WebDavV2DismissMissing", Acknowledge);
        undoButton = Button("撤销最近本机提交", "WebDavV2Undo", Undo);
        lastAppliedButton = Button("选择最近已应用操作", "WebDavV2LastApplied", () =>
        {
            if (lastApplied is { } id) operationId.Text = id.ToString("D");
            return Task.CompletedTask;
        });
        operationId.TextChanged += (_, _) =>
        {
            if (!Guid.TryParse(operationId.Text, out Guid id) || id != missingOperation) missingOperation = null;
            Paint();
        };
        confirmUndo.Checked += (_, _) => Paint(); confirmUndo.Unchecked += (_, _) => Paint();
        var operations = new StackPanel { Spacing = 8 };
        foreach (var field in new UIElement[] { operationId, Row(lookupButton, acknowledgeButton), lastAppliedButton, confirmUndo, undoButton })
            operations.Children.Add(field);
        panel.Children.Add(Id(new Expander { Header = "操作回查与撤销", Content = operations,
            HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2Operations"));
        autoButton = Button("启用本机 V2 自动同步", "WebDavV2Auto", ConfigureAutomatic);
        if (automatic != null)
        {
            consent.Checked += (_, _) => Paint(); consent.Unchecked += (_, _) => Paint();
            panel.Children.Add(new Expander
            {
                Header = "本机自动同步", HorizontalAlignment = HorizontalAlignment.Stretch,
                Content = Form(autoText, consent, autoButton)
            });
        }
        dialog.Opened += async (_, _) => await Run(() => Read(preserveDraft: false));
        Paint();
    }

    internal async Task Show()
    {
        using (lifetime)
        {
            var queue = dialog.DispatcherQueue;
            using var cancellation = hostToken.Register(() => queue.TryEnqueue(() =>
            {
                if (dialog.IsLoaded) dialog.Hide();
            }));
            await dialog.ShowThemedAsync();
        }
    }

    private bool Current => !lifetime.IsCancellationRequested && current();
    private DatasetSettings Draft => new(enabled.IsChecked == true, url.Text, account.Text, path.Text,
        Empty(password.Password), Empty(passphrase.Password), clearPassword.IsChecked == true, false);
    private bool Dirty => route.Local && Draft != shown;
    private string[] Scope => scopes.Where(box => box.IsChecked == true).Select(box => (string)box.Tag).ToArray();
    private CancellationToken Token => lifetime.Token;
    private DatasetTarget Target => config?.ExpectedTarget ?? throw new InvalidOperationException("请先保存 V2 配置。");

    private static string? Empty(string value) => value.Length == 0 ? null : value;
    private static TextBox Input(string header, string id) => Id(new TextBox { Header = header }, id);
    private static TextBlock Text(string label, string id) => Id(new TextBlock { Text = label, TextWrapping = TextWrapping.Wrap,
        IsTextSelectionEnabled = true }, id);
    private static T Id<T>(T element, string id) where T : UIElement { AutomationProperties.SetAutomationId(element, id); return element; }
    private static StackPanel Row(params UIElement[] controls) => Form(Orientation.Horizontal, controls);
    private static StackPanel Form(params UIElement[] controls) => Form(Orientation.Vertical, controls);
    private static StackPanel Form(Orientation orientation, params UIElement[] controls)
    {
        var row = new StackPanel { Orientation = orientation, Spacing = 8 };
        foreach (var control in controls) row.Children.Add(control);
        return row;
    }
    private static void AddOptions(ComboBox combo, (string Value, string Label)[] options)
    {
        foreach (var (value, label) in options)
            combo.Items.Add(Id(new ComboBoxItem { Content = label, Tag = value }, "WebDavV2Option-" + value));
        combo.SelectedIndex = 0;
    }
    private static string Value(ComboBox combo) => (string)((ComboBoxItem)combo.SelectedItem).Tag;
    private Button Button(string label, string id, Func<Task> action)
    {
        var button = Id(new Button { Content = label }, id);
        button.Click += async (_, _) => await Run(action);
        return button;
    }

    private async Task Run(Func<Task> action)
    {
        if (busy || !Current) return;
        busy = true;
        try
        {
            Paint();
            await action();
        }
        catch (Exception error)
        {
            if (Current) status.Text = DatasetModel.Error(error);
        }
        finally
        {
            busy = false;
            if (Current)
            {
                ReadJournal();
                Paint();
            }
        }
    }

    private void ReadJournal()
    {
        try
        {
            pending = journal.Read();
            lastApplied = config is { } value ? journal.LastApplied(route, value.ExpectedTarget) : null;
            readFailure = null;
            if (pending != null && operationId.Text != pending.OperationId.ToString("D"))
                operationId.Text = pending.OperationId.ToString("D");
        }
        catch (Exception error) { readFailure = DatasetModel.Error(error); }
    }

    private void DraftChanged()
    {
        if (painting) return;
        Invalidate();
        if (Dirty) status.Text = "V2 设置有未保存的修改。请先保存或关闭设置。";
    }

    private void Invalidate()
    {
        plan = null;
        plannedVersion = null;
        if (painting || !loaded) return;
        decisions.Clear();
        choices.Children.Clear();
        planText.Text = "";
        confirmUndo.IsChecked = false;
        consent.IsChecked = false;
        Paint();
    }

    private void Paint()
    {
        if (saveButton == null || applyButton == null || autoButton == null) return;
        bool available = loaded && !busy && Current;
        bool ready = available && config?.Ready == true && !Dirty;
        bool canWrite = ready && pending == null && readFailure == null;
        saveButton.IsEnabled = available && route.Local && Dirty && readFailure == null &&
            (pending == null || config?.CanRejoin(route, pending, Draft) == true);
        discardButton.IsEnabled = !busy && route.Local && Dirty;
        pendingText.Text = pending == null ? "" : $"操作 {pending.OperationId} 的结果待回查。请在原目标打开操作回查。"
            + (route.Local && !pending.Undo ? "如其他设备已轮换口令，仅填写新同步口令并保存，验证后会回查原操作。" : "");
        pendingText.Visibility = pending == null ? Visibility.Collapsed : Visibility.Visible;
        planButton.IsEnabled = canWrite;
        applyButton.IsEnabled = canWrite && plan != null;
        localSection.IsEnabled = canWrite;
        historyButton.IsEnabled = ready;
        downloadButton.IsEnabled = ready;
        lookupButton.IsEnabled = ready && Guid.TryParse(operationId.Text, out _) && readFailure == null;
        acknowledgeButton.Visibility = missingOperation.HasValue ? Visibility.Visible : Visibility.Collapsed;
        acknowledgeButton.IsEnabled = ready && pending != null;
        undoButton.IsEnabled = canWrite && confirmUndo.IsChecked == true && Guid.TryParse(operationId.Text, out _);
        lastAppliedButton.IsEnabled = canWrite && lastApplied.HasValue;
        if (readFailure != null) status.Text = readFailure;
        if (automatic == null) return;
        try
        {
            var preference = automatic.Read();
            bool active = preference.Dataset.HasValue && preference.Scheduled;
            autoButton.Content = active ? "关闭本机自动同步" : "启用本机 V2 自动同步";
            autoButton.IsEnabled = available && (active || (canWrite && consent.IsChecked == true &&
                health is { DatasetId: { } dataset, VerifiedCommitId: not null } &&
                ScopeConfirmed(config!.ExpectedTarget, dataset, Scope, preference) &&
                !preference.Scheduled && preference.Pause != AutoBackupPause.OutcomeUnknown));
            autoText.Text = active ? "V2 自动同步已启用。启动、合并本机更改后及每十分钟检查。" :
                preference.Scheduled ? "旧版自动备份正在运行。请先在 WebDAV 设置关闭旧版自动备份。" :
                preference.Pause == AutoBackupPause.TargetChanged ? "请预览并确认当前目标和范围，再启用自动同步。" :
                "本机自动同步已关闭。应用首次接入或立即同步的预览后，可启用同范围的自动同步。";
        }
        catch (Exception error)
        {
            autoButton.IsEnabled = false;
            autoText.Text = DatasetModel.Error(error);
        }
    }

    private void Fill(DatasetConfig? next)
    {
        if (config?.ExpectedTarget != next?.ExpectedTarget)
        {
            localVersions.Items.Clear();
            localLimit.Text = "";
        }
        config = next;
        var target = next?.ExpectedTarget;
        shown = new(target?.Enabled ?? false, target?.Url ?? "", target?.Username ?? "",
            target?.RemotePath ?? "dataset-v2/default/head.a2ssh-v2", null, null, false, false);
        painting = true;
        try
        {
            enabled.IsChecked = shown.Enabled;
            url.Text = shown.Url;
            account.Text = shown.Username;
            path.Text = shown.RemotePath;
            password.Password = passphrase.Password = "";
            clearPassword.IsChecked = false;
        }
        finally { painting = false; }
    }

    private async Task Read(bool preserveDraft)
    {
        ReadJournal();
        var original = config?.ExpectedTarget;
        var next = await client.DatasetConfigView(route, Token);
        if (!Current) return;
        if (!preserveDraft || !Dirty) Fill(next);
        else if (config != next)
        {
            loaded = false;
            Invalidate();
            status.Text = "已保存的 V2 配置发生变化。草稿已保留。请重新打开后核对。";
            return;
        }
        if (original != next?.ExpectedTarget)
        {
            downloadId.Text = downloadText.Text = "";
            download = null;
            backups.Items.Clear();
            Invalidate();
        }
        bool initial = !loaded;
        loaded = true;
        await ReadStatus();
        if (initial && !importing && health?.SyncEffect != null) actions.SelectedIndex = 1;
    }

    private async Task ReadStatus(bool showStatus = true)
    {
        health = null;
        var target = config?.ExpectedTarget;
        saved.Text = target == null ? "尚未配置 WebDAV V2。" : target.Display + "\n" +
            $"{(target.Enabled ? "已启用" : "已停用")} · 登录密码 {(config!.PasswordConfigured ? "已保存" : "未保存")} · " +
            $"加密口令 {(config.SyncPasswordConfigured ? "已保存" : "未保存")}";
        if (config?.Ready != true)
        {
            if (showStatus) status.Text = "请保存并启用 V2 目标和同步加密口令。";
            return;
        }
        try
        {
            var observed = await client.ReadDatasetStatus(route, Token);
            if (!Current) return;
            if (observed.ExpectedTarget != target) throw new DaemonInstanceChangedException();
            health = observed;
            if (showStatus) status.Text = observed.Display;
        }
        catch (Exception error) { if (showStatus && Current) status.Text = DatasetModel.Error(error); }
    }

    private async Task<DatasetTarget> FreshTarget()
    {
        if (!Current || Dirty || config?.Ready != true) throw new InvalidOperationException("请先核对并保存 V2 目标。");
        var fresh = await client.DatasetConfigView(route, Token);
        if (!Current || Dirty || fresh != config)
        {
            Invalidate();
            throw new DaemonInstanceChangedException();
        }
        return fresh!.ExpectedTarget;
    }

    private async Task Save()
    {
        var proposed = Draft;
        if (proposed.ClearPassword && proposed.Password != null)
            throw new InvalidOperationException("请在输入新登录密码与清除密码之间选择一项。");
        if (!Uri.TryCreate(proposed.Url.Trim(), UriKind.Absolute, out var destination) || destination.Scheme is not ("http" or "https") ||
            !string.IsNullOrEmpty(destination.UserInfo) || !string.IsNullOrEmpty(destination.Query) || !string.IsNullOrEmpty(destination.Fragment) ||
            string.IsNullOrWhiteSpace(proposed.RemotePath))
            throw new InvalidOperationException("请输入完整的 WebDAV URL 和独立 V2 同步头路径。");
        using var lease = automatic?.Lock();
        var outstanding = journal.Read();
        if (outstanding != pending || outstanding != null && config?.CanRejoin(route, outstanding, proposed) != true)
            throw new InvalidOperationException("请回查原操作，或只更新同一目标的同步口令。");
        var latest = await client.DatasetConfigView(route, Token);
        if (latest != config || !Current || proposed != Draft) throw new DaemonInstanceChangedException();
        var persisted = await client.SaveDataset(route, proposed with
        {
            Url = proposed.Url.Trim(), Username = proposed.Username.Trim(), RemotePath = proposed.RemotePath.Trim()
        }, Token);
        if (proposed.SyncPassword != null || latest?.ExpectedTarget != persisted.ExpectedTarget)
        {
            if (lease?.Read().Dataset.HasValue == true) lease.Save(AutoBackupPreference.Off);
            confirmedSync = null;
        }
        if (!Current) return;
        var observed = await client.DatasetConfigView(route, Token);
        if (!Current || observed != persisted) throw new DaemonInstanceChangedException();
        if (Draft == proposed) Fill(persisted);
        else config = persisted;
        download = null;
        downloadId.Text = downloadText.Text = "";
        backups.Items.Clear();
        Invalidate();
        if (outstanding != null)
        {
            var receipt = await journal.Lookup(client, route, persisted.ExpectedTarget, outstanding.OperationId, Token);
            if (Current) await ShowReceipt(receipt);
        }
        else await ReadStatus();
    }

    private async Task LocalHistory(bool save)
    {
        if (!route.Local || pending != null || readFailure != null) return;
        var target = await FreshTarget();
        int? limit = null;
        if (save)
        {
            if (!int.TryParse(localLimit.Text, out int value) || value is < 1 or > 100)
                throw new InvalidOperationException("请填写 1 到 100 之间的保留份数。");
            limit = value;
        }
        var list = await client.LocalDatasetHistory(route, target, Token, limit);
        if (await FreshTarget() != target) throw new DaemonInstanceChangedException();
        localLimit.Text = list.Limit.ToString();
        localVersions.Items.Clear();
        foreach (var item in list.Backups)
            localVersions.Items.Add(new ComboBoxItem { Content = item.Display, Tag = item });
        if (list.Backups.Length > 0) localVersions.SelectedIndex = 0;
        status.Text = $"本机共 {list.Backups.Length} 份备份，最多保留 {list.Limit} 份。";
    }

    private async Task PreviewLocal(bool replace)
    {
        if (!route.Local || pending != null || readFailure != null ||
            localVersions.SelectedItem is not ComboBoxItem { Tag: DatasetLocalVersion version }) return;
        await Preview(version, replace);
    }

    private async Task LoadHistory()
    {
        var target = await FreshTarget();
        backups.Items.Clear();
        try
        {
            var list = await client.ListDatasetBackups(route, Token);
            if (await FreshTarget() != target) throw new DaemonInstanceChangedException();
            foreach (var backup in list.Backups.OrderByDescending(item => item.CreatedAt))
                backups.Items.Add(new ComboBoxItem { Content = $"{backup.CreatedAt.ToLocalTime():g} · {backup.BackupId}", Tag = backup.BackupId.ToString("D") });
            status.Text = $"已读取 {list.Backups.Length} 个备份。" +
                (list.Unavailable > 0 ? $"另有 {list.Unavailable} 个无法用当前配置验证。" : "");
        }
        catch (DaemonApiException error) when (error.Code == "unsupported" || error.StatusCode == HttpStatusCode.NotFound)
        {
            status.Text = "当前 WebDAV 端点不支持列出备份。请输入已知的备份 ID 下载。";
        }
    }

    private async Task Download()
    {
        var target = await FreshTarget();
        string id = sourceId.Text.Trim();
        if (id.Length == 0) throw new InvalidOperationException("请输入所选来源的 ID 或 URL。");
        var request = Value(sources) switch
        {
            "legacy_download" => new DatasetDownloadRequest(target, LegacyDownloadId: id),
            "legacy_cli" => new DatasetDownloadRequest(target, LegacyCliUrl: id),
            _ => new DatasetDownloadRequest(target, BackupId: ParseId(id, "备份"))
        };
        var result = await client.DownloadDataset(route, request, Token);
        if (await FreshTarget() != target) throw new DaemonInstanceChangedException();
        download = result;
        downloadId.Text = result.DownloadId.ToString("D");
        downloadText.Text = $"已验证下载 {result.DownloadId} · {result.Objects} 个对象 · 待补录 {result.NeedsCredentials}。";
        if (Value(actions) is not ("restore_merge" or "restore_replace_scope")) actions.SelectedIndex = 3;
        status.Text = "下载完成。请选择恢复方式并生成预览。";
    }

    private Task Preview() => Preview(null, false);

    private async Task Preview(DatasetLocalVersion? localPoint, bool replace)
    {
        Invalidate();
        var target = await FreshTarget();
        string action = Value(actions);
        string operation = localPoint == null ? action : replace ? "restore_replace_scope" : "restore_merge";
        string[] selected = Scope;
        string[] scope = localPoint?.RestoreScope(selected) ?? selected;
        Guid? id = localPoint?.DownloadId;
        if (localPoint == null && operation is ("restore_merge" or "restore_replace_scope"))
        {
            id = ParseId(downloadId.Text, "下载");
            if (id.Value.ToString("N")[12] == '8')
                throw new InvalidOperationException("请从本机自动备份列表选择版本并预览恢复。");
        }
        var knownDownload = id == download?.DownloadId ? download : null;
        Guid? dataset = id.HasValue ? knownDownload?.DatasetId : operation == "join" ? null : health?.DatasetId;
        var request = new DatasetPlanRequest(operation, target, scope, dataset, id);
        var result = await client.PlanDataset(route, request, Token);
        if (!Current || Dirty || action != Value(actions) || !selected.SequenceEqual(Scope) ||
            localPoint != null && !ReferenceEquals((localVersions.SelectedItem as ComboBoxItem)?.Tag, localPoint) ||
            localPoint == null && id.HasValue && (!Guid.TryParse(downloadId.Text, out Guid input) || input != id))
            return;
        plan = result;
        plannedVersion = localPoint;
        planText.Text = (localPoint == null ? "" : $"本机版本 · {localPoint.Display}\n") + $"范围：{string.Join("、", scope.Select(DatasetModel.Kind))}\n{result.Changes.Display}\n" +
            $"有效至 {result.ExpiresAt.ToLocalTime():T}" +
            (id.HasValue && localPoint == null ? $"\n下载 ID：{id}" : "") +
            (operation == "restore_replace_scope" ? "\n覆盖会替换所选范围，本机缺失于备份的条目可能被删除。" : "") +
            (result.Changes.NeedsCredentials > 0 ? "\n请在所选服务的连接或密钥管理补录凭据，再生成新计划。" : "");
        foreach (var conflict in result.Conflicts)
        {
            string relation = string.Join("、", conflict.Dependencies.Select(item => $"{DatasetModel.Kind(item.Kind)} {item.Id}"));
            var title = Text($"{DatasetModel.Kind(conflict.Object.Kind)} · {conflict.Label} · {DatasetModel.Reason(conflict.Reason)}" +
                (relation.Length == 0 ? "" : $"\n依赖：{relation}"), "WebDavV2Conflict-" + conflict.ConflictId);
            var selection = Id(new ComboBox { Header = "处理方式" }, "WebDavV2Decision-" + conflict.ConflictId);
            selection.Items.Add(new ComboBoxItem { Content = "暂缓" });
            if (scope.Contains(conflict.Object.Kind) && conflict.Dependencies.All(item => scope.Contains(item.Kind)))
                foreach (var choice in conflict.Decisions.Where(item => item.Type is "keep_local" or "use_remote" or "keep_both" or "associate"))
                    selection.Items.Add(new ComboBoxItem {
                        Content = id.HasValue && choice.Type == "use_remote" ? "使用备份版本" : DatasetModel.Choice(choice), Tag = choice
                    });
            selection.SelectedIndex = 0;
            decisions.Add((conflict.ConflictId, selection));
            choices.Children.Add(Form(title, selection));
        }
        status.Text = "请核对目标、范围和差异后应用。";
    }

    private async Task Apply()
    {
        if (plan is not { } selected) return;
        var chosen = decisions.Where(row => row.Combo.SelectedItem is ComboBoxItem { Tag: DatasetChoice })
            .Select(row => new DatasetDecision(row.Id, (DatasetChoice)((ComboBoxItem)row.Combo.SelectedItem).Tag)).ToArray();
        var target = await FreshTarget();
        if (selected != plan || target != selected.ExpectedTarget) throw new DaemonInstanceChangedException();
        var apply = selected.Confirm(Guid.NewGuid(), chosen, DateTimeOffset.UtcNow);
        bool localRestore = plannedVersion != null;
        Invalidate();
        operationId.Text = apply.OperationId.ToString("D");
        DatasetReceipt receipt;
        using (var lease = automatic?.Lock())
        {
            if (lease?.Read() is { Dataset: null } old && (old.Scheduled || old.Pause == AutoBackupPause.OutcomeUnknown))
                throw new InvalidOperationException("请关闭旧版自动备份并回查待确认结果，再应用 V2 计划。");
            if ((localRestore || selected.Operation == "restore_replace_scope") && lease?.Read().Dataset.HasValue == true)
                lease.Save(AutoBackupPreference.Off);
            receipt = await journal.Apply(client, route, target, apply, Token);
        }
        if (!Current) return;
        if (selected.Operation is "join" or "sync" && receipt.Status is "completed" or "partial") confirmedSync = selected;
        await ShowReceipt(receipt, localRestore);
    }

    private async Task ShowReceipt(DatasetReceipt receipt, bool localRestore = false)
    {
        localVersions.Items.Clear();
        status.Text = receipt.Display;
        if (localRestore)
        {
            health = null;
            confirmedSync = null;
        }
        else await ReadStatus(showStatus: false);
        if (receipt.Applied && Current) await refreshLocal();
    }

    private async Task Lookup()
    {
        var target = await FreshTarget();
        var id = ParseId(operationId.Text, "操作");
        if (pending?.Undo == true)
        {
            var undo = await journal.Undo(client, route, target, id, Token, retry: true);
            if (Current) await ShowUndo(undo);
            return;
        }
        try
        {
            var receipt = await journal.Lookup(client, route, target, id, Token);
            missingOperation = null;
            if (Current) await ShowReceipt(receipt);
        }
        catch (DaemonApiException error) when (error is { StatusCode: HttpStatusCode.NotFound, Code: "operation_not_found" })
        {
            if (pending?.OperationId == id) missingOperation = id;
            status.Text = DatasetModel.Problem(error.Code!);
        }
    }

    private async Task Acknowledge()
    {
        if (missingOperation is not { } id) return;
        var target = await FreshTarget();
        try
        {
            var receipt = await journal.Lookup(client, route, target, id, Token);
            if (Current) await ShowReceipt(receipt);
        }
        catch (DaemonApiException error) when (error is { StatusCode: HttpStatusCode.NotFound, Code: "operation_not_found" })
        {
            journal.AcknowledgeNotFound(route, target, id);
            status.Text = "未找到原操作，等待已解除。请重新预览后再提交。";
        }
        missingOperation = null;
    }

    private async Task Undo()
    {
        if (confirmUndo.IsChecked != true) return;
        var target = await FreshTarget();
        if (confirmUndo.IsChecked != true) return;
        confirmUndo.IsChecked = false;
        var id = ParseId(operationId.Text, "最近本机提交的操作");
        DatasetUndo result;
        using (var lease = automatic?.Lock())
        {
            if (lease?.Read() is { Scheduled: true } preference)
            {
                if (preference.Dataset == null)
                    throw new InvalidOperationException("请关闭旧版自动备份，再撤销 V2 提交。");
                lease.Save(preference with { Pause = AutoBackupPause.TargetChanged });
            }
            result = await journal.Undo(client, route, target, id, Token, retry: false);
        }
        if (Current) await ShowUndo(result);
    }

    private async Task ShowUndo(DatasetUndo result)
    {
        Invalidate();
        status.Text = $"已撤销最近一次本机提交 · 操作 {result.OperationId}";
        confirmedSync = null;
        await ReadStatus(showStatus: false);
        if (Current) await refreshLocal();
    }

    private async Task ConfigureAutomatic()
    {
        if (automatic == null) return;
        using var lease = automatic.Lock();
        var preference = lease.Read();
        if (preference.Dataset.HasValue && preference.Scheduled)
        {
            lease.Save(AutoBackupPreference.Off);
            consent.IsChecked = false;
            return;
        }
        if (preference.Scheduled || preference.Pause == AutoBackupPause.OutcomeUnknown || consent.IsChecked != true) return;
        var scope = Scope;
        var target = await FreshTarget();
        var observed = await client.ReadDatasetStatus(route, Token);
        if (!Current || consent.IsChecked != true || !Scope.SequenceEqual(scope) || observed.ExpectedTarget != target ||
            observed is not { DatasetId: { } dataset, VerifiedCommitId: not null } ||
            observed.State is "locked" or "target_changed" or "outcome_unknown" or "recovery_required" or "unsupported")
            throw new InvalidOperationException("请完成首次接入并核对同步状态后再启用自动同步。");
        if (!ScopeConfirmed(target, dataset, scope, preference))
            throw new InvalidOperationException("请应用当前目标和范围的同步预览，再启用自动同步。");
        lease.Save(new AutoBackupPreference(target.Fingerprint, true, AutoBackupPause.None, Dataset: dataset, Scope: scope,
            DatasetService: route.ServiceBinding));
        consent.IsChecked = false;
    }

    private bool ScopeConfirmed(DatasetTarget target, Guid dataset, string[] scope, AutoBackupPreference prior) =>
        DatasetModel.ValidScope(scope) &&
        (confirmedSync is { } confirmed && confirmed.ExpectedTarget == target && confirmed.DatasetId == dataset &&
            confirmed.Scope.Order(StringComparer.Ordinal).SequenceEqual(scope.Order(StringComparer.Ordinal)) ||
            prior.Pause == AutoBackupPause.None && prior.Dataset == dataset && prior.Target == target.Fingerprint &&
            prior.DatasetService == route.ServiceBinding && prior.Scope != null && prior.Scope.SequenceEqual(scope));

    private static Guid ParseId(string value, string purpose) => Guid.TryParseExact(value.Trim(), "D", out var guid) && guid != Guid.Empty
        ? guid : throw new ArgumentException($"请输入有效的{purpose} ID。");
}
