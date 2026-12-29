import Foundation

/// What an audit record can honestly be replayed as.
///
/// The audit list holds several kinds of row that are *not* commands: a PTY
/// write is delivery, not execution; a rejected or blocked request never ran; a
/// redacted record no longer contains the command that ran; an SFTP or
/// forward/config row is a description of an operation. Offering "insert into
/// terminal" for any of those would put text in a shell that was never the
/// command, which is the failure this type exists to prevent.
///
/// The daemon's own fields are the source: `action` names the operation
/// category, `decision`/`outcome` say whether anything ran, and the redaction
/// markers are visible in `command`. Nothing here is inferred from the text
/// looking command-like.
enum AuditReplay: Equatable, Sendable {
    /// A real command, in full, that can be put on a terminal input line.
    case command(String)
    /// A row that describes an operation rather than a command.
    case notACommand(String)
    /// A record whose command text was redacted, so the original cannot be
    /// reconstructed. The visible text may be copied — it is what the user sees —
    /// but inserting or running it is not offered.
    case unrecoverable(String)
    /// A command that contains line breaks. It may be copied and previewed, but
    /// a shell treats each break as a submit, so it is never inserted without a
    /// confirmation that shows every line.
    case multiLine(String, breaks: Int)

    /// The text a "copy" action puts on the clipboard: the row's own text,
    /// exactly as shown. Copying is never an execution and never rewrites it.
    var copyText: String? {
        switch self {
        case .command(let text), .multiLine(let text, _): text
        case .notACommand, .unrecoverable: nil
        }
    }

    /// The text that may be delivered to a terminal, and only after the target is
    /// re-verified. Nil means "this row cannot become terminal input".
    var insertableText: String? {
        switch self {
        case .command(let text), .multiLine(let text, _): text
        case .notACommand, .unrecoverable: nil
        }
    }

    /// Whether the insertion must be confirmed first.
    var needsPreview: Bool {
        if case .multiLine = self { return true }
        return false
    }

    var lineBreaks: Int {
        if case .multiLine(_, let breaks) = self { return breaks }
        return 0
    }

    var isReplayable: Bool { insertableText != nil }

    /// Why this row cannot be inserted, for the button's own explanation.
    var refusal: String? {
        switch self {
        case .command, .multiLine: nil
        case .notACommand(let reason), .unrecoverable(let reason): reason
        }
    }

    /// Operation categories the daemon writes that are not a shell command.
    /// `exec` is the only one that is, and it is also what older entries get when
    /// the field is absent.
    static let nonCommandActions: Set<String> = [
        "terminal_send", "terminal_open",
        "sftp_upload", "sftp_download", "sftp_mkdir", "sftp_rename", "sftp_remove",
        "sftp_list", "sftp_stat", "sftp_read", "sftp_walk",
        "forward_add", "forward_remove", "forward_start", "forward_stop", "forward_list",
        "config_update",
    ]

    /// Decide from one audit row.
    ///
    /// The order matters: "is this a command at all" is asked before "is it
    /// complete", because an operation row with a plausible-looking body is still
    /// not a command.
    static func of(_ entry: AuditEntry) -> AuditReplay {
        // A PTY write. The text was typed by a person and the channel has no exit
        // status, so replaying it from an audit list would invent an execution
        // nobody asked for.
        if entry.terminalInput {
            return .notACommand(L("这条记录是终端输入交付，不是一次命令执行；原文可复制，但不会代为插入或执行。"))
        }
        if let action = entry.action, nonCommandActions.contains(action) {
            return .notACommand(L("这条记录是控制操作（\(action)），没有可直接重放的命令。"))
        }
        if entry.prevented {
            // A rejected or blocked request never ran. Its text is still the
            // command that was *asked for*, and showing it is the point of the
            // row — but inserting it would put a refused command on a shell.
            return .notACommand(L("这次请求被拒绝或阻止，命令没有执行；原文可复制，不代为插入。"))
        }
        let text = entry.command
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .notACommand(L("这条记录没有命令正文。"))
        }
        // The daemon redacts on write (`redact_sensitive_text`), so a marker in
        // the stored command means the original is gone. Reconstructing it is
        // impossible, and guessing at it would put different text on a shell than
        // the row claims.
        if let marker = redactionMarker(in: text) {
            return .unrecoverable(L("这条记录的命令已脱敏（\(marker)），原文无法还原；可复制可见部分，但不会代为插入或执行。"))
        }
        let breaks = text.reduce(into: 0) { count, character in
            if character == "\n" || character == "\r" { count += 1 }
        }
        if breaks > 0 { return .multiLine(text, breaks: breaks) }
        return .command(text)
    }

    /// The first redaction marker in a stored command, if any.
    ///
    /// Both marker families the daemon writes are recognised: the regex pass's
    /// `<REDACTED:...>` and the token pass's `[REDACTED...]`.
    static func redactionMarker(in text: String) -> String? {
        for form in ["<REDACTED:", "[REDACTED"] {
            if let range = text.range(of: form) {
                let tail = text[range.lowerBound...]
                let close: Character = form.hasPrefix("<") ? ">" : "]"
                let end = tail.firstIndex(of: close) ?? tail.index(tail.startIndex,
                                                                  offsetBy: min(24, tail.count))
                return String(tail[tail.startIndex...end])
            }
        }
        return nil
    }
}
