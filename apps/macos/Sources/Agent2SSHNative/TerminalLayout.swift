import Foundation
import Observation

enum TerminalSplitDirection: String, CaseIterable {
    case right, below

    var horizontal: Bool { self == .right }
    var title: String { horizontal ? L("向右分屏") : L("向下分屏") }
    var icon: String { horizontal ? "rectangle.split.2x1" : "rectangle.split.1x2" }

    func length(_ size: CGSize) -> CGFloat { horizontal ? size.width : size.height }
    func combined(_ first: CGSize, _ second: CGSize, gap: CGFloat) -> CGSize {
        horizontal
            ? CGSize(width: first.width + second.width + gap, height: max(first.height, second.height))
            : CGSize(width: max(first.width, second.width), height: first.height + second.height + gap)
    }
}

@MainActor @Observable
final class TerminalSplitRatio {
    var fraction: CGFloat = 0.5
}

@MainActor @Observable
final class TerminalSplit: Identifiable {
    let id = UUID()
    let direction: TerminalSplitDirection
    var first: TerminalLayout
    var second: TerminalLayout
    let ratio: TerminalSplitRatio
    var fraction: CGFloat {
        get { ratio.fraction }
        set { ratio.fraction = newValue }
    }

    init(_ direction: TerminalSplitDirection, _ first: TerminalLayout, _ second: TerminalLayout,
         ratio: TerminalSplitRatio = TerminalSplitRatio()) {
        self.direction = direction
        self.first = first
        self.second = second
        self.ratio = ratio
    }
}

enum TerminalLayoutPreset: String, CaseIterable, Identifiable {
    case single, sideBySide, stacked, grid

    var id: String { rawValue }
    var title: String {
        switch self {
        case .single: L("单格")
        case .sideBySide: L("左右两格")
        case .stacked: L("上下两格")
        case .grid: L("四格")
        }
    }

    var icon: String {
        switch self {
        case .single: "rectangle"
        case .sideBySide: TerminalSplitDirection.right.icon
        case .stacked: TerminalSplitDirection.below.icon
        case .grid: "square.grid.2x2"
        }
    }

    var capacity: Int {
        switch self {
        case .single: 1
        case .sideBySide, .stacked: 2
        case .grid: 4
        }
    }

    @MainActor func makeLayout() -> TerminalLayout {
        switch self {
        case .single: return .slot(0)
        case .sideBySide: return .split(TerminalSplit(.right, .slot(0), .slot(1)))
        case .stacked: return .split(TerminalSplit(.below, .slot(0), .slot(1)))
        case .grid:
            let columns = TerminalSplitRatio()
            // Number slots in reading order. Sharing a ratio keeps the two
            // vertical sections aligned as either divider is adjusted.
            return .split(TerminalSplit(.below,
                .split(TerminalSplit(.right, .slot(0), .slot(1), ratio: columns)),
                .split(TerminalSplit(.right, .slot(2), .slot(3), ratio: columns))))
        }
    }
}

@MainActor
enum TerminalLayout {
    case pane(TerminalSession)
    case slot(Int)
    case split(TerminalSplit)

    static let dividerWidth: CGFloat = 7
    static let paneMinimum = CGSize(width: 132, height: 100)

    var sessions: [TerminalSession] {
        switch self {
        case .pane(let pane): [pane]
        case .slot: []
        case .split(let split): split.first.sessions + split.second.sessions
        }
    }

    func minimumSize(splitting pane: TerminalSession? = nil, direction: TerminalSplitDirection? = nil) -> CGSize {
        switch self {
        case .pane(let session):
            if session === pane, let direction {
                return direction.combined(Self.paneMinimum, Self.paneMinimum, gap: Self.dividerWidth)
            }
            return Self.paneMinimum
        case .slot: return Self.paneMinimum
        case .split(let split):
            return split.direction.combined(split.first.minimumSize(splitting: pane, direction: direction),
                                            split.second.minimumSize(splitting: pane, direction: direction),
                                            gap: Self.dividerWidth)
        }
    }

    func replacing(_ pane: TerminalSession, with replacement: TerminalLayout) -> TerminalLayout {
        switch self {
        case .pane(let session): return session === pane ? replacement : self
        case .slot: return self
        case .split(let split):
            split.first = split.first.replacing(pane, with: replacement)
            split.second = split.second.replacing(pane, with: replacement)
            return self
        }
    }

    func removing(_ pane: TerminalSession) -> TerminalLayout? {
        switch self {
        case .pane(let session): return session === pane ? nil : self
        case .slot: return self
        case .split(let split):
            guard let first = split.first.removing(pane) else { return split.second }
            guard let second = split.second.removing(pane) else { return first }
            split.first = first
            split.second = second
            return self
        }
    }

    func place(in bounds: CGRect, slots: [TerminalSession?] = [], into placement: inout TerminalPlacement) {
        switch self {
        case .pane(let pane):
            placement.panes.append(.init(pane: pane, frame: bounds, slot: nil))
        case .slot(let index):
            if slots.indices.contains(index), let pane = slots[index] {
                placement.panes.append(.init(pane: pane, frame: bounds, slot: index))
            } else {
                placement.emptySlots.append(.init(id: index, frame: bounds))
            }
        case .split(let split):
            let direction = split.direction
            let gap = min(Self.dividerWidth, direction.length(bounds.size))
            let available = direction.length(bounds.size) - gap
            let firstMinimum = direction.length(split.first.minimumSize())
            let secondMinimum = direction.length(split.second.minimumSize())
            // Compress both minima proportionally if the window is briefly smaller during layout.
            let scale = min(1, available / (firstMinimum + secondMinimum))
            let lower = firstMinimum * scale
            let upper = max(lower, available - secondMinimum * scale)
            let firstLength = min(upper, max(lower, (available * split.fraction).rounded()))
            let secondLength = max(0, available - firstLength)
            var first = bounds
            var divider = bounds
            var second = bounds
            if direction.horizontal {
                first.size.width = firstLength
                divider.origin.x += firstLength
                divider.size.width = gap
                second.origin.x += firstLength + gap
                second.size.width = secondLength
            } else {
                first.size.height = firstLength
                divider.origin.y += firstLength
                divider.size.height = gap
                second.origin.y += firstLength + gap
                second.size.height = secondLength
            }
            split.first.place(in: first, slots: slots, into: &placement)
            split.second.place(in: second, slots: slots, into: &placement)
            placement.dividers.append(.init(split: split, frame: divider, length: available,
                                           position: firstLength, limits: lower...upper))
        }
    }
}

@MainActor
struct TerminalPlacement {
    struct Pane: Identifiable {
        let pane: TerminalSession
        let frame: CGRect
        let slot: Int?
        var id: UUID { pane.id }
    }

    struct EmptySlot: Identifiable {
        let id: Int
        let frame: CGRect
    }

    struct Divider: Identifiable {
        let split: TerminalSplit
        let frame: CGRect
        let length: CGFloat
        let position: CGFloat
        let limits: ClosedRange<CGFloat>
        var id: UUID { split.id }

        @MainActor func move(to position: CGFloat) {
            guard length > 0 else { return }
            split.fraction = min(limits.upperBound, max(limits.lowerBound, position)) / length
        }
    }

    var panes: [Pane] = []
    var emptySlots: [EmptySlot] = []
    var dividers: [Divider] = []
}
