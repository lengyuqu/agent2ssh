import SwiftUI

enum RemoteServiceSettingsSection: String, CaseIterable, Identifiable {
    case snapshots, webdav, recordings, webhook, redaction, highlights, algorithms

    var id: Self { self }

    var title: String {
        switch self {
        case .snapshots: L("配置快照")
        case .webdav: "WebDAV"
        case .recordings: L("录制")
        case .webhook: "Webhook"
        case .redaction: L("脱敏")
        case .highlights: L("高亮")
        case .algorithms: L("SSH 算法")
        }
    }

    var requiresTrustedTransport: Bool {
        self != .snapshots && self != .algorithms
    }

    @MainActor
    func isAvailable(in workspace: Workspace) -> Bool {
        guard workspace.remoteServiceSettingsAvailable,
              !requiresTrustedTransport || workspace.remoteServiceSettingsTrusted else { return false }
        switch self {
        case .snapshots: return workspace.configSync.supportsSnapshots
        case .webdav: return workspace.webdav.supportsWebDAV
        default: return true
        }
    }

    var module: NavigationModule? {
        switch self {
        case .snapshots: return .config
        case .webdav: return .sync
        case .recordings: return .recordings
        default: return nil
        }
    }
}

struct RemoteServiceSettingsView: View {
    let workspace: Workspace
    @Binding var section: RemoteServiceSettingsSection

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let service = workspace.remoteServiceName {
                Text(L("所选远程服务：\(service)"))
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("remote-service-settings-target")
            }
            if !workspace.available {
                notice(L("所选远程服务未连接。"), id: "remote-service-settings-offline")
            } else if !workspace.remoteServiceSettingsAvailable {
                notice(L("请更新两端 daemon，并使用完整的远程登记和管理员令牌管理所选服务的设置。"),
                       id: "remote-service-settings-unsupported")
            } else {
                Picker(L("远程服务设置"), selection: $section) {
                    ForEach(RemoteServiceSettingsSection.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 14)
                .accessibilityIdentifier("remote-service-settings-section")
                Divider().padding(.top, 8)
                if section.requiresTrustedTransport && !workspace.remoteServiceSettingsTrusted {
                    notice(L("此设置需要 HTTPS 或回环连接。"),
                           id: "remote-service-settings-transport")
                } else {
                    selectedSection
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("remote-service-settings-content-\(section.rawValue)")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-service-settings")
    }

    @ViewBuilder private var selectedSection: some View {
        switch section {
        case .snapshots: ConfigSnapshotSettingsView(workspace: workspace)
        case .webdav: WebDAVSyncView(workspace: workspace, confirmationMessage: workspace.settingsConfirmation)
        case .recordings: RecordingSettingsView(workspace: workspace)
        case .webhook: NotificationWebhookSettingsView(workspace: workspace)
        case .redaction: SecuritySettingsView(workspace: workspace)
        case .highlights: TerminalRulesSettingsView(workspace: workspace)
        case .algorithms: ConnectionAlgorithmSettingsView(workspace: workspace)
        }
    }

    private func notice(_ message: String, id: String) -> some View {
        Label(message, systemImage: "info.circle")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(14)
            .accessibilityIdentifier(id)
    }
}
