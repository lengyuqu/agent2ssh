import AppKit
import SwiftUI

struct SSHConnectionFailure: Equatable {
    enum Kind: Equatable { case refused, timeout, authentication, fingerprint, unknown, serviceUnavailable }

    let raw: String?
    let traceID: String?
    let kind: Kind

    init(raw: String?, traceID: String? = nil, serviceUnavailable: Bool = false) {
        self.raw = raw.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        self.traceID = traceID
        kind = serviceUnavailable ? .serviceUnavailable : Self.classify(raw ?? "")
    }

    private static func classify(_ raw: String) -> Kind {
        let message = raw.lowercased()
        if message.contains("ssh host fingerprint changed")
            || message.contains("host key verification failed")
            || message.contains("host key mismatch")
            || message.contains("fingerprint mismatch") {
            return .fingerprint
        }
        if message.contains("timed out") || message.contains("connection timeout")
            || message.contains("ssh handshake did not finish within")
            || message.range(of: #"\bos error (60|110|10060)\b"#, options: .regularExpression) != nil {
            return .timeout
        }
        if message.contains("connection refused")
            || message.range(of: #"\bos error (61|111|10061)\b"#, options: .regularExpression) != nil {
            return .refused
        }
        if !message.contains("proxy authentication") &&
            (message.contains("authentication failed") || message.contains("permission denied (publickey")
             || message.contains("the server rejected these credentials")
             || message.contains("unresolved app-managed secret reference")) {
            return .authentication
        }
        return .unknown
    }

    var title: String {
        switch kind {
        case .refused: L("连接被拒绝")
        case .timeout: L("SSH 连接超时")
        case .authentication: L("SSH 认证失败")
        case .fingerprint: L("SSH 主机指纹不符")
        case .unknown: L("SSH 连接失败")
        case .serviceUnavailable: L("无法获取 SSH 连接结果")
        }
    }

    var nextStep: String {
        switch kind {
        case .refused: L("请检查主机地址、端口和 SSH 服务。")
        case .timeout: L("请检查网络、VPN 或跳板机是否可达，再试一次。")
        case .authentication: L("请核对 SSH 用户名、密码或密钥配置后再连接。")
        case .fingerprint: L("请向服务器管理员核对当前指纹，确认后再连接。")
        case .unknown: L("请核对主机配置后再试一次。")
        case .serviceUnavailable: L("请查看诊断详情并检查所选服务是否可用。")
        }
    }

    var details: String? {
        let lines = [raw, traceID.map { L("追踪 ID \($0)") }].compactMap { $0 }
        return lines.isEmpty ? nil : lines.joined(separator: "\n\n")
    }
}

struct SSHFailureSummary: View {
    let failure: SSHConnectionFailure
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(failure.title)
                .font(.callout.weight(.semibold))
                .accessibilityIdentifier(identifier)
            Text(failure.nextStep)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SSHFailureDetailsButton: View {
    let failure: SSHConnectionFailure
    let identifier: String
    @State private var disclosed = false
    @State private var copied = false

    var body: some View {
        if let details = failure.details {
            Button(L("详情")) {
                copied = false
                disclosed = true
            }
            .accessibilityIdentifier("\(identifier)-details")
            .popover(isPresented: $disclosed) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("诊断详情")).font(.headline)
                    ScrollView {
                        Text(details)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("\(identifier)-raw")
                    }
                    .frame(maxHeight: 180)
                    Button(copied ? L("已复制") : L("复制详情")) {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        copied = pasteboard.setString(details, forType: .string)
                    }
                    .accessibilityIdentifier("\(identifier)-copy")
                }
                .padding(12)
                .frame(width: 320, alignment: .leading)
            }
        }
    }
}

struct TerminalSSHFailureActions: View {
    let session: TerminalSession
    let workspace: Workspace
    let failure: SSHConnectionFailure
    let identifier: String
    let onHostAction: ((HostAction) -> Void)?

    var body: some View {
        if let onHostAction, session.localTroubleshootingHost(in: workspace) != nil {
            if workspace.canWriteHosts {
                Button(L("编辑主机")) {
                    guard workspace.canWriteHosts, let host = session.localTroubleshootingHost(in: workspace) else { return }
                    onHostAction(.edit(host))
                }
                .accessibilityIdentifier("\(identifier)-edit-host")
            }
            if failure.kind == .fingerprint, workspace.canCheckFingerprint {
                Button(L("检查主机指纹")) {
                    guard workspace.canCheckFingerprint, let host = session.localTroubleshootingHost(in: workspace) else { return }
                    onHostAction(.fingerprint(host))
                }
                .accessibilityIdentifier("\(identifier)-fingerprint")
            }
        }
    }
}
