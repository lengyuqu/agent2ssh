import Foundation
import Observation

/// Per-pane, per-side sort choice. Each browser owns its own value, so local
/// and remote lists sort independently and keep their choice across reloads,
/// filters and tab switches.
enum FileSortKey: String, CaseIterable, Sendable {
    case name, size, modified

    var label: String {
        switch self {
        case .name: return L("名称")
        case .size: return L("大小")
        case .modified: return L("修改时间")
        }
    }
}

enum FileSortDirection: String, Sendable {
    case ascending, descending

    var label: String {
        self == .ascending ? L("升序") : L("降序")
    }

    var indicator: String { self == .ascending ? "↑" : "↓" }

    var flipped: FileSortDirection {
        self == .ascending ? .descending : .ascending
    }
}

struct FileSort: Equatable, Sendable {
    var key: FileSortKey = .name
    var direction: FileSortDirection = .ascending

    static let `default` = FileSort()

    func toggling(_ key: FileSortKey) -> FileSort {
        if self.key == key {
            return FileSort(key: key, direction: direction.flipped)
        }
        return FileSort(key: key, direction: .ascending)
    }
}

/// Pure sort rules shared by local and remote listings.
///
/// Invariants (independent of direction):
/// - directories group ahead of regular/other entries;
/// - missing sizes or modification times sort last;
/// - equal primary values keep a stable natural-name order, then UTF-8 id
///   order so two canonically equivalent spellings never swap places.
enum FileEntrySort {
    static func sorted(_ entries: [FileEntry], by sort: FileSort) -> [FileEntry] {
        entries.sorted { compare($0, $1, by: sort) == .orderedAscending }
    }

    static func compare(_ a: FileEntry, _ b: FileEntry, by sort: FileSort) -> ComparisonResult {
        if a.isDirectory != b.isDirectory {
            return a.isDirectory ? .orderedAscending : .orderedDescending
        }
        // localizedStandardCompare is the system's natural-order comparison
        // (numeric runs, case and diacritic insensitive), matching the web
        // panel's numeric localeCompare.
        let naturalName = a.name.localizedStandardCompare(b.name)
        let lhsMissing: Bool
        let rhsMissing: Bool
        let primary: ComparisonResult
        switch sort.key {
        case .name:
            lhsMissing = false
            rhsMissing = false
            primary = naturalName
        case .size:
            lhsMissing = a.size == nil
            rhsMissing = b.size == nil
            primary = compareValue(a.size, b.size)
        case .modified:
            lhsMissing = a.modifiedUnix == nil
            rhsMissing = b.modifiedUnix == nil
            primary = compareValue(a.modifiedUnix, b.modifiedUnix)
        }
        // Missing values always sit last, independent of direction.
        if lhsMissing != rhsMissing {
            return lhsMissing ? .orderedDescending : .orderedAscending
        }
        if primary != .orderedSame {
            return sort.direction == .ascending ? primary : flip(primary)
        }
        if naturalName != .orderedSame { return naturalName }
        return a.id.lexicographicallyPrecedes(b.id) ? .orderedAscending : .orderedDescending
    }

    private static func compareValue<T: Comparable>(_ a: T?, _ b: T?) -> ComparisonResult {
        guard let a, let b else { return .orderedSame }
        return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }

    private static func flip(_ result: ComparisonResult) -> ComparisonResult {
        switch result {
        case .orderedAscending: return .orderedDescending
        case .orderedDescending: return .orderedAscending
        case .orderedSame: return .orderedSame
        }
    }
}

/// The frozen identity of an in-app drag between the two columns of one file
/// panel. The pane, attachment, paths and file names are captured at the
/// source so the drop and confirmation can check them against live state.
struct FileDragPayload: Codable, Sendable {
    static let version = 2

