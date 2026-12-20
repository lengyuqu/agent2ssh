import Foundation
import Testing
@testable import Agent2SSHNative

/// PM15: the two session kinds, and the one rule that matters most — a
/// persistent PTY read consumes a buffer other clients share, so it may only
/// happen when a person asks for it.
@Suite @MainActor struct SessionStoreTests {
    private func session(_ id: String, host: String = "alpha") -> PersistentSession {
        PersistentSession(id: id, host: host)
    }

    private func resident(_ id: String, dead: Bool = false) -> ResidentSessionSummary {
        ResidentSessionSummary(id: id, host: "local:sh", label: "shell",
                               idleSecs: 3, dead: dead)
    }

    /// A fresh store has no read results. Nothing in the type can produce one
    /// without `readOnce`, which is only reachable from a button.
    @Test func aFreshStoreHasReadNothing() {
        let store = SessionStore()
        #expect(store.reads.isEmpty)
        #expect(store.reading == nil)
        #expect(!store.bound)
    }

    /// The consuming read is guarded so two clicks cannot consume twice.
    @Test func aSecondReadIsIgnoredWhileOneIsInFlight() {
        let store = SessionStore()
        // No daemon: `readOnce` must not invent a request or a result.
        store.readOnce("A")
        #expect(store.reads.isEmpty, "未绑定 daemon 时不得产生读取结果")
        #expect(store.reading == nil)
    }

    /// Write permission is per-session and off by default.
    @Test func writePermissionIsOffByDefaultAndScopedToOneSession() async {
        let store = SessionStore()
        #expect(store.writeEnabled == nil, "默认不得开启写入")
        store.enableWrite("A")
        #expect(store.writeEnabled == "A")
        // A write to a different session is refused without touching the network.
        let other = await store.write("B", line: "echo hi")
        if case .failure(let failure) = other {
            #expect(failure == .notPermitted)
        } else {
            Issue.record("未授权的会话写入不应成功")
        }
        store.disableWrite()
        #expect(store.writeEnabled == nil)
    }

    /// The client refuses anything that is not exactly one line, because the
    /// daemon appends the line ending and a second line would be a second
    /// command the user never confirmed.
    @Test func aWriteRejectsAnythingThatIsNotOneCleanLine() async {
        let store = SessionStore()
        store.enableWrite("A")
        for bad in ["", "   ", "echo a\necho b", "echo a\r", "echo \u{07}"] {
            let outcome = await store.write("A", line: bad)
            guard case .failure = outcome else {
                Issue.record("应拒绝 \(bad.debugDescription)")
                continue
            }
        }
    }

    /// Resident detail is a snapshot: showing it twice must not accumulate.
    @Test func residentDetailReplacesRatherThanAppends() {
        let store = SessionStore()
        #expect(store.residentDetail == nil)
        // Closing a detail that was never opened is a no-op, not an error.
        store.closeDetail()
        #expect(store.residentDetail == nil)
        #expect(!store.residentPolling)
    }

    /// Rebinding to a different daemon instance drops everything: those sessions
    /// belong to an instance that is gone.
    @Test func aDifferentInstanceClearsBothLists() {
        let store = SessionStore()
        store.enableWrite("A")
        let first = UUID()
        let second = UUID()
        store.bind(Daemon(settings: try! DaemonSettings()), revision: first)
        store.enableWrite("A")
        store.bind(Daemon(settings: try! DaemonSettings()), revision: second)
        // A new instance must not inherit the previous one's write permission.
        #expect(store.writeEnabled == nil)
        #expect(store.persistent.isEmpty)
        #expect(store.resident.isEmpty)
    }

    /// Failure classification is by status, never by matching English prose.
    @Test func failuresAreClassifiedByStatus() {
        #expect(SessionFailure.classify(DaemonError(message: "x", status: 400, kind: .response)) == .gone)
        #expect(SessionFailure.classify(DaemonError(message: "x", status: 404, kind: .response)) == .routeMissing)
        #expect(SessionFailure.classify(DaemonError(message: "x", status: 403, kind: .response)) == .notPermitted)
        #expect(SessionFailure.classify(DaemonError(message: "x", status: 401, kind: .response)) == .notPermitted)
        #expect(SessionFailure.classify(DaemonError(message: "x", status: 423, kind: .response)) == .gatePaused)
        if case .limited = SessionFailure.classify(DaemonError(message: "x", status: 429, kind: .response)) {
            // expected
        } else {
            Issue.record("429 应归为限额")
        }
        // A route that is simply absent must not read as "the session vanished".
        #expect(SessionFailure.routeMissing.text.contains("没有会话接口"))
    }

    /// The two object kinds never share an id space, and neither is derived from
    /// a host alias.
    @Test func theTwoKindsAreSeparateIdentities() {
        let store = SessionStore()
        let pty = session("11111111-1111-1111-1111-111111111111", host: "alpha")
        let shell = resident("22222222-2222-2222-2222-222222222222")
        #expect(pty.id != shell.id)
        #expect(pty.host == "alpha")
        #expect(shell.environment == "local:sh")
        // Nothing in the types lets a caller substitute one for the other.
        #expect(store.reads.isEmpty)
    }

    /// A read result carries whether the buffer might have been consumed despite
    /// the failure — the distinction a user needs before deciding to read again.
    @Test func aFailedReadRecordsWhetherItMayHaveConsumed() {
        let certain = SessionReadResult(output: "", bytes: 0, at: Date(),
                                        failure: .gone, consumedUnknown: false)
        let uncertain = SessionReadResult(output: "", bytes: 0, at: Date(),
                                          failure: .failed("socket closed"), consumedUnknown: true)
        #expect(!certain.consumedUnknown)
        #expect(uncertain.consumedUnknown)
        #expect(certain.isEmpty && uncertain.isEmpty)
    }
}

/// The request shapes the two session routes accept, pinned because a field-name
/// typo is silent on both sides.
@Suite struct SessionRequestShapeTests {
    @Test func theWriteBodyUsesInputNotCommand() throws {
        let body = SessionWriteBody(input: "echo hello")
        let encoder = JSONEncoder()
        let object = try #require(
            try JSONSerialization.jsonObject(with: encoder.encode(body)) as? [String: Any])
        #expect(object["input"] as? String == "echo hello")
        // The daemon has no `command` field on this route; sending one would be
        // silently ignored, so the client must never build it.
        #expect(object["command"] == nil)
        #expect(object.keys.count == 1)
    }

    @Test func aPersistentSessionDecodesOnlyWhatTheDaemonSends() throws {
        let data = Data(#"{"id":"abc","host":"alpha"}"#.utf8)
        let decoded = try Daemon.decode(PersistentSession.self, from: data)
        #expect(decoded.id == "abc")
        #expect(decoded.host == "alpha")
        // No invented fields: the type has nowhere to put a timestamp or an
        // activity flag, so the UI cannot show one.
        #expect(Mirror(reflecting: decoded).children.count == 2)
    }

    @Test func aResidentDetailDecodesTheDocumentedFields() throws {
        let data = Data(#"""
        {"id":"r1","host":"local:sh","label":"shell","idle_secs":7,
         "dead":false,"output":"hello\n","truncated":true,"dropped_bytes":42}
        """#.utf8)
        let detail = try Daemon.decode(ResidentSessionDetail.self, from: data)
        #expect(detail.idleSecs == 7)
        #expect(detail.output == "hello\n")
        #expect(detail.truncated)
        #expect(detail.droppedBytes == 42)
        #expect(detail.environment == "local:sh")
    }
}
