using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace Agent2SSHNative;

internal sealed class WebDavDatasetPanel
{
    private readonly DaemonClient client;
    private readonly DatasetRoute route;
    private readonly DatasetJournal journal;
    private readonly Func<bool> current;
    private readonly Func<Task> refreshLocal;
    private readonly AutoBackupProfile? automatic;
    private readonly Action? onAutoBackupChanged;
    private readonly Action? onAutoBackupReviewed;
    private readonly CancellationTokenSource lifetime;

    private readonly StackPanel root = new() { Spacing = 20 };
    private readonly TextBlock status = Text("正在读取 WebDAV V2 配置…", "WebDavV2Status", 12.5);
    private readonly TextBlock statusBadgeText = new() { FontSize = 11, FontWeight = FontWeights.SemiBold };
    private readonly Border statusBadge;
    private readonly ProgressBar busyBar = new() { IsIndeterminate = true, Height = 2, Visibility = Visibility.Collapsed };
    private readonly TextBlock pendingText = Text("", "WebDavV2Pending", 12);
    private readonly Border pendingBanner;
    private readonly Button pendingLookupButton;
    private readonly TextBlock saved = Text("", "WebDavV2Target", 12.5);
    private readonly TextBlock autoNoticeBlock = Text("", "WebDavNotice", 12);
    private readonly TextBlock readinessHint = new()
    {
        Text = "请先保存并启用上方 WebDAV 目标与同步加密口令。",
        FontSize = 11.5,
        Foreground = UiTheme.Text3Brush,
        TextWrapping = TextWrapping.Wrap,
        Margin = new Thickness(16, 0, 16, 12),
        Visibility = Visibility.Collapsed
    };
    private readonly TextBlock draftHint = new()
    {
        Text = "有未保存的修改。保存后方可预览或同步。",
        FontSize = 11.5,
        Foreground = UiTheme.RiskMediumBrush,
        TextWrapping = TextWrapping.Wrap,
        VerticalAlignment = VerticalAlignment.Center,
        Margin = new Thickness(16, 0, 16, 12),
        Visibility = Visibility.Collapsed
    };

    private readonly ToggleSwitch enabled = Id(ApplyStyle(new ToggleSwitch(), "SettingsCompactSwitchStyle"), "WebDavV2Enabled");
    private readonly TextBox url = Input("https://dav.example.com/dav/", "WebDavV2Url");
    private readonly TextBox account = Input("可选", "WebDavV2Account");
    private readonly TextBox path = MonoInput("dataset-v2/default/head.a2ssh-v2", "WebDavV2Path");
    private readonly PasswordBox password = Id(new PasswordBox { PlaceholderText = "可选" }, "WebDavV2Password");
    private readonly TextBlock passwordSubLabel = new() { FontSize = 11.5, Foreground = UiTheme.Text3Brush, TextWrapping = TextWrapping.Wrap };
    private readonly CheckBox clearPassword = Id(new CheckBox { Content = "保存后清除已保存的登录密码", Visibility = Visibility.Collapsed }, "WebDavV2ClearPassword");
    private readonly PasswordBox passphrase = Id(new PasswordBox { PlaceholderText = "必填，用于端到端加密" }, "WebDavV2SyncPassword");
    private readonly TextBlock passphraseSubLabel = new() { FontSize = 11.5, Foreground = UiTheme.Text3Brush, TextWrapping = TextWrapping.Wrap };

