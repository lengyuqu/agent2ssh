import SwiftUI

struct AdvancedSftpPanel: View {
    @Bindable var model: AdvancedSftpController
    let search: () -> Void
    let changeMode: () -> Void
    let locate: (SftpAdvancedMetadata) -> Void
    var changeTitle: String = L("确认修改权限")
    var dismiss: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).font(.caption.weight(.semibold))
                if let host = model.scope?.host { Text(host).foregroundStyle(.secondary) }
                Spacer()
                if model.busy { ProgressView().controlSize(.mini) }
                Button(L("关闭"), action: dismiss ?? model.close)
                    .accessibilityIdentifier("file-advanced-close")
            }
            switch model.panel {
            case .permissions: permissions
            case .search: searchPanel
            case .link:
                if let link = model.link {
                    Text(link.path).textSelection(.enabled)
                    if let destination = link.linkTarget { Text(destination).textSelection(.enabled) }
                    if link.linkDangling == true { Text(L("链接目标不存在。")).foregroundStyle(.orange) }
                    if let failure = link.linkError { Text(failure).foregroundStyle(.orange) }
                }
            case .resolved:
                if let path = model.resolvedPath { Text(path).textSelection(.enabled) }
            case .none: EmptyView()
            }
            if let notice = model.notice {
                Text(notice).textSelection(.enabled)
                    .accessibilityIdentifier("file-advanced-status")
            }
        }
        .font(.caption)
        .padding(7)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("file-advanced-panel")
    }

    private var title: String {
        switch model.panel {
        case .permissions: L("远端权限")
        case .search: L("按通配符搜索")
        case .link: L("链接目标")
        case .resolved: L("解析后的远端路径")
        case .none: ""
        }
    }

    @ViewBuilder private var permissions: some View {
        if !model.stats.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.stats) { item in
                        HStack {
                            Text(item.metadata.path).textSelection(.enabled)
                            Spacer()
                            Text(item.metadata.permissions)
                            if let old = item.metadata.mode {
                                Text(AdvancedSftpController.modeText(old))
                            }
                        }
                        .font(.system(.caption, design: .monospaced))
                    }
                }
            }
            .frame(maxHeight: 68)
            if model.targets.count == model.stats.count {
                HStack {
                    TextField(L("新权限（八进制）"), text: $model.mode)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 180)
                        .disabled(model.busy)
                        .accessibilityIdentifier("file-advanced-mode")
                    if let mode = model.requestedMode {
                        Text(L("设为 \(AdvancedSftpController.modeText(mode))"))
                    }
                    Button(changeTitle, action: changeMode)
                        .disabled(!model.canSubmit)
                        .accessibilityIdentifier("file-advanced-chmod-confirm")
                }
            }
        }
    }

    private var searchPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField(L("文件名通配符，如 *.txt"), text: $model.pattern)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if canSearch { search() } }
                    .accessibilityIdentifier("file-advanced-glob")
                Button(L("搜索"), action: search)
                    .disabled(!canSearch)
                    .accessibilityIdentifier("file-advanced-search-run")
            }
            if let result = model.searchResults {
                Text(result.truncated ? L("结果已达到搜索上限。") : L("找到 \(result.entries.count) 项"))
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(result.entries) { entry in
                            Button { locate(entry) } label: {
                                Label(entry.path, systemImage: "folder")
                            }
                            .buttonStyle(.plain)
                            .disabled(entry.browseLocation == nil)
                            .accessibilityIdentifier("file-advanced-result-\(entry.name)")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 78)
            }
        }
    }

    private var canSearch: Bool {
        !model.busy && !model.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
