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
using static Agent2SSHNative.HostContextCopy;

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
        bool active = true, running = false, dirty = false, filling = false, fillingProfile = false;
        string? binding = null, draftBinding = null, searchCursor = null, historyCursor = null;
        string? submittedQuery = null;
        string[] submittedTags = [];
        bool submittedArchived = false;
        var profileDraft = new HostContextProfileDraft();
        HostMemoryEntry? current = null, compared = null;
        HostContextRouteReview? route = null;
        (string Operation, string Id, string Binding)? pending = null;

        var status = new TextBlock { TextWrapping = TextWrapping.Wrap, Text = L("正在读取连接档案…", "Loading connection profile…") };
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
        var query = new TextBox { Header = L("查询标题和正文", "Search titles and text") };
        var tagQuery = new TextBox { Header = L("筛选标签（逗号分隔）", "Filter tags (comma-separated)") };
        var includeArchived = new CheckBox { Content = L("包含归档", "Include archived") };
        var title = new TextBox { Header = L("标题", "Title") };
        var category = new TextBox { Header = L("分类", "Category") };
        var tags = new TextBox { Header = L("标签（逗号分隔）", "Tags (comma-separated)") };
        var body = new TextBox
        {
            Header = L("Markdown 正文", "Markdown body"), AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
            MinHeight = 120, MaxHeight = 240
        };
        AutomationProperties.SetAutomationId(title, "HostMemoryTitle");
        AutomationProperties.SetAutomationId(body, "HostMemoryBody");
        var preview = new TextBox
        {
            Header = L("版本对照", "Version comparison"), IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap,
            MaxHeight = 220, Visibility = Visibility.Collapsed
        };
        var rows = new ObservableCollection<HostMemoryRow>();
        var rowSummary = new TextBlock { TextWrapping = TextWrapping.Wrap, Visibility = Visibility.Collapsed };
        var versions = new ObservableCollection<HostContextVersion>();
        var entriesList = new ListView { ItemsSource = rows, MaxHeight = 155 };
        var versionsList = new ListView { ItemsSource = versions, MaxHeight = 130 };
        AutomationProperties.SetName(entriesList, L("共享记忆结果", "Shared memory results"));
        AutomationProperties.SetName(versionsList, L("记忆版本", "Memory revisions"));
        var editor = new StackPanel { Spacing = 8, Visibility = Visibility.Collapsed };
        var editorState = new TextBlock();
        Button confirmRoute = null!, refreshReceipt = null!, saveProfile = null!, moreSearch = null!;
        Button useLatestProfile = null!, discardProfile = null!, saveMemory = null!, pin = null!, archive = null!, history = null!, moreHistory = null!;
        Button restore = null!, useCompared = null!;

        var dialog = new ContentDialog { Title = $"{host.Name} · {L("连接档案", "Connection profile")}", XamlRoot = DialogXamlRoot(), CloseButtonText = L("关闭", "Close") };

        bool IsCurrent() => active && !token.IsCancellationRequested && ReferenceEquals(client, source);
        void RequireCurrent()
        {
            if (!IsCurrent()) throw new OperationCanceledException(token);
        }
        bool ProfileReceiptPending() => pending?.Operation == DaemonClient.HostProfileOperation;
        bool MemoryReceiptPending() => pending?.Operation == DaemonClient.HostMemoryOperation;
        string Bound() => binding ?? throw new HostContextApiException(new("unbound", null));
        void CheckDraftBinding()
        {
            if (draftBinding != Bound())
                throw new HostContextApiException(new("binding_conflict", null));
        }

        Button Action(string label, Func<Task> action, bool local = false)
        {
            var button = new Button { Content = label, HorizontalAlignment = HorizontalAlignment.Left };
            button.Click += async (_, _) =>
            {
                if (!local) await Run(action);
                else if (!running || !IsCurrent()) await action();
            };
            return button;
        }

        async Task Run(Func<Task> action)
        {
            if (running) return;
            if (!IsCurrent())
            {
                status.Text = L("服务已切换。请放弃本窗口的更正或草稿，再打开当前服务的档案。",
                    "The service changed. Discard changes in this window and open a profile on the current service.");
                return;
            }
            running = true;
            sudo.IsEnabled = su.IsEnabled = false;
            foreach (var input in new[] { title, category, tags, body }) input.IsEnabled = false;
            status.Text = L("处理中…", "Working…");
            try
            {
                await action();
                if (IsCurrent() && status.Text == L("处理中…", "Working…")) status.Text = "";
            }
            catch (OperationCanceledException) when (!IsCurrent()) { }
            catch (HostContextApiException ex)
            {
                if (!IsCurrent()) return;
                status.Text = ex.Error.Code == "result_unknown" && pending is { } uncertain
                    ? ex.Message + L($" 请求号 {uncertain.Id}", $" Request ID {uncertain.Id}")
                    : ex.Message;
                if (ex.Error.Code is "binding_conflict" or "binding_suspended")
                {
                    binding = null;
                    rows.Clear();
                    versions.Clear();
                    compared = null;
                    useCompared.IsEnabled = false;
                    preview.Visibility = Visibility.Collapsed;
                    profileDraft.Observe(null, null);
                    RenderProfileDraft();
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
                    ? L("此次写入仍待确认。草稿已保留。", "This write is still unconfirmed. Your draft is preserved.")
                    : L("当前服务无法核对响应。草稿已保留。", "The service response could not be verified. Your draft is preserved.");
                if (IsCurrent() && pending is { } uncertain)
                    status.Text += L($" 请求号 {uncertain.Id}", $" Request ID {uncertain.Id}");
            }
            finally
            {
                running = false;
                if (!IsCurrent()) profileDraft.Observe(null, null);
                RenderProfileDraft();
                if (IsCurrent())
                {
                    foreach (var input in new[] { title, category, tags, body }) input.IsEnabled = !MemoryReceiptPending();
                }
            }
        }

        void RenderProfileDraft()
        {
            fillingProfile = true;
            sudo.SelectedIndex = StateIndex(profileDraft.Sudo);
            su.SelectedIndex = StateIndex(profileDraft.Su);
            fillingProfile = false;
            sudo.IsEnabled = su.IsEnabled = !running && !ProfileReceiptPending() && profileDraft.CanEdit;
            saveProfile.IsEnabled = !running && !ProfileReceiptPending() && profileDraft.IsDirty && !profileDraft.HasConflict;
            discardProfile.IsEnabled = profileDraft.IsDirty;
            useLatestProfile.IsEnabled = !running && !ProfileReceiptPending() && profileDraft.CanRebase;
        }

        async Task Refresh(bool queryMemory, bool resetSavedProfile = false)
        {
            var info = await source.HostContextRead(host.Name, token);
            RequireCurrent();
            if (binding != null && binding != info.Binding)
            {
                rows.Clear();
                versions.Clear();
                compared = null;
                useCompared.IsEnabled = false;
                preview.Visibility = Visibility.Collapsed;
            }
            binding = info.Binding;
            profileDraft.Observe(info.Binding, info.Profile);
            if (resetSavedProfile) profileDraft.Discard();
            RenderProfileDraft();
            profileFields.Visibility = source.HasHostContext(DaemonClient.HostContextCapability) ? Visibility.Visible : Visibility.Collapsed;
            memoryFields.Visibility = source.HasHostContext(DaemonClient.HostMemoryCapability) ? Visibility.Visible : Visibility.Collapsed;
            routeFields.Visibility = Visibility.Collapsed;
            route = null;
            confirmRoute.Visibility = Visibility.Collapsed;
            refreshReceipt.IsEnabled = pending.HasValue;
            if (info.Profile is { } shown)
            {
                profileHeading.Text = L($"登录身份：{Identity(shown.Identity)}", $"Login identity: {Identity(shown.Identity)}");
                if (info.Profile?.System is { } system)
                    profileHeading.Text += $" · {system.Name} {system.Version}".TrimEnd();
            }
            else
            {
                profileHeading.Text = info.ProfileError?.Text ?? L("暂时没有连接档案。", "The connection profile is unavailable.");
            }
            if (profileDraft.ConflictProfile is { } updated)
                profileHeading.Text += L($"\n当前状态 · sudo {State(updated.Sudo)} · su {State(updated.Su)}",
                    $"\nCurrent status · sudo {State(updated.Sudo)} · su {State(updated.Su)}");
            memoryHeading.Text = info.Memory is { } count ? L($"共享记忆 · {count.Count} 条", $"Shared memory · {count.Count} entries") :
                info.MemoryError?.Text ?? L("共享记忆", "Shared memory");
            if (queryMemory && memoryFields.Visibility == Visibility.Visible) await Search(next: false);
            if (profileDraft.HasConflict)
                status.Text = new HostContextError(profileDraft.CanEdit ? "revision_conflict" : "binding_conflict", null).Text;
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
            if (rows.Count == 0) status.Text = L("没有匹配的记忆。", "No matching memories.");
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
            string state = entry is { Archived: true } ? L(" · 已归档", " · archived") : "";
            editorState.Text = existing ? L($"编辑记忆{state}", $"Edit memory{state}") : L("新增记忆", "New memory");
            saveMemory.IsEnabled = entry is not { Pinned: true };
            foreach (var input in new[] { title, category, tags, body }) input.IsReadOnly = entry is { Pinned: true };
            pin.IsEnabled = history.IsEnabled = existing;
            pin.Content = entry is { Pinned: true } ? L("解除固定", "Unpin") : L("固定", "Pin");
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
                status.Text = L("请选择要打开的记忆。", "Select a memory to open.");
                return;
            }
            var entry = await source.HostMemoryRead(host.Name, Bound(), row.EntryId, null, token);
            RequireCurrent();
            Populate(entry);
        }

        void EnsureClean()
        {
            if (MemoryReceiptPending()) throw new HostContextApiException(new("result_unknown", null));
            if (dirty) throw new HostContextDraftException(L("请先保存或放弃当前草稿，再打开其他条目。", "Save or discard the current draft before opening another memory."));
        }

        async Task<HostContextReceipt> Write(string operation, Func<string, Task<HostContextReceipt>> send)
        {
            if (pending.HasValue) throw new HostContextApiException(new("result_unknown", null));
            string id = Guid.NewGuid().ToString("D");
            string expectedBinding = Bound();
            try
            {
                var receipt = await send(id);
                RequireCurrent();
                RememberWrite();
                return receipt;
            }
            catch (Exception error) when (error is ManagementResultUnknownException or
                HostContextApiException { Error.Code: "result_unknown" })
            {
                RequireCurrent();
                RememberWrite();
                try { return await ReadReceipt(); }
                catch (Exception ex) when (ex is HostContextApiException or System.IO.IOException or System.Net.Http.HttpRequestException or System.Text.Json.JsonException)
                {
                    throw new HostContextApiException(new("result_unknown", null));
                }
            }

            void RememberWrite()
            {
                pending = (operation, id, expectedBinding);
                refreshReceipt.IsEnabled = true;
            }
        }

        async Task<HostContextReceipt> ReadReceipt()
        {
            if (pending is not { } check) throw new HostContextApiException(new("result_unknown", null));
            if (binding != check.Binding) throw new HostContextApiException(new("binding_conflict", null));
            var receipt = await source.HostContextReceiptLookup(host.Name, check.Operation, check.Id, token);
            RequireCurrent();
            return receipt;
        }

        void FinishWrite()
        {
            pending = null;
            refreshReceipt.IsEnabled = false;
            QueueHostContextSummaries(refresh: true);
            NotifyBackupChange("连接档案或共享记忆");
        }

        async Task SaveProfile()
        {
            if (profileDraft.Prepare(Bound()) is not { } edit) return;
            try
            {
                await Write(DaemonClient.HostProfileOperation, async id =>
                    (await source.HostContextUpdate(host.Name, edit.Binding, edit.Revision, id, edit.Sudo, edit.Su, token)).Receipt);
                await Refresh(queryMemory: false, resetSavedProfile: true);
                FinishWrite();
                status.Text = L("档案已保存。", "Profile saved.");
            }
            catch (HostContextApiException ex) when (ex.Error.Code == "revision_conflict")
            {
                await Refresh(queryMemory: false);
                throw;
            }
        }

        async Task AfterMemoryWrite(HostContextReceipt receipt)
        {
            var entry = await source.HostMemoryRead(host.Name, Bound(), receipt.EntryId!, null, token);
            RequireCurrent();
            Populate(entry);
            await Refresh(queryMemory: true);
            FinishWrite();
            status.Text = receipt.Outcome == "applied" ? L("记忆已保存。", "Memory saved.") : L("记忆内容与当前版本一致。", "The memory already matches the current revision.");
        }

        async Task ChangeMemory(string action, HostMemoryRow? restoreFrom = null)
        {
            CheckDraftBinding();
            bool edit = action is "create" or "replace";
            if (!edit) EnsureClean();
            if (edit && string.IsNullOrWhiteSpace(title.Text))
            {
                status.Text = L("请输入记忆标题。", "Enter a memory title.");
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
            string defaultValue = L("默认", "default");
            string none = L("无", "none");
            routeText.Text = string.Join("\n", reviewed.Route.Profiles.Select(item =>
                $"{item.Name} · {item.Address} · {L("密钥", "key")} {item.KeyPath ?? defaultValue}" +
                $" · {L("跳板", "jump host")} {item.JumpHost ?? none} · {L("代理", "proxy")} {item.ProxyId ?? none}")
                .Concat(reviewed.Route.Proxies.Select(item =>
                    $"{item.Name} ({item.Id}) · {item.Protocol} · {item.Username ?? defaultValue} @ {item.Host}:{item.Port}")));
            route = reviewed;
            confirmRoute.Visibility = Visibility.Visible;
        }

        var refresh = Action(L("刷新资料", "Refresh"), async () =>
        {
            try { await Refresh(queryMemory: true); }
            catch (HostContextApiException ex) when (ex.Error.Code == "binding_suspended")
            {
                routeFields.Visibility = Visibility.Visible;
                throw;
            }
        });
        AutomationProperties.SetAutomationId(refresh, "HostContextRefresh");
        var reviewRoute = Action(L("核对 SSH 路由", "Review SSH route"), ReviewRoute);
        confirmRoute = Action(L("确认此路由并恢复关联", "Confirm route and restore association"), async () =>
        {
            if (route is not { } reviewed) return;
            await source.HostContextConfirmRoute(reviewed, token);
            RequireCurrent();
            QueueHostContextSummaries(refresh: true);
            await Refresh(queryMemory: true);
            status.Text = L("已确认连接关联。", "Connection association confirmed.");
        });
        confirmRoute.Visibility = Visibility.Collapsed;
        refreshReceipt = Action(L("查询上次写入的回执", "Look up the last write receipt"), async () =>
        {
            var receipt = await ReadReceipt();
            if (receipt.Operation == DaemonClient.HostMemoryOperation) await AfterMemoryWrite(receipt);
            else
            {
                await Refresh(queryMemory: false, resetSavedProfile: true);
                FinishWrite();
            }
            status.Text = L("已核对原写入回执。", "Original write receipt verified.");
        });
        refreshReceipt.IsEnabled = false;
        saveProfile = Action(L("保存档案状态", "Save profile status"), SaveProfile);
        AutomationProperties.SetAutomationId(saveProfile, "HostProfileSave");
        useLatestProfile = Action(L("基于当前档案版本继续编辑", "Continue from the current profile revision"), () =>
        {
            profileDraft.Rebase();
            RenderProfileDraft();
            status.Text = L("待保存的更正已保留。", "Your unsaved profile changes are preserved.");
            return Task.CompletedTask;
        });
        AutomationProperties.SetAutomationId(useLatestProfile, "HostProfileRebase");
        discardProfile = Action(L("放弃档案更正", "Discard profile changes"), () =>
        {
            profileDraft.Discard();
            RenderProfileDraft();
            status.Text = L("已放弃档案更正。", "Profile changes discarded.");
            return Task.CompletedTask;
        }, local: true);
        AutomationProperties.SetAutomationId(discardProfile, "HostProfileDiscard");
        void ProfileSelectionChanged()
        {
            if (fillingProfile || !profileDraft.CanEdit) return;
            profileDraft.Sudo = StateValue(sudo.SelectedIndex);
            profileDraft.Su = StateValue(su.SelectedIndex);
            if (!profileDraft.IsDirty) profileDraft.Discard();
            RenderProfileDraft();
        }
        sudo.SelectionChanged += (_, _) => ProfileSelectionChanged();
        su.SelectionChanged += (_, _) => ProfileSelectionChanged();
        RenderProfileDraft();
        moreSearch = Action(L("加载更多结果", "Load more results"), () => Search(next: true));
        moreSearch.IsEnabled = false;
        var add = Action(L("新增记忆", "New memory"), () => { EnsureClean(); Populate(null); return Task.CompletedTask; });
        AutomationProperties.SetAutomationId(add, "HostMemoryAdd");
        var open = Action(L("打开所选", "Open selected"), OpenEntry);
        saveMemory = Action(L("保存记忆", "Save memory"), () => ChangeMemory(current == null ? "create" : "replace"));
        AutomationProperties.SetAutomationId(saveMemory, "HostMemorySave");
        var abandon = Action(L("放弃草稿", "Discard memory draft"), () =>
        {
            if (draftBinding == binding) Populate(current);
            else
            {
                dirty = false;
                editor.Visibility = Visibility.Collapsed;
            }
            status.Text = L("已放弃记忆草稿。", "Memory draft discarded.");
            return Task.CompletedTask;
        }, local: true);
        pin = Action(L("固定", "Pin"), async () =>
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
        archive = Action(L("归档当前条目", "Archive current memory"), () => ChangeMemory("archive"));
        history = Action(L("查看修订记录", "View revisions"), () => Versions(next: false));
        moreHistory = Action(L("加载更早修订", "Load earlier revisions"), () => Versions(next: true));
        var compareCurrent = Action(L("对照当前版本", "Compare with current revision"), () => Compare(null));
        useCompared = Action(L("基于对照版本继续编辑", "Continue from the compared revision"), () =>
        {
            if (MemoryReceiptPending()) throw new HostContextApiException(new("result_unknown", null));
            if (compared is { } entry)
            {
                current = entry;
                saveMemory.IsEnabled = !entry.Pinned;
                foreach (var input in new[] { title, category, tags, body }) input.IsReadOnly = entry.Pinned;
                pin.Content = entry.Pinned ? L("解除固定", "Unpin") : L("固定", "Pin");
                archive.IsEnabled = !entry.Pinned && !entry.Archived;
                status.Text = L("草稿已保留，下次保存以对照版本为基础。", "Draft preserved. The next save uses the compared revision.");
            }
            return Task.CompletedTask;
        });
        restore = Action(L("将所选修订恢复为当前版本", "Restore selected revision"), () =>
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
        foreach (var element in new UIElement[] { profileHeading, sudo, su, saveProfile, useLatestProfile, discardProfile }) profileFields.Children.Add(element);
        foreach (var element in new UIElement[] { editorState, title, category, tags, body, saveMemory, abandon,
            pin, archive, history, versionsList, moreHistory, restore, compareCurrent, preview, useCompared })
            editor.Children.Add(element);
        foreach (var element in new UIElement[] { memoryHeading, query, tagQuery, includeArchived,
            Action(L("搜索记忆", "Search memories"), () => Search(next: false)), entriesList, rowSummary, open, moreSearch, add, editor })
            memoryFields.Children.Add(element);

        var content = Form(status, refresh, routeFields, refreshReceipt, profileFields, memoryFields);
        dialog.Content = new ScrollViewer { Content = content, MaxHeight = 580, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        dialog.Opened += async (_, _) => await Run(() => Refresh(queryMemory: true));
        dialog.Closing += (_, args) =>
        {
            args.Cancel = (IsCurrent() && running) || dirty || profileDraft.IsDirty;
            if (args.Cancel && (!running || !IsCurrent())) status.Text = L("请先保存或放弃档案更正和记忆草稿。", "Save or discard your profile changes and memory draft first.");
        };
        dialog.Closed += (_, _) => { active = false; close.Cancel(); };
        await dialog.ShowAsync();
    }

    private static ComboBox Privilege(string label)
    {
        var states = new ComboBox { Header = label };
        AutomationProperties.SetAutomationId(states, $"HostProfile-{label}");
        foreach (var value in new[] { L("未知", "Unknown"), L("可用", "Available"), L("不可用", "Unavailable") }) states.Items.Add(value);
        return states;
    }

    private sealed record HostContextVersion(HostMemoryRow Row, bool Current)
    {
        public override string ToString() => $"{(Current ? L("当前", "Current") : L("修订", "Revision"))} · {Row.Revision} · {Row}";
    }

    private sealed class HostContextDraftException(string message) : Exception(message);

    private static int StateIndex(string value) => value switch { "available" => 1, "unavailable" => 2, _ => 0 };
    private static string StateValue(int index) => index switch { 1 => "available", 2 => "unavailable", _ => "unknown" };
    private static string[] TagValues(string values) =>
        values.Split([',', '，'], StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries).Distinct().ToArray();
}
