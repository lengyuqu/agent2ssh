import AppKit
import Foundation
import GhosttyVt
import Testing
@testable import Agent2SSHNative

// MARK: - Fakes & helpers

private func recordingInfo(_ id: String = "11111111-1111-1111-1111-111111111111",
                           host: String = "poc", duration: Double = 2.0,
                           size: Int = 1200, width: Int = 80, height: Int = 24) -> RecordingInfo {
    RecordingInfo(id: id, host: host, createdAt: "2026-12-21T12:00:00Z",
                  durationSeconds: duration, width: width, height: height, sizeBytes: size)
}

@MainActor
private final class FakeRecordingService: RecordingService {
    var config = RecordingConfig(enabled: false)
    var recordings: [RecordingInfo] = []
    var contents: [String: String] = [:]
    var errors: [String: any Error] = [:]
    var delays: [String: Int] = [:]
    var listGate: TestReplyGate?
    var toggleGate: TestReplyGate?
    var calls: [String] = []
    var enabledUpdates: [Bool] = []
    var deleteIds: [String] = []

    private func sleepIfNeeded(_ key: String) async {
        if let ms = delays[key], ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
    }

    func recordingConfig() async throws -> RecordingConfig {
        calls.append("config")
        await sleepIfNeeded("config")
        if let error = errors["config"] { throw error }
        return config
    }

    func setRecordingEnabled(_ enabled: Bool) async throws -> RecordingConfig {
        calls.append("setEnabled")
        enabledUpdates.append(enabled)
        await toggleGate?.pause()
        if let error = errors["setEnabled"] { throw error }
        config = RecordingConfig(enabled: enabled)
        return config
    }

    func listRecordings() async throws -> [RecordingInfo] {
        calls.append("list")
        await listGate?.pause()
        await sleepIfNeeded("list")
        if let error = errors["list"] { throw error }
        return recordings
    }

    func readRecording(id: String) async throws -> RecordingContent {
        calls.append("read:\(id)")
        await sleepIfNeeded("read:\(id)")
        if let error = errors["read"] { throw error }
        guard let info = recordings.first(where: { $0.id == id }) else {
            throw DaemonError(message: "recording '\(id)' does not exist", status: 404, kind: .response)
        }
        return RecordingContent(info: info, content: contents[id] ?? "")
    }

    func deleteRecording(id: String) async throws -> RecordingInfo {
        calls.append("delete")
        deleteIds.append(id)
        await sleepIfNeeded("delete")
        if let error = errors["delete"] { throw error }
        guard let index = recordings.firstIndex(where: { $0.id == id }) else {
            throw DaemonError(message: "recording '\(id)' does not exist", status: 404, kind: .response)
        }
        return recordings.remove(at: index)
    }
}

@MainActor
private final class FakeContainerService: ContainerService {
    var runtimesResponse = ContainerRuntimesResponse(runtimes: [], selected: nil, reason: nil)
    var containersResponse = ContainersResponse(containers: [], reason: nil)
    var queuedContainers: [ContainersResponse] = []
    var containerDelays: [Int] = []
    var errors: [String: any Error] = [:]
    var calls: [String] = []
    var queries: [(includeStopped: Bool, runtime: String?)] = []
    var startRuntimes: [String?] = []
    var startResults: [ContainerServiceStart] = []
    var startDelayMs = 0

    private func sleepIfNeeded(_ ms: Int) async {
        if ms > 0 { try? await Task.sleep(for: .milliseconds(ms)) }
    }

    func containerRuntimes() async throws -> ContainerRuntimesResponse {
        calls.append("runtimes")
        if let error = errors["runtimes"] { throw error }
        return runtimesResponse
    }

    func containers(includeStopped: Bool, runtime: String?) async throws -> ContainersResponse {
        let index = queries.count
        queries.append((includeStopped, runtime))
        calls.append("containers")
        let delay = index < containerDelays.count ? containerDelays[index] : 0
        await sleepIfNeeded(delay)
        if let error = errors["containers"] { throw error }
        if !queuedContainers.isEmpty { return queuedContainers.removeFirst() }
        return containersResponse
    }

    func startContainerService(runtime: String?) async throws -> ContainerServiceStart {
        calls.append("start")
        startRuntimes.append(runtime)
        await sleepIfNeeded(startDelayMs)
        if let error = errors["start"] { throw error }
        if let runtime { markServiceRunning(runtime) }
        if !startResults.isEmpty { return startResults.removeFirst() }
        let name = runtimesResponse.runtimes.first(where: { $0.runtime == runtime })?.displayName
            ?? runtime ?? "container"
        return ContainerServiceStart(runtime: runtime ?? "apple", displayName: name,
                                     started: true, startCommand: "container system start")
    }

    func markServiceRunning(_ runtime: String) {
        var list = runtimesResponse.runtimes
        if let idx = list.firstIndex(where: { $0.runtime == runtime }) {
            let old = list[idx]
            list[idx] = ContainerRuntimeInfo(runtime: old.runtime, displayName: old.displayName,
                                             binary: old.binary, supported: old.supported,
                                             available: old.available, selected: old.selected,
                                             unsupportedReason: old.unsupportedReason,
                                             serviceRunning: true, startCommand: old.startCommand)
            runtimesResponse = ContainerRuntimesResponse(runtimes: list,
                                                         selected: runtimesResponse.selected,
                                                         reason: runtimesResponse.reason)
        }
    }
}

