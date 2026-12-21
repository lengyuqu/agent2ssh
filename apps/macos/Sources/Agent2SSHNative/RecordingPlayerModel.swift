import Foundation
import Observation

// MARK: - asciicast v2 parser

enum AsciicastError: LocalizedError, Equatable, Sendable {
    case empty
    case header(line: Int, reason: String)
    case event(line: Int, reason: String)

    var errorDescription: String? {
        switch self {
        case .empty:
            L("录制内容为空，无法回放。")
        case .header(let line, let reason):
            L("录制头无效（第 \(line) 行）：\(reason)")
        case .event(let line, let reason):
            L("第 \(line) 行损坏：\(reason)")
        }
    }
}

struct AsciicastEvent: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case output(String)
        case resize(cols: Int, rows: Int)
    }

    let time: Double
    let kind: Kind
}

/// The parsed timeline of one local recording.
///
/// The daemon writes asciicast v2 JSONL: a header line
/// `{"version":2,"width":…,"height":…,"timestamp":…,"host":…}` followed by
/// `[time, "o", data]` output events and `[time, "r", "COLSxROWS"]` resize
/// events. Malformed event lines are reported with their line number rather
/// than skipped: silently dropping a corrupt chunk would replay a terminal
/// transcript that never existed.
struct AsciicastRecording: Equatable, Sendable {
    let width: Int
    let height: Int
    let timestamp: Int?
    let host: String?
    let events: [AsciicastEvent]
    let duration: Double
    let outputByteCount: Int

    var isEmpty: Bool { events.isEmpty }
    var outputEventCount: Int {
        events.filter { if case .output = $0.kind { return true } else { return false } }.count
    }

    static func parse(_ content: String, fallbackInfo: RecordingInfo? = nil) throws -> AsciicastRecording {
        var lines: [(number: Int, text: String)] = []
        for (index, raw) in content.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { lines.append((index + 1, text)) }
        }
        guard let first = lines.first else { throw AsciicastError.empty }
        guard let headerValue = try? JSONDecoder().decode(JSONValue.self, from: Data(first.text.utf8)),
              let header = headerValue.objectValue else {
            throw AsciicastError.header(line: first.number, reason: L("不是 JSON 对象"))
        }
        let version = integer(header["version"])
        guard version == 2 else {
            throw AsciicastError.header(line: first.number,
                                        reason: L("不支持的 asciicast 版本（需要 2）"))
        }
        let headerWidth = integer(header["width"]) ?? fallbackInfo?.width ?? 80
        let headerHeight = integer(header["height"]) ?? fallbackInfo?.height ?? 24
        guard headerWidth > 0, headerHeight > 0 else {
            throw AsciicastError.header(line: first.number, reason: L("宽高无效"))
        }

