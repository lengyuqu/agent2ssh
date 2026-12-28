import SwiftUI
import AppKit

/// Display and copy only. This reference is never an authorization token or
/// a routing key. Navigation must still validate the presenting workspace.
struct AgentOperationReference: Equatable, Sendable {
    enum Kind: String, Sendable { case approval, task, audit, localRun }
    let kind: Kind
    let id: String
    let service: String?
    let host: String
    let source: String?
    var changeID: String? = nil
    var requestID: String? = nil
    var batchRequestID: String? = nil
    var hosts: [String]? = nil

    var copyText: String {
        var parts: [String: Any] = ["type": kind.rawValue, "id": id]
        if kind == .localRun, let hosts, !hosts.isEmpty {
            parts["hosts"] = hosts
        } else {
            parts["host"] = host
        }
        parts["service_kind"] = service == nil ? "local" : "registered"
        parts["service"] = service
        parts["source"] = source
        parts["change_id"] = changeID
        parts["request_id"] = requestID
        parts["batch_request_id"] = batchRequestID
        guard let data = try? JSONSerialization.data(withJSONObject: parts, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func approval(_ row: Approval, service: String?) -> Self {
        Self(kind: .approval, id: row.id, service: service, host: row.host,
             source: row.context?.source, changeID: row.context?.changeId)
    }

    static func task(_ row: SharedTask, service: String?) -> Self {
        Self(kind: .task, id: row.id, service: service, host: row.host, source: row.source,
             requestID: row.requestId, batchRequestID: row.batchRequestId)
    }

    static func audit(_ row: AuditEntry, service: String?) -> Self {
        Self(kind: .audit, id: row.id, service: service, host: row.host,
             source: row.source, changeID: row.changeId)
    }
}

struct AgentReferenceButton: View {
    let reference: AgentOperationReference
    let identifier: String
    @State private var copied: AgentOperationReference?

    var body: some View {
        Button {
            let value = reference.copyText
            guard !value.isEmpty else { return }
            let board = NSPasteboard.general
            board.clearContents()
            copied = board.setString(value, forType: .string) ? reference : nil
        } label: {
            Image(systemName: copied == reference ? "checkmark" : "doc.on.doc")
                .frame(width: 18, height: 18)
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(copied == reference ? L("已复制") : L("复制操作标识"))
        .help(L("复制服务、目标与标识，不含命令和输出"))
        .task(id: copied?.copyText) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = nil
        }
    }
}
