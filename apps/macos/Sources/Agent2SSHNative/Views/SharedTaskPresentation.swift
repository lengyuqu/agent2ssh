import Foundation

enum SharedTaskStatusFilter: String, CaseIterable, Identifiable {
    case all, waitingApproval = "waiting_approval", running, failed, unconfirmed
    case queued, cancelling, succeeded, rejected, cancelled

    var id: Self { self }

    var title: String {
        switch self {
        case .all: L("全部状态")
        case .waitingApproval: L("等待审批")
        case .running: L("运行中")
        case .failed: L("失败")
        case .unconfirmed: L("结果待确认")
        case .queued: L("等待执行")
        case .cancelling: L("正在请求停止")
        case .succeeded: L("成功")
        case .rejected: L("已拒绝")
        case .cancelled: L("已取消")
        }
    }

    func includes(_ task: SharedTask) -> Bool {
        if self == .all { return true }
        if task.requiresResultVerification { return self == .unconfirmed }
        return rawValue == task.status
    }
}

struct SharedTaskFilter {
    var search = ""
    var status: SharedTaskStatusFilter = .all

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isActive: Bool { !query.isEmpty || status != .all }

    func includes(_ task: SharedTask) -> Bool {
        guard status.includes(task) else { return false }
        let searchQuery = query
        guard !searchQuery.isEmpty else { return true }
        return [task.id, task.requestId, task.batchRequestId, task.host, task.source].contains {
            $0?.localizedCaseInsensitiveContains(searchQuery) == true
        }
    }

    mutating func reveal(_ task: SharedTask) {
        if !includes(task) { self = Self() }
    }
}

extension SharedTask {
    var requiresResultVerification: Bool { outcomeUnknown || status == "unknown" || status == "timed_out" }
    var presentationStatusTitle: String { requiresResultVerification ? L("结果待确认") : statusTitle }

    static func exactTask(_ id: String, in rows: [Self]) -> Self? {
        let matches = rows.filter { $0.id == id }
        return matches.count == 1 ? matches.first : nil
    }

    static func submissionReceipt(_ id: String, host: String, source: String, in rows: [Self]) -> Self? {
        let matches = rows.filter {
            $0.requestId == id && $0.batchRequestId == nil && $0.host == host && $0.source == source
        }
        return matches.count == 1 ? matches.first : nil
    }
}

/// Task output and result responses include the same task metadata as the list.
struct SharedTaskDetailResponse<Payload: Decodable & Sendable>: Decodable, Sendable {
    let task: SharedTask
    let payload: Payload

    init(from decoder: any Decoder) throws {
        task = try SharedTask(from: decoder)
        payload = try Payload(from: decoder)
    }
}
