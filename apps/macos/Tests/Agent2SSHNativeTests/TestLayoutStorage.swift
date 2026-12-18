import Foundation
@testable import Agent2SSHNative

/// Layout storage for tests. It never touches the real preference domain, so a
/// test run cannot change the developer's own window layout.
@MainActor
final class MemoryLayoutStorage: LayoutStorage {
    var data: Data?
    var readOnly = false

    init(data: Data? = nil) { self.data = data }

    func read() -> Data? { data }

    func write(_ data: Data) throws {
        if readOnly { throw CocoaError(.fileWriteNoPermission) }
        self.data = data
    }
}

/// A throwaway preference set for view-level tests that need a real
/// `LayoutPreferences` instance.
@MainActor
func testLayoutPreferences() -> LayoutPreferences {
    LayoutPreferences(storage: MemoryLayoutStorage())
}
