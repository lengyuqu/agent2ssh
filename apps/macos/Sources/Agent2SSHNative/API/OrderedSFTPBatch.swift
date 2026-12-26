import Foundation

enum OrderedSFTPAction: String, CaseIterable, Identifiable, Sendable {
    case stat, list = "ls", read, home, resolve, readlink, checksum, search
    case create, replace, append, mkdir, rename, copy, chmod, rm, rmdir, removeTree = "rm-rf"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .stat: L("文件详情")
        case .list: L("列出目录")
        case .read: L("读取内容")
        case .home: L("远端主目录")
        case .resolve: L("解析远端路径")
        case .readlink: L("读取链接")
        case .checksum: L("校验 SHA-256")
        case .search: L("按通配符搜索")
        case .create: L("新建文件")
        case .replace: L("替换文件")
        case .append: L("追加字节")
        case .mkdir: L("新建目录")
        case .rename: L("移动或重命名")
        case .copy: L("复制文件")
        case .chmod: L("修改权限")
        case .rm: L("删除文件")
        case .rmdir: L("删除空目录")
        case .removeTree: L("永久删除目录树")
        }
    }

    var operation: String {
        switch self {
        case .home, .resolve, .readlink, .checksum, .search, .copy, .chmod: "file"
        case .create, .replace, .append: "write"
        default: rawValue
        }
    }

    var isMutation: Bool {
        switch self {
        case .stat, .list, .read, .home, .resolve, .readlink, .checksum, .search: false
        default: true
        }
    }

    var requiresContent: Bool { operation == "write" }
    var requiresPriorDigest: Bool { self == .replace || self == .append }
    var requiresDestination: Bool { self == .rename || self == .copy }
    var isRemoval: Bool { self == .rm || self == .rmdir || self == .removeTree }
    var supportsRoot: Bool {
        switch self {
        case .stat, .list, .search, .resolve: true
        default: false
        }
    }
}

struct OrderedSFTPDraft: Identifiable {
    let id = UUID()
    var action: OrderedSFTPAction = .stat
    var host = ""
    var path = ""
    var destination = ""
    var parameter = ""
    var content = ""

    @MainActor func prepare(host defaultHost: String, route: SharedHostRoute) throws -> OrderedSFTPItem {
        let program = action.operation
        let selectedPath = action == .home ? "." : try Self.checkedPath(path, allowRoot: action.supportsRoot)
        var item = OrderedSFTPItem(
            id: id, host: host.isEmpty ? defaultHost : host, operation: program, path: selectedPath,
            expectedRoute: .init(route: route), action: program == "file" ? action.rawValue : nil)
        if action.requiresDestination {
            let destination = try Self.checkedPath(destination, allowRoot: false)
            guard !selectedPath.utf8.elementsEqual(destination.utf8) else {
                throw DaemonError(message: L("源路径与目标路径必须不同。"))
            }
            if action == .rename { item.oldPath = selectedPath; item.newPath = destination }
            if action == .copy { item.targetPath = destination }
        }
        if action.requiresContent {
            let input = try BinaryFileContent(base64: content)
            item.contentBase64 = input.base64
            item.contentSize = input.bytes.count
            item.contentSha256 = input.sha256
            item.verify = true
            item.append = action == .append
            if action.requiresPriorDigest {
                let digest = parameter.lowercased()
                guard digest.utf8.count == 64,
                      digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                    throw DaemonError(message: L("请填写原文件完整内容的 SHA-256。"))
                }
                item.expectedSha256 = digest
            }
        }
        if action == .chmod {
            guard let mode = AdvancedSftpController.parseMode(parameter) else {
                throw DaemonError(message: L("请填写 3 或 4 位八进制权限。"))
            }
            item.mode = mode
        }
        if action == .search {
            guard !parameter.isEmpty, !parameter.contains("/"), !parameter.utf8.contains(0) else {
                throw DaemonError(message: L("请填写文件名通配符。"))
            }
            item.pattern = parameter
        }
        if action == .read { item.maxBytes = OrderedSFTPRequest.pageBytes }
        if action == .list || action == .search { item.limit = OrderedSFTPRequest.listEntries }
        return item
    }

    private static func checkedPath(_ path: String, allowRoot: Bool) throws -> String {
        guard FilePath.shellQuoted(path) != nil,
              (path == "/" && allowRoot) ||
               path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().allSatisfy({
                   FilePath.validName(String($0))
               }) else {
            throw DaemonError(message: L("请核对远端绝对路径。"))
        }
        return path
    }
}

struct OrderedSFTPItem: Encodable, Sendable {
    let id: UUID
    let host: String
    let operation: String
    let path: String
    let expectedRoute: RemoteEditorRoutePayload
    var action: String?
    var oldPath: String?
    var newPath: String?
    var targetPath: String?
    var mode: UInt32?
    var pattern: String?
    var limit: Int?
    var maxBytes: Int?
    var contentBase64: String?
    var expectedSha256: String?
    var append: Bool?
    var verify: Bool?
    var contentSize: Int = 0
    var contentSha256: String? = nil
    let timeoutSecs = 30

    func accepts(_ row: OrderedSFTPReport.Row) -> Bool {
        guard row.id.flatMap(UUID.init(uuidString:)) == id, row.host == host, row.operation == operation else {
            return false
        }
        guard row.ok, let contentSha256 else { return true }
        guard let result = row.result, result["verified"] == .bool(true),
              result["replaced"] == .bool(expectedSha256 != nil),
              let resultDigest = result["sha256"]?.stringValue else { return false }
        if append == true { return resultDigest.utf8.count == 64 }
        return resultDigest.lowercased() == contentSha256 && result["size"] == .int(contentSize)
    }

    enum CodingKeys: String, CodingKey {
        case id, host, operation, path, expectedRoute, action, oldPath, newPath, targetPath
        case mode, pattern, limit, maxBytes, contentBase64, expectedSha256, append, verify, timeoutSecs
    }
}

struct OrderedSFTPRequest: Encodable, Sendable {
    static let itemLimit = 32
    static let pageBytes = 128 * 1024
    static let listEntries = 100
    static let writeBudget = 10 * 1024 * 1024

    let source = "native"
    let batchId: UUID
    let items: [OrderedSFTPItem]
    let stopOnError: Bool?
    var maxReadBytes: Int = itemLimit * pageBytes
    var maxListEntries: Int = itemLimit * listEntries
}

struct OrderedSFTPReport: Decodable, Sendable {
    struct Row: Decodable, Sendable {
        let index: Int
        let id: String?
        let host: String?
        let operation: String
        let ok: Bool
        let status: Int
        let result: JSONValue?
        let error: SharedOperationError?
    }

    let batchId: UUID
    let finished: Bool
    let total: Int
    let completed: Int
    let successful: Int
    let failed: Int
    let skipped: Int?
    let results: [Row]

    func matches(id: UUID, items: [OrderedSFTPItem]?) -> Bool {
        guard batchId == id, (1...OrderedSFTPRequest.itemLimit).contains(total),
              completed == results.count, completed <= total,
              successful == results.filter(\.ok).count, failed == completed - successful,
              (skipped ?? 0) == (finished ? total - completed : 0),
              results.enumerated().allSatisfy({ $0.offset == $0.element.index }) else {
            return false
        }
        guard let items else { return true }
        return total == items.count && zip(results, items).allSatisfy {
            $1.accepts($0)
        }
    }
}
