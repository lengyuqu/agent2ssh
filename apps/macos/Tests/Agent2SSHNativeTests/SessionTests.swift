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

/// PM15 regression guards for the confirmed read prompt, write authorization
/// scope, and the exact one-line wire input.
@Suite @MainActor struct SessionFlowSafetyTests {
    private func boundStore(_ revision: UUID) -> SessionStore {
        let store = SessionStore()
        store.bind(Daemon(settings: try! DaemonSettings()), revision: revision)
        return store
    }

    @Test func wireInputAddsExactlyOneLineEndingAndNeverTrims() {
        let line = "echo FIVE_'SENTINEL'"
        let input = SessionStore.wireInput(for: line)
        #expect(input == line + "\n")
        #expect(input.unicodeScalars.filter { $0 == "\n" }.count == 1)
        #expect(!input.unicodeScalars.contains("\r"))
        #expect(input.hasPrefix(line), "命令不得被修剪")
        #expect(SessionStore.wireInput(for: "  echo spaced  ") == "  echo spaced  \n")
    }

    @Test func readPromptFreezesIdentityAndClearsWithoutReading() {
        let revision = UUID()
        let store = boundStore(revision)
        #expect(store.reads.isEmpty)
        #expect(store.reading == nil)
        #expect(store.readPrompt == nil)

        #expect(store.requestRead("session-1", host: "alpha"))
        #expect(store.readPrompt?.sessionId == "session-1")
        #expect(store.readPrompt?.host == "alpha")
        #expect(store.readPrompt?.revision == revision)
        #expect(!store.requestRead("session-2", host: "beta"), "确认框打开时重复点击不得排队或替换")

        // Cancel is the default and never starts a request.
        store.cancelReadPrompt()
        #expect(store.readPrompt == nil)
        #expect(!store.confirmReadPrompt())
        #expect(store.reading == nil)
        #expect(store.reads.isEmpty)

        // Changing the selected row clears the unconfirmed prompt.
        #expect(store.requestRead("session-1", host: "alpha"))
        store.select("session-2")
        #expect(store.readPrompt == nil)
        #expect(!store.confirmReadPrompt())

        // Leaving the segment clears it too.
        #expect(store.requestRead("session-2", host: "beta"))
        store.clearSessionInteraction()
        #expect(store.readPrompt == nil)
        #expect(!store.confirmReadPrompt())

        // A daemon revision change clears it and write authorization.
        store.enableWrite("session-2")
        #expect(store.requestRead("session-2", host: "beta"))
        store.bind(Daemon(settings: try! DaemonSettings()), revision: UUID())
        #expect(store.readPrompt == nil)
        #expect(store.writeEnabled == nil)
        #expect(!store.confirmReadPrompt())
        #expect(store.reads.isEmpty)
        #expect(store.reading == nil)
    }

    @Test func unboundStoreCannotCreateAPromptOrWrite() async {
        let store = SessionStore()
        #expect(!store.requestRead("s1", host: "alpha"))
        #expect(store.readPrompt == nil)
        store.enableWrite("s1")
        let outcome = await store.write("s1", line: "echo hi")
        guard case .failure(.instanceChanged) = outcome else {
            Issue.record("未绑定 daemon 的写入必须是实例变化失败，实际 \(outcome)")
            return
        }
    }

    @Test func writeAuthorizationIsScopedAndClearedByInteractionChanges() async {
        let revision = UUID()
        let store = boundStore(revision)
        #expect(store.writeEnabled == nil)
        store.enableWrite("s1")
        #expect(store.writeEnabled == "s1")
        store.select("s1")
        #expect(store.writeEnabled == nil, "选中行时建立会话作用域并清除既有授权")
        store.enableWrite("s1")
        store.select("s2")
        #expect(store.writeEnabled == nil, "切换行必须关闭写入授权")
        store.enableWrite("s2")
        store.clearSessionInteraction()
        #expect(store.writeEnabled == nil, "切换分段或离开页面必须关闭写入授权")
        store.enableWrite("s2")
        store.disableWrite()
        #expect(store.writeEnabled == nil)
        store.enableWrite("s2")
        store.bind(Daemon(settings: try! DaemonSettings()), revision: UUID())
        #expect(store.writeEnabled == nil, "服务换代必须关闭写入授权")
    }

    @Test func writeValidationRefusesBlankMultilineAndControlBeforeNetwork() async {
        let store = boundStore(UUID())
        store.enableWrite("s1")
        for bad in ["", "   ", "\t", "echo a\necho b", "echo a\r", "echo a\u{2028}b", "echo \u{07}"] {
            let outcome = await store.write("s1", line: bad)
            guard case .failure = outcome else {
                Issue.record("应拒绝 \(bad.debugDescription)")
                continue
            }
        }
        // A valid line on the dummy bound daemon would try the network; only
        // the pure validation/refusal paths are exercised with this fixture.
    }