@MainActor
private func waitUntilP3(_ timeout: Duration = .seconds(2),
                         _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline { throw DaemonError(message: "wait timed out") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private func runtimeInfo(_ id: String = "docker", display: String = "Docker",
                         available: Bool = true, selected: Bool = false,
                         serviceRunning: Bool? = true,
                         startCommand: String? = nil,
                         unsupportedReason: String? = nil) -> ContainerRuntimeInfo {
    ContainerRuntimeInfo(runtime: id, displayName: display, binary: "/usr/local/bin/\(id)",
                         supported: true, available: available, selected: selected,
                         unsupportedReason: unsupportedReason, serviceRunning: serviceRunning,
                         startCommand: startCommand)
}

private func containerTarget(_ id: String = "docker_exec:local:run111",
                             name: String = "web", image: String = "nginx:latest",
                             status: String = "Up 2 hours",
                             args: [String] = ["exec", "-it", "run111", "/bin/sh"],
                             binary: String = "/usr/local/bin/docker") -> ContainerDiscoveryTarget {
    ContainerDiscoveryTarget(id: id, platform: "docker", context: "local",
                             containerId: "run111", containerName: name, image: image,
                             status: status, execArgs: args, execBinary: binary,
                             namespace: nil, instanceId: nil)
}

private func jsonl(_ lines: [String]) -> String { lines.joined(separator: "\n") }

private let castHeader = #"{"version":2,"width":80,"height":24,"timestamp":1766300000,"host":"poc"}"#

// MARK: - PM20 asciicast parsing

@Suite struct PM20AsciicastTests {
    private let valid = jsonl([
        #"{"version":2,"width":100,"height":30,"timestamp":1766300000,"host":"poc"}"#,
        #"[0.0,"o","\u001b[31m错误\u001b[0m 日志\r\n"]"#,
        #"[0.5,"r","80x24"]"#,
        #"[1.0,"o","second line"]"#,
        #"[1.5,"i","ignored input"]"#,
        #"[1.4,"m","marker"]"#,
    ])

    @Test func parsesHeaderEventsResizeAndIgnoresInputAndMarkers() throws {
        let parsed = try AsciicastRecording.parse(valid)
        let expectedFirst = "\u{1B}[31m错误\u{1B}[0m 日志\r\n"
        #expect(parsed.width == 100)
        #expect(parsed.height == 30)
        #expect(parsed.host == "poc")
        #expect(parsed.timestamp == 1766300000)
        #expect(parsed.events.count == 3)
        #expect(parsed.duration == 1.5)
        #expect(parsed.outputByteCount == expectedFirst.utf8.count + "second line".utf8.count)
        #expect(parsed.events[0].kind == .output(expectedFirst))
        #expect(parsed.events[1].kind == .resize(cols: 80, rows: 24))
        #expect(parsed.events[2].kind == .output("second line"))
    }

    @Test func emptyContentIsAnError() {
        #expect(throws: AsciicastError.empty) {
            try AsciicastRecording.parse("  \n \n")
        }
    }

    @Test func headerOnlyIsAValidEmptyRecording() throws {
        let parsed = try AsciicastRecording.parse(#"{"version":2,"width":80,"height":24,"timestamp":1,"host":"h"}"#)
        #expect(parsed.events.isEmpty)
        #expect(parsed.duration == 0)
        #expect(parsed.isEmpty)
    }

    @Test func unsupportedVersionAndMissingHeaderAreRejected() {
        #expect(throws: AsciicastError.self) {
            try AsciicastRecording.parse(#"{"version":1,"width":80,"height":24}"#)
        }
        #expect(throws: AsciicastError.self) {
            try AsciicastRecording.parse("not json")
        }
    }

    @Test func corruptJsonlLineReportsItsLineNumber() {
        let content = jsonl([
            castHeader,
            #"[0.0,"o","ok"]"#,
            #"[0.5,"o""#,
            #"[1.0,"o","never"]"#,
        ])
        do {
            _ = try AsciicastRecording.parse(content)
            Issue.record("corrupt line must throw")
        } catch let error as AsciicastError {
            guard case .event(let line, _) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(line == 3)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test func invalidEventShapesAreRejectedWithLine() {
        let cases = [
            #"["bad-time","o","x"]"#,
            #"[-1,"o","x"]"#,
            #"[0.1,"o",3]"#,
            #"[0.1,"r","80by24"]"#,
            #"[0.1,"o","x"] extra"#,
            #"{"not":"array"}"#,
        ]
        for line in cases {
            #expect(throws: AsciicastError.self) {
                try AsciicastRecording.parse(jsonl([castHeader, line]))
            }
        }
    }

    @Test func fallbackInfoFillsMissingDimensionsAndUnicodeSurvives() throws {
        let info = recordingInfo(width: 132, height: 43)
        let parsed = try AsciicastRecording.parse(jsonl([
            #"{"version":2,"timestamp":1,"host":"h"}"#,
            #"[0.0,"o","中文 🚀 café\n"]"#,
        ]), fallbackInfo: info)
        #expect(parsed.width == 132)
        #expect(parsed.height == 43)
        #expect(parsed.events.first?.kind == .output("中文 🚀 café\n"))
    }

    @Test func eventsWithOutOfOrderTimesAreStabilised() throws {
        let parsed = try AsciicastRecording.parse(jsonl([
            #"{"version":2,"width":80,"height":24}"#,
            #"[1.0,"o","b"]"#,
            #"[0.5,"o","a1"]"#,
            #"[0.5,"o","a0"]"#,
        ]))
        #expect(parsed.events.map { $0.time } == [0.5, 0.5, 1.0])
        if case .output(let first) = parsed.events[0].kind,
           case .output(let second) = parsed.events[1].kind {
            #expect(first == "a1")
            #expect(second == "a0")
        } else {
            Issue.record("expected output events")
        }
    }
}

// MARK: - PM20 playback model

@Suite @MainActor struct PM20RecordingPlayerTests {
    private let content = jsonl([
        castHeader,
        #"[0.0,"o","first "]"#,
        #"[1.0,"o","second "]"#,
        #"[2.0,"o","third"]"#,
        #"[2.5,"r","100x30"]"#,
    ])

    private func modelWithRecording(ticking: Bool = false) async throws
        -> (RecordingPlayerModel, FakeRecordingService) {
        let service = FakeRecordingService()
        let info = recordingInfo()
        service.recordings = [info]
        service.contents = [info.id: content]
        let model = RecordingPlayerModel(ticking: ticking)
        await model.load(info: info, service: service)
        return (model, service)
    }

    @Test func timelinePlayPauseSpeedRestartAndFinish() async throws {
        let (model, _) = try await modelWithRecording()
        #expect(model.phase == .ready)
        #expect(model.duration == 2.5)
        var resets = 0
        var outputs: [String] = []
        var resizes: [(Int, Int)] = []
        model.attach(onReset: { _, _ in resets += 1 },
                     onOutput: { outputs.append($0) },
                     onResize: { resizes.append(($0, $1)) })
        #expect(resets == 1, "attach 到已加载模型时应按录制尺寸重置终端")

        model.play()
        #expect(model.isPlaying)
        model.advance(by: 0.5)
        #expect(outputs == ["first "], "时间轴 0.5s 时只有 t=0 的输出")
        model.advance(by: 0.5)
        #expect(outputs == ["first ", "second "])
        #expect(model.position == 1.0)

        model.pause()
        model.advance(by: 5.0)
        #expect(model.position == 1.0, "暂停后时间不前进")
        #expect(model.isPlaying == false)

        model.setRate(.two)
        model.play()
        model.advance(by: 0.5)
        #expect(outputs == ["first ", "second ", "third"], "2× 下 0.5s 前进 1.0s")
        #expect(model.position == 2.0)
        model.advance(by: 0.25)
        #expect(resizes.count == 1 && resizes.first?.0 == 100 && resizes.first?.1 == 30)
        #expect(model.finished)
        #expect(model.isPlaying == false)
        #expect(model.position == 2.5)

        model.restart(autoplay: false)
        #expect(model.position == 0)
        #expect(model.finished == false)
        #expect(resets == 2)
        model.play()
        model.advance(by: 10)
        #expect(model.finished)
    }

    @Test func seekReplaysFromStartToTarget() async throws {
        let (model, _) = try await modelWithRecording()
        var resets = 0
        var outputs: [String] = []
        model.attach(onReset: { _, _ in resets += 1 }, onOutput: { outputs.append($0) },
                     onResize: { _, _ in })
        model.seek(to: 1.2)
        #expect(model.position == 1.2)
        #expect(outputs == ["first ", "second "])
        #expect(resets == 2, "seek 先重置再回放到目标时刻")
        outputs.removeAll()
        model.seek(to: 0.2)
        #expect(outputs == ["first "], "向后拖动必须从空白重放，不能保留未来输出")
    }

    @Test func emptyRecordingPlaysToFinishedWithoutOutput() async throws {
        let service = FakeRecordingService()
        let info = recordingInfo(duration: 0)
        service.recordings = [info]
        service.contents = [info.id: #"{"version":2,"width":80,"height":24}"# + "\n"]
        let model = RecordingPlayerModel(ticking: false)
        await model.load(info: info, service: service)
        var outputs: [String] = []
        model.attach(onReset: { _, _ in }, onOutput: { outputs.append($0) }, onResize: { _, _ in })
        #expect(model.recording?.isEmpty == true)
        #expect(model.duration == 0)
        model.play()
        #expect(model.finished)
        #expect(model.isPlaying == false)
        #expect(outputs.isEmpty)
    }

    @Test func corruptRecordingShowsLineError() async throws {
        let service = FakeRecordingService()
        let info = recordingInfo()
        service.recordings = [info]
        service.contents = [info.id: jsonl([
            #"{"version":2,"width":80,"height":24}"#, #"[0.1,"o""#,
        ]) + "\n"]
        let model = RecordingPlayerModel(ticking: false)
        await model.load(info: info, service: service)
        guard case .failed(let message) = model.phase else {
            Issue.record("expected failed phase")
            return
        }
        #expect(message.contains("第 2 行"))
        #expect(message.contains("损坏"))
    }

    @Test func missingAndForbiddenRecordingsAreDistinguished() async throws {
        let service = FakeRecordingService()
        let info = recordingInfo()
        service.recordings = [info]
        service.contents = [info.id: content]
        let model = RecordingPlayerModel(ticking: false)
        await model.load(info: info, service: nil)
        if case .failed(let message) = model.phase {
            #expect(message.contains("daemon 未连接"))
        } else { Issue.record("expected offline failure") }

        service.errors["read"] = DaemonError(message: "recording does not exist", status: 404, kind: .response)
        await model.load(info: info, service: service)
        if case .failed(let message) = model.phase {
            #expect(message.contains("不存在") || message.contains("已被删除"))
        } else { Issue.record("expected gone failure") }

        service.errors["read"] = DaemonError(message: "admin token required", status: 403, kind: .response)
        await model.load(info: info, service: service)
        if case .failed(let message) = model.phase {
            #expect(message.contains("无权"))
        } else { Issue.record("expected permission failure") }
    }

    @Test func switchingRecordingsDropsLateReplyFromOldOne() async throws {
        let service = FakeRecordingService()
        let first = recordingInfo("11111111-1111-1111-1111-111111111111", host: "first")
        let second = recordingInfo("22222222-2222-2222-2222-222222222222", host: "second")
        service.recordings = [first, second]
        service.contents = [
            first.id: jsonl([castHeader, #"[0.0,"o","OLD"]"#]) + "\n",
            second.id: jsonl([castHeader, #"[0.0,"o","NEW"]"#]) + "\n",
        ]
        service.delays["read:\(first.id)"] = 120
        let model = RecordingPlayerModel(ticking: false)
        let oldLoad = Task { await model.load(info: first, service: service) }
        try await waitUntilP3 { service.calls.contains("read:\(first.id)") }
        await model.load(info: second, service: service)
        #expect(model.info?.id == second.id)
        var outputs: [String] = []
        model.attach(onReset: { _, _ in }, onOutput: { outputs.append($0) }, onResize: { _, _ in })
        model.play()
        model.advance(by: 1)
        #expect(outputs == ["NEW"])
        await oldLoad.value
        #expect(model.info?.id == second.id, "旧录制的迟到回复不得覆盖新录制")
        #expect(model.phase == .ready)
    }

    @Test func shutdownStopsPlaybackAndDetachesCallbacks() async throws {
        let (model, _) = try await modelWithRecording()
        var outputs: [String] = []
        model.attach(onReset: { _, _ in }, onOutput: { outputs.append($0) }, onResize: { _, _ in })
        model.play()
        model.advance(by: 0.2)
        model.shutdown()
        #expect(model.phase == .idle)
        #expect(model.isPlaying == false)
        model.advance(by: 5)
        #expect(outputs == ["first "], "关闭窗口后旧回放任务不再写入终端")
    }

    @Test func libghosttyRendersChineseUnicodeColorsAndResize() throws {
        let parsed = try AsciicastRecording.parse(jsonl([
            #"{"version":2,"width":80,"height":24,"timestamp":1,"host":"h"}"#,
            #"[0.0,"o","\u001b[31m错误\u001b[0m 中文 café 🚀\r\n第二行"]"#,
            #"[0.1,"r","40x10"]"#,
        ]))
        let terminal = GhosttyTerminalModel(cols: UInt16(parsed.width), rows: UInt16(parsed.height))
        var resized = false
        for event in parsed.events {
            switch event.kind {
            case .output(let text): terminal.feed(text)
            case .resize(let cols, let rows):
                terminal.resize(cols: UInt16(cols), rows: UInt16(rows), cellWidth: 8, cellHeight: 18)
                resized = true
            }
        }
        let frame = terminal.frame()
        #expect(resized)
        #expect(frame.grid.count == 10, "resize 事件必须改变回放终端的行数")
        let rowText = frame.grid[0].map(\.text).joined()
        #expect(rowText.contains("错误"))
        #expect(rowText.contains("中文"))
        #expect(rowText.contains("café"))
        #expect(frame.grid[1].map(\.text).joined().contains("第二行"))
        let coloredCells = frame.grid[0].filter { !$0.text.isEmpty }.prefix(2)
        #expect(coloredCells.map(\.text).joined() == "错误")
        #expect(coloredCells.allSatisfy { cell in
            guard let color = cell.foreground else { return false }
            return color.r > color.g + 40 && color.r > color.b + 40
        }, "ANSI 红色必须出现在回放帧的前两个字符上")
        // The reset sequence after the red run restores a non-red default color.
        let resetCell = frame.grid[0].first { $0.text.contains("日") }
        if let reset = resetCell?.foreground {
            #expect(!(reset.r > reset.g + 40 && reset.r > reset.b + 40))
        }
    }

    @Test func replayViewIsReadOnlyAndDrawsFedContent() throws {
        let view = ReplayTerminalView(cols: 80, rows: 24)
        #expect(view.acceptsFirstResponder == false)
        view.feed(Data("你好，终端\n".utf8))
        #expect(view.visibleText.contains("你好，终端"))
        view.resize(cols: 40, rows: 10)
        #expect(view.dimensions == (40, 10))
        view.reset(cols: 80, rows: 24)
        #expect(view.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 432)
        view.feed(Data("\u{1B}[32mOK\u{1B}[0m".utf8))
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
    }
}

// MARK: - PM20 recording store

@Suite @MainActor struct PM20RecordingStoreTests {
    private func boundStore(_ service: FakeRecordingService,
                            revision: UUID = UUID()) -> RecordingStore {
        let store = RecordingStore()
        store.bind(service, revision: revision)
        return store
    }

    @Test func oldDaemonWithoutRecordingRouteShowsUnsupported() async throws {
        let service = FakeRecordingService()
        service.errors["config"] = DaemonError(message: "Not Found", status: 404, kind: .response)
        let store = boundStore(service)
        await store.loadIfNeeded()
        #expect(store.state == .unsupported)
        #expect(store.configError?.contains("没有终端录制接口") == true)
        #expect(service.calls == ["config"], "接口缺失时不应继续请求列表")
    }

    @Test func scopedTokenShowsUnauthorized() async throws {
        let service = FakeRecordingService()
        service.errors["config"] = DaemonError(
            message: "terminal recordings require the unrestricted admin token",
            status: 403, kind: .response)
        let store = boundStore(service)
        await store.loadIfNeeded()
        if case .unauthorized = store.state {} else { Issue.record("expected unauthorized") }
        #expect(store.configError?.contains("管理员令牌") == true)
    }

    @Test func refreshWaitsForTheWarmupListAndReadsItOnce() async throws {
        let service = FakeRecordingService()
        service.recordings = [recordingInfo("sample")]
        let gate = TestReplyGate()
        defer { gate.release() }
        service.listGate = gate
        let store = boundStore(service)
        let warmup = Task { await store.loadIfNeeded() }
        try await gate.waitForRequest()
        #expect(store.state == .ready && !store.listLoaded)
        let release = Task { gate.release() }
        await store.refresh()
        #expect(store.list == service.recordings)
        await release.value
        await warmup.value
        #expect(service.calls == ["config", "list"])
    }

    @Test func oldRefreshCannotReplaceANewServiceList() async throws {
        let old = FakeRecordingService()
        let gate = TestReplyGate()
        defer { gate.release() }
        old.listGate = gate
        old.recordings = [recordingInfo("before")]
        let store = boundStore(old)
        let pending = Task { await store.refresh() }
        try await gate.waitForRequest()
        let new = FakeRecordingService()
        new.recordings = [recordingInfo("after")]
        store.bind(new, revision: UUID())
        await store.refresh()
        gate.release()
        await pending.value
        #expect(store.list == new.recordings)
        #expect(new.calls == ["config", "list"])
    }

    @Test func loadConfigAndListWithSearch() async throws {
        let service = FakeRecordingService()
        service.config = RecordingConfig(enabled: true)
        service.recordings = [recordingInfo("aaaa", host: "web-1"),
                              recordingInfo("bbbb", host: "db-2")]
        let store = boundStore(service)
        await store.loadIfNeeded()
        #expect(store.state == .ready)
        #expect(store.config?.enabled == true)
        #expect(store.listLoaded)
        #expect(store.list.count == 2)
        store.searchText = "db"
        #expect(store.filtered.map(\.host) == ["db-2"])
        store.searchText = ""
        #expect(store.filtered.count == 2)
        await store.loadList(force: true)
        #expect(store.searchText == "", "刷新不清空搜索词")
    }

    @Test func toggleUpdatesConfigAndReportsNewTerminalsOnly() async throws {
        let service = FakeRecordingService()
        let store = boundStore(service)
        await store.loadIfNeeded()
        await store.setEnabled(true)
        #expect(service.enabledUpdates == [true])
        #expect(store.config?.enabled == true)
        #expect(store.notice?.contains("仅对之后新建的终端生效") == true)
        #expect(service.calls.filter { $0 == "setEnabled" }.count == 1)
    }

    @Test func toggleLostReplyReReadsWithoutResending() async throws {
        let service = FakeRecordingService()
        service.errors["setEnabled"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        let store = boundStore(service)
        await store.loadIfNeeded()
        await store.setEnabled(true)
        #expect(service.enabledUpdates.count == 1, "结果未知不得自动重发")
        #expect(service.calls.filter { $0 == "config" }.count >= 2, "应以 GET 配置回查")
        #expect(store.notice?.contains("待确认") == true)
    }

    @Test func toggleDoublePressIsSingleFlight() async throws {
        let service = FakeRecordingService()
        let gate = TestReplyGate()
        defer { gate.release() }
        service.toggleGate = gate
        let store = boundStore(service)
        await store.loadIfNeeded()
        let run = Task { await store.setEnabled(true) }
        try await gate.waitForRequest()
        #expect(store.busy == .toggle)
        await store.setEnabled(false)
        gate.release()
        await run.value
        #expect(service.enabledUpdates == [true])
    }

    @Test func deleteRequiresConfirmationAndCancelSendsNothing() async throws {
        let service = FakeRecordingService()
        let info = recordingInfo("aaaa")
        service.recordings = [info]
        let store = boundStore(service)
        await store.loadIfNeeded()
        store.beginDelete(info)
        let cancelled = try #require(store.pendingDelete)
        #expect(cancelled.recording.id == "aaaa")
        #expect(service.deleteIds.isEmpty)
        store.cancelDelete()
        #expect(store.pendingDelete == nil)
        #expect(await store.confirmDelete() == false)
        #expect(service.deleteIds.isEmpty)

        store.beginDelete(info)
        let plan = try #require(store.pendingDelete)
        #expect(store.submitDelete(cancelled) == nil)
        let task = try #require(store.submitDelete(plan))
        store.cancelDelete()
        #expect(store.submitDelete(plan) == nil)
        #expect(await task.value)
        #expect(service.deleteIds == ["aaaa"])
        #expect(store.list.isEmpty)
        #expect(store.notice?.contains("不可恢复") == true)
        #expect(service.calls.filter { $0 == "delete" }.count == 1)
    }

    @Test func deleteConfirmationStalesOnInstanceChangeAndVanishedTarget() async throws {
        let service = FakeRecordingService()
        let info = recordingInfo("aaaa")
        service.recordings = [info]
        let store = boundStore(service)
        await store.loadIfNeeded()
        store.beginDelete(info)
        service.recordings = []
        await store.loadList(force: true)
        #expect(store.pendingDelete == nil, "列表刷新发现目标消失后确认必须失效")
        #expect(await store.confirmDelete() == false)
        #expect(service.deleteIds.isEmpty)

        service.recordings = [info]
        await store.loadList(force: true)
        store.beginDelete(info)
        let other = FakeRecordingService()
        store.bind(other, revision: UUID())
        #expect(store.pendingDelete == nil)
        #expect(await store.confirmDelete() == false)
        #expect(other.deleteIds.isEmpty)
    }

    @Test func deleteLostReplyReconcilesListWithoutRetry() async throws {
        let service = FakeRecordingService()
        let info = recordingInfo("aaaa")
        service.recordings = [info]
        let store = boundStore(service)
        await store.loadIfNeeded()
        service.errors["delete"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        store.beginDelete(info)
        #expect(await store.confirmDelete())
        #expect(service.calls.filter { $0 == "delete" }.count == 1)
        #expect(service.calls.filter { $0 == "list" }.count >= 2)
        #expect(store.notice?.contains("待确认") == true)
    }

    @Test func daemonDecodesRecordingModels() throws {
        let info = try Daemon.decode(RecordingInfo.self, from: Data(
            #"{"id":"11111111-1111-1111-1111-111111111111","host":"poc","createdAt":"2026-12-21T12:00:00Z","durationSeconds":12.5,"width":80,"height":24,"sizeBytes":2048}"#.utf8))
        #expect(info.host == "poc")
        #expect(info.durationSeconds == 12.5)
        #expect(info.sizeBytes == 2048)
        #expect(info.dimensionDisplay == "80×24")
        let content = try Daemon.decode(RecordingContent.self, from: Data(
            #"{"info":{"id":"11111111-1111-1111-1111-111111111111","host":"poc","createdAt":"2026-12-21T12:00:00Z","durationSeconds":0,"width":80,"height":24,"sizeBytes":1},"content":"{\"version\":2}\n"}"#.utf8))
        #expect(content.content == "{\"version\":2}\n")
    }
}

// MARK: - PM21 container tests

@Suite struct PM21ShellQuoteTests {
    @Test func quotesArgumentsForPOSIXShell() {
        #expect(ShellQuote.command(binary: "/usr/local/bin/docker",
                                   args: ["exec", "-it", "run111", "/bin/sh"])
                == "/usr/local/bin/docker exec -it run111 /bin/sh")
        #expect(ShellQuote.quote("hello world") == "'hello world'")
        #expect(ShellQuote.quote("it's") == #"'it'\''s'"#)
        #expect(ShellQuote.quote("") == "''")
        #expect(ShellQuote.command(binary: "/Applications/My App/docker",
                                   args: ["exec", "name with space", "sh -c 'echo hi'", "$HOME"])
                == #"'/Applications/My App/docker' exec 'name with space' 'sh -c '\''echo hi'\''' '$HOME'"#)
        let target = containerTarget(args: ["exec", "-it", "run111", "/bin/sh"],
                                     binary: "/usr/local/bin/docker")
        #expect(target.execCommand == "/usr/local/bin/docker exec -it run111 /bin/sh")
    }
}

@Suite @MainActor struct PM21ContainerStoreTests {
    private func boundStore(_ service: FakeContainerService,
                            capabilities: Set<String> = ["containers.discover"],
                            revision: UUID = UUID()) -> ContainerStore {
        let store = ContainerStore()
        store.bind(service, revision: revision, capabilities: capabilities)
        return store
    }

    @Test func capabilityMissingMeansNoRequests() async throws {
        let service = FakeContainerService()
        let store = boundStore(service, capabilities: [])
        #expect(store.supported == false)
        await store.loadIfNeeded()
        #expect(service.calls.isEmpty)
    }

    @Test func noRuntimeStateIsDistinct() async throws {
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(
            runtimes: [runtimeInfo("docker", available: false, serviceRunning: nil, unsupportedReason: "not installed")],
            selected: nil, reason: "no container runtime is available; install Docker")
        service.containersResponse = ContainersResponse(containers: [], reason: "no container runtime is available; install Docker")
        let store = boundStore(service)
        await store.loadIfNeeded()
        #expect(store.state == .ready)
        #expect(store.hasNoRuntime)
        #expect(store.availableRuntimes.isEmpty)
        #expect(store.runtimesReason?.contains("install Docker") == true)
        #expect(store.containersReason?.contains("install Docker") == true)
        #expect(store.containersLoaded)
        #expect(store.containersError == nil)
    }

    @Test func installedButServiceStoppedOffersConfirmedStart() async throws {
        let apple = runtimeInfo("apple", display: "Apple container", selected: true,
                                serviceRunning: false, startCommand: "container system start")
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(runtimes: [apple], selected: "apple", reason: nil)
        service.containersResponse = ContainersResponse(containers: [], reason: "container service is not running")
        let store = boundStore(service)
        await store.loadIfNeeded()
        #expect(store.stoppedServiceRuntimes.map(\.runtime) == ["apple"])
        #expect(store.startableRuntimes.map(\.runtime) == ["apple"])
        #expect(store.containersReason?.contains("not running") == true)

        store.beginStartService(apple)
        #expect(store.pendingStart?.runtime.runtime == "apple")
        #expect(service.startRuntimes.isEmpty)
        store.cancelStart()
        #expect(await store.confirmStart() == false)
        #expect(service.startRuntimes.isEmpty)

        store.beginStartService(apple)
        #expect(await store.confirmStart())
        #expect(service.startRuntimes == ["apple"])
        #expect(store.notice?.contains("已启动 Apple container 服务") == true)
        #expect(store.notice?.contains("不会自动启动任何容器") == true)
        #expect(service.calls.filter { $0 == "runtimes" }.count == 2, "启动后应重新读取运行时")
        #expect(service.calls.filter { $0 == "containers" }.count == 2, "启动后应重新读取容器")
        #expect(store.runtimes.first?.canStartService == false, "服务已运行后不再提供启动按钮")
    }

    @Test func startButtonHiddenForNonStartableRuntimes() async throws {
        let docker = runtimeInfo("docker", serviceRunning: nil, startCommand: nil)
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(runtimes: [docker], selected: "docker", reason: nil)
        service.containersResponse = ContainersResponse(containers: [containerTarget()], reason: nil)
        let store = boundStore(service)
        await store.loadIfNeeded()
        #expect(store.startableRuntimes.isEmpty)
        store.beginStartService(docker)
        #expect(store.pendingStart == nil)
        #expect(store.actionError?.contains("没有可启动") == true)
        #expect(service.startRuntimes.isEmpty)
    }

    @Test func filtersArePassedToDaemonAndSearchIsLocal() async throws {
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(
            runtimes: [runtimeInfo("docker", selected: true), runtimeInfo("apple", display: "Apple")],
            selected: "docker", reason: nil)
        service.containersResponse = ContainersResponse(
            containers: [containerTarget("id1", name: "web", image: "nginx:latest"),
                         containerTarget("id2", name: "db", image: "postgres:16", status: "Exited (0) 1 hour ago")],
            reason: nil)
        let store = boundStore(service)
        await store.loadIfNeeded()
        #expect(service.queries.first?.includeStopped == false)
        #expect(service.queries.first?.runtime == nil)
        #expect(store.activeRuntimeTitle == "自动（Docker）")
        #expect(store.filteredContainers.count == 2)

        store.searchText = "postgres"
        #expect(store.filteredContainers.map(\.containerName) == ["db"])
        store.searchText = ""

        store.includeStopped = true
        store.runtimeFilter = "apple"
        await store.loadContainers(force: true)
        #expect(service.queries.last?.includeStopped == true)
        #expect(service.queries.last?.runtime == "apple")
        #expect(store.filteredContainers.count == 2)
    }

    @Test func staleContainerResponseNeverOverwritesNewerFilter() async throws {
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(
            runtimes: [runtimeInfo("docker")], selected: "docker", reason: nil)
        service.containersResponse = ContainersResponse(containers: [], reason: nil)
        service.containerDelays = [0, 120, 5]
        let store = boundStore(service)
        await store.loadRuntimes()
        service.queuedContainers = [
            ContainersResponse(containers: [containerTarget("slow", name: "slow-old")], reason: nil),
            ContainersResponse(containers: [containerTarget("fast", name: "fast-new")], reason: nil),
        ]
        let first = Task { await store.loadContainers(force: true) }
        try await waitUntilP3 { service.queries.count >= 2 }
        let second = Task { await store.loadContainers(force: true) }
        await second.value
        await first.value
        #expect(store.filteredContainers.map(\.id) == ["fast"], "旧筛选的迟到响应必须被丢弃")
        #expect(store.containersLoading == false)
    }

    @Test func listFailureIsErrorNotEmpty() async throws {
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(
            runtimes: [runtimeInfo("docker", selected: true)], selected: "docker", reason: nil)
        service.errors["containers"] = DaemonError(
            message: "failed to list containers: probe timed out after 15s",
            status: 400, kind: .response)
        let store = boundStore(service)
        await store.loadIfNeeded()
        #expect(store.state == .ready)
        #expect(store.containersError?.contains("超时") == true)
        #expect(store.containersLoaded == false, "失败不能被当成空列表")
        #expect(store.containers.isEmpty)
    }

    @Test func startServiceRefusesWhenStateChangedDuringConfirmation() async throws {
        let apple = runtimeInfo("apple", display: "Apple container", serviceRunning: false,
                                startCommand: "container system start")
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(runtimes: [apple], selected: "apple", reason: nil)
        service.containersResponse = ContainersResponse(containers: [], reason: nil)
        let store = boundStore(service)
        await store.loadIfNeeded()
        store.beginStartService(apple)
        service.markServiceRunning("apple")
        await store.loadRuntimes(force: true)
        let confirmed = await store.confirmStart()
        #expect(confirmed == false)
        #expect(service.startRuntimes.isEmpty, "服务已在运行时不得再发启动请求")
    }

    @Test func startServiceLostReplyDoesNotRetry() async throws {
        let apple = runtimeInfo("apple", display: "Apple container", serviceRunning: false,
                                startCommand: "container system start")
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(runtimes: [apple], selected: "apple", reason: nil)
        service.containersResponse = ContainersResponse(containers: [], reason: nil)
        service.errors["start"] = DaemonError(message: "connection reset", kind: .resultUnknown)
        let store = boundStore(service)
        await store.loadIfNeeded()
        store.beginStartService(apple)
        #expect(await store.confirmStart())
        #expect(service.calls.filter { $0 == "start" }.count == 1)
        #expect(store.actionError?.contains("待确认") == true)
        #expect(service.calls.filter { $0 == "runtimes" }.count >= 2)
    }

    @Test func startServiceDoubleClickIsSingleFlight() async throws {
        let apple = runtimeInfo("apple", display: "Apple container", serviceRunning: false,
                                startCommand: "container system start")
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(runtimes: [apple], selected: "apple", reason: nil)
        service.containersResponse = ContainersResponse(containers: [], reason: nil)
        service.startDelayMs = 80
        let store = boundStore(service)
        await store.loadIfNeeded()
        store.beginStartService(apple)
        let run = Task { await store.confirmStart() }
        try await waitUntilP3 { store.busy == .start("apple") }
        store.beginStartService(apple)
        #expect(store.pendingStart == nil)
        #expect(await store.confirmStart() == false)
        await run.value
        #expect(service.calls.filter { $0 == "start" }.count == 1)
    }

    @Test func instanceChangeDropsPendingStart() async throws {
        let apple = runtimeInfo("apple", display: "Apple container", serviceRunning: false,
                                startCommand: "container system start")
        let service = FakeContainerService()
        service.runtimesResponse = ContainerRuntimesResponse(runtimes: [apple], selected: "apple", reason: nil)
        service.containersResponse = ContainersResponse(containers: [], reason: nil)
        let store = boundStore(service)
        await store.loadIfNeeded()
        store.beginStartService(apple)
        let other = FakeContainerService()
        store.bind(other, revision: UUID(), capabilities: ["containers.discover"])
        #expect(store.pendingStart == nil)
        #expect(store.runtimes.isEmpty)
        #expect(await store.confirmStart() == false)
        #expect(other.startRuntimes.isEmpty)
        #expect(service.startRuntimes.isEmpty)
    }

    @Test func daemonDecodesContainerModels() throws {
        let runtimes = try Daemon.decode(ContainerRuntimesResponse.self, from: Data(
            #"{"runtimes":[{"runtime":"apple","display_name":"Apple container","binary":"/usr/local/bin/container","supported":true,"available":true,"selected":true,"unsupported_reason":null,"service_running":false,"start_command":"container system start"},{"runtime":"wslc","display_name":"WSL containers (wslc)","binary":null,"supported":false,"available":false,"selected":false,"unsupported_reason":"only runs on Windows","service_running":null,"start_command":null}],"selected":"apple","reason":null}"#.utf8))
        #expect(runtimes.selected == "apple")
        #expect(runtimes.runtimes[0].canStartService)
        #expect(runtimes.runtimes[1].statusTitle == "当前平台不支持")
        let list = try Daemon.decode(ContainersResponse.self, from: Data(
            #"{"containers":[{"id":"docker_exec:local:run111","platform":"docker","context":"local","container_id":"run111","container_name":"web","image":"nginx:latest","status":"Up 2 hours","exec_args":["exec","-it","run111","/bin/sh"],"exec_binary":"/usr/local/bin/docker","namespace":null}],"reason":null}"#.utf8))
        #expect(list.containers.first?.execCommand == "/usr/local/bin/docker exec -it run111 /bin/sh")
        #expect(list.containers.first?.isStopped == false)
        #expect(list.reason == nil)
    }
}
