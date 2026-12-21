import Foundation

enum ReviewLabels {
    static let auditDecisions = ["approved", "approved_rewritten", "rejected", "timed_out", "auto_allowed", "blocked"]
    static let auditResults = ["success", "not_executed", "blocked", "error", "timeout", "terminal_input", "unknown"]

    static func decision(_ value: String) -> String {
        switch value.lowercased() {
        case "pending": L("待审批")
        case "approved": L("已批准")
        case "approved_rewritten": L("已批准改写")
        case "rejected": L("已拒绝")
        case "timedout", "timed_out": L("已超时")
        case "revoked": L("已撤销")
        case "auto_allowed": L("策略放行")
        case "blocked": L("策略阻止")
        default: value
        }
    }

    static func outcome(_ value: String) -> String {
        switch value {
        case "success": L("成功")
        case "not_executed": L("未执行")
        case "terminal_input": L("已送入终端")
        case "blocked": L("已阻止")
        case "error": L("出错")
        case "timeout": L("已超时")
        case "unknown": L("缺少结果")
        default: value
        }
    }

    static func risk(_ value: String) -> String {
        switch value.lowercased() {
        case "low": L("低风险")
        case "medium": L("中风险")
        case "high": L("高风险")
        case "blocked": L("已阻止")
        default: value
        }
    }

    static func event(_ value: String) -> String {
        switch value {
        case "approval_requested": L("请求审批")
        case "approval_responded": L("审批已处理")
        case "gate_changed": L("执行状态已更新")
        case "gate_rejected": L("执行开关已阻止请求")
        case "limit_rejected": L("请求触发执行限制")
        case "exec_started": L("开始执行")
        case "exec_completed": L("执行结束")
        case "session_opened": L("会话已打开")
        case "session_closed": L("会话已结束")
        case "host_connected": L("主机已连接")
        case "host_disconnected": L("主机已断开")
        case "audit_rotated": L("审计日志已滚动")
        case "config_changed": L("配置已更新")
        case "anomaly_detected": L("发现异常")
        default: value
        }
    }
}
