import Foundation
import Observation

/// A tab owns its own shell and terminal emulator. The selected host in the
/// sidebar is a browsing selection, never a destination for terminal input.
@MainActor @Observable
final class TerminalTabs {
    private(set) var sessions: [TerminalSession] = []
    private(set) var current: TerminalSession?
    private var recent: [UUID] = []
    var live: [TerminalSession] { sessions.filter { !$0.isClosed } }
    var displayed = true {
        didSet { current?.visible = displayed }
    }

    func existing(for profile: Host) -> TerminalSession? {
        recent.lazy.compactMap { id in
            self.sessions.first { $0.id == id && !$0.isClosed && $0.matches(profile) }
        }.first
    }

    @discardableResult
    func insert(_ profile: Host, reopening old: TerminalSession? = nil) -> TerminalSession {
        let sameHost = sessions.filter { $0.host == profile.name }
        let number = (sameHost.map(\.number).max() ?? 0) + 1
        let index = old.flatMap { old in
            old.isClosed && old.matches(profile) ? sessions.firstIndex { $0 === old } : nil
        }
        let session = TerminalSession(profile: profile, number: index.map { sessions[$0].number } ?? number)
        if let index {
            session.nickname = sessions[index].nickname
            recent.removeAll { $0 == sessions[index].id }
            sessions[index] = session
        } else {
            sessions.append(session)
        }
        activate(session)
        return session
    }

    func activate(_ session: TerminalSession) {
        guard sessions.contains(where: { $0 === session }) else { return }
        if current !== session {
            current?.visible = false
            current = session
            recent.removeAll { $0 == session.id }
            recent.insert(session.id, at: 0)
        }
        session.visible = displayed
        session.focus()
    }

    func neighbor(_ offset: Int) -> TerminalSession? {
        guard let i = sessions.firstIndex(where: { $0 === current }) else { return nil }
        return sessions[(i + sessions.count + offset % sessions.count) % sessions.count]
    }

    func remove(_ session: TerminalSession) {
        guard let index = sessions.firstIndex(where: { $0 === session }) else { return }
        session.visible = false
        session.close()
        sessions.remove(at: index)
        recent.removeAll { $0 == session.id }
        guard current === session else { return }
        current = nil
        if let previous = sessions.first(where: { $0.id == recent.first }) {
            activate(previous)
        }
    }

    func endAll() {
        for session in sessions { session.close() }
    }
}
