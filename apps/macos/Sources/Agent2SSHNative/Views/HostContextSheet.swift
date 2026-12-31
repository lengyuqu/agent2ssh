import SwiftUI

struct HostContextSheet: View {
    let workspace: Workspace
    let host: Host
    @Environment(\.dismiss) private var dismiss
    @State private var model: HostContextModel
    @State private var tab: HostContextTab
    @State private var confirmClose = false
    @State private var confirmation: Confirmation?

    private enum Confirmation: String, Identifiable {
        case archive, restore, route
        var id: Self { self }

        var title: String {
            switch self {
            case .archive: L("归档这条记忆？")
            case .restore: L("恢复所选的历史版本？")
            case .route: L("确认当前连接路线？")
            }
        }
    }

    init(workspace: Workspace, host: Host, api: HostContextAPI, tab: HostContextTab) {
        self.workspace = workspace
        self.host = host
        _model = State(initialValue: HostContextModel(host: host.name, api: api))
        _tab = State(initialValue: api.scope.supports(tab) ? tab : (tab == .memory ? .profile : .memory))
    }

    private var current: Bool {
        !model.bindingChanged && workspace.hostContextScope == model.api.scope
            && workspace.hosts.contains { !$0.changesConnection(from: host) }
    }

    private var canClose: Bool { !model.working && !model.dirty && model.pending == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !current {
                        Text(L("连接或服务已变化。草稿已保留，请重新打开该连接。"))
                            .foregroundStyle(.secondary)
                        if let draft = model.draft, draft.dirty {
                            comparison(L("本地草稿"), draft.content)
                        }
                        if let draft = model.profileDraft, draft.dirty {
                            LabeledContent("sudo", value: draft.sudo.title)
                            LabeledContent("su", value: draft.su.title)
                        }
                        if let pending = model.pending {
                            Text(pending.requestId).font(.caption.monospaced()).textSelection(.enabled)
                        }
                    } else {
                        status
                        if tab == .profile { profile } else { memory }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
            }
            Divider()
            HStack {
                if model.working { ProgressView().controlSize(.small) }
                Spacer()
                Button(L("刷新")) { run { await model.refresh(tab) } }
                    .disabled(!current || model.working || model.bindingChanged || model.pending != nil)
                    .accessibilityIdentifier("host-context-refresh")
                Button(L("关闭")) {
                    if canClose { dismiss() } else { confirmClose = true }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(model.working)
            }
            .padding(12)
        }
        .frame(minWidth: 390, idealWidth: 640, minHeight: 440, idealHeight: 650)
        .interactiveDismissDisabled(!canClose)
        .task { if current { await model.load(tab) } }
        .onChange(of: tab) { _, tab in run { await model.load(tab) } }
        .onChange(of: model.changeCount) { _, _ in workspace.hostContextDidChange() }
        .onChange(of: workspace.hostContextSyncRefresh) { _, _ in
            if current { run { await model.refreshAfterSync(tab) } }
        }
        .confirmationDialog(L("关闭档案和共享记忆？"), isPresented: $confirmClose, titleVisibility: .visible) {
            Button(L("关闭并丢弃草稿"), role: .destructive) { dismiss() }
        } message: {
            Text(model.pending == nil ? L("尚未保存的修改将被丢弃。") : L("写入结果待确认。关闭前可复制请求编号。"))
        }
        .alert(item: $confirmation) { action in
            Alert(title: Text(action.title), primaryButton: .default(Text(L("确认"))) {
                run {
                    switch action {
                    case .archive: await model.writeMemory(.archive)
                    case .restore: await model.writeMemory(.restore)
                    case .route: await model.confirmRoute(tab)
                    }
                }
            }, secondaryButton: .cancel())
        }
        .accessibilityIdentifier("host-context-sheet")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(host.name).font(.title2.bold())
            Text(host.address).foregroundStyle(.secondary)
            Picker(L("主机详情"), selection: $tab) {
                ForEach(HostContextTab.allCases.filter(model.api.scope.supports)) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            .disabled(!current || model.working)
            .accessibilityIdentifier("host-context-tab")
        }
        .textSelection(.enabled)
        .padding(14)
    }

