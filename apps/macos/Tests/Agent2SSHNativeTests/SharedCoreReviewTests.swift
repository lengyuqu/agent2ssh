import Foundation
import Testing
@testable import Agent2SSHNative

struct SharedCoreReviewTests {
    @Test func batchLookupDecodesLiveAndUnavailableRows() throws {
        let payload = """
        {"request_id":"batch-1","results":[
          {"host":"one","state":"available","task":{"task_id":"t1","request_id":"child","batch_request_id":"batch-1","host":"one","source":"native","command":"echo ok","status":"succeeded","finished":true,"dispatched":true,"outcome_unknown":false,"stdout_bytes":0,"stderr_bytes":0}},
          {"host":"two","state":"result_unavailable","task_id":"t2","outcome_unknown":true}
        ]}
        """
        let report = try Daemon.decode(SharedBatchLookup.self, from: Data(payload.utf8))
        #expect(report.requestId == "batch-1")
        #expect(report.results.count == 2)
        #expect(report.results[0].task?.batchRequestId == "batch-1")
        #expect(report.results[1].task == nil && report.results[1].outcomeUnknown == true)
        let legacy = """
        {"task_id":"old","host":"one","source":"native","command":"echo ok","status":"succeeded","finished":true,"dispatched":true,"outcome_unknown":false,"stdout_bytes":0,"stderr_bytes":0}
        """
        let oldTask = try Daemon.decode(SharedTask.self, from: Data(legacy.utf8))
        #expect(oldTask.batchRequestId == nil)
    }

    @Test func routeSnapshotDetectsJumpAndProxyChanges() throws {
        let target = Host(name: "target", host: "127.0.0.1", jumpHost: "jump")
        let jump = Host(name: "jump", host: "127.0.0.2", proxyId: "proxy")
        let proxy = HostProxy(id: "proxy", name: "p", protocolName: "socks5", host: "127.0.0.3", port: 1080)
        let route = try #require(SharedHostRoute(alias: "target", hosts: [target, jump], proxies: [proxy]))
        #expect(route.matches(hosts: [target, jump], proxies: [proxy]))
        var edited = jump
        edited.host = "127.0.0.4"
        #expect(!route.matches(hosts: [target, edited], proxies: [proxy]))
        var editedProxy = proxy
        editedProxy.port = 1081
        #expect(!route.matches(hosts: [target, jump], proxies: [editedProxy]))
        #expect(!route.matches(hosts: [target], proxies: [proxy]))
        edited = jump
        edited.jumpHost = "target"
        #expect(SharedHostRoute(alias: "target", hosts: [target, edited], proxies: [proxy]) == nil)
    }

    @Test func occupancyCountsEachSessionOncePerTagAndUsesNormalizedScope() throws {
        let payload = """
        {"sessions":[
          {"id":"00000000-0000-0000-0000-000000000001","host":" Poc ","source":"Native","tags":["Team","team"," team "],"kind":"agent","pending":false,"age_secs":10,"idle_secs":5},
          {"id":"00000000-0000-0000-0000-000000000002","host":"poc","source":"native","tags":["team"],"kind":"terminal","pending":true,"age_secs":0,"idle_secs":0}
        ],"limits":{"enabled":true,"default_source_max_sessions":5,"default_host_max_sessions":5,"default_tag_max_sessions":5,
        "source":{"native":{"max_sessions":2}},"host":{"poc":{"max_sessions":3}},"tag":{"team":{"max_sessions":1}}}}
        """
        let snapshot = try Daemon.decode(SessionOccupancy.self, from: Data(payload.utf8))
        #expect(snapshot.counts.count == 3)
        #expect(snapshot.counts.allSatisfy { $0.count == 2 })
        #expect(Set(snapshot.counts.map(\.limit)) == [1, 2, 3])
    }

    @Test func uncertainHTTPResponseRetainsStructuredExecutionEvidenceAndTrace() throws {
        let url = try #require(URL(string: "http://127.0.0.1:1/exec"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1",
                                                    headerFields: ["X-Agent2SSH-Trace-Id": "trace"]))
        let data = Data("""
            {"error":"shutdown","code":"remote_outcome_unknown",
             "details":{"dispatched":true,"outcome_unknown":true,"output_complete":false,"stdout":"partial","stderr":"error"}}
            """.utf8)
        do {
            try Daemon.check(response, data: data)
            Issue.record("Expected a structured HTTP error")
        } catch let error as DaemonError {
            let uncertain = Daemon.uncertainMutation(error, trace: nil)
            #expect(uncertain.kind == .resultUnknown)
            #expect(uncertain.code == "remote_outcome_unknown")
            #expect(uncertain.traceId == "trace")
            #expect(uncertain.executionFailure?.outcomeUnknown == true)
            #expect(uncertain.executionFailure?.stdout == "partial")
            #expect(uncertain.executionFailure?.stderr == "error")
        }
    }

    @Test func outputOffsetsRejectDuplicatePagesAndRetainSplitUtf8() throws {
        typealias Page = SharedTaskOutput.Page
        let character = Array("中".utf8)
        var buffer = SharedOutputBuffer()
        let first = Page(offset: 0, nextOffset: 1, retainedFrom: 0, gap: false, hasMore: true,
            contentBase64: Data(character.prefix(1)).base64EncodedString())
        try buffer.append(first)
        #expect(throws: DaemonError.self) { try buffer.append(first) }
        try buffer.append(Page(offset: 1, nextOffset: 3, retainedFrom: 0, gap: false, hasMore: false,
            contentBase64: Data(character.dropFirst()).base64EncodedString()))
        #expect(buffer.text == "中")
        try buffer.append(Page(offset: 8, nextOffset: 9, retainedFrom: 8, gap: true, hasMore: false,
            contentBase64: Data("x".utf8).base64EncodedString()))
        #expect(buffer.incomplete)
        #expect(buffer.text == "中\n[…]\nx")
    }

    @Test func snippetParameterNamesAndAnEmptyDefaultRoundTrip() throws {
        let empty = SnippetParameter(name: "word", description: nil, default: "", required: true)
        #expect(SnippetRequest(name: "p", command: "printf {{word}}", description: nil,
            params: [empty]).validate() == nil)
        #expect(SnippetRequest(name: "p", command: "printf {{word}}", description: nil,
            params: [empty, empty]).validate() != nil)
        let snippet = Snippet(name: "p", command: "printf {{word}}", description: nil, params: [empty])
        let roundTrip = try Daemon.decode(Snippet.self, from: JSONEncoder().encode(snippet))
        #expect(roundTrip.params?.first?.default == "")
    }
}