    private readonly ComboBox actions = Id(new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2Action");
    private readonly Expander scopeExpander = Id(ApplyStyle(new Expander(), "SettingsExpanderStyle"), "WebDavV2ScopeExpander");
    private readonly CheckBox[] scopes = DatasetModel.Kinds.Select(kind => Id(new CheckBox
    {
        Content = DatasetModel.Kind(kind),
        Tag = kind,
        IsChecked = DatasetModel.DefaultScope.Contains(kind),
        MinWidth = 0
    }, "WebDavV2Scope-" + kind)).ToArray();

    private readonly Border previewContainer;
    private readonly TextBlock previewExpiry = new() { FontSize = 11, FontFamily = new FontFamily("Cascadia Mono"), Foreground = UiTheme.Text2Brush };
    private readonly StackPanel previewStats = new() { Orientation = Orientation.Horizontal, Spacing = 6 };
    private readonly TextBlock planText = Text("", "WebDavV2Preview", 12);
    private readonly Border previewWarningBanner;
    private readonly TextBlock previewWarningText = new() { FontSize = 11.5, LineHeight = 17, Foreground = UiTheme.RiskMediumBrush, TextWrapping = TextWrapping.Wrap };
    private readonly StackPanel choices = new() { Spacing = 8 };

    private readonly TextBlock autoText = Text("", "WebDavV2AutoState", 12);
    private readonly TextBlock autoBadgeText = new() { FontSize = 11, FontWeight = FontWeights.SemiBold };
    private readonly Border autoBadge;
    private readonly Border autoAttentionBanner;
    private readonly TextBlock autoAttentionText = new() { FontSize = 11.5, LineHeight = 17, Foreground = UiTheme.RiskMediumBrush, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center };
    private readonly Button autoAttentionButton;
    private readonly CheckBox consent = Id(new CheckBox { Content = "同意在本机按此目标和范围自动合并" }, "WebDavV2AutoConsent");

    private readonly Expander localSection = Id(ApplyStyle(new Expander { Header = "本机自动备份" }, "SettingsExpanderStyle"), "WebDavV2LocalHistory");
    private readonly ComboBox localVersions = Id(new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2LocalVersions");
    private readonly TextBlock localScope = Text("", "WebDavV2LocalScope", 11.5);
    private readonly TextBox localLimit = Input("默认 20", "WebDavV2LocalLimit");
    private readonly Button saveLocalLimitButton, mergeLocalButton, replaceLocalButton, loadLocalButton;

    private readonly Expander historyExpander = Id(ApplyStyle(new Expander { Header = "云端备份历史与指定下载恢复" }, "SettingsExpanderStyle"), "WebDavV2History");
    private readonly ComboBox backups = Id(new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2Backups");
    private readonly TextBox sourceId = MonoInput("输入或选择备份 ID", "WebDavV2SourceId");
    private readonly TextBlock downloadText = Text("", "WebDavV2DownloadState", 12);
    private readonly TextBox downloadId = MonoInput("下载并校验后自动填入", "WebDavV2DownloadId");

    private readonly Expander operationsExpander = Id(ApplyStyle(new Expander { Header = "操作回查与撤销" }, "SettingsExpanderStyle"), "WebDavV2Operations");
    private readonly TextBox operationId = MonoInput("操作 ID（UUID）", "WebDavV2OperationId");
    private readonly CheckBox confirmUndo = Id(new CheckBox { Content = "确认按原操作 ID 撤销最近一次本机提交（云端保留）" }, "WebDavV2UndoConfirm");

    private readonly Button discardButton, saveButton, refreshButton, syncNowButton, planButton, cancelPreviewButton, applyButton;
    private readonly Button historyButton, downloadButton, undoButton, lookupButton, autoButton, acknowledgeButton, lastAppliedButton;
    private readonly Button scopeDefaultButton, scopeAllButton;

    private DatasetSettings shown = new(false, "", "", "dataset-v2/default/head.a2ssh-v2", null, null, false, false);
    private DatasetConfig? config;
    private DatasetStatus? health;
    private DatasetPlan? plan;
    private DatasetLocalVersion? plannedVersion;
    private DatasetPlan? confirmedSync;
    private DatasetDownload? download;
    private DatasetJournalEntry? pending;
    private Guid? missingOperation, lastApplied;
    private int? loadedLocalLimit;
    private string? pendingAutoNotice;
    private bool autoNeedsDeletionReview;
    private int autoConflictCount;
    private bool busy, painting, loaded, disposed;
    private string? readFailure;

    internal UIElement Root => root;
    internal bool IsBusy => busy;
    internal bool HasUnsavedDraft => Dirty;

    internal WebDavDatasetPanel(DaemonClient client, DatasetRoute route, DatasetJournal journal,
        Func<bool> current, Func<Task> refreshLocal, CancellationToken ct,
        AutoBackupProfile? automatic = null, Action? onAutoBackupChanged = null,
        Action? onAutoBackupReviewed = null)
    {
        this.client = client;
        this.route = route;
        this.journal = journal;
        this.current = current;
        this.refreshLocal = refreshLocal;
        this.automatic = automatic;
        this.onAutoBackupChanged = onAutoBackupChanged;
        this.onAutoBackupReviewed = onAutoBackupReviewed;
        lifetime = CancellationTokenSource.CreateLinkedTokenSource(ct);

        saved.Foreground = UiTheme.Text2Brush;
        status.Foreground = UiTheme.Text1Brush;
        autoNoticeBlock.Foreground = UiTheme.Text3Brush;
        autoNoticeBlock.Visibility = Visibility.Collapsed;
        pendingText.Foreground = UiTheme.RiskMediumBrush;
        localScope.Foreground = UiTheme.Text2Brush;
        localScope.Visibility = Visibility.Collapsed;
        downloadText.Foreground = UiTheme.Text2Brush;
        downloadText.Visibility = Visibility.Collapsed;
        autoText.Foreground = UiTheme.Text2Brush;
        planText.Foreground = UiTheme.Text2Brush;

        AutomationProperties.SetName(enabled, "启用 WebDAV V2");
        AutomationProperties.SetName(url, "服务器 URL");
        AutomationProperties.SetName(account, "账号");
        AutomationProperties.SetName(path, "V2 同步头路径");
        AutomationProperties.SetName(password, "WebDAV 密码");
        AutomationProperties.SetName(passphrase, "同步加密口令");
        AutomationProperties.SetName(actions, "同步操作");
        AutomationProperties.SetName(localVersions, "本机版本");
        AutomationProperties.SetName(localLimit, "保留份数");
        AutomationProperties.SetName(backups, "云端备份历史");
        AutomationProperties.SetName(sourceId, "备份 ID");
        AutomationProperties.SetName(downloadId, "已校验下载 ID");
        AutomationProperties.SetName(operationId, "操作 ID");

        statusBadge = ApplyStyle(new Border { Child = statusBadgeText, VerticalAlignment = VerticalAlignment.Center }, "SettingsBadgeStyle");
        autoBadge = ApplyStyle(new Border { Child = autoBadgeText, VerticalAlignment = VerticalAlignment.Center }, "SettingsBadgeStyle");
        refreshButton = Button("刷新", "WebDavV2Refresh", "SettingsGhostButtonStyle", () => Read(preserveDraft: true));
        pendingLookupButton = Button("立即回查", "WebDavV2PendingLookup", "SettingsSecondaryButtonStyle", async () =>
        {
            operationsExpander.IsExpanded = true;
            await Lookup();
        });
        pendingBanner = UiTheme.SettingsWarningBanner(BuildPendingBannerContent());
        pendingBanner.Visibility = Visibility.Collapsed;

        saveButton = Button("保存配置", "WebDavV2Save", "SettingsPrimaryButtonStyle", Save);
        discardButton = Button("放弃修改", "WebDavV2Discard", "SettingsGhostButtonStyle", async () =>
        {
            Fill(config);
            Invalidate();
            await Read(preserveDraft: false);
        });
        discardButton.Visibility = Visibility.Collapsed;

        syncNowButton = Button("立即同步", "WebDavV2SyncNow", "SettingsPrimaryButtonStyle", SyncNow);
        planButton = Button("生成差异预览", "WebDavV2Plan", "SettingsSecondaryButtonStyle", Preview);
        autoAttentionButton = Button("预览删除变更", "WebDavV2ReviewDeletion", "SettingsSecondaryButtonStyle", async () =>
        {
            painting = true;
            try { actions.SelectedIndex = 1; }
            finally { painting = false; }
            await Preview();
        });
        autoAttentionBanner = UiTheme.SettingsWarningBanner(BuildAutoAttentionBannerContent());
        autoAttentionBanner.Visibility = Visibility.Collapsed;
        cancelPreviewButton = Button("取消预览", "WebDavV2CancelPreview", "SettingsGhostButtonStyle", () =>
        {
            Invalidate();
            return Task.CompletedTask;
        });
        applyButton = Button("确认并应用预览", "WebDavV2Apply", "SettingsPrimaryButtonStyle", Apply);

        scopeDefaultButton = Button("恢复默认范围", "WebDavV2ScopeDefault", "SettingsGhostButtonStyle", () =>
        {
            ApplyScopePreset(DatasetModel.DefaultScope);
            return Task.CompletedTask;
        });
        scopeAllButton = Button("全选", "WebDavV2ScopeAll", "SettingsGhostButtonStyle", () =>
        {
            ApplyScopePreset(DatasetModel.Kinds);
            return Task.CompletedTask;
        });

        autoButton = Button("启用本机 V2 自动同步", "WebDavV2Auto", "SettingsPrimaryButtonStyle", ConfigureAutomatic);

        loadLocalButton = Button("读取本机历史", "WebDavV2LoadLocal", "SettingsSecondaryButtonStyle", () => LocalHistory(false));
        saveLocalLimitButton = Button("保存并清理旧版本", "WebDavV2SaveLimit", "SettingsSecondaryButtonStyle", () => LocalHistory(true));
        mergeLocalButton = Button("预览合并恢复", "WebDavV2LocalMerge", "SettingsSecondaryButtonStyle", () => PreviewLocal(false));
        replaceLocalButton = Button("预览替换恢复", "WebDavV2LocalReplace", "SettingsDangerButtonStyle", () => PreviewLocal(true));
        mergeLocalButton.IsEnabled = replaceLocalButton.IsEnabled = false;
        saveLocalLimitButton.IsEnabled = false;

        historyButton = Button("加载备份历史", "WebDavV2LoadBackups", "SettingsSecondaryButtonStyle", LoadHistory);
        downloadButton = Button("下载并校验", "WebDavV2Download", "SettingsSecondaryButtonStyle", Download);

        lookupButton = Button("按操作 ID 回查", "WebDavV2Lookup", "SettingsSecondaryButtonStyle", Lookup);
        acknowledgeButton = Button("确认未找到并解除等待", "WebDavV2DismissMissing", "SettingsDangerButtonStyle", Acknowledge);
        acknowledgeButton.Visibility = Visibility.Collapsed;
        lastAppliedButton = Button("填入最近操作", "WebDavV2LastApplied", "SettingsGhostButtonStyle", () =>
        {
            if (lastApplied is { } id) operationId.Text = id.ToString("D");
            return Task.CompletedTask;
        });
        undoButton = Button("撤销最近本机提交", "WebDavV2Undo", "SettingsDangerButtonStyle", Undo);

        previewWarningBanner = UiTheme.SettingsWarningBanner(previewWarningText);
        previewWarningBanner.Visibility = Visibility.Collapsed;
        previewContainer = BuildPreviewCard();
        previewContainer.Visibility = Visibility.Collapsed;

        // Wire events before initial Paint.
        foreach (var field in new[] { url, account, path }) field.TextChanged += (_, _) => DraftChanged();
        foreach (var field in new[] { password, passphrase }) field.PasswordChanged += (_, _) => DraftChanged();
        enabled.Toggled += (_, _) =>
        {
            if (painting) return;
            DraftChanged();
        };
        clearPassword.Checked += (_, _) => DraftChanged();
        clearPassword.Unchecked += (_, _) => DraftChanged();

        AddOptions(actions,
        [
            ("join", "首次接入 · 合并两端"),
            ("sync", "立即同步"),
            ("create_backup", "创建加密备份"),
            ("restore_merge", "合并恢复指定下载"),
            ("restore_replace_scope", "覆盖恢复所选范围")
        ]);
        actions.SelectionChanged += (_, _) => Invalidate();

        foreach (var box in scopes)
        {
            box.Checked += (_, _) =>
            {
                if (painting) return;
                UpdateScopeHeader();
                Invalidate();
            };
            box.Unchecked += (_, _) =>
            {
                if (painting) return;
                UpdateScopeHeader();
                Invalidate();
            };
        }

        localVersions.SelectionChanged += (_, _) =>
        {
            if (plannedVersion != null) Invalidate();
            var version = (localVersions.SelectedItem as ComboBoxItem)?.Tag as DatasetLocalVersion;
            localScope.Text = version == null ? "" : "包含范围：" + string.Join("、", version.Scope.Select(DatasetModel.Kind));
            localScope.Visibility = version == null ? Visibility.Collapsed : Visibility.Visible;
            mergeLocalButton.IsEnabled = replaceLocalButton.IsEnabled = version != null;
        };
        localLimit.TextChanged += (_, _) => UpdateLocalLimitButtonState();

        backups.SelectionChanged += (_, _) =>
        {
            if (backups.SelectedItem is ComboBoxItem { Tag: string id }) sourceId.Text = id;
        };
        downloadId.TextChanged += (_, _) => Invalidate();

        operationId.TextChanged += (_, _) =>
        {
            if (!Guid.TryParse(operationId.Text, out Guid id) || id != missingOperation) missingOperation = null;
            Paint();
        };
        confirmUndo.Checked += (_, _) => Paint();
        confirmUndo.Unchecked += (_, _) => Paint();
        consent.Checked += (_, _) => Paint();
        consent.Unchecked += (_, _) => Paint();

        // Assemble the 5 sections.
        root.Children.Add(BuildStatusSection());
        root.Children.Add(BuildConfigSection());
        root.Children.Add(BuildSyncSection());
        root.Children.Add(BuildBackupSection());
        root.Children.Add(BuildOperationsSection());

        UpdateScopeHeader();
        Paint();
    }

    internal Task LoadAsync(bool preserveDraft) => Run(() => Read(preserveDraft));

    internal Task RefreshStatusIfIdleAsync()
    {
        if (busy || Dirty || !loaded || !Current || config?.Ready != true) return Task.CompletedTask;
        return Run(() => ReadStatus(showStatus: true));
    }

    internal void SetAutoBackupNotice(string? text)
    {
        pendingAutoNotice = text;
        autoNoticeBlock.Text = text ?? "";
        AutomationProperties.SetHelpText(autoNoticeBlock, autoNoticeBlock.Text);
        autoNoticeBlock.Visibility = route.Local && !string.IsNullOrWhiteSpace(text)
            ? Visibility.Visible
            : Visibility.Collapsed;
    }

    internal void SetAutoBackupAttention(bool needsDeletionReview, int conflictCount)
    {
        if (autoNeedsDeletionReview == needsDeletionReview && autoConflictCount == conflictCount) return;
        autoNeedsDeletionReview = needsDeletionReview;
        autoConflictCount = conflictCount;
        Paint();
    }

    internal void ShowDraftCloseWarning()
    {
        if (Dirty && !busy) status.Text = "请先保存 V2 设置或放弃草稿。";
    }

    internal void CancelAndDispose()
    {
        if (disposed) return;
        disposed = true;
        try { lifetime.Cancel(); } catch { }
        lifetime.Dispose();
    }

    private UIElement BuildAutoAttentionBannerContent()
    {
        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.Children.Add(autoAttentionText);
        autoAttentionButton.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(autoAttentionButton, 1);
        grid.Children.Add(autoAttentionButton);
        return grid;
    }

    private UIElement BuildPendingBannerContent()
    {
        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        pendingText.VerticalAlignment = VerticalAlignment.Center;
        grid.Children.Add(pendingText);
        pendingLookupButton.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(pendingLookupButton, 1);
        grid.Children.Add(pendingLookupButton);
        return grid;
    }

    private StackPanel BuildStatusSection()
    {
        var section = new StackPanel();
        section.Children.Add(UiTheme.SettingsSectionTitle("同步状态"));

        var header = new Grid { ColumnSpacing = 10 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var badgeIcon = new Border
        {
            Width = 24,
            Height = 24,
            CornerRadius = new CornerRadius(6),
            Background = Views.HexToBrushConverter.Parse("#0284C7"),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new FontIcon
            {
                Glyph = "\uE895",
                FontSize = 12,
                Foreground = new SolidColorBrush(Microsoft.UI.Colors.White),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            }
        };
        AutomationProperties.SetAccessibilityView(badgeIcon, Microsoft.UI.Xaml.Automation.Peers.AccessibilityView.Raw);
        header.Children.Add(badgeIcon);

        var titleRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        titleRow.Children.Add(new TextBlock
        {
            Text = "WebDAV V2",
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = UiTheme.Text1Brush,
            VerticalAlignment = VerticalAlignment.Center
        });
        titleRow.Children.Add(statusBadge);
        Grid.SetColumn(titleRow, 1);
        header.Children.Add(titleRow);

        refreshButton.VerticalAlignment = VerticalAlignment.Center;
        Grid.SetColumn(refreshButton, 2);
        header.Children.Add(refreshButton);

        var headerBorder = ApplyStyle(new Border { Child = header }, "SettingsCardHeaderStyle");
        var body = new StackPanel { Padding = new Thickness(16, 12, 16, 14), Spacing = 8 };
        body.Children.Add(saved);
        body.Children.Add(status);
        body.Children.Add(autoNoticeBlock);
        body.Children.Add(pendingBanner);

        var cardStack = new StackPanel();
        cardStack.Children.Add(headerBorder);
        cardStack.Children.Add(busyBar);
        cardStack.Children.Add(body);
        section.Children.Add(ApplyStyle(new Border { Child = cardStack }, "SettingsGroupCardStyle"));
        return section;
    }

    private StackPanel BuildConfigSection()
    {
        var section = new StackPanel();
        section.Children.Add(UiTheme.SettingsSectionTitle("服务器与口令"));

        if (!route.Local)
        {
            var notice = Text("配置与口令请在该服务本机保存。", "WebDavV2RemoteConfigNotice", 12.5);
            notice.Foreground = UiTheme.Text2Brush;
            section.Children.Add(ApplyStyle(new Border { Child = new StackPanel { Padding = new Thickness(16, 13, 16, 13), Children = { notice } } }, "SettingsGroupCardStyle"));
            return section;
        }

        var passwordStack = new StackPanel { Spacing = 6 };
        passwordStack.Children.Add(password);
        passwordStack.Children.Add(clearPassword);

        var passphraseHelp = Text("其他设备完成口令轮换后，可保存新同步口令继续接入。主动轮换使用专用 V2 轮换入口。", "WebDavV2PassphraseHelp", 11.5);
        passphraseHelp.Foreground = UiTheme.Text3Brush;

        var actionRow = new Grid { ColumnSpacing = 12 };
        actionRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        actionRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        actionRow.Children.Add(draftHint);

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        buttons.Children.Add(discardButton);
        buttons.Children.Add(saveButton);
        Grid.SetColumn(buttons, 1);
        actionRow.Children.Add(buttons);

        var footerStack = new StackPanel { Spacing = 8 };
        footerStack.Children.Add(passphraseHelp);
        footerStack.Children.Add(actionRow);
        var footer = ApplyStyle(new Border { Child = footerStack }, "SettingsCardFooterStyle");

        var cardStack = new StackPanel();
        cardStack.Children.Add(UiTheme.SettingsRow("启用 WebDAV V2", "开启后可使用端到端加密同步、版本备份与自动同步。", enabled));
        cardStack.Children.Add(UiTheme.SettingsDivider());
        cardStack.Children.Add(FormRow("服务器 URL", null, url));
        cardStack.Children.Add(UiTheme.SettingsDivider());
        cardStack.Children.Add(FormRow("账号", null, account));
        cardStack.Children.Add(UiTheme.SettingsDivider());
        cardStack.Children.Add(FormRow("V2 同步头路径", null, path));
        cardStack.Children.Add(UiTheme.SettingsDivider());
        cardStack.Children.Add(FormRow("WebDAV 密码", passwordSubLabel, passwordStack));
        cardStack.Children.Add(UiTheme.SettingsDivider());
        cardStack.Children.Add(FormRow("同步加密口令", passphraseSubLabel, passphrase));
        cardStack.Children.Add(footer);

        section.Children.Add(ApplyStyle(new Border { Child = cardStack }, "SettingsGroupCardStyle"));
        return section;
    }

    private StackPanel BuildSyncSection()
    {
        var section = new StackPanel { Spacing = 10 };
        section.Children.Add(UiTheme.SettingsSectionTitle("同步与自动同步"));

        var actionGrid = new Grid { Padding = new Thickness(16, 13, 16, 13), ColumnSpacing = 10 };
        actionGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        actionGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        actions.VerticalAlignment = VerticalAlignment.Center;
        actionGrid.Children.Add(actions);
        var actionButtons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Center };
        actionButtons.Children.Add(planButton);
        actionButtons.Children.Add(syncNowButton);
        Grid.SetColumn(actionButtons, 1);
        actionGrid.Children.Add(actionButtons);

        var cardStack = new StackPanel();
        cardStack.Children.Add(actionGrid);
        cardStack.Children.Add(readinessHint);
        cardStack.Children.Add(previewContainer);

        if (automatic != null)
        {
            cardStack.Children.Add(UiTheme.SettingsDivider());
            var autoRow = new Grid { Padding = new Thickness(16, 13, 16, 13), ColumnSpacing = 14 };
            autoRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            autoRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var autoCopy = new StackPanel { Spacing = 4, VerticalAlignment = VerticalAlignment.Center };
            var autoTitleLine = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            autoTitleLine.Children.Add(new TextBlock
            {
                Text = "本机自动同步",
                FontSize = 13.5,
                FontWeight = FontWeights.Medium,
                Foreground = UiTheme.Text1Brush,
                VerticalAlignment = VerticalAlignment.Center
            });
            autoTitleLine.Children.Add(autoBadge);
            autoCopy.Children.Add(autoTitleLine);
            autoCopy.Children.Add(autoText);
            autoCopy.Children.Add(autoAttentionBanner);
            autoCopy.Children.Add(consent);
            autoRow.Children.Add(autoCopy);

            autoButton.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(autoButton, 1);
            autoRow.Children.Add(autoButton);
            cardStack.Children.Add(autoRow);
        }

        section.Children.Add(ApplyStyle(new Border { Child = cardStack }, "SettingsGroupCardStyle"));

        // Uniform 3-column scope grid inside SettingsExpanderStyle.
        var scopeGrid = new Grid { ColumnSpacing = 12, RowSpacing = 4 };
        for (int col = 0; col < 3; col++)
            scopeGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        int rows = (scopes.Length + 2) / 3;
        for (int row = 0; row < rows; row++)
            scopeGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        for (int i = 0; i < scopes.Length; i++)
        {
            Grid.SetRow(scopes[i], i / 3);
            Grid.SetColumn(scopes[i], i % 3);
            scopeGrid.Children.Add(scopes[i]);
        }

        var scopeButtons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        scopeButtons.Children.Add(scopeDefaultButton);
        scopeButtons.Children.Add(scopeAllButton);

        var scopeBody = new StackPanel { Spacing = 10, Padding = new Thickness(4, 2, 4, 2) };
        scopeBody.Children.Add(scopeGrid);
        scopeBody.Children.Add(scopeButtons);
        scopeExpander.Content = scopeBody;
        section.Children.Add(scopeExpander);

        return section;
    }

    private Border BuildPreviewCard()
    {
        var header = new Grid { ColumnSpacing = 8 };
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        header.Children.Add(new TextBlock
        {
            Text = "差异预览",
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = UiTheme.Text1Brush,
            VerticalAlignment = VerticalAlignment.Center
        });
        var expiryBadge = ApplyStyle(new Border { Child = previewExpiry, VerticalAlignment = VerticalAlignment.Center }, "SettingsBadgeStyle");
        Grid.SetColumn(expiryBadge, 1);
        header.Children.Add(expiryBadge);

        var statsScroll = new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollMode = ScrollMode.Disabled,
            Content = previewStats
        };

        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, HorizontalAlignment = HorizontalAlignment.Right };
        buttons.Children.Add(cancelPreviewButton);
        buttons.Children.Add(applyButton);

        var body = new StackPanel { Spacing = 10, Padding = new Thickness(14, 12, 14, 12) };
        body.Children.Add(header);
        body.Children.Add(statsScroll);
        body.Children.Add(planText);
        body.Children.Add(previewWarningBanner);
        body.Children.Add(choices);
        body.Children.Add(buttons);

        var card = new Border
        {
            Margin = new Thickness(16, 0, 16, 14),
            Background = UiTheme.SharedBrush("SettingsInsetSurfaceBrush", UiTheme.CurrentPalette.SettingsInsetSurface),
            BorderBrush = UiTheme.SharedBrush("SettingsCardBorderBrush", UiTheme.CurrentPalette.SettingsCardBorder),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(9),
            Child = body
        };
        return card;
    }

    private StackPanel BuildBackupSection()
    {
        var section = new StackPanel { Spacing = 10 };
        section.Children.Add(UiTheme.SettingsSectionTitle("备份与恢复"));

        if (route.Local)
        {
            var localHelp = Text("同步有变更时先在本机备份。恢复取当前勾选范围与备份范围的交集，确认后暂停自动同步，云端不变。", "WebDavV2LocalHelp", 12);
            localHelp.Foreground = UiTheme.Text2Brush;

            var versionRow = GridWithTrailing(localVersions, loadLocalButton, 8);
            var localActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            localActions.Children.Add(mergeLocalButton);
            localActions.Children.Add(replaceLocalButton);

            localLimit.Width = 96;
            var limitRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            limitRow.Children.Add(new TextBlock
            {
                Text = "保留份数（1–100）",
                FontSize = 12.5,
                Foreground = UiTheme.Text2Brush,
                VerticalAlignment = VerticalAlignment.Center
            });
            limitRow.Children.Add(localLimit);
            limitRow.Children.Add(saveLocalLimitButton);

            var localBody = new StackPanel { Spacing = 10, Padding = new Thickness(4, 2, 4, 2) };
            localBody.Children.Add(localHelp);
            localBody.Children.Add(versionRow);
            localBody.Children.Add(localScope);
            localBody.Children.Add(localActions);
            localBody.Children.Add(new Border
            {
                Height = 1,
                Background = UiTheme.SharedBrush("SettingsDividerBrush", UiTheme.CurrentPalette.SettingsDivider),
                Margin = new Thickness(0, 2, 0, 2)
            });
            localBody.Children.Add(limitRow);
            localSection.Content = localBody;
            section.Children.Add(localSection);
        }

        var historyRow = GridWithTrailing(backups, historyButton, 8);
        var sourceRow = GridWithTrailing(sourceId, downloadButton, 8);
        var downloadWrap = new StackPanel { Spacing = 4 };
        downloadWrap.Children.Add(new TextBlock
        {
            Text = "已校验下载 ID",
            FontSize = 12,
            Foreground = UiTheme.Text2Brush
        });
        downloadWrap.Children.Add(downloadId);

        var historyBody = new StackPanel { Spacing = 10, Padding = new Thickness(4, 2, 4, 2) };
        historyBody.Children.Add(historyRow);
        historyBody.Children.Add(sourceRow);
        historyBody.Children.Add(downloadText);
        historyBody.Children.Add(downloadWrap);
        historyExpander.Content = historyBody;
        section.Children.Add(historyExpander);

        return section;
    }

    private StackPanel BuildOperationsSection()
    {
        var section = new StackPanel();
        section.Children.Add(UiTheme.SettingsSectionTitle("高级"));

        var idRow = GridWithTrailing(operationId, lastAppliedButton, 8);
        var lookupRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        lookupRow.Children.Add(lookupButton);
        lookupRow.Children.Add(acknowledgeButton);

        var undoWrap = new StackPanel { Spacing = 8 };
        undoWrap.Children.Add(confirmUndo);
        undoWrap.Children.Add(undoButton);

        var opsBody = new StackPanel { Spacing = 10, Padding = new Thickness(4, 2, 4, 2) };
        opsBody.Children.Add(idRow);
        opsBody.Children.Add(lookupRow);
        opsBody.Children.Add(new Border
        {
            Height = 1,
            Background = UiTheme.SharedBrush("SettingsDividerBrush", UiTheme.CurrentPalette.SettingsDivider),
            Margin = new Thickness(0, 2, 0, 2)
        });
        opsBody.Children.Add(undoWrap);
        operationsExpander.Content = opsBody;
        section.Children.Add(operationsExpander);
        return section;
    }

    private static Grid FormRow(string title, TextBlock? subtitle, UIElement control)
    {
        var grid = new Grid { Padding = new Thickness(16, 10, 16, 10), ColumnSpacing = 14 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(124) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var labelStack = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        labelStack.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 13,
            FontWeight = FontWeights.Medium,
            Foreground = UiTheme.Text1Brush,
            TextWrapping = TextWrapping.Wrap
        });
        if (subtitle != null) labelStack.Children.Add(subtitle);
        grid.Children.Add(labelStack);

        if (control is FrameworkElement fe)
        {
            fe.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(fe, 1);
            grid.Children.Add(fe);
        }
        return grid;
    }

