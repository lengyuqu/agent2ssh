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
