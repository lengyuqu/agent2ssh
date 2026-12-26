import Foundation
import Testing
@testable import Agent2SSHNative

@Test func readsMultilineSSEWithCRLFAndSplitUTF8() throws {
    var parser = EventStreamParser()
    let input = "\u{FEFF}: ping\r\n\r\nevent: ignored\ndata: {}\n\nevent: agent2ssh\r\ndata: {\"id\":\"中\",\r\ndata: \"event_type\":\"approval_requested\"}\r\n\r\n"
    let events = try input.utf8.compactMap { try parser.consume($0) }
    #expect(events.count == 1)
    #expect(events.first?.id == "中")
    #expect(events.first?.eventType == "approval_requested")
}

@Test func boundedEventDeduplication() {
    var recent = RecentEvents(capacity: 2)
    let writes = ["a", "a", "b", "c", "a"].map { recent.insert($0) }
    #expect(writes == [true, false, true, true, true])

}

@Test func isolatedAddressAndAliasEncoding() throws {
    for (input, expected) in [
        ("127.0.0.8:7723", "http://127.0.0.8:7723"),
        ("0.0.0.0:7724", "http://127.0.0.1:7724"),
        ("[::]:7725", "http://[::1]:7725"),
        ("[::1]:7726", "http://[::1]:7726"),
    ] {
        let settings = try DaemonSettings(environment: ["AGENT2SSH_DAEMON_ADDR": input])
        #expect(settings.baseURL.absoluteString == expected)
    }
    for input in ["8.8.8.8:7722", "localhost:7722/path", "localhost:7722@127.0.0.1:7722", "127.0.0.1:0"] {
        #expect(throws: DaemonError.self) {
            try DaemonSettings(environment: ["AGENT2SSH_DAEMON_ADDR": input])
        }
    }
    #expect(DaemonSettings.pathSegment("中 /+#?") == "%E4%B8%AD%20%2F%2B%23%3F")
}

@Test func typedHTTPErrorKeepsDaemonReasonAndTrace() throws {
    let response = try #require(HTTPURLResponse(url: URL(string: "http://127.0.0.1:18030")!, statusCode: 409,
                                               httpVersion: "1.1", headerFields: ["X-Agent2SSH-Trace-Id": "example"]))
    do {
        try Daemon.check(response, data: Data(#"{"error":"already decided"}"#.utf8))
        Issue.record("An HTTP error was expected")
    } catch let error as DaemonError {
        #expect(error.status == 409)
        #expect(error.message == "already decided")
        #expect(error.traceId == "example")
        #expect(error.kind == .response)
    }
}

@Test @MainActor func approvalsDeduplicateAndStalePendingCannotUndoDecision() throws {
    let store = ReviewStore()
    let data = Data(#"{"id":"card","host":"lab","command":"printf test","risk_level":"high","requested_at":"2026-12-16T12:00:00.012Z","ttl_secs":90,"status":"pending","context":{"source":"mcp","reason":"验证","change_id":"test-1"}}"#.utf8)
    let approval = try Daemon.decode(Approval.self, from: data)
    store.replaceApprovals([approval, approval])
    #expect(store.pending.map(\.id) == ["card"])
    #expect(approval.context?.changeId == "test-1")
    #expect(approval.context?.reason == "验证")
    #expect(approval.expiresAt == APITime.date("2026-12-16T12:01:30.012Z"))
    store.markDecided("card", status: "approved")
    store.replaceApprovals([approval])
    #expect(store.pending.isEmpty)
    #expect(store.status(of: try #require(store.resolved.first)) == "approved")
}

@Test func auditQueryUsesTheDaemonContract() {
    let query = AuditQuery(host: " lab ", agent: "test + edge", search: "中文 + 1", decision: "approved")
    #expect(Dictionary(uniqueKeysWithValues: query.parameters.map { ($0.name, $0.value ?? "") }) == [
        "limit": "5000", "host": "lab", "agent": "test + edge", "search": "中文 + 1", "decision": "approved"
    ])
}

@Test func auditDistinguishesRefusalTerminalDeliveryAndRemoteExit() throws {
    struct Sample {
        let command: String
        let exitCode: Int?
        let decision: String?
        var duration: Int = 1
        var action: String? = nil
        var outcome: String? = nil
        let expectedResult: String
        let expectedExit: Int?
    }
    for sample in [
        Sample(command: "echo example", exitCode: 1, decision: "rejected", expectedResult: "not_executed", expectedExit: nil),
        Sample(command: "echo example", exitCode: 1, decision: "timed_out", expectedResult: "not_executed", expectedExit: nil),
        Sample(command: "echo example", exitCode: 1, decision: "blocked", expectedResult: "not_executed", expectedExit: nil),
        Sample(command: "terminal command false", exitCode: 0, decision: "auto_allowed", duration: 0, expectedResult: "terminal_input", expectedExit: nil),
        Sample(command: "terminal command false", exitCode: nil, decision: "approved", duration: 0,
               action: "terminal_send", outcome: "submitted", expectedResult: "terminal_input", expectedExit: nil),
        Sample(command: "exit 7", exitCode: 7, decision: "auto_allowed", expectedResult: "error", expectedExit: 7),
    ] {
        var wire: [String: Any] = [
            "id": "example", "ts": "2026-12-16T12:00:00Z", "host": "lab", "command": sample.command,
            "duration_ms": sample.duration, "risk_level": "low",
            "outcome": sample.outcome ?? (sample.exitCode == 0 ? "success" : "error"),
        ]
        wire["exit_code"] = sample.exitCode
        wire["action"] = sample.action
        wire["decision"] = sample.decision
        let entry = try Daemon.decode(AuditEntry.self, from: JSONSerialization.data(withJSONObject: wire))
        #expect(entry.result == sample.expectedResult)
        #expect(entry.executionExitCode == sample.expectedExit)
    }
}

