import Foundation
import Observation

enum BinaryFileEntry: Equatable, Sendable {
    case read, write
}

enum BinaryFileWriteMode: String, CaseIterable, Identifiable {
    case create, replace, append

    var id: String { rawValue }

    var title: String {
        switch self {
        case .create: L("新建文件")
        case .replace: L("替换文件")
        case .append: L("追加字节")
        }
    }
}

struct BinaryFilePreview {
    let mode: BinaryFileWriteMode
    let operation: BinaryFileWrite
    let input: BinaryFileContent
    let expected: BinaryFileContent
}

@MainActor
protocol BinaryFileTransport {
    func target(host: String, path: String) throws -> RemoteEditorTarget
    func isCurrent(_ target: RemoteEditorTarget) -> Bool
    func read(_ target: RemoteEditorTarget) async throws -> BinaryFileSnapshot
    func readPage(_ target: RemoteEditorTarget, selection: BinaryFileRange) async throws -> BinaryFileReadPage
    func write(_ operation: BinaryFileWrite, content: BinaryFileContent) async throws -> BinaryFileSnapshot
}

extension BinaryFileTransport {
    func readPage(_ target: RemoteEditorTarget, selection: BinaryFileRange) async throws -> BinaryFileReadPage {
        throw DaemonError(message: L("此操作暂不可用。请刷新本地服务。"))
    }
}

@MainActor
struct WorkspaceBinaryFileTransport: BinaryFileTransport {
    let workspace: Workspace

    func target(host: String, path: String) throws -> RemoteEditorTarget {
        try BinaryFileIO.target(workspace: workspace, host: host, path: path)
    }

    func isCurrent(_ target: RemoteEditorTarget) -> Bool {
        BinaryFileIO.isCurrent(target, workspace: workspace)
    }

    func read(_ target: RemoteEditorTarget) async throws -> BinaryFileSnapshot {
        try await BinaryFileIO.read(target, workspace: workspace)
    }

    func readPage(_ target: RemoteEditorTarget, selection: BinaryFileRange) async throws -> BinaryFileReadPage {
        try await BinaryFileIO.readPage(target, selection: selection, workspace: workspace)
    }

    func write(_ operation: BinaryFileWrite, content: BinaryFileContent) async throws -> BinaryFileSnapshot {
        try await BinaryFileIO.write(operation, content: content, workspace: workspace)
    }
}

@Observable @MainActor
final class BinaryFileModel {
    var entry: BinaryFileEntry
    var host: String { didSet { if host != oldValue { targetEdited() } } }
    var path = "" { didSet { if !samePath(path, oldValue) { targetEdited() } } }
    var mode = BinaryFileWriteMode.create { didSet { preview = nil } }
    var input = "" { didSet { preview = nil } }
    var rangeKind = BinaryFileRangeKind.bytes { didSet { if rangeKind != oldValue { clearPage() } } }
    var rangeOffset = "0"
    var rangeStartLine = "1"
    var rangeLineCount = "100"
    var rangeTailBytes = "8192"
    var rangeBudget = "32768"
    private(set) var page: BinaryFileReadPage?
    private(set) var pageText: BinaryFilePageText?
    private var pageTarget: RemoteEditorTarget?
    private var pageRange: BinaryFileRange?
    private var priorRanges: [BinaryFileRange] = []
    private(set) var snapshot: BinaryFileSnapshot?
    private(set) var preview: BinaryFilePreview?
    private(set) var uncertain: BinaryFilePreview?
    private(set) var message: String?
    private(set) var busy = false
    private(set) var hasError = false
    @ObservationIgnored private let transport: any BinaryFileTransport

    init(entry: BinaryFileEntry, host: String, transport: any BinaryFileTransport) {
        self.entry = entry
        self.host = host
        self.transport = transport
    }

    var hasCurrentSnapshot: Bool {
        guard let snapshot, snapshot.target.host == host,
              samePath(snapshot.target.path, path) else { return false }
        return transport.isCurrent(snapshot.target)
    }

    private func samePath(_ first: String, _ second: String) -> Bool {
        first.utf8.elementsEqual(second.utf8)
    }

    private func targetEdited() {
        clearPage()
        snapshot = nil
        preview = nil
        if uncertain == nil { message = nil; hasError = false }
    }

    func read() async {
        guard !busy, uncertain == nil else { return }
        cancelPreview()
        clearPage()
        snapshot = nil
        busy = true
        defer { busy = false }
        do {
            let target = try transport.target(host: host, path: path)
            let result = try await transport.read(target)
            guard host == target.host, samePath(path, target.path), transport.isCurrent(target) else {
                throw staleTarget
            }
            snapshot = result
            report(L("已读取完整文件。"))
        } catch {
            report(error)
        }
    }

    var draftRange: BinaryFileRange? {
        guard let budget = Int(rangeBudget), (1...BinaryFileRange.maxReadBytes).contains(budget) else { return nil }
        switch rangeKind {
        case .bytes:
            guard let offset = UInt64(rangeOffset), offset <= UInt64.max - UInt64(budget) else { return nil }
            return .init(kind: .bytes, start: offset, count: budget, budget: budget)
        case .lines:
            guard let start = UInt64(rangeStartLine), start > 0,
                  let count = Int(rangeLineCount), count > 0 else { return nil }
            return .init(kind: .lines, start: start, count: count, budget: budget)
        case .tailLines:
            guard let count = Int(rangeLineCount), count > 0 else { return nil }
            return .init(kind: .tailLines, start: 0, count: count, budget: budget)
        case .tailBytes:
            guard let count = Int(rangeTailBytes), count > 0 else { return nil }
            return .init(kind: .tailBytes, start: 0, count: count, budget: budget)
        }
    }

