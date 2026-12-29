import Foundation

/// Shared row content for the AppKit file manager and the terminal file list.
struct FileRowPresentation {
    let entry: FileEntry

    var symbol: String {
        switch entry.kind {
        case .directory: "folder.fill"
        case .regular: "doc"
        case .symlink: "link"
        case .other: "doc.questionmark"
        }
    }

    var kind: String {
        switch entry.kind {
        case .directory: return L("文件夹")
        case .symlink: return L("链接")
        case .other: return L("其他")
        case .regular:
            let suffix = (entry.name as NSString).pathExtension
            return suffix.isEmpty ? L("文件") : L("\(suffix.uppercased()) 文件")
        }
    }

    var size: String? {
        guard entry.kind == .regular, let bytes = entry.size else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }

    var modified: String? {
        entry.modifiedUnix.map {
            Date(timeIntervalSince1970: $0).formatted(date: .numeric, time: .shortened)
        }
    }

    var detail: String {
        [kind, size, modified].compactMap { $0 }.joined(separator: " · ")
    }

    var help: String { entry.name + "\n" + detail }

    static func sameRow(_ first: FileEntry, _ second: FileEntry) -> Bool {
        first.name.utf8.elementsEqual(second.name.utf8) && first.kind == second.kind
            && first.size == second.size && first.modifiedUnix == second.modifiedUnix
    }

    struct IndependentColumns: Equatable {
        let width: CGFloat

        var showsSize: Bool { width >= 286 }
        var showsModified: Bool { width >= 420 }
    }

    /// The terminal has preferred thresholds for the entire panel. Respect
    /// them while leaving room for names when the split is dragged off-center.
    static func terminalColumns(panel: FileColumnBudget, paneWidth: CGFloat) -> FileColumnBudget {
        FileColumnBudget(width: min(panel.width, Double(paneWidth) * 2))
    }
}
