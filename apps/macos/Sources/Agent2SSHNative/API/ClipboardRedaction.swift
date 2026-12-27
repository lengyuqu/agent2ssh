import AppKit
import Foundation
import GhosttyVt

// MARK: - Highlight matching (PM22 D)

struct HighlightColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    init?(hex: String) {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 7, trimmed.hasPrefix("#") else { return nil }
        let digits = String(trimmed.dropFirst())
        guard digits.allSatisfy({ $0.isHexDigit }),
              let value = UInt32(digits, radix: 16) else { return nil }
        red = Double((value >> 16) & 0xFF) / 255
        green = Double((value >> 8) & 0xFF) / 255
        blue = Double(value & 0xFF) / 255
    }

    var hex: String {
        String(format: "#%02X%02X%02X", Int(red * 255), Int(green * 255), Int(blue * 255))
    }
}

struct CompiledHighlightRule: Equatable {
    let keyword: String
    let color: HighlightColor
    let regex: NSRegularExpression
}

/// Matches visible highlight rules against one rendered terminal row.
///
/// Only the **rendering** layer consults these matches: the Ghostty terminal
/// model's raw output and the selection/copy text are never modified. A rule
/// whose regex does not compile is skipped for rendering (the settings editor
/// reports it before saving) rather than crashing a session.
enum TerminalHighlightMatcher {
    static func validatePattern(_ pattern: String, caseSensitive: Bool) -> String? {
        guard !pattern.isEmpty else { return L("匹配模式不能为空。") }
        do {
            _ = try NSRegularExpression(
                pattern: pattern,
                options: caseSensitive ? [] : [.caseInsensitive])
            return nil
        } catch {
            return L("正则表达式无效：\(error.localizedDescription)")
        }
    }

    static func compile(_ rules: [HighlightRule]) -> [CompiledHighlightRule] {
        rules.compactMap { rule in
            guard rule.enabled, let color = HighlightColor(hex: rule.color) else { return nil }
            let pattern = rule.isRegex ? rule.keyword : NSRegularExpression.escapedPattern(for: rule.keyword)
            guard let regex = try? NSRegularExpression(
                pattern: pattern,
                options: rule.isCaseSensitive ? [] : [.caseInsensitive]) else { return nil }
            return CompiledHighlightRule(keyword: rule.keyword, color: color, regex: regex)
        }
    }

    /// Returns column index → highlight color for one row of cells.
    ///
    /// Rules are applied in order; the first rule that matches a column keeps
    /// it, so the list order in settings is the priority order. Wide-character
    /// spacer tails are mapped back to their leading cell.
    static func colors(cells: [TerminalCell], compiled: [CompiledHighlightRule]) -> [Int: HighlightColor] {
        guard !compiled.isEmpty, !cells.isEmpty else { return [:] }
        var text = ""
        var utf16ToColumn: [Int] = []
        var columnByUTF16: [Int] = []
        for (index, cell) in cells.enumerated() {
            if cell.width == GHOSTTY_CELL_WIDE_SPACER_TAIL { continue }
            let content = cell.text.isEmpty ? " " : cell.text
            let units = content.utf16.count
            guard units > 0 else { continue }
            text.append(content)
            for _ in 0..<units { utf16ToColumn.append(index) }
        }
        guard !text.isEmpty else { return [:] }
        columnByUTF16 = utf16ToColumn
        let utf16Length = text.utf16.count
        var result: [Int: HighlightColor] = [:]
        for rule in compiled {
            let range = NSRange(location: 0, length: utf16Length)
            for match in rule.regex.matches(in: text, options: [], range: range) {
                guard match.range.length > 0 else { continue }
                let start = match.range.location
                let end = min(utf16Length - 1, match.range.location + match.range.length - 1)
                guard start >= 0, start < columnByUTF16.count, end >= start else { continue }
                for offset in start...end where offset < columnByUTF16.count {
                    let column = columnByUTF16[offset]
                    if result[column] == nil { result[column] = rule.color }
                }
            }
        }
        return result
    }

    static func colors(cells: [TerminalCell], rules: [HighlightRule]) -> [Int: HighlightColor] {
        colors(cells: cells, compiled: compile(rules))
    }
}

// MARK: - Clipboard redaction (PM22 E)

/// The result reported back to the terminal view after one copy attempt.
enum ClipboardCopyResult: Equatable, Sendable {
    /// Written to the clipboard; only byte counts are kept, never the text.
    case copied(originalBytes: Int, redactedBytes: Int)
    /// A newer copy request or the source pane's closure superseded this one.
    case superseded
    /// Fail-closed refusal; the original clipboard content was left untouched.
    case failed(String)
}

/// Owns the terminal copy → `/redact/clipboard` → pasteboard pipeline.
///
/// Every copy captures the selected text and the issuing view's identity
/// *before* the first await. Only the newest request may write the clipboard,
/// and closing the source pane cancels its pending request. Any failure —
/// missing capability, offline daemon, corrupt rules (500), oversize (413),
/// result unknown — refuses to write so raw terminal output is never silently
/// placed on the clipboard. The raw text is never stored on the center or
/// included in an error message.
@MainActor
final class ClipboardCopyCenter {
    static let maxUTF8Bytes = 1_048_576