    // SwiftUI's String overload accepts this private pasteboard identifier
    // without requiring a bundle-wide declaration for each open pane.
    static func typeIdentifier(for paneID: UUID) -> String {
        "org.agent2ssh.native.terminal-file-drag.\(paneID.uuidString.lowercased())"
    }

    let version: Int
    let paneID: UUID
    let sessionID: UUID
    let revision: UUID
    let side: FileSide
    let directory: String
    let destination: String
    let names: [String]
    let host: String

    init(paneID: UUID, sessionID: UUID, revision: UUID, side: FileSide,
         directory: String, destination: String, names: [String], host: String) {
        self.version = Self.version
        self.paneID = paneID
        self.sessionID = sessionID
        self.revision = revision
        self.side = side
        self.directory = directory
        self.destination = destination
        self.names = names
        self.host = host
    }

    static func decode(_ data: Data) -> FileDragPayload? {
        guard let payload = try? JSONDecoder().decode(FileDragPayload.self, from: data),
              payload.version == version, !payload.names.isEmpty else { return nil }
        return payload
    }

    func encode() -> Data? {
        try? JSONEncoder().encode(self)
    }
}

/// Owns an individual pane's gesture and pending confirmation. Only the
/// random token travels through NSItemProvider. The paths and source entries
/// stay in the pane, and delivery of a token can only stage a confirmation.
@MainActor @Observable
final class FilePaneDrop {
    struct Scope: Equatable {
        let paneID: UUID
        let sessionID: UUID
        let revision: UUID
        let workspaceInstance: UUID
        let daemonInstance: String?
        let service: String?
        let localDirectory: Data
        let remoteDirectory: Data
        let managed: Bool

        func directory(_ side: FileSide) -> Data {
            side == .local ? localDirectory : remoteDirectory
        }
    }

    struct Gesture {
        let id = UUID()
        let scope: Scope
        let payload: FileDragPayload
        let entries: [FileEntry]

        var token: Data { Data(id.uuidString.utf8) }
        var target: FileSide { payload.side.other }

        func matches(_ plan: FileTransferPlan) -> Bool {
            plan.direction == payload.side &&
                Data(plan.source.utf8) == scope.directory(payload.side) &&
                Data(plan.destination.utf8) == scope.directory(target) &&
                entries.count == plan.entries.count &&
                zip(entries, plan.entries).allSatisfy { frozen, current in
                    frozen.id == current.id && frozen.kind == current.kind &&
                        FileVersionHint(frozen) == FileVersionHint(current)
                }
        }
    }

    private enum Phase {
        case dragging(Gesture)
        case delivering(Gesture)
        case confirming(Gesture)

        var gesture: Gesture {
            switch self {
            case .dragging(let gesture), .delivering(let gesture), .confirming(let gesture): gesture
            }
        }
    }

    private var phase: Phase?
    private(set) var hoveredSide: FileSide?

    var confirmation: Gesture? {
        if case .confirming(let gesture) = phase { return gesture }
        return nil
    }

    func begin(_ payload: FileDragPayload, plan: FileTransferPlan, scope: Scope) -> Gesture? {
        guard confirmation == nil else { return nil }
        cancel()
        let gesture = Gesture(scope: scope, payload: payload, entries: plan.entries)
        guard payload.paneID == scope.paneID, payload.sessionID == scope.sessionID,
              payload.revision == scope.revision, !plan.entries.isEmpty,
              plan.entries.map(\.id) == payload.names.map({ Data($0.utf8) }),
              Data(payload.directory.utf8) == scope.directory(payload.side),
              Data(payload.destination.utf8) == scope.directory(gesture.target),
              gesture.matches(plan) else { return nil }
        phase = .dragging(gesture)
        return gesture
    }

    func candidate(for side: FileSide, current: Scope?) -> Gesture? {
        guard case .dragging(let gesture) = phase, gesture.target == side, gesture.scope == current else { return nil }
        return gesture
    }

