import Foundation

enum ExecutionOutputUnit: Hashable, CaseIterable {
    case mebibytes
    case bytes

    var label: String {
        switch self {
        case .mebibytes: "MiB"
        case .bytes: L("字节")
        }
    }
}

struct ExecutionStdinFile: Sendable {
    // The daemon's JSON extractor limits request bodies to 2 MiB.
    static let requestBodyLimit = 2 * 1024 * 1024
    static let previewByteLimit = 4096

    let text: String
    let byteCount: Int

    var preview: String { String(decoding: text.utf8.prefix(Self.previewByteLimit), as: UTF8.self) }
    var previewIsPartial: Bool { byteCount > Self.previewByteLimit }

    static func load(_ url: URL) throws -> Self {
        let data = try read(url)
        let text = String(decoding: data, as: UTF8.self)
        guard data.elementsEqual(text.utf8) else {
            throw Issue.invalidUTF8
        }
        return Self(text: text, byteCount: data.count)
    }

    static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data: Data
        do {
            let file = url.resolvingSymlinksInPath()
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw Issue.unreadable
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            data = try handle.read(upToCount: requestBodyLimit + 1) ?? Data()
        } catch {
            throw Issue.unreadable
        }
        guard data.count <= requestBodyLimit else { throw Issue.tooLarge }
        return data
    }

    enum Issue: LocalizedError {
        case unreadable, invalidUTF8, tooLarge

        var errorDescription: String? {
            switch self {
            case .unreadable: L("无法读取标准输入文件。请确认文件仍可访问，或选择其他文件。")
            case .invalidUTF8: L("标准输入文件必须是 UTF-8 文本。")
            case .tooLarge: L("标准输入文件超过 2 MiB。请选择更小的文件。")
            }
        }
    }
}