    private static Grid GridWithTrailing(FrameworkElement primary, FrameworkElement trailing, double spacing)
    {
        var grid = new Grid { ColumnSpacing = spacing };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        primary.VerticalAlignment = VerticalAlignment.Center;
        trailing.VerticalAlignment = VerticalAlignment.Center;
        grid.Children.Add(primary);
        Grid.SetColumn(trailing, 1);
        grid.Children.Add(trailing);
        return grid;
    }

    private bool Current => !disposed && !lifetime.IsCancellationRequested && current();
    private DatasetSettings Draft => new(enabled.IsOn, url.Text, account.Text, path.Text,
        Empty(password.Password), Empty(passphrase.Password), clearPassword.IsChecked == true, false);
    private bool Dirty => route.Local && Draft != shown;
    private string[] Scope => scopes.Where(box => box.IsChecked == true).Select(box => (string)box.Tag).ToArray();
    private CancellationToken Token => lifetime.Token;

    private static string? Empty(string value) => value.Length == 0 ? null : value;
    private static TextBox Input(string placeholder, string id) => Id(ApplyStyle(new TextBox { PlaceholderText = placeholder }, "SettingsTextInputStyle"), id);
    private static TextBox MonoInput(string placeholder, string id) => Id(ApplyStyle(new TextBox { PlaceholderText = placeholder }, "SettingsMonoInputStyle"), id);
    private static TextBlock Text(string label, string id, double size = 12.5) => Id(new TextBlock
    {
        Text = label,
        FontSize = size,
        LineHeight = Math.Round(size * 1.45),
        TextWrapping = TextWrapping.Wrap,
        IsTextSelectionEnabled = true
    }, id);
    private static T Id<T>(T element, string id) where T : UIElement { AutomationProperties.SetAutomationId(element, id); return element; }
    private static T ApplyStyle<T>(T element, string styleKey) where T : FrameworkElement
    {
        if (Application.Current?.Resources.TryGetValue(styleKey, out var resource) == true && resource is Style style)
            element.Style = style;
        return element;
    }
    private static void AddOptions(ComboBox combo, (string Value, string Label)[] options)
    {
        foreach (var (value, label) in options)
            combo.Items.Add(Id(new ComboBoxItem { Content = label, Tag = value }, "WebDavV2Option-" + value));
        combo.SelectedIndex = 0;
    }
    private static string Value(ComboBox combo) => (string)((ComboBoxItem)combo.SelectedItem).Tag;
    private Button Button(string label, string id, string styleKey, Func<Task> action)
    {
        var button = Id(ApplyStyle(new Button { Content = label }, styleKey), id);
        button.Click += async (_, _) => await Run(action);
        return button;
    }

