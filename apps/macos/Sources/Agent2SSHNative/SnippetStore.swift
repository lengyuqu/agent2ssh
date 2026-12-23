import Foundation
import Observation

/// The snippet list, its search and the "insert into the active pane" rule.
///
/// Snippets are daemon-owned (`~/.agent2ssh/snippets.json` via `/snippets`), so
/// this type is a thin client: every mutation posts and replaces the whole list
/// from the response, which is what keeps the view and the file in step.
@MainActor @Observable
final class SnippetStore {
    private(set) var snippets: [Snippet] = []

    /// Seeds the list without a daemon. Used by tests and by the palette's
    /// preview path, never by a live client — the daemon is the source of truth
    /// once `bind` has been called.
    func seed(_ list: [Snippet]) {
        guard daemon == nil else { return }
        snippets = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        loaded = true
    }
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var mutating = false
    private(set) var error: String?
    /// Set when a write's reply was lost: the list may or may not carry the
    /// change, so the view offers a re-read instead of pretending either way.
    private(set) var uncertain = false
    var query = ""

    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var mutationID: UUID?
    @ObservationIgnored private var reloadAfterMutation = false

    var supported: Bool { daemon != nil }
    var bindingRevision: UUID? { revision }

    /// Matches name, command and description, so a half-remembered snippet is
    /// still findable by what it does. Words are ANDed, like the host search.
    var matches: [Snippet] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return snippets }
        return snippets.filter { snippet in
            let haystack = [snippet.name, snippet.command, snippet.description ?? ""]
                .joined(separator: "\n").localizedLowercase
            return words.allSatisfy { haystack.localizedStandardContains($0.localizedLowercase) }
        }
    }

    func bind(_ daemon: Daemon, revision: UUID) {
        // A different daemon instance invalidates whatever was read from the old
        // one; a write in flight is reported as uncertain rather than silently
        // dropped.
        if self.revision != revision, self.revision != nil {
            uncertain = uncertain || mutating
            work?.cancel()
            work = nil
            mutationID = nil
            mutating = false
            reloadAfterMutation = false
            loading = false
            loaded = false
            snippets = []
            error = nil
        }
        self.daemon = daemon
        self.revision = revision
    }

    func reset() {
        work?.cancel()
        work = nil
        daemon = nil
        revision = nil
        snippets = []
        loaded = false
        loading = false
        mutating = false
        mutationID = nil
        reloadAfterMutation = false
        error = nil
        uncertain = false
        query = ""
    }

    func reload() {
        guard let daemon, let revision else { return }
        if mutating {
            reloadAfterMutation = true
            return
        }
        loading = true
        error = nil
        work?.cancel()
        work = Task { [weak self] in
            do {
                let list = try await daemon.get([Snippet].self, "/snippets", revision: revision)
                guard let self, !Task.isCancelled, self.revision == revision else { return }
                snippets = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                loaded = true
                loading = false
                uncertain = false
            } catch {
                guard let self, !Task.isCancelled, self.revision == revision else { return }
                self.error = error.localizedDescription
                loading = false
            }
        }
    }

    /// A name that already exists is a replacement, not an error — the daemon
    /// keys on the name. The caller confirms with the user first.
    func existing(named name: String) -> Snippet? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return snippets.first { $0.name == trimmed }
    }

    private func beginMutation(expectedRevision: UUID?) throws -> (Daemon, UUID, UUID) {
        guard let daemon, let revision, expectedRevision == nil || expectedRevision == revision else {
            throw DaemonError(message: L("本地服务实例已变化，请重新加载片段。"))
        }
        guard !mutating else { throw DaemonError(message: L("正在保存或删除片段，请稍候。")) }
        work?.cancel()
        error = nil
        loading = false
        mutating = true
        let id = UUID()
        mutationID = id
        return (daemon, revision, id)
    }

    private func finishMutation(_ id: UUID) {
        guard mutationID == id else { return }
        mutationID = nil
        mutating = false
        if reloadAfterMutation {
            reloadAfterMutation = false
            reload()
        }
    }

    private func currentMutation(_ id: UUID, revision: UUID) -> Bool {
        self.revision == revision && mutationID == id && !Task.isCancelled
    }

    private func mutationFailure(_ failure: any Error) {
        error = failure.localizedDescription
        if (failure as? DaemonError)?.kind == .resultUnknown {
            uncertain = true
            reloadAfterMutation = true
        }
    }

    /// Saves one snippet. POST returns the complete list. Reads requested
    /// during the write are deferred, so they cannot cancel a write or publish
    /// an older list over it.
    func save(_ request: SnippetRequest, expectedRevision: UUID? = nil,
              completion: (@MainActor (Result<Void, any Error>) -> Void)? = nil) {
        if let invalid = request.validate() {
            completion?(.failure(DaemonError(message: invalid)))
            return
        }
        let daemon: Daemon, revision: UUID, id: UUID
        do { (daemon, revision, id) = try beginMutation(expectedRevision: expectedRevision) }
        catch { completion?(.failure(error)); return }
        work = Task { [weak self] in
            guard let self else { return }
            defer { finishMutation(id) }
            do {
                let list = try await daemon.post([Snippet].self, "/snippets", body: request,
                                                 revision: revision, timeout: 15)
                guard currentMutation(id, revision: revision) else {
                    throw DaemonError(message: L("本地服务实例已变化，请重新加载片段。"), kind: .resultUnknown)
                }
                snippets = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                loaded = true
                uncertain = false
                completion?(.success(()))
            } catch {
                if currentMutation(id, revision: revision) { mutationFailure(error) }
                completion?(.failure(error))
            }
        }
    }

    func delete(_ name: String, expectedRevision: UUID? = nil,
                completion: (@MainActor (Result<Bool, any Error>) -> Void)? = nil) {
        let daemon: Daemon, revision: UUID, id: UUID
        do { (daemon, revision, id) = try beginMutation(expectedRevision: expectedRevision) }
        catch { completion?(.failure(error)); return }
        let path = "/snippets/\(DaemonSettings.pathSegment(name))"
        work = Task { [weak self] in
            guard let self else { return }
            defer { finishMutation(id) }
            do {
                let removed = try await daemon.mutate(Bool.self, path, method: "DELETE",
                                                     revision: revision, timeout: 15)
                guard currentMutation(id, revision: revision) else {
                    throw DaemonError(message: L("本地服务实例已变化，请重新加载片段。"), kind: .resultUnknown)
                }
                if removed { snippets.removeAll { $0.name == name } }
                completion?(.success(removed))
            } catch {
                if currentMutation(id, revision: revision) { mutationFailure(error) }
                completion?(.failure(error))
            }
        }
    }
}

