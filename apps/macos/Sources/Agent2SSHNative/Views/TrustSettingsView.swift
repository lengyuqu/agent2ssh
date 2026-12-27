import SwiftUI
import UniformTypeIdentifiers

struct TrustSettingsView: View {
    let workspace: Workspace
    let revision: UUID?
    @State private var selectedFile: URL?
    @State private var pickingFile = false
    @State private var importing = false
    @State private var importMessage: String?
    private var draft: SystemTrustDraft { workspace.systemTrustDraft }
    private let forgetSectionID = "trust-system-forget"

    private var systemPath: String {
        DaemonSettings.sshDirectory.appending(path: "known_hosts").path
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if workspace.canImportTrust {
                        importSection
                    }
                    if workspace.canImportTrust && workspace.canForgetSystemTrust { Divider() }
                    if workspace.canForgetSystemTrust {
                        forgetSection.id(forgetSectionID)
                    }
                    if draft.busy { ProgressView().controlSize(.small) }
                }
                .padding(18)
            }
            .onChange(of: draft.revealID, initial: true) { _, id in
                if id != nil { scroll.scrollTo(forgetSectionID, anchor: .top) }
            }
        }
        .disabled(draft.busy)
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.data]) { result in
            if case let .success(url) = result {
                selectedFile = url
                importMessage = nil
            }
        }
        .fileDialogDefaultDirectory(DaemonSettings.sshDirectory)
        .alert(L("导入到 Agent2SSH？"), isPresented: $importing) {
            Button(L("取消"), role: .cancel) {}
            Button(L("导入")) { importTrust() }.accessibilityIdentifier("trust-confirm-import")
        } message: {
            Text(L("来源：\(selectedFile?.path ?? systemPath)\n新增可读取的信任记录，已存在的指纹保留。"))
        }
    }

    private var importSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("导入应用信任")).font(.headline)
            Text(selectedFile?.path ?? systemPath).font(.caption.monospaced()).textSelection(.enabled)
                .accessibilityIdentifier("trust-import-path")
            HStack {
                Button(L("选择文件…")) { pickingFile = true }.accessibilityIdentifier("trust-choose-file")
                if selectedFile != nil {
                    Button(L("使用默认文件")) { selectedFile = nil; importMessage = nil }
                }
                Button(L("导入…")) { importing = true }.accessibilityIdentifier("trust-import")
            }
            if let importMessage {
                Text(importMessage).font(.callout).accessibilityIdentifier("trust-import-message")
            }
        }
    }

    private var forgetSection: some View {
        @Bindable var draft = workspace.systemTrustDraft
        return VStack(alignment: .leading, spacing: 8) {
            Text(L("移除 OpenSSH 信任记录")).font(.headline)
                .accessibilityIdentifier(forgetSectionID)
            Text(L("仅处理此用户文件中的指定地址和端口。Agent2SSH 自己的信任记录继续保留。"))
                .font(.callout).foregroundStyle(.secondary)
            Text(systemPath).font(.caption.monospaced()).textSelection(.enabled)
            HStack {
                TextField(L("主机名或 IP"), text: $draft.hostName).accessibilityIdentifier("trust-forget-host")
                TextField(L("端口"), text: $draft.portText)
                    .frame(width: 70).accessibilityIdentifier("trust-forget-port")
                Button(L("核对范围")) {
                    guard let port = draft.port else { return }
                    changeSystemFile(SystemTrustRequest(hostName: draft.hostName, port: port, expectedPath: systemPath,
                                                        confirmRevision: nil))
                }
                .disabled(draft.hostName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.port == nil)
                .accessibilityIdentifier("trust-preview-forget")
            }
            if let preview = draft.preview, draft.previewHostRevision == revision {
                let address = preview.hostName.contains(":") ? "[\(preview.hostName)]" : preview.hostName
                Text(L("\(address):\(String(preview.port)) · \(preview.matching) 条匹配记录"))
                    .accessibilityIdentifier("trust-forget-match")
                Text(L("文件 \(preview.path)\n备份 \(preview.backupPath)"))
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("trust-forget-scope")
                HStack {
                    Button(L("取消")) { draft.setPreview(nil) }.accessibilityIdentifier("trust-cancel-forget")
                    Button(L("确认移除"), role: .destructive) {
                        changeSystemFile(SystemTrustRequest(hostName: draft.hostName, port: preview.port,
                                                            expectedPath: preview.path, confirmRevision: preview.revision))
                    }.disabled(preview.matching == 0).accessibilityIdentifier("trust-confirm-forget")
                }
            }
            if draft.prefillRefused {
                Text(L("已保留当前核对草稿。请先完成核对，或清空地址并将端口改回 22，再从主机菜单选择。"))
                    .font(.callout).accessibilityIdentifier("trust-forget-prefill-refused")
            }
            if let message = draft.message {
                Text(message).font(.callout).accessibilityIdentifier("trust-forget-message")
            }
        }
    }

    private func importTrust() {
        guard !draft.busy else { return }
        let file = selectedFile
        draft.busy = true
        importMessage = nil
        Task {
            defer { draft.busy = false }
            do {
                let result = try await workspace.importTrust(file, preview: false, revision: revision)
                importMessage = L("新增 \(result.imported) 条，跳过 \(result.skipped) 条（含 \(result.conflicts) 条指纹冲突）。")
            } catch let error as DaemonError where error.kind == .resultUnknown {
                let snapshot = try? await workspace.importTrust(file, preview: true, revision: revision)
                importMessage = snapshot.map {
                    L("结果待确认。重查后仍有 \($0.imported) 条可导入，\($0.conflicts) 条指纹冲突。")
                } ?? L("结果待确认。暂时无法重查可导入的记录。")
            } catch {
                importMessage = error.localizedDescription
            }
        }
    }

    private func changeSystemFile(_ request: SystemTrustRequest) {
        guard !draft.busy else { return }
        if let revision = request.confirmRevision {
            guard let preview = draft.preview, preview.revision == revision,
                  draft.previewHostRevision == self.revision, draft.hostName == request.hostName,
                  preview.port == request.port, draft.port == request.port,
                  preview.path == request.expectedPath, preview.matching > 0 else { return }
        }
        let target = draft.target
        draft.busy = true
        draft.setPreview(nil)
        draft.message = nil
        Task {
            defer { draft.busy = false }
            do {
                let result = try await workspace.systemTrust(request, revision: revision, target: target)
                if request.confirmRevision == nil {
                    guard workspace.hostRevision == revision else { return }
                    draft.setPreview(result, hostRevision: revision)
                } else {
                    draft.message = L("已移除 \(result.removed) 条匹配记录。备份位于 \(result.backupPath)。")
                }
            } catch let error as DaemonError where error.kind == .resultUnknown && request.confirmRevision != nil {
                let check = SystemTrustRequest(hostName: request.hostName, port: request.port,
                                               expectedPath: request.expectedPath, confirmRevision: nil)
                let snapshot = try? await workspace.systemTrust(check, revision: revision)
                draft.message = snapshot.map { L("结果待确认。重查仍有 \($0.matching) 条匹配，请核对文件和备份。") }
                    ?? L("结果待确认。暂时无法重查文件。")
            } catch {
                draft.message = error.localizedDescription
            }
        }
    }
}
