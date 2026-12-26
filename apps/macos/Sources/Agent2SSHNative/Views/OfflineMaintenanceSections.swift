import SwiftUI
import UniformTypeIdentifiers

struct OfflineMaintenanceSections: View {
    let cli: OfflineMaintenanceCLI?
    @State private var backup: URL?
    @State private var password = ""
    @State private var shell: OfflineMaintenanceCLI.CompletionShell = .zsh
    @State private var retag: OfflineMaintenanceCLI.RetagPreview?
    @State private var reviewingRetag = false
    @State private var legacyPassword = ""
    @State private var busy = false
    @State private var error: String?
    @State private var notice: String?

    var body: some View {
        Section(L("解密 WebDAV 备份")) {
            Text(L("选择已下载的加密备份，用同步加密口令解密并保存一份新文件。请妥善保管解密后的文件。"))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
            HStack {
                Button(L("选择加密备份…"), action: chooseBackup)
                    .accessibilityIdentifier("maintenance-backup-choose")
                if let backup {
                    Text(backup.lastPathComponent).lineLimit(1).help(backup.path)
                        .accessibilityIdentifier("maintenance-backup-source")
                }
            }
            if backup != nil {
                SecureField(L("同步加密口令"), text: $password)
                    .accessibilityIdentifier("maintenance-backup-password")
                Button(L("解密并保存新文件…"), action: decrypt)
                    .disabled(password.isEmpty)
                    .accessibilityIdentifier("maintenance-backup-save")
            }
        }
        .disabled(cli == nil || busy)

        Section(L("旧凭据迁移预览")) {
            Button(L("检查旧凭据…")) {
                retag = nil
                legacyPassword = ""
                operate { retag = try await $0.retagPreview() }
            }
            .accessibilityIdentifier("maintenance-retag-preview")
            if let retag {
                Text(L("旧凭据条目 \(retag.legacyEntries.count) · 可升级引用 \(retag.upgradableRefs) · 缺失凭据引用 \(retag.unresolved)"))
                    .accessibilityIdentifier("maintenance-retag-result")
                if retag.revision != nil && (retag.upgradableRefs > 0 || !retag.legacyEntries.isEmpty) {
                    SecureField(L("旧库主密码（自动解锁时留空）"), text: $legacyPassword)
                        .accessibilityIdentifier("maintenance-retag-password")
                        .onDisappear { legacyPassword = "" }
                    Button(L("迁移旧凭据…")) { reviewingRetag = true }
                        .accessibilityIdentifier("maintenance-retag-review")
                        .alert(L("确认迁移旧凭据？"), isPresented: $reviewingRetag) {
                            Button(L("取消"), role: .cancel) { legacyPassword = "" }
                            Button(L("确认迁移")) {
                                let password = legacyPassword
                                legacyPassword = ""
                                self.retag = nil
                                operate { cli in
                                    try await cli.applyRetag(retag, legacyPassword: password)
                                    notice = L("已完成旧凭据迁移。请重新检查状态。")
                                }
                            }
                            .accessibilityIdentifier("maintenance-retag-confirm")
                        } message: {
                            Text(L("更新本机凭据库和主机配置的引用标记，不修改密码。缺失的引用保持原样。"))
                        }
                }
            }
        }
        .disabled(cli == nil || busy)

        Section(L("命令补全")) {
            Picker(L("Shell"), selection: $shell) {
                ForEach(OfflineMaintenanceCLI.CompletionShell.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("maintenance-completion-shell")
            Button(L("导出补全脚本…"), action: export)
                .accessibilityIdentifier("maintenance-completion-export")
        }
        .disabled(cli == nil || busy)

        if let error {
            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                .accessibilityIdentifier("maintenance-offline-status")
        } else if let notice {
            Label(notice, systemImage: "checkmark.circle")
                .accessibilityIdentifier("maintenance-offline-status")
        }
        if busy { ProgressView().controlSize(.small).accessibilityIdentifier("maintenance-offline-busy") }
    }

    private func chooseBackup() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = L("选择已下载的 WebDAV 加密备份。")
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        backup = selected
        password = ""
        error = nil
        notice = nil
    }

    private func decrypt() {
        guard let backup, !password.isEmpty,
              let destination = newFile(suggested: "agent2ssh-backup.json", types: [.json]) else { return }
        let secret = password
        password = ""
        operate { cli in
            let source = backup.startAccessingSecurityScopedResource()
            let target = destination.startAccessingSecurityScopedResource()
            defer {
                if source { backup.stopAccessingSecurityScopedResource() }
                if target { destination.stopAccessingSecurityScopedResource() }
            }
            try await cli.decryptBackup(input: backup, output: destination, password: secret)
            notice = L("已保存解密备份 \(destination.lastPathComponent)。")
        }
    }

    private func export() {
        let selected = shell
        guard let destination = newFile(suggested: selected.filename, types: []) else { return }
        operate { cli in
            let target = destination.startAccessingSecurityScopedResource()
            defer { if target { destination.stopAccessingSecurityScopedResource() } }
            try await cli.exportCompletions(selected, to: destination)
            notice = L("已保存补全脚本 \(destination.lastPathComponent)。")
        }
    }

    private func newFile(suggested: String, types: [UTType]) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggested
        panel.allowedContentTypes = types
        panel.canCreateDirectories = true
        panel.message = L("请选择新文件名。")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        if OfflineMaintenanceCLI.pathExists(url) {
            error = OfflineMaintenanceCLI.Issue.outputExists.localizedDescription
            notice = nil
            return nil
        }
        return url
    }

    private func operate(_ action: @escaping @MainActor (OfflineMaintenanceCLI) async throws -> Void) {
        guard !busy, let cli else { return }
        busy = true
        error = nil
        notice = nil
        Task {
            defer { busy = false }
            do { try await action(cli) }
            catch { self.error = error.localizedDescription }
        }
    }
}