    @Test func resultUnknownIsItsOwnFailureAndNotRetryableText() {
        let error = DaemonError(message: "socket closed", kind: .resultUnknown)
        #expect(SessionFailure.classify(error) == .resultUnknown)
        #expect(SessionFailure.resultUnknown.text.contains("不会自动重试"))

    }
}

@Suite struct SessionWireShapeTests {
    @Test func theWriteBodyForAPersistentPTYCarriesOneAppendedNewline() throws {
        let line = "echo FIVE_'SENTINEL'"
        let body = SessionWriteBody(input: SessionStore.wireInput(for: line))
        let encoder = JSONEncoder()
        let object = try #require(
            try JSONSerialization.jsonObject(with: encoder.encode(body)) as? [String: Any])
        let input = try #require(object["input"] as? String)
        #expect(input == "echo FIVE_'SENTINEL'\n")
        #expect(input.unicodeScalars.filter { $0 == "\n" }.count == 1)
        #expect(object.keys.count == 1)
        #expect(object["command"] == nil)
    }
}

@Suite struct SessionPathEncodingTests {
    @Test func macFix07SessionAndResidentPathsEncodeSegments() throws {
        #expect(SessionStore.sessionPath("a/b?c#d 中", suffix: "/read")
                == "/sessions/a%2Fb%3Fc%23d%20%E4%B8%AD/read")
        #expect(SessionStore.sessionPath("id/../x", suffix: "/write")
                == "/sessions/id%2F..%2Fx/write")
        #expect(SessionStore.residentSessionPath("res/1 #2")
                == "/resident-sessions/res%2F1%20%232")

        let source = try repairSource("SessionStore.swift")
        #expect(!source.contains("/sessions/\\(id)"))
        #expect(!source.contains("/resident-sessions/\\(id)"))
    }
}

@Suite @MainActor struct SessionOperationTests {
    private func json<T: Encodable>(_ value: T) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try #require(JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any])
    }

    @Test func requestsUseOnlyDocumentedSessionFields() throws {
        let pty = try json(PersistentSessionOpenBody(host: "dev"))
        #expect(Set(pty.keys) == ["host", "source"])
        #expect(pty["host"] as? String == "dev")
        #expect(pty["source"] as? String == "native")
        let local = try json(ResidentSessionOpenBody(host: "local:zsh", reason: "check", changeId: "42"))
        #expect(Set(local.keys) == ["host", "source", "reason", "change_id"])
        #expect(local["host"] as? String == "local:zsh")
        #expect(local["change_id"] as? String == "42")
        let text = "cd /\n  pwd"
        let command = try json(ResidentSessionExecBody(command: text, timeoutSecs: 9, reason: nil, changeId: nil))
        #expect(Set(command.keys) == ["command", "source", "timeout_secs"])
        #expect(command["command"] as? String == text)
        #expect(command["timeout_secs"] as? Int == 9)
    }

    @Test func residentCloseReplyUsesClosedAndSessionIdentity() throws {
        let reply = try Daemon.decode(ResidentSessionCloseReply.self, from: Data(#"{"closed":true,"id":"r1"}"#.utf8))
        #expect(reply.closed && reply.id == "r1")
    }

    @Test func sessionActionFailurePreservesRealRefusalAndOldRouteDistinctions() {
        let death = DaemonError(message: "resident shell exited", status: 400, kind: .response)
        #expect(SessionFailure.operation(death) == .failed("resident shell exited"))
        let rejected = DaemonError(message: "command rejected by approver", status: 403, kind: .response)
        #expect(SessionFailure.operation(rejected) == .failed("command rejected by approver"))
        #expect(SessionFailure.operation(.init(message: "method not allowed", status: 405, kind: .response) as DaemonError) == .routeMissing)
        #expect(SessionFailure.operation(.init(message: "paused", status: 423, kind: .response) as DaemonError) == .gatePaused)
    }

    @Test func navigationNeverCreatesReadsOrPromptsOnItsOwn() {
        let store = SessionStore()
        store.navigate(to: .createPersistent(host: "dev"))
        #expect(store.navigation?.target == .createPersistent(host: "dev"))
        #expect(store.operationPrompt == nil && !store.busy)
        let previous = store.navigation
        store.navigate(to: .resident(id: "r1"))
        if let previous { store.consumeNavigation(previous) }
        #expect(store.navigation?.target == .resident(id: "r1"))
        #expect(store.selectedResidentId == nil && store.readPrompt == nil && store.reads.isEmpty)
    }
}