@Test func credentialCapabilitiesAreOptInOnCompatibleHealth() throws {
    let old = try Daemon.decode(Health.self, from: Data("""
        {"ok":true,"version":"0.6.0","pid":7,"config_dir":"/fixture"}
        """.utf8))
    let current = try Daemon.decode(Health.self, from: Data("""
        {"ok":true,"version":"0.6.0","pid":7,"config_dir":"/fixture","capabilities":["secrets.unlock","future"]}
        """.utf8))
    #expect(!old.supportsCredentials)
    #expect(current.supportsCredentials)
}

@Test func automaticCredentialsOnlyOfferRecoveryForLegacyStores() throws {
    func status(_ json: String) throws -> CredentialStatus {
        try Daemon.decode(CredentialStatus.self, from: Data(json.utf8))
    }
    let fresh = try status(#"{"initialized":false,"unlocked":false,"automatic":true}"#)
    let open = try status(#"{"initialized":true,"unlocked":true,"automatic":true}"#)
    let legacy = try status(#"{"initialized":true,"unlocked":false,"automatic":true}"#)
    let missing = try status(#"{"initialized":true,"unlocked":false,"automatic":true,"key_missing":true}"#)
    #expect(fresh.ready && fresh.intent == nil)
    #expect(open.ready && open.intent == nil && !open.canRotate)
    #expect(!legacy.ready && legacy.intent == .unlock)
    #expect(!missing.ready && missing.intent == nil)
}

@Test func credentialStatusSelectsIntentWithoutReusingAnSSHAnswer() throws {
    let empty = try Daemon.decode(CredentialStatus.self, from: Data("""
        {"initialized":false,"unlocked":false}
        """.utf8))
    let locked = try Daemon.decode(CredentialStatus.self, from: Data("""
        {"initialized":true,"unlocked":false}
        """.utf8))
    let open = try Daemon.decode(CredentialStatus.self, from: Data("""
        {"initialized":true,"unlocked":true,"migration_warning":"migration warning"}
        """.utf8))
    #expect(empty.intent == .initialize)
    #expect(locked.intent == .unlock)
    #expect(open.intent == nil)
    #expect(open.migrationWarning == "migration warning")
    let fixture = try Daemon.decode(AuthenticationPrompt.List.self, from: Data("""
        {"pending":[
          {"nonce":"a1234567-aaaa","prompt_text":"One-time password:"},
          {"nonce":"b1234567-bbbb","prompt_text":"One-time password:"}
        ],"count":2}
        """.utf8))
    #expect(fixture.pending.map(\.shortID) == ["a1234567", "b1234567"])
    #expect(fixture.pending[0] != fixture.pending[1])
}

@Test func macFix07SemVerCompatibilityRange() {
    for valid in ["0.6.0", "0.6.1", "0.7.0", "0.10.2-rc.1", "0.6.0+build.12"] {
        #expect(Daemon.isCompatibleVersion(valid), "应兼容版本 \(valid)")
    }
    for invalid in ["0.5.9", "0.5.0", "1.0.0", "2.0.0", "0.6", "", "v0.6.0", "abc"] {
        #expect(!Daemon.isCompatibleVersion(invalid), "应拒绝版本 \(invalid)")
    }
}

@Test func macFix07SingleShotHTTPRejectsTruncatedAndOversizedBodies() throws {
    let ok = try SingleShotHTTP.parseResponse(Data("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8))
    #expect(ok.status == 200)
    #expect(ok.body == Data("hello".utf8))

    let chunked = try SingleShotHTTP.parseResponse(
        Data("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n".utf8))
    #expect(chunked.body == Data("hello".utf8))

    // Truncated Content-Length must throw .resultUnknown.
    do {
        _ = try SingleShotHTTP.parseResponse(Data("HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhi".utf8))
        Issue.record("Expected truncated Content-Length to throw resultUnknown")
    } catch let error as DaemonError {
        #expect(error.kind == .resultUnknown)
    }

    // Body exceeding maxBodyBytes must throw .resultUnknown.
    do {
        let header = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n0123456789"
        _ = try SingleShotHTTP.parseResponse(Data(header.utf8), maxBodyBytes: 4)
        Issue.record("Expected oversized Content-Length to throw resultUnknown")
    } catch let error as DaemonError {
        #expect(error.kind == .resultUnknown)
    }
}
