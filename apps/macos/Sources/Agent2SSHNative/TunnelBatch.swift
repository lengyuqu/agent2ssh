import Darwin
import Foundation
import Observation

@MainActor @Observable
final class TunnelBatch {
    struct Rule {
        let id: UUID
        let request: ForwardAddRequest
        let via: String?

        var summary: String {
            let port = request.bindPort == 0 ? L("自动分配") : String(request.bindPort)
            let path = "\(request.direction.flag) :\(port) → \(request.targetHost):\(request.targetPort)"
            return via.map { L("\(path) · 经 \($0)") } ?? path
        }

        func matches(_ rule: ForwardRule) -> Bool {
            !TunnelEditPlanner.claim(request, via: via, rules: [rule], excluding: []).isEmpty
        }
    }

    enum Result {
        case creating
        case created(ForwardRule)
        case failed(String)
        case unknown(String, [UUID])
        case unsent

        var canRetry: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    enum Stage { case editing, reviewing, running, finished }

    let revision: UUID
    let service: String?
    var host: String
    var drafts: [TunnelEditorDraft]
    private(set) var stage: Stage = .editing
    private(set) var plan: [Rule] = []
    private(set) var results: [UUID: Result] = [:]
    private(set) var cancelRequested = false
    private(set) var error: String?

    init(host: String, revision: UUID, service: String?) {
        self.host = host
        self.revision = revision
        self.service = service
        self.drafts = [TunnelEditorDraft(host: host), TunnelEditorDraft(host: host)]
    }

    var retryable: Bool { results.values.contains(where: \.canRetry) }
    var running: Bool { stage == .running }

    func chooseHost(_ host: String) {
        self.host = host
        for index in drafts.indices where drafts[index].via == host { drafts[index].via = "" }
    }

    func validation(of draft: TunnelEditorDraft, hosts: Set<String>, existing: [ForwardRule],
                    listeningPorts: [UUID: Int]) -> String? {
        guard hosts.contains(host) else { return L("请选择隧道所属主机。") }
        guard let rule = makeRule(draft) else { return L("请检查绑定端口和目标端口。") }
        if let issue = TunnelDraft.validate(rule.request) { return issue }
        if let via = rule.via, via == host || !hosts.contains(via) {
            return L("请选择可用的跳板主机。")
        }
        if rule.request.direction == .remote, !Self.isLoopback(rule.request.targetHost) {
            return L("远程转发的目标必须是回环地址。")
        }
        if Self.conflict(rule, existing: existing, listeningPorts: listeningPorts) {
            return L("绑定端口 \(rule.request.bindPort) 已用于另一条隧道。")
        }
        if rule.request.bindPort != 0, drafts.contains(where: { other in
            guard other.id != draft.id, let otherRule = makeRule(other) else { return false }
            return otherRule.request.direction == rule.request.direction
                && otherRule.request.bindPort == rule.request.bindPort
        }) {
            return L("同一方向的批量规则不能重复使用端口 \(rule.request.bindPort)。")
        }
        return nil
    }

    func review(hosts: Set<String>, existing: [ForwardRule], listeningPorts: [UUID: Int]) {
        guard stage == .editing, !drafts.isEmpty, drafts.allSatisfy({
            validation(of: $0, hosts: hosts, existing: existing, listeningPorts: listeningPorts) == nil
        }) else { return }
        plan = drafts.compactMap(makeRule)
        stage = .reviewing
    }

    func reviewRetry() {
        guard stage == .finished, retryable else { return }
        let retryIDs = Set(results.compactMap { $0.value.canRetry ? $0.key : nil })
        plan = drafts.compactMap(makeRule).filter { retryIDs.contains($0.id) }
        stage = .reviewing
        error = nil
    }

    func back() {
        guard stage == .reviewing else { return }
        stage = results.isEmpty ? .editing : .finished
        plan.removeAll()
    }

    func cancel() {
        if running { cancelRequested = true }
    }

    func submit(isCurrent: @MainActor () -> Bool,
                existing: @MainActor () async throws -> [ForwardRule],
                create: @MainActor (Rule) async throws -> ForwardRule) async {
        guard stage == .reviewing, !plan.isEmpty else { return }
        stage = .running
        cancelRequested = false
        error = nil
        let work = plan
        defer {
            for rule in work where results[rule.id] == nil { results[rule.id] = .unsent }
            stage = .finished
        }
        // Previous failures can be replaced by a new receipt. Successful and
        // unknown receipts remain outside the retry plan.
        for rule in work { results.removeValue(forKey: rule.id) }

        guard isCurrent() else {
            error = L("服务或主机已变化。请重新打开批量编辑器。")
            return
        }
        var inventory: [ForwardRule]
        do { inventory = try await existing() }
        catch {
            self.error = error.localizedDescription
            return
        }

        for rule in work {
            guard !cancelRequested else { return }
            guard isCurrent() else {
                error = L("服务或主机已变化。请重新打开批量编辑器。")
                return
            }
            if Self.conflict(rule, existing: inventory, listeningPorts: [:]) {
                results[rule.id] = .failed(L("绑定端口 \(rule.request.bindPort) 已用于另一条隧道。"))
                continue
            }

            results[rule.id] = .creating
            do {
                let created = try await create(rule)
                guard !inventory.contains(where: { $0.id == created.id }), rule.matches(created) else {
                    throw DaemonError(message: L("服务返回的规则与请求不一致。"), kind: .resultUnknown)
                }
                results[rule.id] = .created(created)
                inventory.append(created)
            } catch let failure as DaemonError where Self.isConfirmedFailure(failure) {
                results[rule.id] = .failed(failure.localizedDescription)
            } catch {
                let known = Set(inventory.map(\.id))
                // A matching ID is evidence to inspect, not ownership of a
                // rule that a concurrent client might have created.
                let readback = isCurrent() ? try? await existing() : nil
                let matches = TunnelEditPlanner.claim(rule.request, via: rule.via,
                                                       rules: readback ?? [], excluding: known).map(\.id)
                results[rule.id] = .unknown(error.localizedDescription, matches)
                return
            }
        }
    }

    private func makeRule(_ draft: TunnelEditorDraft) -> Rule? {
        var draft = draft
        draft.host = host
        guard let request = draft.request else { return nil }
        return Rule(id: draft.id, request: request, via: draft.via.isEmpty ? nil : draft.via)
    }

    private static func isConfirmedFailure(_ error: DaemonError) -> Bool {
        // The remote proxy can lose the upstream response. Ambiguous errors
        // are never candidates for retry.
        error.kind == .response && [400, 401, 403, 404, 422, 429].contains(error.status ?? 0)
    }

    private static func conflict(_ rule: Rule, existing: [ForwardRule], listeningPorts: [UUID: Int]) -> Bool {
        let request = rule.request
        guard request.bindPort != 0 else { return false }
        return existing.contains { previous in
            guard previous.direction == request.direction,
                  request.direction == .local || request.host == previous.host else { return false }
            return previous.bindPort == request.bindPort || listeningPorts[previous.id] == request.bindPort
        }
    }

    private static func isLoopback(_ address: String) -> Bool {
        let name = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if name.lowercased() == "localhost" { return true }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, name, &ipv4) == 1 {
            return UInt32(bigEndian: ipv4.s_addr) >> 24 == 127
        }
        var ipv6 = in6_addr()
        guard inet_pton(AF_INET6, name, &ipv6) == 1 else { return false }
        return withUnsafeBytes(of: ipv6) { $0.prefix(15).allSatisfy { $0 == 0 } && $0[15] == 1 }
    }
}
