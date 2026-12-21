import Foundation
import Observation

// MARK: - Log tail redaction

/// Masks common credential patterns before log text is displayed or exported.
///
/// The daemon already avoids writing secrets to `app.log`, but a log tail
/// shown for support or exported to a file must not become a leak vector for
/// anything that slipped through. Normal log lines are left untouched.
enum LogTailSanitizer {
    private static let patterns: [(pattern: String, replacement: String)] = [
        (#"(?i)(Bearer\s+)[A-Za-z0-9._~+/=\-]+"#, "$1[REDACTED]"),
        (#"(?i)("(?:password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?token)"\s*:\s*")[^"]*(")"#,
         "$1[REDACTED]$2"),
        (#"(?i)((?:authorization|password|passwd|passphrase|secret|token|api[_-]?key|access[_-]?token)\s*[=:]\s*)(?:"[^"]*"|'[^']*'|[^\s,;]+)"#,
         "$1[REDACTED]"),
        (#"(?i)(https?://[^/\s:@]+:)[^@\s/]+(@)"#, "$1[REDACTED]$2"),
    ]

    static func sanitize(_ text: String) -> String {
        var result = text
        for item in patterns {
            guard let regex = try? NSRegularExpression(pattern: item.pattern) else { continue }
            let range = NSRange(location: 0, length: (result as NSString).length)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range,
                                                    withTemplate: item.replacement)
        }
        return result
    }
}

// MARK: - Log tail model

struct LogClearPlan: Identifiable, Equatable, Sendable {
    let id = UUID()
    let path: String
    let epoch: UUID
}

@MainActor @Observable
final class DiagnosticsLog {
    static let maxTailBytes = 64 * 1024
    static let maxTailLines = 200

    let directory: URL
    var logURL: URL { directory.appending(path: "app.log") }

    private(set) var logExists = false
    private(set) var logTail = ""
    private(set) var logLines: [String] = []
    private(set) var logTruncated = false
    private(set) var logBytes = 0
    private(set) var logLoading = false
    private(set) var logClearing = false
    private(set) var logError: String?
    private(set) var logNotice: String?
    private(set) var pendingClear: LogClearPlan?
    @ObservationIgnored private(set) var epoch = UUID()

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else if let settings = try? DaemonSettings() {
            self.directory = settings.directory
        } else {
            self.directory = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: ".agent2ssh", directoryHint: .isDirectory)
        }
    }

    func cancelPendingClear() {
        pendingClear = nil
    }

    /// Called on daemon instance changes so a confirmation from an earlier
    /// instance cannot clear a log later.
    func invalidatePending() {
        pendingClear = nil
        epoch = UUID()
    }

    func loadLog() async {
        guard !logLoading else { return }
        let url = logURL
        let maxBytes = Self.maxTailBytes
        let maxLines = Self.maxTailLines
        logLoading = true
        logError = nil
        defer { logLoading = false }
        let result = await Task.detached(priority: .userInitiated) { () -> LogReadResult in
            let fileManager = FileManager.default
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                return .missing
            }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let size = Int((try handle.seekToEnd()))
                let start = max(0, size - maxBytes)
                try handle.seek(toOffset: UInt64(start))
                let data = try handle.read(upToCount: size - start) ?? Data()
                let text = String(decoding: data, as: UTF8.self)
                return .content(text: text, totalBytes: size, truncatedBytes: start > 0)
            } catch {
                return .failure(error.localizedDescription)
            }
        }.value
        switch result {
        case .missing:
            logExists = false
            logTail = ""
            logLines = []
            logTruncated = false
            logBytes = 0
        case .failure(let message):
            logError = L("读取 app.log 失败：\(message)")
        case .content(let text, let totalBytes, let truncatedBytes):
            logExists = true
            logBytes = totalBytes
            let sanitized = LogTailSanitizer.sanitize(text)
            var lines = sanitized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if let last = lines.last, last.isEmpty { lines.removeLast() }
            var truncated = truncatedBytes
            if lines.count > maxLines {
                lines = Array(lines.suffix(maxLines))
                truncated = true
            }
            logLines = lines
            logTail = lines.joined(separator: "\n")
            logTruncated = truncated
        }
    }

    func beginClearLog() {
        guard !logClearing, logExists, pendingClear == nil else { return }
        pendingClear = LogClearPlan(path: logURL.path, epoch: epoch)
    }

    @discardableResult
    func confirmClearLog() async -> Bool {
        guard let plan = pendingClear else { return false }
        pendingClear = nil
        guard plan.epoch == epoch, plan.path == logURL.path else {
            logError = L("日志目标或 daemon 实例已变化，旧确认已失效，未清空日志。")
            return false
        }
        guard !logClearing else { return false }
        logClearing = true
        logNotice = nil
        logError = nil
        defer { logClearing = false }
        do {
            let url = logURL
            // Truncate in place instead of replacing the file: the daemon may
            // keep appending to the same inode after this.
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                try handle.truncate(atOffset: 0)
                try handle.close()
            }
            logExists = FileManager.default.fileExists(atPath: url.path)
            logTail = ""
            logLines = []
            logTruncated = false
            logBytes = 0
            logNotice = L("已清空 app.log（0 字节）。daemon 之后写入的新日志仍会追加保存。")
            return true
        } catch {
            logError = L("清空 app.log 失败：\(error.localizedDescription)")
            return false
        }
    }

    func noteExportResult(url: URL?, written: Bool) {
        if written, let url {
            logNotice = L("已导出脱敏后的日志到 \(url.path)。（导出内容已屏蔽常见密钥模式）")
            logError = nil
        } else if url == nil {
            logNotice = L("已取消导出日志，未写入文件。")
            logError = nil
        }
    }

    func noteExportFailed(_ message: String) {
        logError = L("导出日志失败：\(message)")
        logNotice = nil
    }

    private enum LogReadResult: Sendable {
        case missing
        case failure(String)
        case content(text: String, totalBytes: Int, truncatedBytes: Bool)
    }
}