    @ViewBuilder private var status: some View {
        if let issue = model.issue {
            Text(issue.localizedDescription).foregroundStyle(.orange).accessibilityIdentifier("host-context-issue")
        }
        if let pending = model.pending {
            VStack(alignment: .leading, spacing: 5) {
                Text(L("写入结果待确认。请查找原请求的回执。"))
                Text(pending.requestId).font(.caption.monospaced()).textSelection(.enabled)
                Button(L("查找写入回执")) { run { await model.lookupReceipt() } }
                    .disabled(model.working)
            }
        }
        if model.suspended {
            Button(L("核对当前连接路线")) { run { await model.prepareRouteReview() } }
                .disabled(model.working || model.pending != nil)
        }
        if let review = model.routeReview {
            GroupBox(L("当前连接路线")) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(review.route.profiles, id: \.name) { hop in
                        Text("\(hop.name) · \(hop.address)")
                        if let key = hop.keyPath { Text(key).font(.caption).foregroundStyle(.secondary) }
                        if let jump = hop.jumpHost { Text(L("跳板 · \(jump)")).font(.caption) }
                        if let proxy = hop.proxyId { Text(L("代理 · \(proxy)")).font(.caption) }
                    }
                    ForEach(review.route.proxies) { proxy in
                        let account = proxy.username.map { "\($0)@" } ?? ""
                        Text("\(proxy.id) · \(proxy.name) · \(proxy.protocolName) · \(account)\(proxy.host):\(proxy.port)")
                    }
                    HStack {
                        Button(L("取消")) { model.dismissRouteReview() }
                        Button(L("确认当前连接路线")) { confirmation = .route }
                            .disabled(model.working || model.pending != nil)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var profile: some View {
        if let error = model.info?.profileError {
            Text(error.localizedDescription).foregroundStyle(.secondary)
        } else if let snapshot = model.profileDraft?.base {
            LabeledContent(L("登录身份"), value: snapshot.identity.title)
            if let system = snapshot.system {
                LabeledContent(L("系统"), value: [system.name, system.version].compactMap { $0 }.joined(separator: " "))
            }
            if let count = model.info?.memory?.count {
                LabeledContent(L("共享记忆"), value: L("\(count) 条"))
            }
            VStack(alignment: .leading, spacing: 8) {
                privilegePicker("sudo", \.sudo)
                privilegePicker("su", \.su)
            }
            .disabled(!model.canWrite)
            if let latest = model.currentProfile {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("服务中的最新状态")).font(.headline)
                    LabeledContent("sudo", value: latest.sudo.title)
                    LabeledContent("su", value: latest.su.title)
                    Button(L("使用最新版本并保留草稿")) { model.adoptProfileRevision() }
                }
            }
            HStack {
                Button(L("放弃修改")) { model.discardProfile() }
                    .disabled(model.profileDraft?.dirty != true || model.working || model.pending != nil)
                Spacer()
                Button(L("保存档案")) { run { await model.saveProfile() } }
                    .keyboardShortcut("s")
                    .disabled(!model.canWrite || model.profileDraft?.dirty != true || model.currentProfile != nil)
            }
        } else if model.info != nil && model.issue == nil {
            Text(L("暂时无法读取或保存档案与记忆。")).foregroundStyle(.secondary)
        }
    }

    private func privilegePicker(_ label: String, _ field: WritableKeyPath<HostContextProfileDraft, HostContextPrivilege>) -> some View {
        Picker(label, selection: Binding(
            get: { model.profileDraft?[keyPath: field] ?? .unknown },
            set: { model.profileDraft?[keyPath: field] = $0 }
        )) {
            ForEach(HostContextPrivilege.allCases) { choice in Text(choice.title).tag(choice) }
        }
        .accessibilityIdentifier("host-context-\(label)")
    }

    @ViewBuilder private var memory: some View {
        if let error = model.info?.memoryError {
            Text(error.localizedDescription).foregroundStyle(.secondary)
        } else if model.binding != nil {
            searchBar
            if let results = model.found {
                if results.isEmpty { Text(L("没有匹配的记忆")).foregroundStyle(.secondary) }
                ForEach(results, id: \.entryId) { entry in
                    Button {
                        run { await model.open(entry.entryId) }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(entry.title, systemImage: entry.pinned ? "pin.fill" : "doc.text")
                                .font(.headline)
                            Text(entry.summary).foregroundStyle(.secondary).lineLimit(2)
                            if entry.archived { Text(L("已归档")).font(.caption) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.working || model.draft?.dirty == true || model.pending != nil)
                    .accessibilityIdentifier("host-memory-row-\(entry.entryId)")
                }
                if model.nextSearch != nil {
                    Button(L("加载更多")) { run { await model.search(more: true) } }.disabled(model.working)
                }
            }
            Button(L("新增记忆"), systemImage: "plus") { model.newEntry() }
                .disabled(!model.canWrite || model.draft?.dirty == true)
                .accessibilityIdentifier("host-memory-create")
            if let draft = model.draft {
                Divider()
                memoryEditor(draft)
            }
        }
    }

    private var searchBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField(L("搜索共享记忆"), text: Binding(get: { model.query }, set: { model.query = $0 }))
                    .onSubmit { run { await model.search() } }
                    .accessibilityIdentifier("host-memory-query")
                Button(L("搜索")) { run { await model.search() } }
            }
            Toggle(L("包括已归档"), isOn: Binding(get: { model.includeArchived }, set: { model.includeArchived = $0 }))
                .onChange(of: model.includeArchived) { _, _ in run { await model.search() } }
        }
        .disabled(model.working)
    }

    private func memoryEditor(_ draft: HostContextMemoryDraft) -> some View {
        let writable = model.canWrite && draft.entry?.pinned != true && draft.entry?.archived != true
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 7) {
                TextField(L("记忆标题"), text: contentBinding(\.title, default: ""))
                TextField(L("分类"), text: Binding(
                    get: { model.draft?.content.category ?? "" },
                    set: { model.draft?.content.category = $0.isEmpty ? nil : $0 }
                ))
                TextField(L("标签（逗号分隔）"), text: Binding(
                    get: { model.draft?.content.tags.joined(separator: ",") ?? "" },
                    set: { model.draft?.content.tags = $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
                ))
                Text(L("Markdown 正文")).font(.caption).foregroundStyle(.secondary)
                TextEditor(text: contentBinding(\.body, default: ""))
                    .font(.body.monospaced()).frame(minHeight: 136)
                    .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.secondary.opacity(0.35)).allowsHitTesting(false) }
                    .accessibilityLabel(L("Markdown 正文"))
                    .accessibilityIdentifier("host-memory-body")
            }.disabled(!writable)
            if draft.content.body.utf8.count > 32 * 1024 {
                Text(L("记忆正文最多 32 KiB（UTF-8）。")).foregroundStyle(.red)
            }
            if model.issue?.code == "revision_conflict", model.currentEntry == nil, draft.entry != nil {
                Button(L("读取服务中的最新版本")) { run { await model.loadCurrentEntry() } }
                    .disabled(model.working)
            }
            if let latest = model.currentEntry {
                GroupBox(L("服务中的最新版本")) {
                    VStack(alignment: .leading, spacing: 6) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .top, spacing: 12) {
                                comparison(L("本地草稿"), draft.content)
                                comparison(L("最新版本"), latest.content)
                            }
                            VStack(alignment: .leading, spacing: 10) {
                                comparison(L("本地草稿"), draft.content)
                                comparison(L("最新版本"), latest.content)
                            }
                        }
                        Button(L("使用最新版本并保留草稿")) { model.adoptEntryRevision() }
                    }
                }
            }
            HStack {
                Button(L("放弃修改")) { model.discardEntry() }
                    .disabled(model.pending != nil || model.working)
                Spacer()
                Button(L("保存记忆")) { run { await model.writeMemory(draft.entry == nil ? .create : .replace) } }
                    .keyboardShortcut("s")
                    .disabled(!writable || !draft.dirty || !draft.content.isValid || model.currentEntry != nil)
            }
            if let entry = draft.entry {
                entryActions(entry, dirty: draft.dirty)
                history(entry)
            }
        }
    }

    private func comparison(_ label: String, _ content: HostContextContent) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(content.title).font(.headline)
            if let category = content.category { Text(category).font(.caption).foregroundStyle(.secondary) }
            if !content.tags.isEmpty { Text(content.tags.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
            Text(content.body).textSelection(.enabled)
        }
        .frame(minWidth: 170, maxWidth: .infinity, alignment: .leading)
    }

    private func contentBinding(_ key: WritableKeyPath<HostContextContent, String>,
                                default fallback: String) -> Binding<String> {
        Binding(get: { model.draft?.content[keyPath: key] ?? fallback },
                set: { model.draft?.content[keyPath: key] = $0 })
    }

    private func entryActions(_ entry: HostContextEntry, dirty: Bool) -> some View {
        let blocked = !model.canWrite || dirty || model.currentEntry != nil
        return HStack {
            if !entry.archived {
                Button(entry.pinned ? L("取消固定") : L("固定记忆"), systemImage: entry.pinned ? "pin.slash" : "pin") {
                    run { await model.togglePin() }
                }.disabled(blocked)
                Button(L("归档记忆"), systemImage: "archivebox") { confirmation = .archive }
                    .disabled(blocked || entry.pinned)
            } else {
                Label(L("已归档"), systemImage: "archivebox")
            }
            Button(L("查看历史"), systemImage: "clock.arrow.circlepath") { run { await model.readHistory() } }
                .disabled(model.working)
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder private func history(_ entry: HostContextEntry) -> some View {
        if let versions = model.history {
            ForEach(versions) { version in
                Button {
                    run { await model.readVersion(version.revision) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(version.title).font(.headline)
                        Text(version.summary).lineLimit(2).foregroundStyle(.secondary)
                        Text(version.revision).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless).disabled(model.working)
            }
            if model.nextHistory != nil {
                Button(L("加载更多历史")) { run { await model.readHistory(more: true) } }
                    .disabled(model.working)
            }
        }
        if let historical = model.historical {
            GroupBox(L("历史版本")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(historical.title).font(.headline)
                    Text(historical.body).textSelection(.enabled)
                    Button(L("恢复此版本")) { confirmation = .restore }
                        .disabled(!model.canWrite || entry.pinned || model.draft?.dirty == true
                                  || model.currentEntry != nil || (!entry.archived && entry.revision == historical.revision))
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func run(_ operation: @escaping @MainActor () async -> Void) {
        Task { @MainActor in
            guard current else { return }
            await operation()
        }
    }
}
