import SwiftUI
import Testing
@testable import Agent2SSHNative

@MainActor
@Suite struct WorkbenchRailTests {
    @Test(arguments: [ConsolePage.activity, .audit, .credentials])
    func reselectingAnAuxiliaryModuleDoesNotWriteBack(_ selected: ConsolePage) {
        var writes: [ConsolePage] = []
        let rail = WorkbenchRail(page: Binding(get: { selected }, set: { writes.append($0) }),
                                 mode: .standard)

        rail.navigate(to: selected)

        #expect(writes.isEmpty)
    }

    @Test func crossModuleNavigationAndTerminalRefocusUseTheWindowBinding() {
        var selected = ConsolePage.activity
        var writes: [ConsolePage] = []
        let rail = WorkbenchRail(page: Binding(get: { selected }, set: { destination in
            selected = destination
            writes.append(destination)
        }), mode: .compact)

        rail.navigate(to: .terminal)
        rail.navigate(to: .terminal)
        rail.navigate(to: .activity)
        rail.navigate(to: .activity)

        #expect(writes == [.terminal, .terminal, .activity])
        #expect(selected == .activity)
    }

    @Test func credentialsRemainReachableFromOtherServiceSettings() {
        var writes: [ConsolePage] = []
        let rail = WorkbenchRail(page: Binding(get: { .credentials }, set: { writes.append($0) }),
                                 mode: .standard, managementSelected: true)
        rail.navigate(to: .credentials)
        #expect(writes == [.credentials])
    }

    @Test func widthsMatchTheWindowBudget() {
        #expect(WorkbenchRail.width(for: .standard) == 56)
        #expect(WorkbenchRail.width(for: .compact) == 44)
        #expect(WorkbenchRail.width(for: .focus) == 0)
    }
}