// MARK: - System diagnostic report

enum DiagnosticsReport {
    struct Input: Equatable, Sendable {
        var appVersion: String
        var appBuild: String
        var osVersion: String
        var daemonVersion: String?
        var daemonPID: Int?
        var daemonAddress: String
        var daemonConfigDir: String?
        var available: Bool
        var eventStreamOnline: Bool
        var status: String
        var hostsLoaded: Bool
        var hostsReadError: String?
        var hostCount: Int
        var pendingApprovals: Int
        var logPath: String
        var logBytes: Int
        var generatedAt: Date = .now
    }

    static func build(_ input: Input) -> String {
        var lines: [String] = []
        lines.append(L("Agent2SSH 诊断报告"))
        lines.append(L("生成时间：\(APITime.string(input.generatedAt))"))
        lines.append("")
        lines.append(L("## 应用"))
        lines.append(L("应用版本：\(input.appVersion)（构建 \(input.appBuild)）"))
        lines.append(L("系统版本：\(input.osVersion)"))
        lines.append("")
        lines.append(L("## 本地 daemon"))
        lines.append(L("服务地址：\(input.daemonAddress)"))
        lines.append(L("连接状态：\(input.available ? L("已连接") : L("未连接或离线"))"))
        lines.append(L("daemon 版本：\(input.daemonVersion ?? L("未知/未连接"))"))
        lines.append(L("daemon PID：\(input.daemonPID.map(String.init) ?? "—")"))
        lines.append(L("配置目录：\(input.daemonConfigDir ?? "—")"))
        lines.append(L("事件流：\(input.eventStreamOnline ? L("在线") : L("离线"))"))
        lines.append(L("状态说明：\(LogTailSanitizer.sanitize(input.status))"))
        lines.append(L("主机列表：\(input.hostsLoaded ? L("已读取 \(input.hostCount) 台") : (input.hostsReadError != nil ? L("读取失败") : L("尚未加载")))"))
        if let error = input.hostsReadError {
            lines.append(L("主机读取错误：\(LogTailSanitizer.sanitize(error))"))
        }
        lines.append(L("待审批请求：\(input.pendingApprovals) 条"))
        lines.append("")
        lines.append(L("## 日志"))
        lines.append(L("app.log 路径：\(input.logPath)"))
        lines.append(L("app.log 大小：\(P3Bytes.human(Int64(input.logBytes)))（\(input.logBytes) 字节）"))
        lines.append("")
        lines.append(L("## 说明"))
        lines.append(L("本报告不包含 daemon token、密码、私钥、终端内容或终端录制内容；文本已按日志脱敏规则处理。"))
        return lines.joined(separator: "\n")
    }

    static func consoleURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard let settings = try? DaemonSettings(environment: environment) else { return nil }
        return settings.baseURL.appending(path: "console")
    }

    static func versionComparison(app: String, daemon: String?) -> (title: String, message: String, differs: Bool) {
        guard let daemon, !daemon.isEmpty else {
            return (L("无法比较版本"), L("本地 daemon 未连接，暂时无法比较应用与 daemon 版本。"), false)
        }
        if app == "—" || app.isEmpty {
            return (L("应用版本未知"), L("无法从应用包读取版本号；本地 daemon 版本为 \(daemon)。"), false)
        }
        if app == daemon {
            return (L("版本一致"), L("应用与本地 daemon 版本一致（\(app)）。"), false)
        }
        return (L("应用与 daemon 版本不一致"), L("应用版本为 \(app)，本地 daemon 版本为 \(daemon)。版本不一致可能导致部分功能不可用或被拒绝，请使用匹配版本的应用与 daemon。"), true)
    }
}

extension DiagnosticsLog {
    /// Writes the sanitized tail to a caller-chosen file. Kept on the model so
    /// tests can verify the exported bytes without a save panel.
    func exportLog(to url: URL) throws {
        guard !logTail.isEmpty else {
            throw DaemonError(message: L("当前没有可导出的日志内容。"))
        }
        var text = logTail
        if !text.hasSuffix("\n") { text += "\n" }
        try text.write(to: url, atomically: true, encoding: .utf8)
        noteExportResult(url: url, written: true)
    }
}
