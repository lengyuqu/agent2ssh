import Foundation

/// Client-side line comparison for results this window already received.
/// Nothing here touches the daemon: `/exec/compare` runs the command again and
/// must never be used to inspect existing output.

enum DiffLineKind: Equatable, Sendable {
    case same
    case removed
    case added
}

struct DiffLine: Identifiable, Equatable, Sendable {
    let id: Int
    let kind: DiffLineKind
    let text: String
}

struct LineDiff: Equatable, Sendable {
    let lines: [DiffLine]
    let identical: Bool
    let sameCount: Int
    let oldOnlyCount: Int
    let newOnlyCount: Int
    /// True when the line-level table was too large and only a prefix/suffix
    /// comparison was rendered. `identical` is still decided from the full
    /// strings, so this never turns "same" into "different".
    let approximate: Bool
}

enum ExecutionDiffEngine {
    private static let exactLineLimit = 500

    /// Linear-space LCS for ordinary output, exact string comparison for
    /// identity, and a bounded prefix/suffix fallback for very large output.
    static func diff(old: String, new: String) -> LineDiff {
        if old == new {
            let lines = split(old).enumerated().map { DiffLine(id: $0.offset, kind: .same, text: $0.element) }
            return LineDiff(lines: lines, identical: true, sameCount: lines.count,
                            oldOnlyCount: 0, newOnlyCount: 0, approximate: false)
        }
        let oldLines = split(old)
        let newLines = split(new)
        guard oldLines.count <= exactLineLimit, newLines.count <= exactLineLimit else {
            return boundedDiff(old: oldLines, new: newLines)
        }
        let table = lcsTable(oldLines, newLines)
        var result: [DiffLine] = []
        var i = oldLines.count
        var j = newLines.count
        var reversed: [(DiffLineKind, String)] = []
        while i > 0 || j > 0 {
            if i > 0, j > 0, oldLines[i - 1] == newLines[j - 1] {
                reversed.append((.same, oldLines[i - 1]))
                i -= 1
                j -= 1
            } else if j > 0, (i == 0 || table[i][j - 1] >= table[i - 1][j]) {
                reversed.append((.added, newLines[j - 1]))
                j -= 1
            } else {
                reversed.append((.removed, oldLines[i - 1]))
                i -= 1
            }
        }
        var same = 0
        var removed = 0
        var added = 0
        for (index, item) in reversed.reversed().enumerated() {
            result.append(DiffLine(id: index, kind: item.0, text: item.1))
            switch item.0 {
            case .same: same += 1
            case .removed: removed += 1
            case .added: added += 1
            }
        }
        return LineDiff(lines: result, identical: false, sameCount: same,
                        oldOnlyCount: removed, newOnlyCount: added, approximate: false)
    }

    private static func split(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private static func lcsTable(_ old: [String], _ new: [String]) -> [[Int]] {
        var table = Array(repeating: Array(repeating: 0, count: new.count + 1), count: old.count + 1)
        if old.isEmpty || new.isEmpty { return table }
        for i in 1...old.count {
            for j in 1...new.count {
                table[i][j] = old[i - 1] == new[j - 1]
                    ? table[i - 1][j - 1] + 1
                    : max(table[i - 1][j], table[i][j - 1])
            }
        }
        return table
    }

    private static func boundedDiff(old: [String], new: [String]) -> LineDiff {
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix,
              old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let oldMiddle = Array(old[prefix..<(old.count - suffix)])
        let newMiddle = Array(new[prefix..<(new.count - suffix)])
        var lines: [DiffLine] = []
        func add(_ kind: DiffLineKind, _ text: String) {
            lines.append(DiffLine(id: lines.count, kind: kind, text: text))
        }
        for line in old.prefix(prefix) { add(.same, line) }
        for line in oldMiddle.prefix(200) { add(.removed, line) }
        if oldMiddle.count > 200 { add(.removed, L("…（另外 \(oldMiddle.count - 200) 行旧输出）")) }
        for line in newMiddle.prefix(200) { add(.added, line) }
        if newMiddle.count > 200 { add(.added, L("…（另外 \(newMiddle.count - 200) 行新输出）")) }
        for line in old.suffix(suffix) { add(.same, line) }
        return LineDiff(lines: lines, identical: false,
                        sameCount: prefix + suffix,
                        oldOnlyCount: oldMiddle.count,
                        newOnlyCount: newMiddle.count,
                        approximate: true)
    }
}

// MARK: - Batch result comparison

enum ResultFailureKind: Equatable, Sendable {
    case none
    case skipped
    case networkOrExecutionError(String)
    case commandExit(Int)
    case missingExitCode

