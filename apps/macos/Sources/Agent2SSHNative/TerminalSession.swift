import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class TerminalSession: Identifiable {
    private enum Phase { case opening, attached, draining, closed }

    let id = UUID()
    private let profile: Host
    let number: Int
    var host: String { profile.name }
    var nickname = ""
    var defaultTitle: String { number == 1 ? host : "\(host) · \(number)" }
    var title: String { nickname.isEmpty ? defaultTitle : "\(defaultTitle) · \(nickname)" }
    var address: String { profile.address }
    func matches(_ host: Host) -> Bool { !host.changesConnection(from: profile) }
    let view: TerminalInputView
    let files = TerminalFiles()
    private(set) var cwd: String?
    var canUseFiles: Bool { phase == .attached && files.connected }
    @ObservationIgnored private var directoryParser = TerminalDirectoryParser()
    private(set) var terminalId: String?
    private(set) var recordingId: String?
    private(set) var fingerprintSha256: String?
    private(set) var status = "正在打开终端…"
    private(set) var hasNewOutput = false
    @ObservationIgnored var visible = true {
        didSet {
            if visible { hasNewOutput = false }
            if !visible, let window = view.window, window.firstResponder === view {
                window.makeFirstResponder(nil)
            }
        }
    }
    private(set) var error: String?
    private var phase = Phase.opening
    var isOpening: Bool { phase == .opening }
    var isClosed: Bool { phase == .closed }

    @ObservationIgnored private var network: URLSession?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var receiveTask: Task<Void, Never>?
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var pending = [URLSessionWebSocketTask.Message]()
    @ObservationIgnored private var pendingBytes = 0
    @ObservationIgnored private var nextSize: String?
    @ObservationIgnored private var lastSize: String?

    init(profile: Host, number: Int) {
        self.profile = profile
        self.number = number
        view = TerminalInputView(frame: CGRect(x: 0, y: 0, width: 650, height: 420))
        view.sendUserInput = { [weak self] data in
            guard let self, visible else { return }
            enqueue(data)
        }
        view.sendTerminalReply = { [weak self] data in self?.enqueue(data) }
        view.resizePTY = { [weak self] cols, rows in self?.sizeChanged(cols: cols, rows: rows) }
        view.pasteRefused = { [weak self] in
            self?.error = "无法粘贴此文本。多行粘贴需要远端启用括号粘贴模式。"
        }
    }

    func start(on daemon: Daemon, revision: UUID? = nil) {
        receiveTask = Task { [weak self] in
            guard let self else { return }
            do {
                let request = try await daemon.terminalRequest(host: self.host, revision: revision)
                guard !Task.isCancelled else { return }
                let network = Daemon.session(requestTimeout: 30)
                let socket = network.webSocketTask(with: request)
                self.network = network
                self.socket = socket
                socket.resume()
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard !Task.isCancelled, self.phase != .closed else { return }
                    switch message {
                    case let .data(data):
                        if let path = directoryParser.consume(data) { cwd = path }
                        self.view.feed(data)
                        if !visible && !hasNewOutput && !data.isEmpty { hasNewOutput = true }
                    case let .string(json):
                        self.handleControl(json, daemon: daemon, revision: revision)
                    @unknown default:
                        break
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let response = self.socket?.response as? HTTPURLResponse
                let handshake = response.flatMap { (400...599).contains($0.statusCode) ? $0.statusCode : nil }
                if let handshake {
                    let reason = HTTPURLResponse.localizedString(forStatusCode: handshake)
                    self.error = "终端握手失败（HTTP \(handshake) · \(reason)）。"
                } else if self.phase != .draining,
                          self.socket?.closeCode == .invalid || self.socket == nil {
                    if self.error == nil {
                        self.error = self.phase == .opening
                            ? "终端握手失败。\(error.localizedDescription)" : error.localizedDescription
                    }
                }
                self.close()
            }
        }
    }

    private func handleControl(_ json: String, daemon: Daemon, revision: UUID?) {
        struct Control: Decodable {
            let type: String
            let error: String?
            let message: String?
            let terminalId: String?
            let recordingId: String?
            let fingerprintSha256: String?
        }
        guard let control = try? Daemon.decode(Control.self, from: Data(json.utf8)) else { return }
        switch control.type {
        case "connected":
            phase = .attached
            status = "SSH 已连接"
            terminalId = control.terminalId
            if let revision, let id = control.terminalId.flatMap(UUID.init(uuidString:)) {
                files.bind(TerminalFileAPI(daemon: daemon, revision: revision, terminal: id))
            }
            recordingId = control.recordingId
            fingerprintSha256 = control.fingerprintSha256
            let terminal = view.terminalDimensions
            sizeChanged(cols: terminal.cols, rows: terminal.rows)
        case "error":
            error = control.error ?? "终端错误"
        case "shutdown":
            phase = .draining
            files.disconnect()
            status = control.message ?? "daemon 正在关闭…"
            pending.removeAll()
            pendingBytes = 0
            nextSize = nil
        default:
            break
        }
    }

    func focus() {
        guard visible, !isClosed else { return }
        view.window?.makeFirstResponder(view)
    }

    func insertRemotePath(_ path: String) {
        guard visible, canUseFiles, let quoted = FilePath.shellQuoted(path) else { return }
        focus()
        view.pasteText(quoted)
    }

    func close() {
        guard phase != .closed else { return }
        visible = false
        phase = .closed
        files.disconnect()
        status = "终端已关闭"
        receiveTask?.cancel()
        receiveTask = nil
        sendTask?.cancel()
        sendTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        network?.invalidateAndCancel()
        network = nil
        pending.removeAll()
        pendingBytes = 0
        nextSize = nil
    }

    private func enqueue(_ data: Data) {
        guard phase == .attached, !data.isEmpty else { return }
        guard pendingBytes + data.count <= 1_048_576 else {
            error = "终端输入队列已满。请先核对远端输入行。"
            return
        }
        pending.append(.data(data))
        pendingBytes += data.count
        flush()
    }

    private func sizeChanged(cols newCols: Int, rows newRows: Int) {
        guard let cols = UInt16(exactly: newCols), let rows = UInt16(exactly: newRows),
              cols > 0, rows > 0 else { return }
        nextSize = "{\"type\":\"resize\",\"cols\":\(cols),\"rows\":\(rows)}"
        flush()
    }

    private func flush() {
        guard phase == .attached, sendTask == nil, let socket else { return }
        sendTask = Task { [weak self] in
            guard let self else { return }
            defer { self.sendTask = nil }
            do {
                while self.phase == .attached, !Task.isCancelled {
                    if let size = self.nextSize {
                        self.nextSize = nil
                        if self.lastSize != size {
                            try await socket.send(.string(size))
                            self.lastSize = size
                        }
                    }
                    guard self.phase == .attached, !self.pending.isEmpty else {
                        if self.nextSize != nil { continue }
                        break
                    }
                    let message = self.pending.removeFirst()
                    if case .data(let data) = message { self.pendingBytes -= data.count }
                    try await socket.send(message)
                }
            } catch {
                guard !Task.isCancelled, self.phase == .attached else { return }
                self.error = "本次输入是否送达待确认。\(error.localizedDescription)"
                self.close()
            }
        }
    }

}

struct TerminalPane: NSViewRepresentable {
    let terminal: TerminalSession

    func makeNSView(context: Context) -> TerminalInputView {
        terminal.view
    }

    func updateNSView(_ nsView: TerminalInputView, context: Context) {}
}