    /// The CLI copy-redaction rules (`copy_redact_rules.json`), reached only
    /// through `POST /redact/clipboard`.
    @ObservationIgnored var redact: (@MainActor (String) async throws -> String)?
    /// Writes the final redacted text. Defaults to the general pasteboard;
    /// tests inject an isolated pasteboard so they never touch the user's.
    @ObservationIgnored var writeClipboard: (String) -> Bool = { text in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    private var latestToken: UUID?
    private var sourceTokens: [UUID: UUID] = [:]

    /// Requests whose response may still be committed (for tests/diagnostics).
    var hasPendingRequest: Bool { latestToken != nil || !sourceTokens.isEmpty }

    func copy(text: String, sourceId: UUID, allowsEmpty: Bool = false,
              writer: ((String) -> Bool)? = nil) async -> ClipboardCopyResult {
        let token = UUID()
        latestToken = token
        sourceTokens[sourceId] = token
        defer {
            if sourceTokens[sourceId] == token { sourceTokens.removeValue(forKey: sourceId) }
            if latestToken == token { latestToken = nil }
        }

        guard !text.isEmpty || allowsEmpty else {
            return .failed(L("没有可复制的终端选区，原有剪贴板内容保持不变。"))
        }
        let byteCount = text.utf8.count
        guard byteCount <= Self.maxUTF8Bytes else {
            return .failed(L("所选文本超过 1 MiB（\(Self.maxUTF8Bytes) 字节）上限，未写入剪贴板；原有剪贴板内容保持不变。"))
        }
        guard let redact else {
            return .failed(L("复制脱敏服务不可用，未写入剪贴板；原有剪贴板内容保持不变。"))
        }

        do {
            let redacted = try await redact(text)
            // A newer copy, or this source pane closing, invalidates the reply.
            guard isCurrent(token: token, sourceId: sourceId) else { return .superseded }
            guard redacted.utf8.count <= Self.maxUTF8Bytes else {
                return .failed(L("脱敏结果超过 1 MiB 上限，未写入剪贴板；原有剪贴板内容保持不变。"))
            }
            guard (writer ?? writeClipboard)(redacted) else {
                return .failed(L("无法写入系统剪贴板，原有剪贴板内容保持不变。"))
            }
            return .copied(originalBytes: byteCount, redactedBytes: redacted.utf8.count)
        } catch {
            guard isCurrent(token: token, sourceId: sourceId) else { return .superseded }
            return .failed(Self.failureMessage(error))
        }
    }

    /// The pane closed or was torn down while a copy was in flight: its reply
    /// must not land on the clipboard later.
    func cancel(sourceId: UUID) {
        if let token = sourceTokens.removeValue(forKey: sourceId), latestToken == token {
            latestToken = nil
        }
    }

    /// A daemon instance change abandons every in-flight response.
    func invalidateAllPending() {
        latestToken = nil
        sourceTokens.removeAll()
    }

    private func isCurrent(token: UUID, sourceId: UUID) -> Bool {
        latestToken == token && sourceTokens[sourceId] == token
    }

    static func failureMessage(_ error: any Error) -> String {
        let failure = P3RequestFailure.classify(error)
        if let daemon = error as? DaemonError {
            if daemon.status == 413 {
                return L("所选文本超过 1 MiB 上限，未写入剪贴板；原有剪贴板内容保持不变。")
            }
            if daemon.status == 500 {
                let text = daemon.message.lowercased()
                if text.contains("redact_rules_unavailable")
                    || text.contains("copy redaction rules are unavailable")
                    || text.contains("redaction rules") {
                    return L("复制脱敏规则损坏或不可用；为保证安全未写入剪贴板，原有剪贴板内容保持不变。请检查复制脱敏规则或 daemon 状态。")
                }
            }
        }
        switch failure {
        case .offline:
            return L("daemon 未连接，无法验证复制脱敏；未写入剪贴板，原有剪贴板内容保持不变。")
        case .unauthorized:
            return L("当前令牌无权调用复制脱敏（需要不受限的管理员令牌），未写入剪贴板。")
        case .unsupported:
            return L("当前 daemon 不支持复制脱敏（redact.clipboard）；未写入剪贴板，原有剪贴板内容保持不变。请更新 daemon。")
        case .invalid(let detail):
            if detail.lowercased().contains("payload_too_large")
                || detail.lowercased().contains("byte limit") {
                return L("所选文本超过 1 MiB 上限，未写入剪贴板；原有剪贴板内容保持不变。")
            }
            return L("复制脱敏请求被拒绝，未写入剪贴板；原有剪贴板内容保持不变。")
        case .resultUnknown:
            return L("复制脱敏结果待确认，未写入剪贴板；原有剪贴板内容保持不变。请重试。")
        case .conflict, .remote, .failed:
            return L("复制脱敏失败，未写入剪贴板；原有剪贴板内容保持不变。请检查 daemon 状态或复制脱敏规则。")
        }
    }
}
