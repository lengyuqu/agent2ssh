using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Windows.Graphics;

namespace Agent2SSHNative;

internal sealed partial class LocalEnvironmentEditorWindow : Window
{
    private readonly MainWindow owner;
    private readonly CancellationTokenSource lifetime = new();
    private readonly Grid root = new() { Padding = new Thickness(16), RowSpacing = 8 };
    private readonly TextBlock emptyHint = new()
    {
        HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
        Foreground = UiTheme.Text2Brush, TextWrapping = TextWrapping.Wrap, FontSize = 14,
        Margin = new Thickness(16), Visibility = Visibility.Collapsed
    };
    private readonly Grid body = new() { ColumnSpacing = 12 };
    private readonly StackPanel rows = new() { Spacing = 4 };
    private readonly StackPanel form = new() { Spacing = 8 };
    private readonly StackPanel variables = Id(new StackPanel { Spacing = 6 }, "Variables");
    private readonly Button add = MakeButton("新增环境", "Add");
    private readonly Button refresh = MakeButton("刷新", "Refresh");
    private readonly Button reload = MakeButton("放弃草稿并重新读取…", "Reload");
    private readonly Button addVariable = MakeButton("添加变量", "AddVariable");
    private readonly Button save = MakeButton("预览并保存…", "Save");
    private readonly Button delete = MakeButton("删除…", "Delete");
    private readonly Button close = MakeButton("关闭", "Close");
    private readonly TextBlock status = MakeText("Status");
    private readonly TextBlock path = MakeText("Path");
    private readonly TextBlock validation = MakeText("Validation");
    private readonly TextBox id = Field("环境 ID", "Id");
    private readonly TextBox description = Field("描述", "Description");
    private readonly ComboBox shell = Id(new ComboBox { Header = "基底 Shell" }, "Base");
    private readonly TextBox distro = Field("WSL 发行版（可选）", "Distro");
    private readonly TextBox cwd = Field("工作目录（可选）", "WorkingDir");
    private readonly TextBox prelude = Field("单行前置命令（可选）", "Prelude");
    private readonly List<VariableRow> variableRows = [];
    private LocalEnvironmentSnapshot? snapshot;
    private LocalEnvironmentEditorProfile? profile;
    private LocalEnvironmentDefinition? original;
    private LocalEnvironmentEdit? unconfirmed;
    private bool editing, dirty, busy, painting, conflict, closed, allowClose, writing;
    private ContentDialog? prompt;

    private sealed record VariableRow(Grid Panel, TextBox Name, TextBox Value, CheckBox? Replace = null);

    internal string ExitSourceLabel => $"{SourceLabel}执行环境";
    internal bool IsRemoteSource => IsRemote;
    internal bool HasDraft => editing && dirty;
    internal bool HasUnconfirmedWrite => writing || unconfirmed != null;

    internal void RefreshOwnerState()
    {
        if (!closed) Paint();
    }

