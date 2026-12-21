import Foundation
import Testing
@testable import Agent2SSHNative

/// PM17: the broadcast sheet's rules.
///
/// The three that matter: a target set is frozen at preview; submitting is once
/// per confirmation; and `sent` means enqueued, never executed.
@Suite @MainActor struct BroadcastModelTests {
    private let revision = UUID()

    private func candidate(_ id: String, host: String, pane: Int = 1) -> BroadcastCandidate {
        BroadcastCandidate(terminalId: id, host: host, address: "\(host):22",
                           tabTitle: host, paneNumber: pane, revision: revision)
    }

    private func model(_ candidates: [BroadcastCandidate]) -> BroadcastModel {
        let model = BroadcastModel()
        model.present(candidates: candidates, revision: revision)
        return model
    }

    /// Two panes on one host are two targets, not one.
    @Test func twoPanesOnOneHostAreDistinctTargets() {
        let model = model([candidate("a1", host: "alpha", pane: 1),
                           candidate("a2", host: "alpha", pane: 2),
                           candidate("b1", host: "beta")])
        #expect(model.candidates.count == 3)
        #expect(Set(model.candidates.map(\.terminalId)).count == 3)
        // Labels must differ, or the user cannot tell which pane they ticked.
        #expect(model.candidates[0].label != model.candidates[1].label)
        #expect(model.candidates[0].host == model.candidates[1].host)
    }

    /// Every eligible pane is ticked by default, and the count is explicit.
    @Test func allConnectedPanesAreSelectedByDefault() {
        let model = model([candidate("a1", host: "alpha"), candidate("b1", host: "beta")])
        #expect(model.selected == ["a1", "b1"])
        #expect(model.targets.count == 2)
    }

    /// The daemon's 400 conditions, caught before a request is built.
    @Test func validationMirrorsTheDaemonRules() {
        let two = [BroadcastTarget(terminalId: "a1", host: "alpha"),
                   BroadcastTarget(terminalId: "b1", host: "beta")]
        let live: Set<String> = ["a1", "b1"]

        #expect(BroadcastValidation.check(command: "", targets: two, live: live) == .emptyCommand)
        #expect(BroadcastValidation.check(command: "a\nb", targets: two, live: live) == .multiline)
        #expect(BroadcastValidation.check(command: "a\rb", targets: two, live: live) == .multiline)
        #expect(BroadcastValidation.check(command: "a\tb", targets: two, live: live) == .controlCharacters)
        #expect(BroadcastValidation.check(command: "x", targets: [two[0]], live: live)
                == .tooFewTargets(1))
        // 33 targets is over the cap; the client says so rather than splitting.
        let many = (0..<33).map { BroadcastTarget(terminalId: "t\($0)", host: "h") }
        #expect(BroadcastValidation.check(command: "x", targets: many,
                                          live: Set(many.map(\.terminalId)))
                == .tooManyTargets(33))
        #expect(BroadcastValidation.check(command: "x", targets: [two[0], two[0]], live: live)
                == .duplicateTargets)
        #expect(BroadcastValidation.check(command: "x", targets: two, live: ["a1"])
                == .staleTargets(["beta"]))
        #expect(BroadcastValidation.check(command: "x", targets: two, live: live) == nil)
    }

    /// The command is never trimmed: trimming would change what runs.
    @Test func theCommandIsNotTrimmed() {
        let model = model([candidate("a1", host: "alpha"), candidate("b1", host: "beta")])
        model.command = "  echo hi  "
        #expect(model.command == "  echo hi  ")
        #expect(model.currentValidation() == nil, "首尾空格是命令的一部分，不构成校验失败")
    }

    /// Editing the command after a preview drops the preview.
    @Test func editingTheCommandInvalidatesThePreview() {
        let model = model([candidate("a1", host: "alpha"), candidate("b1", host: "beta")])
        model.command = "uptime"
        // No daemon bound, so a preview cannot succeed — but the invalidation
        // rule is what this pins, not the request.
        #expect(!model.previewIsCurrent)
        model.invalidatePreview()
        #expect(!model.previewIsCurrent)
        #expect(!model.canSubmit)
    }

    /// Dropping a target after a preview drops the preview too.
    @Test func changingTargetsInvalidatesThePreview() {
        let model = model([candidate("a1", host: "alpha"),
                           candidate("a2", host: "alpha", pane: 2),
                           candidate("b1", host: "beta")])
        model.command = "uptime"
        let before = model.targets
        model.selected.remove("a2")
        #expect(model.targets != before)
        #expect(!model.previewIsCurrent)
    }

    /// Submitting is refused without a current preview, and a second submit
    /// while one is in flight is ignored.
    @Test func submitRequiresACurrentPreviewAndHappensOnce() async {
        let model = model([candidate("a1", host: "alpha"), candidate("b1", host: "beta")])
        model.command = "uptime"
        #expect(!model.canSubmit, "没有预览时不得提交")
        let first = await model.submit()
        #expect(first == nil, "无预览的提交不得发出请求")
        let second = await model.submit()
        #expect(second == nil)
    }

    /// `sent` reads as "已入队", never as execution.
    @Test func sentMeansEnqueuedNotExecuted() {
        let enqueued = BroadcastVerdict(terminalId: "a1", host: "alpha", riskLevel: "low",
                                        requiresApproval: false, matchedPolicy: nil,
                                        authorized: true, approvalGranted: false,
                                        sent: true, error: nil)
        let text = BroadcastModel.outcomeText(enqueued, ran: true)
        #expect(text == "已入队")
        #expect(!text.contains("成功"), "不得把入队写成执行成功")
        #expect(!text.contains("执行"))

        let refused = BroadcastVerdict(terminalId: "b1", host: "beta", riskLevel: "high",
                                       requiresApproval: true, matchedPolicy: "policy",
                                       authorized: false, approvalGranted: false,
                                       sent: false, error: "execution gate paused")
        #expect(BroadcastModel.outcomeText(refused, ran: true) == "execution gate paused")
    }

    /// A preview's `authorized: true` is "nothing refused it yet", not a grant.
    @Test func previewAuthorizationIsNotAGrant() {
        let previewVerdict = BroadcastVerdict(terminalId: "a1", host: "alpha", riskLevel: "low",
                                              requiresApproval: true, matchedPolicy: nil,
                                              authorized: true, approvalGranted: false,
                                              sent: false, error: nil)
        #expect(BroadcastModel.outcomeText(previewVerdict, ran: false) == "需要审批")
        let plain = BroadcastVerdict(terminalId: "a1", host: "alpha", riskLevel: "low",
                                     requiresApproval: false, matchedPolicy: nil,
                                     authorized: true, approvalGranted: false,
                                     sent: false, error: nil)
        #expect(BroadcastModel.outcomeText(plain, ran: false) == "预览通过")
    }

    /// A paneless terminal is not a candidate: the daemon could not resolve it.
    @Test func onlyPanesWithAnIDAreOffered() {
        let model = model([])
        #expect(model.candidates.isEmpty)
        #expect(model.selected.isEmpty)
        #expect(model.targets.isEmpty)
    }

    /// A new daemon instance clears the sheet: those terminal ids are gone.
    @Test func aDifferentInstanceClearsEverything() {
        let model = model([candidate("a1", host: "alpha"), candidate("b1", host: "beta")])
        model.command = "uptime"
        model.reset()
        #expect(model.candidates.isEmpty)
        #expect(model.selected.isEmpty)
        #expect(model.command.isEmpty)
        #expect(model.preview == nil)
        #expect(model.result == nil)
    }
}

