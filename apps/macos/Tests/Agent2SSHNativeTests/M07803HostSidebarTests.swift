import Foundation
import Testing
@testable import Agent2SSHNative

@Suite
struct M07803HostSidebarTests {
    @Test func browsingSelectionAndInputTargetAreIndependent() {
        let host = Agent2SSHNative.Host(name: "production", host: "example.test")
        let selected = HostSidebarRowPresentation(
            host: host, display: .none, selected: true, batchSelection: nil,
            terminalCount: 0, terminalDisconnected: false, currentInput: false, retained: nil)
        let input = HostSidebarRowPresentation(
            host: host, display: .none, selected: false, batchSelection: nil,
            terminalCount: 1, terminalDisconnected: false, currentInput: true, retained: nil)
        let unfocused = HostSidebarRowPresentation(
            host: host, display: .none, selected: false, batchSelection: nil,
            terminalCount: 1, terminalDisconnected: false, currentInput: false, retained: nil)

        #expect(selected.selected)
        #expect(!selected.currentInput)
        #expect(selected.leadingSymbol == "server.rack")
        #expect(!input.selected)
        #expect(input.currentInput)
        #expect(!input.hasStatusLine)
        #expect(unfocused.showsSessionBadge)
        #expect(input.leadingSymbol == "terminal.fill")
        #expect(input.details.contains(L("当前终端输入目标")))
        #expect(!unfocused.currentInput)
        #expect(unfocused.leadingSymbol == "server.rack")
        #expect(unfocused.sessionBadge == nil)
    }

    @Test func batchCheckboxUsesBatchStateWhilePreservingInputTarget() {
        let row = HostSidebarRowPresentation(
            host: Agent2SSHNative.Host(name: "production", host: "example.test"),
            display: .none, selected: true, batchSelection: false,
            terminalCount: 1, terminalDisconnected: false, currentInput: true, retained: nil)

        #expect(!row.selected)
        #expect(row.currentInput)
        #expect(row.leadingSymbol == "square")
        #expect(row.selectionTitle == L("未选择"))
    }

    @Test func keepsFullAliasAddressAndEnabledFieldsWithCompactSessionCount() {
        let alias = String(repeating: "生产数据库-production-", count: 10) + "replica"
        let tag = String(repeating: "unusually-long-tag-", count: 10)
        let host = Agent2SSHNative.Host(name: alias, host: "2001:db8::a",
                                       user: "operator", port: 2202, keyPath: "/private/key",
                                       tags: [tag], env: "hidden-environment",
                                       initCommand: "secret-init-command", aiAllowed: false)
        let row = HostSidebarRowPresentation(
            host: host, display: HostDisplayPreferences(tags: true), selected: false, batchSelection: nil,
            terminalCount: 128, terminalDisconnected: true, currentInput: false, retained: .connected)

        #expect(row.alias == alias)
        #expect(row.address == "operator@[2001:db8::a]:2202")
        #expect(row.fields.map(\.value) == [tag])
        #expect(row.sessionBadge == "99+")
        #expect(row.details.contains(L("已打开 \(128) 个终端")))
        #expect(row.details.contains(L("终端已断开")))
        #expect(row.details.contains(L("已保持连接")))
        #expect(row.details.contains(L("仅人工操作")))
        let details = row.details.joined()
        #expect(!details.contains("hidden-environment"))
        #expect(!details.contains("/private/key"))
        #expect(!details.contains("secret-init-command"))
    }

    @Test func retainedStatesHaveDistinctSymbolsAndSummaries() {
        let healthy = Connection(host: "production", connected: true, healthy: true,
                                 reconnecting: false, lastError: nil)
        let retry = Connection(host: "production", connected: false, healthy: false,
                               reconnecting: true, lastError: "sensitive diagnostic")
        let failed = Connection(host: "production", connected: false, healthy: false,
                                 reconnecting: false, lastError: "sensitive diagnostic", state: "recovery_failed")
        let disconnected = Connection(host: "production", connected: false, healthy: false,
                                       reconnecting: false, lastError: nil, state: "disconnected")
        let pooled = Connection(host: "production", connected: false, healthy: false,
                                reconnecting: false, lastError: nil,
                                autoReuse: .init(state: "active", activeChannels: 1,
                                                 reusedChannels: 0, idleRemainingSecs: nil))
        typealias State = HostSidebarRowPresentation.RetainedState
        let states = [State(connection: nil, requesting: true), State(connection: healthy, requesting: false),
                      State(connection: retry, requesting: false), State(connection: failed, requesting: false),
                      State(connection: disconnected, requesting: false)]

        #expect(states == [.requesting, .connected, .reconnecting, .failed, .disconnected])
        #expect(State(connection: pooled, requesting: false) == nil)
        #expect(Set(states.compactMap { $0?.symbol }).count == states.count)
        #expect(Set(states.compactMap { $0?.title }).count == states.count)
        #expect(states.allSatisfy { $0?.title.contains("sensitive diagnostic") == false })
    }
}
