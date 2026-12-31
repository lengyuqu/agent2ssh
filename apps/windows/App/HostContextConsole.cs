using System;
using System.Collections.ObjectModel;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private Task OpenHostContext(HostEntry host) =>
        RunManagement((source, ct) => HostContextDialog(source, host, ct), refresh: false);

    private async Task HostContextDialog(DaemonClient source, HostEntry host, CancellationToken ct)
    {
        if (!source.HasHostContext())
            throw new HostContextApiException(new("unsupported", null));

        using var close = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var token = close.Token;
        bool active = true, running = false, dirty = false, filling = false;
        string? binding = null, draftBinding = null, searchCursor = null, historyCursor = null;
        string? submittedQuery = null;
        string[] submittedTags = [];
        bool submittedArchived = false;
        HostContextProfile? profile = null, latestProfile = null;
        HostMemoryEntry? current = null, compared = null;
        HostContextRouteReview? route = null;
        (string Operation, string Id, string Binding)? pending = null;

        var status = new TextBlock { TextWrapping = TextWrapping.Wrap, Text = "正在读取连接档案…" };
        AutomationProperties.SetAutomationId(status, "HostContextStatus");
        AutomationProperties.SetLiveSetting(status, AutomationLiveSetting.Polite);
        var profileHeading = new TextBlock();
        var memoryHeading = new TextBlock();
        var routeText = new TextBlock { TextWrapping = TextWrapping.Wrap };
        var profileFields = new StackPanel { Spacing = 8, Visibility = Visibility.Collapsed };
        var memoryFields = new StackPanel { Spacing = 8, Visibility = Visibility.Collapsed };
        var routeFields = new StackPanel { Spacing = 8, Visibility = Visibility.Collapsed };
        var sudo = Privilege("sudo");
        var su = Privilege("su");
        var query = new TextBox { Header = "查询标题和正文" };
        var tagQuery = new TextBox { Header = "筛选标签（逗号分隔）" };
        var includeArchived = new CheckBox { Content = "包含归档" };
        var title = new TextBox { Header = "标题" };
        var category = new TextBox { Header = "分类" };
        var tags = new TextBox { Header = "标签（逗号分隔）" };
        var body = new TextBox
        {
            Header = "Markdown 正文", AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
            MinHeight = 120, MaxHeight = 240
        };
        AutomationProperties.SetAutomationId(body, "HostMemoryBody");
        var preview = new TextBox
        {
            Header = "版本对照", IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
            MaxHeight = 220, Visibility = Visibility.Collapsed
        };
        var rows = new ObservableCollection<HostMemoryRow>();
        var rowSummary = new TextBlock { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
        var versions = new ObservableCollection<HostContextVersion>();
        var entriesList = new ListView { ItemsSource = rows, MaxHeight = 155 };
        var versionsList = new ListView { ItemsSource = versions, MaxHeight = 130 };
        AutomationProperties.SetName(entriesList, "共享记忆结果");
        AutomationProperties.SetName(versionsList, "记忆版本");
        var editor = new StackPanel { Spacing = 8, Visibility = Visibility.Collapsed };
        var editorState = new TextBlock();
        Button confirmRoute = null!, refreshReceipt = null!, saveProfile = null!, moreSearch = null!;
        Button useLatestProfile = null!, saveMemory = null!, pin = null!, archive = null!, history = null!, moreHistory = null!;
        Button restore = null!, useCompared = null!;

        var dialog = new ContentDialog { Title = $"{host.Name} · 连接档案", XamlRoot = DialogXamlRoot(), CloseButtonText = "关闭" };

        bool IsCurrent() => active && !token.IsCancellationRequested && ReferenceEquals(client, source);
        void RequireCurrent()
        {
            if (!IsCurrent()) throw new OperationCanceledException(token);
        }
        string Bound() => binding ?? throw new HostContextApiException(new("unbound", null));
        void CheckDraftBinding()
        {
            if (draftBinding != Bound())
                throw new HostContextApiException(new("binding_conflict", null));
        }

        Button Action(string label, Func<Task> action)
        {
            var button = new Button { Content = label, HorizontalAlignment = HorizontalAlignment.Left };
            button.Click += async (_, _) => await Run(action);
            return button;
        }

        async Task Run(Func<Task> action)
        {
            if (running || !IsCurrent()) return;
            running = true;
            bool allowProfileInput = sudo.IsEnabled;
            sudo.IsEnabled = su.IsEnabled = false;
            foreach (var input in new[] { title, category, tags, body }) input.IsEnabled = false;
            status.Text = "处理中…";
            try
            {
                await action();
                if (IsCurrent() && status.Text == "处理中…") status.Text = "";
            }
            catch (OperationCanceledException) when (!IsCurrent()) { }
            catch (HostContextApiException ex)
            {
                if (!IsCurrent()) return;
                status.Text = ex.Message;
                if (ex.Error.Code is "binding_conflict" or "binding_suspended")
                {
                    binding = null;
                    rows.Clear();
                    versions.Clear();
                    preview.Visibility = Visibility.Collapsed;
                    saveProfile.IsEnabled = false;
                    route = null;
                    confirmRoute.Visibility = Visibility.Collapsed;
                    routeFields.Visibility = Visibility.Visible;
                }
            }
            catch (HostContextDraftException ex) { if (IsCurrent()) status.Text = ex.Message; }
            catch (Exception ex) when (ex is ManagementResultUnknownException or DaemonInstanceChangedException ||
                ex is System.Net.Http.HttpRequestException or System.IO.IOException or System.IO.InvalidDataException or
                    System.Text.Json.JsonException or OperationCanceledException)
            {
                if (IsCurrent()) status.Text = ex is ManagementResultUnknownException
                    ? "此次写入仍待确认。草稿已保留。"
                    : "当前服务无法核对响应。草稿已保留。";
            }
            finally
            {
                running = false;
                if (IsCurrent())
                {
                    sudo.IsEnabled = su.IsEnabled = saveProfile.IsEnabled && (allowProfileInput || profile != null);
                    foreach (var input in new[] { title, category, tags, body }) input.IsEnabled = true;
                }
            }
        }

        async Task Refresh(bool profileSelections, bool queryMemory)
        {
            var info = await source.HostContextRead(host.Name, token);
            RequireCurrent();
            if (binding != null && binding != info.Binding)
            {
                rows.Clear();
                versions.Clear();
                compared = null;
                preview.Visibility = Visibility.Collapsed;
            }
            binding = info.Binding;
            if (profileSelections || profile == null)
            {
                profile = info.Profile;
                latestProfile = null;
                useLatestProfile.IsEnabled = false;
            }
            profileFields.Visibility = source.HasHostContext(DaemonClient.HostContextCapability) ? Visibility.Visible : Visibility.Collapsed;
            memoryFields.Visibility = source.HasHostContext(DaemonClient.HostMemoryCapability) ? Visibility.Visible : Visibility.Collapsed;
            routeFields.Visibility = Visibility.Collapsed;
            route = null;
            confirmRoute.Visibility = Visibility.Collapsed;
            refreshReceipt.IsEnabled = pending.HasValue;
            if (info.Profile is { } shown)
            {
                string identity = shown.Identity switch { "root" => "root", "user" => "普通用户", _ => "未知" };
                profileHeading.Text = $"登录身份：{identity}";
                if (info.Profile?.System is { } system)
                    profileHeading.Text += $" · {system.Name} {system.Version}".TrimEnd();
                if (profileSelections)
                {
                    sudo.SelectedIndex = StateIndex(shown.Sudo);
                    su.SelectedIndex = StateIndex(shown.Su);
                }
            }
            else
            {
                profileHeading.Text = info.ProfileError?.Text ?? "暂时没有连接档案。";
            }
            sudo.IsEnabled = su.IsEnabled = saveProfile.IsEnabled = info.Profile != null;
            memoryHeading.Text = info.Memory is { } count ? $"共享记忆 · {count.Count} 条" :
                info.MemoryError?.Text ?? "共享记忆";
            if (queryMemory && memoryFields.Visibility == Visibility.Visible) await Search(next: false);
        }

        async Task Search(bool next)
        {
            if (!next)
            {
                submittedQuery = query.Text;
                submittedTags = TagValues(tagQuery.Text);
                submittedArchived = includeArchived.IsChecked == true;
                searchCursor = null;
            }
            if (next && searchCursor == null) return;
            var page = await source.HostMemoryQuery(host.Name, Bound(), submittedQuery ?? "", submittedTags,
                submittedArchived, searchCursor, token);
            RequireCurrent();
            if (!next) rows.Clear();
            foreach (var entry in page.Entries) rows.Add(entry);
            searchCursor = page.NextCursor;
            moreSearch.IsEnabled = searchCursor != null;
            if (rows.Count == 0) status.Text = "没有匹配的记忆。";
        }

        void Populate(HostMemoryEntry? entry)
        {
            current = entry;
            compared = null;
            draftBinding = Bound();
            filling = true;
            title.Text = entry?.Title ?? "";
            category.Text = entry?.Category ?? "";
            tags.Text = string.Join(", ", entry?.Tags ?? []);
            body.Text = entry?.Body ?? "";
            filling = false;
            dirty = false;
            versions.Clear();
            historyCursor = null;
            preview.Visibility = Visibility.Collapsed;
            preview.Text = "";
            editor.Visibility = Visibility.Visible;
            bool existing = entry != null;
            string state = entry is { Archived: true } ? " · 已归档" : "";
            editorState.Text = existing ? $"编辑记忆{state}" : "新增记忆";
            saveMemory.IsEnabled = entry is not { Pinned: true };
            foreach (var input in new[] { title, category, tags, body }) input.IsReadOnly = entry is { Pinned: true };
            pin.IsEnabled = history.IsEnabled = existing;
            pin.Content = entry is { Pinned: true } ? "解除固定" : "固定";
            archive.IsEnabled = entry is { Pinned: false, Archived: false };
            moreHistory.IsEnabled = false;
            restore.IsEnabled = false;
            useCompared.IsEnabled = false;
        }

        async Task OpenEntry()
        {
            EnsureClean();
            if (entriesList.SelectedItem is not HostMemoryRow row)
            {
                status.Text = "请选择要打开的记忆。";
                return;
            }
            var entry = await source.HostMemoryRead(host.Name, Bound(), row.EntryId, null, token);
            RequireCurrent();
            Populate(entry);
        }

        void EnsureClean()
        {
            if (dirty) throw new HostContextDraftException("请先保存或放弃当前草稿，再打开其他条目。");
        }

        async Task<HostContextReceipt> Write(string operation, Func<string, Task<HostContextReceipt>> send)
        {
            if (pending.HasValue) throw new HostContextApiException(new("result_unknown", null));
            string id = Guid.NewGuid().ToString("D");
            try
            {
                var receipt = await send(id);
                RequireCurrent();
                QueueHostContextSummaries(refresh: true);
                return receipt;
            }
            catch (ManagementResultUnknownException)
            {
                RequireCurrent();
                pending = (operation, id, Bound());
                refreshReceipt.IsEnabled = true;
                try { return await ReadReceipt(); }
                catch (Exception ex) when (ex is HostContextApiException or System.IO.IOException or System.Net.Http.HttpRequestException or System.Text.Json.JsonException)
                {
                    throw new HostContextApiException(new("result_unknown", null));
                }
            }
        }

        async Task<HostContextReceipt> ReadReceipt()
        {
            if (pending is not { } check) throw new HostContextApiException(new("result_unknown", null));
            if (binding != check.Binding) throw new HostContextApiException(new("binding_conflict", null));
            var receipt = await source.HostContextReceiptLookup(host.Name, check.Operation, check.Id, token);
            RequireCurrent();
            pending = null;
            refreshReceipt.IsEnabled = false;
            QueueHostContextSummaries(refresh: true);
            return receipt;
        }

        async Task SaveProfile()
        {
            if (profile is not { } before) return;
            var profileBinding = Bound();
            string? newSudo = StateValue(sudo.SelectedIndex);
            string? newSu = StateValue(su.SelectedIndex);
            if (newSudo == before.Sudo) newSudo = null;
            if (newSu == before.Su) newSu = null;
            if (newSudo == null && newSu == null) { status.Text = "状态没有变化。"; return; }
            try
            {
                await Write(DaemonClient.HostProfileOperation, async id =>
                    (await source.HostContextUpdate(host.Name, profileBinding, before.Revision, id, newSudo, newSu, token)).Receipt);
                await Refresh(profileSelections: true, queryMemory: false);
                status.Text = "档案已保存。";
            }
            catch (HostContextApiException ex) when (ex.Error.Code == "revision_conflict")
            {
                var latest = await source.HostContextRead(host.Name, token);
                RequireCurrent();
                if (latest.Binding != profileBinding) throw new HostContextApiException(new("binding_conflict", null));
                if (latest.Profile is { } updated)
                {
                    latestProfile = updated;
                    useLatestProfile.IsEnabled = true;
                    profileHeading.Text = $"当前状态 · sudo {StateLabel(updated.Sudo)} · su {StateLabel(updated.Su)}";
                }
                throw;
            }
        }

        async Task AfterMemoryWrite(HostContextReceipt receipt)
        {
            var entry = await source.HostMemoryRead(host.Name, Bound(), receipt.EntryId!, null, token);
            RequireCurrent();
            Populate(entry);
            await Refresh(profileSelections: false, queryMemory: true);
            status.Text = receipt.Outcome == "applied" ? "记忆已保存。" : "记忆内容与当前版本一致。";
        }

        async Task ChangeMemory(string action, HostMemoryRow? restoreFrom = null)
        {
            CheckDraftBinding();
            bool edit = action is "create" or "replace";
            if (!edit) EnsureClean();
            if (edit && string.IsNullOrWhiteSpace(title.Text))
            {
                status.Text = "请输入记忆标题。";
                title.Focus(FocusState.Programmatic);
                return;
            }
            if (edit && Encoding.UTF8.GetByteCount(body.Text) > 32 * 1024)
                throw new HostContextApiException(new("limit_exceeded", null));
            try
            {
                var receipt = await Write(DaemonClient.HostMemoryOperation, id =>
                    source.HostMemoryWrite(host.Name, Bound(), action, id, current,
                        edit ? title.Text : null, edit ? body.Text : null,
                        edit && !string.IsNullOrWhiteSpace(category.Text) ? category.Text : null,
                        edit ? TagValues(tags.Text) : null, restoreFrom?.Revision, token));
                await AfterMemoryWrite(receipt);
            }
            catch (HostContextApiException ex) when (ex.Error.Code == "revision_conflict" && current != null)
            {
                await Compare(null);
                throw;
            }
        }

        async Task Compare(string? revision)
        {
            if (current == null) return;
            CheckDraftBinding();
            var entry = await source.HostMemoryRead(host.Name, Bound(), current.EntryId, revision, token);
            RequireCurrent();
            compared = revision == null ? entry : null;
            preview.Text = $"{entry.Title}\n{entry.Category}\n{string.Join(", ", entry.Tags)}\n\n{entry.Body}";
            preview.Visibility = Visibility.Visible;
            useCompared.IsEnabled = compared != null;
        }

        async Task Versions(bool next)
        {
            if (current == null || (next && historyCursor == null)) return;
            CheckDraftBinding();
            var page = await source.HostMemoryVersions(host.Name, Bound(), current.EntryId,
                next ? historyCursor : null, token);
            RequireCurrent();
            if (page.EntryId != current.EntryId) throw new System.IO.InvalidDataException();
            if (!next) versions.Clear();
            foreach (var row in page.Revisions) versions.Add(new HostContextVersion(row, row.Revision == current.Revision));
            historyCursor = page.NextCursor;
            moreHistory.IsEnabled = historyCursor != null;
        }

        async Task ReviewRoute()
        {
            var reviewed = await source.HostContextReviewRoute(host.Name, token);
            RequireCurrent();
            routeText.Text = string.Join("\n", reviewed.Route.Profiles.Select(item =>
                $"{item.Name} · {item.Address} · 密钥 {item.KeyPath ?? "默认"} · 跳板 {item.JumpHost ?? "无"} · 代理 {item.ProxyId ?? "无"}")
                .Concat(reviewed.Route.Proxies.Select(item =>
                    $"{item.Name} ({item.Id}) · {item.Protocol} · {item.Username ?? "默认"} @ {item.Host}:{item.Port}")));
            route = reviewed;
            confirmRoute.Visibility = Visibility.Visible;
        }

        var refresh = Action("刷新资料", async () =>
        {
            try { await Refresh(profileSelections: true, queryMemory: true); }
            catch (HostContextApiException ex) when (ex.Error.Code == "binding_suspended")
            {
                routeFields.Visibility = Visibility.Visible;
                throw;
            }
        });
        var reviewRoute = Action("核对 SSH 路由", ReviewRoute);
        confirmRoute = Action("确认此路由并恢复关联", async () =>
        {
            if (route is not { } reviewed) return;
            await source.HostContextConfirmRoute(reviewed, token);
            RequireCurrent();
            QueueHostContextSummaries(refresh: true);
            await Refresh(profileSelections: true, queryMemory: true);
            status.Text = "已确认连接关联。";
        });
        confirmRoute.Visibility = Visibility.Collapsed;
        refreshReceipt = Action("查询上次写入的回执", async () =>
        {
            var receipt = await ReadReceipt();
            if (receipt.Operation == DaemonClient.HostMemoryOperation) await AfterMemoryWrite(receipt);
            else await Refresh(profileSelections: true, queryMemory: false);
            status.Text = "已核对原写入回执。";
        });
        refreshReceipt.IsEnabled = false;
        saveProfile = Action("保存档案状态", SaveProfile);
        useLatestProfile = Action("基于当前档案版本继续编辑", () =>
        {
            if (profile is { } before && latestProfile is { } updated)
            {
                if (StateValue(sudo.SelectedIndex) == before.Sudo) sudo.SelectedIndex = StateIndex(updated.Sudo);
                if (StateValue(su.SelectedIndex) == before.Su) su.SelectedIndex = StateIndex(updated.Su);
                profile = updated;
                latestProfile = null;
                useLatestProfile.IsEnabled = false;
                status.Text = "待保存的更正已保留。";
            }
            return Task.CompletedTask;
        });
        useLatestProfile.IsEnabled = false;
        moreSearch = Action("加载更多结果", () => Search(next: true));
        moreSearch.IsEnabled = false;
        var add = Action("新增记忆", () => { EnsureClean(); Populate(null); return Task.CompletedTask; });
        var open = Action("打开所选", OpenEntry);
        saveMemory = Action("保存记忆", () => ChangeMemory(current == null ? "create" : "replace"));
        var abandon = Action("放弃草稿", () =>
        {
            if (draftBinding == binding) Populate(current);
            else
            {
                dirty = false;
                editor.Visibility = Visibility.Collapsed;
            }
            return Task.CompletedTask;
        });
        pin = Action("固定", async () =>
        {
            EnsureClean();
            CheckDraftBinding();
            if (current is { } entry)
            {
                var receipt = await Write(DaemonClient.HostMemoryOperation,
                    id => source.HostMemoryPin(host.Name, Bound(), entry, id, !entry.Pinned, token));
                await AfterMemoryWrite(receipt);
            }
        });
        archive = Action("归档当前条目", () => ChangeMemory("archive"));
        history = Action("查看修订记录", () => Versions(next: false));
        moreHistory = Action("加载更早修订", () => Versions(next: true));
        var compareCurrent = Action("对照当前版本", () => Compare(null));
        useCompared = Action("基于对照版本继续编辑", () =>
        {
            if (compared is { } entry)
            {
                current = entry;
                saveMemory.IsEnabled = !entry.Pinned;
                foreach (var input in new[] { title, category, tags, body }) input.IsReadOnly = entry.Pinned;
                pin.Content = entry.Pinned ? "解除固定" : "固定";
                archive.IsEnabled = !entry.Pinned && !entry.Archived;
                status.Text = "草稿已保留，下次保存以对照版本为基础。";
            }
            return Task.CompletedTask;
        });
        restore = Action("将所选修订恢复为当前版本", () =>
            versionsList.SelectedItem is HostContextVersion version ? ChangeMemory("restore", version.Row) : Task.CompletedTask);
        versionsList.SelectionChanged += async (_, _) =>
        {
            bool selected = versionsList.SelectedItem is HostContextVersion;
            restore.IsEnabled = selected && current is { Pinned: false };
            if (versionsList.SelectedItem is HostContextVersion version) await Run(() => Compare(version.Row.Revision));
        };
        entriesList.SelectionChanged += (_, _) =>
        {
            if (entriesList.SelectedItem is HostMemoryRow row)
            {
                rowSummary.Text = string.Join("\n", new[] { row.Category, string.Join(", ", row.Tags), row.Summary }
                    .Where(value => !string.IsNullOrWhiteSpace(value)));
                rowSummary.Visibility = Visibility.Visible;
            }
            else rowSummary.Visibility = Visibility.Collapsed;
        };
        foreach (var text in new[] { title, category, tags, body })
            text.TextChanged += (_, _) => { if (!filling) dirty = true; };

        foreach (var element in new UIElement[] { routeText, reviewRoute, confirmRoute }) routeFields.Children.Add(element);
        foreach (var element in new UIElement[] { profileHeading, sudo, su, saveProfile, useLatestProfile }) profileFields.Children.Add(element);
        foreach (var element in new UIElement[] { editorState, title, category, tags, body, saveMemory, abandon,
            pin, archive, history, versionsList, moreHistory, restore, compareCurrent, preview, useCompared })
            editor.Children.Add(element);
        foreach (var element in new UIElement[] { memoryHeading, query, tagQuery, includeArchived,
            Action("搜索记忆", () => Search(next: false)), entriesList, rowSummary, open, moreSearch, add, editor })
            memoryFields.Children.Add(element);

        var content = Form(status, refresh, routeFields, refreshReceipt, profileFields, memoryFields);
        dialog.Content = new ScrollViewer { Content = content, MaxHeight = 580, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        dialog.Opened += async (_, _) => await Run(() => Refresh(profileSelections: true, queryMemory: true));
        dialog.Closing += (_, args) =>
        {
            args.Cancel = IsCurrent() && (running || dirty);
            if (args.Cancel && !running) status.Text = "请先保存或放弃当前草稿。";
        };
        dialog.Closed += (_, _) => { active = false; close.Cancel(); };
        await dialog.ShowAsync();
    }

    private static ComboBox Privilege(string label)
    {
        var states = new ComboBox { Header = label };
        foreach (var value in new[] { "未知", "可用", "不可用" }) states.Items.Add(value);
        return states;
    }

    private sealed record HostContextVersion(HostMemoryRow Row, bool Current)
    {
        public override string ToString() => $"{(Current ? "当前" : "修订")} · {Row.Revision} · {Row}";
    }

    private sealed class HostContextDraftException(string message) : Exception(message);
    private static string StateLabel(string value) => value switch { "available" => "可用", "unavailable" => "不可用", _ => "未知" };

    private static int StateIndex(string value) => value switch { "available" => 1, "unavailable" => 2, _ => 0 };
    private static string StateValue(int index) => index switch { 1 => "available", 2 => "unavailable", _ => "unknown" };
    private static string[] TagValues(string values) =>
        values.Split([',', '，'], StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries).Distinct().ToArray();
}
