import Foundation
import Testing
@testable import Agent2SSHNative

@MainActor
struct TunnelBatchTests {
    private let hosts: Set<String> = ["target", "jump"]

    @Test func validatesDirectionsAndPortsAndPreviewsWithoutDispatch() {
        let batch = makeBatch([0, 0])
        batch.drafts[1].via = "jump"
        #expect(batch.drafts.allSatisfy { batch.validation(of: $0, hosts: hosts, existing: [], listeningPorts: [:]) == nil })
        batch.drafts[1].direction = .remote
        batch.drafts[1].targetHost = "example.invalid"
        #expect(batch.validation(of: batch.drafts[1], hosts: hosts, existing: [], listeningPorts: [:]) != nil)
        batch.drafts[1].targetHost = "[::1]"
        batch.review(hosts: hosts, existing: [], listeningPorts: [:])
        #expect(batch.stage == .reviewing)
        #expect(batch.plan.count == 2)
        #expect(batch.plan[1].via == "jump")
        #expect(batch.results.isEmpty)
        batch.back()
        #expect(batch.stage == .editing)
        #expect(batch.results.isEmpty)
    }

    @Test func keepsSuccessesAndRetriesOnlyConfirmedFailures() async {
        let batch = makeBatch([0, 12345, 0, 0])
        batch.review(hosts: hosts, existing: [], listeningPorts: [:])
        let planned = batch.plan
        var inventory: [ForwardRule] = []
        await batch.submit(isCurrent: { true }, existing: { inventory }, create: { rule in
            if rule.id == planned[1].id {
                throw DaemonError(message: "address in use", status: 400, kind: .response)
            }
            let written = self.receipt(for: rule)
            inventory.append(written)
            if rule.id == planned[2].id {
                throw DaemonError(message: "connection lost", kind: .resultUnknown)
            }
            return written
        })
        guard case .created(let first) = batch.results[planned[0].id],
              case .failed = batch.results[planned[1].id],
              case .unknown(_, let matches) = batch.results[planned[2].id],
              case .unsent = batch.results[planned[3].id] else {
            Issue.record("Unexpected receipts")
            return
        }
        #expect(matches == [inventory[1].id])
        batch.reviewRetry()
        #expect(batch.plan.map(\.id) == [planned[1].id])
        await batch.submit(isCurrent: { true }, existing: { inventory }, create: { self.receipt(for: $0) })
        guard case .created(let previous) = batch.results[planned[0].id],
              case .unknown = batch.results[planned[2].id],
              case .unsent = batch.results[planned[3].id] else {
            Issue.record("Retry replaced an unrelated receipt")
            return
        }
        #expect(previous.id == first.id)
        #expect(!batch.retryable)
    }

    @Test func cancellationCollectsCurrentReceiptAndPreventsAnotherSend() async {
        let batch = makeBatch([0, 0, 0])
        batch.review(hosts: hosts, existing: [], listeningPorts: [:])
        let ids = batch.plan.map(\.id)
        var sent: [UUID] = []
        await batch.submit(isCurrent: { true }, existing: { [] }, create: { rule in
            sent.append(rule.id)
            batch.cancel()
            return self.receipt(for: rule)
        })
        #expect(sent == [ids[0]])
        guard case .created = batch.results[ids[0]], case .unsent = batch.results[ids[1]],
              case .unsent = batch.results[ids[2]] else {
            Issue.record("Cancellation discarded the live receipt or sent another rule")
            return
        }
        #expect(!batch.retryable)
    }

    @Test func detectsLiveConflictAndRechecksThereBeforeSending() async {
        let batch = makeBatch([12345, 12345])
        #expect(batch.validation(of: batch.drafts[0], hosts: hosts, existing: [], listeningPorts: [:]) != nil)
        batch.drafts[1].bindPort = "0"
        let live = ForwardRule(id: UUID(), host: "another host", direction: .local, bindPort: 0,
                               targetHost: "localhost", targetPort: 80, name: nil, groupId: nil, via: nil)
        #expect(batch.validation(of: batch.drafts[0], hosts: hosts, existing: [live],
                                 listeningPorts: [live.id: 12345]) != nil)
        batch.review(hosts: hosts, existing: [], listeningPorts: [:])
        let rule = batch.plan[0]
        await batch.submit(isCurrent: { true }, existing: { [self.receipt(for: rule)] }, create: {
            #expect($0.id != rule.id)
            return self.receipt(for: $0)
        })
        guard case .failed = batch.results[rule.id] else { Issue.record("Missing conflict receipt"); return }
    }

    private func makeBatch(_ ports: [Int]) -> TunnelBatch {
        let batch = TunnelBatch(host: "target", revision: UUID(), service: "service")
        batch.drafts = ports.map { port in
            var draft = TunnelEditorDraft(host: batch.host)
            draft.bindPort = String(port)
            draft.targetPort = "8090"
            return draft
        }
        return batch
    }

    private func receipt(for rule: TunnelBatch.Rule) -> ForwardRule {
        ForwardRule(id: UUID(), host: rule.request.host, direction: rule.request.direction,
                    bindPort: rule.request.bindPort, targetHost: rule.request.targetHost,
                    targetPort: rule.request.targetPort, name: nil, groupId: nil, via: rule.via)
    }
}