    private void ApplyScopePreset(string[] preset)
    {
        var set = preset.ToHashSet(StringComparer.Ordinal);
        painting = true;
        try
        {
            foreach (var box in scopes) box.IsChecked = set.Contains((string)box.Tag);
        }
        finally { painting = false; }
        UpdateScopeHeader();
        Invalidate();
    }

    private void UpdateScopeHeader()
    {
        int selected = scopes.Count(box => box.IsChecked == true);
        scopeExpander.Header = $"同步范围（已选 {selected} / {scopes.Length} 项）";
    }

    private void UpdateLocalLimitButtonState()
    {
        saveLocalLimitButton.IsEnabled = int.TryParse(localLimit.Text, out int n) && n is >= 1 and <= 100 &&
            (loadedLocalLimit == null || n != loadedLocalLimit);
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
            if (pending != null)
            {
                if (operationId.Text != pending.OperationId.ToString("D"))
                    operationId.Text = pending.OperationId.ToString("D");
                operationsExpander.IsExpanded = true;
            }
        }
        catch (Exception error) { readFailure = DatasetModel.Error(error); }
    }

    private void DraftChanged()
    {
        if (painting) return;
        Invalidate();
        if (Dirty) status.Text = "V2 设置有未保存的修改。请先保存或放弃修改。";
    }

    private void Invalidate()
    {
        plan = null;
        plannedVersion = null;
        if (painting || !loaded)
        {
            previewContainer.Visibility = Visibility.Collapsed;
            return;
        }
        decisions.Clear();
        choices.Children.Clear();
        previewStats.Children.Clear();
        planText.Text = "";
        previewExpiry.Text = "";
        previewWarningText.Text = "";
        previewWarningBanner.Visibility = Visibility.Collapsed;
        previewContainer.Visibility = Visibility.Collapsed;
        confirmUndo.IsChecked = false;
        consent.IsChecked = false;
        Paint();
    }

    private readonly List<(Guid Id, ComboBox Combo)> decisions = [];

    private void Paint()
    {
        if (saveButton == null || applyButton == null || autoButton == null) return;
        bool available = loaded && !busy && Current;
        bool ready = available && config?.Ready == true && !Dirty;
        bool canWrite = ready && pending == null && readFailure == null;

        busyBar.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
        refreshButton.IsEnabled = !busy && Current;
        saveButton.IsEnabled = available && route.Local && Dirty && readFailure == null &&
            (pending == null || config?.CanRejoin(route, pending, Draft) == true);
        discardButton.IsEnabled = !busy && route.Local && Dirty;
        discardButton.Visibility = route.Local && Dirty ? Visibility.Visible : Visibility.Collapsed;
        draftHint.Visibility = route.Local && Dirty ? Visibility.Visible : Visibility.Collapsed;
        readinessHint.Visibility = loaded && config?.Ready != true && !Dirty ? Visibility.Visible : Visibility.Collapsed;

        bool showClearPassword = config?.PasswordConfigured == true || clearPassword.IsChecked == true;
        clearPassword.Visibility = showClearPassword ? Visibility.Visible : Visibility.Collapsed;
        passwordSubLabel.Text = config?.PasswordConfigured == true ? "已保存，留空保留" : "可选";
        password.PlaceholderText = config?.PasswordConfigured == true ? "已保存，留空保留" : "可选";
        passphraseSubLabel.Text = config?.SyncPasswordConfigured == true ? "已保存，留空保留" : "必填，用于端到端加密";
        passphrase.PlaceholderText = config?.SyncPasswordConfigured == true ? "已保存，留空保留" : "必填，用于端到端加密";

        pendingText.Text = pending == null ? "" : $"操作 {pending.OperationId} 的结果待回查。请在原目标打开操作回查。"
            + (route.Local && !pending.Undo ? "如其他设备已轮换口令，仅填写新同步口令并保存，验证后会回查原操作。" : "");
        pendingBanner.Visibility = pending == null ? Visibility.Collapsed : Visibility.Visible;
        pendingLookupButton.IsEnabled = ready && pending != null && readFailure == null;

        syncNowButton.IsEnabled = canWrite;
        planButton.IsEnabled = canWrite;
        applyButton.IsEnabled = canWrite && plan != null;
        ApplyStyle(applyButton, plan?.Operation == "restore_replace_scope" ? "SettingsDangerButtonStyle" : "SettingsPrimaryButtonStyle");
        previewContainer.Visibility = plan != null ? Visibility.Visible : Visibility.Collapsed;

        localSection.IsEnabled = canWrite;
        historyButton.IsEnabled = ready;
        downloadButton.IsEnabled = ready;
        lookupButton.IsEnabled = ready && Guid.TryParse(operationId.Text, out _) && readFailure == null;
        acknowledgeButton.Visibility = missingOperation.HasValue ? Visibility.Visible : Visibility.Collapsed;
        acknowledgeButton.IsEnabled = ready && pending != null;
        undoButton.IsEnabled = canWrite && confirmUndo.IsChecked == true && Guid.TryParse(operationId.Text, out _);
        lastAppliedButton.IsEnabled = canWrite && lastApplied.HasValue;
        scopeDefaultButton.IsEnabled = !busy && Current;
        scopeAllButton.IsEnabled = !busy && Current;
        UpdateLocalLimitButtonState();
        if (readFailure != null) status.Text = readFailure;

        UpdateStatusBadge();
        SetAutoBackupNotice(pendingAutoNotice);

        if (automatic == null) return;
        try
        {
            var preference = automatic.Read();
            bool active = preference.Dataset.HasValue && preference.Scheduled;
            autoButton.Content = active ? "关闭本机自动同步" : "启用本机 V2 自动同步";
            ApplyStyle(autoButton, active ? "SettingsSecondaryButtonStyle" : "SettingsPrimaryButtonStyle");
            autoButton.IsEnabled = available && (active || (canWrite && consent.IsChecked == true &&
                health is { DatasetId: { } dataset, VerifiedCommitId: not null } &&
                ScopeConfirmed(config!.ExpectedTarget, dataset, Scope, preference) &&
                !preference.Scheduled && preference.Pause != AutoBackupPause.OutcomeUnknown));
            consent.Visibility = active ? Visibility.Collapsed : Visibility.Visible;

            if (autoNeedsDeletionReview)
            {
                autoAttentionText.Text = "计划包含删除，自动同步已暂停。请预览并确认后自动恢复。";
                autoAttentionButton.Content = "预览删除变更";
                AutomationProperties.SetAutomationId(autoAttentionButton, "WebDavV2ReviewDeletion");
                autoAttentionButton.IsEnabled = canWrite;
                autoAttentionBanner.Visibility = Visibility.Visible;
            }
            else if (autoConflictCount > 0)
            {
                autoAttentionText.Text = $"检测到 {autoConflictCount} 项同步冲突，请预览并选择处理方式。";
                autoAttentionButton.Content = "处理冲突";
                AutomationProperties.SetAutomationId(autoAttentionButton, "WebDavV2ReviewConflicts");
                autoAttentionButton.IsEnabled = canWrite;
                autoAttentionBanner.Visibility = Visibility.Visible;
            }
            else
            {
                autoAttentionBanner.Visibility = Visibility.Collapsed;
            }

            if (active && autoNeedsDeletionReview)
            {
                autoBadgeText.Text = "待确认";
                autoBadgeText.Foreground = UiTheme.RiskMediumBrush;
                autoText.Text = "自动同步已因删除变更暂停。预览并确认后恢复。";
            }
            else if (active)
            {
                autoBadgeText.Text = "已开启";
                autoBadgeText.Foreground = UiTheme.RiskLowBrush;
                autoText.Text = "V2 自动同步已启用。启动、合并本机更改后及每十分钟检查。";
            }
            else if (preference.Pause == AutoBackupPause.TargetChanged)
            {
                autoBadgeText.Text = "已暂停";
                autoBadgeText.Foreground = UiTheme.RiskMediumBrush;
                autoText.Text = "请预览并确认当前目标和范围，再启用自动同步。";
            }
            else if (preference.Pause == AutoBackupPause.OutcomeUnknown)
            {
                autoBadgeText.Text = "待核对";
                autoBadgeText.Foreground = UiTheme.RiskMediumBrush;
                autoText.Text = "存在结果未知的操作，自动同步已暂停。请先回查原操作。";
            }
            else
            {
                autoBadgeText.Text = "已关闭";
                autoBadgeText.Foreground = UiTheme.Text3Brush;
                bool confirmedNow = config?.Ready == true &&
                    health is { DatasetId: { } ds, VerifiedCommitId: not null } &&
                    ScopeConfirmed(config.ExpectedTarget, ds, Scope, preference);
                autoText.Text = confirmedNow
                    ? "请勾选下方同意选项后启用自动同步。"
                    : "请先完成一次「立即同步」或确认同步预览，再启用自动同步。";
            }
        }
        catch (Exception error)
        {
            autoButton.IsEnabled = false;
            autoBadgeText.Text = "异常";
            autoBadgeText.Foreground = UiTheme.RiskHighBrush;
            autoText.Text = DatasetModel.Error(error);
        }
    }

    private void UpdateStatusBadge()
    {
        if (busy)
        {
            statusBadgeText.Text = "处理中…";
            statusBadgeText.Foreground = UiTheme.ActionBrush;
            return;
        }
        if (pending != null)
        {
            statusBadgeText.Text = "待回查";
            statusBadgeText.Foreground = UiTheme.RiskMediumBrush;
            return;
        }
        if (config?.ExpectedTarget == null)
        {
            statusBadgeText.Text = "尚未配置";
            statusBadgeText.Foreground = UiTheme.Text3Brush;
            return;
        }
        if (!config.ExpectedTarget.Enabled)
        {
            statusBadgeText.Text = "已停用";
            statusBadgeText.Foreground = UiTheme.Text3Brush;
            return;
        }
        if (!config.SyncPasswordConfigured)
        {
            statusBadgeText.Text = "待填口令";
            statusBadgeText.Foreground = UiTheme.RiskMediumBrush;
            return;
        }
        if (health == null)
        {
            statusBadgeText.Text = "已配置";
            statusBadgeText.Foreground = UiTheme.Text2Brush;
            return;
        }
        statusBadgeText.Text = DatasetModel.Health(health.State);
        statusBadgeText.Foreground = health.State switch
        {
            "in_sync" => UiTheme.RiskLowBrush,
            "conflict" or "target_changed" or "outcome_unknown" or "needs_credentials" or "locked" or "partial" => UiTheme.RiskMediumBrush,
            "recovery_required" or "unsupported" => UiTheme.RiskHighBrush,
            _ => UiTheme.ActionBrush
        };
    }

    private void Fill(DatasetConfig? next)
    {
        if (config?.ExpectedTarget != next?.ExpectedTarget)
        {
            localVersions.Items.Clear();
            localLimit.Text = "";
            loadedLocalLimit = null;
        }
        config = next;
        var target = next?.ExpectedTarget;
        shown = new(target?.Enabled ?? false, target?.Url ?? "", target?.Username ?? "",
            target?.RemotePath ?? "dataset-v2/default/head.a2ssh-v2", null, null, false, false);
        painting = true;
        try
        {
            enabled.IsOn = shown.Enabled;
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
            downloadText.Visibility = Visibility.Collapsed;
            download = null;
            backups.Items.Clear();
            Invalidate();
        }
        bool initial = !loaded;
        loaded = true;
        await ReadStatus();
        if (initial && health is { SyncEffect: not null } or { VerifiedCommitId: not null })
            actions.SelectedIndex = 1;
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
            Url = proposed.Url.Trim(),
            Username = proposed.Username.Trim(),
            RemotePath = proposed.RemotePath.Trim()
        }, Token);
        if (proposed.SyncPassword != null || latest?.ExpectedTarget != persisted.ExpectedTarget)
        {
            if (lease?.Read().Dataset.HasValue == true)
            {
                lease.Save(AutoBackupPreference.Off);
                onAutoBackupChanged?.Invoke();
            }
            confirmedSync = null;
        }
        if (!Current) return;
        var observed = await client.DatasetConfigView(route, Token);
        if (!Current || observed != persisted) throw new DaemonInstanceChangedException();
        if (Draft == proposed) Fill(persisted);
        else config = persisted;
        download = null;
        downloadId.Text = downloadText.Text = "";
        downloadText.Visibility = Visibility.Collapsed;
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
        loadedLocalLimit = list.Limit;
        localLimit.Text = list.Limit.ToString();
        UpdateLocalLimitButtonState();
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
        var request = new DatasetDownloadRequest(target, BackupId: ParseId(id, "备份"));
        var result = await client.DownloadDataset(route, request, Token);
        if (await FreshTarget() != target) throw new DaemonInstanceChangedException();
        download = result;
        downloadId.Text = result.DownloadId.ToString("D");
        downloadText.Text = $"已验证下载 {result.DownloadId} · {result.Objects} 个对象 · 待补录 {result.NeedsCredentials}。";
        downloadText.Visibility = Visibility.Visible;
        if (Value(actions) is not ("restore_merge" or "restore_replace_scope")) actions.SelectedIndex = 3;
        status.Text = "下载完成。请选择恢复方式并生成预览。";
    }

    private async Task SyncNow()
    {
        Invalidate();
        var target = await FreshTarget();
        bool alreadyJoined = health is { SyncEffect: not null } or { VerifiedCommitId: not null };
        string operation = alreadyJoined ? "sync" : "join";
        string[] selected = Scope;
        var request = new DatasetPlanRequest(operation, target, selected, alreadyJoined ? health?.DatasetId : null);
        var result = await client.PlanDataset(route, request, Token);
        if (!Current || Dirty || !selected.SequenceEqual(Scope)) return;

        if (!result.Changes.HasChanges && result.Changes.Conflicts == 0 &&
            result.Changes.NeedsCredentials == 0 && result.Changes.NeedsConfirmation == 0)
        {
            status.Text = "已是最新，无需同步。";
            await ReadStatus(showStatus: false);
            return;
        }

        if (alreadyJoined && result.Changes.Deletions == 0 && result.Conflicts.Length == 0 &&
            result.Changes.NeedsCredentials == 0 && result.Changes.NeedsConfirmation == 0)
        {
            var apply = result.Confirm(Guid.NewGuid(), [], DateTimeOffset.UtcNow);
            operationId.Text = apply.OperationId.ToString("D");
            DatasetReceipt receipt;
            using (var lease = automatic?.Lock())
            {
                receipt = await journal.Apply(client, route, target, apply, Token);
            }
            if (!Current) return;
            if (receipt.Status is "completed" or "partial")
            {
                confirmedSync = result;
                onAutoBackupReviewed?.Invoke();
            }
            await ShowReceipt(receipt);
            return;
        }

        painting = true;
        try { actions.SelectedIndex = alreadyJoined ? 1 : 0; }
        finally { painting = false; }
        RenderPlan(result, null, selected, null);
        status.Text = alreadyJoined
            ? "检测到冲突、删除或待补录项，请核对后应用。"
            : "首次接入请核对差异后确认应用。";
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

        RenderPlan(result, localPoint, scope, id);
        status.Text = "请核对目标、范围和差异后应用。";
    }

    private void RenderPlan(DatasetPlan result, DatasetLocalVersion? localPoint, string[] scope, Guid? id)
    {
        string operation = result.Operation;
        plan = result;
        plannedVersion = localPoint;
        previewExpiry.Text = $"有效至 {result.ExpiresAt.ToLocalTime():T}";

        previewStats.Children.Clear();
        AddStatPill("接收", result.Changes.Received, false, false);
        AddStatPill("发布", result.Changes.Published, false, false);
        AddStatPill("合并", result.Changes.Merged, false, false);
        AddStatPill("相同", result.Changes.Unchanged, false, false);
        AddStatPill("冲突", result.Changes.Conflicts, result.Changes.Conflicts > 0, false);
        AddStatPill("待补录", result.Changes.NeedsCredentials, result.Changes.NeedsCredentials > 0, false);
        AddStatPill("拟删除", result.Changes.Deletions, false, result.Changes.Deletions > 0);

        planText.Text = (localPoint == null ? "" : $"本机版本 · {localPoint.Display}\n") +
            $"范围：{string.Join("、", scope.Select(DatasetModel.Kind))}\n{result.Changes.Display}\n" +
            $"有效至 {result.ExpiresAt.ToLocalTime():T}" +
            (id.HasValue && localPoint == null ? $"\n下载 ID：{id}" : "") +
            (result.Changes.NeedsCredentials > 0 ? "\n请在所选服务的连接或密钥管理补录凭据，再生成新计划。" : "");

        if (operation == "restore_replace_scope")
        {
            previewWarningText.Text = "覆盖恢复会替换所选范围，本机缺失于备份的条目可能被删除。确认后自动同步将暂停。";
            previewWarningBanner.Visibility = Visibility.Visible;
        }
        else if (result.Changes.Deletions > 0)
        {
            previewWarningText.Text = $"本次计划包含 {result.Changes.Deletions} 项拟删除变更，请核对后再确认应用。";
            previewWarningBanner.Visibility = Visibility.Visible;
        }
        else
        {
            previewWarningBanner.Visibility = Visibility.Collapsed;
        }

        choices.Children.Clear();
        decisions.Clear();
        foreach (var conflict in result.Conflicts)
        {
            string relation = string.Join("、", conflict.Dependencies.Select(item => $"{DatasetModel.Kind(item.Kind)} {item.Id}"));
            var title = Text($"{DatasetModel.Kind(conflict.Object.Kind)} · {conflict.Label} · {DatasetModel.Reason(conflict.Reason)}" +
                (relation.Length == 0 ? "" : $"\n依赖：{relation}"), "WebDavV2Conflict-" + conflict.ConflictId, 12);
            title.Foreground = UiTheme.Text1Brush;
            var selection = Id(new ComboBox { Header = "处理方式", HorizontalAlignment = HorizontalAlignment.Stretch }, "WebDavV2Decision-" + conflict.ConflictId);
            selection.Items.Add(new ComboBoxItem { Content = "暂缓" });
            if (scope.Contains(conflict.Object.Kind) && conflict.Dependencies.All(item => scope.Contains(item.Kind)))
                foreach (var choice in conflict.Decisions.Where(item => item.Type is "keep_local" or "use_remote" or "keep_both" or "associate"))
                    selection.Items.Add(new ComboBoxItem
                    {
                        Content = id.HasValue && choice.Type == "use_remote" ? "使用备份版本" : DatasetModel.Choice(choice),
                        Tag = choice
                    });
            selection.SelectedIndex = 0;
            decisions.Add((conflict.ConflictId, selection));
            var conflictStack = new StackPanel { Spacing = 6 };
            conflictStack.Children.Add(title);
            conflictStack.Children.Add(selection);
            choices.Children.Add(UiTheme.SettingsMonoBox(conflictStack));
        }

        previewContainer.Visibility = Visibility.Visible;
    }

    private void AddStatPill(string label, int count, bool warn, bool danger)
    {
        var text = new TextBlock
        {
            Text = $"{label} {count}",
            FontSize = 11.5,
            FontWeight = (warn || danger) ? FontWeights.SemiBold : FontWeights.Normal,
            Foreground = danger ? UiTheme.RiskHighBrush : warn ? UiTheme.RiskMediumBrush : UiTheme.Text2Brush
        };
        var pill = ApplyStyle(new Border { Child = text }, "SettingsBadgeStyle");
        if (danger)
        {
            pill.Background = UiTheme.RiskHighBgBrush;
            pill.BorderBrush = UiTheme.RiskHighBorderBrush;
        }
        else if (warn)
        {
            pill.Background = UiTheme.RiskMediumBgBrush;
            pill.BorderBrush = UiTheme.RiskMediumBorderBrush;
        }
        previewStats.Children.Add(pill);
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
            if ((localRestore || selected.Operation == "restore_replace_scope") && lease?.Read().Dataset.HasValue == true)
            {
                lease.Save(AutoBackupPreference.Off);
                onAutoBackupChanged?.Invoke();
            }
            receipt = await journal.Apply(client, route, target, apply, Token);
        }
        if (!Current) return;
        if (selected.Operation is "join" or "sync" && receipt.Status is "completed" or "partial")
        {
            confirmedSync = selected;
            onAutoBackupReviewed?.Invoke();
        }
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
                lease.Save(preference with { Pause = AutoBackupPause.TargetChanged });
                onAutoBackupChanged?.Invoke();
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
            onAutoBackupChanged?.Invoke();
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
        onAutoBackupChanged?.Invoke();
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
