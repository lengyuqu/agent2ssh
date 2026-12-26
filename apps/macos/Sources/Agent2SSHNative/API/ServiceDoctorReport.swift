import Foundation

struct ServiceDoctorReport: Sendable {
    private struct Check: Decodable {
        let status: String
    }

    private struct RemoteReport: Decodable {
        let alias: String
        let overallStatus: String
        let checks: [Check]
    }

    let output: String
    let failure: String?
    let summary: String?

    init(process: RemoteDaemonProcessResult, alias: String?) {
        let stdout = String(decoding: process.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let stderr = String(decoding: process.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        output = [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n\n")
        if process.exitStatus != 0 {
            failure = L("CLI Doctor 退出码：\(process.exitStatus)")
            summary = nil
            return
        }
        let statuses: [String]?
        if let alias {
            if let report = try? Daemon.decode(RemoteReport.self, from: process.stdout), report.alias == alias,
               ["ok", "warning", "error"].contains(report.overallStatus) {
                statuses = report.checks.map(\.status)
            } else {
                statuses = nil
            }
        } else {
            statuses = (try? Daemon.decode([Check].self, from: process.stdout))?.map(\.status)
        }
        guard let statuses, !statuses.isEmpty else {
            failure = L("CLI Doctor 返回了无法识别的诊断结果。")
            summary = nil
            return
        }
        let passed = statuses.count { $0 == "pass" || $0 == "ok" }
        let warnings = statuses.count { $0 == "warn" || $0 == "warning" }
        let failed = statuses.count { $0 == "fail" || $0 == "error" }
        guard passed + warnings + failed == statuses.count else {
            failure = L("CLI Doctor 返回了无法识别的诊断结果。")
            summary = nil
            return
        }
        failure = nil
        summary = L("Agent2SSH Doctor：\(passed) 项通过，\(warnings) 项警告，\(failed) 项失败。")
    }

    init(error: any Error) {
        output = ""
        summary = nil
        if let error = error as? RemoteDaemonIssue {
            failure = error.message
        } else if let error = error as? DaemonManagementIssue {
            failure = error.message
        } else {
            failure = L("无法运行 CLI Doctor。")
        }
    }
}