    var title: String {
        switch self {
        case .none: L("退出码 0")
        case .skipped: L("跳过")
        case .networkOrExecutionError: L("网络/执行错误")
        case .commandExit(let code): L("命令失败（退出码 \(code)）")
        case .missingExitCode: L("已返回但无退出码")
        }
    }
}

enum CompareStatus: Equatable, Sendable {
    case baseline
    case identical
    case sameButTruncated
    case exitCodeDiffers
    case stdoutDiffers
    case stderrDiffers
    case multipleDiffs
    case error
    case missing
    case baselineUnavailable

    var title: String {
        switch self {
        case .baseline: L("基准")
        case .identical: L("与基准相同")
        case .sameButTruncated: L("输出截断，无法判断完整一致")
        case .exitCodeDiffers: L("退出码不同")
        case .stdoutDiffers: L("标准输出不同")
        case .stderrDiffers: L("标准错误不同")
        case .multipleDiffs: L("输出与退出码不同")
        case .error: L("网络/执行错误")
        case .missing: L("未返回结果")
        case .baselineUnavailable: L("基准无有效结果")
        }
    }
}

struct BatchResultRow: Identifiable, Equatable, Sendable {
    let host: String
    let result: ExecResult?
    let error: String?
    let missing: Bool
    var skipped = false
    var failureEvidence: ExecFailureEvidence? = nil

    var id: String { host }
    var failureKind: ResultFailureKind {
        if skipped { return .skipped }
        if let error { return .networkOrExecutionError(error) }
        guard let result else { return .networkOrExecutionError(L("daemon 未返回该主机的结果")) }
        guard let code = result.exitCode else { return .missingExitCode }
        return code == 0 ? .none : .commandExit(code)
    }
    var isSuccess: Bool { failureKind == .none }
    var isFailure: Bool { !skipped && !isSuccess }
}

struct HostComparison: Identifiable, Equatable, Sendable {
    let host: String
    let status: CompareStatus
    let result: ExecResult?
    let error: String?
    let exitCodeDiffers: Bool
    let baselineExitCode: Int?
    let stdoutDiff: LineDiff?
    let stderrDiff: LineDiff?
    let truncated: Bool

    var id: String { host }
}

struct ResultGroup: Identifiable, Equatable, Sendable {
    let id: String
    let hosts: [String]
    let exitCode: Int?
    let truncated: Bool
    let isErrorGroup: Bool
}

struct BatchComparison: Equatable, Sendable {
    let baseline: String?
    let comparisons: [HostComparison]
    let groups: [ResultGroup]

    var differing: [HostComparison] { comparisons.filter { ![.baseline, .identical].contains($0.status) } }
}

enum ExecutionCompare {
    /// Rows in frozen target order. A result is matched by its `host` field,
    /// never by array position; duplicate host entries keep the first result.
    static func rows(targets: [String], response: ExecMultiBatchResult?) -> [BatchResultRow] {
        var byHost: [String: ExecMultiResult] = [:]
        for item in response?.results ?? [] where byHost[item.host] == nil {
            byHost[item.host] = item
        }
        // A stopped batch omits skipped hosts. Only attribute omissions to
        // skips if every missing target is accounted for by the daemon.
        let omitted = targets.filter { byHost[$0] == nil }.count
        let skipsKnown = omitted > 0 && response?.skipped == omitted
        return targets.map { host in
            if let item = byHost[host] {
                return BatchResultRow(host: host, result: item.result, error: item.error, missing: false, failureEvidence: item.errorDetails)
            }
            return BatchResultRow(host: host, result: nil, error: nil, missing: true, skipped: skipsKnown)
        }
    }