    internal LocalEnvironmentEditorWindow(MainWindow owner)
    {
        this.owner = owner;
        Title = "本机执行环境 · Agent2SSH";
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.ResizeClient(new SizeInt32(Math.Min(area.Width, 900), Math.Min(area.Height, 750)));

        var sourceBar = UiTheme.SourceBar(sources, refreshSources, registryStatus);
        AddRow(sourceBar, GridLength.Auto);
        AutomationProperties.SetName(sources, "环境来源");
        root.SizeChanged += (_, args) =>
        {
            bool compact = args.NewSize.Height < 560;
            sources.Header = compact ? null : "环境来源";
            sourceBar.Padding = compact ? new Thickness(6, 4, 6, 4) : new Thickness(12, 9, 12, 11);
            root.Padding = new Thickness(compact ? 9 : 16);
            root.RowSpacing = compact ? 4 : 8;
        };
        AddRow(Bar(add, refresh, reload), GridLength.Auto);
        AddRow(UiTheme.SourceDetails(path), GridLength.Auto);
        UiTheme.CompactInfo(status, 2);
        UiTheme.CompactInfo(validation, 2);
        AddRow(status, GridLength.Auto);
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(190) });
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        body.Children.Add(UiTheme.Card(new ScrollViewer { Content = rows }, new Thickness(8)));
        Grid.SetColumnSpan(emptyHint, 2);
        body.Children.Add(emptyHint);
        var editor = new ScrollViewer { Content = form, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Grid.SetColumn(editor, 1);
        body.Children.Add(editor);
        AddRow(body, new GridLength(1, GridUnitType.Star));
        AddRow(validation, GridLength.Auto);
        AddRow(Bar(save, delete, close), GridLength.Auto);
        foreach (var field in new[] { id, description, cwd, shell as FrameworkElement, distro, keepPrelude, prelude, addVariable, variables })
            form.Children.Add(field);
        Content = root;
        UiTheme.ApplyWindowChrome(this);
        UiTheme.ToolActions(primary: [save], quiet: [refresh, close], danger: [delete, reload]);
        UiTheme.ToolStatus(status, path);
        ShowSources();
        Paint();

        add.Click += async (_, _) => { if (await ConfirmDiscard()) StartEditing(null); };
        refresh.Click += async (_, _) => await Read();
        refreshSources.Click += async (_, _) => await ReadSources();
        sources.SelectionChanged += (_, _) =>
        {
            // Let ComboBox finish committing the item before resetting selection for
            // a draft prompt or disabling the control during the new service read.
            if (!paintingSources) sources.DispatcherQueue.TryEnqueue(async () => await ChangeSource());
        };
        keepPrelude.Checked += (_, _) => FormChanged();
        keepPrelude.Unchecked += (_, _) => FormChanged();
        reload.Click += async (_, _) =>
        {
            if (await Confirm("放弃草稿并重新读取？", $"读取{SourceLabel}的环境配置。表单中的草稿将丢弃。", "放弃并读取"))
                await Read(discard: true);
        };
        addVariable.Click += (_, _) => { AddVariable("", ""); FormChanged(); };
        save.Click += async (_, _) => await Apply(deleteEntry: false);
        delete.Click += async (_, _) => await Apply(deleteEntry: true);
        close.Click += async (_, _) => await CloseEditor();
        foreach (var box in new[] { id, description, distro, cwd, prelude }) box.TextChanged += (_, _) => FormChanged();
        shell.SelectionChanged += (_, _) => FormChanged();
        root.Loaded += async (_, _) => await Task.WhenAll(Read(), ReadSources());
        AppWindow.Closing += async (_, args) =>
        {
            if (allowClose || (!busy && prompt == null && !HasDraft && unconfirmed == null)) return;
            args.Cancel = true;
            await CloseEditor();
        };
        Closed += (_, _) =>
        {
            closed = true;
            lifetime.Cancel();
            lifetime.Dispose();
        };
    }

    internal void ForceClose()
    {
        if (closed) return;
        allowClose = true;
        prompt?.Hide();
        Close();
    }

    private async Task CloseEditor()
    {
        if (closed || busy || prompt != null) return;
        if ((HasDraft || unconfirmed != null) && !await Confirm("关闭环境编辑器？",
            $"未保存的草稿会丢失。重新打开并选择{SourceLabel}可读取当前配置。", "确认关闭", "继续编辑")) return;
        ForceClose();
    }

    private static T Id<T>(T element, string id) where T : FrameworkElement
    {
        AutomationProperties.SetAutomationId(element, "LocalEnvironmentEditor" + id);
        return element;
    }

    private static TextBlock MakeText(string id) => Id(new TextBlock { TextWrapping = TextWrapping.Wrap }, id);
    private static Button MakeButton(string text, string id) => Id(new Button { Content = text }, id);
    private static TextBox Field(string title, string id) => Id(new TextBox { Header = title }, id);

    private static ActionRow Bar(params UIElement[] controls) => ActionRow.Create(controls);

    private void AddRow(FrameworkElement item, GridLength height)
    {
        Grid.SetRow(item, root.RowDefinitions.Count);
        root.RowDefinitions.Add(new RowDefinition { Height = height });
        root.Children.Add(item);
    }

    private async Task<LocalEnvironmentEditorProfile> VerifyProfile(CancellationToken ct, bool useCurrentProfile = false)
    {
        var source = owner.LocalEnvironmentSource ?? throw new IOException("请先连接本地 daemon。");
        var current = await source.ReadLocalEnvironmentEditorProfile(ct);
        if (!ReferenceEquals(owner.LocalEnvironmentSource, source) ||
            (!useCurrentProfile && profile != null && profile != current))
            throw new LocalEnvironmentEditException("profile_changed", "本机 daemon 实例或配置目录已变化。");
        return current;
    }

    private Task Read(bool discard = false) => IsRemote ? ReadRemote(discard) : ReadLocal(discard);

    private async Task ReadLocal(bool discard)
    {
        if (closed || busy || prompt != null) return;
        busy = true;
        status.Text = "正在读取本机环境…";
        Paint();
        try
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            deadline.CancelAfter(TimeSpan.FromSeconds(30));
            var currentProfile = await VerifyProfile(deadline.Token, useCurrentProfile: discard || !HasDraft && unconfirmed == null);
            var current = await LocalEnvironmentEditorApi.Edit(currentProfile, new("snapshot"), deadline.Token);
            if (closed) return;
            if (!discard && unconfirmed is { } pending && LocalEnvironmentEditorModel.Observed(pending, current))
            {
                Adopt(currentProfile, current, pending.Definition?.Id);
                status.Text = "已回读当前配置，内容与提交的变更一致。";
                owner.RefreshExecutionEnvironments();
            }
            else if (!discard && (HasDraft || unconfirmed != null) && snapshot?.Revision != current.Revision)
            {
                conflict = true;
                status.Text = "配置已在外部修改。草稿仍保留，请核对后放弃草稿并重新读取。";
            }
            else if (!discard && unconfirmed != null)
                status.Text = "写入结果仍待确认，当前配置未显示该变更。可放弃草稿后重新读取。";
            else if (!discard && HasDraft)
            {
                conflict = false;
                status.Text = "已核对配置版本，草稿仍保留。";
            }
            else
            {
                Adopt(currentProfile, current, original?.Id);
                status.Text = $"已读取本机环境 · {current.Definitions.Length} 项";
            }
        }
        catch (Exception error)
        {
            if (closed) return;
            conflict = true;
            status.Text = $"读取本机环境失败 · {SharedCoreModel.ErrorText(error)}";
        }
        finally { busy = false; if (!closed) Paint(); }
    }

    private void Adopt(LocalEnvironmentEditorProfile currentProfile, LocalEnvironmentSnapshot current, string? selectedId)
    {
        profile = currentProfile;
        AdoptSnapshot(current, currentProfile.File, selectedId);
    }

    private void AdoptSnapshot(LocalEnvironmentSnapshot current, string file, string? selectedId)
    {
        snapshot = current;
        conflict = false;
        unconfirmed = null;
        path.Text = file;
        rows.Children.Clear();
        foreach (var item in current.Definitions)
        {
            var row = MakeButton(item.Id, "Row-" + item.Id);
            row.HorizontalAlignment = HorizontalAlignment.Stretch;
            row.Click += async (_, _) =>
            {
                if (!ReferenceEquals(item, original) && await ConfirmDiscard()) StartEditing(item);
            };
            rows.Children.Add(row);
        }
        var selected = current.Definitions.FirstOrDefault(item => item.Id == selectedId);
        if (selected != null) StartEditing(selected);
        else { editing = false; dirty = false; original = null; }
    }

    private void StartEditing(LocalEnvironmentDefinition? item)
    {
        if (closed) return;
        painting = true;
        original = item;
        editing = true;
        id.Text = item?.Id ?? "";
        description.Text = item?.Description ?? "";
        string baseName = item?.Base ?? "default";
        shell.ItemsSource = LocalEnvironmentEditorModel.Bases.Contains(baseName) ? LocalEnvironmentEditorModel.Bases
            : LocalEnvironmentEditorModel.Bases.Append(baseName).ToArray();
        shell.SelectedItem = baseName;
        distro.Text = item?.Distro ?? "";
        cwd.Text = item?.Cwd ?? "";
        cwd.Header = IsRemote ? "服务工作目录（按服务设备填写）" : "工作目录（可选）";
        prelude.Text = item?.Prelude ?? "";
        var protectedFields = RemoteFields(item);
        keepPrelude.Visibility = protectedFields?.HasPrelude == true ? Visibility.Visible : Visibility.Collapsed;
        keepPrelude.IsChecked = protectedFields?.HasPrelude == true;
        prelude.PlaceholderText = protectedFields?.HasPrelude == true ? "取消保留后，留空可移除" : "";
        variables.Children.Clear();
        variableRows.Clear();
        nextVariable = 0;
        if (item != null)
            foreach (var pair in item.Env.OrderBy(pair => pair.Key, StringComparer.Ordinal)) AddVariable(pair.Key, pair.Value);
        if (protectedFields != null)
            foreach (var name in protectedFields.EnvNames.Order(StringComparer.Ordinal)) AddVariable(name, "", isHidden: true);
        dirty = item == null;
        painting = false;
        Paint();
    }

    private int nextVariable;
    private void AddVariable(string name, string value, bool isHidden = false)
    {
        int index = nextVariable++;
        var nameBox = Field("变量名", $"VariableName{index}");
        nameBox.Text = name;
        var valueBox = Field("变量值", $"VariableValue{index}");
        valueBox.Text = value;
        valueBox.AcceptsReturn = true;
        valueBox.MaxHeight = 100;
        var remove = MakeButton("移除", $"VariableRemove{index}");
        remove.VerticalAlignment = VerticalAlignment.Bottom;
        var panel = new Grid { ColumnSpacing = 8 };
        panel.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(135) });
        panel.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        panel.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(valueBox, 1);
        Grid.SetColumn(remove, 2);
        panel.Children.Add(nameBox);
        panel.Children.Add(valueBox);
        panel.Children.Add(remove);
        CheckBox? replace = null;
        if (isHidden)
        {
            valueBox.PlaceholderText = "值存于服务设备";
            replace = Id(new CheckBox { Content = "替换隐藏值" }, $"VariableReplace{index}");
            AutomationProperties.SetHelpText(replace, $"替换变量 {name} 的隐藏值");
            panel.RowDefinitions.Add(new RowDefinition());
            panel.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            Grid.SetRow(replace, 1);
            Grid.SetColumn(replace, 1);
            panel.Children.Add(replace);
            replace.Checked += (_, _) =>
            {
                valueBox.PlaceholderText = "留空将保存为空值";
                FormChanged();
            };
            replace.Unchecked += (_, _) =>
            {
                nameBox.Text = name;
                valueBox.Text = "";
                valueBox.PlaceholderText = "值存于服务设备";
                FormChanged();
            };
        }
        var row = new VariableRow(panel, nameBox, valueBox, replace);
        variableRows.Add(row);
        variables.Children.Add(panel);
        nameBox.TextChanged += (_, _) => FormChanged();
        valueBox.TextChanged += (_, _) => FormChanged();
        remove.Click += (_, _) => { variableRows.Remove(row); variables.Children.Remove(row.Panel); FormChanged(); };
    }

    private (LocalEnvironmentDefinition? Definition, string? Error) ReadForm()
    {
        if (!editing || snapshot == null) return (null, null);
        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        var retained = RetainedNames;
        foreach (var variable in variableRows)
        {
            if (variable.Replace?.IsChecked == false) continue;
            // Preserve existing multiline values through WinUI's newline normalization.
            string key = variable.Name.Text.Trim();
            string value = variable.Value.Text;
            if (original?.Env.TryGetValue(key, out string? originalValue) == true &&
                NormalizeNewline(originalValue) == NormalizeNewline(value)) value = originalValue;
            if (!values.TryAdd(key, value) || retained.Contains(key, StringComparer.Ordinal)) return (null, $"变量名「{key}」重复。");
        }
        string baseName = shell.SelectedItem as string ?? "default";
        var definition = new LocalEnvironmentDefinition(id.Text.Trim(), Optional(description.Text, original?.Description),
            baseName == "default" && original?.Base != "default" ? null : baseName,
            baseName.Trim().Equals("wsl", StringComparison.OrdinalIgnoreCase) ? Optional(distro.Text, original?.Distro) : null,
            Optional(cwd.Text, original?.Cwd), Optional(prelude.Text, original?.Prelude), values);
        return (definition, LocalEnvironmentEditorModel.Validate(definition, original?.Id, snapshot, IsRemote, retained.Length));
    }

    private static string NormalizeNewline(string value) => value.Replace("\r\n", "\n").Replace('\r', '\n');
    private static string? Optional(string text, string? previous) =>
        previous != null && NormalizeNewline(text) == NormalizeNewline(previous) ? previous
        : string.IsNullOrWhiteSpace(text) ? null : text.Trim();

    private void FormChanged()
    {
        if (painting || closed) return;
        var (draft, error) = ReadForm();
        dirty = editing && (original == null || error != null || draft == null ||
            (IsRemote ? !BuildRemoteEdit(new("save", Definition: draft)).SameDraft(original, RemoteFields(original))
                : !LocalEnvironmentEditorModel.SameDefinition(original, draft)));
        Paint();
    }

    private void Paint()
    {
        bool idle = !busy && prompt == null;
        bool editable = idle && (!IsRemote || remoteBinding?.Trusted == true);
        bool canWrite = editable && !conflict && !HasUnconfirmedWrite && snapshot != null && owner.LocalEnvironmentSource != null;
        var (_, error) = ReadForm();
        refresh.IsEnabled = idle;
        reload.IsEnabled = idle && (conflict || HasDraft || HasUnconfirmedWrite);
        sources.IsEnabled = idle && !loadingSources;
        refreshSources.IsEnabled = sources.IsEnabled;
        add.IsEnabled = canWrite;
        foreach (var child in rows.Children.OfType<Button>())
            child.IsEnabled = IsRemote ? idle && snapshot != null && !HasUnconfirmedWrite : add.IsEnabled;
        bool hasIndex = rows.Children.Count != 0;
        body.Children[0].Visibility = hasIndex ? Visibility.Visible : Visibility.Collapsed;
        body.ColumnDefinitions[0].Width = new GridLength(hasIndex ? 168 : 0);
        body.ColumnSpacing = hasIndex ? 12 : 0;
        Grid.SetColumn(emptyHint, hasIndex ? 1 : 0);
        Grid.SetColumnSpan(emptyHint, hasIndex ? 1 : 2);
        form.Visibility = editing ? Visibility.Visible : Visibility.Collapsed;
        emptyHint.Visibility = !editing && !busy && snapshot != null ? Visibility.Visible : Visibility.Collapsed;
        emptyHint.Text = rows.Children.Count > 0 ? "从左侧选择要查看的环境" :
            canWrite ? "还没有自定义环境。选择“新增环境”开始配置。" : "当前来源没有自定义环境。";
        foreach (var field in form.Children.OfType<Control>()) field.IsEnabled = editable;
        prelude.IsEnabled = editable && keepPrelude.IsChecked != true;
        foreach (var row in variableRows)
        {
            foreach (var field in row.Panel.Children.OfType<Control>()) field.IsEnabled = editable;
            row.Name.IsEnabled = row.Value.IsEnabled = editable && row.Replace?.IsChecked != false;
        }
        distro.Visibility = (shell.SelectedItem as string)?.Trim().Equals("wsl", StringComparison.OrdinalIgnoreCase) == true
            ? Visibility.Visible : Visibility.Collapsed;
        save.IsEnabled = canWrite && HasDraft && error == null;
        delete.IsEnabled = canWrite && original != null;
        close.IsEnabled = idle;
        validation.Text = error ?? (snapshot?.Diagnostic == null ? "" : IsRemote
            ? "服务无法载入全部环境，请在服务设备上检查 environments.toml。"
            : "执行目录无法载入当前文件，请查看工作台的环境诊断。");
    }

    private async Task<bool> ConfirmDiscard() => !HasDraft ||
        await Confirm("放弃当前草稿？", "选择另一项将丢弃表单中的变更。", "放弃草稿", "继续编辑");

    private async Task<bool> Confirm(string title, string summary, string primary, string cancel = "取消")
    {
        if (closed || prompt != null || root.XamlRoot == null) return false;
        prompt = new ContentDialog
        {
            Title = title,
            XamlRoot = root.XamlRoot,
            PrimaryButtonText = primary,
            CloseButtonText = cancel,
            DefaultButton = ContentDialogButton.Close,
            Content = new ScrollViewer { MaxHeight = 320, Content = Id(new TextBlock
            {
                Text = summary, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true
            }, "Summary") }
        };
        Paint();
        try { return await prompt.ShowThemedAsync() == ContentDialogResult.Primary && !closed; }
        finally { prompt = null; if (!closed) Paint(); }
    }

    private Task Apply(bool deleteEntry) => IsRemote ? ApplyRemote(deleteEntry) : ApplyLocal(deleteEntry);

    private async Task ApplyLocal(bool deleteEntry)
    {
        if (closed || busy || conflict || unconfirmed != null || snapshot == null || profile == null) return;
        var (definition, error) = ReadForm();
        if (deleteEntry ? original == null : definition == null || error != null || !HasDraft) return;
        var request = deleteEntry ? new LocalEnvironmentEdit("delete", snapshot.Revision, Id: original!.Id)
            : new LocalEnvironmentEdit("save", snapshot.Revision, original?.Id, definition);
        string action = deleteEntry ? "删除" : original == null ? "新增" : "更新";
        string target = deleteEntry ? original!.Id : definition!.Id;
        string summary = $"{action}环境「{target}」\n{profile.File}";
        if (!deleteEntry && definition != null)
        {
            if (original != null && original.Id != definition.Id) summary += $"\n原环境 ID：{original.Id}";
            if (definition.Description is { Length: > 0 } detail) summary += $"\n描述：{detail}";
            summary += $"\n基底 Shell：{definition.Base ?? "default"}" +
                (definition.Distro == null ? "" : $" · {definition.Distro}") +
                $"\n工作目录：{definition.Cwd ?? "默认"}\n前置命令：{definition.Prelude ?? "未设置"}";
            var added = definition.Env.Keys.Where(key => original?.Env.ContainsKey(key) != true);
            var changed = definition.Env.Where(pair => original?.Env.TryGetValue(pair.Key, out var old) == true && pair.Value != old)
                .Select(pair => pair.Key);
            var removed = original?.Env.Keys.Where(key => !definition.Env.ContainsKey(key)) ?? [];
            foreach (var (label, keys) in new[] { ("新增变量", added), ("修改变量", changed), ("删除变量", removed) })
            {
                string names = string.Join("、", keys);
                if (names.Length != 0) summary += $"\n{label}：{names}";
            }
        }
        if (!await Confirm($"{action}本机执行环境？", summary, deleteEntry ? "确认删除" : "确认保存")) return;

        busy = true;
        status.Text = "正在核对本机配置并提交…";
        Paint();
        try
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            deadline.CancelAfter(TimeSpan.FromSeconds(30));
            var currentProfile = await VerifyProfile(deadline.Token);
            writing = true;
            var result = await LocalEnvironmentEditorApi.Edit(currentProfile, request, deadline.Token);
            if (closed) return;
            Adopt(currentProfile, result, request.Definition?.Id);
            status.Text = deleteEntry ? $"已删除环境「{target}」。" : $"已保存环境「{target}」。";
            owner.RefreshExecutionEnvironments();
        }
        catch (LocalEnvironmentEditException failure) when (failure.Code != "file_error")
        {
            if (closed) return;
            conflict = failure.Code is "conflict" or "profile_changed";
            status.Text = failure.Code == "conflict"
                ? "配置已在外部修改。变更未保存，草稿仍保留。"
                : $"变更未保存 · {failure.Message}";
        }
        catch (Exception failure)
        {
            if (closed) return;
            if (writing) unconfirmed = request;
            else conflict = true;
            status.Text = writing
                ? $"写入结果待确认，请刷新读取当前配置 · {SharedCoreModel.ErrorText(failure)}"
                : $"无法核对本机配置，变更未提交 · {SharedCoreModel.ErrorText(failure)}";
        }
        finally { writing = false; busy = false; if (!closed) Paint(); }
    }
}
