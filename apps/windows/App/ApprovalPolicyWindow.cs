using System;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed class ApprovalPolicyWindow : Window
{
    private static readonly string?[] RiskValues = [null, "low", "medium", "high", "blocked"];
    private readonly MainWindow owner;
    private readonly ApprovalPolicyDraft draft = new();
    private readonly CancellationTokenSource lifetime = new();
    private readonly DispatcherTimer clock = new() { Interval = TimeSpan.FromMilliseconds(750) };
    private CancellationTokenSource? previewRead;
    private DaemonClient? lastSource;
    private DaemonClient? initialAttemptedSource;
    private ApprovalPolicyTarget? onlineTarget;
    private bool busy, writing, closed, allowClose, painting, validTtl = true, showPreview, focusPreview, needsRefresh, ownerReady;
    private ContentDialog? prompt;
    private int selected = -1;

    private readonly Grid root = Id(new Grid { Padding = new Thickness(16), RowSpacing = 8 }, "Window");
    private readonly TextBlock status = Label("Status");
    private readonly TextBlock sourceInfo = Label("Source");
    private readonly TextBlock validation = Label("Validation");
    private readonly ListView rules = Id(new ListView(), "Rules", "按匹配优先顺序排列的审批策略");
    private readonly Grid editor = new() { ColumnSpacing = 14, RowSpacing = 8 };
    private readonly Grid preview = new() { RowSpacing = 10, Visibility = Visibility.Collapsed };
    private readonly StackPanel fields = new() { Spacing = 8 };
    private readonly TextBox name = Box("Name", "策略名称");
    private readonly TextBox host = Box("Host", "主机别名 · 每行一个", multiline: true);
    private readonly TextBox tags = Box("Tags", "主机标签 · 每行一个", multiline: true);
    private readonly TextBox command = Box("Command", "命令模式 · 支持 * 和 ?");
    private readonly TextBox timeout = Box("Timeout", "审批有效期 · 秒（留空使用默认）");
    private readonly ComboBox risk = Id(new ComboBox { Header = "最低风险", ItemsSource = RiskValues.Select(ApprovalPolicyDraft.RiskTitle).ToArray() },
        "Risk", "最低风险");
    private readonly CheckBox enabled = Id(new CheckBox { Content = "启用策略" }, "Enabled");
    private readonly CheckBox requiresApproval = Id(new CheckBox { Content = "需要审批" }, "RequiresApproval");
    private readonly ComboBox hostPicker = Id(new ComboBox { PlaceholderText = "选择目录主机" }, "HostPicker", "选择目录主机以加入规则");
    private readonly Button includeHost = Button("加入主机条件", "IncludeHost");
    private readonly Button add = Button("新增", "Add");
    private readonly Button delete = Button("删除", "Delete");
    private readonly Button up = Button("上移", "MoveUp");
    private readonly Button down = Button("下移", "MoveDown");
    private readonly Button save = Button("查看变更并保存…", "Save");
    private readonly Button refresh = Button("刷新", "Refresh");
    private readonly Button discard = Button("放弃草稿并读取…", "Discard");
    private readonly Button editorTab = Button("策略规则", "EditorTab");
    private readonly Button previewTab = Button("匹配预览", "PreviewTab");
    private readonly ComboBox previewHost = Id(new ComboBox { Header = "测试主机", PlaceholderText = "选择已配置的主机" },
        "PreviewHost", "测试主机");
    private readonly TextBox previewCommand = Box("PreviewCommand", "测试命令", multiline: true);
    private readonly Button previewRun = Button("预览匹配", "PreviewRun");
    private readonly TextBlock previewTags = Label("PreviewTags");
    private readonly TextBlock previewResult = Label("PreviewResult");
    private readonly TextBlock external = Label("External");

    internal bool HasDraft => draft.Dirty || !validTtl;
    internal bool HasUnconfirmedWrite => writing || draft.Unconfirmed != null;
    private bool CanEdit => !busy && prompt == null && owner.CanStartApprovalPolicyOperation &&
        draft.Baseline is { } baseline && onlineTarget == baseline.Target && draft.Unconfirmed == null;
    private string SourceFile => draft.Baseline?.Document.Source ?? "";
    private string? DraftError => validTtl ? ApprovalPolicyDraft.ValidationError(draft.Rules, SourceFile)
        : "审批有效期必须为当前文件格式可保存的正整数秒数。";

    internal ApprovalPolicyWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "审批策略 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(area.Width, 1060), Math.Min(area.Height, 760)));

        Row(root, 0, Bar(editorTab, previewTab, refresh, discard));
        Row(root, 1, UiTheme.SourceDetails(sourceInfo));
        UiTheme.CompactInfo(status, 2);
        UiTheme.CompactInfo(validation, 2);
        root.SizeChanged += (_, args) =>
        {
            bool compact = args.NewSize.Height < 570;
            root.Padding = new Thickness(compact ? 9 : 16);
            root.RowSpacing = compact ? 4 : 8;
            editor.RowSpacing = compact ? 4 : 8;
            editor.ColumnSpacing = args.NewSize.Width < 750 ? 8 : 14;
            editor.ColumnDefinitions[0].Width = new GridLength(Math.Clamp(args.NewSize.Width * .29, 158, 255));
        };
        Row(root, 2, status);
        Row(root, 3, validation);
        var body = new Grid();
        body.Children.Add(editor);
        body.Children.Add(preview);
        Row(root, 4, body, flexible: true);
        external.Visibility = Visibility.Collapsed;
        var externalScroll = new ScrollViewer { Content = external, MaxHeight = 120, Visibility = Visibility.Collapsed };
        external.RegisterPropertyChangedCallback(UIElement.VisibilityProperty,
            (_, _) => externalScroll.Visibility = external.Visibility);
        Row(root, 5, externalScroll);
        Row(root, 6, save);
        BuildEditor();
        BuildPreview();
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [save, previewRun], quiet: [refresh, up, down], danger: [delete, discard]);
        UiTheme.ToolStatus(status, sourceInfo);
        UiTheme.ToolLists(rules);

        editorTab.Click += (_, _) => SwitchView(false);
        previewTab.Click += (_, _) => SwitchView(true);
        refresh.Click += async (_, _) => await Refresh(reconnect: true);
        discard.Click += async (_, _) => await Discard();
        save.Click += async (_, _) => await Save();
        add.Click += (_, _) => AddRule();
        delete.Click += (_, _) => DeleteRule();
        up.Click += (_, _) => Move(-1);
        down.Click += (_, _) => Move(1);
        includeHost.Click += (_, _) =>
        {
            if (hostPicker.SelectedItem is string alias && !Lines(host.Text).Contains(alias))
                host.Text = string.Join("\n", Lines(host.Text).Append(alias));
        };
        hostPicker.SelectionChanged += (_, _) => PaintActions();
        rules.SelectionChanged += (_, _) =>
        {
            if (painting) return;
            if (!validTtl)
            {
                painting = true;
                rules.SelectedIndex = selected;
                painting = false;
                return;
            }
            selected = rules.SelectedIndex;
            LoadSelected();
        };
        foreach (var box in new[] { name, host, tags, command, timeout })
            box.TextChanged += (_, _) => UpdateRule();
        foreach (var check in new[] { enabled, requiresApproval })
        {
            check.Checked += (_, _) => UpdateRule();
            check.Unchecked += (_, _) => UpdateRule();
        }
        risk.SelectionChanged += (_, _) => UpdateRule();
        previewHost.SelectionChanged += (_, _) => InvalidatePreview();
        previewCommand.TextChanged += (_, _) => InvalidatePreview();
        previewRun.Click += async (_, _) => await RunPreview();

        clock.Tick += (_, _) => CheckOwner();
        root.Loaded += async (_, _) =>
        {
            if (closed || clock.IsEnabled) return;
            clock.Start();
            await Refresh();
        };
        AppWindow.Closing += async (_, args) =>
        {
            if (allowClose || (!busy && prompt == null && !HasDraft && !HasUnconfirmedWrite)) return;
            args.Cancel = true;
            if (busy || prompt != null) return;
            if (await Confirm("关闭审批策略？",
                (HasDraft ? "未保存的草稿会丢失。" : "") +
                (HasUnconfirmedWrite ? "写入结果仍待确认，重新打开窗口可读取服务端策略。" : ""),
                "确认关闭", "继续编辑"))
                ForceClose();
        };
        Closed += (_, _) =>
        {
            closed = true;
            clock.Stop();
            lifetime.Cancel();
            lifetime.Dispose();
        };
        PaintActions();
    }

    private void BuildEditor()
    {
        editor.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(255), MinWidth = 155 });
        editor.ColumnDefinitions.Add(new ColumnDefinition());
        var order = Label("Order", "按列表顺序检查启用的规则，首条匹配生效。");
        Grid.SetColumnSpan(order, 2);
        Row(editor, 0, order);
        Row(editor, 1, rules, flexible: true);
        foreach (var button in new[] { add, delete, up, down })
        {
            button.Padding = new Thickness(6, 3, 6, 3);
            button.MinWidth = 0;
        }
        up.Content = "↑";
        down.Content = "↓";
        ToolTipService.SetToolTip(up, "上移策略");
        ToolTipService.SetToolTip(down, "下移策略");
        AutomationProperties.SetName(up, "上移策略");
        AutomationProperties.SetName(down, "下移策略");
        Row(editor, 2, Bar(add, delete, up, down));
        fields.Children.Add(name);
        fields.Children.Add(Bar(enabled, requiresApproval));
        fields.Children.Add(host);
        fields.Children.Add(Bar(hostPicker, includeHost));
        fields.Children.Add(tags);
        fields.Children.Add(risk);
        fields.Children.Add(command);
        fields.Children.Add(timeout);
        var fieldScroll = Id(new ScrollViewer
        {
            Content = fields, VerticalScrollBarVisibility = ScrollBarVisibility.Auto
        }, "EditorScroll", "策略字段");
        Grid.SetColumn(fieldScroll, 1);
        Grid.SetRow(fieldScroll, 1);
        Grid.SetRowSpan(fieldScroll, 2);
        editor.Children.Add(fieldScroll);
    }

    private void BuildPreview()
    {
        Row(preview, 0, Label("PreviewHelp", "用当前草稿测试已配置的主机和命令。匹配使用服务端主机标签与风险设置。"));
        Row(preview, 1, previewHost);
        Row(preview, 2, previewCommand);
        Row(preview, 3, previewRun);
        var result = new StackPanel { Spacing = 6, Children = { previewResult, previewTags } };
        Row(preview, 4, new ScrollViewer { Content = result }, flexible: true);
    }

    internal void Open(bool usePreview)
    {
        Activate();
        SwitchView(usePreview);
    }

    internal void ForceClose()
    {
        if (closed) return;
        allowClose = true;
        prompt?.Hide();
        Close();
    }

    private void SwitchView(bool usePreview)
    {
        showPreview = usePreview;
        focusPreview = usePreview;
        editor.Visibility = usePreview ? Visibility.Collapsed : Visibility.Visible;
        preview.Visibility = usePreview ? Visibility.Visible : Visibility.Collapsed;
        if (!usePreview) InvalidatePreview();
        PaintActions();
    }

    private void CheckOwner()
    {
        var source = owner.ApprovalPolicySource;
        bool ready = owner.CanStartApprovalPolicyOperation;
        if (source != lastSource)
        {
            lastSource = source;
            onlineTarget = null;
            string message = source == null ? "daemon 离线。请刷新重新读取。" : "服务连接已变化。请刷新核对策略。";
            SetStatus((HasUnconfirmedWrite ? "策略写入结果待确认 · " : "") + message);
            InvalidatePreview();
        }
        else if (ready != ownerReady) PaintActions();
        ownerReady = ready;
        // The sidebar is reachable before startup discovery completes. Only a window with no
        // baseline may attach on discovery; retain any already-bound document for explicit review.
        if (ready && !busy && source != null && draft.Baseline == null && source != initialAttemptedSource)
            _ = Refresh();
    }

    private async Task Refresh(bool discardDraft = false, bool reconnect = false)
    {
        if (closed || busy || !owner.CanStartApprovalPolicyOperation) return;
        using var timer = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        timer.CancelAfter(TimeSpan.FromSeconds(25));
        busy = true;
        onlineTarget = null;
        InvalidatePreview();
        SetStatus("正在读取审批策略…");
        try
        {
            var source = owner.ApprovalPolicySource;
            if (source == null && reconnect)
            {
                await owner.RediscoverApprovalPolicyService();
                source = owner.ApprovalPolicySource;
            }
            if (source == null) { SetStatus("daemon 离线。请刷新重新读取。"); return; }
            lastSource = source;
            initialAttemptedSource = source;
            ApprovalPolicyRead current;
            try { current = await source.ReadApprovalPolicies(timer.Token); }
            catch (DaemonInstanceChangedException) when (reconnect && !closed)
            {
                await owner.RediscoverApprovalPolicyService();
                source = owner.ApprovalPolicySource ?? throw new DaemonInstanceChangedException();
                lastSource = source;
                initialAttemptedSource = source;
                current = await source.ReadApprovalPolicies(timer.Token);
            }
            if (!IsCurrentSource(source)) return;
            var outcome = discardDraft ? ApprovalPolicyReadOutcome.Loaded : draft.Observe(current, !validTtl);
            if (discardDraft) draft.Adopt(current);
            if (outcome is ApprovalPolicyReadOutcome.Loaded or ApprovalPolicyReadOutcome.WriteObserved)
            {
                validTtl = true;
                RefreshRows(draft.Rules.Count == 0 ? -1 : 0);
            }
            needsRefresh = false;
            onlineTarget = current.Target;
            SetStatus(outcome switch
            {
                ApprovalPolicyReadOutcome.Loaded => "已读取服务端审批策略。",
                ApprovalPolicyReadOutcome.WriteObserved => "已重新读取策略，当前内容与提交的草稿一致。",
                ApprovalPolicyReadOutcome.InstanceChanged => "服务实例已变化。草稿仍保留，请核对当前服务。",
                ApprovalPolicyReadOutcome.Conflict => "服务端策略已变化。草稿仍保留，可核对下方当前规则。",
                _ => "已核对原版本，草稿仍保留。"
            });
            if (draft.Baseline?.Target != current.Target)
            {
                PublishHosts([], preserveSelection: false);
                return;
            }
            try
            {
                var profiles = await source.ReadApprovalPolicyHosts(current.Target, timer.Token);
                if (IsCurrentSource(source)) PublishHosts(profiles, preserveSelection: !discardDraft);
            }
            catch (DaemonInstanceChangedException) { throw; }
            catch (ApprovalPolicyUnsupportedException) { throw; }
            catch (Exception)
            {
                if (IsCurrentSource(source))
                {
                    PublishHosts([], preserveSelection: false);
                    SetStatus(status.Text + " 主机目录读取失败，请刷新后预览。");
                }
            }
        }
        catch (Exception error)
        {
            if (!closed)
            {
                onlineTarget = null;
                PaintReadError(error);
            }
        }
        finally
        {
            busy = false;
            if (!closed) { CheckOwner(); PaintActions(); }
        }
    }

    private void PublishHosts(HostEntry[] profiles, bool preserveSelection)
    {
        var lastHost = preserveSelection ? previewHost.SelectedItem as string : null;
        string[] aliases = profiles.Select(profile => profile.Name).ToArray();
        hostPicker.ItemsSource = aliases;
        previewHost.ItemsSource = aliases;
        previewHost.SelectedIndex = lastHost == null ? -1 : Array.IndexOf(aliases, lastHost);
    }

    private async Task Discard()
    {
        if (busy || prompt != null) return;
        if (await Confirm("放弃审批策略草稿？", HasUnconfirmedWrite
            ? "将读取并采用当前服务端规则。写入结果仍以服务端为准。"
            : "读取成功后，当前草稿将被服务端规则替换。", "放弃并读取", "继续编辑"))
            await Refresh(discardDraft: true, reconnect: true);
    }

    private async Task Save()
    {
        if (!CanEdit || DraftError != null || needsRefresh || onlineTarget == null ||
            owner.ApprovalPolicySource is not { } source || draft.Plan(onlineTarget) is not { } plan) return;
        string content = $"来源：{plan.Baseline.Document.Source} · PID {source.Pid}\n" +
            $"原版本：{plan.Edit.Revision}\n\n{plan.Summary}";
        if (!await Confirm("保存审批策略变更？", content, "确认保存", "取消", "SaveSummary") ||
            !IsCurrentSource(source) || !owner.CanStartApprovalPolicyOperation || onlineTarget != plan.Baseline.Target)
            return;
        busy = true;
        InvalidatePreview();
        SetStatus("正在核对服务实例和策略版本…");
        try
        {
            var current = await source.ReadApprovalPolicies(lifetime.Token, plan.Baseline.Target);
            if (!IsCurrentSource(source)) return;
            if (!ApprovalPolicyDraft.SameVersion(plan.Baseline, current))
            {
                SetObserved(draft.Observe(current), pending: false);
                return;
            }
            if (!owner.CanStartApprovalPolicyOperation)
            {
                SetStatus("正在确认退出，草稿仍保留。");
                return;
            }

            writing = true;
            SetStatus("正在保存并回读审批策略…");
            ApprovalPolicyDocument receipt;
            try { receipt = await source.WriteApprovalPolicies(plan.Baseline.Target, plan.Edit, lifetime.Token); }
            catch (DaemonApiException error) when (error.StatusCode == HttpStatusCode.Conflict)
            {
                needsRefresh = true;
                if (error.Code == "approval_instance_changed") throw new DaemonInstanceChangedException();
                if (IsCurrentSource(source))
                {
                    SetStatus("服务端策略已变化。草稿仍保留，请刷新核对。");
                    await Reconcile(source, plan, pending: false);
                }
                return;
            }
            catch (ManagementResultUnknownException)
            {
                draft.MarkUnconfirmed(plan);
                if (IsCurrentSource(source)) await Reconcile(source, plan, pending: true);
                return;
            }

            // A positive receipt still needs a fresh document. Failed verification remains unknown.
            draft.MarkUnconfirmed(plan);
            if (!IsCurrentSource(source)) return;
            var fresh = await source.ReadApprovalPolicies(lifetime.Token, plan.Baseline.Target);
            if (!IsCurrentSource(source)) return;
            if (fresh.Document.Revision == receipt.Revision && plan.ObservedIn(fresh))
            {
                draft.Adopt(fresh);
                RefreshRows(Math.Min(selected, draft.Rules.Count - 1));
                SetStatus("策略已保存，并已从服务重新读取。");
            }
            else SetObserved(draft.Observe(fresh), pending: true);
        }
        catch (Exception error)
        {
            if (!closed)
            {
                onlineTarget = null;
                PaintReadError(error);
            }
        }
        finally
        {
            busy = writing = false;
            if (!closed) { CheckOwner(); PaintActions(); }
        }
    }

    private async Task Reconcile(DaemonClient source, ApprovalPolicyPlan plan, bool pending)
    {
        if (pending) SetStatus("策略写入结果待确认，正在只读核对…");
        var fresh = await source.ReadApprovalPolicies(lifetime.Token, plan.Baseline.Target);
        if (!IsCurrentSource(source)) return;
        SetObserved(draft.Observe(fresh), pending);
    }

    private void SetObserved(ApprovalPolicyReadOutcome outcome, bool pending)
    {
        if (outcome == ApprovalPolicyReadOutcome.WriteObserved) RefreshRows(Math.Min(selected, draft.Rules.Count - 1));
        SetStatus(outcome switch
        {
            ApprovalPolicyReadOutcome.WriteObserved => "已重新读取策略，当前内容与提交的草稿一致。",
            ApprovalPolicyReadOutcome.SameVersion => "服务仍返回原版本，草稿仍保留。请核对后再次确认保存。",
            ApprovalPolicyReadOutcome.InstanceChanged => "服务实例已变化。草稿仍保留，请刷新核对。",
            _ => pending ? "当前版本与提交草稿不同。保存结果待确认，请核对服务端规则。"
                : "服务端策略已变化。草稿仍保留，可核对下方当前规则。"
        });
    }

    private async Task RunPreview()
    {
        if (!previewRun.IsEnabled || onlineTarget is not { } target ||
            owner.ApprovalPolicySource is not { } source || previewHost.SelectedItem is not string alias) return;
        using var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        var check = new ApprovalPolicyCheck(alias, previewCommand.Text, draft.Rules.ToArray());
        previewRead = request;
        SetLabel(previewResult, "正在读取匹配结果…");
        PaintActions();
        try
        {
            var result = await source.PreviewApprovalPolicies(target, check, request.Token);
            if (IsCurrentSource(source) && previewRead == request && onlineTarget == target)
            {
                SetLabel(previewResult, ApprovalPolicyDraft.FormatMatch(result));
                SetLabel(previewTags, "服务端标签：" + (result.Tags.Length == 0 ? "无" : string.Join(", ", result.Tags)));
            }
        }
        catch (Exception error)
        {
            if (IsCurrentSource(source) && previewRead == request)
            {
                if (error is DaemonInstanceChangedException or ApprovalPolicyUnsupportedException ||
                    error is DaemonApiException { Code: "approval_instance_changed" })
                {
                    onlineTarget = null;
                    SetStatus("服务实例或能力已变化。请刷新核对策略。");
                }
                SetLabel(previewResult, $"预览失败 · {SharedCoreModel.ErrorText(error)}");
            }
        }
        finally
        {
            if (previewRead == request) previewRead = null;
            if (!closed) PaintActions();
        }
    }

    private void InvalidatePreview()
    {
        var pending = previewRead;
        previewRead = null;
        pending?.Cancel();
        SetLabel(previewResult, "");
        SetLabel(previewTags, "");
        if (!closed) PaintActions();
    }

    private bool IsCurrentSource(DaemonClient source) => !closed && owner.ApprovalPolicySource == source;

    private void PaintReadError(Exception error)
    {
        string reason = error is DaemonInstanceChangedException
            ? "服务实例已变化，请刷新核对。"
            : SharedCoreModel.ErrorText(error);
        SetStatus(draft.Unconfirmed != null ? "策略写入结果待确认 · " + reason
            : $"策略暂不可用 · {reason}" + (HasDraft ? " 草稿仍保留。" : ""));
    }

    private void AddRule()
    {
        if (!CanEdit || !validTtl) return;
        draft.Rules.Add(new(null, true, new("", [], [], null, null, true, null)));
        RefreshRows(draft.Rules.Count - 1);
        name.Focus(FocusState.Programmatic);
        InvalidatePreview();
    }

    private void DeleteRule()
    {
        if (!CanEdit || !validTtl || selected < 0) return;
        draft.Rules.RemoveAt(selected);
        RefreshRows(Math.Min(selected, draft.Rules.Count - 1));
        InvalidatePreview();
    }

    private void Move(int offset)
    {
        int next = selected + offset;
        if (!CanEdit || !validTtl || selected < 0 || next < 0 || next >= draft.Rules.Count) return;
        (draft.Rules[selected], draft.Rules[next]) = (draft.Rules[next], draft.Rules[selected]);
        RefreshRows(next);
        InvalidatePreview();
    }

    private void RefreshRows(int index)
    {
        painting = true;
        var rows = draft.Rules.Select((rule, i) => new ListViewItem { Content = RuleLabel(i, rule) }).ToArray();
        for (int i = 0; i < rows.Length; i++)
        {
            AutomationProperties.SetAutomationId(rows[i], $"ApprovalPoliciesRule{i}");
            AutomationProperties.SetName(rows[i], (string)rows[i].Content);
        }
        rules.ItemsSource = rows;
        rules.SelectedIndex = selected = index;
        painting = false;
        LoadSelected();
    }

    private static string RuleLabel(int index, ApprovalPolicyRule rule) =>
        $"{index + 1}. {(string.IsNullOrWhiteSpace(rule.Policy.Name) ? "未命名策略" : rule.Policy.Name)}" +
        (rule.Enabled ? "" : " · 已停用");

    private void LoadSelected()
    {
        painting = true;
        if (selected >= 0)
        {
            var rule = draft.Rules[selected];
            name.Text = rule.Policy.Name;
            host.Text = string.Join("\n", rule.Policy.Hosts);
            tags.Text = string.Join("\n", rule.Policy.Tags);
            command.Text = rule.Policy.CommandPattern ?? "";
            timeout.Text = rule.Policy.TtlSecs?.ToString(CultureInfo.InvariantCulture) ?? "";
            risk.SelectedIndex = Array.IndexOf(RiskValues, rule.Policy.MinRisk);
            enabled.IsChecked = rule.Enabled;
            requiresApproval.IsChecked = rule.Policy.RequiresApproval;
            hostPicker.SelectedIndex = -1;
        }
        painting = false;
        PaintActions();
    }

    private void UpdateRule()
    {
        if (painting || closed || !CanEdit || selected < 0) return;
        var previous = draft.Rules[selected];
        var policy = previous.Policy;
        validTtl = ApprovalPolicyDraft.ParseTtl(timeout.Text, SourceFile, out var seconds);
        string? nextPattern = command.Text.Length == 0 && policy.CommandPattern != "" ? null : command.Text;
        var next = previous with
        {
            Enabled = enabled.IsChecked == true,
            Policy = new(name.Text, EditedLines(host.Text, policy.Hosts), EditedLines(tags.Text, policy.Tags),
                risk.SelectedIndex < 0 ? policy.MinRisk : RiskValues[risk.SelectedIndex], nextPattern,
                requiresApproval.IsChecked == true, validTtl ? seconds : policy.TtlSecs)
        };
        if (next.SameFields(previous))
        {
            if (!validTtl) InvalidatePreview();
            else PaintActions();
            return;
        }
        draft.Rules[selected] = next;
        var row = (ListViewItem)rules.Items[selected];
        row.Content = RuleLabel(selected, next);
        AutomationProperties.SetName(row, (string)row.Content);
        InvalidatePreview();
    }

    private static string[] EditedLines(string text, string[] original) =>
        text.ReplaceLineEndings("\n") == string.Join("\n", original) ? original : Lines(text);

    private static string[] Lines(string text) =>
        text.Split(['\r', '\n'], StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);

    private void PaintActions()
    {
        bool edit = CanEdit;
        fields.Visibility = selected < 0 ? Visibility.Collapsed : Visibility.Visible;
        foreach (var box in fields.Children.OfType<TextBox>()) box.IsReadOnly = !edit;
        foreach (var control in new Control[] { enabled, requiresApproval, risk }) control.IsEnabled = edit;
        hostPicker.IsEnabled = edit;
        includeHost.IsEnabled = edit && hostPicker.SelectedIndex >= 0;
        rules.IsEnabled = !busy && prompt == null;
        add.IsEnabled = edit && validTtl;
        delete.IsEnabled = edit && validTtl && selected >= 0;
        up.IsEnabled = delete.IsEnabled && selected > 0;
        down.IsEnabled = delete.IsEnabled && selected < draft.Rules.Count - 1;
        refresh.IsEnabled = !busy && prompt == null;
        discard.IsEnabled = refresh.IsEnabled && (HasDraft || HasUnconfirmedWrite);
        editorTab.IsEnabled = showPreview && prompt == null;
        previewTab.IsEnabled = !showPreview && prompt == null;
        previewHost.IsEnabled = edit;
        previewCommand.IsEnabled = edit;
        var error = DraftError;
        save.Visibility = showPreview ? Visibility.Collapsed : Visibility.Visible;
        save.IsEnabled = edit && error == null && !needsRefresh && draft.Dirty && draft.External == null;
        previewRun.IsEnabled = showPreview && edit && error == null && previewRead == null &&
            previewHost.SelectedIndex >= 0 && !string.IsNullOrWhiteSpace(previewCommand.Text);
        SetLabel(validation, error ?? (HasDraft ? "草稿有未保存的修改。" : ""));
        var current = draft.Baseline;
        SetLabel(sourceInfo, current == null ? "策略依规则匹配。审批姿态可在主窗口审批侧栏调整。"
            : $"{SourceFile} · 版本 {current.Document.Revision[..Math.Min(current.Document.Revision.Length, 12)]} · 服务 {current.Target.Instance:D}");
        external.Visibility = draft.External == null ? Visibility.Collapsed : Visibility.Visible;
        if (draft.External is { } other)
            SetLabel(external, $"当前服务端：{other.Document.Source} · {other.Document.Revision}\n" +
                (other.Document.Rules.Length == 0 ? "无策略" : string.Join("\n", other.Document.Rules.Select((row, index) =>
                    $"{RuleLabel(index, row)} · {ApprovalPolicyDraft.Describe(row.Policy)}"))));
        if (focusPreview && showPreview && previewCommand.IsEnabled && root.XamlRoot != null)
        {
            focusPreview = false;
            previewCommand.Focus(FocusState.Programmatic);
        }
    }

    private async Task<bool> Confirm(string title, string content, string primary, string cancel, string id = "ConfirmSummary")
    {
        if (closed || prompt != null || root.XamlRoot == null) return false;
        prompt = new ContentDialog
        {
            XamlRoot = root.XamlRoot, Title = title, PrimaryButtonText = primary, CloseButtonText = cancel,
            DefaultButton = ContentDialogButton.Close,
            Content = new ScrollViewer { Content = Label(id, content), MaxHeight = 350 }
        };
        PaintActions();
        try { return await prompt.ShowThemedAsync() == ContentDialogResult.Primary; }
        catch (Exception error)
        {
            if (!closed && !allowClose) SetStatus("无法显示确认对话框 · " + SharedCoreModel.ErrorText(error));
            return false;
        }
        finally
        {
            prompt = null;
            if (!closed) PaintActions();
        }
    }

    private void SetStatus(string text)
    {
        if (closed) return;
        SetLabel(status, text);
        PaintActions();
    }

    private static T Id<T>(T element, string id, string? accessibleName = null) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, "ApprovalPolicies" + id);
        if (accessibleName != null) AutomationProperties.SetName(element, accessibleName);
        return element;
    }

    private static TextBlock Label(string id, string text = "")
    {
        var label = Id(new TextBlock { TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true }, id);
        SetLabel(label, text);
        return label;
    }

    private static void SetLabel(TextBlock label, string text)
    {
        label.Text = text;
        AutomationProperties.SetName(label, text);
    }

    private static TextBox Box(string id, string header, bool multiline = false) =>
        Id(new TextBox { Header = header, AcceptsReturn = multiline, MaxHeight = multiline ? 104 : double.PositiveInfinity },
            id, header);

    private static Button Button(string label, string id) => Id(new Button { Content = label }, id);

    private static ActionRow Bar(params UIElement[] controls) => ActionRow.Create(controls);

    private static void Row(Grid grid, int number, FrameworkElement child, bool flexible = false)
    {
        grid.RowDefinitions.Add(new RowDefinition { Height = flexible ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        Grid.SetRow(child, number);
        grid.Children.Add(child);
    }
}
