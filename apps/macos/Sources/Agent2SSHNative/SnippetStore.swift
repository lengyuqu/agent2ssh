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
    private(set) var error: String?
    /// Set when a write's reply was lost: the list may or may not carry the
    /// change, so the view offers a re-read instead of pretending either way.
    private(set) var uncertain = false
    var query = ""

    @ObservationIgnored private var daemon: Daemon?
    @ObservationIgnored private var revision: UUID?
    @ObservationIgnored private var work: Task<Void, Never>?

    var supported: Bool { daemon != nil }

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
            if !loaded { uncertain = false }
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
        error = nil
        uncertain = false
        query = ""
    }

    func reload() {
        guard let daemon, let revision else { return }
        loading = true
        error = nil
        work?.cancel()
        work = Task { [weak self] in
            do {
                let list = try await daemon.get([Snippet].self, "/snippets", revision: revision)
                guard let self, !Task.isCancelled else { return }
                snippets = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                loaded = true
                loading = false
                uncertain = false
            } catch {
                guard let self, !Task.isCancelled else { return }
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

    /// Saves one snippet. `POST /snippets` answers with the full list, so the
    /// local copy is replaced rather than patched.
    func save(_ request: SnippetRequest, completion: (@MainActor (Result<Void, any Error>) -> Void)? = nil) {
        if let invalid = request.validate() {
            completion?(.failure(DaemonError(message: invalid)))
            return
        }
        guard let daemon, let revision else {
            completion?(.failure(DaemonError(message: L("本地服务不可用，无法保存片段。"))))
            return
        }
        error = nil
        work?.cancel()
        work = Task { [weak self] in
            do {
                let list = try await daemon.post([Snippet].self, "/snippets", body: request,
                                                 revision: revision, timeout: 15)
                guard let self else { return }
                snippets = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                loaded = true
                uncertain = false
                completion?(.success(()))
            } catch {
                guard let self else { return }
                let failure = error
                self.error = failure.localizedDescription
                // A lost reply is not a failure: the write may have landed.
                // Re-read and let the list say what is actually there.
                if (failure as? DaemonError)?.kind == .resultUnknown {
                    uncertain = true
                    reload()
                }
                completion?(.failure(failure))
            }
        }
    }

    func delete(_ name: String, completion: (@MainActor (Result<Bool, any Error>) -> Void)? = nil) {
        guard let daemon, let revision else {
            completion?(.failure(DaemonError(message: L("本地服务不可用，无法删除片段。"))))
            return
        }
        let path = "/snippets/\(DaemonSettings.pathSegment(name))"
        error = nil
        work?.cancel()
        work = Task { [weak self] in
            do {
                let removed = try await daemon.mutate(Bool.self, path, method: "DELETE",
                                                     revision: revision, timeout: 15)
                guard let self else { return }
                if removed { snippets.removeAll { $0.name == name } }
                completion?(.success(removed))
            } catch {
                guard let self else { return }
                self.error = error.localizedDescription
                if (error as? DaemonError)?.kind == .resultUnknown {
                    uncertain = true
                    reload()
                }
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