/// Which pane a snippet is allowed to be inserted into, and why not.
///
/// The rules come from the interaction spec: only the active pane of the
/// displayed tab receives user input, the window must own the terminal's first
/// responder, and an unconnected pane has nowhere to put the text. Deciding
/// this in one place is what keeps a menu action from typing into a background
/// pane or the wrong host.
enum SnippetTarget {
    enum Rejection: Equatable {
        case noTerminal
        case pageHidden
        case notConnected
        case notFocused
        /// The pane the flow started on is gone or is no longer the active one.
        case targetChanged
        /// An input method is composing; committing now would put the text in
        /// the preedit instead of the shell.
        case inputComposing
        /// The terminal refused the text itself — Ghostty declines a multi-line
        /// paste when the remote has not enabled bracketed paste. Retrying the
        /// same way will fail the same way, so the message says what to change.
        case refusedByTerminal

        var message: String {
            switch self {
            case .noTerminal: L("没有活动终端，无法插入片段。")
            case .pageHidden: L("回到终端页后才能插入片段。")
            case .notConnected: L("当前终端尚未连接，无法插入片段。")
            case .notFocused: L("请先点击终端正文，让键盘输入指向它。")
            case .targetChanged: L("插入前目标窗格已切换。已取消，没有发送任何内容；请重新选择片段。")
            case .inputComposing: L("输入法正在组合文字，先完成或取消组合再插入片段。")
            case .refusedByTerminal:
                L("片段未插入：终端拒绝了这次粘贴，通常是远端未启用括号粘贴（bracketed paste）导致多行文本被拒。片段内容仍保留，可复制后逐行粘贴，或在远端启用该模式。")
            }
        }
    }

    /// `displayed` is whether the terminal page is the visible page;
    /// `focused` is whether the terminal actually owns the window's first
    /// responder right now.
    static func check(hasTerminal: Bool, displayed: Bool, connected: Bool,
                      focused: Bool) -> Rejection? {
        guard hasTerminal else { return .noTerminal }
        guard displayed else { return .pageHidden }
        guard connected else { return .notConnected }
        guard focused else { return .notFocused }
        return nil
    }

    /// The delivery-time check.
    ///
    /// `holdsFirstResponder` is what the terminal can observe reliably while a
    /// menu is open; `isKeyWindow` can be false for a moment after a Settings
    /// sheet closes even though the terminal still owns the responder chain.
    /// Requiring both would refuse a legitimate insert for a reason the user
    /// cannot see, so the first responder is the deciding fact and the key
    /// window is only consulted when the app is not frontmost at all.
    static func checkDelivery(hasTerminal: Bool, displayed: Bool, connected: Bool,
                              holdsFirstResponder: Bool, appActive: Bool) -> Rejection? {
        check(hasTerminal: hasTerminal, displayed: displayed, connected: connected,
              focused: holdsFirstResponder && appActive)
    }
}