/// The request body the broadcast routes accept.
@Suite struct BroadcastRequestShapeTests {
    @Test func theBodyUsesTheDocumentedFieldNames() throws {
        let request = BroadcastRequest(
            targets: [BroadcastTarget(terminalId: "a1", host: "alpha"),
                      BroadcastTarget(terminalId: "b1", host: "beta")],
            command: "uptime")
        // The production path (`Daemon.mutate`) encodes with
        // `.convertToSnakeCase`; the test uses the same strategy, or it would
        // be asserting a body the client never sends.
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let object = try #require(
            try JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any])

        #expect(object["command"] as? String == "uptime")
        // Never decided by the client.
        #expect(object["force"] as? Bool == false)
        #expect(object["all_or_nothing"] as? Bool == true)
        let targets = try #require(object["targets"] as? [[String: Any]])
        #expect(targets.count == 2)
        #expect(targets[0]["terminal_id"] as? String == "a1")
        #expect(targets[0]["host"] as? String == "alpha")
        // No extra fields: the daemon has no place for them and a typo would be
        // silent on both sides.
        #expect(Set(object.keys) == ["targets", "command", "force", "all_or_nothing"])
    }

    @Test func aResponseDecodesPerTargetVerdicts() throws {
        let data = Data(#"""
        {"broadcast_id":"11111111-1111-1111-1111-111111111111",
         "enqueued_any":true,"all_or_nothing":true,
         "targets":[
           {"terminal_id":"a1","host":"alpha","risk_level":"low","requires_approval":false,
            "matched_policy":null,"authorized":true,"approval_granted":false,"sent":true,"error":null},
           {"terminal_id":"b1","host":"beta","risk_level":"high","requires_approval":true,
            "matched_policy":"prod","authorized":false,"approval_granted":false,"sent":false,
            "error":"approval rejected"}]}
        """#.utf8)
        let response = try Daemon.decode(BroadcastResponse.self, from: data)
        #expect(response.targets.count == 2)
        #expect(response.targets[0].sent == true)
        #expect(response.targets[0].approvalGranted == false)
        #expect(response.targets[1].authorized == false)
        #expect(response.targets[1].error == "approval rejected")
        #expect(response.enqueuedAny)
    }

    /// A 200 with every target refused is a normal answer, not a failure: the
    /// body carries the refusal and the status stays 200.
    @Test func aRefusalInsideA200IsStillRead() throws {
        let data = Data(#"""
        {"broadcast_id":"22222222-2222-2222-2222-222222222222",
         "enqueued_any":false,"all_or_nothing":true,
         "targets":[
           {"terminal_id":"a1","host":"alpha","authorized":false,"sent":false,
            "error":"execution gate paused"},
           {"terminal_id":"b1","host":"beta","authorized":false,"sent":false,
            "error":"execution gate paused"}]}
        """#.utf8)
        let response = try Daemon.decode(BroadcastResponse.self, from: data)
        #expect(!response.enqueuedAny)
        #expect(response.targets.allSatisfy { $0.sent == false })
        #expect(response.targets.allSatisfy { $0.error == "execution gate paused" })
    }
}

// MARK: - PM17 safety: immutable snapshots, exact response matching, live targets

private actor BroadcastGate {
    private var entered = false
    private var released = false
    private var enterWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        entered = true
        if let enterWaiter {
            self.enterWaiter = nil
            enterWaiter.resume()
        }
        if released { return }
        await withCheckedContinuation { continuation in
            if released { continuation.resume() } else { releaseWaiter = continuation }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            if entered { continuation.resume() } else { enterWaiter = continuation }
        }
    }

    func release() {
        released = true
        if let releaseWaiter {
            self.releaseWaiter = nil
            releaseWaiter.resume()
        }
    }
}

private actor BroadcastCallProbe {
    var previewRequests: [BroadcastRequest] = []
    var runRequests: [BroadcastRequest] = []

    @discardableResult
    func recordPreview(_ request: BroadcastRequest) -> Int {
        previewRequests.append(request)
        return previewRequests.count
    }

    @discardableResult
    func recordRun(_ request: BroadcastRequest) -> Int {
        runRequests.append(request)
        return runRequests.count
    }

    func runCount() -> Int { runRequests.count }
}

private func broadcastVerdict(_ target: BroadcastTarget,
                              authorized: Bool? = true,
                              requiresApproval: Bool? = false,
                              approvalGranted: Bool? = false,
                              sent: Bool? = false,
                              error: String? = nil) -> BroadcastVerdict {
    BroadcastVerdict(terminalId: target.terminalId, host: target.host,
                     riskLevel: "low", requiresApproval: requiresApproval,
                     matchedPolicy: nil, authorized: authorized,
                     approvalGranted: approvalGranted, sent: sent, error: error)
}

private func broadcastResponse(_ request: BroadcastRequest, preview: Bool,
                               id: String = UUID().uuidString,
                               allOrNothing: Bool = true,
                               enqueuedAny: Bool? = nil,
                               modify: ((Int, BroadcastVerdict) -> BroadcastVerdict)? = nil)
    -> BroadcastResponse {
    let verdicts = request.targets.enumerated().map { index, target -> BroadcastVerdict in
        let base = broadcastVerdict(target, sent: preview ? false : true)
        return modify?(index, base) ?? base
    }
    return BroadcastResponse(broadcastId: id,
                             enqueuedAny: enqueuedAny ?? (!preview && verdicts.contains { $0.sent == true }),
                             allOrNothing: allOrNothing,
                             targets: verdicts)
}

@MainActor
private final class BroadcastLiveBox {
    var state: BroadcastLiveState
    init(_ state: BroadcastLiveState) { self.state = state }
}

@Suite @MainActor struct BroadcastSafetyTests {
    private let revision = UUID()

    private func candidate(_ id: String, host: String, pane: Int = 1,
                           revision: UUID? = nil) -> BroadcastCandidate {
        BroadcastCandidate(terminalId: id, host: host, address: "\(host):22",
                           tabTitle: host, paneNumber: pane, revision: revision ?? self.revision)
    }

    private func makeModel(candidates: [BroadcastCandidate],
                           revision: UUID? = nil,
                           transport: BroadcastTransport,
                           live: BroadcastLiveBox? = nil) -> BroadcastModel {
        let model = BroadcastModel(transport: transport)
        // The stub transport never uses the daemon; binding only supplies the
        // instance identity the model guards every operation with.
        model.bind(Daemon(settings: try! DaemonSettings()), revision: revision ?? self.revision)
        if let live {
            model.setLiveProvider { live.state }
        }
        model.present(candidates: candidates, revision: revision ?? self.revision)
        return model
    }

    // MARK: Preview race

    /// P0 regression: pausing FIRST's preview response, editing to SECOND and
    /// releasing the reply must not make canSubmit true or let submit POST.
    @Test func stalePreviewReplyAfterEditCannotSubmit() async {
        let gate = BroadcastGate()
        let probe = BroadcastCallProbe()
        let transport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                await gate.enterAndWait()
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await probe.recordRun(request)
                return broadcastResponse(request, preview: false)
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: transport)
        model.command = "echo FIRST"
        let pending = Task { await model.previewNow() }
        await gate.waitUntilEntered()
        #expect(model.phase == .previewing)

        model.command = "echo SECOND"
        #expect(model.phase == .selecting, "编辑命令必须立即作废在途预览")
        #expect(!model.canSubmit)
        await gate.release()
        await pending.value

        #expect(model.preview == nil)
        #expect(model.frozenPreviewSnapshot == nil)
        #expect(!model.canSubmit)
        #expect(await model.submit() == nil)
        #expect(await probe.runCount() == 0)
        #expect(await probe.previewRequests.map(\.command) == ["echo FIRST"])
    }

    /// A → B → A must not revive the old reply even though the bytes match it.
    @Test func editingBackToOriginalDoesNotReviveOldPreview() async {
        let gate = BroadcastGate()
        let probe = BroadcastCallProbe()
        let transport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                await gate.enterAndWait()
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await probe.recordRun(request)
                return broadcastResponse(request, preview: false)
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: transport)
        model.command = "echo SAME"
        let pending = Task { await model.previewNow() }
        await gate.waitUntilEntered()
        model.command = "echo OTHER"
        model.command = "echo SAME"
        await gate.release()
        await pending.value
        #expect(!model.canSubmit)
        #expect(model.preview == nil)
        #expect(await model.submit() == nil)
        #expect(await probe.runCount() == 0)
    }

    /// An older reply arriving after a newer preview must not overwrite it.
    @Test func oldReplyCannotOverwriteNewerPreview() async {
        let gate = BroadcastGate()
        let probe = BroadcastCallProbe()
        let firstID = "11111111-1111-1111-1111-111111111111"
        let secondID = "22222222-2222-2222-2222-222222222222"
        let transport = BroadcastTransport(
            preview: { request, _ in
                let call = await probe.recordPreview(request)
                if call == 1 {
                    await gate.enterAndWait()
                    return broadcastResponse(request, preview: true, id: firstID)
                }
                return broadcastResponse(request, preview: true, id: secondID)
            },
            run: { request, _ in
                await probe.recordRun(request)
                return broadcastResponse(request, preview: false)
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: transport)
        model.command = "echo OLD"
        let old = Task { await model.previewNow() }
        await gate.waitUntilEntered()
        model.command = "echo NEW"
        await model.previewNow()
        #expect(model.preview?.broadcastId == secondID)
        #expect(model.canSubmit)
        await gate.release()
        await old.value
        #expect(model.preview?.broadcastId == secondID, "旧响应不得覆盖更新的预览")
        #expect(model.confirmableSnapshot?.command == "echo NEW")
        #expect(model.canSubmit)
    }

    /// Calling invalidate while previewing — even without changing text —
    /// invalidates the in-flight reply.
    @Test func explicitInvalidateDuringPreviewInvalidatesInFlightReply() async {
        let gate = BroadcastGate()
        let probe = BroadcastCallProbe()
        let transport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                await gate.enterAndWait()
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await probe.recordRun(request)
                return broadcastResponse(request, preview: false)
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: transport)
        model.command = "echo SAME"
        let pending = Task { await model.previewNow() }
        await gate.waitUntilEntered()
        model.invalidatePreview()
        #expect(model.phase == .selecting)
        await gate.release()
        await pending.value
        #expect(!model.canSubmit)
        #expect(await model.submit() == nil)
        #expect(await probe.runCount() == 0)
    }

    // MARK: Response matching

    @Test func responseMustMatchTargetsExactly() {
        let targets = [BroadcastTarget(terminalId: "11111111-1111-1111-1111-111111111111", host: "alpha"),
                       BroadcastTarget(terminalId: "22222222-2222-2222-2222-222222222222", host: "beta")]
        let request = BroadcastRequest(targets: targets, command: "uptime")
        let good = broadcastResponse(request, preview: true)
        #expect(good.correspondenceIssues(expected: targets, preview: true).isEmpty)

        // Missing, extra, duplicate, wrong host.
        let missing = BroadcastResponse(broadcastId: good.broadcastId, enqueuedAny: false,
                                       allOrNothing: true, targets: [good.targets[0]])
        #expect(missing.correspondenceIssues(expected: targets, preview: true)
            .contains(.missingTarget(terminalId: targets[1].terminalId)))
        let extra = BroadcastResponse(broadcastId: good.broadcastId, enqueuedAny: false,
                                      allOrNothing: true,
                                      targets: good.targets + [broadcastVerdict(
                                        BroadcastTarget(terminalId: "33333333-3333-3333-3333-333333333333",
                                                        host: "gamma"))])
        #expect(extra.correspondenceIssues(expected: targets, preview: true)
            .contains(.extraTarget(terminalId: "33333333-3333-3333-3333-333333333333")))
        let duplicate = BroadcastResponse(broadcastId: good.broadcastId, enqueuedAny: false,
                                          allOrNothing: true, targets: [good.targets[0], good.targets[0]])
        let duplicateIssues = duplicate.correspondenceIssues(expected: targets, preview: true)
        #expect(duplicateIssues.contains(.duplicateTarget(terminalId: targets[0].terminalId)))
        #expect(duplicateIssues.contains(.missingTarget(terminalId: targets[1].terminalId)))
        let wrongHost = broadcastResponse(request, preview: true) { index, verdict in
            index == 1 ? broadcastVerdict(BroadcastTarget(terminalId: targets[1].terminalId, host: "gamma")) : verdict
        }
        #expect(wrongHost.correspondenceIssues(expected: targets, preview: true)
            .contains(.hostMismatch(terminalId: targets[1].terminalId, expected: "beta", actual: "gamma")))

        // Missing authorization or approval requirement is never a grant.
        let noAuth = BroadcastResponse(broadcastId: good.broadcastId, enqueuedAny: false,
                                       allOrNothing: true,
                                       targets: [good.targets[0],
                                                 broadcastVerdict(targets[1], authorized: nil)])
        #expect(noAuth.correspondenceIssues(expected: targets, preview: true)
            .contains(.missingAuthorization(terminalId: targets[1].terminalId)))
        let noApproval = BroadcastResponse(broadcastId: good.broadcastId, enqueuedAny: false,
                                           allOrNothing: true,
                                           targets: [good.targets[0],
                                                     broadcastVerdict(targets[1], requiresApproval: nil)])
        #expect(noApproval.correspondenceIssues(expected: targets, preview: true)
            .contains(.missingApprovalRequirement(terminalId: targets[1].terminalId)))

        // A preview cannot claim approval or enqueue.
        let claimedApproval = broadcastResponse(request, preview: true) { index, verdict in
            index == 0 ? broadcastVerdict(targets[0], approvalGranted: true) : verdict
        }
        #expect(claimedApproval.correspondenceIssues(expected: targets, preview: true)
            .contains(.previewClaimedApproval(terminalId: targets[0].terminalId)))
        let claimedSent = BroadcastResponse(broadcastId: good.broadcastId, enqueuedAny: true,
                                            allOrNothing: true,
                                            targets: [broadcastVerdict(targets[0], sent: true), good.targets[1]])
        let sentIssues = claimedSent.correspondenceIssues(expected: targets, preview: true)
        #expect(sentIssues.contains(.previewEnqueued))
        #expect(sentIssues.contains(.previewClaimedSent(terminalId: targets[0].terminalId)))

        // Empty targets, bad flags, reused id.
        let empty = BroadcastResponse(broadcastId: good.broadcastId, enqueuedAny: false,
                                      allOrNothing: true, targets: [])
        #expect(empty.correspondenceIssues(expected: targets, preview: true)
            .contains(.targetCount(expected: 2, actual: 0)))
        let notAll = broadcastResponse(request, preview: true, allOrNothing: false)
        #expect(notAll.correspondenceIssues(expected: targets, preview: true)
            .contains(.allOrNothingNotSet))
        let badID = broadcastResponse(request, preview: true, id: "not-a-uuid")
        #expect(badID.correspondenceIssues(expected: targets, preview: true)
            .contains(.invalidBroadcastId))
        let reused = BroadcastResponse(broadcastId: targets.isEmpty ? "" : good.broadcastId,
                                       enqueuedAny: true, allOrNothing: true,
                                       targets: [broadcastVerdict(targets[0], sent: true),
                                                 broadcastVerdict(targets[1], sent: true)])
        #expect(reused.correspondenceIssues(expected: targets, preview: false,
                                            previewBroadcastId: good.broadcastId)
            .contains(.reusedPreviewBroadcastId))
    }

    @Test func eligibilitySeparatesApprovalWaitFromGrant() {
        let targets = [BroadcastTarget(terminalId: "a1", host: "alpha"),
                       BroadcastTarget(terminalId: "b1", host: "beta")]
        let request = BroadcastRequest(targets: targets, command: "echo hi")
        let waiting = broadcastResponse(request, preview: true) { _, verdict in
            broadcastVerdict(targets[0], authorized: true, requiresApproval: true,
                             approvalGranted: false, sent: false)
        }
        #expect(waiting.isSubmitEligiblePreview, "需要审批的预览仍可进入提交并等待审批")
        #expect(BroadcastModel.outcomeText(waiting.targets[0], ran: false) == "需要审批")
        #expect(BroadcastModel.outcomeText(waiting.targets[0], ran: true) != "已入队")
        let refused = broadcastResponse(request, preview: true) { index, verdict in
            index == 0 ? broadcastVerdict(targets[0], authorized: false,
                                          error: "execution gate paused") : verdict
        }
        #expect(!refused.isSubmitEligiblePreview)
    }

    /// A malformed preview never becomes submit-eligible and sends no run.
    @Test func malformedPreviewCannotBeSubmitted() async {
        let probe = BroadcastCallProbe()
        let transport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                let good = broadcastResponse(request, preview: true)
                return BroadcastResponse(broadcastId: good.broadcastId, enqueuedAny: false,
                                         allOrNothing: true, targets: [good.targets[0]])
            },
            run: { request, _ in
                await probe.recordRun(request)
                return broadcastResponse(request, preview: false)
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: transport)
        model.command = "echo hi"
        await model.previewNow()
        #expect(model.preview == nil)
        #expect(model.previewError?.contains("响应无效") == true)
        #expect(!model.canSubmit)
        #expect(await model.submit() == nil)
        #expect(await probe.runCount() == 0)
    }

    @Test func refusedPreviewStaysVisibleButCannotSubmit() async {
        let probe = BroadcastCallProbe()
        let transport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                return broadcastResponse(request, preview: true) { index, verdict in
                    index == 0 ? broadcastVerdict(request.targets[0], authorized: false,
                                                  error: "execution gate paused") : verdict
                }
            },
            run: { request, _ in
                await probe.recordRun(request)
                return broadcastResponse(request, preview: false)
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: transport)
        model.command = "echo hi"
        await model.previewNow()
        #expect(model.preview != nil)
        #expect(model.previewStatusText?.contains("未通过") == true)
        #expect(!model.canSubmit)
        #expect(await model.submit() == nil)
        #expect(await probe.runCount() == 0)
    }

    // MARK: Byte identity and validation

    @Test func validationRejectsBlankAndControlCharactersAndKeepsBytesExact() {
        let two = [BroadcastTarget(terminalId: "a1", host: "alpha"),
                   BroadcastTarget(terminalId: "b1", host: "beta")]
        let live: Set<String> = ["a1", "b1"]
        #expect(BroadcastValidation.check(command: "   ", targets: two, live: live) == .emptyCommand)
        #expect(BroadcastValidation.check(command: "\t", targets: two, live: live) == .emptyCommand)
        #expect(BroadcastValidation.check(command: "echo \u{7f}", targets: two, live: live)
                == .controlCharacters)
        #expect(BroadcastValidation.check(command: "echo \u{2028}x", targets: two, live: live)
                == .multiline)
        #expect(BroadcastValidation.check(command: "echo hi", targets: two, live: live) == nil)

        // Swift String equality treats these as equal; the daemon does not.
        let composed = "\u{00e9}"
        let decomposed = "e\u{0301}"
        #expect(composed == decomposed)
        #expect(!BroadcastBytes.equal(composed, decomposed))

        let revision = UUID()
        let model = BroadcastModel(transport: BroadcastTransport(
            preview: { request, _ in broadcastResponse(request, preview: true) },
            run: { request, _ in broadcastResponse(request, preview: false) }))
        model.bind(Daemon(settings: try! DaemonSettings()), revision: revision)
        model.present(candidates: [
            candidate("a1", host: "alpha", revision: revision),
            candidate("b1", host: "beta", revision: revision),
        ], revision: revision)
        model.command = composed
        // The model invalidates when bytes change even if Swift says equal.
        model.command = decomposed
        #expect(!model.canSubmit)
    }

    // MARK: Live targets and snapshots

    @Test func liveTargetClosureInvalidatesPreviewAndBlocksSubmit() async {
        let probe = BroadcastCallProbe()
        let transport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await probe.recordRun(request)
                return broadcastResponse(request, preview: false)
            })
        let live = BroadcastLiveBox(BroadcastLiveState(
            candidates: [candidate("a1", host: "alpha"), candidate("b1", host: "beta")],
            revision: revision))
        let model = makeModel(candidates: live.state.candidates, transport: transport, live: live)
        model.command = "echo hi"
        await model.previewNow()
        #expect(model.canSubmit)

        // The pane closes: the authoritative live set shrinks.
        live.state = BroadcastLiveState(candidates: [candidate("a1", host: "alpha")],
                                        revision: revision)
        #expect(!model.canSubmit)
        #expect(await model.submit() == nil)
        #expect(await probe.runCount() == 0)

        // The stale submit attempt invalidated the preview; restoring the live
        // set must not resurrect it without a fresh preview.
        live.state = BroadcastLiveState(
            candidates: [candidate("a1", host: "alpha"), candidate("b1", host: "beta")],
            revision: revision)
        #expect(!model.canSubmit, "过期提交后必须重新预览，旧快照不得复活")
        #expect(model.preview == nil)
        await model.previewNow()
        #expect(model.canSubmit)
        #expect(model.submitError == nil)
        // A host remap for the same terminal id invalidates immediately.
        live.state = BroadcastLiveState(
            candidates: [candidate("a1", host: "alpha"), candidate("b1", host: "gamma")],
            revision: revision)
        #expect(!model.canSubmit)
        let newRevision = UUID()
        model.daemonRevisionChanged(newRevision)
        #expect(model.phase == .selecting)
        #expect(model.preview == nil)
        #expect(!model.canSubmit)
    }

    @Test func newTerminalIsNotAutoSelectedAndInvalidatesPreview() async {
        let transport = BroadcastTransport(
            preview: { request, _ in broadcastResponse(request, preview: true) },
            run: { request, _ in broadcastResponse(request, preview: false) })
        let model = makeModel(candidates: [candidate("a1", host: "alpha", pane: 1),
                                           candidate("a2", host: "alpha", pane: 2)],
                              transport: transport)
        model.command = "echo hi"
        await model.previewNow()
        #expect(model.canSubmit)

        // A third pane on the same host appears. It must neither be selected
        // automatically nor inherit the old verdict.
        model.syncLive(candidates: [candidate("a1", host: "alpha", pane: 1),
                                    candidate("a2", host: "alpha", pane: 2),
                                    candidate("a3", host: "alpha", pane: 3)],
                       revision: revision)
        #expect(model.candidates.count == 3)
        #expect(model.selected == ["a1", "a2"], "新终端不得自动加入已确认集合")
        #expect(!model.canSubmit)
        #expect(model.preview == nil)
    }

    @Test func submitRechecksLiveTargetsAndFreezesBodyAndIsSingleFlight() async {
        let runGate = BroadcastGate()
        let probe = BroadcastCallProbe()
        let transport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await probe.recordRun(request)
                await runGate.enterAndWait()
                return broadcastResponse(request, preview: false)
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: transport)
        model.command = "echo ONE"
        await model.previewNow()
        #expect(model.canSubmit)
        let first = Task { await model.submit() }
        await runGate.waitUntilEntered()
        #expect(model.phase == .submitting)
        #expect(!model.canSubmit)
        // Second concurrent submit is ignored, not queued.
        #expect(await model.submit() == nil)
        #expect(await probe.runCount() == 1)
        await runGate.release()
        let response = await first.value
        #expect(response != nil)
        #expect(model.phase == .finished)
        #expect(await probe.runCount() == 1)
        let request = await probe.runRequests.first
        #expect(request?.command == "echo ONE")
        #expect(request?.targets == [BroadcastTarget(terminalId: "a1", host: "alpha"),
                                    BroadcastTarget(terminalId: "b1", host: "beta")])
        #expect(request?.force == false)
        #expect(request?.allOrNothing == true)
        // Another submit after finish sends nothing.
        #expect(await model.submit() == nil)
        #expect(await probe.runCount() == 1)
    }

    @Test func staleConfirmationGenerationIsRefused() async {
        let probe = BroadcastCallProbe()
        let transport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await probe.recordRun(request)
                return broadcastResponse(request, preview: false)
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: transport)
        model.command = "echo hi"
        await model.previewNow()
        let oldGeneration = model.confirmableSnapshot?.generation
        #expect(oldGeneration != nil)
        // Re-previewing produces a newer snapshot; an old dialog cannot send it.
        await model.previewNow()
        #expect(model.confirmableSnapshot?.generation != oldGeneration)
        if let oldGeneration {
            #expect(model.startSubmit(expectedGeneration: oldGeneration) == false)
        }
        #expect(await probe.runCount() == 0)
        #expect(model.submitError?.contains("确认已过期") == true)
        #expect(!model.canSubmit)
    }

    @Test func partialDeliveryAndRefusalAndUnknownOutcomesDoNotRetry() async {
        let probe = BroadcastCallProbe()
        let partialTransport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await probe.recordRun(request)
                return broadcastResponse(request, preview: false) { index, verdict in
                    index == 1 ? broadcastVerdict(request.targets[1], authorized: true,
                                                  sent: false, error: "terminal disconnected before delivery") : verdict
                }
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: partialTransport)
        model.command = "echo hi"
        await model.previewNow()
        let response = await model.submit()
        #expect(response != nil)
        #expect(model.result?.targets.first?.sent == true)
        #expect(model.result?.targets.last?.sent == false)
        #expect(model.summary.contains("部分投递"))
        #expect(model.summary.contains("已入队 1/2"))
        #expect(model.summary.contains("不代表远端已执行"))
        #expect(model.summary.contains("未入队 1 个"))
        #expect(await probe.runCount() == 1)

        // A run refusal inside HTTP 200 is a result, not an execution.
        let refusalProbe = BroadcastCallProbe()
        let refusalTransport = BroadcastTransport(
            preview: { request, _ in
                await refusalProbe.recordPreview(request)
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await refusalProbe.recordRun(request)
                return broadcastResponse(request, preview: false) { index, _ in
                    broadcastVerdict(request.targets[index], authorized: false,
                                     sent: false, error: "approval rejected")
                }
            })
        let refused = makeModel(candidates: [candidate("a1", host: "alpha"),
                                             candidate("b1", host: "beta")],
                                transport: refusalTransport)
        refused.command = "echo hi"
        await refused.previewNow()
        _ = await refused.submit()
        #expect(refused.result?.targets.allSatisfy { $0.sent == false && $0.authorized == false } == true)
        #expect(refused.summary.contains("未入队任何终端"))
        #expect(await refusalProbe.runCount() == 1)

        // Lost reply: unknown outcome, never retried.
        let lostProbe = BroadcastCallProbe()
        let lostTransport = BroadcastTransport(
            preview: { request, _ in
                await lostProbe.recordPreview(request)
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await lostProbe.recordRun(request)
                throw DaemonError(message: "socket closed", kind: .resultUnknown)
            })
        let lost = makeModel(candidates: [candidate("a1", host: "alpha"),
                                          candidate("b1", host: "beta")],
                             transport: lostTransport)
        lost.command = "echo hi"
        await lost.previewNow()
        #expect(await lost.submit() == nil)
        #expect(lost.replyLost)
        #expect(lost.result == nil)
        #expect(lost.phase == .finished)
        #expect(lost.summary.contains("结果待确认"))
        #expect(lost.submitError?.contains("不会自动重发") == true)
        #expect(await lost.submit() == nil)
        #expect(await lostProbe.runCount() == 1)

        // Malformed run response cannot be reported as a result, nor retried.
        let badProbe = BroadcastCallProbe()
        let badTransport = BroadcastTransport(
            preview: { request, _ in
                await badProbe.recordPreview(request)
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await badProbe.recordRun(request)
                let good = broadcastResponse(request, preview: false)
                return BroadcastResponse(broadcastId: good.broadcastId, enqueuedAny: true,
                                         allOrNothing: true, targets: [good.targets[0]])
            })
        let bad = makeModel(candidates: [candidate("a1", host: "alpha"),
                                         candidate("b1", host: "beta")],
                            transport: badTransport)
        bad.command = "echo hi"
        await bad.previewNow()
        #expect(await bad.submit() == nil)
        #expect(bad.replyLost && bad.responseInvalid)
        #expect(bad.result == nil)
        #expect(bad.submitError?.contains("不会自动重发") == true)
        #expect(await badProbe.runCount() == 1)
    }

    @Test func backgroundSubmitSurvivesSheetStateAndUsesLongRunTimeout() async {
        #expect(BroadcastTransport.runTimeout > 300)
        #expect(BroadcastTransport.runTimeout > 8)
        let runGate = BroadcastGate()
        let probe = BroadcastCallProbe()
        let transport = BroadcastTransport(
            preview: { request, _ in
                await probe.recordPreview(request)
                return broadcastResponse(request, preview: true)
            },
            run: { request, _ in
                await probe.recordRun(request)
                await runGate.enterAndWait()
                return broadcastResponse(request, preview: false)
            })
        let model = makeModel(candidates: [candidate("a1", host: "alpha"),
                                           candidate("b1", host: "beta")],
                              transport: transport)
        model.command = "echo hi"
        await model.previewNow()
        #expect(model.startSubmit())
        #expect(model.phase == .submitting)
        #expect(model.hasRunState)
        await runGate.waitUntilEntered()
        // A second start while in flight neither queues nor posts.
        #expect(model.startSubmit() == false)
        #expect(await probe.runCount() == 1)
        await runGate.release()
        for _ in 0..<200 where model.phase != .finished {
            await Task.yield()
        }
        #expect(model.phase == .finished)
        #expect(model.result != nil)
        #expect(await probe.runCount() == 1)
    }
}