    static func compare(targets: [String], response: ExecMultiBatchResult?,
                        baseline requested: String?) -> BatchComparison {
        let rows = rows(targets: targets, response: response)
        let validBaseline = rows.first { $0.host == requested } ?? rows.first
        let baselineHost = validBaseline?.host
        let baselineRow = validBaseline
        let baselineHasResult = baselineRow?.result != nil

        let comparisons: [HostComparison] = rows.map { row in
            guard row.host != baselineHost else {
                return HostComparison(host: row.host, status: .baseline, result: row.result,
                                      error: row.error, exitCodeDiffers: false, baselineExitCode: nil,
                                      stdoutDiff: nil, stderrDiff: nil,
                                      truncated: row.result?.isTruncated ?? false)
            }
            if row.missing {
                return HostComparison(host: row.host, status: .missing, result: nil, error: nil,
                                      exitCodeDiffers: false, baselineExitCode: nil, stdoutDiff: nil, stderrDiff: nil,
                                      truncated: false)
            }
            guard let result = row.result else {
                return HostComparison(host: row.host, status: .error, result: nil, error: row.error,
                                      exitCodeDiffers: false, baselineExitCode: nil, stdoutDiff: nil, stderrDiff: nil,
                                      truncated: false)
            }
            guard baselineHasResult, let base = baselineRow?.result else {
                return HostComparison(host: row.host, status: .baselineUnavailable, result: result,
                                      error: nil, exitCodeDiffers: false, baselineExitCode: nil, stdoutDiff: nil,
                                      stderrDiff: nil, truncated: result.isTruncated)
            }
            let exitDiff = base.exitCode != result.exitCode
            let stdoutDiff = ExecutionDiffEngine.diff(old: base.stdout, new: result.stdout)
            let stderrDiff = ExecutionDiffEngine.diff(old: base.stderr, new: result.stderr)
            let stdoutDifferent = !stdoutDiff.identical
            let stderrDifferent = !stderrDiff.identical
            let truncated = base.isTruncated || result.isTruncated
            let status: CompareStatus
            if exitDiff && (stdoutDifferent || stderrDifferent) {
                status = .multipleDiffs
            } else if exitDiff {
                status = .exitCodeDiffers
            } else if stdoutDifferent {
                status = .stdoutDiffers
            } else if stderrDifferent {
                status = .stderrDiffers
            } else if truncated {
                status = .sameButTruncated
            } else {
                status = .identical
            }
            return HostComparison(host: row.host, status: status, result: result, error: nil,
                                  exitCodeDiffers: exitDiff, baselineExitCode: base.exitCode,
                                  stdoutDiff: stdoutDiff, stderrDiff: stderrDiff,
                                  truncated: truncated)
        }

        // Group hosts that produced the same exit code, stdout and stderr.
        // Error and missing hosts are kept as separate groups so a network
        // failure is never collapsed into "same output".
        var groups: [ResultGroup] = []
        var representatives: [ExecResult] = []
        var representativeGroups: [Int] = []
        for row in rows {
            if row.result == nil || row.missing {
                groups.append(ResultGroup(id: row.host, hosts: [row.host], exitCode: nil,
                                          truncated: false, isErrorGroup: true))
                continue
            }
            guard let result = row.result else { continue }
            if let existing = representatives.firstIndex(where: { candidate in
                candidate.exitCode == result.exitCode
                    && candidate.isTruncated == result.isTruncated
                    && candidate.stdout == result.stdout
                    && candidate.stderr == result.stderr
            }) {
                let group = representativeGroups[existing]
                groups[group] = ResultGroup(id: groups[group].id,
                                            hosts: groups[group].hosts + [row.host],
                                            exitCode: groups[group].exitCode,
                                            truncated: groups[group].truncated,
                                            isErrorGroup: false)
            } else {
                representatives.append(result)
                representativeGroups.append(groups.count)
                groups.append(ResultGroup(id: row.host, hosts: [row.host],
                                          exitCode: result.exitCode,
                                          truncated: result.isTruncated,
                                          isErrorGroup: false))
            }
        }
        return BatchComparison(baseline: baselineHost, comparisons: comparisons, groups: groups)
    }
}
