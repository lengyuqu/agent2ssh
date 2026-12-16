import SwiftUI

struct TerminalPage: View {
    let workspace: Workspace
    let open: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let session = workspace.terminal {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.host).font(.subheadline.weight(.semibold)).accessibilityIdentifier("terminal-host")
                        if let address = session.address {
                            Text(address).lineLimit(1).foregroundStyle(.secondary)
                        }
                    }
                    Label(session.status, systemImage: session.isClosed ? "circle" : "terminal")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("terminal-status")
                        .help([session.terminalId, session.fingerprintSha256].compactMap { $0 }.joined(separator: " · "))
                    if session.recordingId != nil, !session.isClosed {
                        Label("录制中", systemImage: "record.circle").foregroundStyle(.red)
                    }
                    Spacer(minLength: 5)
                    if session.isClosed {
                        Button("重新打开") { open(session.host) }
                            .disabled(!workspace.available)
                            .accessibilityIdentifier("reopen-terminal")
                    } else {
                        Button("关闭终端") { session.close() }
                            .accessibilityIdentifier("close-terminal")
                    }
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                Divider()
                if let error = session.error {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .textSelection(.enabled)
                            .accessibilityIdentifier("terminal-error")
                        if !session.isClosed {
                            Text("请核对远端输入行。如需清除残留输入，可按 Control-C。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(.orange.opacity(0.12))
                }
                TerminalPane(terminal: session)
                    .id(ObjectIdentifier(session))
                    .clipped()
            } else {
                ContentUnavailableView("终端", systemImage: "terminal",
                                       description: Text("选中主机后，点击「打开终端」。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