    func hover(_ side: FileSide, current: Scope?) {
        guard candidate(for: side, current: current) != nil else { leave(side); return }
        if hoveredSide != side { hoveredSide = side }
    }

    func leave(_ side: FileSide) {
        if hoveredSide == side { hoveredSide = nil }
    }

    func beginDelivery(to side: FileSide, current: Scope?) -> UUID? {
        guard let gesture = candidate(for: side, current: current) else { return nil }
        hoveredSide = nil
        phase = .delivering(gesture)
        return gesture.id
    }

    func isDelivering(_ id: UUID) -> Bool {
        if case .delivering(let gesture) = phase { return gesture.id == id }
        return false
    }

    func receive(_ data: Data?, id: UUID, current: Scope?) -> Gesture? {
        guard case .delivering(let gesture) = phase, gesture.id == id else { return nil }
        guard data == gesture.token, gesture.scope == current else { cancel(); return nil }
        phase = .confirming(gesture)
        return gesture
    }

    func consumeConfirmation(_ id: UUID, current: Scope?) -> Gesture? {
        guard let gesture = confirmation, gesture.id == id else { return nil }
        cancel()
        return gesture.scope == current ? gesture : nil
    }

    /// Return whether the pointer had already dropped, so only a cancelled
    /// confirmation or provider read needs a status message.
    func invalidate(unless current: Scope?) -> Bool {
        guard let phase, phase.gesture.scope != current else { return false }
        cancel()
        if case .dragging = phase { return false }
        return true
    }

    func cancel() {
        phase = nil
        hoveredSide = nil
    }
}

/// Pure gate for a drop, pinned without a daemon or a window. A rejection
/// means no request is dispatched and no destination is touched.
enum FileDropEvaluator {
    struct Context: Sendable {
        let payload: FileDragPayload
        let targetPaneID: UUID
        var targetSessionID: UUID
        var targetRevision: UUID
        let targetSide: FileSide
        /// The destination directory still shown when the gate is evaluated.
        let currentTargetDirectory: String
        let sourceDirectory: String
        let sourceEntries: [FileEntry]
        let sourceSettled: Bool
        let targetSettled: Bool
        let connected: Bool
        var running: Bool
    }

    enum Outcome: Sendable {
        case accepted(side: FileSide, entries: [FileEntry])
        case rejected(String)
    }

    static func evaluate(_ context: Context) -> Outcome {
        let payload = context.payload
        guard payload.paneID == context.targetPaneID else {
            return .rejected(L("拖放已失效：不属于此文件面板，未发送传输。"))
        }
        guard payload.sessionID == context.targetSessionID,
              payload.revision == context.targetRevision else {
            return .rejected(L("拖放已失效：连接已换代，未发送传输。"))
        }
        guard payload.side != context.targetSide else {
            return .rejected(L("拖放已失效：只能在同一面板的两栏之间传输。"))
        }
        guard context.connected, !context.running,
              context.sourceSettled, context.targetSettled else {
            return .rejected(L("拖放已失效：目录尚未就绪或正在传输，未发送传输。"))
        }
        guard payload.directory.utf8.elementsEqual(context.sourceDirectory.utf8) else {
            return .rejected(L("拖放已失效：源目录已改变，未发送传输。"))
        }
        guard payload.destination.utf8.elementsEqual(context.currentTargetDirectory.utf8) else {
            return .rejected(L("拖放已失效：目标目录已改变，未发送传输。"))
        }
        var resolved: [FileEntry] = []
        resolved.reserveCapacity(payload.names.count)
        for name in payload.names {
            guard let entry = context.sourceEntries.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) else {
                return .rejected(L("拖放已失效：源文件已不在列表中，未发送传输。"))
            }
            guard entry.transferable else {
                return .rejected(L("拖放已失效：包含不可传输的项目，未发送传输。"))
            }
            resolved.append(entry)
        }
        return .accepted(side: payload.side, entries: resolved)
    }
}