    private var currentPageTarget: RemoteEditorTarget? {
        guard let target = pageTarget, host == target.host, samePath(path, target.path),
              transport.isCurrent(target) else { return nil }
        return target
    }

    var hasCurrentPage: Bool { page != nil && currentPageTarget != nil }
    var canReadPreviousPage: Bool { hasCurrentPage && !priorRanges.isEmpty }
    var nextRange: BinaryFileRange? {
        guard hasCurrentPage, let page else { return nil }
        return pageRange?.next(after: page)
    }

    private func clearPage() {
        pageTarget = nil
        pageRange = nil
        page = nil
        pageText = nil
        priorRanges = []
    }

    func readSegment() async {
        guard !busy, uncertain == nil, preview == nil, let selection = draftRange else { return }
        clearPage()
        do {
            let target = try transport.target(host: host, path: path)
            await loadPage(selection, target: target)
        } catch {
            report(error)
        }
    }

    func refreshPage() async {
        guard !busy, let selection = pageRange, let target = currentPageTarget else { return }
        await loadPage(selection, target: target)
    }

    func readNextPage() async {
        guard !busy, let selection = nextRange, let target = currentPageTarget,
              let previousRange = pageRange, let previous = page else { return }
        if await loadPage(selection, target: target, following: previous) {
            priorRanges.append(previousRange)
        }
    }

    func readPreviousPage() async {
        guard !busy, let selection = priorRanges.last, let target = currentPageTarget,
              let current = page else { return }
        if await loadPage(selection, target: target, comparing: current) { _ = priorRanges.popLast() }
    }

    @discardableResult private func loadPage(_ selection: BinaryFileRange, target: RemoteEditorTarget,
                                              following previous: BinaryFileReadPage? = nil,
                                              comparing current: BinaryFileReadPage? = nil) async -> Bool {
        guard uncertain == nil, preview == nil else { return false }
        snapshot = nil
        busy = true
        defer { busy = false }
        do {
            guard transport.isCurrent(target) else { throw staleTarget }
            let result = try await transport.readPage(target, selection: selection)
            guard host == target.host, samePath(path, target.path), transport.isCurrent(target) else {
                throw staleTarget
            }
            if previous.map({ !result.follows($0) }) == true
                || current.map({ !result.matchesVersion(of: $0) }) == true {
                clearPage()
                throw DaemonError(message: L("文件已变化或分段不连续，请重新读取。"))
            }
            let carry = previous == nil ? Data() : pageText?.carry ?? Data()
            pageTarget = target
            pageRange = selection
            page = result
            pageText = result.text(carry: carry)
            message = nil
            hasError = false
            return true
        } catch {
            report(error)
            return false
        }
    }

    func prepare() {
        guard !busy, uncertain == nil else { return }
        preview = nil
        do {
            let content = try BinaryFileContent(base64: input)
            let operation: BinaryFileWrite
            if mode == .create {
                let target = try transport.target(host: host, path: path)
                guard transport.isCurrent(target) else { throw staleTarget }
                operation = .create(target)
            } else {
                guard let snapshot, hasCurrentSnapshot else {
                    throw DaemonError(message: L("替换或追加前，请读取同一主机和路径的完整文件。"))
                }
                operation = mode == .replace ? .replace(snapshot) : .append(snapshot)
            }
            preview = try BinaryFilePreview(mode: mode, operation: operation, input: content,
                                            expected: operation.finalContent(content))
            message = nil
            hasError = false
        } catch {
            report(error)
        }
    }

    func cancelPreview() { preview = nil }

    func confirm() async {
        guard !busy, uncertain == nil, let prepared = preview else { return }
        preview = nil
        guard transport.isCurrent(prepared.operation.target) else {
            report(staleTarget)
            return
        }
        busy = true
        defer { busy = false }
        do {
            snapshot = try await transport.write(prepared.operation, content: prepared.input)
            clearPage()
            input = ""
            report(L("写入已完成，服务端已核对完整文件。"))
        } catch let error as DaemonError where error.kind == .resultUnknown {
            uncertain = prepared
            snapshot = nil
            report(error)
        } catch {
            snapshot = nil
            report(error)
        }
    }

    func checkWrite() async {
        guard !busy, let pending = uncertain else { return }
        busy = true
        defer { busy = false }
        do {
            let current = try await transport.read(pending.operation.target)
            guard current.content == pending.expected else {
                report(L("现场文件与预期不同，写入仍待核对。"), isError: true)
                return
            }
            uncertain = nil
            snapshot = current
            input = ""
            report(L("已只读核对，完整文件与预期一致。"))
        } catch {
            report(error)
        }
    }

    func leaveUncertainFile() {
        guard !busy, uncertain != nil else { return }
        // This window keeps uncertain targets blocked even if closed and reopened.
        // Explicitly moving on clears the draft and path, never resubmits it.
        uncertain = nil
        path = ""
        input = ""
    }

    func loadLocalFile(_ url: URL) {
        guard !busy, uncertain == nil else { return }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let bytes = try file.read(upToCount: RemoteEditorLimits.maxBytes + 1) ?? Data()
            let content = try BinaryFileContent(bytes: bytes)
            guard !bytes.isEmpty else {
                throw DaemonError(message: L("请输入有效的 Base64 文件内容。空白输入不会写入。"))
            }
            input = content.base64
            report(L("已载入本地文件的完整字节。"))
        } catch {
            report(error)
        }
    }

    private var staleTarget: DaemonError {
        DaemonError(message: L("服务、主机路由或文件读写能力已变化，请重新选择并核对。"))
    }

    private func report(_ message: String, isError: Bool = false) {
        self.message = message
        hasError = isError
    }

    private func report(_ error: any Error) {
        report((error as? DaemonError)?.policyExplanation ?? error.localizedDescription, isError: true)
    }
}