        var events: [AsciicastEvent] = []
        var maxTime = 0.0
        var outputBytes = 0
        for item in lines.dropFirst() {
            guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(item.text.utf8)),
                  let fields = value.arrayValue else {
                throw AsciicastError.event(line: item.number, reason: L("不是事件数组"))
            }
            guard fields.count >= 3, let time = number(fields[0]), time.isFinite, time >= 0 else {
                throw AsciicastError.event(line: item.number, reason: L("时间戳无效"))
            }
            guard let type = fields[1].stringValue else {
                throw AsciicastError.event(line: item.number, reason: L("事件类型无效"))
            }
            maxTime = max(maxTime, time)
            switch type {
            case "o":
                guard let data = fields[2].stringValue else {
                    throw AsciicastError.event(line: item.number, reason: L("输出事件缺少字符串数据"))
                }
                outputBytes += data.utf8.count
                if !data.isEmpty { events.append(AsciicastEvent(time: time, kind: .output(data))) }
            case "r":
                guard let spec = fields[2].stringValue else {
                    throw AsciicastError.event(line: item.number, reason: L("尺寸变化事件缺少数据"))
                }
                let parts = spec.lowercased().split(separator: "x")
                guard parts.count == 2, let cols = Int(parts[0]), let rows = Int(parts[1]),
                      cols > 0, rows > 0 else {
                    throw AsciicastError.event(line: item.number, reason: L("尺寸变化格式应为 列x行"))
                }
                events.append(AsciicastEvent(time: time, kind: .resize(cols: cols, rows: rows)))
            default:
                // "i" (input), "m" (marker) and future event types do not
                // contribute bytes to the replayed terminal output.
                break
            }
        }
        // Stable sort by time so equal timestamps keep file order.
        let ordered = events.enumerated()
            .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
            .map(\.element)
        return AsciicastRecording(width: headerWidth, height: headerHeight,
                                  timestamp: integer(header["timestamp"]),
                                  host: header["host"]?.stringValue,
                                  events: ordered, duration: maxTime,
                                  outputByteCount: outputBytes)
    }

    private static func number(_ value: JSONValue?) -> Double? {
        switch value {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    private static func integer(_ value: JSONValue?) -> Int? {
        switch value {
        case .int(let value): return value
        case .double(let value) where value.rounded() == value: return Int(value)
        default: return nil
        }
    }
}

// MARK: - Playback model

/// PM20: deterministic, read-only playback of one asciicast recording.
///
/// The model owns the timeline, never an SSH connection or a PTY. Output is
/// fed to a `ReplayTerminalView`'s own libghostty-vt instance through
/// closures; nothing here can send input anywhere. Time only advances while
/// `isPlaying` is true, scaled by the selected speed, and every load/close
/// bumps a generation so a late reply or a stopped ticker from an old
/// recording can never feed the new one.
@MainActor @Observable
final class RecordingPlayerModel {
    enum Phase: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    enum Rate: Double, CaseIterable, Identifiable, Sendable {
        case half = 0.5
        case one = 1
        case two = 2
        case four = 4

        var id: Double { rawValue }
        var title: String {
            rawValue == floor(rawValue) ? "\(Int(rawValue))×" : String(format: "%g×", rawValue)
        }
    }

    private(set) var phase: Phase = .idle
    private(set) var info: RecordingInfo?
    private(set) var recording: AsciicastRecording?
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPlaying = false
    private(set) var finished = false
    private(set) var rate: Rate = .one

    var progress: Double {
        guard duration > 0 else { return finished ? 1 : 0 }
        return min(1, max(0, position / duration))
    }

    var positionDisplay: String { Self.time(position) }
    var durationDisplay: String { Self.time(duration) }

    @ObservationIgnored private var eventIndex = 0
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var ticking: Bool
    @ObservationIgnored private var onReset: ((Int, Int) -> Void)?
    @ObservationIgnored private var onOutput: ((String) -> Void)?
    @ObservationIgnored private var onResize: ((Int, Int) -> Void)?

    /// `ticking == false` is for tests: they drive the clock with `advance(by:)`.
    init(ticking: Bool = true) {
        self.ticking = ticking
    }

    static func time(_ seconds: Double) -> String {
        let total = max(0, seconds)
        let minutes = Int(total) / 60
        let rest = total - Double(minutes * 60)
        return String(format: "%d:%04.1f", minutes, rest)
    }

    // MARK: View attachment

    func attach(onReset: @escaping (Int, Int) -> Void,
                onOutput: @escaping (String) -> Void,
                onResize: @escaping (Int, Int) -> Void) {
        self.onReset = onReset
        self.onOutput = onOutput
        self.onResize = onResize
        if let recording {
            onReset(recording.width, recording.height)
        }
    }

    // MARK: Loading

    func load(info: RecordingInfo, service: (any RecordingService)?) async {
        generation = UUID()
        let token = generation
        stopTicker()
        isPlaying = false
        finished = false
        position = 0
        duration = 0
        eventIndex = 0
        recording = nil
        self.info = info
        phase = .loading

        guard let service else {
            guard token == generation else { return }
            phase = .failed(L("daemon 未连接，无法读取录制内容。"))
            return
        }
        do {
            let content = try await service.readRecording(id: info.id)
            guard token == generation else { return }
            let parsed = try AsciicastRecording.parse(content.content, fallbackInfo: content.info)
            self.info = content.info
            recording = parsed
            duration = max(parsed.duration, content.info.durationSeconds)
            position = 0
            eventIndex = 0
            finished = false
            phase = .ready
            if let recording { onReset?(recording.width, recording.height) }
        } catch {
            guard token == generation else { return }
            if let parseError = error as? AsciicastError {
                phase = .failed(L("录制损坏，无法回放：\(parseError.localizedDescription)"))
            } else {
                let failure = P3RequestFailure.classify(error)
                switch failure {
                case .unsupported:
                    phase = .failed(L("录制不存在或已被删除。"))
                case .unauthorized:
                    phase = .failed(L("当前令牌无权读取录制：需要不受限的管理员令牌。"))
                case .offline:
                    phase = .failed(L("daemon 未连接，无法读取录制内容。"))
                case .resultUnknown:
                    phase = .failed(L("读取录制时连接中断，请重试。"))
                default:
                    phase = .failed(L("读取录制失败：\(failure.daemonMessage)"))
                }
            }
        }
    }

    /// Switching to another recording invalidates everything from the old one.
    func invalidateLoading() {
        generation = UUID()
        stopTicker()
        isPlaying = false
        phase = .idle
        recording = nil
        info = nil
        position = 0
        duration = 0
        eventIndex = 0
        finished = false
    }

    // MARK: Transport controls

    func play() {
        guard phase == .ready, let recording, !isPlaying else { return }
        if finished || (duration > 0 && position >= duration) {
            resetTimeline(recording)
        }
        if duration <= 0 {
            flush(until: 0)
            finished = true
            isPlaying = false
            return
        }
        flush(until: position)
        if position >= duration && eventIndex >= recording.events.count {
            finished = true
            return
        }
        isPlaying = true
        finished = false
        startTicker()
    }

    func pause() {
        guard isPlaying else { return }
        isPlaying = false
        stopTicker()
    }

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }

    func restart(autoplay: Bool = true) {
        guard phase == .ready, let recording else { return }
        stopTicker()
        isPlaying = false
        resetTimeline(recording)
        if autoplay { play() }
    }

    func setRate(_ rate: Rate) {
        self.rate = rate
    }

    /// Scrub to an absolute recording time. The view is reset and re-fed with
    /// every event up to the target so the terminal shows exactly that moment.
    func seek(to target: Double) {
        guard phase == .ready, let recording else { return }
        let clamped = min(max(0, target), duration)
        let wasPlaying = isPlaying
        stopTicker()
        isPlaying = false
        eventIndex = 0
        onReset?(recording.width, recording.height)
        var index = 0
        while index < recording.events.count, recording.events[index].time <= clamped + 1e-9 {
            apply(recording.events[index])
            index += 1
        }
        eventIndex = index
        position = clamped
        if duration > 0 && clamped >= duration - 1e-9 {
            finished = true
            isPlaying = false
        } else {
            finished = false
            if wasPlaying { play() }
        }
    }

    /// Advance the playback clock by `delta` real seconds (already scaled by
    /// `rate` inside). Exposed so tests can step the timeline deterministically.
    func advance(by delta: Double) {
        guard isPlaying, phase == .ready, !finished, delta > 0 else { return }
        let next = min(duration, position + delta * rate.rawValue)
        flush(until: next)
        position = next
        if duration <= 0 || next >= duration - 1e-9 {
            position = duration
            flush(until: duration + 1e-9)
            finished = true
            isPlaying = false
            stopTicker()
        }
    }

    /// Called when the playback window closes: stop the ticker immediately and
    /// drop the view callbacks so a late wake-up cannot touch a dead view.
    func shutdown() {
        generation = UUID()
        stopTicker()
        isPlaying = false
        onReset = nil
        onOutput = nil
        onResize = nil
        phase = .idle
        recording = nil
        info = nil
        position = 0
        duration = 0
        eventIndex = 0
        finished = false
    }

    // MARK: Private

    private func resetTimeline(_ recording: AsciicastRecording) {
        position = 0
        eventIndex = 0
        finished = false
        isPlaying = false
        onReset?(recording.width, recording.height)
    }

    private func flush(until time: Double) {
        guard let recording else { return }
        while eventIndex < recording.events.count,
              recording.events[eventIndex].time <= time + 1e-9 {
            apply(recording.events[eventIndex])
            eventIndex += 1
        }
    }

    private func apply(_ event: AsciicastEvent) {
        switch event.kind {
        case .output(let data):
            onOutput?(data)
        case .resize(let cols, let rows):
            onResize?(cols, rows)
        }
    }

    private func startTicker() {
        guard ticking else { return }
        ticker?.cancel()
        let token = generation
        ticker = Task { [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled, let self, token == self.generation, self.isPlaying else { return }
                let now = ContinuousClock.now
                let elapsed = last.duration(to: now)
                last = now
                let seconds = Double(elapsed.components.seconds)
                    + Double(elapsed.components.attoseconds) / 1e18
                self.advance(by: seconds)
            }
        }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }
}
