import CoreGraphics
import Foundation

/// One column of the audit list. Visibility is a client-side view preference:
/// hiding a column never changes which rows were queried or exported.
enum AuditColumn: String, CaseIterable, Identifiable, Sendable {
    case host
    case source
    case time
    case command
    case decision
    case result
    case exitCode
    case risk
    case duration
    case changeID
    case reason
    case id

    var id: String { rawValue }

    var title: String {
        switch self {
        case .host: L("主机")
        case .source: L("来源")
        case .time: L("时间")
        case .command: L("命令")
        case .decision: L("决策")
        case .result: L("结果")
        case .exitCode: L("退出码")
        case .risk: L("风险")
        case .duration: L("耗时")
        case .changeID: L("变更编号")
        case .reason: L("原因")
        case .id: L("记录 ID")
        }
    }

    var visibleByDefault: Bool {
        switch self {
        case .host, .source, .time, .command, .decision, .result, .exitCode, .risk: true
        case .duration, .changeID, .reason, .id: false
        }
    }

    /// Columns that survive a narrow window. The preference keeps whatever the
    /// user chose; only the rendered subset narrows so the command keeps width.
    var narrowVisible: Bool {
        switch self {
        case .host, .time, .command, .decision, .result: true
        default: false
        }
    }

    var prefersFlexibleWidth: Bool { self == .command }

    func width(narrow: Bool) -> CGFloat? {
        if prefersFlexibleWidth { return nil }
        if narrow {
            switch self {
            case .host: return 68
            case .time: return 86
            case .decision: return 58
            case .result: return 58
            default: return 60
            }
        }
        switch self {
        case .host: return 88
        case .source: return 62
        case .time: return 105
        case .decision: return 74
        case .result: return 70
        case .exitCode: return 46
        case .risk: return 58
        case .duration: return 56
        case .changeID: return 82
        case .reason: return 92
        case .id: return 78
        case .command: return nil
        }
    }
}

/// Column selection with an explicit default and a restorable state.
struct AuditColumns: Equatable, Sendable {
    static let narrowThreshold: CGFloat = 720

    static let defaults = AuditColumns()

    var visible: Set<AuditColumn> = Set(AuditColumn.allCases.filter(\.visibleByDefault))

    var isDefault: Bool { self == .defaults }

    mutating func toggle(_ column: AuditColumn) {
        if visible.contains(column) {
            visible.remove(column)
        } else {
            visible.insert(column)
        }
    }

    mutating func set(_ column: AuditColumn, visible isVisible: Bool) {
        if isVisible {
            visible.insert(column)
        } else {
            visible.remove(column)
        }
    }

    mutating func restoreDefaults() {
        self = .defaults
    }

    static func isNarrow(width: CGFloat?) -> Bool {
        guard let width else { return false }
        return width < narrowThreshold
    }

    /// The columns actually rendered, in a stable order. `visible` is never
    /// mutated by the window width — only the rendered subset changes.
    func rendered(width: CGFloat?) -> [AuditColumn] {
        let narrow = Self.isNarrow(width: width)
        return AuditColumn.allCases.filter { column in
            visible.contains(column) && (!narrow || column.narrowVisible)
        }
    }

    /// Enabled columns that the narrow layout folds out of sight.
    func foldedByNarrowLayout(width: CGFloat?) -> [AuditColumn] {
        guard Self.isNarrow(width: width) else { return [] }
        return AuditColumn.allCases.filter { column in
            visible.contains(column) && !column.narrowVisible
        }
    }
}
